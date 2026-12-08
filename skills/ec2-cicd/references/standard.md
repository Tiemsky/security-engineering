# EC2 delivery standard — decisions and audit rubric

## Decisions (and why)

| Decision | Chosen | Rejected | Why |
|---|---|---|---|
| CI → AWS auth | GitHub OIDC, short-lived role per job | IAM user access keys in secrets | Nothing to leak or rotate; trust scoped to repo + branch/environment. |
| Command transport | SSM Run Command with a custom document | SSH from runners (`appleboy/ssh-action`) | Runners' IPs are effectively the Internet, so SSH means port 22 open to all; SSM needs no inbound port, runs only validated parameters, logs to CloudTrail/CloudWatch. |
| Who can deploy prod | `environment: production` + required reviewer, deploy role trusts `environment:production` only | Branch-only trust | The approval also gates the AWS credentials, not just the job. |
| Registry | ECR, IMMUTABLE tags, scan on push, lifecycle | GHCR moving tags (`prod-latest`) | The instance role pulls without a token in transit; a tag can never be repointed. |
| What is deployed | `<sha>` image built once, scanned, then approved | Rebuild on the host / after approval | Reviewer approves the artifact that was scanned; hosts never compile. |
| Deploy files on host | `release-<sha>` bundle image (FROM scratch) | `git pull` on the host / scp | Host needs no repo access or deploy key; deploy files are versioned with the image. |
| Root entrypoint | `/usr/local/sbin/<app>-release`, installed by bootstrap | Scripts uploaded by CI each time | Strict argument validation lives outside what CI ships. Note: the bundle's `deploy.sh` still runs as root, so the trust boundary is "who can merge to main + approve production". |
| Runtime secrets | SSM Parameter Store SecureString → 0640 `.env`, read-only mount | `.env` base64 in GitHub secrets / hand-edited on host | Per app+env IAM scope, audit trail, rotation without touching GitHub. |
| Zero downtime | Blue/green slots on loopback + proxy graceful reload | `compose up` in place | A failed health check or proxy configtest leaves the old slot serving. |
| Migrations | One-off, before the switch, backward-compatible | After switch / inside entrypoint | The old release keeps serving on the new schema during the switch. |
| Staging vs prod | Same compose + deploy.sh, values from SSM | Separate scripts per env | Staging exercises the production path. |
| Scanners | Pinned images (Trivy, gitleaks) | `aquasecurity/trivy-action` | Its tags were hijacked in 2026; fewer third-party actions = smaller supply chain. |

## Audit rubric (gap table for an existing project)

For each row: current state (quote the file/line), target, risk if left as is.

| # | Control | Target |
|---|---|---|
| 1 | CI gate before deploy | `ci.yml` via `workflow_call` is the first job of staging AND production deploys |
| 2 | Quality | Pint `--test`, Larastan, `php artisan test` against the production DB engine |
| 3 | Supply chain | `composer audit`, `npm audit --omit=dev --audit-level=high`, gitleaks, Trivy HIGH/CRITICAL fixable |
| 4 | Action pinning | Full SHA + version comment, Dependabot `github-actions` |
| 5 | Workflow permissions | Explicit, least privilege; `persist-credentials: false`; no `pull_request_target` |
| 6 | Cloud credentials | OIDC only; no `AWS_ACCESS_KEY_ID` secrets |
| 7 | Transport | SSM document; SSH only as fallback with mandatory fingerprint |
| 8 | Inbound exposure | No port 22 open to 0.0.0.0/0; slots bound to 127.0.0.1 |
| 9 | Environment gating | `staging`/`production` environments, prod reviewers, branch restrictions |
| 10 | Artifact integrity | Immutable SHA tags; build once; no build on host |
| 11 | Secrets at rest | SSM Parameter Store; nothing in Git/images/GitHub (SSM mode) |
| 12 | Zero downtime + rollback | Blue/green with health check; one-click rollback workflow |
| 13 | Migrations | Pre-switch, backward-compatible, togglable on manual runs |
| 14 | Traceability | `deployment_event` per transition; SSM command id in the run summary |
| 15 | Concurrency | One release per environment at a time, never cancelled mid-way |
| 16 | Container hardening | `no-new-privileges`, non-root app user where the image allows, log rotation |
| 17 | Destructive migrations | PR check on `up()` only (drop, rename, type change, destructive SQL); reviewed exception is an in-file comment with a reason; expand and contract across releases |
| 18 | Cutover of a live production | New production built beside the old one, tested without DNS (loopback), DNS last; parameters promoted by a guarded script; vhosts and certificates installed by scripts that refuse an invalid state before writing; old server untouched until the end |
