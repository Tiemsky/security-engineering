# CI/CD — __APP__ (EC2, staging + production)

Généré par l'agent `cicd-engineer` (skill `ec2-cicd`). Ce fichier liste **tout ce qui
doit être fait à la main, une seule fois**. La pipeline ne crée ni secret, ni rôle, ni serveur.

| | |
|---|---|
| Branches | `develop` → **staging**, `main` → **production** (approbation requise) |
| Transport | __TRANSPORT__ |
| Registry | __REGISTRY__ |
| Secrets runtime | __SECRETS__ |
| Proxy | __PROXY__ — ports blue/green staging `__STAGING_PORTS__`, production `__PRODUCTION_PORTS__` |

## Flux

```
PR ──► CI (Pint, Larastan, tests, composer/npm audit, gitleaks)
push develop/main ──► CI ──► build image + bundle ──► Trivy (HIGH/CRITICAL corrigeables = échec)
   ──► push <repo>:<sha> + <repo>:release-<sha> (tags immuables)
   ──► job "deploy" dans l'environnement GitHub (production : attend un reviewer)
   ──► OIDC → rôle de déploiement → SSM send-command "__APP__-<env>-release"
   ──► sur l'EC2 : /usr/local/sbin/__APP__-release → .env depuis SSM → deploy.sh (blue/green)
```

Rollback : workflow **Rollback** (manuel, même approbation) → bascule sur la release précédente
gardée sur la machine. Les migrations ne sont **pas** annulées : elles doivent rester rétro-compatibles
(expand → migrate → contract sur deux releases).

---

## 1. AWS — une fois par compte

Le fournisseur OIDC GitHub est unique par compte AWS. S'il n'existe pas encore :
`CreateOidcProvider=true` sur la **première** stack « shared » du compte (étape 2).

## 2. AWS — une fois par application

```bash
aws cloudformation deploy --stack-name __APP__-cicd-shared \
  --template-file deploy/aws/app-shared.cfn.yml --capabilities CAPABILITY_NAMED_IAM \
  --parameter-overrides AppName=__APP__ GitHubRepo=__GITHUB_REPO__ CreateOidcProvider=false
aws cloudformation describe-stacks --stack-name __APP__-cicd-shared --query 'Stacks[0].Outputs'
```
→ `RepositoryUri` et `BuildRoleArn` vont dans les variables GitHub (étape 6).

## 3. AWS — une fois par environnement (`staging`, puis `production`)

```bash
aws cloudformation deploy --stack-name __APP__-cicd-<env> \
  --template-file deploy/aws/app-env.cfn.yml --capabilities CAPABILITY_NAMED_IAM \
  --parameter-overrides AppName=__APP__ Environment=<env> GitHubRepo=__GITHUB_REPO__ \
    InstanceRoleName=<rôle IAM du profil d'instance de l'EC2>
```
→ `DeployRoleArn` va dans la variable **d'environnement** GitHub `AWS_DEPLOY_ROLE_ARN`.

## 4. EC2 — une fois par machine et par environnement

1. Le rôle de l'instance a `AmazonSSMManagedInstanceCore` (+ la policy `__APP__-<env>-instance` attachée par la stack).
2. **Tag** de l'instance : `Deploy-__APP__-<env>` = `true`. Le rôle de déploiement ne peut cibler que ce tag.
   Une clé par app et par environnement : une machine partagée porte simplement plusieurs tags
   (ex. `Deploy-dor-api-production=true` et `Deploy-boursepay-production=true`).
3. Security group : **aucun port 22 entrant** n'est nécessaire (accès admin : Session Manager).
   80/443 uniquement depuis l'ALB ou Internet selon l'architecture. Les slots blue/green écoutent sur `127.0.0.1`.
4. Secrets → Parameter Store (SecureString), **une clé par paramètre** :
   ```bash
   aws ssm put-parameter --type SecureString --name /__APP__/<env>/APP_KEY --value 'base64:…'
   aws ssm put-parameter --type SecureString --name /__APP__/<env>/DB_PASSWORD --value '…'
   ```
   Valeurs interdites : apostrophe `'` et retour à la ligne (stocker en base64). Le `.env` est
   régénéré à **chaque** déploiement : une rotation = `put-parameter --overwrite` puis redéploiement.
5. Préparer la machine (Session Manager, en root), depuis un checkout du dossier `deploy/` :
   ```bash
   sudo deploy/bootstrap.sh --app __APP__ --env <env> --mode ssm --registry ecr \
     --image-repo <RepositoryUri> --region __AWS_REGION__ --proxy __PROXY__ \
     --blue-port <port-blue> --green-port <port-green> [--compose-project <nom-existant>]
   ```
   Le script affiche le bloc à ajouter au vhost __PROXY__ (TLS : certbot sur le vhost ou ALB + ACM).
   **Machine déjà en production** : passer `--compose-project` avec le nom de projet compose actuel,
   sinon compose crée des volumes **vides** au lieu de rattacher les données existantes.
6. Vérifier : `sudo __APP__-release --env <env> --action status`

## 5. GitHub — environnements

`Settings → Environments` :

| Environnement | Règles |
|---|---|
| `staging` | Deployment branches : `develop` uniquement. Variable `AWS_DEPLOY_ROLE_ARN`. |
| `production` | Deployment branches : `main` uniquement. **Required reviewers** (≥1), *Prevent self-review*. Variable `AWS_DEPLOY_ROLE_ARN`. |

## 6. GitHub — variables du dépôt

`Settings → Secrets and variables → Actions → Variables` (ce ne sont **pas** des secrets) :
`APP_NAME=__APP__`, `AWS_REGION=__AWS_REGION__`, `ECR_REPOSITORY=<RepositoryUri>`, `AWS_BUILD_ROLE_ARN=<BuildRoleArn>`.

En mode SSM, **aucun secret GitHub** n'est nécessaire. Supprimez les anciens (`*_SSH_KEY`, `*_ENV_FILE_BASE64`…)
une fois le premier déploiement réussi.

## 7. GitHub — protections

- Branches `main` et `develop` : PR obligatoire, check **CI** requis, pas de force-push.
- `Settings → Code security` : Dependabot alerts + secret scanning / push protection.
- Actions : *Allow actions … only from verified creators and specified actions* si possible
  (les actions utilisées sont épinglées par SHA et mises à jour par Dependabot).

## 8. Premier déploiement et vérifications

1. Merge sur `develop` → vérifier le job **deploy → staging** et `curl -fsS https://<staging>/up`.
2. Tester le **Rollback** sur staging (workflow manuel), puis redéployer.
3. Merge `develop` → `main` → approuver le déploiement production.
4. Historique sur la machine : `/opt/__APP__/<env>/state/deployments.jsonl` (événements `deployment_event`).

## Mode SSH (secours, hors AWS)

Pour une machine qui n'est pas sur AWS : `_release.yml` = variante SSH, `--mode ssh --registry ghcr`
dans `bootstrap.sh` (crée l'utilisateur `__APP__-deploy`, clé seule, sudo limité à `__APP__-release`).
Secrets d'environnement GitHub : `DEPLOY_SSH_HOST`, `DEPLOY_SSH_KEY`, `DEPLOY_SSH_FINGERPRINT`
(**obligatoire**, `ssh-keyscan -t ed25519 <host> | ssh-keygen -lf -`), `ENV_FILE_B64`.
Port 22 restreint au strict nécessaire, `PasswordAuthentication no`.
