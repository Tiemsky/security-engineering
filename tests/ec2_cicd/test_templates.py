"""Static guarantees of skills/ec2-cicd/templates (no Docker needed)."""
import json, pathlib, re, subprocess, tempfile, textwrap, unittest
import yaml
from common import ROOT

T = ROOT / "skills/ec2-cicd/templates"
WF = T / "github/workflows"

class _CfnLoader(yaml.SafeLoader):   # accept !Sub/!Ref/!GetAtt/!ImportValue… as plain data
    pass
_CfnLoader.add_multi_constructor("!", lambda loader, suffix, node:
    loader.construct_scalar(node) if isinstance(node, yaml.ScalarNode)
    else loader.construct_sequence(node) if isinstance(node, yaml.SequenceNode) else loader.construct_mapping(node))

def workflows():
    return {p.name: p.read_text() for p in sorted(WF.glob("*.yml"))}

class TemplateTests(unittest.TestCase):
    def test_expected_files_exist(self):
        for rel in ["github/workflows/ci.yml", "github/workflows/_release.ssm.yml", "github/workflows/_release.ssh.yml",
                    "github/workflows/deploy-staging.yml", "github/workflows/deploy-production.yml", "github/workflows/rollback.yml",
                    "github/dependabot.yml", "deploy/release.sh", "deploy/deploy.sh", "deploy/deploy.env", "deploy/bootstrap.sh",
                    "deploy/docker-compose.yml", "deploy/Dockerfile.release", "deploy/SETUP.md", "deploy/check-migrations.php",
                    "aws/app-shared.cfn.yml", "aws/app-env.cfn.yml"]:
            self.assertTrue((T / rel).is_file(), rel)

    def test_every_action_is_pinned_by_full_sha_with_version_comment(self):
        for name, text in workflows().items():
            for ref in re.findall(r"uses:\s*([^\s#]+)", text):
                if ref.startswith("./"): continue
                with self.subTest(workflow=name, ref=ref):
                    self.assertRegex(ref, r"^[\w.-]+/[\w.-]+@[0-9a-f]{40}$")
            for line in re.findall(r"uses:\s*[\w.-]+/[\w.-]+@[0-9a-f]{40}.*", text):
                self.assertRegex(line, r"# v?\d+\.\d+", f"{name}: missing version comment: {line}")

    def test_scanner_images_pinned_by_digest(self):
        for name, text in workflows().items():
            for img in re.findall(r"((?:aquasec/trivy|zricethezav/gitleaks)[^\s\"]*)", text):
                with self.subTest(workflow=name, image=img):
                    self.assertRegex(img, r":[\w.]+@sha256:[0-9a-f]{64}$")

    def test_no_compromised_or_unpinned_scanner_action(self):   # trivy-action tags were hijacked in 2026: run the pinned image instead
        for name, text in workflows().items():
            self.assertNotIn("aquasecurity/trivy-action", text, name)
            self.assertNotIn("gitleaks/gitleaks-action", text, name)

    def test_least_privilege_and_no_dangerous_triggers(self):
        for name, text in workflows().items():
            with self.subTest(workflow=name):
                doc = yaml.safe_load(text)
                self.assertIn("permissions", doc, "top-level permissions must be explicit")
                self.assertNotIn("write-all", text); self.assertNotIn("pull_request_target", text)
                on = doc.get(True, doc.get("on"))   # PyYAML reads the `on:` key as boolean True
                if isinstance(on, dict) and "push" in on:
                    self.assertTrue(set(on["push"]["branches"]) <= {"main", "develop"}, name)
                for job in (doc.get("jobs") or {}).values():
                    for step in job.get("steps", []):
                        if "actions/checkout" in step.get("uses", ""):
                            self.assertIs(step.get("with", {}).get("persist-credentials"), False, f"{name}: checkout must not persist the token")

    def test_deploy_jobs_are_environment_gated_and_serialized(self):
        for v in ("ssm", "ssh"):
            deploy = yaml.safe_load((WF / f"_release.{v}.yml").read_text())["jobs"]["deploy"]
            self.assertEqual(deploy["environment"], "${{ inputs.environment }}")
            self.assertIs(deploy["concurrency"]["cancel-in-progress"], False)

    def test_production_runs_ci_first(self):
        for f in ("deploy-production.yml", "deploy-staging.yml"):
            jobs = yaml.safe_load((WF / f).read_text())["jobs"]
            self.assertEqual(jobs["ci"]["uses"], "./.github/workflows/ci.yml"); self.assertEqual(jobs["release"]["needs"], "ci")

    def test_ssm_mode_uses_oidc_and_no_ssh_or_secrets(self):
        text = (WF / "_release.ssm.yml").read_text()
        self.assertIn("id-token: write", text); self.assertIn("configure-aws-credentials", text)
        self.assertNotIn("appleboy/", text)
        self.assertNotRegex(text, r"secrets\.(?!GITHUB_TOKEN)")
        self.assertNotIn("aws-access-key-id", text)

    def test_ssh_fallback_requires_host_fingerprint(self):
        text = (WF / "_release.ssh.yml").read_text()
        self.assertIn("fingerprint: ${{ secrets.DEPLOY_SSH_FINGERPRINT }}", text)
        self.assertIn("MITM protection is mandatory", text)
        self.assertIn("sudo -n", text)

    def test_cfn_deploy_role_trusts_only_the_github_environment(self):
        env = yaml.load((T / "aws/app-env.cfn.yml").read_text(), Loader=_CfnLoader)["Resources"]
        cond = env["DeployRole"]["Properties"]["AssumeRolePolicyDocument"]["Statement"][0]["Condition"]
        self.assertEqual(list(cond), ["StringEquals"])   # no StringLike wildcard
        self.assertEqual(cond["StringEquals"]["token.actions.githubusercontent.com:sub"], "repo:${GitHubRepo}:environment:${Environment}")
        stmts = {s.get("Sid"): s for s in env["DeployRole"]["Properties"]["Policies"][0]["PolicyDocument"]["Statement"]}
        self.assertIn("document/${AppName}-${Environment}-release", stmts["RunOnlyTheReleaseDocument"]["Resource"])
        self.assertNotIn("OnlyOnInstancesTaggedForThisAppEnv", stmts, "instance statement must live in DeployTargetPolicy (dynamic key)")
        target = json.loads(env["DeployTargetPolicy"]["Properties"]["PolicyDocument"])["Statement"][0]   # !Sub JSON string
        self.assertEqual(target["Action"], "ssm:SendCommand"); self.assertTrue(target["Resource"].endswith(":instance/*"))
        self.assertEqual(target["Condition"], {"StringEquals": {"ssm:resourceTag/Deploy-${AppName}-${Environment}": "true"}})
        wf = (WF / "_release.ssm.yml").read_text()
        self.assertIn('--targets "Key=tag:Deploy-$APP-$ENVIRONMENT,Values=true"', wf)   # workflow and IAM target the same tag

    def test_cfn_ssm_document_parameters_are_constrained(self):
        p = yaml.load((T / "aws/app-env.cfn.yml").read_text(), Loader=_CfnLoader)["Resources"]["ReleaseDocument"]["Properties"]["Content"]["parameters"]
        self.assertEqual(p["Action"]["allowedValues"], ["deploy", "rollback", "status"])
        self.assertEqual(p["ImageTag"]["allowedPattern"], "^([0-9a-f]{40})?$")
        self.assertEqual(p["Migrate"]["allowedValues"], ["true", "false"])
        self.assertIn("allowedPattern", p["Actor"])

    def test_cfn_build_role_and_registry(self):
        sh = yaml.load((T / "aws/app-shared.cfn.yml").read_text(), Loader=_CfnLoader)["Resources"]
        self.assertEqual(sh["Repository"]["Properties"]["ImageTagMutability"], "IMMUTABLE")
        self.assertTrue(sh["Repository"]["Properties"]["ImageScanningConfiguration"]["ScanOnPush"])
        subs = sh["BuildRole"]["Properties"]["AssumeRolePolicyDocument"]["Statement"][0]["Condition"]["StringEquals"]["token.actions.githubusercontent.com:sub"]
        self.assertEqual(sorted(subs), ["repo:${GitHubRepo}:ref:refs/heads/develop", "repo:${GitHubRepo}:ref:refs/heads/main"])

    def test_bundle_and_compose_hygiene(self):
        env = (T / "deploy/deploy.env").read_text()
        self.assertNotRegex(env, r"(?im)^\s*[A-Z_]*(PASSWORD|SECRET|TOKEN|APP_KEY)\s*=")
        compose = yaml.safe_load((T / "deploy/docker-compose.yml").read_text())
        for slot in ("app-blue", "app-green"):
            self.assertTrue(all(p.startswith("127.0.0.1:") for p in compose["services"][slot]["ports"]), "slots must bind loopback only")
        app = compose["x-app"]
        self.assertIn("no-new-privileges:true", app["security_opt"])
        self.assertTrue(any(v.endswith("/.env:ro") for v in app["volumes"]), ".env must be mounted read-only")

    def test_setup_section_references_point_to_the_right_sections(self):
        setup = (T / "deploy/SETUP.md").read_text()
        heads = dict(re.findall(r"^## (\d+[A-Z]?)\. (.+)$", setup, re.M))
        topics = {"2": "AWS", "3": "machine", "4": "GitHub", "8": "proxy"}   # what each cited section must be about
        sources = list(WF.glob("_release.*.yml")) + [T / "deploy/bootstrap.sh"]
        cited = {(p.name, n) for p in sources for n in re.findall(r"SETUP\.md §(\d+)", p.read_text())}
        self.assertTrue(cited, "no SETUP.md § reference found")
        for name, n in cited:
            with self.subTest(source=name, section=n):
                self.assertIn(n, heads, f"{name} cites §{n}, absent from SETUP.md")
                if n in topics: self.assertIn(topics[n], heads[n])

    def test_setup_guide_covers_both_paths_and_troubleshooting(self):
        setup = (T / "deploy/SETUP.md").read_text()
        for marker in ("### 5A. Nouveau projet", "### 5B. Projet existant", "### 8A.", "### 8B.", "## Dépannage", "CloudShell"):
            self.assertIn(marker, setup)
        self.assertNotRegex(setup, r"__APP___", "use __APP_ID__ for the Nginx upstream name (dashes are not valid there)")

    def test_setup_guide_warns_dispatch_needs_the_default_branch(self):   # regression: the Rollback button did not exist
        sec = re.search(r"^## 9\. .*?(?=^## 10\. )", (T / "deploy/SETUP.md").read_text(), re.S | re.M).group(0)
        for marker in ("branche par défaut", "workflow_dispatch", "### 9A. Sur la machine", "--action rollback", "### 9B."):
            self.assertIn(marker, sec)

    def test_runtime_readability_and_smoke_guards_exist(self):   # regression: /up 200 while the API answered 500
        deploy = (T / "deploy/deploy.sh").read_text()
        self.assertLess(deploy.index("test -r"), deploy.index('log "switching $PROXY upstream'))
        self.assertLess(deploy.index("for path in $SMOKE_PATHS"), deploy.index('log "switching $PROXY upstream'))
        self.assertIn('SMOKE_PATHS="__SMOKE_PATHS__"', (T / "deploy/deploy.env").read_text())
        self.assertIn("APP_ENV", yaml.safe_load((T / "deploy/docker-compose.yml").read_text())["x-app"]["environment"])
        self.assertIn("GID=auto", (T / "deploy/bootstrap.sh").read_text())
        setup = (T / "deploy/SETUP.md").read_text()
        for marker in ("### 8C.", "SMOKE_PATHS", "config --hash", "## 12. Au quotidien"):
            self.assertIn(marker, setup)

    def test_documented_ssm_import_keeps_values_intact(self):   # regression: trailing "=" of APP_KEY was dropped
        setup = (T / "deploy/SETUP.md").read_text()
        block = re.search(r"```bash\n(\s+grep -E .*?done)\n\s+```", setup, re.S).group(1)
        script = textwrap.dedent(block).replace("<env>", "staging")
        env_file = "APP_KEY=base64:abc=\nA=x==\nQ=\"hello world\"\nS='a=b='\nW=trail=\r\nEMPTY=\n# C=no\n"
        with tempfile.TemporaryDirectory() as d:
            (pathlib.Path(d) / "app-staging.env").write_text(env_file, newline="")
            stub = 'aws() { while [ $# -gt 0 ]; do case $1 in --name) n=$2; shift;; --value=*) v=${1#--value=};; esac; shift; done; printf "%s\\t%s\\n" "${n##*/}" "$v" >> out; }\n'
            r = subprocess.run(["bash", "-c", stub + script], cwd=d, capture_output=True, text=True)
            self.assertEqual(r.returncode, 0, r.stderr)
            got = dict(l.split("\t", 1) for l in (pathlib.Path(d) / "out").read_text().splitlines())
        self.assertEqual(got, {"APP_KEY": "base64:abc=", "A": "x==", "Q": "hello world", "S": "a=b=", "W": "trail="})
        self.assertIn("vide, ignoré: EMPTY", r.stdout)

    def test_release_output_is_not_truncated_and_updates_go_through_staging(self):
        wf = (WF / "_release.ssm.yml").read_text()
        self.assertIn("get-command-invocation", wf); self.assertNotIn("CommandPlugins[0].Output", wf)
        dep = yaml.safe_load((T / "github/dependabot.yml").read_text())["updates"]
        self.assertEqual({u["target-branch"] for u in dep}, {"develop"})
        setup = (T / "deploy/SETUP.md").read_text()
        for marker in ("### 5C.", "ec2:SourceInstanceARN", "HTTP 422", "target-branch: develop"):
            self.assertIn(marker, setup)

    def test_oidc_repository_parameter_accepts_immutable_subjects_only_in_valid_shape(self):
        for f in ("app-shared.cfn.yml", "app-env.cfn.yml"):
            pat = yaml.load((T / "aws" / f).read_text(), Loader=_CfnLoader)["Parameters"]["GitHubRepo"]["AllowedPattern"]
            for ok in ("owner/repo", "owner@42318635/repo@1348262418"):
                self.assertRegex(ok, pat, f)
            for bad in ("owner/*", "owner/repo:ref", "a b/c", "owner@x/repo"):
                self.assertNotRegex(bad, pat, f)
        self.assertIn("sub_claim_prefix", (T / "deploy/SETUP.md").read_text())

    def test_scripts_are_strict_and_executable(self):
        for s in ("release.sh", "deploy.sh", "bootstrap.sh"):
            p = T / "deploy" / s; text = p.read_text()
            with self.subTest(script=s):
                self.assertTrue(text.startswith("#!/usr/bin/env bash")); self.assertIn("set -euo pipefail", text)
                self.assertTrue(p.stat().st_mode & 0o111, f"{s} must be executable in git")

    def test_ci_checks_destructive_migrations_on_pull_requests_only_and_without_injection(self):
        ci = yaml.safe_load((WF / "ci.yml").read_text())
        steps = ci["jobs"]["quality"]["steps"]
        step = next(s for s in steps if "xpand and contract" in s.get("name", ""))
        self.assertEqual(step["if"], "github.event_name == 'pull_request'")
        self.assertEqual(step["env"], {"BASE_REF": "${{ github.base_ref }}"})
        self.assertNotIn("${{", step["run"], "untrusted values reach run: only through env:")
        self.assertIn("deploy/check-migrations.php", step["run"])
        larastan = next(i for i, s in enumerate(steps) if s.get("name", "").startswith("Static analysis"))
        self.assertLess(steps.index(step), larastan)
        self.assertTrue((T / "deploy/check-migrations.php").read_text().startswith("<?php"))

    def test_larastan_result_cache_is_pinned_and_not_keyed_on_untrusted_input(self):
        ci = yaml.safe_load((WF / "ci.yml").read_text())
        cache = next(s for s in ci["jobs"]["quality"]["steps"] if s.get("name") == "Larastan result cache")
        self.assertRegex(cache["uses"], r"^actions/cache@[0-9a-f]{40}$")
        self.assertNotIn("github.head_ref", cache["with"]["key"] + cache["with"]["restore-keys"])
        self.assertNotIn("secrets.", cache["with"]["key"])
