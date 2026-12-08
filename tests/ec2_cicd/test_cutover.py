"""templates/cutover : bascule d'une production existante (vhosts Apache, certificats DNS-01 délégués, promotion des
paramètres SSM). Les scripts sont EXÉCUTÉS : acme/params avec de faux aws/dig/certbot, Apache sur un vrai Apache
(Docker). Ne prouve pas l'émission réelle par Let's Encrypt. Skipped explicitly without Docker unless SE_REQUIRE_DOCKER=1."""
import os, pathlib, shutil, subprocess, unittest
import yaml
from common import ROOT

CUT = ROOT / "skills/ec2-cicd/templates/cutover"
FIX = ROOT / "tests/fixtures/ec2-cicd/cutover"
DOCKER = not os.environ.get("SE_SKIP_DOCKER") and shutil.which("docker") and \
    subprocess.run(["docker", "info"], capture_output=True).returncode == 0

class _Loader(yaml.SafeLoader):
    pass
_Loader.add_multi_constructor("!", lambda loader, suffix, node:
    loader.construct_scalar(node) if isinstance(node, yaml.ScalarNode)
    else loader.construct_sequence(node) if isinstance(node, yaml.SequenceNode) else loader.construct_mapping(node))


class CutoverStaticTests(unittest.TestCase):
    def test_expected_files_and_scripts_are_strict_and_executable(self):
        for name in ("apache-vhosts.sh", "acme-dns-hook.sh", "issue-certs.sh", "promote-params.sh"):
            p = CUT / name
            with self.subTest(script=name):
                self.assertTrue(p.is_file(), name)
                text = p.read_text()
                self.assertTrue(text.startswith("#!/usr/bin/env bash"))
                self.assertRegex(text, r"\nset -[eu]*o pipefail|\nset -uo pipefail|\nset -euo pipefail")
                self.assertTrue(p.stat().st_mode & 0o111, f"{name} must be executable in git")
        self.assertTrue((CUT / "acme-dns.cfn.yml").is_file())

    def test_acme_policy_is_least_privilege(self):
        doc = yaml.load((CUT / "acme-dns.cfn.yml").read_text(), Loader=_Loader)
        stmts = doc["Resources"]["AcmeDnsPolicy"]["Properties"]["PolicyDocument"]["Statement"]
        self.assertEqual(doc["Resources"]["AcmeDnsPolicy"]["Type"], "AWS::IAM::RolePolicy")
        self.assertEqual(sorted(s["Action"] for s in stmts), ["route53:ChangeResourceRecordSets", "route53:GetChange"])
        write = next(s for s in stmts if s["Action"] == "route53:ChangeResourceRecordSets")
        self.assertIn("hostedzone/", write["Resource"], "scoped to one hosted zone, never *")
        cond = write["Condition"]["ForAllValues:StringEquals"]
        self.assertEqual(cond["route53:ChangeResourceRecordSetsRecordTypes"], ["TXT"])
        self.assertEqual(sorted(cond["route53:ChangeResourceRecordSetsActions"]), ["DELETE", "UPSERT"])
        self.assertIn("route53:ChangeResourceRecordSetsNormalizedRecordNames", cond)
        for s in stmts:
            self.assertEqual(s["Effect"], "Allow"); self.assertNotEqual(s["Resource"], "*")

    def test_no_installer_hardcodes_a_real_project(self):
        for p in CUT.iterdir():
            self.assertNotRegex(p.read_text().lower(), r"boursepay|diplomatie|gouv\.ci", p.name)

    def test_vhosts_do_not_ship_an_ineffective_limit_and_redirect_to_a_fixed_host(self):
        text = (CUT / "apache-vhosts.sh").read_text()
        self.assertNotRegex(text, r"(?m)^\s*LimitRequestBody ")
        self.assertIn("RewriteRule ^/(.*)\\$ https://$host/", text, "redirect target is the configured host, never %{HTTP_HOST}")
        self.assertNotIn("%{HTTP_HOST}", text)


@unittest.skipUnless(DOCKER or os.environ.get("SE_REQUIRE_DOCKER"), "docker not available: cutover scripts NOT executed")
class CutoverRuntimeTests(unittest.TestCase):
    def test_acme_hook_issuance_and_params_promotion(self):
        r = subprocess.run(["bash", str(FIX / "test-acme-and-params.sh"), str(CUT)], capture_output=True, text=True, timeout=300)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        self.assertIn("TOUS LES CONTRÔLES PASSENT", r.stdout)
        self.assertNotIn("ECHEC", r.stdout)

    def test_apache_vhost_installer_on_a_real_apache(self):
        r = subprocess.run(["docker", "run", "--rm", "-v", f"{CUT}:/tpl:ro", "-v", f"{FIX / 'test-apache-vhosts.sh'}:/t.sh:ro",
                            "debian:bookworm-slim", "bash", "/t.sh"], capture_output=True, text=True, timeout=600)
        if r.returncode == 2 and "installation impossible" in r.stdout:
            self.skipTest("apt-get unavailable in the container (no network): Apache installer NOT executed")
        self.assertEqual(r.returncode, 0, r.stdout[-3000:] + r.stderr[-1000:])
        self.assertIn("TOUS LES CONTRÔLES PASSENT", r.stdout)
        self.assertNotIn("ECHEC", r.stdout)


if __name__ == "__main__":
    unittest.main()
