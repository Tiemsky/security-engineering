"""Executes the REAL release.sh / deploy.sh / bootstrap.sh in a container with stubbed
docker/aws/curl/nginx (tests/fixtures/ec2-cicd). Skipped explicitly without Docker
unless SE_REQUIRE_DOCKER=1."""
import json, os, pathlib, shutil, subprocess, tempfile, unittest
from common import ROOT
from minischema import validate_event

DOCKER = not os.environ.get("SE_SKIP_DOCKER") and shutil.which("docker") and \
    subprocess.run(["docker", "info"], capture_output=True).returncode == 0
FIX = ROOT / "tests/fixtures/ec2-cicd"
TPL = ROOT / "skills/ec2-cicd/templates/deploy"
IMAGE = "se-ec2-cicd-harness:test"
A, B = "1" * 40, "2" * 40

@unittest.skipUnless(DOCKER or os.environ.get("SE_REQUIRE_DOCKER"), "docker not available: ec2-cicd host scripts NOT executed")
class ReleaseScriptTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        r = subprocess.run(["docker", "build", "-q", "-t", IMAGE, str(FIX)], capture_output=True, text=True)
        assert r.returncode == 0, r.stderr

    def run_scenario(self, script):
        out = pathlib.Path(tempfile.mkdtemp(prefix="ec2cicd-"))
        self.addCleanup(shutil.rmtree, out, True)
        r = subprocess.run(["docker", "run", "--rm", "-v", f"{TPL}:/tpl:ro", "-v", f"{FIX}:/h:ro", "-v", f"{out}:/out",
                            IMAGE, "bash", "/h/setup-and-run.sh", script], capture_output=True, text=True, timeout=180)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        res = {p.name: p.read_text() for p in out.iterdir() if p.is_file()}
        rc = dict(line.split("=") for line in res["rc"].split())
        self.assertEqual(rc["bootstrap_rc"], "0", res.get("bootstrap.log"))
        res["scenario_rc"] = int(rc["scenario_rc"])
        res["events"] = [json.loads(l) for l in res.get("deployments.jsonl", "").splitlines() if l.strip()]
        return res

    def assertEventsValid(self, events):
        for e in events:
            self.assertEqual(validate_event(e), [], e)

    def test_bootstrap_writes_root_only_config_and_entrypoint(self):
        r = self.run_scenario('ls -l "$R" && stat -c "%a %u" /etc/demo-api/staging.conf && "$R" --env staging --action status')
        self.assertEqual(r["scenario_rc"], 0, r["scenario.log"])
        self.assertIn("644 0", r["scenario.log"]); self.assertIn("ENV_SOURCE=ssm", r["host.conf"])
        self.assertIn("server 127.0.0.1:18091;", r["upstream.conf"])
        self.assertIn("active_slot=none", r["scenario.log"])

    def test_bootstrap_declares_the_nginx_upstream_in_conf_d(self):
        r = self.run_scenario('cat /etc/nginx/conf.d/demo-api-staging-upstream.conf')
        self.assertEqual(r["scenario_rc"], 0, r["scenario.log"])
        self.assertIn("upstream demo_api_staging { include /etc/demo-api/staging-upstream.conf; keepalive 16; }", r["scenario.log"])
        self.assertIn("proxy_pass http://demo_api_staging;", r["bootstrap.log"])

    def test_first_and_second_deploy_alternate_slots(self):
        r = self.run_scenario('"$R" --env staging --action deploy --tag "$A" --migrate true --actor ci-bot && '
                              'cp /etc/demo-api/staging-upstream.conf /out/upstream.first && '
                              '"$R" --env staging --action deploy --tag "$B" --migrate false')
        self.assertEqual(r["scenario_rc"], 0, r["scenario.log"])
        self.assertIn("server 127.0.0.1:18091;", r["upstream.first"])          # 1st → blue
        self.assertIn("server 127.0.0.1:18092;", r["upstream.conf"])           # 2nd → green
        self.assertEqual(r["active_slot"].strip(), "green")
        self.assertEqual((r["current_tag"].strip(), r["previous_tag"].strip()), (B, A))
        self.assertEqual([e["result"] for e in r["events"]], ["started", "succeeded", "started", "succeeded"])
        self.assertEventsValid(r["events"]); self.assertEqual(r["events"][0]["actor"]["id"], "ci-bot")
        self.assertEqual(r["calls.log"].count(" run --rm --no-deps app-blue php artisan migrate --force"), 1)  # only when migrate=true
        # compose interpolation (${DB_PASSWORD} in the topology) must resolve from the rendered .env
        self.assertIn("docker compose -p demo-api-staging --env-file /opt/demo-api/staging/shared/.env -f", r["calls.log"])
        self.assertIn("nginx -s reload", r["calls.log"])
        self.assertEqual(sorted(r["releases"].split()), [A, B])

    def test_env_rendered_from_ssm_literal_quoted_and_restricted(self):
        r = self.run_scenario('"$R" --env staging --action deploy --tag "$A"')
        self.assertEqual(r["scenario_rc"], 0, r["scenario.log"])
        self.assertIn("APP_KEY='base64:c3R1Yi1rZXk='", r["env"])
        self.assertIn("DB_PASSWORD='p@ss$word with spaces'", r["env"])
        self.assertNotIn("bad-key", r["env"])
        self.assertEqual(r["env.stat"].split(), ["640", "0", "82"])
        self.assertNotIn("p@ss", r["scenario.log"] + r["calls.log"], "secret values must never be printed")

    def test_aws_cli_installed_as_snap_is_found(self):   # regression: Ubuntu EC2 has /snap/bin/aws only
        r = self.run_scenario('mkdir -p /snap/bin && mv /usr/local/bin/aws /snap/bin/aws && '
                              '"$R" --env staging --action deploy --tag "$A"')
        self.assertEqual(r["scenario_rc"], 0, r["scenario.log"])
        self.assertIn("APP_KEY='base64:c3R1Yi1rZXk='", r["env"])

    def test_env_group_follows_the_image_user_and_a_numeric_override(self):   # regression: root:33 on an alpine image → HTTP 500
        r = self.run_scenario('grep -x ENV_FILE_GID=auto /etc/demo-api/staging.conf && "$R" --env staging --action deploy --tag "$A"')
        self.assertEqual(r["scenario_rc"], 0, r["scenario.log"])
        self.assertIn(f"--entrypoint id 123456789012.dkr.ecr.eu-west-3.amazonaws.com/demo-api:{A} -g www-data", r["calls.log"])
        self.assertEqual(r["env.stat"].split(), ["640", "0", "82"])
        r = self.run_scenario('sed -i "s/^ENV_FILE_GID=.*/ENV_FILE_GID=1000/" /etc/demo-api/staging.conf && "$R" --env staging --action deploy --tag "$A"')
        self.assertEqual(r["env.stat"].split(), ["640", "0", "1000"]); self.assertNotIn("--entrypoint id", r["calls.log"])

    def test_unknown_runtime_user_aborts_before_any_switch(self):
        r = self.run_scenario('touch /work/no_user && "$R" --env staging --action deploy --tag "$A"')
        self.assertNotEqual(r["scenario_rc"], 0); self.assertIn("cannot resolve the group", r["scenario.log"])
        self.assertNotIn("active_slot", r)

    def test_unreadable_env_keeps_old_slot_serving_even_if_health_is_200(self):
        r = self.run_scenario('"$R" --env staging --action deploy --tag "$A" && touch /work/env_unreadable && '
                              '"$R" --env staging --action deploy --tag "$B"')
        self.assertNotEqual(r["scenario_rc"], 0); self.assertIn("is not readable by 'www-data'", r["scenario.log"])
        self.assertEqual(r["active_slot"].strip(), "blue"); self.assertIn("server 127.0.0.1:18091;", r["upstream.conf"])
        self.assertEqual(r["events"][-1]["result"], "failed")

    def test_failing_smoke_route_keeps_old_slot_serving(self):
        r = self.run_scenario('"$R" --env staging --action deploy --tag "$A" && echo /api/ping > /work/failing_path && '
                              '"$R" --env staging --action deploy --tag "$B"')
        self.assertNotEqual(r["scenario_rc"], 0); self.assertIn("smoke check /api/ping answered '500'", r["scenario.log"])
        self.assertEqual(r["active_slot"].strip(), "blue"); self.assertEqual(r["current_tag"].strip(), A)

    def _external(self, value, tail='"$R" --env staging --action deploy --tag "$A" --migrate true'):
        return self.run_scenario(
            "sed -i 's/^STATEFUL_SERVICES=.*/STATEFUL_SERVICES=\"postgres redis\"/' /bundle/deploy.env && "
            """jq '.Parameters += [{"Name":"/demo-api/staging/EXTERNAL_SERVICES","Value":"%s"}]' /work/ssm.json > /tmp/s """
            "&& cp /tmp/s /work/ssm.json && %s" % (value, tail))

    def test_external_database_is_not_started_but_the_rest_is(self):   # production on RDS, same bundle as staging
        r = self._external("postgres")
        self.assertEqual(r["scenario_rc"], 0, r["scenario.log"])
        ups = [l for l in r["calls.log"].splitlines() if " up -d --wait --no-recreate " in l]
        self.assertEqual(len(ups), 1, r["calls.log"]); self.assertTrue(ups[0].endswith("--no-recreate redis"), ups[0])
        self.assertIn("postgres is external in this environment", r["scenario.log"])
        self.assertIn(" run --rm --no-deps app-blue php artisan migrate --force", r["calls.log"])   # still migrated

    def test_every_stateful_service_may_be_external(self):
        r = self._external("redis postgres")
        self.assertEqual(r["scenario_rc"], 0, r["scenario.log"])
        self.assertNotIn(" up -d --wait --no-recreate", r["calls.log"])

    def test_unknown_external_service_aborts_before_anything_starts(self):
        r = self._external("postgre")
        self.assertNotEqual(r["scenario_rc"], 0); self.assertIn("'postgre', which is not in STATEFUL_SERVICES", r["scenario.log"])
        self.assertNotIn(" up -d ", r["calls.log"]); self.assertNotIn("active_slot", r)

    def test_stateful_services_are_never_recreated_by_a_deploy(self):   # regression: moved image tag would wipe Redis
        r = self.run_scenario("sed -i 's/^STATEFUL_SERVICES=.*/STATEFUL_SERVICES=\"postgres redis\"/' /bundle/deploy.env && "
                              '"$R" --env staging --action deploy --tag "$A"')
        self.assertEqual(r["scenario_rc"], 0, r["scenario.log"])
        up = [l for l in r["calls.log"].splitlines() if l.endswith("postgres redis")]
        self.assertEqual(len(up), 1, r["calls.log"]); self.assertIn(" up -d --wait --no-recreate postgres redis", up[0])

    def test_old_images_of_this_app_are_removed_but_never_the_ones_needed(self):   # regression: disk filled up
        tags = {n: n * 40 for n in "123456789"}   # 1 = A (previous), 2 = B (current), 9 = newest build
        listing = "".join(f"2026-11-0{n} 10:00:00 +0000 UTC|{t}\\n2026-11-0{n} 10:00:00 +0000 UTC|release-{t}\\n"
                          for n, t in tags.items()) + "2020-01-01 00:00:00 +0000 UTC|latest\\n"
        r = self.run_scenario(f'"$R" --env staging --action deploy --tag "$A" && printf "{listing}" > /work/images && '
                              f'mkdir -p /opt/demo-api/production/state && echo {tags["3"]} > /opt/demo-api/production/state/current_tag && '
                              f'echo {tags["4"]} > /work/in_use && "$R" --env staging --action deploy --tag "$B"')
        self.assertEqual(r["scenario_rc"], 0, r["scenario.log"])
        removed = [l.split()[2] for l in r["calls.log"].splitlines() if l.startswith("docker rmi ")]
        repo = "123456789012.dkr.ecr.eu-west-3.amazonaws.com/demo-api:"
        self.assertTrue(all(x.startswith(repo) for x in removed), removed)       # never another app's image
        short = sorted(x[len(repo):] for x in removed)
        # kept: 9,8,7 (newest), 2 current, 1 previous, 3 live in the sibling environment; 4 is in use (refused)
        self.assertEqual(short, sorted([tags["4"], tags["5"], tags["6"], "release-" + tags["5"], "release-" + tags["6"]]))
        self.assertIn("removed old image 5555555", r["scenario.log"]); self.assertNotIn("removed old image 4444444", r["scenario.log"])

    def test_deploy_succeeds_when_there_is_no_old_image(self):
        r = self.run_scenario('"$R" --env staging --action deploy --tag "$A"')
        self.assertEqual(r["scenario_rc"], 0, r["scenario.log"]); self.assertNotIn("docker rmi", r["calls.log"])
        self.assertEqual(r["events"][-1]["result"], "succeeded")

    def test_paused_workers_are_stopped_and_never_started_by_deploy_or_rollback(self):
        r = self.run_scenario('mkdir -p /opt/demo-api/staging/state && touch /opt/demo-api/staging/state/workers_paused && '
                              '"$R" --env staging --action deploy --tag "$A" && "$R" --env staging --action deploy --tag "$B" && '
                              '"$R" --env staging --action rollback')
        self.assertEqual(r["scenario_rc"], 0, r["scenario.log"])
        ups = [l for l in r["calls.log"].splitlines() if " up " in l and ("worker" in l or "scheduler" in l)]
        self.assertEqual(ups, [])
        self.assertEqual(sum(l.endswith(" stop worker scheduler") for l in r["calls.log"].splitlines()), 3)
        self.assertEqual(r["scenario.log"].count("workers PAUSED"), 3)

    def test_removing_the_pause_file_starts_the_workers_again(self):
        r = self.run_scenario('mkdir -p /opt/demo-api/staging/state && touch /opt/demo-api/staging/state/workers_paused && '
                              '"$R" --env staging --action deploy --tag "$A" && rm /opt/demo-api/staging/state/workers_paused && '
                              '"$R" --env staging --action deploy --tag "$A"')
        self.assertEqual(r["scenario_rc"], 0, r["scenario.log"])
        self.assertEqual(sum(l.endswith(" up -d --force-recreate --no-deps worker scheduler") for l in r["calls.log"].splitlines()), 1)

    def test_unrepresentable_secret_fails_and_keeps_previous_env(self):
        r = self.run_scenario('"$R" --env staging --action deploy --tag "$A" && '
                              'jq \'.Parameters[1].Value = ("it" + ([39] | implode) + "s")\' /work/ssm.json > /work/s && mv /work/s /work/ssm.json && '
                              '"$R" --env staging --action deploy --tag "$B"')
        self.assertNotEqual(r["scenario_rc"], 0)
        self.assertIn("DB_PASSWORD contains a single quote", r["scenario.log"])
        self.assertIn("DB_PASSWORD='p@ss$word with spaces'", r["env"])
        self.assertEqual(r["current_tag"].strip(), A)

    def test_unhealthy_new_slot_keeps_old_one_serving(self):
        r = self.run_scenario('"$R" --env staging --action deploy --tag "$A" && echo 18092 > /work/unhealthy_port && '
                              '"$R" --env staging --action deploy --tag "$B"')
        self.assertNotEqual(r["scenario_rc"], 0)
        self.assertIn("failed its health check", r["scenario.log"])
        self.assertEqual(r["active_slot"].strip(), "blue"); self.assertEqual(r["current_tag"].strip(), A)
        self.assertIn("server 127.0.0.1:18091;", r["upstream.conf"])
        self.assertEqual(r["events"][-1]["result"], "failed"); self.assertEventsValid(r["events"])

    def test_proxy_configtest_failure_restores_upstream(self):
        r = self.run_scenario('"$R" --env staging --action deploy --tag "$A" && touch /work/nginx_fail && '
                              '"$R" --env staging --action deploy --tag "$B"')
        self.assertNotEqual(r["scenario_rc"], 0)
        self.assertIn("upstream restored", r["scenario.log"])
        self.assertIn("server 127.0.0.1:18091;", r["upstream.conf"]); self.assertEqual(r["active_slot"].strip(), "blue")

    def test_failed_migration_aborts_before_any_switch(self):
        r = self.run_scenario('touch /work/fail_migrate && "$R" --env staging --action deploy --tag "$A" --migrate true')
        self.assertNotEqual(r["scenario_rc"], 0)
        self.assertIn("migration failed", r["scenario.log"]); self.assertNotIn("active_slot", r)
        self.assertNotIn("nginx -s reload", r["calls.log"])

    def test_migration_can_use_a_role_env_instead_of_a_command(self):   # multi-role images (CONTAINER_ROLE=migrate)
        r = self.run_scenario("sed -i -e 's/^MIGRATE_RUN_ARGS=.*/MIGRATE_RUN_ARGS=\"-e CONTAINER_ROLE=migrate\"/' "
                              "-e 's/^MIGRATE_CMD=.*/MIGRATE_CMD=\"\"/' /bundle/deploy.env && "
                              '"$R" --env staging --action deploy --tag "$A" --migrate true')
        self.assertEqual(r["scenario_rc"], 0, r["scenario.log"])
        self.assertIn(" run --rm --no-deps -e CONTAINER_ROLE=migrate app-blue\n", r["calls.log"])

    def test_no_migration_command_skips_the_step_instead_of_starting_the_server(self):   # apps without a database
        r = self.run_scenario("sed -i -e 's/^MIGRATE_CMD=.*/MIGRATE_CMD=\"\"/' /bundle/deploy.env && "
                              '"$R" --env staging --action deploy --tag "$A" --migrate true')
        self.assertEqual(r["scenario_rc"], 0, r["scenario.log"])
        self.assertIn("no migration command configured", r["scenario.log"])
        self.assertNotIn(" run --rm --no-deps ", r["calls.log"])

    def test_rollback_returns_to_previous_release_without_migrations(self):
        r = self.run_scenario('"$R" --env staging --action deploy --tag "$A" && "$R" --env staging --action deploy --tag "$B" && '
                              ': > /work/calls.log && echo "123456789012.dkr.ecr.eu-west-3.amazonaws.com/demo-api:$A" > /work/local_images && '
                              '"$R" --env staging --action rollback')
        self.assertEqual(r["scenario_rc"], 0, r["scenario.log"])
        self.assertEqual(r["current_tag"].strip(), A); self.assertEqual(r["active_slot"].strip(), "blue")
        self.assertNotIn("migrate", r["calls.log"]); self.assertNotIn("docker login", r["calls.log"])   # image local → no registry access
        self.assertEqual(r["events"][-1]["result"], "rolled_back"); self.assertEventsValid(r["events"])

    def test_rollback_without_history_is_refused(self):
        r = self.run_scenario('"$R" --env staging --action rollback')
        self.assertNotEqual(r["scenario_rc"], 0); self.assertIn("nothing to roll back", r["scenario.log"])

    def test_arguments_are_strictly_validated(self):
        for args, msg in [('--env staging --action deploy --tag "abc"', "40-char"),
                          ('--env staging --action deploy --tag "$A;id"', "40-char"),
                          ('--env prod --action deploy --tag "$A"', "--env must be"),
                          ('--env staging --action shell', "--action must be"),
                          ('--env staging --action deploy --tag "$A" --migrate yes', "--migrate must be"),
                          ('--env staging --action deploy --tag "$A" --extra x', "unknown argument")]:
            with self.subTest(args=args):
                r = self.run_scenario(f'"$R" {args}')
                self.assertNotEqual(r["scenario_rc"], 0); self.assertIn(msg, r["scenario.log"])
                self.assertNotIn("docker pull", r["calls.log"])

    def test_tampered_host_config_is_refused(self):
        r = self.run_scenario('chmod 0666 /etc/demo-api/staging.conf && "$R" --env staging --action status')
        self.assertNotEqual(r["scenario_rc"], 0); self.assertIn("must not be group/world-writable", r["scenario.log"])

    def test_put_env_refused_when_secrets_come_from_ssm(self):
        r = self.run_scenario('echo "APP_KEY=x" | "$R" --env staging --action put-env')
        self.assertNotEqual(r["scenario_rc"], 0); self.assertIn("only allowed when ENV_SOURCE=file", r["scenario.log"])

    def test_ssh_mode_put_env_then_ghcr_deploy_reads_token_from_stdin(self):
        r = self.run_scenario('sed -i -e "s/^ENV_SOURCE=.*/ENV_SOURCE=file/" -e "s/^REGISTRY=.*/REGISTRY=ghcr/" '
                              '-e "s#^IMAGE_REPO=.*#IMAGE_REPO=ghcr.io/owner/demo-api#" /etc/demo-api/staging.conf && '
                              'printf "APP_KEY=base64:x\\nDB_PASSWORD=y\\n" | "$R" --env staging --action put-env && '
                              '! "$R" --env staging --action deploy --tag "$A" </dev/null && '
                              'echo ghs_stubtoken | "$R" --env staging --action deploy --tag "$A" --registry-token-stdin')
        self.assertEqual(r["scenario_rc"], 0, r["scenario.log"])
        self.assertIn("--registry-token-stdin", r["scenario.log"])          # the first deploy was refused for lack of token
        self.assertIn("docker login ghcr.io --username deploy --password-stdin", r["calls.log"])
        self.assertNotIn("ghs_stubtoken", r["calls.log"] + r["scenario.log"])
        self.assertEqual(r["env.stat"].split(), ["640", "0", "82"]); self.assertEqual(r["current_tag"].strip(), A)
