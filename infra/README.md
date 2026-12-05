# infra

Terraform for steveackley.org on the shared hub (Qavren-Web-Server, `i-03ba0ecb6f5697d64`). It
creates no server. It adds:

- a GitHub OIDC role, `steveackleyorg-github-actions`, that only the deploy job (environment
  `production` of `stevenfackley/steveackley-website`) can assume. It may send `AWS-RunShellScript`
  only to instances tagged `app-steveackleyorg=true`.
- the tag `app-steveackleyorg=true` on the hub, which is how the deploy finds it
- an inline policy `steveackleyorg-hub-read` on the hub's existing `QavrenRole`: `ssm:GetParameter`
  on `/steveackleyorg/prod/*` and nothing else
- a Cloudflare Tunnel, `steveackleyorg-web`, routing `steveackley.org`, `www.steveackley.org` and
  `next.steveackley.org` to `http://web:3000`
- the tunnel token in SSM Parameter Store, `/steveackleyorg/prod/tunnel_token`
- a proxied CNAME for `next.steveackley.org` (always), and for the apex and `www` only when
  `manage_site_dns = true` (phase 2)

The image stays on public GHCR (`ghcr.io/stevenfackley/steveackley-web`), so there is no ECR
repository and the hub pulls without credentials. There is no database here: the site's data is in
qavren-db (schema `steveackleyorg`) and its media in Cloudflare R2.

State is local and gitignored, like the rest of the fleet. Keep `terraform.tfstate` and
`terraform.tfvars` in `C:\Users\steve\projects\steveackleyorg\infra`.

## The site's settings

The app's run-time settings live in one SecureString, `/steveackleyorg/prod/dotenv`: a dotenv
file with `DATABASE_URL`, `AUTH_SECRET`, `BETTER_AUTH_SECRET`, `BETTER_AUTH_URL`, `ADMIN_EMAIL`,
`ADMIN_PASSWORD`, `ADMIN_PASSWORD_HASH`, `GH_API_TOKEN`, the five `R2_*` keys and `CRON_SECRET`.
Terraform does not write it (that would put the secrets in local state); it is seeded by hand.

The host script (`deploy/host-deploy.sh`) reads it on every deploy, strips carriage returns,
drops `CLOUDFLARE_TUNNEL_TOKEN` and `DB_PUSH_ON_BOOT` if present, appends `DB_PUSH_ON_BOOT=0`, and
refuses to deploy without `DATABASE_URL`, `BETTER_AUTH_SECRET` and `BETTER_AUTH_URL`.

To change a value, write the whole file back and run a deploy. Print key names, never values:

    # Git Bash (keeps the file's bytes; MSYS_NO_PATHCONV stops /steveackleyorg/... becoming a Windows path)
    MSYS_NO_PATHCONV=1 aws ssm put-parameter --region us-east-1 --name /steveackleyorg/prod/dotenv \
      --type SecureString --overwrite --value "file://$(cygpath -m ./sa.env)"
    shred -u ./sa.env

    # PowerShell: key names and value lengths only
    aws ssm get-parameter --region us-east-1 --name /steveackleyorg/prod/dotenv --with-decryption `
      --query Parameter.Value --output text | ForEach-Object { $k, $v = $_ -split '=', 2; "$k len=$($v.Length)" }

`CRON_SECRET` has two ends: the repository secret (the scheduled workflow sends it) and this
parameter (the site checks it). Change both, then deploy.

## Deploy

Merging to `main` deploys (`.github/workflows/deploy.yml`), except Dependabot's merges. To
redeploy `main`, run the workflow by hand: `gh workflow run deploy.yml --repo stevenfackley/steveackley-website --ref main`.

The deploy job assumes the OIDC role, finds the online instance tagged `app-steveackleyorg=true`,
and sends one SSM command carrying `compose.prod.yaml`, `deploy/host-deploy.sh`, the region and
the image digest. On the hub, as root, under `/opt/steveackleyorg`, the script:

1. reads `/steveackleyorg/prod/dotenv` and `/steveackleyorg/prod/tunnel_token`. If either is
   missing or incomplete it stops here and nothing that is running changes.
2. refuses to touch a container named `steveackley-web` or `steveackley-tunnel` that another
   compose project owns.
3. writes `compose.prod.yaml`, `app.env` (the settings, web only) and `.env` (`IMAGE_REF` and
   `TUNNEL_TOKEN`, for compose interpolation), validates them and pulls. A failure here puts the
   previous files back without restarting anything.
4. starts the stack and waits for `steveackley-web` to be healthy and `steveackley-tunnel` to stay
   up. Green: it saves the files as the last good set, removes this app's unused images, and runs
   `docker image prune -f` (dangling images only). Red: it restores the last good set, starts it
   again and fails the job.

It never runs `docker system prune -a`: on the shared hub that would delete every other tenant's
images that are not running at that moment.

The job then checks `https://next.steveackley.org/api/health` and `/blog`.

## Moving off the old box

Order matters. Each step is safe to stop after.

1. Seed `/steveackleyorg/prod/dotenv` from the old box's `.env` (the pull request that added this
   folder lists the exact commands).
2. Phase 1: `terraform init`, `terraform plan -out tfplan`, `terraform apply tfplan`. It creates the
   role, the tag, the policy, the tunnel, its token parameter and `next.steveackley.org`. The apex
   and `www` are untouched and keep reaching the old box.
3. Set the production-environment secret `AWS_OIDC_ROLE_ARN` from `terraform output -raw github_actions_role_arn`
   and the repository variable `AWS_REGION=us-east-1`. Until both exist, the deploy job stops at its
   preflight step and sends nothing.
4. Merge. The site comes up on the hub at `next.steveackley.org`. Signing in there does not work
   (`BETTER_AUTH_URL` is the apex); everything else should.
5. Phase 2: import the existing apex and `www` records, set `manage_site_dns = true`, plan (expect
   two in-place updates of `content`, nothing created or destroyed), apply, purge the Cloudflare
   cache.
6. After seven clean days, retire the old box.

## Rollback

- A bad deploy: the host script returns to the last good image by itself. To go back further,
  revert the commit on `main`; the revert's deploy ships the previous code.
- After phase 2, back to the old box (while it still exists): run
  `terraform state rm 'cloudflare_dns_record.apex[0]' 'cloudflare_dns_record.www[0]'`, set
  `manage_site_dns = false`, then in the Cloudflare dashboard point both records back at
  `615d0a20-4656-4f19-a6f2-6fd45ef2f0a2.cfargotunnel.com` (the old tunnel, `steveackleyorg-prod`)
  and purge the cache. Both origins read the same database and bucket.

`prevent_destroy` on the apex and `www` records means a plan that would delete them fails instead.

## Remove

Take `next.steveackley.org` out of `cloudflare.tf` once the old box is gone. To remove the whole
stack: `terraform state rm` the apex and `www` records first (or the destroy refuses), then
`terraform destroy`, and on the hub `docker compose -f /opt/steveackleyorg/compose.prod.yaml down`
before deleting the folder.
