# Deployment Architecture

## Diagram

```mermaid
flowchart TB
    internet["Internet"] --> cf["Cloudflare<br/>(DNS + Tunnel steveackleyorg-web)"]
    cf --> tunnel["steveackley-tunnel<br/>(cloudflared)"]
    subgraph hub["Qavren-Web-Server (shared hub)"]
      tunnel --> web["steveackley-web<br/>(Astro 7 SSR, node)"]
    end
    web --> db["qavren-db<br/>(Supabase, schema steveackleyorg)"]
    web --> github["GitHub API"]
    web --> r2["Cloudflare R2"]
```

One Docker Compose stack (`steveackleyorg`: web + cloudflared) on the shared hub Qavren-Web-Server, fronted by a Cloudflare Tunnel. No host port is published and no inbound port is opened. Host details: [deployment/SERVER_CONFIG.md](./deployment/SERVER_CONFIG.md). Terraform, settings, deploy and rollback: [`infra/README.md`](../infra/README.md).

## Domain

| Domain | Target |
|---|---|
| `steveackley.org` | The single deployed app (`steveackley-web` container) |
| `www.steveackley.org` | Same container; the app answers 301 to the apex |
| `next.steveackley.org` | Same container; temporary host used while the apex moves off the old box |

## Image Pipeline

```
git push main ──▶ CI (gh-actions ci-astro@v1) ──▶ build & push GHCR ──▶ SSM deploy to the hub
                  unit + integration + e2e         tags: latest + sha-<SHA>   (by digest, OIDC role)
```

- CI lives at `.github/workflows/deploy.yml`. Unit/integration/E2E delegated to the reusable `stevenfackley/gh-actions/.github/workflows/ci-astro.yml@v1`.
- Build job pushes `ghcr.io/stevenfackley/steveackley-web:latest` plus an immutable `sha-<SHA>` tag.
- Deploy job assumes the OIDC role `steveackleyorg-github-actions` and sends one SSM command to the instance tagged `app-steveackleyorg=true`. The command carries `compose.prod.yaml`, `deploy/host-deploy.sh` and the image digest, never a secret. The host reads the site's settings and the tunnel token from SSM Parameter Store, starts the stack, waits for health and for `/blog` (which reads the database) to answer from inside the container, and rolls back to the last good image if either fails. The job then checks `/api/health` and `/blog` on `https://next.steveackley.org`.

## Dockerfile

- Multi-stage `node:26-alpine` build + runner.
- **Builder uses `npm ci`** (lockfile-strict) — critical for reproducibility. The earlier `npm install --no-package-lock` allowed npm to drift dep resolution between local builds and CI, which silently flipped the JSX transform from automatic to classic and broke React island hydration in prod. Never re-introduce `--no-package-lock` in the Docker build.
- Runner copies only `dist/`, `node_modules/`, `package.json`, Drizzle config/migrations, and the entrypoint/seed scripts.

## Env Vars

| Variable | Used by | Source |
|---|---|---|
| `DATABASE_URL` | SSR pages, Drizzle migrations, Better Auth | `/steveackleyorg/prod/dotenv` |
| `BETTER_AUTH_SECRET`, `AUTH_SECRET` | Better Auth | `/steveackleyorg/prod/dotenv` |
| `BETTER_AUTH_URL` | Auth redirect base (`https://steveackley.org`) | `/steveackleyorg/prod/dotenv` |
| `ADMIN_EMAIL`, `ADMIN_PASSWORD`, `ADMIN_PASSWORD_HASH` | Seed admin on startup | `/steveackleyorg/prod/dotenv` |
| `GH_API_TOKEN` | GitHub repo enrichment in `lib/github.ts` | `/steveackleyorg/prod/dotenv` (production); repository secret (CI e2e) |
| `R2_*` (5 vars) | Media upload helper | `/steveackleyorg/prod/dotenv` |
| `CRON_SECRET` | Scheduled-publish route (`/api/cron/publish-scheduled`) | `/steveackleyorg/prod/dotenv` (the site) and repository secret (the caller) |
| `DB_PUSH_ON_BOOT` | Entrypoint schema push switch | Forced to `0` by `deploy/host-deploy.sh` |
| `TUNNEL_TOKEN` | cloudflared only, never the web container | `/steveackleyorg/prod/tunnel_token`, written by Terraform |

All of these are SSM Parameter Store SecureStrings read by the hub's instance role at deploy time; see [`infra/README.md`](../infra/README.md), "The site's settings", for how to change one.

## Scheduled Publishing

A post saved unpublished with a schedule time is published by `/api/cron/publish-scheduled`, which `.github/workflows/publish-scheduled.yml` calls every 15 minutes. Both ends need the same `CRON_SECRET`: the workflow sends the repository secret as a bearer token, and the site checks the value in `/steveackleyorg/prod/dotenv`. While the secret does not exist the workflow does nothing and the route answers 401 to everyone, so a scheduled post is not published by anything.

While it is off, the post form says so under the schedule field instead of promising a publish time.

To turn it on:

1. Look at every post that is waiting on a schedule time. The first run publishes all of them whose time has passed, however old: `SELECT id, title, "scheduledAt" FROM "Post" WHERE published = false AND "scheduledAt" IS NOT NULL ORDER BY "scheduledAt";`. Clear the schedule time (or delete the post) for anything that should stay down. `"scheduledAt"` holds UTC with no zone, so read the times as UTC and do not rely on a comparison with `now()` in a SQL client.
2. Add `CRON_SECRET` as a **repository** secret. Not in the `production` environment: the scheduled workflow's job has no environment, would not see it, and would stay off without any error. Make the value with `openssl rand -hex 32`: letters and digits only, so neither a shell nor Compose can change it on the way to the server.
3. Put the same value in `/steveackleyorg/prod/dotenv` and run the deploy workflow on `main`, so the server gets it. Until then the scheduled workflow fails with "The site refused the secret".

To turn it off again, delete the repository secret, remove the line from the parameter and run a deploy. Deleting the secret alone stops the caller, but the server keeps accepting the old value until the next deploy rewrites `app.env`.

Things to know once it is on. Publishing happens at the next run, and GitHub's schedule is best effort, so a post can go out late. A run that finds the site down fails and sends mail; nothing is lost, the next run catches up. The run's log, which is public, shows the id, title and slug of each post as it is published. The server logs the same under "Published scheduled posts". GitHub turns scheduled workflows off in a public repository after 60 days with no activity; if scheduled posts stop going out, look at the workflow's page first.

Server-side secrets that exist only at run time must be read with `process.env`. `import.meta.env.X` is replaced with a literal when the site is built, and the image build has no secrets, so such a read is `undefined` in production. The secret is read in one place, `apps/site/src/lib/scheduler.ts`. `apps/site/scripts/check-built-routes.mjs` runs after the CI build and fails it if that read, the GitHub token read or the scheduled-publish route's code was compiled away for that reason.

## GitHub Token And The Homepage's Repo List

The homepage lists repositories from GitHub (`lib/github.ts`). `GH_API_TOKEN` is read at run time, like `CRON_SECRET`, and the same build check covers the read.

- **No token:** the public list, at the anonymous rate limit. This is production today (no `GH_API_TOKEN` secret exists).
- **A fine-grained personal access token** (it starts with `github_pat_`): the public list, plus every private repository that token was given access to, shown on the public homepage with a "Private" badge. The same list is served as JSON at `/api/github/repos`. For each listed private repository that makes public: its name, description, language, topics, the badge lines of its README and when it was last pushed. Its link leads to a GitHub 404 for visitors.
- **Any other token** (a classic `ghp_` token, an OAuth token): the public list only. The token still authenticates the calls, which raises the rate limit, and the server logs once that private repositories are not listed. A classic token with the `repo` scope can read every private repository the account owns, so it is never allowed to decide what the public homepage shows.

So the list of private repositories on the homepage is exactly the list chosen when the fine-grained token was created ("Only select repositories"). To add or remove one, edit the token's repository access; no deploy is needed (the list is cached for 30 seconds).

Forks, archived repositories, templates and infrastructure repositories are dropped by the filters in `lib/github.ts` in every case. The fixed skip list there matches by name, so a repository renamed after the list was written is no longer matched; with a fine-grained token that no longer matters, because the token's access is the control.

To turn it on: create the fine-grained token (repository access: only the repositories to show; permissions: Contents read and Metadata read), set it as `GH_API_TOKEN` in `/steveackleyorg/prod/dotenv`, then run the deploy workflow on `main`. Add it as the repository secret `GH_API_TOKEN` too if the CI end-to-end job should render the homepage with it.

## Data Persistence

- No database runs with the site. Production data has been in qavren-db (Supabase project `qavren-db-prod`, schema `steveackleyorg`) since 2026-07-12, and is covered by qavren-db's nightly backup.
- `deploy/host-deploy.sh` forces `DB_PUSH_ON_BOOT=0` because the schema is managed by qavren-db provisioning (see `docker/entrypoint.sh`). Which database prod talks to is set by `DATABASE_URL` in `/steveackleyorg/prod/dotenv`.
- Media goes to Cloudflare R2 only. Nothing reads `/app/uploads`, so the production stack mounts no volume.

## Cloudflare Tunnel

The `steveackley-tunnel` container holds an outbound tunnel (`steveackleyorg-web`, managed in `infra/cloudflare.tf`) from the hub to Cloudflare's edge and reaches `web:3000` over the stack's own network. Its ingress lists the apex, `www` and `next`; which tunnel a visitor reaches is decided by the DNS records alone. All HTTPS traffic enters via the tunnel.

## Why the Shared Hub

A personal site + blog + admin doesn't justify a Kubernetes cluster, or a box of its own. It is one stateless container plus a tunnel connector, so it shares Qavren-Web-Server with the other hub tenants. Immutable image digests and the host script's automatic rollback give the same operational story as the old single-purpose EC2 box at no extra cost.
