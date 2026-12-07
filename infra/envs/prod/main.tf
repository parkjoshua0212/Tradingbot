# Prod: paper orders (DRY_RUN=0) at 09:05 KST Mon-Fri. Runs only the image dev already runs (CI passes dev's digest URI).
terraform {
  required_version = ">= 1.11"
  required_providers {
    aws = { source = "hashicorp/aws", version = "~> 6.0" }
  }
  backend "s3" {
    bucket       = "tradingbot-tfstate-622056304769"
    key          = "prod/terraform.tfstate"
    region       = "ap-northeast-2"
    use_lockfile = true
  }
}

provider "aws" {
  region = "ap-northeast-2"
}

variable "image_uri" {
  type        = string
  description = "Dev's digest URI: aws lambda get-function --function-name tradingbot-dev --query Code.ImageUri --output text"
}

variable "alert_email" {
  type        = string
  sensitive   = true
  description = "Set TF_VAR_alert_email (CI: the prod environment's ALERT_EMAIL secret). Never commit it."
}

module "bot" {
  source           = "../../modules/bot"
  env              = "prod"
  dry_run          = "0"
  image_uri        = var.image_uri
  alert_email      = var.alert_email
  schedule_enabled = true # cut over from the home PC on 2026-12-01 (Windows task disabled); false pauses trading
}

output "function_name" {
  value = module.bot.function_name
}

output "state_bucket" {
  value = module.bot.state_bucket
}
