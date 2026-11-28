#!/usr/bin/env bash
# =============================================================================
# release.sh — stable host entrypoint for one application (all environments).
#
# Installed ONCE by bootstrap.sh as /usr/local/sbin/<app>-release (root:root 0755).
# It is NOT shipped by CI: changing it means re-running bootstrap.sh on the host,
# a deliberate, reviewed action. Everything that changes per release (deploy.sh,
# docker-compose.yml, deploy.env) comes from the release bundle image instead.
#
# Callers:
#   - SSM mode : the "<app>-<env>-release" SSM document (runs as root), whose
#                parameters are already constrained by allowedPattern/allowedValues.
#   - SSH mode : the restricted "deploy" user through a sudoers entry that allows
#                ONLY this binary. Arguments are re-validated here regardless.
#
# Usage:
#   <app>-release --env staging|production --action deploy   --tag <40-hex sha> [--migrate true|false]
#   <app>-release --env staging|production --action rollback
#   <app>-release --env staging|production --action status
#   <app>-release --env staging|production --action put-env   < dotenv   (ENV_SOURCE=file only)
#   GHCR registry: the pull token is read from stdin with --registry-token-stdin.
#
# Host config: /etc/<app>/<env>.conf (written by bootstrap.sh, root-owned, 0644).
# Secrets never transit through arguments, logs or this script's output.
# =============================================================================
set -euo pipefail
umask 077
# /snap/bin: Ubuntu installs the AWS CLI (and the SSM agent) as snaps; without it `aws` is not found.
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin

log()  { echo "[$(date -u '+%H:%M:%SZ')] → $*"; }
die()  { echo "[$(date -u '+%H:%M:%SZ')] ✗ $*" >&2; exit 1; }

APP_NAME="$(basename "$0" -release)"
[[ "$APP_NAME" =~ ^[a-z][a-z0-9-]{1,40}$ ]] || die "invalid app name derived from $0"
[ "$(id -u)" = 0 ] || die "must run as root (SSM document or sudo)"

ENV_NAME="" ACTION="" TAG="" MIGRATE_ARG="false" TOKEN_STDIN=0 ACTOR="${RELEASE_ACTOR:-unknown}"
while [ $# -gt 0 ]; do
  case "$1" in
    --env) ENV_NAME="${2:-}"; shift 2;;
    --action) ACTION="${2:-}"; shift 2;;
    --tag) TAG="${2:-}"; shift 2;;
    --migrate) MIGRATE_ARG="${2:-}"; shift 2;;
    --actor) ACTOR="${2:-}"; shift 2;;
    --registry-token-stdin) TOKEN_STDIN=1; shift;;
    *) die "unknown argument: $1";;
  esac
done

[[ "$ENV_NAME" =~ ^(staging|production)$ ]] || die "--env must be staging|production"
[[ "$ACTION" =~ ^(deploy|rollback|status|put-env)$ ]] || die "--action must be deploy|rollback|status|put-env"
[[ "$MIGRATE_ARG" =~ ^(true|false)$ ]] || die "--migrate must be true|false"
[[ "$ACTOR" =~ ^[A-Za-z0-9._-]{1,64}$ ]] || ACTOR="unknown"
if [ "$ACTION" = deploy ]; then [[ "$TAG" =~ ^[0-9a-f]{40}$ ]] || die "--tag must be a full 40-char commit SHA"; fi

CONF="/etc/$APP_NAME/$ENV_NAME.conf"
[ -f "$CONF" ] || die "$CONF missing — run bootstrap.sh for $APP_NAME/$ENV_NAME first"
# Refuse a config anyone but root could have tampered with (it is sourced as root).
[ "$(stat -c '%u' "$CONF")" = 0 ] || die "$CONF must be owned by root"
case "$(stat -c '%a' "$CONF")" in *[2367]?|*[2367]) die "$CONF must not be group/world-writable";; esac
# shellcheck source=/dev/null
. "$CONF"
: "${REGISTRY:?}" "${IMAGE_REPO:?}" "${ENV_SOURCE:?}" "${BASE_DIR:?}" "${PROXY:?}" "${UPSTREAM_FILE:?}"
: "${BLUE_PORT:?}" "${GREEN_PORT:?}" "${KEEP_RELEASES:=5}" "${ENV_FILE_GID:=auto}" "${RUNTIME_USER:=www-data}" "${FRAMEWORK:=laravel}"
[[ "$ENV_FILE_GID" =~ ^([0-9]+|auto)$ ]] || die "ENV_FILE_GID must be a number or auto"

STATE_DIR="$BASE_DIR/state"; SHARED_DIR="$BASE_DIR/shared"; RELEASES_DIR="$BASE_DIR/releases"
ENV_FILE="$SHARED_DIR/.env"
mkdir -p "$STATE_DIR" "$SHARED_DIR" "$RELEASES_DIR"

# One operation at a time per app+env (a second call fails fast instead of racing).
exec 9>"$STATE_DIR/lock"
flock -n 9 || die "another release operation is running for $APP_NAME/$ENV_NAME"

emit_event() {  # deployment_event (contracts/deployment-event.schema.json), one JSON line per transition
  local result="$1" commit="$2"
  printf '{"schema_version":"1.0.0","event_id":"%s","event_type":"deployment","timestamp":"%s","source":{"framework":"%s","service":"%s","environment":"%s"},"retention":{"class":"standard","days":365},"redaction":{"applied":true,"policy_version":"1.0.0"},"version":"%s","commit":"%s","result":"%s","actor":{"type":"ci","id":"%s"}}\n' \
    "$(cat /proc/sys/kernel/random/uuid)" "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "$FRAMEWORK" "$APP_NAME" "$ENV_NAME" \
    "${commit:0:12}" "$commit" "$result" "$ACTOR" >> "$STATE_DIR/deployments.jsonl"
}

registry_login() {
  case "$REGISTRY" in
    ecr)
      : "${AWS_REGION:?AWS_REGION required for ECR}"
      aws ecr get-login-password --region "$AWS_REGION" | docker login --username AWS --password-stdin "${IMAGE_REPO%%/*}" >/dev/null ;;
    ghcr)
      [ "$TOKEN_STDIN" = 1 ] || die "GHCR registry: pass the pull token on stdin with --registry-token-stdin"
      local token; IFS= read -r token || true
      [ -n "$token" ] || die "empty registry token on stdin"
      printf '%s' "$token" | docker login ghcr.io --username "${GHCR_USER:-deploy}" --password-stdin >/dev/null ;;
    *) die "REGISTRY must be ecr|ghcr";;
  esac
}
registry_logout() { docker logout "${IMAGE_REPO%%/*}" >/dev/null 2>&1 || true; }

render_env_from_ssm() {  # SSM Parameter Store (SecureString) → $ENV_FILE, atomically, never printed
  : "${SSM_PREFIX:?SSM_PREFIX required when ENV_SOURCE=ssm}" "${AWS_REGION:?}"
  local tmp; tmp="$(mktemp "$SHARED_DIR/.env.XXXXXX")"
  aws ssm get-parameters-by-path --region "$AWS_REGION" --path "$SSM_PREFIX" --recursive --with-decryption --output json \
    | jq -r '.Parameters[] | [(.Name | split("/") | last), .Value] | @json' \
    | while IFS= read -r pair; do
        key="$(jq -r '.[0]' <<<"$pair")"; val="$(jq -r '.[1]' <<<"$pair")"
        [[ "$key" =~ ^[A-Z][A-Z0-9_]*$ ]] || { echo "skip parameter with invalid key name: $key" >&2; continue; }
        # Single-quoted = literal for both phpdotenv and docker compose; refuse what cannot be represented.
        case "$val" in *"'"*|*$'\n'*) echo "parameter $key contains a single quote or newline — store it base64-encoded" >&2; exit 3;; esac
        printf "%s='%s'\n" "$key" "$val"
      done > "$tmp" || { rm -f "$tmp"; die "failed to render .env from SSM ($SSM_PREFIX)"; }
  grep -q '^APP_KEY=' "$tmp" || [ "$FRAMEWORK" != laravel ] || { rm -f "$tmp"; die "rendered .env has no APP_KEY — check $SSM_PREFIX"; }
  chown root:root "$tmp"; chmod 0640 "$tmp"; mv -f "$tmp" "$ENV_FILE"
  log ".env rendered from SSM ($(wc -l < "$ENV_FILE") keys, values not shown)"
}

set_env_group() {  # set_env_group <tag> — group-read for the user the app runs as INSIDE that image
  local gid="$ENV_FILE_GID"
  if [ "$gid" = auto ]; then   # www-data is 33 on Debian images but 82 on Alpine ones: ask the image
    gid="$(docker run --rm --network none --entrypoint id "$IMAGE_REPO:$1" -g "$RUNTIME_USER" 2>/dev/null)" \
      || die "cannot resolve the group of '$RUNTIME_USER' in the image — set RUNTIME_USER or a numeric ENV_FILE_GID in $CONF"
    [[ "$gid" =~ ^[0-9]+$ ]] || die "unexpected group id '$gid' for '$RUNTIME_USER'"
  fi
  chown "root:$gid" "$ENV_FILE"; chmod 0640 "$ENV_FILE"
  log ".env readable by root and gid $gid"
}

fetch_bundle() {  # release bundle image (FROM scratch, /release/*) → $RELEASES_DIR/<tag>
  local tag="$1" dir="$RELEASES_DIR/$1" cid
  [ -x "$dir/deploy.sh" ] && return 0
  docker pull -q "$IMAGE_REPO:release-$tag" >/dev/null
  rm -rf "$dir.tmp"; mkdir -p "$dir.tmp"
  cid="$(docker create "$IMAGE_REPO:release-$tag" /nonexistent)"
  docker cp "$cid:/release/." "$dir.tmp/" >/dev/null; docker rm "$cid" >/dev/null
  chown -R root:root "$dir.tmp"; chmod -R go-w "$dir.tmp"
  [ -f "$dir.tmp/deploy.sh" ] && [ -f "$dir.tmp/docker-compose.yml" ] || die "bundle release-$tag lacks deploy.sh/docker-compose.yml"
  chmod 0755 "$dir.tmp/deploy.sh"; mv "$dir.tmp" "$dir"
}

prune_releases() {  # keep the newest $KEEP_RELEASES bundles, and always current + previous
  local cur prev
  cur="$(cat "$STATE_DIR/current_tag" 2>/dev/null || true)"; prev="$(cat "$STATE_DIR/previous_tag" 2>/dev/null || true)"
  find "$RELEASES_DIR" -mindepth 1 -maxdepth 1 -type d -regextype posix-extended -regex '.*/[0-9a-f]{40}' -printf '%T@ %f\n' \
    | sort -rn | awk -v k="$KEEP_RELEASES" 'NR > k { print $2 }' | while read -r old; do
      [ "$old" = "$cur" ] || [ "$old" = "$prev" ] || rm -rf "${RELEASES_DIR:?}/$old"
    done
}

invoke_bundle() {  # invoke_bundle <tag> <migrate> — run that release's deploy.sh with the host context
  local tag="$1"
  (
    export APP="$APP_NAME" ENV_NAME IMAGE="$IMAGE_REPO" IMAGE_TAG="$tag" ENV_FILE STATE_DIR BLUE_PORT GREEN_PORT \
           PROXY UPSTREAM_FILE MIGRATE="$2" COMPOSE_PROJECT="${COMPOSE_PROJECT:-$APP_NAME-$ENV_NAME}"
    "$RELEASES_DIR/$tag/deploy.sh"
  )
}

run_deploy() {  # run_deploy <tag> <migrate>
  local tag="$1" migrate="$2"
  emit_event started "$tag"
  registry_login
  fetch_bundle "$tag"
  docker pull -q "$IMAGE_REPO:$tag" >/dev/null
  registry_logout
  if [ "$ENV_SOURCE" = ssm ]; then render_env_from_ssm; else [ -s "$ENV_FILE" ] || die "$ENV_FILE missing — run --action put-env first"; fi
  set_env_group "$tag"

  if invoke_bundle "$tag" "$migrate"; then
    emit_event succeeded "$tag"; prune_releases
  else
    emit_event failed "$tag"; die "deploy of $tag failed — previous slot still serving (see output above)"
  fi
}

case "$ACTION" in
  status)
    echo "app=$APP_NAME env=$ENV_NAME active_slot=$(cat "$STATE_DIR/active_slot" 2>/dev/null || echo none)"
    echo "current=$(cat "$STATE_DIR/current_tag" 2>/dev/null || echo none) previous=$(cat "$STATE_DIR/previous_tag" 2>/dev/null || echo none)"
    tail -n 5 "$STATE_DIR/deployments.jsonl" 2>/dev/null || true ;;
  put-env)
    [ "$ENV_SOURCE" = file ] || die "put-env is only allowed when ENV_SOURCE=file (this host reads secrets from SSM)"
    tmp="$(mktemp "$SHARED_DIR/.env.XXXXXX")"; cat > "$tmp"
    [ -s "$tmp" ] || { rm -f "$tmp"; die "empty .env on stdin"; }
    grep -q '^APP_KEY=' "$tmp" || [ "$FRAMEWORK" != laravel ] || { rm -f "$tmp"; die ".env on stdin has no APP_KEY"; }
    chown root:root "$tmp"; chmod 0640 "$tmp"; mv -f "$tmp" "$ENV_FILE"; log ".env installed (values not shown)" ;;
  deploy)
    log "━━ $APP_NAME/$ENV_NAME deploy $TAG (migrate=$MIGRATE_ARG) ━━"
    run_deploy "$TAG" "$MIGRATE_ARG" ;;
  rollback)
    prev="$(cat "$STATE_DIR/previous_tag" 2>/dev/null || true)"
    [[ "$prev" =~ ^[0-9a-f]{40}$ ]] || die "no previous release recorded — nothing to roll back to"
    [ -x "$RELEASES_DIR/$prev/deploy.sh" ] || die "bundle for $prev was pruned — redeploy that commit instead"
    log "━━ $APP_NAME/$ENV_NAME rollback → $prev (migrations NOT reverted) ━━"
    # The image is normally still local; log in only if it has to be pulled again.
    docker image inspect "$IMAGE_REPO:$prev" >/dev/null 2>&1 || { registry_login; docker pull -q "$IMAGE_REPO:$prev" >/dev/null; registry_logout; }
    set_env_group "$prev"
    emit_event started "$prev"
    if invoke_bundle "$prev" false; then
      emit_event rolled_back "$prev"
    else
      emit_event failed "$prev"; die "rollback failed — current slot still serving"
    fi ;;
esac
