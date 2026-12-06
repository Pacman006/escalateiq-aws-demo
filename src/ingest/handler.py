"""Validate API Gateway HTTP API v2 input and enqueue the ticket."""

import base64
import json
import logging
import os
from functools import cache

import boto3
from botocore.config import Config
from botocore.exceptions import BotoCoreError, ClientError

from common.logging_utils import event, logger, parse_ticket

LOG = logger(__name__)


@cache
def sqs_client():
    return boto3.client(
        "sqs",
        config=Config(
            connect_timeout=1,
            read_timeout=2,
            retries={
                "mode": "standard",
                "total_max_attempts": 2,
            },
        ),
    )


def response(code, body):
    return {
        "statusCode": code,
        "headers": {"content-type": "application/json"},
        "body": json.dumps(body),
    }


def handler(request, _context):
    try:
        body = request.get("body")
        if request.get("isBase64Encoded"):
            body = base64.b64decode(body, validate=True).decode("utf-8")
        ticket = parse_ticket(body)
    except (ValueError, TypeError, RecursionError):
        event(LOG, logging.INFO, "invalid_ticket")
        return response(400, {"error": "Invalid ticket payload"})

    ticket_id = ticket["ticket_id"]
    try:
        sqs_client().send_message(QueueUrl=os.environ["QUEUE_URL"], MessageBody=json.dumps(ticket))
    except (BotoCoreError, ClientError) as exc:
        event(LOG, logging.ERROR, "enqueue_failed", ticket_id=ticket_id, error=type(exc).__name__)
        return response(503, {"error": "Queue unavailable"})

    event(LOG, logging.INFO, "ticket_queued", ticket_id=ticket_id)
    return response(202, {"ticket_id": ticket_id, "status": "QUEUED"})
