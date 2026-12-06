#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname -- "${BASH_SOURCE[0]}")/.."
if (( $# > 1 )) || [[ -n "${1:-}" && "$1" != --smoke ]]; then
  printf 'Usage: %s [--smoke]\n' "$0" >&2
  exit 2
fi

python="${PYTHON_BIN:-.venv/bin/python}"
export AWS_REGION="${AWS_REGION:-us-east-1}"
export PYTHONPATH="$PWD/src"
"$python" - "${1:-}" <<'PY'
import concurrent.futures
import json
import os
import subprocess
import sys
import time
import uuid
from urllib.error import HTTPError
from urllib.request import Request, urlopen

import boto3
from botocore.auth import SigV4Auth
from botocore.awsrequest import AWSRequest
from botocore.config import Config

from worker.handler import infer


def require(condition, message):
    if not condition:
        raise SystemExit(message)


def ticket(ticket_id, description):
    return {"ticket_id": ticket_id, "customer_tier": "enterprise", "description": description}


def post(payload):
    body = json.dumps(payload).encode()
    for attempt in range(7):
        signed = AWSRequest(
            method="POST", url=endpoint, data=body, headers={"Content-Type": "application/json"}
        )
        SigV4Auth(credentials, "execute-api", region).add_auth(signed)
        request = Request(endpoint, data=body, method="POST", headers=dict(signed.headers))
        started = time.monotonic()
        try:
            with urlopen(request, timeout=15) as response:
                result = json.load(response)
                expected = {"ticket_id": payload["ticket_id"], "status": "QUEUED"}
                require(response.status == 202 and result == expected, "Unexpected /tickets response")
                return (time.monotonic() - started) * 1000
        except HTTPError as error:
            if error.code not in (429, 502, 503, 504) or attempt == 6:
                raise
        time.sleep(min(0.2 * 2 ** attempt, 4))


outputs = json.loads(subprocess.check_output(["terraform", "-chdir=infra", "output", "-json"]))
endpoint, main, dlq, table, worker = (
    outputs[name]["value"] for name in (
        "api_endpoint", "sqs_queue_url", "dlq_url", "dynamodb_table_name", "worker_lambda_name"
    )
)
region = os.environ["AWS_REGION"]
session = boto3.Session(region_name=region)
source_credentials = session.get_credentials()
require(source_credentials is not None, "AWS credentials are required to invoke POST /tickets")
credentials = source_credentials.get_frozen_credentials()
run = f"drill-{uuid.uuid4().hex[:12]}"
routine = "Where can I download my invoice? Billing is working normally."
outage = "All production checkout requests return 500 in every region. All customers are blocked."

if sys.argv[1] == "--smoke":
    latency = post(ticket(f"{run}-smoke", routine))
    print(f"HTTP 202 and QUEUED verified in {latency:.0f} ms")
    sys.exit(0)

# Prepare the exact schema before the burst; a cold first use can exceed a worker invocation.
configuration = session.client("lambda").get_function_configuration(FunctionName=worker)
worker_env = configuration["Environment"]["Variables"]
for key in ("BEDROCK_MODEL_ID", "GUARDRAIL_ID", "GUARDRAIL_VERSION"):
    os.environ[key] = worker_env[key]
runtime = session.client(
    "bedrock-runtime", config=Config(connect_timeout=3, read_timeout=240,
                                     retries={"total_max_attempts": 1})
)
infer(runtime, ticket(f"{run}-warm", routine))

sqs = session.client("sqs")
ddb = session.client("dynamodb")
cloudwatch = session.client("cloudwatch")
payloads = [ticket(f"{run}-{i:02d}", outage if i == 0 else routine) for i in range(50)]
with concurrent.futures.ThreadPoolExecutor(max_workers=10) as executor:
    latencies = list(executor.map(post, payloads))
print(f"50 HTTP 202 responses. Client p95 {sorted(latencies)[47]:.0f} ms.", flush=True)
post(payloads[0])
poison_body = f"poison:{run}"
poison = sqs.send_message(QueueUrl=main, MessageBody=poison_body)["MessageId"]
print(f"Injected poison message {poison}. Waiting for triage and DLQ redrive.", flush=True)

pending = {item["ticket_id"] for item in payloads}
found_poison = False
found_alarm = False
alarm_name = dlq.rsplit("/", 1)[1].removesuffix("-tickets-dlq") + "-dlq-not-empty"
deadline = time.monotonic() + int(os.getenv("DRILL_TIMEOUT_SECONDS", "900"))

while time.monotonic() < deadline:
    for ticket_id in sorted(pending):
        item = ddb.get_item(
            TableName=table, Key={"ticket_id": {"S": ticket_id}}, ConsistentRead=True
        ).get("Item", {})
        if item.get("status") != {"S": "TRIAGED"} or item.get("alert_status") == {"S": "PENDING"}:
            continue
        severity = item["triage"]["M"]["severity"]["S"]
        if ticket_id == payloads[0]["ticket_id"]:
            require(severity == "P1" and item["alert_status"] == {"S": "SENT"},
                    "Synthetic outage did not produce a P1 SNS publication")
        elif ticket_id == payloads[1]["ticket_id"]:
            require(severity == "P3" and item["alert_status"] == {"S": "NONE"},
                    "Synthetic billing question did not produce a non-alerting P3")
        pending.remove(ticket_id)
    if not found_poison:
        messages = sqs.receive_message(
            QueueUrl=dlq, MaxNumberOfMessages=10, VisibilityTimeout=0, WaitTimeSeconds=5
        ).get("Messages", [])
        found_poison = any(message["Body"] == poison_body for message in messages)
    if found_poison and not found_alarm:
        alarms = cloudwatch.describe_alarms(AlarmNames=[alarm_name])["MetricAlarms"]
        found_alarm = any(alarm["StateValue"] == "ALARM" for alarm in alarms)
    if not pending and found_poison and found_alarm:
        print(f"50 TRIAGED. P1 and P3 verified. Poison visible in DLQ. {alarm_name} is ALARM.")
        break
    time.sleep(8)
else:
    raise SystemExit(f"Drill timed out. Pending triage: {len(pending)}. "
                     f"Poison seen: {found_poison}. Alarm seen: {found_alarm}. Run ID: {run}.")
PY
