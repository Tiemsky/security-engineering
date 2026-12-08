#!/usr/bin/env bash
# Exécuté DANS un conteneur Debian : vrai Apache, faux upstreams. Monté : /tpl = templates/cutover.
# docker run --rm -v "$PWD/skills/ec2-cicd/templates/cutover":/tpl:ro -v "$PWD/tests/fixtures/ec2-cicd/cutover/test-apache-vhosts.sh":/t.sh:ro debian:bookworm-slim bash /t.sh
set -uo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq apache2 curl openssl python3 >/dev/null 2>&1 || { echo "installation impossible"; exit 2; }
API=api.exemple.ci; FRONT=www.exemple.ci
FAIL=0
ok() { echo "  OK    $*"; }
ko() { echo "  ECHEC $*"; FAIL=1; }
eq() { if [ "$2" = "$3" ]; then ok "$1"; else ko "$1 (attendu : $3 / obtenu : $2)"; fi; }
cat > /srv.py <<'PY'
import sys
from http.server import BaseHTTPRequestHandler, HTTPServer
name, port = sys.argv[1], int(sys.argv[2])
class H(BaseHTTPRequestHandler):
    protocol_version = 'HTTP/1.1'
    def _r(self):
        n = int(self.headers.get("Content-Length") or 0)
        if n: self.rfile.read(n)
        b = f"{name}|proto={self.headers.get('X-Forwarded-Proto')}|host={self.headers.get('Host')}|path={self.path}".encode()
        self.send_response(200); self.send_header("Content-Length", str(len(b))); self.send_header("Connection", "close"); self.end_headers(); self.wfile.write(b)
    do_GET = do_POST = _r
    def log_message(self, *a): pass
HTTPServer(("127.0.0.1", port), H).serve_forever()
PY
python3 /srv.py api 8110 & python3 /srv.py front 18160 &
mkdir -p /etc/app /etc/app-front
printf 'ProxyPass        / http://127.0.0.1:8110/ retry=0\nProxyPassReverse / http://127.0.0.1:8110/\n' > /etc/app/production-upstream.conf
printf 'ProxyPass        / http://127.0.0.1:18160/ retry=0\nProxyPassReverse / http://127.0.0.1:18160/\n' > /etc/app-front/production-upstream.conf
a2dissite -q 000-default >/dev/null 2>&1; a2enmod -q proxy proxy_http headers rewrite ssl >/dev/null 2>&1
echo "ServerName localhost" > /etc/apache2/conf-available/sn.conf; a2enconf -q sn >/dev/null 2>&1
apache2ctl start >/dev/null 2>&1; sleep 2
export RELOAD_CMD='apache2ctl -k graceful' BACKUP_ROOT=/root
IP=$(hostname -i | awk '{print $1}')
inst() { bash /tpl/apache-vhosts.sh "$API:/etc/app/production-upstream.conf" "$FRONT:/etc/app-front/production-upstream.conf"; }
local_get()  { curl -s -m 8 -H "Host: $1" "http://127.0.0.1$2"; }
ext_head()   { curl -s -m 8 -o /dev/null -w '%{http_code} %{redirect_url}' -H "Host: $1" "http://$IP$2"; }
tls_get()    { curl -sk -m 8 --resolve "$1:443:127.0.0.1" "https://$1$2"; }
tls_post()   { curl -sk -m 30 -o /dev/null -w '%{http_code}' --resolve "$1:443:127.0.0.1" "${@:3}" "https://$1$2"; }
links()      { ls /etc/apache2/sites-enabled | sort | tr '\n' ' '; }
sums()       { cat /etc/apache2/sites-available/*-exemple-ci*.conf | sha256sum | cut -c1-16; }

echo "== A. sans certificat"
OUT=$(inst 2>&1); RC=$?; echo "$OUT" | tail -3 | sed 's/^/    /'
eq "script terminé sans erreur" "$RC" 0
echo "$OUT" | grep -q "HTTPS ABSENT.*$API $FRONT" && ok "message HTTPS ABSENT pour les deux noms" || ko "message HTTPS ABSENT"
eq "appel local API proxifié sans redirection" "$(local_get $API /x)" "api|proto=https|host=$API|path=/x"
eq "appel local front proxifié" "$(local_get $FRONT /y)" "front|proto=https|host=$FRONT|path=/y"
eq "appel externe API : 301 vers l'hôte fixe" "$(ext_head $API '/p?q=1')" "301 https://$API/p?q=1"
R=$(ext_head evil.example /); case "$R" in "301 https://$API/"|"301 https://$FRONT/") ok "Host étranger : 301 vers un hôte fixe du serveur ($R)";; *) ko "Host étranger : redirection inattendue ($R)";; esac
mkdir -p /var/www/acme/.well-known/acme-challenge; echo jeton > /var/www/acme/.well-known/acme-challenge/t1
eq "défi ACME servi en HTTP depuis l'extérieur" "$(curl -s -m 8 -H "Host: $API" http://$IP/.well-known/acme-challenge/t1)" jeton
ls /etc/apache2/sites-enabled | grep -q ssl && ko "un vhost :443 est activé sans certificat" || ok "aucun vhost :443 sans certificat"

echo "== B. avec certificats"
mkcert() { mkdir -p /etc/letsencrypt/live/$1; openssl req -x509 -newkey rsa:2048 -nodes -days "${2:-30}" -subj "/CN=$1" -addext "subjectAltName=DNS:$1" -keyout /etc/letsencrypt/live/$1/privkey.pem -out /etc/letsencrypt/live/$1/fullchain.pem >/dev/null 2>&1; }
mkcert $API; mkcert $FRONT
OUT=$(inst 2>&1); RC=$?; echo "$OUT" | tail -3 | sed 's/^/    /'
eq "script terminé sans erreur" "$RC" 0
echo "$OUT" | grep -q "HTTPS actif : $API $FRONT" && ok "HTTPS actif pour les deux noms" || ko "HTTPS actif"
eq "API en https avec X-Forwarded-Proto=https" "$(tls_get $API /up)" "api|proto=https|host=$API|path=/up"
eq "front en https sur son propre upstream" "$(tls_get $FRONT /healthz)" "front|proto=https|host=$FRONT|path=/healthz"
head -c 30000000 /dev/zero > /big
eq "API laisse passer un gros envoi (la taille est limitée par l'application)" "$(tls_post $API /up --data-binary @/big)" 200
eq "front laisse passer un gros envoi" "$(tls_post $FRONT /up --data-binary @/big)" 200
grep -rq LimitRequestBody /etc/apache2/sites-available/*-exemple-ci*.conf && ko "LimitRequestBody présent" || ok "aucune directive LimitRequestBody inefficace"
eq "API accepte un petit corps" "$(tls_post $API /up -d x=1)" 200
curl -sk -m 8 --tls-max 1.1 --resolve $API:443:127.0.0.1 https://$API/up >/dev/null 2>&1 && ko "TLS 1.1 accepté" || ok "TLS 1.1 refusé"

echo "== C. relance (idempotence)"
L1=$(links); S1=$(sums)
inst >/dev/null 2>&1; eq "relance sans erreur" "$?" 0
eq "mêmes sites activés" "$(links)" "$L1"

echo "== D. certificat invalide : rien n'est modifié"
cp /etc/letsencrypt/live/$FRONT/fullchain.pem /root/fc.bak
echo "pas un certificat" > /etc/letsencrypt/live/$FRONT/fullchain.pem
OUT=$(inst 2>&1); RC=$?; echo "$OUT" | tail -2 | sed 's/^/    /'
[ "$RC" != 0 ] && ok "le script refuse" || ko "le script accepte un certificat invalide"
eq "vhosts inchangés" "$(sums)" "$S1"
eq "liens inchangés" "$(links)" "$L1"
cp /root/fc.bak /etc/letsencrypt/live/$FRONT/fullchain.pem
mkcert wrong.example; cp /etc/letsencrypt/live/wrong.example/fullchain.pem /etc/letsencrypt/live/$FRONT/fullchain.pem
OUT=$(inst 2>&1); RC=$?; echo "$OUT" | tail -1 | sed 's/^/    /'
[ "$RC" != 0 ] && ok "certificat d'un autre nom refusé" || ko "certificat d'un autre nom accepté"
cp /root/fc.bak /etc/letsencrypt/live/$FRONT/fullchain.pem
mkcert old.example 1; touch -d '3 days ago' /etc/letsencrypt/live/old.example/fullchain.pem
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=$API" -addext "subjectAltName=DNS:$API" -keyout /root/k2.pem -out /root/c2.pem >/dev/null 2>&1
eq "après remise du bon certificat, le script repasse" "$(inst >/dev/null 2>&1; echo $?)" 0

echo "== E. configtest refusé : restauration complète"
cat > /ct.sh <<'SH'
#!/bin/sh
if [ -e /failnext ]; then rm -f /failnext; echo "Syntax error simulée" >&2; exit 1; fi
exec apache2ctl configtest
SH
chmod +x /ct.sh
rm -f /etc/apache2/sites-enabled/www-exemple-ci-ssl.conf /etc/apache2/sites-available/www-exemple-ci-ssl.conf
L2=$(links); S2=$(sums)
touch /failnext
OUT=$(CONFIGTEST_CMD=/ct.sh inst 2>&1); RC=$?; echo "$OUT" | tail -2 | sed 's/^/    /'
[ "$RC" != 0 ] && ok "le script échoue" || ko "le script ne signale pas l'échec"
eq "vhosts restaurés à l'identique" "$(sums)" "$S2"
eq "liens restaurés" "$(links)" "$L2"
eq "Apache sert toujours l'API" "$(local_get $API /z)" "api|proto=https|host=$API|path=/z"
eq "l'API en https répond encore" "$(tls_get $API /up)" "api|proto=https|host=$API|path=/up"

echo "== F. arguments et site unique"
bash /tpl/apache-vhosts.sh >/dev/null 2>&1; [ $? != 0 ] && ok "sans argument : refus" || ko "sans argument accepté"
L3=$(links); S3=$(sums)
bash /tpl/apache-vhosts.sh "evil;host:/etc/app/production-upstream.conf" >/dev/null 2>&1; [ $? != 0 ] && ok "hôte piégé refusé" || ko "hôte piégé accepté"
bash /tpl/apache-vhosts.sh "$API:/etc/app/../etc/passwd" >/dev/null 2>&1; [ $? != 0 ] && ok "chemin d'upstream piégé refusé" || ko "chemin piégé accepté"
bash /tpl/apache-vhosts.sh "$API:/etc/app/absent.conf" >/dev/null 2>&1; [ $? != 0 ] && ok "upstream absent refusé" || ko "upstream absent accepté"
bash /tpl/apache-vhosts.sh "$API:/etc/app/production-upstream.conf" "$API:/etc/app/production-upstream.conf" >/dev/null 2>&1; [ $? != 0 ] && ok "hôte en double refusé" || ko "hôte en double accepté"
bash /tpl/apache-vhosts.sh "$API" >/dev/null 2>&1; [ $? != 0 ] && ok "argument sans upstream refusé" || ko "argument sans upstream accepté"
eq "les refus ne modifient rien (vhosts)" "$(sums)" "$S3"; eq "les refus ne modifient rien (liens)" "$(links)" "$L3"
bash /tpl/apache-vhosts.sh "$API:/etc/app/production-upstream.conf" >/dev/null 2>&1; eq "site unique : accepté" "$?" 0
eq "site unique : l'API répond en https" "$(tls_get $API /one)" "api|proto=https|host=$API|path=/one"

echo; [ $FAIL = 0 ] && echo "TOUS LES CONTRÔLES PASSENT" || { echo "DES CONTRÔLES ONT ÉCHOUÉ"; exit 1; }
