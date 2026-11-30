"""Security invariants of skills/ec2-cicd/templates/host (no Docker needed)."""
import re, subprocess, tempfile, unittest
import yaml
from common import ROOT
from ec2_cicd.test_templates import _CfnLoader

H = ROOT / "skills/ec2-cicd/templates/host"

def load(name):
    return yaml.load((H / name).read_text(), Loader=_CfnLoader)

def user_data():
    """The first-boot script as the instance receives it (CloudFormation variables filled in)."""
    block = load("hardened-host.cfn.yml")["Resources"]["Instance"]["Properties"]["UserData"]["Fn::Base64"]
    return block.replace("${Proxy}", "apache")

class HardenedHostTests(unittest.TestCase):
    def setUp(self):
        self.res = load("hardened-host.cfn.yml")["Resources"]

    def test_only_web_ports_are_open_inbound(self):
        ingress = self.res["SecurityGroup"]["Properties"]["SecurityGroupIngress"]
        self.assertEqual(sorted((r["FromPort"], r["ToPort"]) for r in ingress), [(80, 80), (443, 443)])

    def test_outbound_is_restricted_and_databases_stay_in_the_vpc(self):
        egress = self.res["SecurityGroup"]["Properties"]["SecurityGroupEgress"]
        self.assertTrue(egress, "without egress rules EC2 allows everything")
        self.assertTrue(all(r["IpProtocol"] == "tcp" and r["FromPort"] == r["ToPort"] for r in egress))
        public = {r["FromPort"] for r in egress if r["CidrIp"] == "0.0.0.0/0"}
        self.assertEqual(public, {80, 443, 587})

    def test_rules_have_no_stray_keys(self):   # an unquoted comma in a flow mapping creates one
        props = self.res["SecurityGroup"]["Properties"]
        for rule in props["SecurityGroupIngress"] + props["SecurityGroupEgress"]:
            with self.subTest(rule=rule):
                self.assertEqual(set(rule), {"IpProtocol", "FromPort", "ToPort", "CidrIp", "Description"})

    def test_role_cannot_read_parameters_and_has_no_managed_policy(self):
        role = self.res["Role"]["Properties"]
        self.assertNotIn("ManagedPolicyArns", role)
        actions = [a for p in role["Policies"] for s in p["PolicyDocument"]["Statement"] for a in s["Action"]]
        for a in actions:
            with self.subTest(action=a):
                self.assertRegex(a, r"^(ssm|ssmmessages|ec2messages):[A-Za-z]+$")
                self.assertFalse(a.startswith("ssm:GetParameter"))

    def test_metadata_disk_and_deletion_protections(self):
        props = self.res["Instance"]["Properties"]
        self.assertEqual(props["MetadataOptions"]["HttpTokens"], "required")
        self.assertEqual(props["MetadataOptions"]["HttpPutResponseHopLimit"], ["ContainersUseRole", 2, 1])
        self.assertTrue(all(m["Ebs"]["Encrypted"] for m in props["BlockDeviceMappings"]))
        self.assertTrue(props["DisableApiTermination"])
        self.assertNotIn("KeyName", props)
        self.assertEqual(self.res["Instance"]["DeletionPolicy"], "Retain")
        params = load("hardened-host.cfn.yml")["Parameters"]
        self.assertEqual(params["ContainerRoleAccess"]["Default"], "blocked")

    def test_first_boot_script(self):
        script = user_data()
        self.assertNotIn("${", script, "unresolved CloudFormation variable")
        self.assertLess(len(script.encode()), 16000)
        with tempfile.NamedTemporaryFile("w", suffix=".sh") as f:
            f.write(script); f.flush()
            subprocess.run(["bash", "-n", f.name], check=True)
        for needed in ["set -euo pipefail", "systemctl mask ssh.socket ssh.service", "--uid-owner 0 -j REJECT",
                       "noexec", "unattended-upgrades", "/var/lib/host-ready"]:
            self.assertIn(needed, script)

class AccountAlertTests(unittest.TestCase):
    def test_high_findings_reach_a_confirmed_topic(self):
        doc = load("account-alerts.cfn.yml"); res = doc["Resources"]
        self.assertEqual(res["AlertEmailSubscription"]["Properties"]["Protocol"], "email")
        rule = res["GuardDutyRule"]["Properties"]
        self.assertEqual(rule["State"], "ENABLED")
        self.assertEqual(rule["EventPattern"]["source"], ["aws.guardduty"])
        self.assertEqual(rule["EventPattern"]["detail"]["severity"], [{"numeric": [">=", 7]}])   # a number, not text
        statement = res["AlertTopicPolicy"]["Properties"]["PolicyDocument"]["Statement"][0]
        self.assertEqual(sorted(statement["Principal"]["Service"]), ["cloudwatch.amazonaws.com", "events.amazonaws.com"])
        self.assertEqual(statement["Action"], "sns:Publish")

if __name__ == "__main__":
    unittest.main()
