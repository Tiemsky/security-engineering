"""The release workflows fail fast, with an actionable message, when a project is not configured
(e.g. merged before deploy/SETUP.md was done). The check scripts are extracted from the YAML and EXECUTED."""
import os, re, subprocess, tempfile, unittest
import yaml
from common import ROOT

WF = ROOT / "skills/ec2-cicd/templates/github/workflows"
GOOD = {"APP_NAME": "dor-api", "AWS_REGION": "eu-west-3",
        "ECR_REPOSITORY": "123456789012.dkr.ecr.eu-west-3.amazonaws.com/dor-api",
        "AWS_BUILD_ROLE_ARN": "arn:aws:iam::123456789012:role/dor-api-gh-build",
        "AWS_DEPLOY_ROLE_ARN": "arn:aws:iam::123456789012:role/dor-api-gh-deploy-staging",
        "ENVIRONMENT": "staging"}
SSH_GOOD = {"APP_NAME": "cauris-api", "ENVIRONMENT": "production", "DEPLOY_SSH_HOST": "203.0.113.7",
            "DEPLOY_SSH_KEY": "-----BEGIN OPENSSH PRIVATE KEY-----stub", "DEPLOY_SSH_FINGERPRINT": "SHA256:abcdefghijklmnop",
            "ENV_FILE_B64": "QVBQX0tFWT1zZWNyZXQtdmFsdWUtc2hvdWxkLW5vdC1sZWFr"}

def jobs(variant):
    return yaml.safe_load((WF / f"_release.{variant}.yml").read_text())["jobs"]

def run_check(script, env):
    with tempfile.TemporaryDirectory() as d:
        summary = os.path.join(d, "summary")
        r = subprocess.run(["bash", "-e", "-c", script], capture_output=True, text=True,
                           env={"PATH": os.environ["PATH"], "GITHUB_STEP_SUMMARY": summary, **env})
        return r.returncode, r.stdout + r.stderr, (open(summary).read() if os.path.exists(summary) else "")

class PreflightStructureTests(unittest.TestCase):
    def test_every_release_job_starts_with_a_configuration_check(self):
        for v in ("ssm", "ssh"):
            for name, job in jobs(v).items():
                with self.subTest(variant=v, job=name):
                    self.assertTrue(job["steps"][0]["name"].startswith("Check pipeline configuration"), job["steps"][0]["name"])

    def test_every_variable_and_secret_a_job_uses_is_checked_first(self):
        for v in ("ssm", "ssh"):
            for name, job in jobs(v).items():
                check, rest = job["steps"][0], job["steps"][1:]
                used = set(re.findall(r"\b(vars|secrets)\.([A-Z_][A-Z0-9_]*)", yaml.safe_dump(rest) + yaml.safe_dump(job.get("env", {}))))
                checked = {(k, n) for k, n in re.findall(r"\b(vars|secrets)\.([A-Z_][A-Z0-9_]*)", yaml.safe_dump(check.get("env", {})))}
                missing = {f"{k}.{n}" for k, n in used - checked if n != "GITHUB_TOKEN"}
                with self.subTest(variant=v, job=name):
                    self.assertEqual(missing, set(), "used but not validated by the first step")

class PreflightBehaviourTests(unittest.TestCase):
    def script(self, variant, job):
        return jobs(variant)[job]["steps"][0]["run"]

    def test_ssm_build_passes_when_configured(self):
        rc, out, _ = run_check(self.script("ssm", "build"), GOOD)
        self.assertEqual(rc, 0, out); self.assertIn("configuration OK", out)

    def test_ssm_build_reports_every_missing_variable_with_where_to_set_it(self):
        rc, out, summary = run_check(self.script("ssm", "build"), {})   # the real failure: merged before SETUP.md
        self.assertNotEqual(rc, 0)
        for v in ("APP_NAME", "AWS_REGION", "ECR_REPOSITORY", "AWS_BUILD_ROLE_ARN"):
            self.assertIn(f"::error title=Missing variable {v}::", out)
        self.assertIn("deploy/SETUP.md", out); self.assertIn("Pipeline not configured", summary)

    def test_ssm_build_rejects_malformed_values_and_region_mismatch(self):
        for patch, msg in [({"AWS_REGION": "Paris"}, "Invalid variable AWS_REGION"),
                           ({"AWS_BUILD_ROLE_ARN": "dor-api-gh-build"}, "Invalid variable AWS_BUILD_ROLE_ARN"),
                           ({"ECR_REPOSITORY": "ghcr.io/owner/dor-api"}, "Invalid variable ECR_REPOSITORY"),
                           ({"AWS_REGION": "us-east-1"}, "Region mismatch")]:
            with self.subTest(patch=patch):
                rc, out, _ = run_check(self.script("ssm", "build"), {**GOOD, **patch})
                self.assertNotEqual(rc, 0); self.assertIn(msg, out)

    def test_ssm_deploy_names_the_github_environment_to_fix(self):
        env = {k: v for k, v in GOOD.items() if k != "AWS_DEPLOY_ROLE_ARN"}
        rc, out, _ = run_check(self.script("ssm", "deploy"), env)
        self.assertNotEqual(rc, 0)
        self.assertIn("Missing variable AWS_DEPLOY_ROLE_ARN", out); self.assertIn("Environments → staging", out)
        rc, out, _ = run_check(self.script("ssm", "deploy"), GOOD)
        self.assertEqual(rc, 0, out)

    def test_ssh_deploy_requires_all_secrets_and_never_prints_them(self):
        rc, out, _ = run_check(self.script("ssh", "deploy"), SSH_GOOD)
        self.assertEqual(rc, 0, out)
        for s in ("DEPLOY_SSH_HOST", "DEPLOY_SSH_KEY", "DEPLOY_SSH_FINGERPRINT", "ENV_FILE_B64"):
            with self.subTest(secret=s):
                rc, out, _ = run_check(self.script("ssh", "deploy"), {k: v for k, v in SSH_GOOD.items() if k != s})
                self.assertNotEqual(rc, 0); self.assertIn(f"Missing secret {s}", out)
                for val in (SSH_GOOD["DEPLOY_SSH_KEY"], SSH_GOOD["ENV_FILE_B64"], SSH_GOOD["DEPLOY_SSH_HOST"]):
                    self.assertNotIn(val, out)
        rc, out, _ = run_check(self.script("ssh", "deploy"), {**SSH_GOOD, "DEPLOY_SSH_FINGERPRINT": "md5:aa"})
        self.assertNotEqual(rc, 0); self.assertIn("MITM protection is mandatory", out); self.assertNotIn("md5:aa", out)

    def test_ssh_build_checks_app_name(self):
        self.assertNotEqual(run_check(self.script("ssh", "build"), {})[0], 0)
        self.assertNotEqual(run_check(self.script("ssh", "build"), {"APP_NAME": "Bad Name"})[0], 0)
        self.assertEqual(run_check(self.script("ssh", "build"), {"APP_NAME": "cauris-api"})[0], 0)
