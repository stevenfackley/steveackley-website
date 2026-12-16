# Production Host

steveackley.org runs on the shared x86 hub **Qavren-Web-Server** (`i-03ba0ecb6f5697d64`,
t3a.large, Ubuntu), next to the hub's other tenants. It no longer has a box of its own: the old
`steveackleyorg-server` (`i-03f047935850ccf27`, Amazon Linux 2023) is retired once the move in
[`infra/README.md`](../../infra/README.md) is finished.

See [../DEPLOYMENT_ARCHITECTURE.md](../DEPLOYMENT_ARCHITECTURE.md) for the pipeline and
[`infra/README.md`](../../infra/README.md) for Terraform, settings, deploy and rollback.

---

## What runs there

| Container | Image | Role |
|---|---|---|
| `steveackley-web` | `ghcr.io/stevenfackley/steveackley-web@sha256:…` | Astro SSR on `:3000`, inside the stack network only |
| `steveackley-tunnel` | `cloudflare/cloudflared:latest` | Tunnel `steveackleyorg-web`; routes the apex, `www` and `next` to `http://web:3000` |

Compose project `steveackleyorg`, rootful Docker, files in `/opt/steveackleyorg` (root only, mode 600):

```
/opt/steveackleyorg/
├── compose.prod.yaml        <- written by every deploy from the repo's compose.prod.yaml
├── .env                     <- IMAGE_REF + TUNNEL_TOKEN (compose interpolation only)
├── app.env                  <- the site's settings, from /steveackleyorg/prod/dotenv
├── *.good                   <- the last green deploy's three files (the rollback target)
├── *.prev                   <- the files before the latest deploy started
└── .incoming/               <- what the SSM command delivered (compose file + host-deploy.sh)
```

No host port is published, no inbound port is needed, and there is no database container: the
site uses qavren-db (schema `steveackleyorg`) and Cloudflare R2.

---

## Access

There is no SSH key for this app. Use Session Manager (read-only checks are fine; anything that
changes the stack belongs in a deploy):

```powershell
aws ssm start-session --region us-east-1 --target i-03ba0ecb6f5697d64
```

Then, on the host (Docker needs root; `ubuntu` is not in the `docker` group):

```bash
sudo docker ps --filter name=steveackley
sudo docker logs steveackley-web --tail 50
sudo docker logs steveackley-tunnel --tail 50      # expect "Registered tunnel connection"
sudo docker inspect --format '{{.Config.Image}}' steveackley-web
sudo sed -n 's/^IMAGE_REF=//p' /opt/steveackleyorg/.env.good
```

Never print `/opt/steveackleyorg/app.env` or `.env`; `sudo cut -d= -f1 /opt/steveackleyorg/app.env`
shows the key names.

---

## Health checks

- **Container:** compose polls `http://127.0.0.1:3000/api/health` inside `steveackley-web` every 10 s
  (start period 40 s, which covers the entrypoint's 30-second admin seed cap).
- **Deploy:** `deploy/host-deploy.sh` waits for `steveackley-web` to be healthy and
  `steveackley-tunnel` to stay running, then fetches `/blog` from inside `steveackley-web`.
  `/api/health` never touches the database, so only that second check catches a wrong
  `DATABASE_URL` or a query regression; a deploy is saved as the last good one only when both
  pass. The workflow then checks `/api/health` and `/blog` on
  `https://next.steveackley.org`.

---

## Maintenance

- **Disk:** each green deploy removes this app's unused images and dangling images. Do not run
  `docker system prune -a` on the hub: it removes other tenants' images that are not running.
- **Tunnel image:** pulled on every deploy (`cloudflare/cloudflared:latest`).
- **Settings or secret rotation:** edit `/steveackleyorg/prod/dotenv` and redeploy
  ([`infra/README.md`](../../infra/README.md), "The site's settings").

---

## Troubleshooting

### Site returns Cloudflare 1033 or 502

```bash
sudo docker ps --filter name=steveackley
sudo docker logs steveackley-tunnel --tail 50
sudo docker logs steveackley-web --tail 100
```

1033 means no connector: the tunnel container is down or its token is wrong
(`/steveackleyorg/prod/tunnel_token`, written by Terraform). 502 means the tunnel is up but `web`
is not answering.

### Styles not loading (white / unstyled page)

Cloudflare served cached HTML that points at a previous build's hashed assets. Purge: Cloudflare
dashboard, steveackley.org, Caching, Configuration, Purge Everything.

### Admin login not working

Auth is Better Auth; the credential hash is **scrypt** (`<saltHex>:<keyHex>`), **not bcrypt**. The
seed accepts `ADMIN_PASSWORD` (plaintext, preferred, hashed at seed time) or `ADMIN_PASSWORD_HASH`
(must already be a valid scrypt `salt:key` hash; `npm run setup:admin` prints none, it writes the admin straight into the DB at `DATABASE_URL`, so for prod prefer `ADMIN_PASSWORD` in the dotenv parameter).
Login only works on the host named in `BETTER_AUTH_URL` (the apex), not on `next.steveackley.org`.

```bash
sudo docker logs steveackley-web 2>&1 | grep -i admin    # which admin vars are set; values hidden
```

### A deploy failed

The job log carries the host script's output. "Nothing was changed" means it stopped before
touching the stack (missing parameter, missing key, name clash). "rolled back" means the new image
never turned healthy or its `/blog` never answered ("cannot read its database"), and the last good one is serving again; the container logs printed above that
line say why.
