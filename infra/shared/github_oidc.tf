# GitHub Actions -> AWS without stored keys: GitHub signs a short-lived OIDC token, STS swaps it for 1 h role credentials.

data "aws_caller_identity" "me" {}
data "aws_region" "current" {}

locals {
  acct     = data.aws_caller_identity.me.account_id
  region   = data.aws_region.current.region
  envs     = ["dev", "prod"]
  dev_role = "arn:aws:iam::${local.acct}:role/tradingbot-dev"
  # prod names, all created by modules/bot with env = "prod"
  prod_role       = "arn:aws:iam::${local.acct}:role/tradingbot-prod"
  prod_sched_role = "arn:aws:iam::${local.acct}:role/tradingbot-prod-scheduler"
  prod_fn         = "arn:aws:lambda:${local.region}:${local.acct}:function:tradingbot-prod"
  prod_topic      = "arn:aws:sns:${local.region}:${local.acct}:tradingbot-prod-alerts"
}

resource "aws_iam_openid_connect_provider" "github" {
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
  # no thumbprint_list: IAM validates GitHub's certificate against its own trusted CAs
}

# Ceiling for the bot Lambda roles (dev + prod): whatever policy CI writes on them, they can never exceed this.
resource "aws_iam_policy" "boundary" {
  name        = "tradingbot-boundary" # modules/bot references this name
  description = "Permissions boundary for tradingbot-<env> Lambda roles"
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Sid = "Logs", Effect = "Allow", Action = ["logs:CreateLogStream", "logs:PutLogEvents"], Resource = [for e in local.envs : "arn:aws:logs:${local.region}:${local.acct}:log-group:/aws/lambda/tradingbot-${e}:*"] },
      { Sid = "StateObjects", Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject"], Resource = [for e in local.envs : "arn:aws:s3:::tradingbot-${e}-state-${local.acct}/*"] },
      { Sid = "StateList", Effect = "Allow", Action = "s3:ListBucket", Resource = [for e in local.envs : "arn:aws:s3:::tradingbot-${e}-state-${local.acct}"] },
      { Sid = "Claims", Effect = "Allow", Action = "dynamodb:PutItem", Resource = [for e in local.envs : "arn:aws:dynamodb:${local.region}:${local.acct}:table/tradingbot-${e}"] },
      { Sid = "Secrets", Effect = "Allow", Action = "ssm:GetParametersByPath", Resource = [for e in local.envs : "arn:aws:ssm:${local.region}:${local.acct}:parameter/tradingbot/${e}"] },
      { Sid = "SchedulerInvoke", Effect = "Allow", Action = "lambda:InvokeFunction", Resource = local.prod_fn }, # tradingbot-prod-scheduler
      { Sid = "DecryptViaSsm", Effect = "Allow", Action = "kms:Decrypt", Resource = "*", Condition = { StringEquals = { "kms:ViaService" = "ssm.${local.region}.amazonaws.com" } } },
    ]
  })
}

resource "aws_iam_role" "github_deploy" {
  name = "tradingbot-github-deploy"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = aws_iam_openid_connect_provider.github.arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          # main branch of this repo only: PRs, forks and other branches get no token that matches.
          # The repo uses GitHub's immutable subject (owner@id/repo@id), so a renamed or re-created repo cannot match.
          "token.actions.githubusercontent.com:sub" = "repo:parkjoshua0212@230341126/Tradingbot@1402600725:ref:refs/heads/main"
        }
      }
    }]
  })
}

# Dev only, by exact name. infra/shared and bootstrap are out of reach, so CI cannot widen its own access.
resource "aws_iam_role_policy" "github_deploy" {
  name = "deploy-dev"
  role = aws_iam_role.github_deploy.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Sid = "EcrLogin", Effect = "Allow", Action = "ecr:GetAuthorizationToken", Resource = "*" },
      {
        Sid    = "EcrRepo"
        Effect = "Allow"
        Action = [
          "ecr:BatchCheckLayerAvailability", "ecr:InitiateLayerUpload", "ecr:UploadLayerPart", "ecr:CompleteLayerUpload", "ecr:PutImage",
          "ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer", "ecr:DescribeImages", "ecr:DescribeRepositories", # aws_ecr_image most_recent looks up the repo first
          "ecr:GetRepositoryPolicy", "ecr:SetRepositoryPolicy",                                                # Lambda adds its pull grant to the repo policy as the caller
        ]
        Resource = aws_ecr_repository.bot.arn
      },
      # env:/ is where init looks for workspaces; denying it fails init
      { Sid = "TfStateList", Effect = "Allow", Action = "s3:ListBucket", Resource = "arn:aws:s3:::tradingbot-tfstate-${local.acct}", Condition = { StringLike = { "s3:prefix" = ["dev/*", "env:/*"] } } },
      { Sid = "TfStateObjects", Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"], Resource = "arn:aws:s3:::tradingbot-tfstate-${local.acct}/dev/*" },
      { Sid = "DevBucket", Effect = "Allow", Action = "s3:*", Resource = "arn:aws:s3:::tradingbot-dev-state-${local.acct}" },
      { Sid = "DevTable", Effect = "Allow", Action = "dynamodb:*", Resource = "arn:aws:dynamodb:${local.region}:${local.acct}:table/tradingbot-dev" },
      {
        Sid      = "DevParams"
        Effect   = "Allow"
        Action   = ["ssm:GetParameter", "ssm:GetParameters", "ssm:PutParameter", "ssm:DeleteParameter", "ssm:AddTagsToResource", "ssm:RemoveTagsFromResource", "ssm:ListTagsForResource"]
        Resource = "arn:aws:ssm:${local.region}:${local.acct}:parameter/tradingbot/dev/*"
      },
      { Sid = "DescribeParams", Effect = "Allow", Action = "ssm:DescribeParameters", Resource = "*" },
      { Sid = "DevLogs", Effect = "Allow", Action = "logs:*", Resource = ["arn:aws:logs:${local.region}:${local.acct}:log-group:/aws/lambda/tradingbot-dev", "arn:aws:logs:${local.region}:${local.acct}:log-group:/aws/lambda/tradingbot-dev:*"] },
      { Sid = "DescribeLogGroups", Effect = "Allow", Action = "logs:DescribeLogGroups", Resource = "*" },
      { Sid = "DevFunction", Effect = "Allow", Action = "lambda:*", Resource = ["arn:aws:lambda:${local.region}:${local.acct}:function:tradingbot-dev", "arn:aws:lambda:${local.region}:${local.acct}:function:tradingbot-dev:*"] },
      { Sid = "DevRoleRead", Effect = "Allow", Action = ["iam:GetRole", "iam:GetRolePolicy", "iam:ListRolePolicies", "iam:ListAttachedRolePolicies", "iam:ListInstanceProfilesForRole"], Resource = local.dev_role },
      # can only shape the dev role while the boundary stays on it, so no policy CI writes there can exceed the boundary
      {
        Sid       = "DevRoleWriteBounded"
        Effect    = "Allow"
        Action    = ["iam:CreateRole", "iam:PutRolePolicy", "iam:DeleteRolePolicy", "iam:PutRolePermissionsBoundary"]
        Resource  = local.dev_role
        Condition = { StringEquals = { "iam:PermissionsBoundary" = aws_iam_policy.boundary.arn } }
      },
      { Sid = "PassDevRole", Effect = "Allow", Action = "iam:PassRole", Resource = local.dev_role, Condition = { StringEquals = { "iam:PassedToService" = "lambda.amazonaws.com" } } },
      { Sid = "KeepBoundary", Effect = "Deny", Action = "iam:DeleteRolePermissionsBoundary", Resource = "*" },
      # lambda:* above must not let CI open the function to other principals or the internet
      { Sid = "NoPublicLambda", Effect = "Deny", Action = ["lambda:AddPermission", "lambda:RemovePermission", "lambda:CreateFunctionUrlConfig", "lambda:UpdateFunctionUrlConfig"], Resource = "*" },
    ]
  })
}

# Prod deploy role: only jobs running in the GitHub environment "prod" (required reviewer, main only) get a matching token.
resource "aws_iam_role" "github_deploy_prod" {
  name = "tradingbot-github-deploy-prod"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Federated = aws_iam_openid_connect_provider.github.arn }
      Action    = "sts:AssumeRoleWithWebIdentity"
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          # an environment job's sub names the environment, not the branch: the environment's branch rule (main) does that check
          "token.actions.githubusercontent.com:sub" = "repo:parkjoshua0212@230341126/Tradingbot@1402600725:environment:prod"
        }
      }
    }]
  })
}

# Same shape as deploy-dev, prod names only. No ECR push: prod only runs images dev already runs.
resource "aws_iam_role_policy" "github_deploy_prod" {
  name = "deploy-prod"
  role = aws_iam_role.github_deploy_prod.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid      = "EcrRead"
        Effect   = "Allow"
        Action   = ["ecr:BatchGetImage", "ecr:GetDownloadUrlForLayer", "ecr:DescribeImages", "ecr:DescribeRepositories", "ecr:GetRepositoryPolicy", "ecr:SetRepositoryPolicy"]
        Resource = aws_ecr_repository.bot.arn
      },
      { Sid = "TfStateList", Effect = "Allow", Action = "s3:ListBucket", Resource = "arn:aws:s3:::tradingbot-tfstate-${local.acct}", Condition = { StringLike = { "s3:prefix" = ["prod/*", "env:/*"] } } },
      { Sid = "TfStateObjects", Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"], Resource = "arn:aws:s3:::tradingbot-tfstate-${local.acct}/prod/*" },
      { Sid = "ProdBucket", Effect = "Allow", Action = "s3:*", Resource = "arn:aws:s3:::tradingbot-prod-state-${local.acct}" },
      { Sid = "ProdTable", Effect = "Allow", Action = "dynamodb:*", Resource = "arn:aws:dynamodb:${local.region}:${local.acct}:table/tradingbot-prod" },
      {
        Sid      = "ProdParams"
        Effect   = "Allow"
        Action   = ["ssm:GetParameter", "ssm:GetParameters", "ssm:PutParameter", "ssm:DeleteParameter", "ssm:AddTagsToResource", "ssm:RemoveTagsFromResource", "ssm:ListTagsForResource"]
        Resource = "arn:aws:ssm:${local.region}:${local.acct}:parameter/tradingbot/prod/*"
      },
      { Sid = "DescribeParams", Effect = "Allow", Action = "ssm:DescribeParameters", Resource = "*" },
      { Sid = "ProdLogs", Effect = "Allow", Action = "logs:*", Resource = ["arn:aws:logs:${local.region}:${local.acct}:log-group:/aws/lambda/tradingbot-prod", "arn:aws:logs:${local.region}:${local.acct}:log-group:/aws/lambda/tradingbot-prod:*"] },
      { Sid = "DescribeLogGroups", Effect = "Allow", Action = "logs:DescribeLogGroups", Resource = "*" },
      { Sid = "ProdFunction", Effect = "Allow", Action = "lambda:*", Resource = [local.prod_fn, "${local.prod_fn}:*"] },
      { Sid = "ProdRolesRead", Effect = "Allow", Action = ["iam:GetRole", "iam:GetRolePolicy", "iam:ListRolePolicies", "iam:ListAttachedRolePolicies", "iam:ListInstanceProfilesForRole"], Resource = [local.prod_role, local.prod_sched_role] },
      {
        Sid       = "ProdRolesWriteBounded"
        Effect    = "Allow"
        Action    = ["iam:CreateRole", "iam:PutRolePolicy", "iam:DeleteRolePolicy", "iam:PutRolePermissionsBoundary"]
        Resource  = [local.prod_role, local.prod_sched_role]
        Condition = { StringEquals = { "iam:PermissionsBoundary" = aws_iam_policy.boundary.arn } }
      },
      { Sid = "PassBotRole", Effect = "Allow", Action = "iam:PassRole", Resource = local.prod_role, Condition = { StringEquals = { "iam:PassedToService" = "lambda.amazonaws.com" } } },
      { Sid = "PassSchedulerRole", Effect = "Allow", Action = "iam:PassRole", Resource = local.prod_sched_role, Condition = { StringEquals = { "iam:PassedToService" = "scheduler.amazonaws.com" } } },
      {
        Sid      = "ProdSchedule"
        Effect   = "Allow"
        Action   = ["scheduler:GetSchedule", "scheduler:CreateSchedule", "scheduler:UpdateSchedule", "scheduler:DeleteSchedule"]
        Resource = "arn:aws:scheduler:${local.region}:${local.acct}:schedule/default/tradingbot-prod"
      },
      { Sid = "ProdTopic", Effect = "Allow", Action = "sns:*", Resource = [local.prod_topic, "${local.prod_topic}:*"] }, # :* = its subscriptions
      {
        Sid      = "ProdAlarm"
        Effect   = "Allow"
        Action   = ["cloudwatch:PutMetricAlarm", "cloudwatch:DeleteAlarms", "cloudwatch:ListTagsForResource", "cloudwatch:TagResource", "cloudwatch:UntagResource"]
        Resource = "arn:aws:cloudwatch:${local.region}:${local.acct}:alarm:tradingbot-prod-errors"
      },
      { Sid = "DescribeAlarms", Effect = "Allow", Action = "cloudwatch:DescribeAlarms", Resource = "*" }, # read-only
      { Sid = "KeepBoundary", Effect = "Deny", Action = "iam:DeleteRolePermissionsBoundary", Resource = "*" },
      # lambda:* must not let CI open the function up, or run it: an invoke here places real (paper) orders
      { Sid = "NoPublicOrInvoke", Effect = "Deny", Action = ["lambda:AddPermission", "lambda:RemovePermission", "lambda:CreateFunctionUrlConfig", "lambda:UpdateFunctionUrlConfig", "lambda:InvokeFunction"], Resource = "*" },
    ]
  })
}

output "github_deploy_prod_role_arn" {
  value = aws_iam_role.github_deploy_prod.arn
}

output "github_deploy_role_arn" {
  value = aws_iam_role.github_deploy.arn
}
