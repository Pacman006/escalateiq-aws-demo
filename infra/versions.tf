terraform {
  required_version = ">= 1.11.0, < 2.0.0"

  required_providers {
    aws = {
      source  = "hashicorp/aws"
      version = "~> 6.30"
    }
  }
}

provider "aws" {
  region = var.aws_region
}

data "aws_caller_identity" "current" {}
data "aws_partition" "current" {}

locals {
  partition   = data.aws_partition.current.partition
  account_id  = data.aws_caller_identity.current.account_id
  prefix      = var.resource_prefix
  ingest_name = "${local.prefix}-ingest-fn"
  worker_name = "${local.prefix}-triage-worker-fn"
  queue_name  = "${local.prefix}-tickets-queue"
  dlq_name    = "${local.prefix}-tickets-dlq"
  table_name  = "${local.prefix}-triage-records"
  topic_name  = "${local.prefix}-p1-alerts"
  budget_name = "${local.prefix}-monthly-budget"
  alarm_name  = "${local.prefix}-dlq-not-empty"
}
