# Next.js profile

Use it with the standard pipeline; only these files differ from the Laravel templates.

| Template | Project path |
|---|---|
| `Dockerfile` | `Dockerfile` (`__DOCKERFILE__` = `Dockerfile`) |
| `dockerignore` | `.dockerignore` |
| `docker-compose.yml`, `deploy.env` | `deploy/` (replace the Laravel ones) |
| `ci.yml` | `.github/workflows/ci.yml` (replace) |

Everything else (`_release.yml`, deploy workflows, `release.sh`, `deploy.sh`, `bootstrap.sh`, `aws/`) is unchanged.
`__CONTAINER_PORT__` is 3000; there are no stateful or worker services.

## In the application

1. `next.config.*`: `output: "standalone"`.
2. Health route, `app/api/health/route.ts`:

       export const dynamic = "force-dynamic";
       export function GET() { return Response.json({ ok: true }); }

3. A committed `package-lock.json`, and a Next.js release with no open high or critical advisory.
4. `NEXT_PUBLIC_*` values are compiled into the image, and the same image goes to staging and production: read
   environment-specific values on the server at runtime instead.
5. If a dependency really needs its install script, build fails with `--ignore-scripts`: run that single step
   explicitly in the Dockerfile (for example `RUN npx prisma generate`).

## On the host

    sudo deploy/bootstrap.sh --app <app> --env <env> --mode ssm --registry ecr --image-repo <repo> \
      --region <region> --proxy <apache|nginx> --blue-port <p1> --green-port <p2> \
      --framework generic --env-file-gid 0

Deploy with `migrate` on or off: with no migration command the step is skipped.

## What the container limits, and what it does not

If the application is exploited, the process runs as an unprivileged user, cannot change the code, cannot execute a
file it drops in `/tmp`, sees no other application and no Docker socket, and with a hop limit of 1 cannot obtain the
instance role. It can still read its **own** variables, call anything reachable on the allowed ports, and run code in
memory. The fix for an exploited flaw is the upgrade: the daily CI run is what tells you one is needed.
