# --- GitHub Actions OIDC role: sends the SSM deploy command, nothing else ---
# The image is on public GHCR, so unlike kinsketch there is no ECR repository and no push or
# pull policy.
resource "aws_iam_openid_connect_provider" "github" {
  count           = var.create_github_oidc_provider ? 1 : 0
  url             = "https://token.actions.githubusercontent.com"
  client_id_list  = ["sts.amazonaws.com"]
  thumbprint_list = ["6938fd4d98bab03faadb97b34396831e3780aea1", "1c58a3a8518e8759bf075b76b750d4f2df264fcd"]
}

locals {
  oidc_provider_arn = var.create_github_oidc_provider ? aws_iam_openid_connect_provider.github[0].arn : "arn:aws:iam::${data.aws_caller_identity.current.account_id}:oidc-provider/token.actions.githubusercontent.com"
  gh_owner          = split("/", var.github_repo)[0]
  gh_repo           = split("/", var.github_repo)[1]
  ssm_param_arn     = "arn:aws:ssm:${var.aws_region}:${data.aws_caller_identity.current.account_id}:parameter/${var.app}/prod/*"
}

resource "aws_iam_role" "github_actions" {
  name        = "${var.app}-github-actions"
  description = "Assumed by the production deploy job of ${var.github_repo}"

  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = local.oidc_provider_arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        # Only a job running in the repository's `production` environment (today, the deploy
        # job). A job without that environment cannot assume this role, which can run a shell as
        # root on the shared hub. The subject carries no branch:
        # what keeps other branches out is the environment's deployment branch policy (main
        # only), which is set by hand (README.md, "One-time setup"). GitHub issues two subject
        # formats: the classic "repo:owner/name:..." and, for newer repositories,
        # "repo:owner@OWNER_ID/name@REPO_ID:...".
        StringLike = {
          "token.actions.githubusercontent.com:sub" = [
            "repo:${var.github_repo}:environment:production",
            "repo:${local.gh_owner}@*/${local.gh_repo}@*:environment:production",
          ]
        }
        StringEquals = { "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com" }
      }
    }]
  })

  tags = { App = var.app }
}

resource "aws_iam_role_policy" "ssm_deploy" {
  name = "${var.app}-ssm-deploy"
  role = aws_iam_role.github_actions.id

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "SendToSharedHost"
        Effect    = "Allow"
        Action    = ["ssm:SendCommand"]
        Resource  = "arn:aws:ec2:*:*:instance/*"
        Condition = { StringEquals = { "ssm:resourceTag/app-${var.app}" = "true" } }
      },
      {
        Sid      = "SendRunShellScript"
        Effect   = "Allow"
        Action   = ["ssm:SendCommand"]
        Resource = "arn:aws:ssm:*:*:document/AWS-RunShellScript"
      },
      {
        Sid      = "ReadBack"
        Effect   = "Allow"
        Action   = ["ssm:GetCommandInvocation", "ssm:DescribeInstanceInformation", "ssm:ListCommandInvocations"]
        Resource = "*"
      },
    ]
  })
}

# --- Shared host: tag it for the deploy lookup, let its role read this app's parameters ---
resource "aws_ec2_tag" "hub_app" {
  resource_id = var.hub_instance_id
  key         = "app-${var.app}"
  value       = "true"
}

# /steveackleyorg/prod/dotenv (seeded by hand, never by Terraform: it would put the site's
# secrets in local state) and /steveackleyorg/prod/tunnel_token (cloudflare.tf). Both are
# SecureStrings under the AWS-managed aws/ssm key, which SSM decrypts for any principal allowed
# to read the parameter, so no KMS statement is needed.
resource "aws_iam_role_policy" "hub_read" {
  name = "${var.app}-hub-read"
  role = var.hub_role_name

  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "AppParameters"
        Effect   = "Allow"
        Action   = ["ssm:GetParameter"]
        Resource = local.ssm_param_arn
      },
    ]
  })
}
