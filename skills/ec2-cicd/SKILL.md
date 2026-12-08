---
name: ec2-cicd
description: "Set up or audit a hardened GitHub Actions CI/CD for a containerised app on EC2 with staging (develop) and production (main): CI gate, image build+Trivy scan, immutable ECR tags, GitHub OIDC (no AWS keys), SSM Run Command (no SSH), secrets from SSM Parameter Store, blue/green on the host, approvals and rollback. SSH+GHCR fallback for non-AWS hosts. Use when creating, migrating or reviewing a project's deploy pipeline."
metadata:
  version: "0.1.0"
  category: operations
---
# ec2-cicd

## 1. Purpose
Give every project the same reviewed delivery standard instead of a hand-written pipeline:
a commit reaches a host only after CI passed and its image was scanned; production needs a human
approval; the pipeline holds no long-lived credential and can run exactly one validated command on
exactly the tagged hosts; secrets never live in Git or GitHub; every release is zero-downtime,
recorded as a `deployment_event`, and reversible in one click.
Rationale and the audit rubric: `references/standard.md`.

## 2. When to invoke
- New project to deploy on EC2 (or a VPS: SSH fallback) with staging + production.
- Existing project whose pipeline drifted from the standard (audit mode: gap table first).
- Migrating an SSH/`git pull`/`.env`-in-GitHub deployment to OIDC + SSM.
- Reviewing a PR that touches `.github/workflows/`, `deploy/`, Dockerfiles or compose files.

## 3. Preconditions
- A git repository with a GitHub remote; branches `develop` (staging) and `main` (production).
- A production Dockerfile that builds the app image (nginx+php-fpm or Octane), or approval to add one.
- The app exposes a health route (Laravel 11+: `health: '/up'` in `bootstrap/app.php`).
- Docker available locally to run `scripts/validate.sh`.
- The human performs every AWS / host / GitHub-settings action listed in the generated `deploy/SETUP.md`.
  The agent never does them.

## 4. Required discovery steps
Read before writing anything, and quote what you found in the report:
1. `.github/workflows/*` — triggers, branches, secrets used, existing deploy logic (will it double-deploy?).
2. `Dockerfile*`, `.dockerignore` — production stage, exposed port, PHP version + extensions, app user/gid.
3. `docker-compose*.yml` used in staging/production — **project name, volume and network names**
   (renaming them makes compose attach new EMPTY volumes), stateful services, workers, Reverb/Horizon/Scout.
4. Existing `deploy/` scripts and runbooks (`SETUP.md`), how `.env` reaches the host today.
5. `composer.json` (PHP constraint, Larastan/Pint present?), `package.json`/lockfile, database engine (CI service).
6. Health route present? Queue driver? Post-deploy commands currently run (optimize, scout:import, …).
7. Hosting facts — ask only what the repo cannot tell: EC2 or not (→ SSM or SSH mode), AWS region,
   proxy on the host (Apache or Nginx), other apps on the same host and their blue/green ports
   (pick free ports; never reuse another app's), TLS location (vhost or ALB).
8. Is a **production already live elsewhere** (old server, old database)? Who owns the DNS and the certificates
   (you, or a third party such as a registry or an administration with a slow change process and TTL)? If it is
   moving, read the SETUP.md section "Bascule d'une production existante" and plan the cutover scripts
   (`templates/cutover/`) before promising a date: DNS and CNAME requests to a third party set the pace.

## 5. Detailed workflow
0. **Next.js front end?** Apply the Laravel steps below with the files of `templates/nextjs/` replacing the
   Dockerfile, compose, `deploy.env` and `ci.yml` (see its README): non-root read-only container, no install
   scripts, daily dependency audit.
0. **No trustworthy host?** (new project, shared or suspect machine): hand the human `templates/host/` (account
   alerts + hardened host, see its README) before any deployment. These files are not copied into the project.
1. **Decide the mode**: EC2 → SSM + OIDC + ECR + SSM Parameter Store (default). Non-AWS host → SSH fallback
   (GHCR, mandatory host fingerprint, restricted user, `.env` as an environment secret). State the choice.
2. **Audit first if a pipeline exists**: fill the gap table of `references/standard.md` (control, current, target,
   risk). Present it; then plan the migration so nothing deploys twice and no data volume changes.
3. **Copy the templates** (`templates/`) into the project:

   | Template | Project path |
   |---|---|
   | `github/workflows/ci.yml`, `deploy-staging.yml`, `deploy-production.yml`, `rollback.yml` | `.github/workflows/` |
   | `github/workflows/_release.ssm.yml` **or** `_release.ssh.yml` | `.github/workflows/_release.yml` |
   | `github/dependabot.yml` | `.github/dependabot.yml` (merge with an existing one) |
   | `deploy/*` (release.sh, deploy.sh, deploy.env, bootstrap.sh, docker-compose.yml, Dockerfile.release, SETUP.md) | `deploy/` |
   | `deploy/check-migrations.php` (Laravel; run by the CI step "Destructive migrations" on pull requests) | `deploy/` |
   | `aws/*.cfn.yml` (SSM mode only) | `deploy/aws/` |
   | `cutover/*` (only when a **live production moves from another server or database** and the DNS is not yours: `apache-vhosts.sh`, `promote-params.sh`, `issue-certs.sh` + `acme-dns-hook.sh` + `acme-dns.cfn.yml`) | `deploy/cutover/` (`acme-dns.cfn.yml` also deployable from there) |

4. **Fill every `__PLACEHOLDER__`** from discovery: `__APP__` (lowercase slug), `__PHP_VERSION__`,
   `__PHP_EXTENSIONS__` (same as the image), `__DOCKERFILE__`, `__CONTAINER_PORT__`, `__STATEFUL_SERVICES__`,
   `__WORKER_SERVICES__`, `__GITHUB_REPO__`, `__AWS_REGION__`, `__PROXY__`, `__TRANSPORT__`, `__REGISTRY__`,
   `__SECRETS__`, `__SMOKE_PATHS__` (public read-only routes that query the database), `__STAGING_PORTS__`, `__PRODUCTION_PORTS__`, `__APP_ID__` (the slug with `-` → `_`, e.g. `dor_api`: Nginx upstream name prefix).
5. **Parity with what runs today** (a health route alone proves nothing): carry over every service's resource
   limits, healthchecks, stop grace periods and `environment:` values; check which user the app processes run as
   and what the entrypoint reads from the process environment. On an adopted host copy stateful service
   definitions **verbatim** and compare `docker compose config --hash` with the previous file. Set `SMOKE_PATHS`.
   Hosts already blue/green with the same service names follow SETUP.md §8C.
   **Adapt, do not invent**: port the real topology into `deploy/docker-compose.yml` (keep existing volume and
   network names; on an adopted host keep the stateful services' `container_name` so compose does not recreate
   the database, and set `--compose-project` in SETUP.md), the CI database service to the real engine, the
   post-deploy commands to what the project runs today. Multi-role images: `MIGRATE_RUN_ARGS`/`MIGRATE_CMD`
   in `deploy.env`. Values that differ between staging and production (`APP_URL`, hosts, `APP_ENV`) move out of
   compose `environment:` into SSM parameters, listed in SETUP.md. Keep only the mode's permissions in the callers
   (SSM: drop `packages: write` and `secrets: inherit`; SSH: drop `id-token: write`).
6. **Retire superseded workflows** in the same change (old `deploy*.yml` on `main`/`develop`), listing each one.
   Leave old host-side scripts in place until the first successful release; note their removal as a follow-up.
7. **Validate**: `scripts/validate.sh <project>` must print only PASS (see §8). Fix, rerun, paste the output.
8. **Deliver** on a branch with a draft PR, body = report (§11) + the SETUP.md checklist. Never push to
   `main`/`develop`, never merge.

## 6. Security constraints
- No long-lived cloud credential anywhere: GitHub OIDC only; build role trusts `refs/heads/{main,develop}`,
  deploy role trusts only `repo:<owner>/<repo>:environment:<env>`.
- The pipeline can run only the `<app>-<env>-release` SSM document (validated parameters) on instances tagged
  `Deploy-<app>-<env>=true`. No `AWS-RunShellScript`, no SSH in SSM mode, no inbound port 22 required.
- Third-party actions pinned by full commit SHA with a version comment; scanners run from digest-pinned images.
  Never use `aquasecurity/trivy-action` (tag hijack, 2026) or any unpinned action.
- Explicit least-privilege `permissions:` in every workflow; `persist-credentials: false`; no
  `pull_request_target`; no secret or untrusted input interpolated into `run:` (pass through `env:`).
- Secrets: SSM Parameter Store SecureString (`/<app>/<env>/KEY`), rendered on the host into a root-owned 0640
  `.env` mounted read-only. Never in Git, images, build args, `deploy.env`, logs or SSM command output.
- Image tags immutable (`<sha>`, `release-<sha>`); production deploys the exact image that was scanned.
- SSH fallback: host fingerprint mandatory, key-only `restrict`ed user, sudo limited to one binary.
- Scanning gates (Trivy, composer/npm audit, gitleaks) are never disabled to get green; exceptions go in
  `.trivyignore` / `.gitleaksignore` with a reason and an expiry date, reviewed in the PR.
- The agent never runs commands against a server or AWS account, never creates/reads GitHub secrets or
  variables, never changes branch protection or environments: it writes them in SETUP.md for the human.

## 7. Implementation requirements
- Templates are the source of truth: adapt values, keep structure. A deviation is justified in the report.
- No `__PLACEHOLDER__` left; no file outside `.github/`, `deploy/`, `.dockerignore`, `.trivyignore`,
  `.gitleaksignore` changed without asking (app code is out of scope, except adding the health route if approved).
- Same `deploy/docker-compose.yml` and `deploy.sh` for staging and production; differences live in SSM/the host.
- Migrations run once, before the switch, and must be backward-compatible (expand → migrate → contract).
- Keep the project's existing names (compose project, volumes, networks, image name) when adopting a live host.

## 8. Test requirements
- `scripts/validate.sh <project>`: placeholders, actionlint (with embedded shellcheck), shellcheck of
  `deploy/*.sh`, cfn-lint of `deploy/aws`, `docker compose config` of the bundle topology, bundle build,
  no secret in `deploy.env`. All PASS before delivering; paste the real output.
- When feasible locally: `docker build` of the production image and the same Trivy command as CI.
- **Run the real image with the generated compose** (isolated names/ports, `.env` mode 0640 owned by the group the
  scripts will set): migrate, then each `SMOKE_PATHS` route must answer 2xx and the worker must see the real
  database as its runtime user. If not run, report the deployment as **Unverified**.
- Host-script behaviour (blue/green switch, failed health check, proxy configtest failure, failed migration,
  rollback, argument injection, SSM `.env` rendering) is covered by this repo's `tests/ec2_cicd` — do not fork
  `release.sh`/`deploy.sh` per project; improve the template and its tests instead.
- `deploy/check-migrations.php` (destructive `up()` operations, reviewed-exception comment) and `templates/cutover/`
  (Apache vhost installer on a real Apache, DNS-01 hook and certificate issuance, SSM parameter promotion with guards)
  are executed by `tests/ec2_cicd/test_migration_check.py` and `test_cutover.py`. These do **not** prove a real Let's
  Encrypt issuance: say so, and require the `STAGING=1` trial on the host before the real one.
- Human acceptance, listed in SETUP.md: first staging release, then a staging rollback, then production.
  `workflow_dispatch` workflows (`rollback.yml`, manual production) only get a UI button once the file is on the
  default branch: say so in the report, and test the first rollback on the host (SETUP.md §9A).

## 9. Failure handling
- `Not authorized to perform sts:AssumeRoleWithWebIdentity` → read `sub_claim_prefix` (immutable OIDC subjects on
  recent repositories) and pass it without `repo:` as `GitHubRepo`; check it during discovery.
- Old images of the deployed app are removed after each release (`KEEP_IMAGES`, default 3); hosts adopted before
  this existed need one manual cleanup, and projects need the new `deploy/deploy.sh`.
- Moving an app that shares its database with a still-running installation: create `state/workers_paused` on the
  new host before the first deploy; never run two sets of workers/schedulers on one database.
- CI step "Destructive migrations" fails on a pull request → expand and contract: ship the new structure first,
  drop or rename in a later release (the previous release keeps serving during the switch and after a rollback).
  A reviewed exception is a `// ec2-cicd: destructive-ok <reason>` comment in the migration; never disable the step.
- A TLS certificate that is unreadable, expired, for another name or without its key passes `apache2ctl configtest`
  but makes the Apache reload fail for every site: use `cutover/apache-vhosts.sh`, which refuses it before writing.
- A production domain owned by a third party cannot use `certbot --apache` or HTTP-01 before the cutover: use the
  DNS-01 delegation of `templates/cutover/` (CNAME `_acme-challenge` → a name in your own zone).
- A deploy never recreates stateful services (`--no-recreate`); do not compare only config hashes — a moved image
  tag also recreates containers.
- Required reviewers refused by the GitHub plan → production stays `workflow_dispatch` only; never leave a
  `push: main` trigger without an approval gate. Shared or SSM-managed instance roles → SETUP.md §5C deny.
- Ambiguous hosting facts (EC2 or not, proxy, ports, adopted volumes) → ask; never guess ports on a shared host.
- A validate.sh check fails → fix and rerun; if it cannot pass (e.g. Docker missing), report it as **Unverified**,
  never as passed.
- Trivy/audit fails on the current code → report the findings; propose upgrades or a time-boxed ignore entry
  for human review; do not weaken severity or remove the gate.
- Existing pipeline cannot be retired safely in one change (live data, unknown host state) → deliver the new
  workflows with `workflow_dispatch` only and a migration plan, instead of switching triggers.

## 10. Completion criteria
- Every file of §5.3 present and adapted; validate.sh prints only PASS (output pasted).
- No other workflow deploys on push to `main`/`develop`.
- SETUP.md filled for this project: AWS stacks, instance tag, SSM parameters, bootstrap command with ports,
  proxy snippet, GitHub variables/environments/protections, old secrets to delete.
- Draft PR (or branch) delivered; nothing executed against a host or cloud account.

## 11. Required report format
```
Mode (SSM|SSH) + why | Discovery facts (ports, volumes, proxy, DB, workers)
Gap table (audit mode): control | current | target | risk
Files added/changed/removed | Deviations from templates + reason
validate.sh output | Unverified (what could not be run and why)
Human checklist (from SETUP.md) | Follow-ups (old scripts/secrets to remove after first release)
```
