#!/usr/bin/env bash
# =============================================================================
# deploy.sh — blue/green, zero-downtime switch for one app on one host.
# Shipped INSIDE the release bundle (versioned with the app), executed as root
# by /usr/local/sbin/<app>-release, never by hand. Same script for staging and
# production: staging exercises the exact production deploy path.
#
#   stateful deps up → migrate (one-off, BEFORE the switch: migrations must be
#   backward-compatible with the release still serving traffic) → start idle
#   slot → health check → proxy configtest + graceful reload → stop old slot →
#   post-deploy commands → recreate workers.
#
# Any failure before the proxy switch leaves the current slot serving traffic.
# Inputs (exported by release.sh): APP ENV_NAME IMAGE IMAGE_TAG ENV_FILE STATE_DIR
#   BLUE_PORT GREEN_PORT PROXY UPSTREAM_FILE MIGRATE COMPOSE_PROJECT
# Project settings: deploy.env next to this file.
# =============================================================================
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=deploy.env
. "$HERE/deploy.env"
: "${APP:?}" "${IMAGE:?}" "${IMAGE_TAG:?}" "${ENV_FILE:?}" "${STATE_DIR:?}" "${BLUE_PORT:?}" "${GREEN_PORT:?}"
: "${PROXY:?}" "${UPSTREAM_FILE:?}" "${MIGRATE:=false}" "${COMPOSE_PROJECT:?}"
: "${HEALTH_PATH:=/up}" "${HEALTH_TIMEOUT:=120}" "${DRAIN_SECONDS:=10}" "${STATEFUL_SERVICES:=}" "${WORKER_SERVICES:=}"
: "${SMOKE_PATHS:=}" "${RUNTIME_USER=www-data}" "${ENV_CONTAINER_PATH:=/var/www/html/.env}"
: "${MIGRATE_CMD=php artisan migrate --force}" "${MIGRATE_RUN_ARGS:=}"   # `=` not `:=`: MIGRATE_CMD="" is valid
: "${KEEP_IMAGES:=3}"
[[ "$KEEP_IMAGES" =~ ^[0-9]+$ ]] || KEEP_IMAGES=3
export IMAGE IMAGE_TAG ENV_FILE BLUE_PORT GREEN_PORT

# --env-file: `${DB_PASSWORD}`-style interpolation in docker-compose.yml resolves from the
# rendered .env (the bundle dir has none). Values are single-quoted, i.e. literal for compose.
COMPOSE=(docker compose -p "$COMPOSE_PROJECT" --env-file "$ENV_FILE" -f "$HERE/docker-compose.yml")
log()  { echo "[$(date -u '+%H:%M:%SZ')] → $*"; }
warn() { echo "[$(date -u '+%H:%M:%SZ')] ⚠ $*"; }
die()  { echo "[$(date -u '+%H:%M:%SZ')] ✗ $*" >&2; exit 1; }

"${COMPOSE[@]}" config -q || die "docker-compose.yml is invalid for this release"

# One topology for every environment, but an environment may get a service from outside (production database on
# RDS while staging runs it in a container): the app's secrets then hold EXTERNAL_SERVICES="postgres" and that
# service is not started here. Read, never sourced: the file holds secrets and arbitrary values.
EXTERNAL="$(sed -nE "s/^EXTERNAL_SERVICES=['\"]?([^'\"]*)['\"]?[[:space:]]*\$/\1/p" "$ENV_FILE" 2>/dev/null | tail -n 1)"
[[ "$EXTERNAL" =~ ^[A-Za-z0-9_\ -]*$ ]] || die "EXTERNAL_SERVICES: service names separated by spaces"
if [ -n "${EXTERNAL// /}" ]; then
  for service in $EXTERNAL; do   # a typo would silently start a local database next to the real one
    [[ " $STATEFUL_SERVICES " == *" $service "* ]] || die "EXTERNAL_SERVICES names '$service', which is not in STATEFUL_SERVICES"
  done
  local_services=""
  for service in $STATEFUL_SERVICES; do
    if [[ " $EXTERNAL " == *" $service "* ]]; then log "$service is external in this environment: not started here"
    else local_services="${local_services:+$local_services }$service"; fi
  done
  STATEFUL_SERVICES="$local_services"
fi

if [ -n "$STATEFUL_SERVICES" ]; then
  log "stateful services up (never recreated by a deploy): $STATEFUL_SERVICES"
  # --no-recreate: a moved image tag on the host (another app pulled postgres:16-alpine…) or a config
  # edit would otherwise restart the database/cache — and lose a non-persistent Redis. Upgrading them is a
  # deliberate manual operation. Missing services are still created, stopped ones started.
  # shellcheck disable=SC2086
  "${COMPOSE[@]}" up -d --wait --no-recreate $STATEFUL_SERVICES
fi

if [ "$MIGRATE" = true ] && [ -z "$MIGRATE_CMD$MIGRATE_RUN_ARGS" ]; then
  # without a command, `compose run` would start the web server and never return
  log "no migration command configured — nothing to migrate"
elif [ "$MIGRATE" = true ]; then
  log "migrations (one-off, pre-switch)…"
  # shellcheck disable=SC2086
  "${COMPOSE[@]}" run --rm --no-deps $MIGRATE_RUN_ARGS app-blue $MIGRATE_CMD || die "migration failed — aborted, current release untouched"
else
  log "migrations skipped (MIGRATE=$MIGRATE)"
fi

ACTIVE="$(cat "$STATE_DIR/active_slot" 2>/dev/null || echo green)"   # first deploy lands on blue
if [ "$ACTIVE" = blue ]; then IDLE=green; PORT=$GREEN_PORT; else IDLE=blue; PORT=$BLUE_PORT; fi
IDLE_SVC="app-$IDLE"; OLD_SVC="app-$ACTIVE"

log "starting $IDLE_SVC on 127.0.0.1:$PORT…"
"${COMPOSE[@]}" up -d --force-recreate --no-deps "$IDLE_SVC"

log "health check http://127.0.0.1:$PORT$HEALTH_PATH (${HEALTH_TIMEOUT}s)…"
ok="" deadline=$(( $(date +%s) + HEALTH_TIMEOUT ))
while [ "$(date +%s)" -lt "$deadline" ]; do
  if curl -fsS -o /dev/null --max-time 5 "http://127.0.0.1:$PORT$HEALTH_PATH"; then ok=1; break; fi
  sleep 3
done
if [ -z "$ok" ]; then
  "${COMPOSE[@]}" logs --no-color --tail 60 "$IDLE_SVC" || true
  "${COMPOSE[@]}" stop "$IDLE_SVC" >/dev/null 2>&1 || true
  die "$IDLE_SVC failed its health check — aborted, $OLD_SVC still serving traffic"
fi

# A framework health route can answer 200 while every real request fails: check what it does not.
abort_idle() { "${COMPOSE[@]}" logs --no-color --tail 60 "$IDLE_SVC" || true
               "${COMPOSE[@]}" stop "$IDLE_SVC" >/dev/null 2>&1 || true
               die "$1 — aborted, $OLD_SVC still serving traffic"; }
if [ -n "$RUNTIME_USER" ]; then
  "${COMPOSE[@]}" exec -T -u "$RUNTIME_USER" "$IDLE_SVC" test -r "$ENV_CONTAINER_PATH" \
    || abort_idle "$ENV_CONTAINER_PATH is not readable by '$RUNTIME_USER' in $IDLE_SVC (check ENV_FILE_GID in the host config)"
fi
for path in $SMOKE_PATHS; do
  code="$(curl -sS -o /dev/null --max-time 20 -H 'Accept: application/json' -w '%{http_code}' "http://127.0.0.1:$PORT$path" || true)"
  [[ "$code" =~ ^2[0-9][0-9]$ ]] || abort_idle "smoke check $path answered '$code'"
  log "smoke check $path → $code"
done

log "switching $PROXY upstream → :$PORT ($IDLE)"
backup="$(mktemp)"; cp -f "$UPSTREAM_FILE" "$backup" 2>/dev/null || : > "$backup"
case "$PROXY" in
  apache)
    cat > "$UPSTREAM_FILE" <<EOF
# Managed by deploy.sh ($APP/$ENV_NAME) — do not edit. Active slot: $IDLE
ProxyPass        / http://127.0.0.1:$PORT/ retry=0
ProxyPassReverse / http://127.0.0.1:$PORT/
EOF
    if apache2ctl configtest >/dev/null 2>&1; then apache2ctl -k graceful
    else cp -f "$backup" "$UPSTREAM_FILE"; die "apache configtest failed — upstream restored, traffic NOT switched"; fi ;;
  nginx)
    cat > "$UPSTREAM_FILE" <<EOF
# Managed by deploy.sh ($APP/$ENV_NAME) — do not edit. Active slot: $IDLE
server 127.0.0.1:$PORT;
EOF
    if nginx -t >/dev/null 2>&1; then nginx -s reload
    else cp -f "$backup" "$UPSTREAM_FILE"; die "nginx -t failed — upstream restored, traffic NOT switched"; fi ;;
  *) die "PROXY must be apache|nginx";;
esac
rm -f "$backup"

echo "$IDLE" > "$STATE_DIR/active_slot"
cur="$(cat "$STATE_DIR/current_tag" 2>/dev/null || true)"
if [ -n "$cur" ] && [ "$cur" != "$IMAGE_TAG" ]; then echo "$cur" > "$STATE_DIR/previous_tag"; fi
echo "$IMAGE_TAG" > "$STATE_DIR/current_tag"
log "✓ traffic on $IDLE (:$PORT)"

sleep "$DRAIN_SECONDS"   # let in-flight requests on the old slot finish
"${COMPOSE[@]}" stop "$OLD_SVC" >/dev/null 2>&1 || true

if declare -p POST_DEPLOY >/dev/null 2>&1; then
  for cmd in "${POST_DEPLOY[@]}"; do
    log "post-deploy: $cmd"
    # shellcheck disable=SC2086
    "${COMPOSE[@]}" exec -T "$IDLE_SVC" $cmd || warn "post-deploy command failed (non-fatal): $cmd"
  done
fi

# Pause: `touch $STATE_DIR/workers_paused` on the host keeps queue workers and the scheduler of this
# environment OFF across deploys and rollbacks (two installations on one database would run every job twice).
# Remove the file and deploy again to start them.
if [ -n "$WORKER_SERVICES" ]; then
  if [ -e "$STATE_DIR/workers_paused" ]; then
    warn "workers PAUSED ($STATE_DIR/workers_paused): not started — $WORKER_SERVICES"
    # shellcheck disable=SC2086
    "${COMPOSE[@]}" stop $WORKER_SERVICES || die "could not stop the paused workers — check them on the host NOW"
  else
    log "recreating workers: $WORKER_SERVICES"
    # shellcheck disable=SC2086
    "${COMPOSE[@]}" up -d --force-recreate --no-deps $WORKER_SERVICES
  fi
fi

# Every release leaves a tagged image behind; `image prune` alone never removes them and the disk fills up.
# Only THIS image repository: the newest $KEEP_IMAGES stay, plus the current and previous release of every
# environment on the host. No --force: docker keeps what a container still uses. A rollback to a removed
# image pulls it from the registry again.
prune_old_images() {
  local keep tag
  keep="$(cat "$STATE_DIR"/current_tag "$STATE_DIR"/previous_tag \
              "$STATE_DIR"/../../*/state/current_tag "$STATE_DIR"/../../*/state/previous_tag 2>/dev/null || true)"
  docker images "$IMAGE" --format '{{.CreatedAt}}|{{.Tag}}' 2>/dev/null | sort -r | cut -d'|' -f2 \
    | grep -E '^[0-9a-f]{40}$' | tail -n "+$((KEEP_IMAGES + 1))" \
    | while read -r tag; do
        if grep -qxF "$tag" <<<"$keep"; then continue; fi
        docker rmi "$IMAGE:$tag" >/dev/null 2>&1 || continue
        docker rmi "$IMAGE:release-$tag" >/dev/null 2>&1 || true
        log "removed old image ${tag:0:7}"
      done || true
}
prune_old_images
docker image prune -f >/dev/null 2>&1 || true
log "━━ done: $APP/$ENV_NAME $IMAGE_TAG on $IDLE ━━"
