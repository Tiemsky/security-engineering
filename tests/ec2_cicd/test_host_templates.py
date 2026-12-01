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
    return block.replace("${Proxy}", "apache").replace("${LogGroup}", "/hosts/test")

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
        self.assertEqual(public, {80, 443, "SmtpPort"})
        smtp = load("hardened-host.cfn.yml")["Parameters"]["SmtpPort"]
        self.assertEqual(smtp["AllowedValues"], ["587", "465"])

    def test_rules_have_no_stray_keys(self):   # an unquoted comma in a flow mapping creates one
        props = self.res["SecurityGroup"]["Properties"]
        for rule in props["SecurityGroupIngress"] + props["SecurityGroupEgress"]:
            with self.subTest(rule=rule):
                self.assertEqual(set(rule), {"IpProtocol", "FromPort", "ToPort", "CidrIp", "Description"})

    def test_role_cannot_read_parameters_and_has_no_managed_policy(self):
        role = self.res["Role"]["Properties"]
        self.assertNotIn("ManagedPolicyArns", role)
        policies = {p["PolicyName"]: p["PolicyDocument"]["Statement"] for p in role["Policies"]}
        self.assertEqual(set(policies), {"ssm-agent", "ship-logs"})
        actions = [a for s in policies["ssm-agent"] for a in s["Action"]]
        for a in actions:
            with self.subTest(action=a):
                self.assertRegex(a, r"^(ssm|ssmmessages|ec2messages):[A-Za-z]+$")
                self.assertFalse(a.startswith("ssm:GetParameter"))

    def test_logs_leave_the_host_append_only(self):
        [statement] = next(p for p in self.res["Role"]["Properties"]["Policies"] if p["PolicyName"] == "ship-logs")["PolicyDocument"]["Statement"]
        self.assertEqual(sorted(statement["Action"]), ["logs:CreateLogStream", "logs:DescribeLogStreams", "logs:PutLogEvents"])
        self.assertEqual(statement["Resource"], "LogGroup.Arn")
        self.assertEqual(self.res["LogGroup"]["DeletionPolicy"], "RetainExceptOnCreate")
        script = user_data()
        self.assertIn("VALIDSIG 937616F3450B7D806CBD9725D58167303B789C72", script)
        self.assertLess(script.index("VALIDSIG"), script.index('apt-get install -y "$work/'), "verify before installing")
        self.assertIn('"run_as_user": "root"', script)   # only root may reach the metadata service

    def test_package_installs_wait_for_the_lock(self):   # regression: an AWS agent held it and the first boot stopped
        script = user_data()
        self.assertIn('DPkg::Lock::Timeout "900";', script)
        self.assertLess(script.index("DPkg::Lock::Timeout"), script.index("apt-get update"))
        self.assertNotRegex(script, r"(?m)^\s*dpkg -i ")   # dpkg itself never waits

    def test_daily_snapshots_target_this_host(self):
        details = self.res["BackupPolicy"]["Properties"]["PolicyDetails"]
        tag = details["TargetTags"][0]
        self.assertIn(tag, self.res["Instance"]["Properties"]["Tags"])
        self.assertEqual(self.res["BackupPolicy"]["Properties"]["State"], "ENABLED")
        self.assertGreaterEqual(load("hardened-host.cfn.yml")["Parameters"]["BackupRetentionDays"]["MinValue"], 7)

    def test_cpu_alarm_catches_a_miner_using_half_the_host(self):
        params = load("hardened-host.cfn.yml")["Parameters"]
        self.assertLess(params["CpuAlarmPercent"]["Default"], 50)
        self.assertEqual(self.res["CpuAlarm"]["Properties"]["Threshold"], "CpuAlarmPercent")

    def test_metadata_disk_and_deletion_protections(self):
        props = self.res["Instance"]["Properties"]
        self.assertEqual(props["MetadataOptions"]["HttpTokens"], "required")
        self.assertEqual(props["MetadataOptions"]["HttpPutResponseHopLimit"], ["ContainersUseRole", 2, 1])
        self.assertTrue(all(m["Ebs"]["Encrypted"] for m in props["BlockDeviceMappings"]))
        self.assertTrue(props["DisableApiTermination"])
        self.assertNotIn("KeyName", props)
        for name in ["Instance", "Address", "LogGroup"]:   # a failed first creation must be retryable
            self.assertEqual((self.res[name]["DeletionPolicy"], self.res[name]["UpdateReplacePolicy"]), ("RetainExceptOnCreate", "Retain"))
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
