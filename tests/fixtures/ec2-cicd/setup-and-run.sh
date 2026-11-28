#!/usr/bin/env bash
# Runs inside the harness container as root:
#   1. builds a release bundle from the real templates (/tpl = skills/ec2-cicd/templates/deploy),
#   2. bootstraps app "demo-api"/staging with the REAL bootstrap.sh (SSM mode, nginx, ECR),
#   3. runs the scenario given as $1 (bash), then copies observable state to /out.
set -uo pipefail
mkdir -p /work /bundle /out
: > /work/calls.log
cp /tpl/deploy.sh /tpl/docker-compose.yml /bundle/
sed -e 's/__STATEFUL_SERVICES__//' -e 's/__WORKER_SERVICES__/worker scheduler/' -e 's#__SMOKE_PATHS__#/api/ping#' \
    -e 's/^HEALTH_TIMEOUT=.*/HEALTH_TIMEOUT=4/' -e 's/^DRAIN_SECONDS=.*/DRAIN_SECONDS=0/' /tpl/deploy.env > /bundle/deploy.env
cat > /work/ssm.json <<'JSON'
{"Parameters":[
 {"Name":"/demo-api/staging/APP_KEY","Value":"base64:c3R1Yi1rZXk="},
 {"Name":"/demo-api/staging/DB_PASSWORD","Value":"p@ss$word with spaces"},
 {"Name":"/demo-api/staging/bad-key","Value":"ignored"}
]}
JSON
mkdir -p /etc/nginx
/tpl/bootstrap.sh --app demo-api --env staging --mode ssm --registry ecr \
  --image-repo 123456789012.dkr.ecr.eu-west-3.amazonaws.com/demo-api --region eu-west-3 \
  --proxy nginx --blue-port 18091 --green-port 18092 > /out/bootstrap.log 2>&1
echo "bootstrap_rc=$?" > /out/rc

R=/usr/local/sbin/demo-api-release
A=1111111111111111111111111111111111111111
B=2222222222222222222222222222222222222222
export R A B
bash -c "$1" > /out/scenario.log 2>&1
echo "scenario_rc=$?" >> /out/rc

S=/opt/demo-api/staging
for f in active_slot current_tag previous_tag deployments.jsonl; do cp "$S/state/$f" "/out/$f" 2>/dev/null || true; done
cp /etc/demo-api/staging-upstream.conf /out/upstream.conf 2>/dev/null || true
cp /etc/demo-api/staging.conf /out/host.conf 2>/dev/null || true
[ -f "$S/shared/.env" ] && { cp "$S/shared/.env" /out/env; stat -c '%a %u %g' "$S/shared/.env" > /out/env.stat; }
ls -1 "$S/releases" > /out/releases 2>/dev/null || true
cp /work/calls.log /out/calls.log
chmod -R a+rwX /out
