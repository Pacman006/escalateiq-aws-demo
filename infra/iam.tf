data "aws_iam_policy_document" "lambda_trust" {
  statement {
    actions = ["sts:AssumeRole"]
    principals {
      type        = "Service"
      identifiers = ["lambda.amazonaws.com"]
    }
  }
}

resource "aws_iam_role" "ingest" {
  name               = "${local.prefix}-ingest-role"
  assume_role_policy = data.aws_iam_policy_document.lambda_trust.json
}

resource "aws_iam_role" "worker" {
  name               = "${local.prefix}-worker-role"
  assume_role_policy = data.aws_iam_policy_document.lambda_trust.json
}

locals {
  is_profile          = length(var.model_destination_regions) != 0
  foundation_model_id = local.is_profile ? replace(var.model_id, "/^[^.]+[.]/", "") : var.model_id
  foundation_model_arns = [
    for region in(local.is_profile ? setunion(var.model_destination_regions, toset([var.aws_region])) : toset([var.aws_region])) :
    "arn:${local.partition}:bedrock:${region}::foundation-model/${local.foundation_model_id}"
  ]
  inference_profile_arn = "arn:${local.partition}:bedrock:${var.aws_region}:${local.account_id}:inference-profile/${var.model_id}"
}

data "aws_iam_policy_document" "ingest" {
  statement {
    actions   = ["sqs:SendMessage"]
    resources = [aws_sqs_queue.tickets.arn]
  }

  statement {
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.ingest.arn}:log-stream:*"]
  }
}

data "aws_iam_policy_document" "worker" {
  statement {
    actions   = ["sqs:ReceiveMessage", "sqs:DeleteMessage", "sqs:GetQueueAttributes"]
    resources = [aws_sqs_queue.tickets.arn]
  }

  statement {
    actions   = ["dynamodb:PutItem", "dynamodb:GetItem", "dynamodb:UpdateItem", "dynamodb:DeleteItem"]
    resources = [aws_dynamodb_table.triage.arn]
  }

  statement {
    actions   = ["sns:Publish"]
    resources = [aws_sns_topic.alerts.arn]
  }

  statement {
    actions   = ["kms:Decrypt", "kms:GenerateDataKey*"]
    resources = [aws_kms_key.alerts.arn]
    condition {
      test     = "StringEquals"
      variable = "kms:EncryptionContext:aws:sns:topicArn"
      values   = [aws_sns_topic.alerts.arn]
    }
  }

  statement {
    actions   = ["bedrock:ApplyGuardrail"]
    resources = [aws_bedrock_guardrail.pii.guardrail_arn]
  }

  dynamic "statement" {
    for_each = local.is_profile ? [local.inference_profile_arn] : []
    content {
      actions   = ["bedrock:InvokeModel"]
      resources = [statement.value]
    }
  }

  statement {
    actions   = ["bedrock:InvokeModel"]
    resources = local.foundation_model_arns
    dynamic "condition" {
      for_each = local.is_profile ? [local.inference_profile_arn] : []
      content {
        test     = "ArnEquals"
        variable = "bedrock:InferenceProfileArn"
        values   = [condition.value]
      }
    }
  }

  statement {
    actions   = ["logs:CreateLogStream", "logs:PutLogEvents"]
    resources = ["${aws_cloudwatch_log_group.worker.arn}:log-stream:*"]
  }
}

resource "aws_iam_role_policy" "ingest" {
  name   = "${local.prefix}-ingest"
  role   = aws_iam_role.ingest.id
  policy = data.aws_iam_policy_document.ingest.json
}

resource "aws_iam_role_policy" "worker" {
  name   = "${local.prefix}-worker"
  role   = aws_iam_role.worker.id
  policy = data.aws_iam_policy_document.worker.json
}
