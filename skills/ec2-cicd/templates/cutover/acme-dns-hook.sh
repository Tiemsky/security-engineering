#!/usr/bin/env bash
# Hook certbot (--manual-auth-hook / --manual-cleanup-hook) pour la validation DNS-01 par délégation CNAME.
#   acme-dns-hook.sh auth      pose le TXT de validation
#   acme-dns-hook.sh cleanup   le retire
#
# certbot fournit CERTBOT_DOMAIN et CERTBOT_VALIDATION. Le TXT n'est pas posé sur _acme-challenge.<domaine> (zone d'un
# tiers : registre, administration) mais sur le nom délégué par CNAME, dans NOTRE zone Route53 :
#   _acme-challenge.<domaine>  CNAME  <étiquette>.acme.<ALIAS_ZONE>      (publié une fois par le tiers)
#   <étiquette>.acme.<ALIAS_ZONE>  TXT  <validation>                      (posé et retiré par ce hook)
# Seuls les domaines listés dans DOMAINS sont acceptés ; la politique IAM (aws/acme-dns.cfn.yml) limite le rôle de
# l'instance aux mêmes noms côté AWS.
#
# Configuration : /etc/__APP__/acme.conf, écrite par issue-certs.sh :
#   HOSTED_ZONE_ID=Z...        zone Route53 qui contient ALIAS_ZONE
#   ALIAS_ZONE=exemple.net
#   DOMAINS="www.exemple.ci=front api.exemple.ci=api"
set -euo pipefail

MODE="${1:-}"
CONF="${ACME_CONF:?ACME_CONF non défini : chemin de acme.conf}"
# Le minuteur de certbot n'a pas toujours /snap/bin dans son PATH (AWS CLI installée par snap).
if [ -z "${AWS_BIN:-}" ]; then
  if command -v aws >/dev/null 2>&1; then AWS_BIN=aws
  elif [ -x /snap/bin/aws ]; then AWS_BIN=/snap/bin/aws
  else echo "acme-dns-hook : AWS CLI introuvable (ni dans le PATH ni /snap/bin/aws)" >&2; exit 1
  fi
fi

die() { echo "acme-dns-hook : $*" >&2; exit 1; }

case "$MODE" in auth|cleanup) ;; *) die "usage : $0 auth|cleanup" ;; esac
[ -r "$CONF" ] || die "configuration illisible : $CONF"
HOSTED_ZONE_ID=""; ALIAS_ZONE=""; DOMAINS=""
# shellcheck source=/dev/null
. "$CONF"
[[ "$HOSTED_ZONE_ID" =~ ^Z[A-Z0-9]{5,31}$ ]] || die "HOSTED_ZONE_ID invalide dans $CONF"
[[ "$ALIAS_ZONE" =~ ^[a-z0-9.-]{3,200}$ ]] || die "ALIAS_ZONE invalide dans $CONF"

DOMAIN="${CERTBOT_DOMAIN:-}"
VALUE="${CERTBOT_VALIDATION:-}"
[[ "$VALUE" =~ ^[A-Za-z0-9_-]{20,128}$ ]] || die "CERTBOT_VALIDATION absent ou invalide"

LABEL=""
for pair in $DOMAINS; do
  [[ "$pair" =~ ^[a-z0-9.-]+=[a-z0-9-]{1,30}$ ]] || die "entrée invalide dans DOMAINS : '$pair'"
  [ "${pair%%=*}" = "$DOMAIN" ] && LABEL="${pair#*=}"
done
[ -n "$LABEL" ] || die "nom refusé : '$DOMAIN' (absent de DOMAINS)"
TARGET="$LABEL.acme.$ALIAS_ZONE"

ACTION=UPSERT; [ "$MODE" = cleanup ] && ACTION=DELETE
BATCH=$(printf '{"Changes":[{"Action":"%s","ResourceRecordSet":{"Name":"%s.","Type":"TXT","TTL":60,"ResourceRecords":[{"Value":"\\"%s\\""}]}}]}' \
  "$ACTION" "$TARGET" "$VALUE")

OUT=$("$AWS_BIN" route53 change-resource-record-sets --hosted-zone-id "$HOSTED_ZONE_ID" \
  --change-batch "$BATCH" --query 'ChangeInfo.Id' --output text) || {
  # Au nettoyage, un enregistrement déjà absent n'est pas une erreur : la validation a réussi ou échoué plus tôt.
  [ "$MODE" = cleanup ] && { echo "acme-dns-hook : nettoyage ignoré (enregistrement absent ?)" >&2; exit 0; }
  die "échec de $ACTION sur $TARGET"
}

if [ "$MODE" = auth ]; then
  "$AWS_BIN" route53 wait resource-record-sets-changed --id "${OUT##*/}" || die "propagation non confirmée pour $TARGET"
  sleep "${ACME_EXTRA_WAIT:-10}"
fi
echo "acme-dns-hook : $MODE $DOMAIN -> $TARGET ok"
