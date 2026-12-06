variable "aws_region" {
  description = "AWS region"
  type        = string
  default     = "us-east-1"
}

variable "app" {
  description = "App slug; used for names, the /<app>/prod/* parameters and the app-<slug> tag the deploy workflow targets"
  type        = string
  default     = "steveackleyorg"
}

variable "cloudflare_zone_name" {
  description = "The site's zone; the apex is the canonical host"
  type        = string
  default     = "steveackley.org"
}

variable "next_subdomain" {
  description = "Temporary host that reaches the hub before the apex moves"
  type        = string
  default     = "next"
}

variable "manage_site_dns" {
  description = "Phase 2 switch. false: Terraform leaves the apex and www records alone (they still point at the old box). true: it owns them and points them at this tunnel. Import both records before turning it on."
  type        = bool
  default     = false
}

variable "cloudflare_api_token" {
  description = "Cloudflare API token: Zone:DNS:Edit and Zone:Zone:Read on steveackley.org, Account:Cloudflare Tunnel:Edit"
  type        = string
  sensitive   = true
}

variable "cloudflare_account_id" {
  description = "Cloudflare account ID"
  type        = string
}

variable "cloudflare_zone_id" {
  description = "Zone ID of cloudflare_zone_name"
  type        = string
}

variable "github_repo" {
  description = "GitHub repo in owner/name format; scopes the OIDC role"
  type        = string
  default     = "stevenfackley/steveackley-website"
}

variable "create_github_oidc_provider" {
  description = "false when the account already has the GitHub Actions OIDC provider (it does: created by another project)"
  type        = bool
  default     = false
}

# --- Shared host ---
# The site runs on the shared x86 host Qavren-Web-Server. That host is hand-built (no Terraform
# owns it), so this root only attaches what the site needs: a tag the deploy finds it by, and
# read access to this app's parameters on the host's existing instance role.
variable "hub_instance_id" {
  description = "Shared x86 host that runs the site (Qavren-Web-Server)."
  type        = string
  default     = "i-03ba0ecb6f5697d64"
}

variable "hub_role_name" {
  description = "Instance role of the shared host. Not managed here; this root only adds an inline policy to it."
  type        = string
  default     = "QavrenRole"
}
