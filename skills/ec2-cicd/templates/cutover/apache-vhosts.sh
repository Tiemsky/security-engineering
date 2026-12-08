#!/usr/bin/env bash
# =============================================================================
# apache-vhosts.sh <hôte>:<fichier-upstream> [<hôte>:<fichier-upstream> ...]
#
#   sudo bash apache-vhosts.sh api.exemple.ci:/etc/__APP__/production-upstream.conf \
#                              www.exemple.ci:/etc/__APP__-front/production-upstream.conf
#
# Installe, pour chaque site, les vhosts Apache d'une production qui n'est pas encore atteinte par son nom (bascule DNS
# à venir). Idempotent. Sauvegarde ce qu'il remplace, vérifie `apache2ctl configtest` AVANT de recharger, restaure tout
# (fichiers et liens) si la configuration est refusée. Ne touche à aucun autre vhost.
#
# Pour chaque site :
#   - un vhost :80 qui redirige vers https vers l'hôte FIXE du site (jamais celui du client), sauf
#     /.well-known/acme-challenge/ et les appels locaux 127.0.0.1 (pour tester avant la bascule DNS) ;
#   - un vhost :443 **seulement si le certificat existe déjà** (/etc/letsencrypt/live/<hôte>/). Sinon il n'est pas créé :
#     Apache refuserait de recharger avec un certificat absent. Relancer le script après l'obtention du certificat.
#
# Un certificat illisible, expiré, d'un autre nom ou sans sa clé passe `configtest` mais fait échouer le rechargement
# d'Apache (donc TOUS ses sites) : il est refusé avant la moindre modification.
#
# Les fichiers d'upstream blue/green sont écrits par chaque déploiement (release.sh) : ils doivent déjà exister.
# Le nom du vhost vient de l'hôte (api.exemple.ci -> api-exemple-ci). Pas de LimitRequestBody : Apache ne l'applique pas
# en mandataire (testé) ; la taille des envois est limitée par l'application.
# =============================================================================
set -euo pipefail

AVAILABLE="${APACHE_AVAILABLE:-/etc/apache2/sites-available}"
ENABLED="${APACHE_ENABLED:-/etc/apache2/sites-enabled}"
LIVE="${LETSENCRYPT_LIVE:-/etc/letsencrypt/live}"
ACME_ROOT="${ACME_ROOT:-/var/www/acme}"
BACKUP_ROOT="${BACKUP_ROOT:-/root}"
CONFIGTEST="${CONFIGTEST_CMD:-apache2ctl configtest}"
RELOAD="${RELOAD_CMD:-systemctl reload apache2}"
ENABLE_MODULES="${ENABLE_MODULES_CMD:-a2enmod -q proxy proxy_http headers rewrite ssl}"

die() { echo "ERREUR : $*" >&2; exit 1; }
log() { echo "[$(date -u +%H:%M:%SZ)] $*"; }

[ "$(id -u)" = 0 ] || die "à lancer en root (sudo)"
[ "$#" -ge 1 ] || die "usage : $0 <hôte>:<fichier-upstream> [...]"

HOSTS=(); UPSTREAMS=(); NAMES=(); CERTS=()

# Un certificat illisible, expiré, d'un autre nom ou sans sa clé est refusé AVANT de toucher à quoi que ce soit.
cert_state() {   # absent | ok | <raison>
  local host="$1" cert="$LIVE/$1/fullchain.pem" key="$LIVE/$1/privkey.pem"
  [ -e "$cert" ] || [ -e "$key" ] || { echo absent; return; }
  [ -r "$cert" ] && [ -r "$key" ] || { echo "fichiers illisibles ou incomplets"; return; }
  openssl x509 -in "$cert" -noout >/dev/null 2>&1 || { echo "certificat illisible"; return; }
  openssl x509 -in "$cert" -noout -checkend 0 >/dev/null 2>&1 || { echo "certificat expiré"; return; }
  openssl x509 -in "$cert" -noout -checkhost "$host" 2>/dev/null | grep -q "does match" || { echo "certificat d'un autre nom"; return; }
  [ "$(openssl x509 -in "$cert" -noout -pubkey 2>/dev/null | sha256sum)" = "$(openssl pkey -in "$key" -pubout 2>/dev/null | sha256sum)" ] \
    || { echo "la clé ne correspond pas au certificat"; return; }
  echo ok
}

for arg in "$@"; do
  host="${arg%%:*}"; upstream="${arg#*:}"
  [ "$host" != "$arg" ] || die "argument invalide : '$arg' (attendu <hôte>:<fichier-upstream>)"
  [[ "$host" =~ ^[a-z0-9]([a-z0-9.-]*[a-z0-9])?$ ]] || die "nom d'hôte invalide : $host"
  [[ "$upstream" =~ ^/[A-Za-z0-9._/-]+$ ]] || die "chemin d'upstream invalide : $upstream"
  [ -r "$upstream" ] || die "$upstream absent : bootstrap puis premier déploiement de l'application d'abord"
  for seen in "${HOSTS[@]:-}"; do [ "$seen" != "$host" ] || die "hôte en double : $host"; done
  state="$(cert_state "$host")"
  case "$state" in absent|ok) ;; *) die "$host : $state (rien n'a été modifié)";; esac
  HOSTS+=("$host"); UPSTREAMS+=("$upstream"); NAMES+=("${host//./-}"); CERTS+=("$state")
done

TS="$(date +%Y%m%d%H%M%S)"
BACKUP="$BACKUP_ROOT/apache-vhosts-backup-$TS"
mkdir -p "$BACKUP" "$ACME_ROOT/.well-known/acme-challenge"
CREATED=()   # fichiers et liens créés par cette exécution (retirés si la configuration est refusée)
SAVED=()     # fichiers existants remplacés
HTTPS_ON=(); HTTPS_OFF=()

save() { local f="$1"; if [ -e "$f" ] || [ -L "$f" ]; then cp -a "$f" "$BACKUP/$(basename "$f")"; SAVED+=("$f"); else CREATED+=("$f"); fi; }
restore() {
  log "configuration refusée : restauration"
  local f
  for f in "${CREATED[@]:-}"; do [ -n "$f" ] && rm -f "$f"; done
  for f in "${SAVED[@]:-}"; do [ -n "$f" ] && cp -a "$BACKUP/$(basename "$f")" "$f"; done
}

# a2ensite sans a2ensite : un lien relatif, comme le fait Apache.
create_link() {
  local name="$1" link="$ENABLED/$1.conf"
  if [ -L "$link" ] || [ -e "$link" ]; then return 0; fi
  CREATED+=("$link")
  ln -s "../$(basename "$AVAILABLE")/$name.conf" "$link"
}
drop_link() { local link="$ENABLED/$1.conf"; if [ -L "$link" ]; then save "$link"; rm -f "$link"; fi; }

# Les deux vhosts partagent tout sauf l'ouverture : écrits une seule fois.
common_block() {
  local upstream="$1" logname="$2"
  cat <<EOF
    Alias /.well-known/acme-challenge/ $ACME_ROOT/.well-known/acme-challenge/
    <Directory $ACME_ROOT/.well-known/acme-challenge/>
        Require all granted
    </Directory>
    ProxyPass /.well-known/acme-challenge/ !

    ProxyPreserveHost On
    RequestHeader set X-Forwarded-Proto "https"
    RequestHeader set X-Forwarded-Port "443"
    Include $upstream
    ProxyTimeout 30
    ErrorLog  \${APACHE_LOG_DIR}/$logname-error.log
    CustomLog \${APACHE_LOG_DIR}/$logname-access.log combined
EOF
}

vhost_http() {
  local name="$1" host="$2" upstream="$3"
  save "$AVAILABLE/$name.conf"
  {
    cat <<EOF
# Géré par cutover/apache-vhosts.sh : ne pas modifier à la main.
<VirtualHost *:80>
    ServerName $host
    ServerSignature Off

    # Redirection vers https, sauf défi ACME et appels locaux (tests avant la bascule DNS).
    RewriteEngine On
    RewriteCond %{REQUEST_URI} !^/\.well-known/acme-challenge/
    RewriteCond %{REMOTE_ADDR} !=127.0.0.1
    RewriteCond %{REMOTE_ADDR} !=::1
    RewriteRule ^/(.*)\$ https://$host/\$1 [R=301,L]

EOF
    common_block "$upstream" "$name"
    echo "</VirtualHost>"
  } > "$AVAILABLE/$name.conf"
  create_link "$name"
}

vhost_https() {
  local name="$1" host="$2" upstream="$3"
  save "$AVAILABLE/$name-ssl.conf"
  {
    cat <<EOF
# Géré par cutover/apache-vhosts.sh : ne pas modifier à la main.
<VirtualHost *:443>
    ServerName $host
    ServerSignature Off

    SSLEngine on
    SSLCertificateFile    $LIVE/$host/fullchain.pem
    SSLCertificateKeyFile $LIVE/$host/privkey.pem
    SSLProtocol           -all +TLSv1.2 +TLSv1.3

EOF
    common_block "$upstream" "$name"
    echo "</VirtualHost>"
  } > "$AVAILABLE/$name-ssl.conf"
  create_link "$name-ssl"
}

log "modules Apache"
$ENABLE_MODULES >/dev/null 2>&1 || log "(modules déjà actifs ou commande indisponible)"

for i in "${!HOSTS[@]}"; do
  vhost_http "${NAMES[$i]}" "${HOSTS[$i]}" "${UPSTREAMS[$i]}"
  if [ "${CERTS[$i]}" = ok ]; then
    vhost_https "${NAMES[$i]}" "${HOSTS[$i]}" "${UPSTREAMS[$i]}"
    HTTPS_ON+=("${HOSTS[$i]}")
  else
    drop_link "${NAMES[$i]}-ssl"
    HTTPS_OFF+=("${HOSTS[$i]}")
  fi
done

if ! $CONFIGTEST >/dev/null 2>"$BACKUP/configtest.err"; then
  cat "$BACKUP/configtest.err" >&2
  restore
  $CONFIGTEST >/dev/null 2>&1 || die "la configuration d'origine ne passe pas non plus (voir $BACKUP)"
  die "configtest refusé, configuration d'origine restaurée (sauvegarde : $BACKUP)"
fi
$RELOAD
log "Apache rechargé"
echo "sauvegarde : $BACKUP"
echo "HTTP  actif : ${HOSTS[*]} (redirige vers https, sauf appels locaux)"
[ "${#HTTPS_ON[@]}" -gt 0 ] && echo "HTTPS actif : ${HTTPS_ON[*]}"
[ "${#HTTPS_OFF[@]}" -gt 0 ] && echo "HTTPS ABSENT (pas de certificat) : ${HTTPS_OFF[*]}, relancer ce script après l'obtention du certificat"
exit 0
