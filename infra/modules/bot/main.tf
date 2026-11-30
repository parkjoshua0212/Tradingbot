# Everything one environment (dev or prod) needs: state bucket, table, secrets, Lambda and its role.
# Prod-only pieces (count = local.prod): weekday schedule, Errors alarm, SNS email.
terraform {
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
}

variable "env" {
  type = string
  validation {
    condition     = contains(["dev", "prod"], var.env)
    error_message = "env must be dev or prod."
  }
}

variable "dry_run" {
  type        = string
  default     = null
  description = "Only \"0\" places orders. Leave null (dev) so DRY_RUN is unset and the handler fails safe to a dry run."
}

variable "image_uri" {
  type        = string
  description = "Digest URI (repo@sha256:...) to run. CI passes the image it built (dev) or the one dev runs (prod); never \"newest in ECR\"."
  validation {
    condition     = can(regex("@sha256:[0-9a-f]{64}$", var.image_uri)) # a digest cannot be re-pointed, a tag lookup can drift
    error_message = "image_uri must be a digest URI (...@sha256:<64 hex>)."
  }
}

variable "alert_email" {
  type        = string
  default     = null
  sensitive   = true
  description = "Prod only: alarm emails go here. Pass via TF_VAR_alert_email; never commit it (the repo and Actions logs are public)."
  validation {
    condition     = var.env != "prod" || (var.alert_email != null && var.alert_email != "") # "" = missing CI secret
    error_message = "prod needs alert_email (set TF_VAR_alert_email; in CI the prod environment's ALERT_EMAIL secret)."
  }
}

variable "schedule_enabled" {
  type        = bool
  default     = false
  description = "Prod only: run at 09:05 KST Mon-Fri. Off until cutover, or prod and the home PC would both trade the same account."
}

data "aws_caller_identity" "me" {}
data "aws_region" "current" {}

locals {
  name       = "tradingbot-${var.env}"
  param_path = "/tradingbot/${var.env}"
  prod       = var.env == "prod" ? 1 : 0
  boundary   = "arn:aws:iam::${data.aws_caller_identity.me.account_id}:policy/tradingbot-boundary" # infra/shared; caps what CI can grant these roles
  secrets    = toset(["KIS_MOCK_APP_KEY", "KIS_MOCK_APP_SECRET", "KIS_MOCK_ACCOUNT", "KIS_MOCK_PRODUCT_CODE", "DISCORD_WEBHOOK_URL"])
}

# --- state files (state.json, last_run.txt, KILL, results/*.csv) ---
resource "aws_s3_bucket" "state" {
  bucket = "${local.name}-state-${data.aws_caller_identity.me.account_id}"
}

resource "aws_s3_bucket_versioning" "state" {
  bucket = aws_s3_bucket.state.id
  versioning_configuration {
    status = "Enabled" # state.json is the ledger: a bad write can be rolled back
  }
}

resource "aws_s3_bucket_server_side_encryption_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    apply_server_side_encryption_by_default {
      sse_algorithm = "AES256"
    }
  }
}

resource "aws_s3_bucket_public_access_block" "state" {
  bucket                  = aws_s3_bucket.state.id
  block_public_acls       = true
  block_public_policy     = true
  ignore_public_acls      = true
  restrict_public_buckets = true
}

resource "aws_s3_bucket_policy" "state" {
  bucket = aws_s3_bucket.state.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Sid       = "DenyInsecureTransport"
      Effect    = "Deny"
      Principal = "*"
      Action    = "s3:*"
      Resource  = [aws_s3_bucket.state.arn, "${aws_s3_bucket.state.arn}/*"]
      Condition = { Bool = { "aws:SecureTransport" = "false" } }
    }]
  })
  depends_on = [aws_s3_bucket_public_access_block.state]
}

resource "aws_s3_bucket_lifecycle_configuration" "state" {
  bucket = aws_s3_bucket.state.id
  rule {
    id     = "expire-old-versions"
    status = "Enabled"
    filter {}
    noncurrent_version_expiration {
      noncurrent_days           = 90
      newer_noncurrent_versions = 10
    }
  }
  depends_on = [aws_s3_bucket_versioning.state]
}

# --- once-per-day guard (RUN#<date>) and order copies (ORDER#<odno>) ---
resource "aws_dynamodb_table" "bot" {
  name                        = local.name
  billing_mode                = "PROVISIONED" # the always-free 25 RCU/WCU covers provisioned mode only
  read_capacity               = 1
  write_capacity              = 1 # handler writes only new or changed orders
  hash_key                    = "pk"
  deletion_protection_enabled = var.env == "prod"

  attribute {
    name = "pk"
    type = "S"
  }
}

# --- secrets: Terraform creates the names; you set the values with put-parameter --overwrite ---
resource "aws_ssm_parameter" "secret" {
  for_each         = local.secrets
  name             = "${local.param_path}/${each.key}"
  type             = "SecureString" # AWS-managed aws/ssm key: free, and its key policy already lets this account decrypt via SSM
  value_wo         = "set-me"       # write-only: never stored in state, so real values set later never land there either
  value_wo_version = 1              # only a bump re-sends the placeholder; your overwrites are left alone
}

# --- Lambda ---
resource "aws_cloudwatch_log_group" "bot" {
  name              = "/aws/lambda/${local.name}" # created before the function so retention applies from the first run
  retention_in_days = 7
}

resource "aws_iam_role" "bot" {
  name                 = local.name
  permissions_boundary = local.boundary
  assume_role_policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Principal = { Service = "lambda.amazonaws.com" }, Action = "sts:AssumeRole" }]
  })
}

resource "aws_iam_role_policy" "bot" {
  name = "run"
  role = aws_iam_role.bot.id
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      { Effect = "Allow", Action = ["logs:CreateLogStream", "logs:PutLogEvents"], Resource = "${aws_cloudwatch_log_group.bot.arn}:*" },
      { Effect = "Allow", Action = ["s3:GetObject", "s3:PutObject"], Resource = "${aws_s3_bucket.state.arn}/*" },
      # without ListBucket a missing file is 403, not 404, and the handler's "first run, no KILL" path would crash
      { Effect = "Allow", Action = "s3:ListBucket", Resource = aws_s3_bucket.state.arn },
      { Effect = "Allow", Action = "dynamodb:PutItem", Resource = aws_dynamodb_table.bot.arn },
      { Effect = "Allow", Action = "ssm:GetParametersByPath", Resource = "arn:aws:ssm:${data.aws_region.current.region}:${data.aws_caller_identity.me.account_id}:parameter${local.param_path}" },
    ]
  })
}

resource "aws_lambda_function" "bot" {
  function_name = local.name
  role          = aws_iam_role.bot.arn
  package_type  = "Image"
  image_uri     = var.image_uri
  architectures = ["arm64"]
  memory_size   = 1024 # guess (pandas import); set from "Max Memory Used" after the first invoke
  timeout       = 300  # guess: ~10 orders at 0.6 s + a 10 s fill poll + data fetch; set from "Duration"

  environment {
    variables = merge(
      { STATE_BUCKET = aws_s3_bucket.state.bucket, TABLE_NAME = aws_dynamodb_table.bot.name, PARAM_PATH = local.param_path },
      var.dry_run == null ? {} : { DRY_RUN = var.dry_run },
    )
  }

  depends_on = [aws_cloudwatch_log_group.bot, aws_iam_role_policy.bot]
}

resource "aws_lambda_function_event_invoke_config" "bot" {
  function_name          = aws_lambda_function.bot.function_name
  maximum_retry_attempts = 0 # a retried run could place orders twice; the date guard is the backstop, not the plan
}

# --- prod only: 09:05 KST weekday run, crash alarm, alarm email ---
resource "aws_iam_role" "scheduler" {
  count                = local.prod
  name                 = "${local.name}-scheduler"
  permissions_boundary = local.boundary
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect    = "Allow"
      Principal = { Service = "scheduler.amazonaws.com" }
      Action    = "sts:AssumeRole"
      # confused deputy: only schedules in this account's default group (AWS requires the group ARN here, not the schedule's)
      Condition = { StringEquals = {
        "aws:SourceAccount" = data.aws_caller_identity.me.account_id
        "aws:SourceArn"     = "arn:aws:scheduler:${data.aws_region.current.region}:${data.aws_caller_identity.me.account_id}:schedule-group/default"
      } }
    }]
  })
}

resource "aws_iam_role_policy" "scheduler" {
  count = local.prod
  name  = "invoke"
  role  = aws_iam_role.scheduler[0].id
  policy = jsonencode({
    Version   = "2012-10-17"
    Statement = [{ Effect = "Allow", Action = "lambda:InvokeFunction", Resource = aws_lambda_function.bot.arn }]
  })
}

resource "aws_scheduler_schedule" "bot" {
  count                        = local.prod
  name                         = local.name
  state                        = var.schedule_enabled ? "ENABLED" : "DISABLED"
  schedule_expression          = "cron(5 9 ? * MON-FRI *)" # holidays still fire; trading.py skips them
  schedule_expression_timezone = "Asia/Seoul"

  flexible_time_window {
    mode = "OFF"
  }

  target {
    arn      = aws_lambda_function.bot.arn
    role_arn = aws_iam_role.scheduler[0].arn
    input    = jsonencode({})
    retry_policy {
      maximum_retry_attempts = 0 # a retry could place orders twice; the DynamoDB claim is the backstop
    }
  }

  depends_on = [aws_iam_role_policy.scheduler]
}

resource "aws_sns_topic" "alerts" {
  count = local.prod
  name  = "${local.name}-alerts"
}

resource "aws_sns_topic_subscription" "email" {
  count     = local.prod
  topic_arn = aws_sns_topic.alerts[0].arn
  protocol  = "email" # stays "pending" until you click the link AWS emails you
  endpoint  = var.alert_email
}

resource "aws_cloudwatch_metric_alarm" "errors" {
  count               = local.prod
  alarm_name          = "${local.name}-errors"
  alarm_description   = "tradingbot-prod crashed or timed out. Logs: /aws/lambda/${local.name}"
  namespace           = "AWS/Lambda"
  metric_name         = "Errors"
  dimensions          = { FunctionName = aws_lambda_function.bot.function_name }
  statistic           = "Sum"
  period              = 300 # one run a day: a 5-min period emails within minutes, then returns to OK (one email per failed run)
  evaluation_periods  = 1
  threshold           = 1
  comparison_operator = "GreaterThanOrEqualToThreshold"
  treat_missing_data  = "notBreaching" # no run (night, weekend) is not an error
  alarm_actions       = [aws_sns_topic.alerts[0].arn]
}

output "function_name" {
  value = aws_lambda_function.bot.function_name
}

output "state_bucket" {
  value = aws_s3_bucket.state.bucket
}
