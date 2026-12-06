import base64
import json
import os
from unittest.mock import patch

import pytest
from botocore.exceptions import ClientError

from ingest.handler import handler

TICKET = {"ticket_id": "T-123", "customer_tier": "enterprise", "description": "Checkout failed"}


@pytest.mark.parametrize("encoded", [False, True])
def test_valid_ticket_returns_202(encoded):
    body = json.dumps({**TICKET, "unneeded": "discard me"})
    if encoded:
        body = base64.b64encode(body.encode()).decode()
    with patch("ingest.handler.sqs_client") as client:
        result = handler({"body": body, "isBase64Encoded": encoded}, None)
    assert result["statusCode"] == 202
    assert json.loads(result["body"]) == {"ticket_id": "T-123", "status": "QUEUED"}
    client.return_value.send_message.assert_called_once()
    kwargs = client.return_value.send_message.call_args.kwargs
    assert kwargs["QueueUrl"] == os.environ["QUEUE_URL"]
    assert json.loads(kwargs["MessageBody"]) == TICKET


@pytest.mark.parametrize(
    "body",
    [
        "{",
        "[]",
        "null",
        None,
        "{}",
        json.dumps({"description": "only one field"}),
        json.dumps({**TICKET, "customer_tier": "free"}),
        json.dumps({**TICKET, "customer_tier": []}),
        json.dumps({**TICKET, "description": "  "}),
        json.dumps({**TICKET, "ticket_id": "contains spaces"}),
        json.dumps({**TICKET, "description": chr(0xD800)}),
        json.dumps({**TICKET, "extra": float("nan")}),
    ],
)
def test_invalid_ticket_returns_400_without_enqueue(body):
    with patch("ingest.handler.sqs_client") as client:
        assert handler({"body": body}, None)["statusCode"] == 400
        client.assert_not_called()


def test_enqueue_failure_returns_503():
    with patch("ingest.handler.sqs_client") as client:
        client.return_value.send_message.side_effect = ClientError(
            {"Error": {"Code": "ServiceUnavailable"}}, "SendMessage"
        )
        assert handler({"body": json.dumps(TICKET)}, None)["statusCode"] == 503
