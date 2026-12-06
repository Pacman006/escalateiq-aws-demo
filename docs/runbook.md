# EscalateIQ operations runbook

## Check the deployed stack

Run the scripts in an authenticated Bash session from the repository root. Use the deployed Region as **AWS_REGION**. The smoke test needs **execute-api:Invoke** on the ticket route. The full drill also needs **lambda:GetFunctionConfiguration** for the worker, **bedrock:InvokeModel** on the model/profile, **bedrock:ApplyGuardrail**, **sqs:SendMessage** on the main queue, **sqs:ReceiveMessage** on the DLQ, **dynamodb:GetItem** on the triage table, and **cloudwatch:DescribeAlarms**. Use synthetic data in the demo account.

~~~bash
bash scripts/drill_and_test.sh --smoke
bash scripts/drill_and_test.sh
~~~

The full drill warms the current Converse schema once using the versioned guardrail. It prints the client p95 from successful HTTP attempts, and waits up to 900 seconds by default for the 50 records, the exact injected payload, and the DLQ alarm. The source queue visibility timeout is 180 seconds, so redrive after three receives can take about nine minutes plus poll and alarm delays. Set **DRILL_TIMEOUT_SECONDS** for a longer observation window. The drill leaves the poison message available for inspection.

## Investigate the DLQ alarm

**escalateiq-dlq-not-empty** evaluates the maximum visible message count over one 60-second period. From CloudWatch Logs Insights, select **/aws/lambda/escalateiq-triage-worker-fn** and start with the last 15 minutes.

~~~text
fields @timestamp, event, ticket_id, message_id, error
| filter event in ["ticket_failed", "invalid_queue_message"]
| sort @timestamp desc
| limit 50
~~~

For a ticket audit, select the ingest and worker log groups together. Substitute the ID printed by the operator's request.

~~~text
fields @timestamp, @log, event, ticket_id, message_id, severity, error
| filter ticket_id = "TICKET-ID"
| sort @timestamp asc
~~~

For the model latency and token totals, select the worker log group.

~~~text
filter event = "bedrock_inference"
| stats count(*) as calls, pct(latency_ms, 95) as p95_ms,
        sum(input_tokens) as input_tokens, sum(output_tokens) as output_tokens
  by bin(5m)
~~~

To inspect queue depth and receive only message metadata, use the commands below. The receive call changes receive counters although the visibility timeout is set to zero. Inspect bodies only when required, in a restricted session.

~~~bash
DLQ_URL=$(terraform -chdir=infra output -raw dlq_url)
aws sqs get-queue-attributes --queue-url "$DLQ_URL" \
  --attribute-names QueueArn ApproximateNumberOfMessages ApproximateNumberOfMessagesNotVisible
aws sqs receive-message --queue-url "$DLQ_URL" --max-number-of-messages 5 \
  --visibility-timeout 0 --message-system-attribute-names ApproximateReceiveCount \
  --query 'Messages[].{MessageId:MessageId,ReceiveCount:Attributes.ApproximateReceiveCount}'
~~~

## Recover and confirm

- **ThrottlingException.** Check Bedrock quotas and destination Region access. An explicit throttle releases the ticket claim. After remediation, redrive at a measured rate. If a record says **TRIAGED / PENDING**, redrive can retry alert delivery independently of inference.
- **UnresolvedCheckpoint.** Inspect the DynamoDB record and the model logs first. An interrupted request may have completed and incurred charges. Preserve the record while reconciling the outcome. When the operator can establish no inference happened, clear the specific stale **PROCESSING** item with a condition on its status and original message ID before redriving. If the outcome cannot be determined, reconcile manually or approve a new inference as a separate, potentially billable action.
- **invalid_queue_message.** A raw poison message never becomes a ticket. For the synthetic drill, inspect and delete only the identified poison message using its current receipt handle. For genuine input, submit a corrected payload and confirm acceptance before retiring the invalid DLQ entry. A whole-queue redrive would replay malformed messages.

After confirming the DLQ contains replayable messages, start a rate-limited SQS redrive task. The operator needs **sqs:StartMessageMoveTask**, receive, delete and get-attributes permissions on the DLQ, and **sqs:SendMessage** on the destination. Get or control its status with **sqs:ListMessageMoveTasks** and **sqs:CancelMessageMoveTask** as appropriate.

~~~bash
DLQ_ARN=$(aws sqs get-queue-attributes --queue-url "$DLQ_URL" \
  --attribute-names QueueArn --query 'Attributes.QueueArn' --output text)
aws sqs start-message-move-task --source-arn "$DLQ_ARN" --max-number-of-messages-per-second 2
aws sqs list-message-move-tasks --source-arn "$DLQ_ARN" --max-results 1
~~~

Confirm the task completed, visible and in-flight DLQ counts settle at zero, and the alarm returns to **OK**. Verify each affected ticket in DynamoDB with a strongly consistent read and check that any expected P1 is marked **SENT**. Confirm delivery to the intended SNS subscription independently of the publish checkpoint.
