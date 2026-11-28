#!/usr/bin/env bash
# =============================================================================
# bootstrap.sh — ONE-TIME host preparation for <app>/<env>. Run as root by a
# human (SSM Session Manager or console), from a checkout of the app's deploy/
# folder. Idempotent: re-run it to update release.sh or the host config.
#
#   sudo deploy/bootstrap.sh --app dor-api --env production --mode ssm \
#        --registry ecr --image-repo 123456789012.dkr.ecr.eu-west-3.amazonaws.com/dor-api \
#        --region eu-west-3 --proxy apache --blue-port 18091 --green-port 18092
#
#   SSH fallback (non-AWS host):
#   sudo deploy/bootstrap.sh --app cauris-api --env production --mode ssh \
#        --registry ghcr --image-repo ghcr.io/owner/cauris-api --proxy nginx \
#        --blue-port 18101 --green-port 18102 --ssh-pubkey /tmp/gh-deploy.pub
#
# Writes: /usr/local/sbin/<app>-release, /etc/<app>/<env>.conf,
#         /etc/<app>/<env>-upstream.conf, /opt/<app>/<env>/{releases,shared,state}
#   SSH mode also: user <app>-deploy (key-only, `restrict`) + /etc/sudoers.d/<app>-release
# Never writes secrets.
# =============================================================================
set -euo pipefail
die() { echo "✗ $*" >&2; exit 1; }
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
[ "$(id -u)" = 0 ] || die "run as root"

APP="" ENV_NAME="" MODE="" REGISTRY="" IMAGE_REPO="" REGION="" PROXY="" BLUE="" GREEN=""
COMPOSE_PROJECT="" BASE_DIR="" GID=33 GHCR_USER="deploy" PUBKEY="" FRAMEWORK=laravel
while [ $# -gt 0 ]; do
  case "$1" in
    --app) APP="$2"; shift 2;; --env) ENV_NAME="$2"; shift 2;; --mode) MODE="$2"; shift 2;;
    --registry) REGISTRY="$2"; shift 2;; --image-repo) IMAGE_REPO="$2"; shift 2;; --region) REGION="$2"; shift 2;;
    --proxy) PROXY="$2"; shift 2;; --blue-port) BLUE="$2"; shift 2;; --green-port) GREEN="$2"; shift 2;;
    --compose-project) COMPOSE_PROJECT="$2"; shift 2;; --base-dir) BASE_DIR="$2"; shift 2;;
    --env-file-gid) GID="$2"; shift 2;; --ghcr-user) GHCR_USER="$2"; shift 2;; --ssh-pubkey) PUBKEY="$2"; shift 2;;
    --framework) FRAMEWORK="$2"; shift 2;;
    *) die "unknown argument: $1";;
  esac
done

[[ "$APP" =~ ^[a-z][a-z0-9-]{1,40}$ ]] || die "--app: lowercase slug required"
[[ "$ENV_NAME" =~ ^(staging|production)$ ]] || die "--env: staging|production"
[[ "$MODE" =~ ^(ssm|ssh)$ ]] || die "--mode: ssm|ssh"
[[ "$REGISTRY" =~ ^(ecr|ghcr)$ ]] || die "--registry: ecr|ghcr"
[[ "$PROXY" =~ ^(apache|nginx)$ ]] || die "--proxy: apache|nginx"
[[ "$BLUE" =~ ^[0-9]{4,5}$ && "$GREEN" =~ ^[0-9]{4,5}$ && "$BLUE" != "$GREEN" ]] || die "--blue-port/--green-port: two distinct ports"
[[ "$IMAGE_REPO" =~ ^[a-z0-9.-]+(:[0-9]+)?/[a-z0-9._/-]+$ ]] || die "--image-repo: registry/repository (lowercase, no tag)"
[[ "$GID" =~ ^[0-9]+$ ]] || die "--env-file-gid: numeric gid of the app user inside the image (www-data = 33)"
[[ "$FRAMEWORK" =~ ^(laravel|nestjs|generic)$ ]] || die "--framework: laravel|nestjs|generic"
{ [ "$MODE" = ssm ] || [ "$REGISTRY" = ecr ]; } && [ -z "$REGION" ] && die "--region required for SSM mode or ECR"
[ "$MODE" = ssh ] && [ ! -f "$PUBKEY" ] && die "--ssh-pubkey <file> required in SSH mode"
ENV_SOURCE="file"; [ "$MODE" = ssm ] && ENV_SOURCE="ssm"
: "${BASE_DIR:=/opt/$APP/$ENV_NAME}"; : "${COMPOSE_PROJECT:=$APP-$ENV_NAME}"

need=(docker curl jq flock)
{ [ "$ENV_SOURCE" = ssm ] || [ "$REGISTRY" = ecr ]; } && need+=(aws)
for c in "${need[@]}"; do command -v "$c" >/dev/null || die "missing '$c' (Ubuntu: apt-get install -y jq curl util-linux; aws: snap install aws-cli --classic)"; done
docker compose version >/dev/null 2>&1 || die "docker compose v2 plugin missing"
case "$PROXY" in apache) command -v apache2ctl >/dev/null || die "apache2 not installed";; nginx) command -v nginx >/dev/null || die "nginx not installed";; esac
if [ "$MODE" = ssm ]; then
  systemctl is-active --quiet snap.amazon-ssm-agent.amazon-ssm-agent.service || systemctl is-active --quiet amazon-ssm-agent \
    || die "amazon-ssm-agent is not running (and the instance role needs AmazonSSMManagedInstanceCore)"
fi

install -d -m 0750 -o root -g root "$BASE_DIR" "$BASE_DIR/releases" "$BASE_DIR/state" "/etc/$APP"
install -d -m 0750 -o root -g "$GID" "$BASE_DIR/shared"
install -d -m 0755 -o root -g root /usr/local/sbin
install -m 0755 -o root -g root "$HERE/release.sh" "/usr/local/sbin/$APP-release"

CONF="/etc/$APP/$ENV_NAME.conf"
UPSTREAM="/etc/$APP/$ENV_NAME-upstream.conf"
cat > "$CONF.tmp" <<EOF
# Managed by bootstrap.sh — non-secret host config for $APP/$ENV_NAME. Sourced as root by $APP-release.
FRAMEWORK=$FRAMEWORK
REGISTRY=$REGISTRY
IMAGE_REPO=$IMAGE_REPO
AWS_REGION=$REGION
ENV_SOURCE=$ENV_SOURCE
SSM_PREFIX=/$APP/$ENV_NAME/
GHCR_USER=$GHCR_USER
BASE_DIR=$BASE_DIR
COMPOSE_PROJECT=$COMPOSE_PROJECT
PROXY=$PROXY
UPSTREAM_FILE=$UPSTREAM
BLUE_PORT=$BLUE
GREEN_PORT=$GREEN
ENV_FILE_GID=$GID
KEEP_RELEASES=5
EOF
install -m 0644 -o root -g root "$CONF.tmp" "$CONF"; rm -f "$CONF.tmp"

if [ ! -f "$UPSTREAM" ]; then   # initial target = blue (first deploy starts blue and rewrites this file)
  if [ "$PROXY" = apache ]; then
    printf 'ProxyPass        / http://127.0.0.1:%s/ retry=0\nProxyPassReverse / http://127.0.0.1:%s/\n' "$BLUE" "$BLUE" > "$UPSTREAM"
  else
    printf 'server 127.0.0.1:%s;\n' "$BLUE" > "$UPSTREAM"
  fi
  chmod 0644 "$UPSTREAM"
fi

# Nginx: declare the named upstream once, in http{} context (conf.d), so a vhost only has to say
# `proxy_pass http://<app>_<env>;`. Unused until a vhost references it; removed again if nginx -t fails.
UPSTREAM_NAME="${APP//-/_}_${ENV_NAME}"
if [ "$PROXY" = nginx ]; then
  NGX_CONF="/etc/nginx/conf.d/$APP-$ENV_NAME-upstream.conf"
  install -d -m 0755 /etc/nginx/conf.d
  printf '# Managed by bootstrap.sh — %s/%s blue/green target (rewritten by deploy.sh in %s)\nupstream %s { include %s; keepalive 16; }\n' \
    "$APP" "$ENV_NAME" "$UPSTREAM" "$UPSTREAM_NAME" "$UPSTREAM" > "$NGX_CONF"
  chmod 0644 "$NGX_CONF"
  nginx -t >/dev/null 2>&1 || { rm -f "$NGX_CONF"; die "nginx -t failed with $NGX_CONF — removed; check that nginx.conf includes conf.d/*.conf"; }
fi

if [ "$MODE" = ssh ]; then
  U="$APP-deploy"
  # useradd leaves the password field as "!" (no password login possible); auth is key-only.
  id "$U" >/dev/null 2>&1 || useradd --create-home --shell /bin/bash --user-group "$U"
  install -d -m 0700 -o "$U" -g "$U" "/home/$U/.ssh"
  # `restrict`: no pty, no port/agent/X11 forwarding — exec only.
  { printf 'restrict '; cat "$PUBKEY"; } > "/home/$U/.ssh/authorized_keys"
  chown "$U:$U" "/home/$U/.ssh/authorized_keys"; chmod 0600 "/home/$U/.ssh/authorized_keys"
  SUDO="/etc/sudoers.d/$APP-release"
  printf '# Managed by bootstrap.sh — %s may run ONLY its release entrypoint as root.\n%s ALL=(root) NOPASSWD: /usr/local/sbin/%s-release\n' "$U" "$U" "$APP" > "$SUDO.tmp"
  visudo -cf "$SUDO.tmp" >/dev/null || { rm -f "$SUDO.tmp"; die "generated sudoers is invalid"; }
  install -m 0440 -o root -g root "$SUDO.tmp" "$SUDO"; rm -f "$SUDO.tmp"
fi

cat <<EOF

✓ $APP/$ENV_NAME bootstrapped ($MODE, $REGISTRY, $PROXY).

Next, by hand:
1. Proxy vhost for this app/env (TLS terminated here or on an ALB), then reload:
EOF
if [ "$PROXY" = apache ]; then cat <<EOF
     # a2enmod proxy proxy_http headers
     ProxyPreserveHost On
     RequestHeader set X-Forwarded-Proto "https"
     Include $UPSTREAM
EOF
else cat <<EOF
     # upstream "$UPSTREAM_NAME" is already declared in /etc/nginx/conf.d/$APP-$ENV_NAME-upstream.conf
     # existing vhost: replace its old  proxy_pass http://127.0.0.1:<old-port>;  by  proxy_pass http://$UPSTREAM_NAME;
     # new vhost, in the server {} block:
     location / { proxy_pass http://$UPSTREAM_NAME; proxy_set_header Host \$host;
                  proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for; proxy_set_header X-Forwarded-Proto https; }
     # then: sudo nginx -t && sudo systemctl reload nginx   (see deploy/SETUP.md §8)
EOF
fi
if [ "$MODE" = ssm ]; then cat <<EOF
2. Tag this instance:            Deploy-$APP-$ENV_NAME=true   (the deploy role can only target this tag)
3. Secrets (SecureString), one parameter per key:
     aws ssm put-parameter --type SecureString --name /$APP/$ENV_NAME/APP_KEY --value 'base64:…'
4. Check:                        sudo $APP-release --env $ENV_NAME --action status
EOF
else cat <<EOF
2. GitHub environment "$ENV_NAME": secrets DEPLOY_SSH_KEY (private key of $PUBKEY), DEPLOY_SSH_HOST,
   DEPLOY_SSH_FINGERPRINT (ssh-keyscan -t ed25519 <host> | ssh-keygen -lf - → SHA256:…), ENV_FILE_B64
3. Security group: port 22 only from where it is needed; key-only auth (PasswordAuthentication no).
4. Check:                        sudo -u $U sudo $APP-release --env $ENV_NAME --action status
EOF
fi
