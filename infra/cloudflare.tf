resource "random_id" "tunnel_secret" {
  byte_length = 32
}

# A new tunnel, separate from the old box's "steveackleyorg-prod". The cutover never depends on
# the old tunnel's dashboard-managed ingress, and rolling back is pointing two DNS records back.
resource "cloudflare_zero_trust_tunnel_cloudflared" "web" {
  account_id    = var.cloudflare_account_id
  name          = "${var.app}-web"
  tunnel_secret = random_id.tunnel_secret.b64_std
}

locals {
  apex_host    = var.cloudflare_zone_name
  www_host     = "www.${var.cloudflare_zone_name}"
  next_host    = "${var.next_subdomain}.${var.cloudflare_zone_name}"
  tunnel_cname = "${cloudflare_zero_trust_tunnel_cloudflared.web.id}.cfargotunnel.com"
}

# All three hostnames are routed from the start. Which tunnel a visitor reaches is decided by
# DNS alone: next.* points here from phase 1, the apex and www only from phase 2.
resource "cloudflare_zero_trust_tunnel_cloudflared_config" "web" {
  account_id = var.cloudflare_account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.web.id

  config = {
    ingress = [
      {
        hostname = local.apex_host
        # The web container by its compose service name. Nothing is published on the host.
        service = "http://web:3000"
      },
      {
        # The app answers www with a 301 to the apex (src/middleware.ts).
        hostname = local.www_host
        service  = "http://web:3000"
      },
      {
        # Temporary: proves the hub before the apex moves. Remove after the old box is retired.
        hostname = local.next_host
        service  = "http://web:3000"
      },
      {
        service = "http_status:404"
      },
    ]
  }
}

# Provider v5 dropped the tunnel resource's computed tunnel_token; the token now comes from this data source.
data "cloudflare_zero_trust_tunnel_cloudflared_token" "web" {
  account_id = var.cloudflare_account_id
  tunnel_id  = cloudflare_zero_trust_tunnel_cloudflared.web.id
}

# The tunnel token reaches the host at deploy time via SSM Parameter Store; never via GitHub secrets.
resource "aws_ssm_parameter" "tunnel_token" {
  name  = "/${var.app}/prod/tunnel_token"
  type  = "SecureString"
  value = data.cloudflare_zero_trust_tunnel_cloudflared_token.web.token
  tags  = { App = var.app }
}

# --- DNS ---
# Full names, as the provider v5 upgrade guide asks, so an imported record shows no name diff.

# Phase 1: a new record, so creating it is safe whatever else the zone holds.
resource "cloudflare_dns_record" "next" {
  zone_id = var.cloudflare_zone_id
  name    = local.next_host
  content = local.tunnel_cname
  type    = "CNAME"
  proxied = true
  ttl     = 1 # automatic; required in provider v5
  comment = "steveackleyorg hub tunnel (temporary cutover host)"
}

# Phase 2: the apex and www already exist (they point at the old box's tunnel), so they are
# imported before manage_site_dns is turned on (infra/README.md, "Phase 2"). prevent_destroy
# stops a later manage_site_dns = false from deleting the live site's records; to hand them back
# to the dashboard, `terraform state rm` them first.
resource "cloudflare_dns_record" "apex" {
  count   = var.manage_site_dns ? 1 : 0
  zone_id = var.cloudflare_zone_id
  name    = local.apex_host
  content = local.tunnel_cname
  type    = "CNAME"
  proxied = true
  ttl     = 1

  lifecycle {
    prevent_destroy = true
  }
}

resource "cloudflare_dns_record" "www" {
  count   = var.manage_site_dns ? 1 : 0
  zone_id = var.cloudflare_zone_id
  name    = local.www_host
  content = local.tunnel_cname
  type    = "CNAME"
  proxied = true
  ttl     = 1

  lifecycle {
    prevent_destroy = true
  }
}
