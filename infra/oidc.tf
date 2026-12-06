locals {
  github_provider_arn = "arn:${local.partition}:iam::${local.account_id}:oidc-provider/token.actions.githubusercontent.com"
  backend_bucket_arn  = "arn:${local.partition}:s3:::${var.state_bucket}"
  workload_functions  = [aws_lambda_function.ingest.arn, aws_lambda_function.worker.arn]
  api_management_arn  = "arn:${local.partition}:apigateway:${var.aws_region}::/apis/${aws_apigatewayv2_api.tickets.id}"
  log_groups          = [aws_cloudwatch_log_group.ingest.arn, aws_cloudwatch_log_group.worker.arn, aws_cloudwatch_log_group.api.arn]
}

resource "aws_iam_openid_connect_provider" "github" {
  count          = var.enable_github_oidc && var.create_github_oidc_provider ? 1 : 0
  url            = "https://token.actions.githubusercontent.com"
  client_id_list = ["sts.amazonaws.com"]
}

resource "aws_iam_role" "github" {
  count = var.enable_github_oidc ? 1 : 0
  name  = "${local.prefix}-github-terraform"
  assume_role_policy = jsonencode({
    Version = "2012-10-17"
    Statement = [{
      Effect = "Allow"
      Action = "sts:AssumeRoleWithWebIdentity"
      Principal = {
        Federated = var.create_github_oidc_provider ? aws_iam_openid_connect_provider.github[0].arn : local.github_provider_arn
      }
      Condition = {
        StringEquals = {
          "token.actions.githubusercontent.com:aud" = "sts.amazonaws.com"
          "token.actions.githubusercontent.com:sub" = "repo:${var.github_repo}:ref:refs/heads/main"
        }
      }
    }]
  })

  lifecycle {
    precondition {
      condition     = var.state_bucket != ""
      error_message = "Set state_bucket when enabling the GitHub role."
    }
  }
}

# CI can read the existing stack and deploy Lambda code.
# An administrator bootstraps infrastructure and applies changes to trust and IAM policies.
resource "aws_iam_role_policy" "github" {
  count = var.enable_github_oidc ? 1 : 0
  name  = "${local.prefix}-github-terraform"
  role  = aws_iam_role.github[0].name
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Effect   = "Allow"
        Action   = ["s3:ListBucket"]
        Resource = local.backend_bucket_arn
        Condition = {
          StringLike = { "s3:prefix" = ["", "env:/", var.state_key, "${var.state_key}.tflock"] }
        }
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject"]
        Resource = "${local.backend_bucket_arn}/${var.state_key}"
      },
      {
        Effect   = "Allow"
        Action   = ["s3:GetObject", "s3:PutObject", "s3:DeleteObject"]
        Resource = "${local.backend_bucket_arn}/${var.state_key}.tflock"
      },
      {
        Effect   = "Allow"
        Action   = ["lambda:GetFunction", "lambda:GetFunctionConfiguration", "lambda:GetPolicy", "lambda:ListTags", "lambda:UpdateFunctionCode"]
        Resource = local.workload_functions
      },
      {
        Effect   = "Allow"
        Action   = ["lambda:GetEventSourceMapping", "lambda:ListTags"]
        Resource = "arn:${local.partition}:lambda:${var.aws_region}:${local.account_id}:event-source-mapping:${aws_lambda_event_source_mapping.tickets.uuid}"
      },
      {
        Effect   = "Allow"
        Action   = "apigateway:GET"
        Resource = [local.api_management_arn, "${local.api_management_arn}/*"]
      },
      {
        Effect   = "Allow"
        Action   = "execute-api:Invoke"
        Resource = "${aws_apigatewayv2_api.tickets.execution_arn}/$default/POST/tickets"
      },
      {
        Effect   = "Allow"
        Action   = ["iam:GetRole", "iam:GetRolePolicy", "iam:ListRolePolicies", "iam:ListAttachedRolePolicies", "iam:ListInstanceProfilesForRole"]
        Resource = [aws_iam_role.ingest.arn, aws_iam_role.worker.arn, aws_iam_role.github[0].arn]
      },
      {
        Effect   = "Allow"
        Action   = ["iam:GetOpenIDConnectProvider", "iam:ListOpenIDConnectProviderTags"]
        Resource = local.github_provider_arn
      },
      {
        Effect   = "Allow"
        Action   = ["sqs:GetQueueAttributes", "sqs:ListQueueTags"]
        Resource = [aws_sqs_queue.tickets.arn, aws_sqs_queue.dlq.arn]
      },
      {
        Effect   = "Allow"
        Action   = ["dynamodb:DescribeTable", "dynamodb:DescribeContinuousBackups", "dynamodb:DescribeTimeToLive", "dynamodb:ListTagsOfResource"]
        Resource = aws_dynamodb_table.triage.arn
      },
      {
        Effect   = "Allow"
        Action   = ["sns:GetTopicAttributes", "sns:ListTagsForResource", "sns:ListSubscriptionsByTopic", "sns:GetSubscriptionAttributes"]
        Resource = [aws_sns_topic.alerts.arn, "${aws_sns_topic.alerts.arn}:*"]
      },
      {
        Effect   = "Allow"
        Action   = ["bedrock:GetGuardrail", "bedrock:ListTagsForResource"]
        Resource = aws_bedrock_guardrail.pii.guardrail_arn
      },
      {
        Effect   = "Allow"
        Action   = ["kms:DescribeKey", "kms:GetKeyPolicy", "kms:GetKeyRotationStatus", "kms:ListResourceTags"]
        Resource = aws_kms_key.alerts.arn
      },
      {
        Effect   = "Allow"
        Action   = ["logs:ListTagsForResource"]
        Resource = local.log_groups
      },
      {
        Effect   = "Allow"
        Action   = ["cloudwatch:DescribeAlarms", "cloudwatch:ListTagsForResource"]
        Resource = aws_cloudwatch_metric_alarm.dlq.arn
      },
      {
        Effect   = "Allow"
        Action   = ["budgets:ViewBudget", "budgets:ListTagsForResource"]
        Resource = "arn:${local.partition}:budgets::${local.account_id}:budget/${local.budget_name}"
      },
      {
        Effect   = "Allow"
        Action   = ["logs:DescribeLogGroups", "sts:GetCallerIdentity"]
        Resource = "*"
      }
    ]
  })
}
