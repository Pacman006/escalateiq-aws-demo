"""Process SQS records with a DynamoDB checkpoint before each billable Converse call."""

import json
import logging
import os
import time
from concurrent.futures import ThreadPoolExecutor
from decimal import Decimal
from functools import cache

import boto3
from botocore.config import Config
from botocore.exceptions import BotoCoreError, ClientError

from common.logging_utils import event, logger, parse_ticket
from worker.prompts import SYSTEM_PROMPT, TRIAGE_SCHEMA

LOG = logger(__name__)
CONDITIONAL_FAILURE = "ConditionalCheckFailedException"
ERGO_MODEL_IDS = {"amazon.ergo-1.0", "us.amazon.ergo-1.0", "global.amazon.ergo-1.0"}


class UnresolvedCheckpoint(ValueError):
    """A redelivery encountered an unresolved inference attempt."""


@cache
def clients():
    # Low-level clients may be shared by the record threads. Never retry an ambiguous
    # model invocation inside botocore, where the worker cannot see the first attempt.
    io = Config(
        connect_timeout=1, read_timeout=2, retries={"total_max_attempts": 2, "mode": "standard"}
    )
    model = Config(connect_timeout=2, read_timeout=20, retries={"total_max_attempts": 1})
    session = boto3.session.Session()
    return (
        session.resource("dynamodb", config=io).meta.client,
        session.client("bedrock-runtime", config=model),
        session.client("sns", config=io),
    )


def infer(bedrock, ticket):
    started = time.monotonic()
    model_id = os.environ["BEDROCK_MODEL_ID"]
    inference_config = {"maxTokens": 384}
    if model_id not in ERGO_MODEL_IDS:
        inference_config["temperature"] = 0

    result = bedrock.converse(
        modelId=model_id,
        system=[{"text": SYSTEM_PROMPT}],
        messages=[
            {
                "role": "user",
                "content": [
                    {
                        "text": json.dumps(
                            {
                                "customer_tier": ticket["customer_tier"],
                                "description": ticket["description"],
                            },
                            ensure_ascii=False,
                        )
                    }
                ],
            }
        ],
        inferenceConfig=inference_config,
        guardrailConfig={
            "guardrailIdentifier": os.environ["GUARDRAIL_ID"],
            "guardrailVersion": os.environ["GUARDRAIL_VERSION"],
            "trace": "disabled",
        },
        outputConfig={
            "textFormat": {
                "type": "json_schema",
                "structure": {
                    "jsonSchema": {"name": "ticket_triage", "schema": json.dumps(TRIAGE_SCHEMA)}
                },
            }
        },
    )
    usage = result.get("usage", {})
    event(
        LOG,
        logging.INFO,
        "bedrock_inference",
        ticket_id=ticket["ticket_id"],
        latency_ms=round((time.monotonic() - started) * 1000),
        input_tokens=usage.get("inputTokens"),
        output_tokens=usage.get("outputTokens"),
    )
    # Masked JSON can arrive with the same stop reason as a plain-text guardrail block.
    # Accept a complete triage object through the same schema checks in either case.
    if result["stopReason"] not in {"end_turn", "guardrail_intervened"}:
        raise ValueError("triage did not complete")
    content = result["output"]["message"]["content"]
    triage = json.loads(
        "".join(block["text"] for block in content if "text" in block), parse_float=Decimal
    )
    fields = TRIAGE_SCHEMA["properties"]
    if not isinstance(triage, dict) or triage.keys() != fields.keys():
        raise ValueError("invalid triage fields")
    for field, schema in fields.items():
        value = triage[field]
        if schema["type"] == "string" and (not isinstance(value, str) or not value.strip()):
            raise ValueError("invalid triage text")
    if triage["severity"] not in fields["severity"]["enum"]:
        raise ValueError("invalid triage severity")
    score = triage["confidence"]
    if type(score) not in (Decimal, int) or not 0 <= score <= 1:
        raise ValueError("invalid triage confidence")
    return triage


def acquire(ddb, table, key, message_id):
    try:
        ddb.put_item(
            TableName=table,
            Item={
                **key,
                "status": "PROCESSING",
                "message_id": message_id,
                "lock_until": int(time.time()) + 30,
            },
            ConditionExpression="attribute_not_exists(ticket_id)",
        )
    except ClientError as exc:
        if exc.response["Error"]["Code"] != CONDITIONAL_FAILURE:
            raise
        # A separate strongly consistent read makes state interpretation explicit.
        return False, ddb.get_item(TableName=table, Key=key, ConsistentRead=True).get("Item", {})
    return True, {}


def checkpoint(ddb, table, key, owner, triage):
    alert = "PENDING" if triage["severity"] == "P1" else "NONE"
    ddb.update_item(
        TableName=table,
        Key=key,
        ConditionExpression="#status = :processing AND message_id = :owner",
        UpdateExpression="SET #status = :triaged, triage = :triage, alert_status = :alert "
        "REMOVE lock_until",
        ExpressionAttributeNames={"#status": "status"},
        ExpressionAttributeValues={
            **owner,
            ":triaged": "TRIAGED",
            ":triage": triage,
            ":alert": alert,
        },
    )
    return alert


def publish(ddb, sns, table, key):
    # Send only the opaque ID and severity. Standard SNS is at-least-once.
    sns.publish(
        TopicArn=os.environ["SNS_TOPIC_ARN"],
        Subject="EscalateIQ P1 ticket",
        Message=json.dumps({"ticket_id": key["ticket_id"], "severity": "P1"}),
    )
    ddb.update_item(
        TableName=table,
        Key=key,
        ConditionExpression="#status = :triaged",
        UpdateExpression="SET alert_status = :sent",
        ExpressionAttributeNames={"#status": "status"},
        ExpressionAttributeValues={":triaged": "TRIAGED", ":sent": "SENT"},
    )
    event(LOG, logging.INFO, "p1_escalated", ticket_id=key["ticket_id"])


def process(ticket, message_id, ddb, bedrock, sns):
    table = os.environ["TABLE_NAME"]
    ticket_id = ticket["ticket_id"]
    key = {"ticket_id": ticket_id}
    acquired, existing = acquire(ddb, table, key, message_id)
    if not acquired:
        status = existing.get("status")
        if status == "TRIAGED":
            if existing.get("alert_status") == "PENDING":
                publish(ddb, sns, table, key)
            event(LOG, logging.INFO, "duplicate_ticket", ticket_id=ticket_id)
            return
        if (
            status == "PROCESSING"
            and existing.get("message_id") != message_id
            and existing.get("lock_until", 0) > time.time()
        ):
            event(LOG, logging.INFO, "duplicate_ticket", ticket_id=ticket_id)
            return
        # A prior inference may have completed. Preserve the lock for DLQ investigation.
        raise UnresolvedCheckpoint("ticket checkpoint unresolved")

    owner = {":processing": "PROCESSING", ":owner": message_id}
    try:
        triage = infer(bedrock, ticket)
    except ClientError as exc:
        if exc.response["Error"]["Code"] == "ThrottlingException":
            ddb.delete_item(
                TableName=table,
                Key=key,
                ConditionExpression="#status = :processing AND message_id = :owner",
                ExpressionAttributeNames={"#status": "status"},
                ExpressionAttributeValues=owner,
            )
        raise

    if checkpoint(ddb, table, key, owner, triage) == "PENDING":
        publish(ddb, sns, table, key)
    event(LOG, logging.INFO, "ticket_triaged", ticket_id=ticket_id, severity=triage["severity"])


def process_record(record, services):
    message_id = record["messageId"]
    try:
        ticket = parse_ticket(record["body"])
    except (KeyError, ValueError, TypeError, RecursionError):
        event(LOG, logging.WARNING, "invalid_queue_message", message_id=message_id)
        return {"itemIdentifier": message_id}

    try:
        process(ticket, message_id, *services)
    except (ClientError, BotoCoreError, ValueError, TypeError, KeyError) as exc:
        error = (
            exc.response["Error"]["Code"] if isinstance(exc, ClientError) else type(exc).__name__
        )
        event(
            LOG,
            logging.ERROR,
            "ticket_failed",
            message_id=message_id,
            ticket_id=ticket["ticket_id"],
            error=error,
        )
        return {"itemIdentifier": message_id}
    return None


def handler(event_data, _context):
    records = event_data["Records"]
    if not records:
        return {"batchItemFailures": []}
    services = clients()
    with ThreadPoolExecutor(max_workers=min(len(records), 10)) as executor:
        results = executor.map(lambda record: process_record(record, services), records)
        return {"batchItemFailures": [result for result in results if result]}
