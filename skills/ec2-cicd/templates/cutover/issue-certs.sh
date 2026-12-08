#!/usr/bin/env bash
# Obtient (et prépare le renouvellement automatique de) des certificats Let's Encrypt par validation DNS-01 déléguée,
# sans que le DNS du site pointe encore sur ce serveur. À lancer en root, une fois :
#   - les CNAME du tiers posés (_acme-challenge.<hôte> -> <étiquette>.acme.<zone>) ;
#   - la pile aws/acme-dns.cfn.yml déployée (droits Route53 du rôle de l'instance).
#
#   ACME_EMAIL=équipe@exemple.ci HOSTED_ZONE_ID=Z... ALIAS_ZONE=exemple.net \
#   ACME_DOMAINS="www.exemple.ci=front api.exemple.ci=api" STAGING=1 sudo -E bash issue-certs.sh   # essai sans quota
#   (même commande sans STAGING=1 pour les certificats réels ; relancée, elle relit /etc/__APP__/acme.conf)
#
# Le script refuse de lancer certbot tant que les CNAME ne sont pas publiés (sinon Let's Encrypt échoue et le quota
# d'essais est consommé). Il ne modifie aucun vhost, n'installe aucun paquet. Après un succès réel : apache-vhosts.sh.
set -euo pipefail

CONF="${ACME_CONF:?ACME_CONF non défini : ex. /etc/__APP__/acme.conf}"
HOOK_DEST="${HOOK_DEST:?HOOK_DEST non défini : ex. /usr/local/sbin/__APP__-acme-dns-hook}"
DEPLOY_HOOK_DIR="${DEPLOY_HOOK_DIR:-/etc/letsencrypt/renewal-hooks/deploy}"
CERTBOT_BIN="${CERTBOT_BIN:-certbot}"
DIG_BIN="${DIG_BIN:-dig}"
RESOLVER="${RESOLVER:-8.8.8.8}"
SKIP_ROOT_CHECK="${SKIP_ROOT_CHECK:-0}"   # tests seulement
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

die() { echo "ERREUR : $*" >&2; exit 1; }
say() { echo "== $*"; }

[ "$SKIP_ROOT_CHECK" = 1 ] || [ "$(id -u)" = 0 ] || die "à lancer en root (sudo -E)"
[[ "${ACME_EMAIL:-}" =~ ^[^@[:space:]]+@[^@[:space:]]+\.[^@[:space:]]+$ ]] || die "ACME_EMAIL manquant ou invalide (adresse d'une équipe, pour les alertes d'expiration)"
command -v "$CERTBOT_BIN" >/dev/null || die "certbot absent (apt-get install certbot)"
command -v "$DIG_BIN" >/dev/null || die "dig absent (apt-get install dnsutils)"
command -v aws >/dev/null || [ -x /snap/bin/aws ] || [ -n "${AWS_BIN:-}" ] || die "aws CLI absent : le hook en a besoin"
[ -r "$SELF_DIR/acme-dns-hook.sh" ] || die "acme-dns-hook.sh introuvable à côté de ce script"

# Configuration : fournie par l'environnement (puis écrite), ou relue d'un lancement précédent.
HOSTED_ZONE_ID="${HOSTED_ZONE_ID:-}"; ALIAS_ZONE="${ALIAS_ZONE:-}"; DOMAINS="${ACME_DOMAINS:-}"
WRITE_CONF=1
if [ -z "$HOSTED_ZONE_ID$ALIAS_ZONE$DOMAINS" ]; then
  [ -r "$CONF" ] || die "ni variables (HOSTED_ZONE_ID, ALIAS_ZONE, ACME_DOMAINS) ni $CONF"
  say "configuration existante : $CONF"
  # shellcheck source=/dev/null
  . "$CONF"
  WRITE_CONF=0
fi
[[ "$HOSTED_ZONE_ID" =~ ^Z[A-Z0-9]{5,31}$ ]] || die "HOSTED_ZONE_ID invalide"
[[ "$ALIAS_ZONE" =~ ^[a-z0-9.-]{3,200}$ ]] || die "ALIAS_ZONE invalide"
[ -n "$DOMAINS" ] || die "ACME_DOMAINS vide (format : \"hôte=étiquette hôte2=étiquette2\")"
HOSTS=(); LABELS=()
for pair in $DOMAINS; do
  [[ "$pair" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?=[a-z0-9-]{1,30}$ ]] || die "entrée invalide dans ACME_DOMAINS : '$pair'"
  HOSTS+=("${pair%%=*}"); LABELS+=("${pair#*=}")
done

# Pré-vol : les CNAME doivent déjà être publiés.
say "Délégation DNS"
for i in "${!HOSTS[@]}"; do
  want="${LABELS[$i]}.acme.$ALIAS_ZONE"
  got=$("$DIG_BIN" +short CNAME "_acme-challenge.${HOSTS[$i]}" "@$RESOLVER" | head -1 | tr '[:upper:]' '[:lower:]' | sed 's/\.$//')
  [ "$got" = "$want" ] || die "CNAME _acme-challenge.${HOSTS[$i]} : attendu '$want', obtenu '${got:-rien}' (demande au tiers non appliquée ou TTL pas expiré ?)"
  echo "  ok _acme-challenge.${HOSTS[$i]} -> $got"
done

say "Installation du hook et de la configuration"
install -d -m 0755 "$(dirname "$CONF")" "$DEPLOY_HOOK_DIR"
if [ "$WRITE_CONF" = 1 ]; then
  printf 'HOSTED_ZONE_ID=%s\nALIAS_ZONE=%s\nDOMAINS="%s"\n' "$HOSTED_ZONE_ID" "$ALIAS_ZONE" "$DOMAINS" > "$CONF"
  chmod 0644 "$CONF"
fi
# certbot rappelle le hook seul, plus tard (renouvellement), sans environnement : une enveloppe fixe le chemin de la
# configuration et appelle la copie du hook.
install -m 0755 "$SELF_DIR/acme-dns-hook.sh" "$HOOK_DEST.impl"
printf '#!/bin/sh\nACME_CONF=%q exec %q "$@"\n' "$CONF" "$HOOK_DEST.impl" > "$HOOK_DEST"
chmod 0755 "$HOOK_DEST"
cat > "$DEPLOY_HOOK_DIR/$(basename "$HOOK_DEST")-apache-reload.sh" <<'HOOK'
#!/usr/bin/env bash
# Après chaque émission ou renouvellement : recharge Apache seulement si sa configuration est valide.
set -eu
apache2ctl configtest && apache2ctl graceful
HOOK
chmod 0755 "$DEPLOY_HOOK_DIR/$(basename "$HOOK_DEST")-apache-reload.sh"

ARGS=(certonly --manual --preferred-challenges dns
  --manual-auth-hook "$HOOK_DEST auth" --manual-cleanup-hook "$HOOK_DEST cleanup"
  --non-interactive --agree-tos -m "$ACME_EMAIL" --no-eff-email)
if [ "${STAGING:-0}" = 1 ]; then
  ARGS+=(--test-cert)
  say "MODE ESSAI : certificats Let's Encrypt staging (non reconnus par les navigateurs, sans quota)"
else
  say "MODE RÉEL : certificats Let's Encrypt de production"
fi

for h in "${HOSTS[@]}"; do
  say "Certificat pour $h"
  EXTRA=()
  # Passage de l'essai (staging) au réel : certbot garde sinon le certificat d'essai encore valide.
  if [ "${STAGING:-0}" != 1 ] && openssl x509 -in "${LETSENCRYPT_LIVE:-/etc/letsencrypt/live}/$h/fullchain.pem" -noout -issuer 2>/dev/null | grep -qi 'STAGING\|Fake'; then
    EXTRA=(--force-renewal)
    echo "  certificat d'essai détecté : remplacement par un certificat réel"
  fi
  "$CERTBOT_BIN" "${ARGS[@]}" "${EXTRA[@]}" -d "$h" --cert-name "$h"
done

say "Contrôle"
for h in "${HOSTS[@]}"; do
  d="${LETSENCRYPT_LIVE:-/etc/letsencrypt/live}/$h"
  if [ -r "$d/fullchain.pem" ]; then
    echo "  $h : $(openssl x509 -in "$d/fullchain.pem" -noout -issuer -enddate | tr '\n' ' ')"
  else
    echo "  $h : certificat non lisible ($d/fullchain.pem)" >&2
  fi
done
if [ "${STAGING:-0}" = 1 ]; then
  echo "Essai terminé. Relancer sans STAGING=1 pour les certificats réels (les essais staging seront remplacés)."
else
  echo "Certificats réels en place. Étape suivante : sudo bash apache-vhosts.sh <hôte>:<upstream> ..."
  echo "Renouvellement : certbot.timer / cron de certbot (vérifier : certbot renew --dry-run)."
fi
