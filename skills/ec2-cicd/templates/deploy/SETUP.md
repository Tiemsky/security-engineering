# Déploiement — __APP__ (EC2, staging + production)

Généré par l'agent `cicd-engineer` (skill `ec2-cicd`). Ce guide liste **tout ce qui se fait à la main, une seule fois**.
La pipeline ne crée ni serveur, ni rôle, ni secret : elle utilise ce que tu prépares ici.

| | |
|---|---|
| Branches | `develop` → **staging**, `main` → **production** (approbation requise) |
| Transport | __TRANSPORT__ |
| Registry | __REGISTRY__ |
| Secrets de l'app | __SECRETS__ |
| Proxy sur la machine | __PROXY__ — ports blue/green staging `__STAGING_PORTS__`, production `__PRODUCTION_PORTS__` |
| Dépôt GitHub | `__GITHUB_REPO__` — région AWS `__AWS_REGION__` |

## Comment ça marche

```
PR ─► CI (Pint, Larastan, tests, composer/npm audit, gitleaks)
push develop/main ─► CI ─► build image + bundle ─► Trivy (HIGH/CRITICAL corrigeables = échec)
  ─► ECR <repo>:<sha> + <repo>:release-<sha> (tags immuables)
  ─► job « deploy » dans l'environnement GitHub (production : attend ton approbation)
  ─► OIDC → rôle AWS temporaire → commande SSM « __APP__-<env>-release » (pas de SSH)
  ─► sur la machine : .env généré depuis SSM → migrations → slot inactif (blue/green)
     → /up OK → bascule du proxy → arrêt de l'ancien slot
```
Si une étape échoue avant la bascule, **l'ancienne version continue de servir**. Chaque job commence
par un contrôle de configuration qui dit exactement quelle variable manque et où la définir.

## Choisis ton parcours

| Situation | Étapes |
|---|---|
| **A. Nouveau projet** (rien ne tourne encore sur la machine) | 1 → 2 → 3 → 4 → **5A** → 6 → 7 → **8A** → 9 → 10 |
| **B. Projet existant** à migrer (un ancien déploiement tourne déjà) | 1 → 2 → 3 → 4 → **5B** → 6 → 7 → **8B** → 9 → 10 → **11** |

| **C. Production existante ailleurs** à basculer vers cette machine (DNS chez un tiers) | parcours A ou B jusqu'à l'étape 7 en `production`, puis la section **Bascule d'une production existante** |

Fais d'abord **staging** de bout en bout, puis recommence les étapes 3 à 10 avec `production`.

---

## 1. Outils et vocabulaire (5 min)

- **Console AWS** : https://console.aws.amazon.com, avec un compte **administrateur**.
- **Région** ≠ **zone** : `us-east-1` est une région, `us-east-1f` une zone (un datacenter). On utilise
  toujours la **région** = le nom sans la lettre finale. Choisis-la en haut à droite de la console.
- **CloudShell** : icône **`>_`** en haut de la console — un terminal déjà authentifié avec ton compte
  admin. **Toutes les commandes `aws …` de ce guide se lancent dans CloudShell**, jamais en SSH sur le
  serveur (le serveur a son propre rôle, volontairement limité : `AccessDeniedException` si tu essaies).
- **`gh`** sur ton poste (`gh auth status` doit être OK) pour les réglages GitHub.
- Envoyer un fichier dans CloudShell : *Actions → Upload file*.

## 2. Ressources AWS de l'application — une fois par app (5 min)

1. Récupère les deux modèles sur ton poste (sans changer de branche) puis envoie-les dans CloudShell :
   ```bash
   git fetch origin && git show origin/develop:deploy/aws/app-shared.cfn.yml > ~/Downloads/app-shared.cfn.yml \
     && git show origin/develop:deploy/aws/app-env.cfn.yml > ~/Downloads/app-env.cfn.yml
   ```
2. Dans CloudShell — le fournisseur OIDC GitHub existe-t-il déjà dans le compte (un seul par compte) ?
   ```bash
   aws iam list-open-id-connect-providers | grep -q token.actions.githubusercontent.com && echo "OIDC: existe" || echo "OIDC: à créer"
   ```
3. Crée les ressources partagées — **`true` seulement si « à créer »**, sinon `false` :
   ```bash
   aws cloudformation deploy --stack-name __APP__-cicd-shared --template-file app-shared.cfn.yml --capabilities CAPABILITY_NAMED_IAM --parameter-overrides AppName=__APP__ GitHubRepo=__GITHUB_REPO__ CreateOidcProvider=false
   ```
   Attendu : `Successfully created/updated stack`. Crée le dépôt ECR `__APP__` (tags immuables, scan) et le
   rôle `__APP__-gh-build` (utilisable seulement depuis `main`/`develop` de `__GITHUB_REPO__`).

⚠️ **`GitHubRepo` = le préfixe du sujet OIDC**, pas toujours `owner/repo`. Les dépôts récents utilisent un format
immuable (`owner@123/repo@456`). Vérifie avant de créer les stacks et passe la valeur **sans `repo:`** :
`gh api repos/__GITHUB_REPO__/actions/oidc/customization/sub --jq .sub_claim_prefix`
Sinon : `Not authorized to perform sts:AssumeRoleWithWebIdentity`.

## 3. La machine de l'environnement (10 min) — remplace `<env>` par `staging` ou `production`

1. **EC2 → Instances** : clique sur la machine. Note l'**ID** (`i-…`) et le champ **Rôle IAM**.
2. **Rôle IAM** :
   - *vide* → **IAM → Rôles → Créer un rôle** → Service AWS → **EC2** → coche `AmazonSSMManagedInstanceCore`
     → nom `__APP__-<env>-ec2` → créer ; puis **EC2 → instance → Actions → Sécurité → Modifier le rôle IAM**.
   - *déjà rempli* → vérifie que la policy SSM y est, sinon ajoute-la :
     ```bash
     aws iam list-attached-role-policies --role-name <NOM_DU_ROLE> --query 'AttachedPolicies[].PolicyName' --output text
     aws iam attach-role-policy --role-name <NOM_DU_ROLE> --policy-arn arn:aws:iam::aws:policy/AmazonSSMManagedInstanceCore
     ```
   ⚠️ Si ce rôle est **partagé par plusieurs applications**, chacune pourra lire les secrets des autres
   (`/__APP__/<env>/*`). Acceptable en staging ; en production préfère une machine ou un rôle dédié.
3. **La machine est-elle joignable par SSM ?** (attendre ~5 min après l'ajout du rôle)
   ```bash
   aws ssm describe-instance-information --query 'InstanceInformationList[].[InstanceId,PingStatus]' --output text
   ```
   Ton ID doit être `Online`. Sinon, sur le serveur : `sudo snap restart amazon-ssm-agent`, puis réessaie.
4. **Ressources de l'environnement + tag** :
   ```bash
   aws cloudformation deploy --stack-name __APP__-cicd-<env> --template-file app-env.cfn.yml --capabilities CAPABILITY_NAMED_IAM --parameter-overrides AppName=__APP__ Environment=<env> GitHubRepo=__GITHUB_REPO__ InstanceRoleName=<NOM_DU_ROLE>
   aws ec2 create-tags --resources <INSTANCE_ID> --tags Key=Deploy-__APP__-<env>,Value=true
   ```
   ⚠️ **Changement de machine : retire d'abord le tag de l'ancienne.** Chaque livraison part vers **toutes** les
   machines qui le portent, secrets compris. La liste doit ensuite ne contenir que la nouvelle :
   ```bash
   aws ec2 delete-tags --resources <ANCIEN_ID> --tags Key=Deploy-__APP__-<env>
   aws ec2 describe-instances --filters Name=tag:Deploy-__APP__-<env>,Values=true --query 'Reservations[].Instances[].InstanceId'
   ```
   Le rôle de déploiement ne peut lancer **que** la commande `__APP__-<env>-release`, et **seulement** sur les
   machines portant ce tag. Une machine partagée porte simplement un tag par app et par environnement.
5. **Les valeurs pour GitHub** :
   ```bash
   for s in __APP__-cicd-shared __APP__-cicd-<env>; do aws cloudformation describe-stacks --stack-name $s --query 'Stacks[0].Outputs[].[OutputKey,OutputValue]' --output text; done
   ```

### Base de données : conteneur en staging, RDS en production
La topologie est la même dans les deux environnements. En production, la base vient de RDS : ajoute ces paramètres
dans `/__APP__/production/`, et la base en conteneur n'est plus démarrée sur la machine.

| Paramètre | Valeur |
|---|---|
| `EXTERNAL_SERVICES` | `postgres` (noms des services de `STATEFUL_SERVICES` fournis ailleurs) |
| `DB_HOST` / `DB_PORT` | adresse et port de l'instance RDS |
| `DB_DATABASE` / `DB_USERNAME` / `DB_PASSWORD` | base et utilisateur **propres à l'application**, jamais l'administrateur |
| `DB_SSLMODE` | `require` (RDS impose le chiffrement) |

Même version majeure de PostgreSQL en conteneur (staging, CI) et sur RDS. Image `postgres:18` : monter le volume
sur `/var/lib/postgresql` (et non `/var/lib/postgresql/data`).

## 4. GitHub — variables et environnements (5 min, sur ton poste)

Ce sont des **variables**, pas des secrets : aucune valeur sensible. En mode SSM, **aucun secret GitHub**.
```bash
R=__GITHUB_REPO__
gh variable set APP_NAME           --repo $R --body __APP__
gh variable set AWS_REGION         --repo $R --body __AWS_REGION__
gh variable set ECR_REPOSITORY     --repo $R --body <RepositoryUri>
gh variable set AWS_BUILD_ROLE_ARN --repo $R --body <BuildRoleArn>
```
Environnement **staging** (déployable seulement depuis `develop`) :
```bash
gh api -X PUT repos/$R/environments/staging --input - <<< '{"deployment_branch_policy":{"protected_branches":false,"custom_branch_policies":true}}'
gh api -X POST repos/$R/environments/staging/deployment-branch-policies -f name=develop
gh variable set AWS_DEPLOY_ROLE_ARN --repo $R --env staging --body <DeployRoleArn de la stack staging>
```
Environnement **production** (depuis `main`, **ton approbation** à chaque déploiement) :
```bash
ME=$(gh api user --jq .id)
gh api -X PUT repos/$R/environments/production --input - <<< "{\"reviewers\":[{\"type\":\"User\",\"id\":$ME}],\"deployment_branch_policy\":{\"protected_branches\":false,\"custom_branch_policies\":true}}"
gh api -X POST repos/$R/environments/production/deployment-branch-policies -f name=main
gh variable set AWS_DEPLOY_ROLE_ARN --repo $R --env production --body <DeployRoleArn de la stack production>
```
Seul développeur ? N'active pas *Prevent self-review* : tu ne pourrais plus approuver tes propres déploiements.
⚠️ **Dépôt privé sans offre adaptée** : `reviewers` est refusé (HTTP 422, *billing plan*). Crée alors l'environnement
sans cette clé **et retire `push: branches: [main]` de `deploy-production.yml`** (garde `workflow_dispatch`) : sinon
chaque push sur `main` déploie la production sans aucune approbation.
Dependabot : `target-branch: develop` dans `.github/dependabot.yml`, pour que les mises à jour passent par le staging.
Équivalent web : *Settings → Environments* et *Settings → Secrets and variables → Actions → Variables*.

Vérification : `gh variable list --repo $R` et `gh variable list --repo $R --env <env>`.

## 5. Les secrets de l'application → SSM Parameter Store

Une clé = un paramètre chiffré `/__APP__/<env>/CLÉ`. Le `.env` est **regénéré à chaque déploiement**
(fichier `0640`, monté en lecture seule) : une rotation = modifier le paramètre puis redéployer.
Interdits dans une valeur : apostrophe `'` et retour à la ligne (stocker ces valeurs en base64).

### 5A. Nouveau projet
Dans CloudShell, une commande par clé (pense à toutes celles de `.env.example`) :
```bash
P=/__APP__/<env>
aws ssm put-parameter --overwrite --type SecureString --name $P/APP_KEY --value="base64:$(openssl rand -base64 32)"
aws ssm put-parameter --overwrite --type SecureString --name $P/APP_ENV --value=<env>
aws ssm put-parameter --overwrite --type SecureString --name $P/APP_DEBUG --value=false
aws ssm put-parameter --overwrite --type SecureString --name $P/APP_URL --value=https://<domaine>
aws ssm put-parameter --overwrite --type SecureString --name $P/DB_PASSWORD --value="$(openssl rand -base64 24 | tr -d "/+=")"
# … une ligne par clé restante
```

### 5B. Projet existant (reprendre son `.env` actuel)
1. Sur ton poste : `scp <serveur>:<chemin>/.env ~/Downloads/app-<env>.env`
2. Valeurs qui utilisent `${…}` : l'ancien `.env` les remplaçait, SSM les garde **telles quelles**.
   `grep -nE '\$\{' app-<env>.env` ne doit rien afficher, sinon écris la valeur réelle avant l'import.
3. CloudShell → *Upload file* → `app-<env>.env`, puis :
   ```bash
   grep -E '^[A-Z][A-Z0-9_]*=' app-<env>.env | while IFS= read -r line; do
     line="${line%$'\r'}"; k="${line%%=*}"; v="${line#*=}"      # ne JAMAIS découper avec IFS='=' : le « = » final serait perdu
     case $v in \"*\") v="${v#\"}"; v="${v%\"}";; \'*\') v="${v#\'}"; v="${v%\'}";; esac
     [ -n "$v" ] || { echo "vide, ignoré: $k"; continue; }
     aws ssm put-parameter --overwrite --type SecureString --name "/__APP__/<env>/$k" --value="$v" >/dev/null && echo "ok $k"
   done
   ```
4. Ajoute les valeurs qui étaient en dur dans l'**ancien compose** (`environment:` : `APP_ENV`, `APP_URL`…) :
   ```bash
   for kv in APP_ENV=<env> APP_DEBUG=false APP_URL=https://<domaine>; do aws ssm put-parameter --overwrite --type SecureString --name "/__APP__/<env>/${kv%%=*}" --value="${kv#*=}" >/dev/null && echo "ok ${kv%%=*}"; done
   ```
5. **Compare avant de basculer** : sur le serveur, les valeurs lues dans SSM doivent être identiques au `.env`
   (n'afficher que les noms des clés différentes) — c'est ce contrôle qui a révélé une `APP_KEY` tronquée.
6. Efface les copies : `shred -u app-<env>.env` (CloudShell) et `rm ~/Downloads/app-<env>.env` (poste).

Vérification (noms seulement, jamais les valeurs) :
```bash
aws ssm get-parameters-by-path --path /__APP__/<env>/ --query 'Parameters[].Name' --output text | tr '\t' '\n'
```

### 5C. Isoler les secrets de production
`AmazonSSMManagedInstanceCore` autorise `ssm:GetParameter` sur **tous** les paramètres : toute machine qui connaît
un nom peut le lire, y compris le staging, a fortiori avec un **rôle partagé**. Interdiction explicite (CloudShell),
à poser sur chaque rôle utilisé par des machines non-prod (ou sur le rôle partagé) :
```bash
cat > deny.json <<'EOF'
{"Version":"2012-10-17","Statement":[{"Effect":"Deny",
 "Action":["ssm:GetParameter","ssm:GetParameters","ssm:GetParametersByPath","ssm:GetParameterHistory"],
 "Resource":["arn:aws:ssm:__AWS_REGION__:<COMPTE>:parameter/__APP__/production","arn:aws:ssm:__AWS_REGION__:<COMPTE>:parameter/__APP__/production/*"],
 "Condition":{"ArnNotEquals":{"ec2:SourceInstanceARN":"arn:aws:ec2:__AWS_REGION__:<COMPTE>:instance/<INSTANCE_PROD>"}}}]}
EOF
aws iam put-role-policy --role-name <ROLE> --policy-name __APP__-production-only-from-prod --policy-document file://deny.json
```
Preuve, depuis chaque serveur (n'affiche que le nom) :
`aws ssm get-parameter --region __AWS_REGION__ --name /__APP__/production/APP_ENV --query Parameter.Name --output text`
→ `AccessDeniedException` hors prod, le nom sur la prod. Les autres applications **de la machine de prod** gardent l'accès.

## 6. Préparer la machine — `bootstrap.sh` (2 min, en SSH sur le serveur)

Prérequis : `docker` (+ compose v2), `jq`, `aws` (snap OK), et le proxy (`nginx` ou `apache2`) :
`for c in docker jq aws flock nginx apache2ctl; do printf '%-10s %s\n' $c "$(command -v $c || echo ABSENT)"; done`

Quel proxy sert réellement le site ? `sudo ss -ltnp | grep -E ':(80|443) '` → passe `--proxy nginx` ou `--proxy apache`.

Bootstrap depuis `develop`, **sans toucher** à un éventuel dossier de déploiement existant :
```bash
git clone -q --depth 1 --branch develop git@github.com:__GITHUB_REPO__.git /tmp/app-boot   # ou, depuis un checkout existant : git archive origin/develop deploy | tar -x -C /tmp/app-boot
sudo /tmp/app-boot/deploy/bootstrap.sh --app __APP__ --env <env> --mode ssm --registry ecr \
  --image-repo <RepositoryUri> --region __AWS_REGION__ --proxy <nginx|apache> \
  --blue-port <port-blue> --green-port <port-green> [--compose-project <nom-actuel>]
sudo __APP__-release --env <env> --action status      # attendu : active_slot=none
rm -rf /tmp/app-boot
```
- **Ports** : deux ports libres (`sudo ss -ltn | grep -E ':<port>\b'` ne doit rien afficher). Sur une machine
  partagée, ne réutilise jamais les ports d'une autre app.
- **Projet existant (5B)** : `--compose-project` = le nom de projet compose actuel (par défaut le nom du
  dossier où tournait `docker compose`). Sinon compose crée des volumes **vides** au lieu de rattacher les données.
- En mode Nginx, le bootstrap déclare aussi l'upstream `__APP_ID___<env>` dans `/etc/nginx/conf.d/` (sans effet tant
  qu'aucun vhost ne l'utilise).

## 7. Premier déploiement

Push/merge sur `develop` (staging) — ou *Actions → Deploy staging → Re-run all jobs*. Production : merge
sur `main` puis **Review deployments → Approve** dans le run.

Attendu dans le job *deploy* :
```
.env rendered from SSM (N keys, values not shown)
migrations (one-off, pre-switch)…
health check http://127.0.0.1:<port-blue>/up …
smoke check <route> → 200
✓ traffic on blue (:<port-blue>)
```
Vérification sur le serveur : une route qui **lit la base**, pas seulement `/up` (qui peut répondre 200 alors
que toute l'API est en erreur) : `curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:<port-blue><route>` → `200`.

## 8. Brancher le proxy sur le blue/green

Une seule fois. Ensuite chaque déploiement réécrit `/etc/__APP__/<env>-upstream.conf` et recharge le proxy tout seul.

### 8A. Nouveau projet — créer le vhost (Nginx)
```bash
sudo tee /etc/nginx/sites-available/__APP__-<env>.conf >/dev/null <<'EOF'
server {
    listen 80;
    server_name <domaine>;
    client_max_body_size 20m;
    location / {
        proxy_pass http://__APP_ID___<env>;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $scheme;
    }
}
EOF
sudo ln -s /etc/nginx/sites-available/__APP__-<env>.conf /etc/nginx/sites-enabled/
sudo nginx -t && sudo systemctl reload nginx
sudo certbot --nginx -d <domaine> --redirect      # HTTPS (le DNS du domaine doit déjà pointer sur la machine)
```
Apache : vhost avec `ProxyPreserveHost On`, `RequestHeader set X-Forwarded-Proto "https"` et
`Include /etc/__APP__/<env>-upstream.conf` (`a2enmod proxy proxy_http headers`), puis `certbot --apache`.

### 8B. Projet existant — basculer les vhosts actuels
1. Trouve **tous** les vhosts qui pointent vers l'ancien port (`sites-enabled` ne contient que des liens :
   cherche dans `sites-available`, avec le port plutôt que le domaine) :
   ```bash
   sudo grep -rn '<ancien-port>' /etc/nginx/sites-available/ /etc/nginx/conf.d/
   ```
2. Bascule avec sauvegarde et **restauration automatique** si `nginx -t` échoue (liste les fichiers trouvés) :
   ```bash
   bash   # ouvre un shell bash (la boucle sur $F ne fonctionne pas dans zsh) ; `exit` à la fin
   TS=$(date +%Y%m%d%H%M%S); F="/etc/nginx/sites-available/<fichier1>.conf /etc/nginx/sites-available/<fichier2>.conf"
   for f in $F; do sudo cp "$f" "/root/$(basename "$f").bak.$TS"; done
   sudo sed -i 's#proxy_pass http://127.0.0.1:<ancien-port>;#proxy_pass http://__APP_ID___<env>;#' $F
   if sudo nginx -t; then sudo systemctl reload nginx && echo "✅ BASCULE OK"; else for f in $F; do sudo cp "/root/$(basename "$f").bak.$TS" "$f"; done; echo "❌ restauré"; fi
   grep -n proxy_pass $F
   ```
   Ne touche pas aux `proxy_pass` d'autres services (ex. WebSocket/Reverb sur un autre port).
3. Vérifie : `curl -fsS -o /dev/null -w '%{http_code}\n' https://<domaine>/up` → `200`.
   Retour arrière : restaurer les `/root/*.bak.$TS`, `sudo systemctl reload nginx`.
   Apache : remplace `ProxyPass`/`ProxyPassReverse` vers l'ancien port par `Include /etc/__APP__/<env>-upstream.conf`,
   puis `sudo apache2ctl configtest && sudo systemctl reload apache2`.

### 8C. Machine **déjà en blue/green** avec les mêmes services `app-blue` / `app-green`
⚠️ Ici le premier déploiement **recrée un slot et arrête l'autre**, celui qui sert le trafic. Si le proxy lit
encore l'ancien fichier d'upstream à ce moment-là : **coupure**. Donc, après le bootstrap et **avant** le premier
déploiement, avec l'ancienne pipeline désactivée (`gh workflow disable <fichier>`) :
1. Écrire dans `/etc/__APP__/<env>-upstream.conf` le port **actuellement servi** (copie de l'ancien fichier).
2. Copier le slot actif (`blue`/`green`) dans `/opt/__APP__/<env>/state/active_slot`.
3. Faire pointer le proxy sur le nouveau fichier, tester, recharger : le trafic ne change pas.
4. Seulement ensuite, déployer. Les services de base de données doivent être définis **à l'identique**
   (`docker compose … config --hash <service>` = label `com.docker.compose.config-hash` du conteneur),
   sinon compose les recrée (courte interruption) : sauvegarde obligatoire avant.

## 9. Tester le rollback

Le rollback revient à la **release précédente** : il faut donc **deux** déploiements réussis (deux commits
différents ; redéployer le même commit ne compte pas). Les migrations ne sont **pas** annulées : elles doivent
rester rétro-compatibles. Un second rollback revient à la version la plus récente.

⚠️ **Le bouton « Run workflow » n'existe que pour un fichier présent sur la branche par défaut** (souvent `main`).
C'est une règle GitHub pour les workflows lancés à la main (`workflow_dispatch`) : tant que `rollback.yml` (ou
`deploy-production.yml`) n'est que sur `develop`, il n'apparaît pas dans *Actions*.
Branche par défaut : `gh repo view <owner>/<repo> --json defaultBranchRef --jq .defaultBranchRef.name`.
Attention : merger vers `main` déclenche un **déploiement en production** si un workflow se lance sur push `main`.

### 9A. Sur la machine (marche tout de suite, même script que le workflow)
```bash
sudo __APP__-release --env <env> --action status      # noter « current » et « previous »
sudo __APP__-release --env <env> --action rollback
curl -fsS -o /dev/null -w '%{http_code}\n' https://<domaine>/up          # attendu : 200
sudo __APP__-release --env <env> --action status      # « current » = l'ancien « previous »
```
Des `curl: (56) Connection reset` pendant le health check sont normaux : le conteneur démarre, le script réessaie.

### 9B. Depuis GitHub (quand `rollback.yml` est sur la branche par défaut)
*Actions → Rollback → Run workflow* → environnement `<env>`. Pour **staging**, choisis
*Use workflow from : `develop`* (l'environnement staging n'accepte que `develop`) ; pour **production**, `main`.
Puis redéploie la dernière version (second rollback, ou *Deploy staging* sur le dernier commit).

## 10. Protections GitHub (recommandé)
- Branches `main` et `develop` : PR obligatoire + check **CI** requis, pas de force-push.
- *Settings → Code security* : Dependabot alerts + secret scanning / push protection.
- Les actions sont épinglées par SHA ; Dependabot (`.github/dependabot.yml`) les met à jour chaque semaine.

## 11. Nettoyage après migration (parcours B)
- Anciens conteneurs qui ne servent plus (ex. ancien `app` + `web`) : `docker rm -f <conteneurs>`
  (les données sont dans des **volumes**, pas dans les conteneurs).
- Anciens secrets GitHub (clés SSH, `.env` base64…) : `gh secret list --repo __GITHUB_REPO__` puis
  `gh secret delete <NOM> --repo __GITHUB_REPO__` — une fois que **plus aucun workflow, sur aucune branche**,
  ne les référence.
- Anciens workflows/scripts de déploiement : dans une PR dédiée, après un premier déploiement réussi.

## Mettre les workers en pause (bascule depuis un autre serveur, maintenance)
Sur la machine, **avant** le déploiement : `sudo touch /opt/__APP__/<env>/state/workers_paused`. Les déploiements et
rollbacks suivants ne démarrent ni worker ni planificateur (le journal l'indique : `workers PAUSED`). Pour les
démarrer : `sudo rm /opt/__APP__/<env>/state/workers_paused`, puis relancer le déploiement du même commit.
⚠️ Deux installations branchées sur la même base ne doivent jamais avoir leurs workers actifs en même temps.

## Bascule d'une production existante vers cette machine

À lire quand la production tourne déjà ailleurs (ancien serveur, ancienne base) et que le DNS n'est pas à toi (registre,
administration). Principe : la nouvelle production se construit **à côté**, se teste sans DNS, et le DNS ne change qu'à la
fin. L'ancien serveur n'est jamais touché : le retour arrière est de repointer le DNS. Les scripts sont dans
`templates/cutover/` du skill (à copier dans `deploy/cutover/`) et sont testés ; chacun refuse d'agir quand une garde échoue.

| # | Étape | Où | Garde |
|---|---|---|---|
| 1 | Préparer `DB_HOST_NEXT`, `DB_USERNAME_NEXT`, `DB_PASSWORD_NEXT` dans `/__APP__/production/` (§5) | CloudShell | — |
| 2 | `PREFIX=/__APP__/production EXPECT_DB=<base> EXPECT_HOST_GLOB='<motif RDS>' bash promote-params.sh` : copie `*_NEXT` vers les paramètres actifs, ajoute `DB_SSLMODE=require` et `EXTERNAL_SERVICES=postgres` | CloudShell | S'arrête **sans rien écrire** si l'hôte n'est pas la base RDS attendue, si la base n'est pas `EXPECT_DB`, ou s'il manque un identifiant. N'affiche jamais le mot de passe, affiche les versions pour le retour arrière |
| 3 | Poser le marqueur des workers **avant** le premier déploiement (section précédente) | serveur | Deux installations sur une même base n'ont jamais leurs workers actifs ensemble |
| 4 | *Deploy production*, `migrate` coché : migrations sur la **copie** de la base, puis bascule du slot local | GitHub | Une migration en échec ne bascule rien |
| 5 | Vérifier en lecture seule : conteneur sain, `/up` en 200 sur le port du slot, `.env` visant la bonne base (sans mot de passe), migrations toutes jouées, aucun worker | serveur | — |
| 6 | Vhosts : `sudo bash apache-vhosts.sh <hôte>:<fichier-upstream> [...]` (un ou plusieurs sites). Test sans DNS : `curl -H 'Host: <hôte>' http://127.0.0.1/up` sur la machine (appel local, sans redirection) | serveur | Sauvegarde, `configtest` avant rechargement, restauration complète si refusé ; un certificat invalide est refusé **avant** toute modification |
| 7 | Certificats si le domaine appartient à un tiers : voir ci-dessous | serveur + tiers | Refuse de lancer certbot tant que les CNAME ne sont pas publiés |
| 8 | Comparer les données : la copie de la base date d'un jour donné, l'ancien serveur a écrit depuis. Décider d'une fenêtre sans écriture ou d'une dernière synchronisation | — | Ce qui s'écrit sur la nouvelle base après la bascule n'existe pas sur l'ancienne |
| 9 | Bascule : retirer le marqueur des workers, **redéployer le même commit**, puis le tiers change le DNS (TTL à 300 s la veille). L'ancien serveur relaie pendant la propagation | serveur, tiers | — |

**Certificats avant le changement de DNS** (domaine d'un tiers). `certbot --apache` et HTTP-01 exigent que le nom vise déjà
la machine : impossible. On utilise la validation DNS-01 **déléguée** :
1. Le tiers publie une fois, TTL 300 s, `_acme-challenge.<hôte>` CNAME `<étiquette>.acme.<ta-zone>` (un par nom). Demande-lui
   aussi s'il existe un enregistrement CAA qui restreint les autorités de certification. Les noms `*.acme.<ta-zone>` n'ont
   aucun enregistrement : le hook y écrit le TXT le temps de la validation.
2. `aws cloudformation deploy --template-file acme-dns.cfn.yml --capabilities CAPABILITY_IAM --parameter-overrides InstanceRoleName=<rôle>
   HostedZoneId=<zone> ChallengeNames=<étiquette>.acme.<ta-zone>,...` : ajoute au rôle de l'instance le droit d'écrire des TXT sur
   **ces noms seulement**, dans **cette zone seulement**.
3. Sur la machine (certbot, dnsutils et l'AWS CLI présents) : `ACME_EMAIL=<équipe> HOSTED_ZONE_ID=<zone> ALIAS_ZONE=<ta-zone>
   ACME_DOMAINS="<hôte>=<étiquette> ..." ACME_CONF=/etc/__APP__/acme.conf HOOK_DEST=/usr/local/sbin/__APP__-acme-dns-hook STAGING=1
   sudo -E bash issue-certs.sh` (essai sans quota), puis la même commande sans `STAGING=1`. Le certificat est nommé d'après
   l'hôte, comme `apache-vhosts.sh` l'attend. Relancer ensuite `apache-vhosts.sh` pour créer les vhosts `:443`.
4. Le renouvellement est automatique (minuteur de certbot, hook de rechargement d'Apache installé) : contrôler avec
   `sudo certbot renew --dry-run`.

À retenir (appris en conditions réelles) :
- Un certificat illisible, expiré, d'un autre nom ou sans sa clé **passe `configtest` mais fait échouer le rechargement
  d'Apache**, donc tous ses sites : `apache-vhosts.sh` le vérifie avant d'écrire quoi que ce soit.
- `LimitRequestBody` n'est pas appliqué par Apache en mandataire : la taille des envois se limite dans l'application.
- L'AWS CLI installée par snap (`/snap/bin/aws`) n'est pas dans le `PATH` du minuteur de certbot : le hook la retrouve seul.
- Le workflow *Deploy production* n'apparaît (et ne se lance) qu'une fois ses fichiers sur la branche par défaut : la PR
  `develop` → `main` est un prérequis, sans effet de déploiement tant que le déclencheur est manuel.
- Pour vérifier la base réellement visée, lire le `.env` rendu sur la machine (`/opt/__APP__/<env>/shared/.env`) en filtrant les
  clés `DB_HOST`, `DB_DATABASE`, `DB_USERNAME`, `DB_SSLMODE`, `APP_ENV`, `APP_DEBUG` : jamais `DB_PASSWORD`.
- Le test des scripts sans réseau ne prouve pas l'émission réelle par Let's Encrypt : l'essai `STAGING=1` la prouve.

## 12. Au quotidien : ajouter, modifier ou supprimer une variable

On change **SSM**, puis on **redéploie**. Ne jamais éditer le `.env` sur le serveur : il est regénéré à chaque déploiement.

1. CloudShell (`<env>` = `staging` ou `production`) :
   ```bash
   aws ssm put-parameter --overwrite --type SecureString --name /__APP__/<env>/MA_VARIABLE --value="ma valeur"
   read -rs V && aws ssm put-parameter --overwrite --type SecureString --name /__APP__/<env>/MON_SECRET --value="$V"; unset V   # secret : saisie masquée
   aws ssm delete-parameter --name /__APP__/<env>/MA_VARIABLE
   aws ssm get-parameters-by-path --path /__APP__/<env>/ --query 'Parameters[].Name' --output text | tr '\t' '\n'   # noms seulement
   ```
2. Appliquer :
   - **staging** : *Actions →* le run *Deploy staging* **le plus récent** *→ Re-run all jobs* (un ancien run redéploierait
     un ancien code). L'image déjà dans ECR est réutilisée.
   - **production** : *Actions → Deploy production → Run workflow* (`main`), `migrate` décoché si seule une variable change, puis approuver.

À savoir : le **rollback ne relit pas SSM** (il garde le `.env` courant) · pas d'apostrophe `'`, de retour à la ligne ni
de `${AUTRE}` dans une valeur · une variable fixée dans `environment:` du compose l'emporte sur SSM · quand le code a
besoin d'une nouvelle variable, la créer dans SSM (les deux environnements) **avant** de merger, et l'ajouter à `.env.example`.

## Dépannage

| Message | Cause | Solution |
|---|---|---|
| `Missing variable …` / `Pipeline not configured` | Variable GitHub absente | Étape 4 ; le message indique où la définir |
| `AccessDeniedException … assumed-role/<rôle>/i-…` | Commande `aws` lancée **sur le serveur** | La relancer dans **CloudShell** |
| `ResourceExistenceCheck` à la création de la stack shared | `CreateOidcProvider=true` alors que le fournisseur existe | Relancer avec `false` |
| `no instance tagged Deploy-…=true is online` | Tag manquant, ou agent SSM hors ligne | Étape 3.3 et 3.4 |
| `/usr/local/sbin/__APP__-release: not found` | Bootstrap pas encore fait | Étape 6 |
| `aws: command not found` sur la machine | CLI absent | `sudo snap install aws-cli --classic`, puis relancer |
| `rendered .env has no APP_KEY` | Secrets pas (ou mal) importés | Étape 5 (chemin `/__APP__/<env>/`) |
| `contains a single quote or newline` | Valeur non représentable | La stocker en base64 et la décoder dans l'app |
| `failed its health check` | La nouvelle version ne répond pas sur `/up` | Logs du conteneur dans le job ; l'ancienne version sert toujours |
| `nginx -t failed — upstream restored` | Config Nginx invalide | Rien n'a basculé ; corriger le vhost (étape 8) |
| `/up` répond 200 mais l'API répond 500 | L'utilisateur PHP ne lit pas le `.env`, ou variables attendues par l'entrypoint absentes du compose | `docker exec -u www-data <slot> test -r /var/www/html/.env` ; `ENV_FILE_GID=auto` dans `/etc/__APP__/<env>.conf` ; `SMOKE_PATHS` dans `deploy/deploy.env` |
| `is not readable by 'www-data'` / `smoke check … answered` | Contrôle avant bascule en échec | L'ancienne version sert toujours : corriger, puis redéployer |
| Pas de bouton **Rollback** / *Run workflow* dans *Actions* | Fichier absent de la branche par défaut | Merger sur la branche par défaut, ou rollback sur la machine (§9A) |
| `grep` ne trouve pas le vhost | `sites-enabled` = liens symboliques | Chercher dans `sites-available`, par port |
| Image Trivy en échec | CVE HIGH/CRITICAL corrigeable | Mettre à jour l'image de base / les paquets ; exception motivée et datée dans `.trivyignore` |
