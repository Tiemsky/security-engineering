#!/usr/bin/env bash
# promote-params.sh : promeut les paramètres SSM "suivants" (*_NEXT) vers les paramètres actifs d'une production qui
# change de base de données (ancienne base du serveur -> RDS), AVANT le premier déploiement qui la vise.
#
#   PREFIX=/__APP__/production EXPECT_DB=__APP___prod EXPECT_HOST_GLOB='prod-*.rds.amazonaws.com' \
#     bash promote-params.sh                  # CloudShell du compte, jamais sur le serveur
#
# Lit  <PREFIX>/DB_HOST_NEXT, DB_USERNAME_NEXT, DB_PASSWORD_NEXT (préparés à l'avance, voir SETUP.md §5)
# Écrit <PREFIX>/DB_HOST, DB_USERNAME, DB_PASSWORD, puis DB_SSLMODE=require et EXTERNAL_SERVICES=postgres
#       (SET="CLÉ=valeur ..." pour changer).
#
# S'arrête SANS RIEN ÉCRIRE si : l'hôte *_NEXT ne correspond pas à EXPECT_HOST_GLOB, l'identifiant ou le mot de passe
# manque, ou DB_DATABASE n'est pas EXPECT_DB. Le mot de passe n'est jamais affiché (seulement sa longueur). Les versions
# actuelles sont affichées : retour arrière avec `aws ssm get-parameter-history`. Ne change rien tant qu'aucun
# déploiement n'a rendu le .env : l'ancien serveur ne lit pas ces paramètres.
set -uo pipefail

AWS="${AWS_BIN:-aws}"
P="${PREFIX:?PREFIX manquant, ex. /monapp/production}"
EXPECT_DB="${EXPECT_DB:?EXPECT_DB manquant : nom de la base attendue en production}"
EXPECT_HOST_GLOB="${EXPECT_HOST_GLOB:?EXPECT_HOST_GLOB manquant, ex. 'prod-*.rds.amazonaws.com'}"
SET="${SET:-DB_SSLMODE=require EXTERNAL_SERVICES=postgres}"
[[ "$P" =~ ^/[A-Za-z0-9._/-]+$ ]] || { echo "PREFIX invalide"; exit 1; }

get() { "$AWS" ssm get-parameter --name "$P/$1" --with-decryption --query Parameter.Value --output text 2>/dev/null; }
typ() { "$AWS" ssm get-parameter --name "$P/$1" --query Parameter.Type --output text 2>/dev/null; }
ver() { "$AWS" ssm get-parameter --name "$P/$1" --query Parameter.Version --output text 2>/dev/null; }
stop() { echo "ARRÊT : $1, rien n'est modifié"; exit 1; }

NEWH=$(get DB_HOST_NEXT); NEWU=$(get DB_USERNAME_NEXT); NEWP=$(get DB_PASSWORD_NEXT)
echo "DB_HOST_NEXT     : ${NEWH:-ABSENT}"
echo "DB_USERNAME_NEXT : ${NEWU:-ABSENT}"
echo "DB_PASSWORD_NEXT : $([ -n "$NEWP" ] && echo "présent (${#NEWP} caractères)" || echo ABSENT)"
# shellcheck disable=SC2254  # le motif est volontairement un glob fourni par l'appelant
case "$NEWH" in $EXPECT_HOST_GLOB) ;; *) stop "DB_HOST_NEXT ne correspond pas à $EXPECT_HOST_GLOB";; esac
[ -n "$NEWU" ] && [ -n "$NEWP" ] || stop "identifiant ou mot de passe manquant"
[ "$(get DB_DATABASE)" = "$EXPECT_DB" ] || stop "DB_DATABASE n'est pas $EXPECT_DB"
for kv in $SET; do [[ "$kv" =~ ^[A-Z][A-Z0-9_]*=[A-Za-z0-9._:-]+$ ]] || stop "SET invalide : '$kv'"; done
echo "versions actuelles (pour retour arrière) : DB_HOST=v$(ver DB_HOST) DB_USERNAME=v$(ver DB_USERNAME) DB_PASSWORD=v$(ver DB_PASSWORD)"

put() { "$AWS" ssm put-parameter --name "$P/$1" --type "$2" --value "$3" --overwrite >/dev/null && echo "  ok $1 -> v$(ver "$1")"; }
put DB_HOST "$(typ DB_HOST)" "$NEWH"
put DB_USERNAME "$(typ DB_USERNAME)" "$NEWU"
put DB_PASSWORD SecureString "$NEWP"
for kv in $SET; do put "${kv%%=*}" String "${kv#*=}"; done
echo "=== contrôle"
for k in DB_HOST DB_USERNAME DB_DATABASE $(for kv in $SET; do echo "${kv%%=*}"; done); do printf '  %-18s %s\n' "$k" "$(get "$k")"; done
printf '  DB_PASSWORD identique à *_NEXT : '; [ "$(get DB_PASSWORD)" = "$NEWP" ] && echo oui || echo NON
echo "Retour arrière : aws ssm get-parameter-history --name $P/DB_HOST (puis remettre la version précédente)."
