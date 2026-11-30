# Hardened host + account alerts

Two CloudFormation templates a human deploys (CloudShell or console). The agent never runs them.

| File | What it creates |
|---|---|
| `account-alerts.cfn.yml` | E-mail alert for every GuardDuty finding of severity 7 or more |
| `hardened-host.cfn.yml` | One EC2 host: own role, no SSH, 80/443 in, limited ports out, IMDSv2, encrypted disk, off-host logs, daily snapshots, alarms |

## What it protects against

| Weakness on a shared host | Control here | Limit |
|---|---|---|
| One role shared by every app | A role per host, no permission until an app stack adds it | Several apps on one host still share its role |
| Role credentials readable from any container | Hop limit 1 | `ContainerRoleAccess=allowed` removes this: one app per host |
| Any local process reading role credentials | iptables rule: root only | A root compromise bypasses it |
| `AmazonSSMManagedInstanceCore` reads all parameters | Inline agent policy without `ssm:GetParameter` | App stacks grant `GetParametersByPath` on their own path |
| SSH keys | No port 22, sshd masked | Whoever may start an SSM session is root: restrict it in IAM |
| App user with sudo and Docker | Default account stripped | Run apps in containers or as dedicated users |
| Free outbound traffic | Ports 443, 80, one SMTP port, VPC databases only | **Anything over 443 passes**: downloads, mining pools, exfiltration |
| Execution from `/dev/shm` | `noexec` | A speed bump, not a barrier |
| Unpatched OS | Unattended security upgrades | Application dependencies are the pipeline's job |
| Logs erased by an intruder | Shipped to CloudWatch, append-only for the host | Lines not yet sent, or written after the agent is stopped, are lost |
| Disk loss or sabotage | Daily snapshots | Same account: an account intruder can delete them (enable snapshot lock or copy elsewhere) |
| Nobody watching | GuardDuty e-mails, runtime agent (section 1), CPU and status alarms | Someone must own the mailbox |

## Against a typical web intrusion (vulnerable app, then theft and mining)

| Attacker step | Stopped by this host? |
|---|---|
| Exploit the application | **No.** Only patching does; use the pipeline gates (`templates/nextjs` for Next.js) |
| Read other applications' secrets | Only if each app is isolated in its own container or user |
| Take the instance role credentials | Yes for non-root processes and containers (hop limit 1) |
| Download tools over HTTPS | No |
| Send data to unusual ports | Yes |
| Mine over port 443 | No: detected by the runtime agent, sometimes by the CPU alarm |
| Persist with root | No: rebuild the host |

## 1. Alerts (do this first, it needs no server)

    aws guardduty list-detectors      # must return one ID; if empty, enable GuardDuty first
    aws cloudformation deploy --stack-name security-alerts \
      --template-file account-alerts.cfn.yml --parameter-overrides AlertEmail=<team mailbox>

Findings are regional: deploy the stack in **every region you use**, and check that GuardDuty is enabled in each.

Turn on process-level detection (billed per vCPU; it is what notices a miner or a reverse shell):

    aws guardduty update-detector --detector-id <ID> --features \
      '[{"Name":"RUNTIME_MONITORING","Status":"ENABLED","AdditionalConfiguration":[{"Name":"EC2_AGENT_MANAGEMENT","Status":"ENABLED"}]}]'

Click the confirmation link in the e-mail, then test:

    aws guardduty create-sample-findings --detector-id <ID> --finding-types 'UnauthorizedAccess:EC2/TorClient'

An e-mail must arrive within a few minutes. Archive the sample finding afterwards.

## 2. Host

Pick a public subnet and read the VPC CIDR:

    aws ec2 describe-subnets --filters Name=map-public-ip-on-launch,Values=true \
      --query 'Subnets[].[VpcId,SubnetId,AvailabilityZone]' --output table
    aws ec2 describe-vpcs --query 'Vpcs[].[VpcId,CidrBlock]' --output table

    TOPIC=$(aws cloudformation describe-stacks --stack-name security-alerts \
      --query 'Stacks[0].Outputs[?OutputKey==`AlertTopicArn`].OutputValue' --output text)
    aws cloudformation deploy --stack-name host-<name> --template-file hardened-host.cfn.yml \
      --capabilities CAPABILITY_NAMED_IAM --parameter-overrides \
      HostName=<name> VpcId=<vpc> SubnetId=<subnet> VpcCidr=<cidr> AlertTopicArn=$TOPIC

Databases: allow the new security group on the database security group (never `0.0.0.0/0`).

**Do not update this stack casually**: a newer Ubuntu image would replace the instance (the old one is retained,
and termination protection stays on). Build a new stack instead.

## 3. Acceptance — every line must pass before DNS or secrets

Wait five minutes, then `aws ssm start-session --target <InstanceId>`:

    cat /var/lib/host-ready                                  # a date
    systemctl is-active ssh                                  # inactive
    sudo ss -ltn | grep -c ':22 '                            # 0
    curl -s -m 3 http://169.254.169.254/ || echo blocked     # blocked (non-root)
    findmnt -no OPTIONS /dev/shm                             # contains noexec
    sudo aws ssm get-parameter --name /anything 2>&1 | grep -c AccessDenied   # 1
    systemctl is-active amazon-cloudwatch-agent              # active

From outside: only ports 80 and 443 answer. Then, from CloudShell:

    aws logs describe-log-streams --log-group-name /hosts/<name> --query 'logStreams[].logStreamName'
    aws guardduty list-coverage --detector-id <ID>     # this instance: HEALTHY
    aws ec2 describe-snapshots --owner-ids self --filters Name=tag:Backup,Values=<name>   # next day: one snapshot

An agent shown unhealthy usually means the running kernel is not supported yet: fix it before going live.

## 4. Then, per application

1. **Moving an app from another host: remove its tag there first.** The pipeline sends each release to *every*
   instance carrying `Deploy-<app>-<env>=true`, secrets included.

       aws ec2 delete-tags --resources <old-instance> --tags Key=Deploy-<app>-<env>

   Then `aws/app-env.cfn.yml` with `InstanceRoleName=<RoleName output>` (an existing stack is updated, which also
   removes the permission from the old role), tag the new instance, and check the list holds **only** it:

       aws ec2 describe-instances --filters Name=tag:Deploy-<app>-<env>,Values=true \
         --query 'Reservations[].Instances[].InstanceId'
2. **New** secrets in SSM Parameter Store. Copy nothing from a host that was or may have been compromised.
3. `deploy/bootstrap.sh` (see `SETUP.md`), TLS with `certbot`, deploy through the pipeline.
4. DNS last.

## Not covered

WAF, outbound domain filtering, database dumps and restore drills, snapshot immutability, S3 data-event logging,
a second approver, and one AWS account per sensitive system.
