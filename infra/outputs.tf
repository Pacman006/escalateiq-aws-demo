output "api_endpoint" {
  description = "Full POST /tickets URL (requires a SigV4-signed request)."
  value       = "${aws_apigatewayv2_api.tickets.api_endpoint}/tickets"
}

output "sqs_queue_url" {
  value = aws_sqs_queue.tickets.url
}

output "dlq_url" {
  value = aws_sqs_queue.dlq.url
}

output "dynamodb_table_name" {
  value = aws_dynamodb_table.triage.name
}

output "sns_topic_arn" {
  value = aws_sns_topic.alerts.arn
}

output "ingest_lambda_name" {
  value = aws_lambda_function.ingest.function_name
}

output "worker_lambda_name" {
  value = aws_lambda_function.worker.function_name
}
