#!/usr/bin/env bash
# validate.sh <project-dir> — static acceptance checks of a generated ec2-cicd setup.
# Every tool runs in a digest-pinned container (nothing installed on the host).
# Exit 0 only if every check passes; each check prints its own verdict.
set -uo pipefail
P="$(cd "${1:?usage: validate.sh <project-dir>}" && pwd)"
ACTIONLINT=rhysd/actionlint:1.7.12@sha256:b1934ee5f1c509618f2508e6eb47ee0d3520686341fec936f3b79331f9315667
SHELLCHECK=koalaman/shellcheck:v0.11.0@sha256:61862eba1fcf09a484ebcc6feea46f1782532571a34ed51fedf90dd25f925a8d
PHP=php@sha256:d64c04fbee7a93c48226fe40380b5e121856d90739dadb7c74574f9995338700   # php:8.4-cli-alpine
fail=0
check() { if [ "$2" = 0 ]; then echo "PASS  $1"; else echo "FAIL  $1"; fail=1; fi; }

# Only the files this skill generates (an older deploy/ subfolder may have its own placeholders).
GENERATED=()
for f in ci.yml _release.yml deploy-staging.yml deploy-production.yml rollback.yml; do GENERATED+=("$P/.github/workflows/$f"); done
for f in release.sh deploy.sh deploy.env bootstrap.sh docker-compose.yml Dockerfile.release SETUP.md; do GENERATED+=("$P/deploy/$f"); done
[ -d "$P/deploy/aws" ] && GENERATED+=("$P"/deploy/aws/*.cfn.yml)
grep -nE '__[A-Z][A-Z0-9_]+__' "${GENERATED[@]}" 2>/dev/null; r=$?
check "no unfilled __PLACEHOLDER__ in generated files" "$([ $r = 1 ] && echo 0 || echo 1)"

for f in ci.yml _release.yml deploy-staging.yml deploy-production.yml rollback.yml; do
  [ -f "$P/.github/workflows/$f" ] || { echo "      missing .github/workflows/$f"; fail=1; }
done
for f in release.sh deploy.sh deploy.env bootstrap.sh docker-compose.yml Dockerfile.release SETUP.md; do
  [ -f "$P/deploy/$f" ] || { echo "      missing deploy/$f"; fail=1; }
done

docker run --rm -v "$P:/repo:ro" -w /repo "$ACTIONLINT" -color=false; check "actionlint (workflows + embedded shellcheck)" $?

docker run --rm -v "$P/deploy:/mnt:ro" -w /mnt "$SHELLCHECK" -x -S style release.sh deploy.sh bootstrap.sh
check "shellcheck deploy/*.sh" $?

# Optional files of the production cutover (templates/cutover, templates/deploy/check-migrations.php).
if [ -d "$P/deploy/cutover" ]; then
  docker run --rm -v "$P/deploy/cutover:/mnt:ro" -w /mnt "$SHELLCHECK" -x -S style ./*.sh
  check "shellcheck deploy/cutover/*.sh" $?
fi
if [ -f "$P/deploy/check-migrations.php" ]; then
  docker run --rm -v "$P/deploy:/mnt:ro" "$PHP" php -l /mnt/check-migrations.php >/dev/null
  check "php -l deploy/check-migrations.php" $?
fi

if [ -d "$P/deploy/aws" ]; then
  docker run --rm -v "$P/deploy/aws:/cfn:ro" python:3.12-slim sh -c \
    'pip install -q --root-user-action=ignore cfn-lint==1.61.0 >/dev/null 2>&1 && cfn-lint -- /cfn/*.cfn.yml'
  check "cfn-lint deploy/aws" $?
fi

IMAGE=example.invalid/app IMAGE_TAG=0 ENV_FILE=/dev/null BLUE_PORT=18001 GREEN_PORT=18002 \
  docker compose -p validate -f "$P/deploy/docker-compose.yml" config -q
check "docker compose config (bundle topology)" $?
for s in app-blue app-green; do
  IMAGE=x IMAGE_TAG=0 ENV_FILE=/dev/null BLUE_PORT=18001 GREEN_PORT=18002 \
    docker compose -p validate -f "$P/deploy/docker-compose.yml" config --services | grep -qx "$s" \
    || { echo "      service $s missing"; fail=1; }
done

tag="ec2cicd-validate-bundle:$$"
docker build -q -f "$P/deploy/Dockerfile.release" -t "$tag" "$P/deploy" >/dev/null; r=$?
docker image rm -f "$tag" >/dev/null 2>&1 || true
check "release bundle builds" $r

grep -nEi '^\s*[A-Z_]*(PASSWORD|SECRET|TOKEN|APP_KEY)\s*=' "$P/deploy/deploy.env"; r=$?
check "no secret in deploy.env" "$([ $r = 1 ] && echo 0 || echo 1)"

if grep -rlE 'on:|push:' "$P/.github/workflows" >/dev/null 2>&1; then
  others="$(grep -lE '^\s*branches:.*\b(main|develop)\b|^\s*-\s*(main|develop)\s*$' "$P"/.github/workflows/*.yml 2>/dev/null \
            | xargs -r -n1 basename | grep -vxE 'deploy-staging.yml|deploy-production.yml' || true)"
  # Review, not fail: an old deploy workflow left in place would deploy twice; a CodeQL job on main is fine.
  if [ -n "$others" ]; then echo "WARN  other workflows trigger on main/develop — check none of them deploys: $others"; fi
fi

exit $fail
