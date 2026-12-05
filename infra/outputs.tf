output "github_actions_role_arn" {
  description = "Set as the production-environment secret AWS_OIDC_ROLE_ARN"
  value       = aws_iam_role.github_actions.arn
}

output "tunnel_id" {
  description = "Cloudflare tunnel id of the hub's connector"
  value       = cloudflare_zero_trust_tunnel_cloudflared.web.id
}

output "tunnel_cname" {
  description = "What the apex and www point at once phase 2 is applied"
  value       = local.tunnel_cname
}

output "next_hostname" {
  description = "Temporary host that reaches the hub"
  value       = local.next_host
}
