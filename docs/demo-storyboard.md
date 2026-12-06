# EscalateIQ demo storyboard

Record a 2:45 walkthrough with synthetic tickets. Start the live drill early enough for SQS visibility timeouts and cut the waiting time in the recording. Prepare a signed-in AWS Console, a confirmed alert inbox, and the architecture diagram. Mask email addresses and account identifiers on screen.

| Timestamp | Show | Narration |
| --- | --- | --- |
| 0:00–0:30 | Architecture and a checkout outage ticket. | Release traffic buries this outage. The API returns 202 once SQS accepts the ticket so callers can move on while the worker classifies it. |
| 0:30–1:15 | **bash scripts/drill_and_test.sh** and its 50 accepted requests. Open the P1 and P3 DynamoDB records and the received P1 message. | DynamoDB claims each ID before Bedrock. The worker stores the schema-constrained result before sending a P1 notification. A repeated ID reuses its checkpoint. |
| 1:15–2:15 | DLQ and **escalateiq-dlq-not-empty** in ALARM. Run the first Logs Insights query from the runbook. Show the error by message ID and the healthy records in the same test. | The malformed message fails independently. SQS retries it until redrive. The healthy tickets can finish during those retries. |
| 2:15–2:45 | The **escalateiq-monthly-budget** thresholds and the confirmed destroy plan. Cut to completed teardown. | The $5 budget sends cost alerts. Terraform removes the workload, and the external S3 backend retains state history. |

Use values recorded in the terminal and AWS Console for the final on-screen measurements.
