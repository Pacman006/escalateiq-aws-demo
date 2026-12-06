# EscalateIQ

AWS serverless customer-support triage with an asynchronous ticket API, schema-constrained AI classification, and on-call escalation. This portfolio case study uses a fictional SaaS customer and synthetic incident data.

[Watch the two demo videos](#6-demonstration-storyboard)

## 1. Customer problem and requirements

Release-day traffic can bury a checkout outage under routine billing questions. A ticket API that waits for an AI model also makes the caller absorb the model's latency and throttling. EscalateIQ acknowledges durable queue acceptance, then classifies tickets and alerts the on-call engineer when production impact warrants P1.

| Requirement | Acceptance criteria |
| --- | --- |
| Ingestion | Signed HTTPS **POST /tickets** returns **202** with **{"ticket_id":"<id>","status":"QUEUED"}** after SQS accepts the ticket. Invalid payloads return **400**. |
| Performance | Target p95 below **300 ms** for ingestion in a warm, same-Region drill. This is a design target. |
| Reliability | Healthy messages in a batch complete independently. The DLQ receives messages that exhaust three deliveries. Reusing a ticket ID reuses its checkpoint. |
| Security | Keyless CI through GitHub OIDC, SigV4 at the API, resource-scoped Lambda roles, encryption at rest, and versioned Guardrails for common PII. |
| Cost | Near-idle workload with bounded concurrency and output tokens. The default monthly account budget is **$5**, with 80% actual and 100% forecast alerts. |

## 2. Architecture and shared contract

~~~mermaid
flowchart LR
    C[Signed HTTPS client] -->|POST /tickets| API[API Gateway HTTP API]
    API --> I[escalateiq-ingest-fn]
    I --> Q[escalateiq-tickets-queue]
    Q --> W[escalateiq-triage-worker-fn]
    Q -->|After three deliveries| DLQ[escalateiq-tickets-dlq]
    W -->|Conditional claim and triage checkpoint| D[escalateiq-triage-records]
    W -->|Converse with Guardrails and JSON Schema| B[Amazon Bedrock]
    W -->|P1| S[escalateiq-p1-alerts]
    DLQ --> A[escalateiq-dlq-not-empty]
    A --> S
    F[escalateiq-monthly-budget] --> S
    S --> E[Optional email subscription]
~~~

The Standard queue uses a **180-second** visibility timeout for the **30-second** worker. Its event mapping requests batches of **10** and **ReportBatchItemFailures**, with concurrency capped at two invocations. DynamoDB uses **PAY_PER_REQUEST**, string partition key **ticket_id**, server-side encryption, and point-in-time recovery. Lambda and API access logs retain 14 days. All services use AWS-managed endpoints without a VPC or NAT gateway.

| Entry point | Environment variables |
| --- | --- |
| **src/ingest/handler.py** | **QUEUE_URL**, **LOG_LEVEL** |
| **src/worker/handler.py** | **TABLE_NAME**, **SNS_TOPIC_ARN**, **BEDROCK_MODEL_ID**, **GUARDRAIL_ID**, **GUARDRAIL_VERSION**, **LOG_LEVEL** |

Terraform exports **api_endpoint**, **sqs_queue_url**, **dlq_url**, **dynamodb_table_name**, **sns_topic_arn**, **ingest_lambda_name**, and **worker_lambda_name**. The API endpoint output includes **/tickets**.

## 3. Design decisions, security, and cost

- The caller supplies an opaque **ticket_id** of 1–128 letters, digits, underscores or hyphens, a **customer_tier** of **enterprise**, **pro**, or **standard**, and a nonblank **description** of at most 4,000 characters. Keep IDs free of personal data and reuse an ID for retries of the same ticket. The ingest role can send only to the main queue. If the queue call fails, the API returns **503** so the caller can retry.
- The worker writes **PROCESSING** with **attribute_not_exists(ticket_id)** before Converse. It releases the owned checkpoint after explicit Bedrock throttling. A timeout, ambiguous provider error, or failure to save the result leaves the checkpoint for investigation. A repeat delivery can reach the DLQ without initiating another paid model call.
- The default model is the US Claude Haiku 4.5 inference profile. Converse enforces a JSON Schema containing **severity** (**P1**, **P2**, **P3**), **category**, **root_cause_hypothesis**, **recommended_action**, and **confidence**. The versioned guardrail masks common PII. Raw descriptions remain in SQS during processing and can reach the DLQ. DynamoDB receives triage fields and operational metadata. The SNS ticket alert contains only an opaque ticket ID and its severity.
- The worker persists **TRIAGED** before sending a P1 alert. SQS can retry an outstanding SNS notification without re-running inference. Standard SNS offers at-least-once delivery, so alert consumers should deduplicate by **ticket_id**.
- The budget observes account-wide spend and sends both thresholds through the alerts topic. The budget does not stop spending. Estimated fixed costs in US East are about **$1.10/month** before applicable discounts for one customer-managed KMS key and one standard CloudWatch alarm. For 500 tickets at an assumed 300 input and 100 output tokens each, estimated model cost is **$0.44** at $1.10/$5.50 per million input/output tokens. Add Guardrails, logs, KMS requests, API, SQS, Lambda, DynamoDB with PITR, SNS, and S3 state usage. These are estimates. [Claude Bedrock rates](https://assets.claude.com/a04aca860a54b7323e33f449706e9b43680e1346.pdf#page=9) · [Bedrock Guardrails pricing](https://aws.amazon.com/bedrock/pricing/) · [CloudWatch pricing](https://aws.amazon.com/cloudwatch/pricing/) · [KMS pricing](https://aws.amazon.com/kms/pricing/)

## 4. Implementation and reproducibility

**Local setup.** Use Ubuntu 24.04 or WSL2, Python 3.12 with **python3.12-venv**, [AWS CLI v2](https://docs.aws.amazon.com/cli/latest/userguide/getting-started-install.html), and [Terraform 1.11 or newer](https://developer.hashicorp.com/terraform/install). [ShellCheck](https://www.shellcheck.net/) and [Trivy](https://trivy.dev/latest/getting-started/installation/) run the remaining static checks. Package creation needs access to the pinned PyPI wheels, and Terraform initialization needs access to the locked provider.

~~~bash
bash scripts/setup.sh
.venv/bin/ruff check .
.venv/bin/ruff format --check .
.venv/bin/python -m pytest -q
shellcheck scripts/*.sh
for script in scripts/*.sh; do bash -n "$script"; done
bash scripts/package.sh
terraform -chdir=infra fmt -check -recursive
terraform -chdir=infra init -backend=false -input=false -lockfile=readonly
terraform -chdir=infra validate
trivy config --severity HIGH,CRITICAL --exit-code 1 infra
~~~

**Live deployment.** Use AWS credentials for your intended account and an existing S3 bucket with versioning, encryption, and public access blocked. The documented CI role assumes SSE-S3 for that bucket. If you use SSE-KMS, grant the role access to the backend key separately. Terraform uses native S3 **.tflock** locking. Check Claude model access in the source Region and submit Anthropic first-time use details if your account requires them. A different model needs Converse structured outputs and Guardrails support. For a cross-Region profile, set the exact destination Regions and allow them in the account's SCPs. For an in-Region model, set **model_destination_regions = []**. [Model card and destination Regions](https://docs.aws.amazon.com/bedrock/latest/userguide/model-card-anthropic-claude-haiku-4-5.html) · [Model access](https://docs.aws.amazon.com/bedrock/latest/userguide/model-access.html)

~~~bash
cp infra/terraform.tfvars.example infra/terraform.tfvars
# Edit optional settings and supply your own existing state bucket.
export TF_STATE_BUCKET='<existing-private-state-bucket>'
# Optional, if your backend bucket is in a different Region.
# export TF_STATE_REGION='<backend-region>'
bash scripts/deploy.sh             # Creates a saved plan.
bash scripts/deploy.sh --apply     # Plans again and applies that saved plan.
bash scripts/drill_and_test.sh --smoke
~~~

Amazon Ergo 1.0 is another supported model. For a deployment sourced from **us-east-1**, set **model_id = "us.amazon.ergo-1.0"** and **model_destination_regions = ["us-east-2"]**. [Amazon Ergo model card](https://docs.aws.amazon.com/bedrock/latest/userguide/model-card-amazon-ergo-1-0.html)

When you populate **alert_email**, confirm the SNS subscription from the inbox. To operate a non-default Region set **AWS_REGION** for Terraform, signing and drill commands, and keep **aws_region** in any local tfvars consistent. Likewise, keep any tfvars values for the state bucket and key consistent with backend environment variables. Use a principal with **execute-api:Invoke** on the **$default/POST/tickets** route for signed API calls. To avoid exposing state, keep saved plans, tfvars and backend coordinates local and restrict access to the state bucket.

**CI/CD.** Pull requests and pushes to **main** run lint, offline tests, ShellCheck, packaging, Terraform formatting and validation, and the Trivy IaC gate. For release, bootstrap once with the administrator deployment above and set **enable_github_oidc = true**. Set **create_github_oidc_provider = true** only when the account has no GitHub provider. Use the resulting **escalateiq-github-terraform** role ARN as GitHub secret **AWS_TERRAFORM_ROLE_ARN**. Set **ALERT_EMAIL** as a secret if configured, and configure **TF_STATE_BUCKET**, **TF_STATE_KEY**, **TF_STATE_REGION**, **AWS_REGION**, **CREATE_GITHUB_OIDC_PROVIDER**, **RESOURCE_PREFIX**, **MONTHLY_BUDGET_LIMIT_USD**, **BEDROCK_MODEL_ID** and **BEDROCK_MODEL_DESTINATION_REGIONS** as repository variables where values differ from workflow defaults. **TF_STATE_BUCKET** is required.

Run **EscalateIQ CI/CD** manually from **main**. The default dispatch previews a Terraform plan. An **apply** dispatch applies its own saved plan and checks the signed 202 response. The OIDC role can refresh the bootstrapped stack, lock state, update code on the two functions and call the ticket route. Use the administrator deployment for IAM, infrastructure changes, or replacements. Protect **main** because the role trusts that branch alone.

## 5. Incident drill and recovery

Run **bash scripts/drill_and_test.sh** against the deployed demo. The script warms the Bedrock schema, submits a 50-ticket burst, retries one ticket ID, and injects one malformed SQS message. It checks the exact poison payload in the DLQ, the alarm state, 50 DynamoDB checkpoints, P1 publication, and P3 non-escalation. Expect the drill to take longer than the demo recording because SQS retries wait for the visibility timeout. The [runbook](docs/runbook.md) covers operator permissions, queries, and redrive.

## 6. Demonstration storyboard

The narrated, captioned videos run the EscalateIQ handlers with synthetic tickets and mocked AWS services.

| Video | What it demonstrates |
| --- | --- |
| [Ticket triage (1:02)](docs/demo/escalateiq-ticket-triage.mp4) | HTTP 202 acceptance, P1 escalation, and replay without a second inference call. |
| [Failure recovery (1:01)](docs/demo/escalateiq-failure-recovery.mp4) | Partial batch failures, a successful throttle retry, and simulated dead-letter queue routing. |

The [2:45 storyboard](docs/demo-storyboard.md) covers a future recording of the signed live ticket flow, CloudWatch alarm, and teardown.

## 7. Results and lessons learned

| Signal | Target or local evidence | Live AWS measurement |
| --- | --- | --- |
| API p95 | Design target below 300 ms. Mocked API tests verify the 202 and 400 contracts. | Pending live drill |
| Retry and escalation | Offline tests cover explicit throttling, ambiguous timeouts, duplicate tickets, failed SNS publication and P3 suppression. | Pending live drill |
| Poison isolation | Offline test returns the poison message ID while its healthy sibling proceeds. Terraform routes messages after three receives. | Pending DLQ observation and alarm |
| Recovery and cost | Redrive requires a corrected message or a remediated cause. The budget thresholds are configured in Terraform. | Pending redrive timing and billing data |

Separate live Bedrock probes with Amazon Ergo returned the expected P1 and P3 classifications. The trial project's organization policy blocked infrastructure provisioning, so the API smoke test and deployed incident drill are pending. [AWS project policies](https://docs.aws.amazon.com/accounts/latest/reference/scps-and-rcps-for-projects.html)

The queue moves model latency off the HTTP critical path. The durable checkpoint trades automatic replay of ambiguous calls for protection against duplicate inference charges. The DLQ exposes those unresolved cases to operations. During teardown, run **bash scripts/teardown.sh --destroy** with the same backend and administrator identity. Terraform removes the workload and schedules its KMS key for deletion. The separately managed state bucket and historical state versions remain subject to their lifecycle rules.
