resource "aws_sqs_queue" "dlq" {
  name                      = local.dlq_name
  message_retention_seconds = 1209600
  sqs_managed_sse_enabled   = true
}

resource "aws_sqs_queue" "tickets" {
  name                       = local.queue_name
  visibility_timeout_seconds = 180
  message_retention_seconds  = 345600
  sqs_managed_sse_enabled    = true
  redrive_policy = jsonencode({
    deadLetterTargetArn = aws_sqs_queue.dlq.arn
    maxReceiveCount     = 3
  })
}

resource "aws_sqs_queue_redrive_allow_policy" "dlq" {
  queue_url = aws_sqs_queue.dlq.url
  redrive_allow_policy = jsonencode({
    redrivePermission = "byQueue"
    sourceQueueArns   = [aws_sqs_queue.tickets.arn]
  })
}

resource "aws_dynamodb_table" "triage" {
  name         = local.table_name
  billing_mode = "PAY_PER_REQUEST"
  hash_key     = "ticket_id"

  attribute {
    name = "ticket_id"
    type = "S"
  }

  point_in_time_recovery {
    enabled = true
  }

  server_side_encryption {
    enabled = true
  }
}

# The AWS-managed SNS key does not let CloudWatch alarms publish to an encrypted
# topic. Use a dedicated key with a grant to the CloudWatch service for this source.
resource "aws_kms_key" "alerts" {
  description             = "Encrypts EscalateIQ alert messages"
  deletion_window_in_days = 7
  enable_key_rotation     = true
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "DelegateAccountAccess"
        Effect    = "Allow"
        Principal = { AWS = "arn:${local.partition}:iam::${local.account_id}:root" }
        Action    = "kms:*"
        Resource  = "*"
      },
      {
        Sid       = "AllowAlarmEncryption"
        Effect    = "Allow"
        Principal = { Service = "cloudwatch.amazonaws.com" }
        Action    = ["kms:Decrypt", "kms:GenerateDataKey*"]
        Resource  = "*"
        Condition = {
          StringEquals = { "aws:SourceAccount" = local.account_id }
          ArnEquals = {
            "aws:SourceArn" = "arn:${local.partition}:cloudwatch:${var.aws_region}:${local.account_id}:alarm:${local.alarm_name}"
          }
        }
      },
      {
        Sid       = "AllowBudgetEncryption"
        Effect    = "Allow"
        Principal = { Service = "budgets.amazonaws.com" }
        Action    = ["kms:Decrypt", "kms:GenerateDataKey*"]
        Resource  = "*"
      }
    ]
  })
  tags = { Project = local.prefix }
}

resource "aws_sns_topic" "alerts" {
  name              = local.topic_name
  kms_master_key_id = aws_kms_key.alerts.arn
}

resource "aws_sns_topic_policy" "alerts" {
  arn = aws_sns_topic.alerts.arn
  policy = jsonencode({
    Version = "2012-10-17"
    Statement = [
      {
        Sid       = "EnableAccountAdministration"
        Effect    = "Allow"
        Principal = { AWS = "arn:${local.partition}:iam::${local.account_id}:root" }
        Action    = ["sns:GetTopicAttributes", "sns:SetTopicAttributes", "sns:Subscribe", "sns:ListSubscriptionsByTopic", "sns:DeleteTopic"]
        Resource  = aws_sns_topic.alerts.arn
      },
      {
        Sid       = "AllowDlqAlarm"
        Effect    = "Allow"
        Principal = { Service = "cloudwatch.amazonaws.com" }
        Action    = "sns:Publish"
        Resource  = aws_sns_topic.alerts.arn
        Condition = {
          StringEquals = { "aws:SourceAccount" = local.account_id }
          ArnEquals    = { "aws:SourceArn" = aws_cloudwatch_metric_alarm.dlq.arn }
        }
      },
      {
        Sid       = "AllowBudgetAlerts"
        Effect    = "Allow"
        Principal = { Service = "budgets.amazonaws.com" }
        Action    = "sns:Publish"
        Resource  = aws_sns_topic.alerts.arn
        Condition = {
          StringEquals = { "aws:SourceAccount" = local.account_id }
          ArnLike      = { "aws:SourceArn" = "arn:${local.partition}:budgets::${local.account_id}:*" }
        }
      }
    ]
  })
}

resource "aws_sns_topic_subscription" "email" {
  count     = nonsensitive(var.alert_email != "") ? 1 : 0
  topic_arn = aws_sns_topic.alerts.arn
  protocol  = "email"
  endpoint  = var.alert_email
}

resource "aws_bedrock_guardrail" "pii" {
  name                      = "${local.prefix}-pii"
  description               = "Masks common personal identifiers in triage input and output."
  blocked_input_messaging   = "Ticket content was blocked by the triage guardrail."
  blocked_outputs_messaging = "The triage response was blocked by the guardrail."

  sensitive_information_policy_config {
    dynamic "pii_entities_config" {
      for_each = toset(["EMAIL", "PHONE", "NAME", "ADDRESS", "CREDIT_DEBIT_CARD_NUMBER", "US_SOCIAL_SECURITY_NUMBER"])
      content {
        type   = pii_entities_config.value
        action = "ANONYMIZE"
      }
    }
  }
}

resource "aws_bedrock_guardrail_version" "pii" {
  guardrail_arn = aws_bedrock_guardrail.pii.guardrail_arn
  lifecycle {
    create_before_destroy = true
    replace_triggered_by  = [aws_bedrock_guardrail.pii]
  }
}

resource "aws_lambda_function" "ingest" {
  function_name    = local.ingest_name
  role             = aws_iam_role.ingest.arn
  runtime          = "python3.12"
  handler          = "ingest.handler.handler"
  timeout          = 10
  memory_size      = 128
  filename         = "${path.module}/../build/ingest.zip"
  source_code_hash = filebase64sha256("${path.module}/../build/ingest.zip")

  environment {
    variables = {
      QUEUE_URL = aws_sqs_queue.tickets.url
      LOG_LEVEL = "INFO"
    }
  }

  depends_on = [aws_iam_role_policy.ingest, aws_cloudwatch_log_group.ingest]
}

resource "aws_lambda_function" "worker" {
  function_name    = local.worker_name
  role             = aws_iam_role.worker.arn
  runtime          = "python3.12"
  handler          = "worker.handler.handler"
  timeout          = 30
  memory_size      = 256
  filename         = "${path.module}/../build/worker.zip"
  source_code_hash = filebase64sha256("${path.module}/../build/worker.zip")

  environment {
    variables = {
      TABLE_NAME        = aws_dynamodb_table.triage.name
      SNS_TOPIC_ARN     = aws_sns_topic.alerts.arn
      BEDROCK_MODEL_ID  = var.model_id
      GUARDRAIL_ID      = aws_bedrock_guardrail.pii.guardrail_id
      GUARDRAIL_VERSION = aws_bedrock_guardrail_version.pii.version
      LOG_LEVEL         = "INFO"
    }
  }

  depends_on = [aws_iam_role_policy.worker, aws_cloudwatch_log_group.worker]
}

resource "aws_lambda_event_source_mapping" "tickets" {
  event_source_arn        = aws_sqs_queue.tickets.arn
  function_name           = aws_lambda_function.worker.arn
  batch_size              = 10
  function_response_types = ["ReportBatchItemFailures"]
  scaling_config {
    maximum_concurrency = 2
  }
}

resource "aws_apigatewayv2_api" "tickets" {
  name          = "${local.prefix}-tickets"
  protocol_type = "HTTP"
  tags          = { Project = local.prefix }
}

resource "aws_apigatewayv2_integration" "ingest" {
  api_id                 = aws_apigatewayv2_api.tickets.id
  integration_type       = "AWS_PROXY"
  integration_uri        = aws_lambda_function.ingest.invoke_arn
  integration_method     = "POST"
  payload_format_version = "2.0"
  timeout_milliseconds   = 10000
}

resource "aws_apigatewayv2_route" "tickets" {
  api_id             = aws_apigatewayv2_api.tickets.id
  route_key          = "POST /tickets"
  target             = "integrations/${aws_apigatewayv2_integration.ingest.id}"
  authorization_type = "AWS_IAM"
}

resource "aws_apigatewayv2_stage" "default" {
  api_id      = aws_apigatewayv2_api.tickets.id
  name        = "$default"
  auto_deploy = true
  tags        = { Project = local.prefix }

  default_route_settings {
    throttling_burst_limit = 25
    throttling_rate_limit  = 10
  }

  access_log_settings {
    destination_arn = aws_cloudwatch_log_group.api.arn
    format = jsonencode({
      requestId       = "$context.requestId"
      routeKey        = "$context.routeKey"
      status          = "$context.status"
      responseLatency = "$context.responseLatency"
    })
  }
}

resource "aws_lambda_permission" "api" {
  statement_id  = "InvokeFromTicketRoute"
  action        = "lambda:InvokeFunction"
  function_name = aws_lambda_function.ingest.function_name
  principal     = "apigateway.amazonaws.com"
  source_arn    = "${aws_apigatewayv2_api.tickets.execution_arn}/$default/POST/tickets"
}
