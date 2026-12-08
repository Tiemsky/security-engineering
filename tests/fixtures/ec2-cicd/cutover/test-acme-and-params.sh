#!/usr/bin/env bash
# Teste acme-dns-hook.sh, issue-certs.sh et promote-params.sh avec de faux aws / dig / certbot (aucun réseau, aucun AWS).
#   bash test-acme-and-params.sh <dossier templates/cutover>
# NE prouve PAS l'émission réelle par Let's Encrypt : l'essai STAGING=1 sur le serveur reste nécessaire.
# shellcheck disable=SC2015  # "A && ok || ko" voulu : ok() et ko() ne échouent jamais
set -uo pipefail
TPL="$(cd "${1:?usage: $0 <templates/cutover>}" && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
FAIL=0
ok() { echo "  OK    $1"; }
ko() { echo "  ECHEC $1"; FAIL=1; }
eq() { [ "$2" = "$3" ] && ok "$1" || ko "$1 (attendu : $3 / obtenu : $2)"; }

# --- faux outils -------------------------------------------------------------------------------------------------
cat > "$T/aws" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$AWS_LOG"
[ "${AWS_FAIL:-0}" = 1 ] && { echo "AccessDenied" >&2; exit 254; }
case "$1 $2" in
  "route53 change-resource-record-sets") echo "/change/C123ABC" ;;
  "route53 wait") : ;;
  "ssm get-parameter")
    name=""; q=""
    while [ $# -gt 0 ]; do case "$1" in --name) name="$2"; shift;; --query) q="$2"; shift;; esac; shift; done
    f="$SSM_DIR/$(echo "$name" | tr / _)"
    [ -f "$f" ] || exit 254
    case "$q" in Parameter.Value) cat "$f";; Parameter.Type) echo "${SSM_TYPE:-String}";; Parameter.Version) echo "${SSM_VERSION:-1}";; esac ;;
  "ssm put-parameter")
    name=""; val=""
    while [ $# -gt 0 ]; do case "$1" in --name) name="$2"; shift;; --value) val="$2"; shift;; esac; shift; done
    printf '%s' "$val" > "$SSM_DIR/$(echo "$name" | tr / _)"; echo "PUT $name" >> "$PUT_LOG" ;;
esac
SH
cat > "$T/dig" <<'SH'
#!/usr/bin/env bash
# dig +short CNAME _acme-challenge.<hôte> @resolver
case "$3" in
  _acme-challenge.www.exemple.ci) echo "${DIG_FRONT-front.acme.exemple.net.}" ;;
  _acme-challenge.api.exemple.ci) echo "${DIG_API-api.acme.exemple.net.}" ;;
esac
SH
cat > "$T/certbot" <<'SH'
#!/usr/bin/env bash
echo "$*" >> "$CERTBOT_LOG"
SH
chmod +x "$T/aws" "$T/dig" "$T/certbot"
export AWS_LOG="$T/aws.log" CERTBOT_LOG="$T/certbot.log" PUT_LOG="$T/put.log"
VAL=abcdefghijklmnopqrstuvwxyz0123456789ABCDEFG
printf 'HOSTED_ZONE_ID=Z0123456789ABCDEFGHIJ\nALIAS_ZONE=exemple.net\nDOMAINS="www.exemple.ci=front api.exemple.ci=api"\n' > "$T/acme.conf"

hook() { # $1 mode, $2 domaine, $3 validation
  env ACME_CONF="$T/acme.conf" AWS_BIN="$T/aws" ACME_EXTRA_WAIT=0 CERTBOT_DOMAIN="$2" CERTBOT_VALIDATION="$3" \
    bash "$TPL/acme-dns-hook.sh" "$1" >"$T/out" 2>&1
}

echo "== A. hook DNS"
: > "$AWS_LOG"
hook auth www.exemple.ci "$VAL"; eq "auth du front : code 0" "$?" 0
grep -q 'change-resource-record-sets --hosted-zone-id Z0123456789ABCDEFGHIJ' "$AWS_LOG" && ok "zone Route53 visée" || ko "zone Route53 visée"
grep -q '"Action":"UPSERT"' "$AWS_LOG" && ok "UPSERT à l'auth" || ko "UPSERT à l'auth"
grep -q '"Name":"front.acme.exemple.net."' "$AWS_LOG" && ok "TXT posé sur le nom délégué du front" || ko "TXT posé sur le nom délégué du front"
grep -q "\"Value\":\"\\\\\"$VAL\\\\\"\"" "$AWS_LOG" && ok "valeur de validation entre guillemets" || ko "valeur de validation entre guillemets"
grep -q 'wait resource-record-sets-changed --id C123ABC' "$AWS_LOG" && ok "attente de propagation sur l'identifiant du changement" || ko "attente de propagation"
: > "$AWS_LOG"
hook auth api.exemple.ci "$VAL"; grep -q '"Name":"api.acme.exemple.net."' "$AWS_LOG" && ok "TXT posé sur le nom délégué de l'API" || ko "TXT posé sur le nom délégué de l'API"
: > "$AWS_LOG"
hook cleanup api.exemple.ci "$VAL"; eq "cleanup : code 0" "$?" 0
grep -q '"Action":"DELETE"' "$AWS_LOG" && ok "DELETE au nettoyage" || ko "DELETE au nettoyage"
grep -q 'wait' "$AWS_LOG" && ko "pas d'attente au nettoyage" || ok "pas d'attente au nettoyage"
: > "$AWS_LOG"
hook auth evil.example.com "$VAL"; eq "nom étranger refusé" "$?" 1
[ ! -s "$AWS_LOG" ] && ok "aucun appel AWS pour un nom étranger" || ko "aucun appel AWS pour un nom étranger"
hook auth www.exemple.ci 'x"; rm -rf /'; eq "valeur de validation piégée refusée" "$?" 1
hook auth www.exemple.ci ""; eq "valeur vide refusée" "$?" 1
hook renew www.exemple.ci "$VAL"; eq "mode inconnu refusé" "$?" 1
AWS_FAIL=1 hook auth www.exemple.ci "$VAL"; eq "échec AWS à l'auth : code 1" "$?" 1
AWS_FAIL=1 hook cleanup www.exemple.ci "$VAL"; eq "échec AWS au nettoyage : toléré" "$?" 0
printf 'HOSTED_ZONE_ID=bad;id\nALIAS_ZONE=exemple.net\nDOMAINS="www.exemple.ci=front"\n' > "$T/bad.conf"
ACME_CONF="$T/bad.conf" AWS_BIN="$T/aws" CERTBOT_DOMAIN=www.exemple.ci CERTBOT_VALIDATION=$VAL bash "$TPL/acme-dns-hook.sh" auth >/dev/null 2>&1; eq "configuration invalide refusée" "$?" 1
printf 'HOSTED_ZONE_ID=Z0123456789ABCDEFGHIJ\nALIAS_ZONE=exemple.net\nDOMAINS="www.exemple.ci=fr;ont"\n' > "$T/bad2.conf"
ACME_CONF="$T/bad2.conf" AWS_BIN="$T/aws" CERTBOT_DOMAIN=www.exemple.ci CERTBOT_VALIDATION=$VAL bash "$TPL/acme-dns-hook.sh" auth >/dev/null 2>&1; eq "étiquette piégée dans DOMAINS refusée" "$?" 1
env -i PATH=/nonexistent ACME_CONF="$T/acme.conf" "$(command -v bash)" "$TPL/acme-dns-hook.sh" auth >"$T/out" 2>&1 </dev/null
RC=$?; if [ -x /snap/bin/aws ]; then ok "(/snap/bin/aws présent sur cette machine : cas non testable)"; else eq "AWS CLI introuvable : refus" "$RC" 1; grep -q 'AWS CLI introuvable' "$T/out" && ok "message explicite" || ko "message explicite"; fi

echo "== B. émission"
issue() { # variables passées par l'environnement de l'appelant
  env SKIP_ROOT_CHECK=1 CERTBOT_BIN="$T/certbot" DIG_BIN="$T/dig" AWS_BIN="$T/aws" ACME_CONF="$T/inst/acme.conf" \
    HOOK_DEST="$T/inst/hook" DEPLOY_HOOK_DIR="$T/inst/deploy" LETSENCRYPT_LIVE="$T/live" \
    HOSTED_ZONE_ID=Z0123456789ABCDEFGHIJ ALIAS_ZONE=exemple.net ACME_DOMAINS="www.exemple.ci=front api.exemple.ci=api" \
    ACME_EMAIL=equipe@exemple.ci "$@" bash "$TPL/issue-certs.sh" >"$T/out" 2>&1
}
: > "$CERTBOT_LOG"
issue; eq "émission réelle : code 0" "$?" 0
eq "deux appels certbot" "$(wc -l < "$CERTBOT_LOG")" 2
grep -q -- '--test-cert' "$CERTBOT_LOG" && ko "pas de --test-cert en réel" || ok "pas de --test-cert en réel"
grep -q -- '--manual-auth-hook .*hook auth' "$CERTBOT_LOG" && ok "hook d'authentification branché" || ko "hook d'authentification branché"
grep -q -- '--cert-name www.exemple.ci' "$CERTBOT_LOG" && ok "certificat nommé d'après l'hôte (attendu par apache-vhosts.sh)" || ko "nom du certificat"
[ -x "$T/inst/hook" ] && [ -x "$T/inst/hook.impl" ] && ok "hook et enveloppe installés" || ko "hook installé"
ls "$T/inst/deploy"/*apache-reload.sh >/dev/null 2>&1 && ok "hook de rechargement Apache installé" || ko "hook de rechargement"
grep -q '^HOSTED_ZONE_ID=Z0123456789ABCDEFGHIJ' "$T/inst/acme.conf" && grep -q '^DOMAINS="www.exemple.ci=front api.exemple.ci=api"' "$T/inst/acme.conf" && ok "configuration écrite" || ko "configuration écrite"
# l'enveloppe installée suffit à certbot : aucun environnement, elle retrouve sa configuration
: > "$AWS_LOG"
env -i PATH="$PATH" AWS_LOG="$AWS_LOG" AWS_BIN="$T/aws" ACME_EXTRA_WAIT=0 CERTBOT_DOMAIN=api.exemple.ci CERTBOT_VALIDATION=$VAL "$T/inst/hook" auth >/dev/null 2>&1
grep -q '"Name":"api.acme.exemple.net."' "$AWS_LOG" && ok "l'enveloppe installée retrouve sa configuration sans environnement" || ko "enveloppe sans environnement"
# relance sans variables : relit la configuration écrite
: > "$CERTBOT_LOG"
env SKIP_ROOT_CHECK=1 CERTBOT_BIN="$T/certbot" DIG_BIN="$T/dig" AWS_BIN="$T/aws" ACME_CONF="$T/inst/acme.conf" HOOK_DEST="$T/inst/hook" \
  DEPLOY_HOOK_DIR="$T/inst/deploy" LETSENCRYPT_LIVE="$T/live" ACME_EMAIL=equipe@exemple.ci bash "$TPL/issue-certs.sh" >"$T/out" 2>&1
eq "relance sans variables : relit la configuration" "$?" 0
eq "relance : deux appels certbot" "$(wc -l < "$CERTBOT_LOG")" 2
: > "$CERTBOT_LOG"
issue STAGING=1; grep -q -- '--test-cert' "$CERTBOT_LOG" && ok "STAGING=1 : --test-cert" || ko "STAGING=1 : --test-cert"
: > "$CERTBOT_LOG"
issue DIG_FRONT=; eq "CNAME du front absent : refus" "$?" 1
[ ! -s "$CERTBOT_LOG" ] && ok "certbot non lancé sans délégation" || ko "certbot non lancé sans délégation"
issue DIG_API=autre.exemple.net.; eq "CNAME de l'API vers un autre nom : refus" "$?" 1
issue ACME_EMAIL=; eq "e-mail manquant : refus" "$?" 1
issue HOSTED_ZONE_ID=zone-invalide; eq "zone invalide : refus" "$?" 1
issue ACME_DOMAINS='x;touch /tmp/pwn-cutover=front'; eq "domaine piégé refusé" "$?" 1
[ ! -e /tmp/pwn-cutover ] && ok "aucune injection" || ko "injection exécutée"

echo "== C. promotion des paramètres"
export SSM_DIR="$T/ssm"; mkdir -p "$SSM_DIR"
seed() { rm -f "$SSM_DIR"/*; : > "$PUT_LOG"
  for kv in DB_HOST_NEXT=prod-db.abc.us-east-1.rds.amazonaws.com DB_USERNAME_NEXT=appuser DB_PASSWORD_NEXT=Sup3rSecretPassw0rdValue123456 \
            DB_DATABASE=monapp_prod DB_HOST=ancien-serveur DB_USERNAME=ancien DB_PASSWORD=ancienmdp; do
    printf '%s' "${kv#*=}" > "$SSM_DIR/_monapp_production_${kv%%=*}"
  done; }
promote() { env AWS_BIN="$T/aws" PREFIX=/monapp/production EXPECT_DB=monapp_prod EXPECT_HOST_GLOB='prod-*.rds.amazonaws.com' "$@" bash "$TPL/promote-params.sh" >"$T/out" 2>&1; }
seed; promote; eq "promotion nominale : code 0" "$?" 0
eq "DB_HOST promu" "$(cat "$SSM_DIR/_monapp_production_DB_HOST")" prod-db.abc.us-east-1.rds.amazonaws.com
eq "DB_USERNAME promu" "$(cat "$SSM_DIR/_monapp_production_DB_USERNAME")" appuser
eq "DB_PASSWORD promu" "$(cat "$SSM_DIR/_monapp_production_DB_PASSWORD")" Sup3rSecretPassw0rdValue123456
eq "DB_SSLMODE ajouté" "$(cat "$SSM_DIR/_monapp_production_DB_SSLMODE")" require
eq "EXTERNAL_SERVICES ajouté" "$(cat "$SSM_DIR/_monapp_production_EXTERNAL_SERVICES")" postgres
grep -q 'Sup3rSecret' "$T/out" && ko "le mot de passe est affiché" || ok "le mot de passe n'est jamais affiché"
grep -q 'identique à \*_NEXT : oui' "$T/out" && ok "contrôle final : mot de passe identique" || ko "contrôle final"
grep -q 'versions actuelles' "$T/out" && ok "versions affichées pour le retour arrière" || ko "versions affichées"
seed; printf '%s' ancien-serveur.local > "$SSM_DIR/_monapp_production_DB_HOST_NEXT"; promote
eq "hôte *_NEXT qui n'est pas la base attendue : refus" "$?" 1
[ ! -s "$PUT_LOG" ] && ok "rien n'est écrit en cas de refus (hôte)" || ko "écriture malgré le refus (hôte)"
seed; printf '%s' autre_base > "$SSM_DIR/_monapp_production_DB_DATABASE"; promote
eq "mauvaise base : refus" "$?" 1; [ ! -s "$PUT_LOG" ] && ok "rien n'est écrit en cas de refus (base)" || ko "écriture malgré le refus (base)"
seed; rm "$SSM_DIR/_monapp_production_DB_PASSWORD_NEXT"; promote
eq "mot de passe manquant : refus" "$?" 1; [ ! -s "$PUT_LOG" ] && ok "rien n'est écrit en cas de refus (mot de passe)" || ko "écriture malgré le refus (mot de passe)"
seed; promote SET='DB_SSLMODE=require;rm'; eq "SET piégé refusé" "$?" 1
[ ! -s "$PUT_LOG" ] && ok "rien n'est écrit en cas de SET piégé" || ko "écriture malgré SET piégé"
seed; promote PREFIX='/x;y'; eq "PREFIX piégé refusé" "$?" 1
env AWS_BIN="$T/aws" bash "$TPL/promote-params.sh" >/dev/null 2>&1; eq "sans PREFIX : refus" "$?" 1

[ "$FAIL" = 0 ] && echo "TOUS LES CONTRÔLES PASSENT" || echo "DES CONTRÔLES ONT ÉCHOUÉ"
exit "$FAIL"
