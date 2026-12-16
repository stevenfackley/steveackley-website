# Security

## Boundaries

```mermaid
flowchart LR
    public["Public browser"] --> site["apps/site (public pages)"]
    admin["Admin / client browser"] --> auth["/login → Better Auth"]
    auth --> session["DB session (Session table)"]
    session --> protected["/admin/* + /client/* (role-gated)"]
    protected --> db["PostgreSQL"]
    protected --> r2["Cloudflare R2"]
    site --> db
```

Single deployable. Authentication is enforced at the route level inside `apps/site` — there is no separate trust boundary between "site" and "portal".

## Model

- Public pages are read-oriented; SSR queries against the DB are filtered to public/published rows only.
- `/admin/*` requires `role = 'ADMIN'`; `/client/*` requires `role = 'CLIENT'` or `'ADMIN'` (admins allowed for support). Enforcement lives in page-level checks and Astro server actions (Zod-validated).
- Auth secrets, GH API token, and R2 credentials live in the SSM Parameter Store SecureString `/steveackleyorg/prod/dotenv`. The hub's instance role reads it at deploy time and writes `/opt/steveackleyorg/app.env` (root only, mode 600). They never pass through GitHub Actions or the SSM command. Never committed.
- The deploy role (`steveackleyorg-github-actions`) can be assumed by any job of this repository that runs in the `production` environment, and may send commands only to the instance tagged `app-steveackleyorg=true`. Because that is a root shell on the shared hub, the `production` environment must allow deployments from `main` only (a custom deployment branch policy, set by hand: `infra/README.md`, "One-time setup"). Without that policy a job on any branch that declares `environment: production` gets a matching token.
- Cloudflare Tunnel is the only ingress path; the stack publishes no host port.

## Controls

| Area | Control |
|---|---|
| Auth | Better Auth, DB-persisted sessions, role enum (`admin` / `client`) |
| Admin mutations | Astro server actions with Zod validation, role check on every action |
| Uploads | Shared R2 helper validates MIME + size; returns the object's public URL (`R2_PUBLIC_URL`), so uploads are public |
| DB access | Drizzle ORM, parameterized queries, narrow `select` lists on public reads |
| CSP | Production `Content-Security-Policy` (with `frame-ancestors 'none'`) plus HSTS set in `apps/site/src/middleware.ts`; `astro.config.mjs` holds only the dev-server policy (covers script-src, style-src, img-src, connect-src, font-src) |
| Secrets | SSM Parameter Store `/steveackleyorg/prod/dotenv` → `app.env` (root, 600) on the hub at deploy; never in repo or the SSM command |

## Automated Security Tooling

| Tool | Mode | Languages / Scope |
|---|---|---|
| GitHub CodeQL | default-setup (managed) | `actions`, `javascript`, `javascript-typescript`, `typescript`, `python` — auto-detected. Default setup also scans on push to `main` and weekly; this is a known exception to the fleet rule that scans run on `pull_request` only |
| Dependabot | `.github/dependabot.yml` | npm dependency updates and security advisories |
| Copilot Autofix | enabled on CodeQL findings | Posts suggested patch commits to `refs/pull/N/head` — reconcile before pushing follow-on commits |

Workflow `permissions:` are constrained at the top of `.github/workflows/deploy.yml` (default `contents: read`); the `build-and-push` job declares its own `packages: write` for GHCR.

## Sweep History

| Date | PR | Closed | Notes |
|---|---|---|---|
| 2026-05-06 | [#79](https://github.com/stevenfackley/steveackley-website/pull/79) | 14 CodeQL + 2 Dependabot | XSS-through-DOM, double-escape, workflow perms, log-forging, `yaml`/`ip-address` transitives |
| 2026-05-31 | [#107](https://github.com/stevenfackley/steveackley-website/pull/107) | 3 Dependabot | Reconcile vite/esbuild majors, force-patch dead `@esbuild-kit/core-utils`, kill esbuild dev-server CORS advisory |

## Known Trade-offs

- Blog `content` is raw HTML (TipTap output) rendered with `set:html`. Trust depends on the TipTap editor's output being clean — admin is a trusted writer surface, so this is acceptable. Never accept arbitrary HTML from non-admin users.
- Public site reads run against the live prod DB on every request. Acceptable for current traffic; revisit if traffic justifies a read replica or edge cache.
