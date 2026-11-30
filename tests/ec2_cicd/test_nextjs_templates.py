"""Security invariants of skills/ec2-cicd/templates/nextjs (no Docker needed)."""
import re, unittest
import yaml
from common import ROOT

N = ROOT / "skills/ec2-cicd/templates/nextjs"

class NextProfileTests(unittest.TestCase):
    def test_container_is_locked_down(self):
        compose = yaml.safe_load((N / "docker-compose.yml").read_text())
        self.assertEqual(sorted(compose["services"]), ["app-blue", "app-green"])
        for name, svc in compose["services"].items():
            with self.subTest(service=name):
                self.assertTrue(svc["read_only"])
                self.assertEqual(svc["cap_drop"], ["ALL"])
                self.assertIn("no-new-privileges:true", svc["security_opt"])
                self.assertNotIn("volumes", svc)   # no host path, no Docker socket
                self.assertTrue(all("noexec" in mount for mount in svc["tmpfs"]))
                self.assertTrue(svc["ports"][0].startswith("127.0.0.1:"))
                self.assertFalse(svc["user"].startswith("0"))

    def test_image_runs_no_install_script_and_is_not_root(self):
        text = (N / "Dockerfile").read_text()
        for base in re.findall(r"^FROM (\S+)", text, re.M):
            self.assertRegex(base, r"@sha256:[0-9a-f]{64}$")
        self.assertIn("npm ci --ignore-scripts", text)
        self.assertEqual(re.findall(r"^USER (\S+)", text, re.M)[-1], "10001:10001")

    def test_ci_blocks_vulnerable_dependencies_daily(self):
        text = (N / "ci.yml").read_text()
        self.assertIn("npm audit --omit=dev --audit-level=high", text)
        self.assertIn("schedule:", text)
        self.assertNotIn("npm install", text)
        for ref in re.findall(r"uses:\s*([^\s#]+)", text):
            self.assertRegex(ref, r"^[\w.-]+/[\w.-]+@[0-9a-f]{40}$")

    def test_deploy_settings_fit_an_app_without_database(self):
        text = (N / "deploy.env").read_text()
        for line in ['MIGRATE_CMD=""', 'MIGRATE_RUN_ARGS=""', 'WORKER_SERVICES=""', "RUNTIME_USER="]:
            self.assertRegex(text, rf"(?m)^{re.escape(line)}$")

if __name__ == "__main__":
    unittest.main()
