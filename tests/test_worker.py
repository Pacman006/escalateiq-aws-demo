import json
from decimal import Decimal
from unittest.mock import Mock, patch

import pytest
from botocore.exceptions import ClientError, ReadTimeoutError
from botocore.session import get_session
from botocore.validate import validate_parameters

from ingest.handler import handler as ingest
from worker.handler import handler

TICKET = {"ticket_id": "T-123", "customer_tier": "enterprise", "description": "Checkout failed"}
TRIAGE = {
    "severity": "P1",
    "category": "outage",
    "root_cause_hypothesis": "Application regression",
    "recommended_action": "Inspect checkout error rates",
    "confidence": 0.85,
}


def aws_error(code, operation):
    return ClientError({"Error": {"Code": code}}, operation)


def record(message_id="m1", **changes):
    return {"messageId": message_id, "body": json.dumps({**TICKET, **changes})}


def model_reply(**changes):
    return {
        "stopReason": "end_turn",
        "output": {"message": {"content": [{"text": json.dumps({**TRIAGE, **changes})}]}},
    }


@pytest.fixture
def services():
    ddb, bedrock, sns = Mock(), Mock(), Mock()
    bedrock.converse.return_value = model_reply()
    with patch("worker.handler.clients", return_value=(ddb, bedrock, sns)):
        yield ddb, bedrock, sns


def test_p1_checkpoints_before_model_and_notifies(services):
    ddb, bedrock, sns = services
    sequence = Mock()
    sequence.attach_mock(ddb, "ddb")
    sequence.attach_mock(bedrock, "bedrock")
    sequence.attach_mock(sns, "sns")

    assert handler({"Records": [record()]}, None) == {"batchItemFailures": []}

    assert [call[0] for call in sequence.mock_calls] == [
        "ddb.put_item",
        "bedrock.converse",
        "ddb.update_item",
        "sns.publish",
        "ddb.update_item",
    ]
    put = ddb.put_item.call_args.kwargs
    assert put["ConditionExpression"] == "attribute_not_exists(ticket_id)"
    assert put["Item"]["status"] == "PROCESSING"
    invoke = bedrock.converse.call_args.kwargs
    operation = get_session().get_service_model("bedrock-runtime").operation_model("Converse")
    validate_parameters(invoke, operation.input_shape)
    assert invoke["inferenceConfig"] == {"maxTokens": 384, "temperature": 0}
    schema = json.loads(invoke["outputConfig"]["textFormat"]["structure"]["jsonSchema"]["schema"])
    assert schema["properties"]["severity"]["enum"] == ["P1", "P2", "P3"]
    assert schema["additionalProperties"] is False
    assert invoke["guardrailConfig"]["guardrailVersion"] == "1"
    checkpoint = ddb.update_item.call_args_list[0].kwargs["ExpressionAttributeValues"]
    assert checkpoint[":triaged"] == "TRIAGED"
    assert checkpoint[":triage"]["confidence"] == Decimal("0.85")
    assert json.loads(sns.publish.call_args.kwargs["Message"]) == {
        "ticket_id": "T-123",
        "severity": "P1",
    }


def test_ergo_uses_supported_parameters(monkeypatch, services):
    _, bedrock, _ = services
    monkeypatch.setenv("BEDROCK_MODEL_ID", "us.amazon.ergo-1.0")

    assert handler({"Records": [record()]}, None) == {"batchItemFailures": []}

    invoke = bedrock.converse.call_args.kwargs
    assert invoke["modelId"] == "us.amazon.ergo-1.0"
    assert invoke["inferenceConfig"] == {"maxTokens": 384}
    assert invoke["outputConfig"]["textFormat"]["type"] == "json_schema"
    assert invoke["guardrailConfig"]["guardrailVersion"] == "1"


def test_p3_is_stored_without_notification(services):
    ddb, bedrock, sns = services
    bedrock.converse.return_value = model_reply(severity="P3")
    assert handler({"Records": [record()]}, None) == {"batchItemFailures": []}
    ddb.update_item.assert_called_once()
    sns.publish.assert_not_called()


def test_duplicate_does_not_invoke_model(services):
    ddb, bedrock, sns = services
    ddb.put_item.side_effect = aws_error("ConditionalCheckFailedException", "PutItem")
    ddb.get_item.return_value = {"Item": {"status": "TRIAGED", "alert_status": "SENT"}}
    assert handler({"Records": [record()]}, None) == {"batchItemFailures": []}
    assert ddb.get_item.call_args.kwargs["ConsistentRead"] is True
    bedrock.converse.assert_not_called()
    sns.publish.assert_not_called()


def test_throttled_record_releases_its_lock_and_retries_independently(services):
    ddb, bedrock, sns = services

    def invoke(**kwargs):
        if "Throttle me" in kwargs["messages"][0]["content"][0]["text"]:
            raise aws_error("ThrottlingException", "Converse")
        return model_reply(severity="P3")

    bedrock.converse.side_effect = invoke
    batch = {"Records": [record(description="Throttle me"), record("m2", ticket_id="T-2")]}
    assert handler(batch, None) == {"batchItemFailures": [{"itemIdentifier": "m1"}]}
    release = ddb.delete_item.call_args.kwargs
    assert release["ExpressionAttributeValues"][":owner"] == "m1"
    ddb.update_item.assert_called_once()
    sns.publish.assert_not_called()

    bedrock.converse.side_effect = None
    bedrock.converse.return_value = model_reply(severity="P3")
    assert handler({"Records": [batch["Records"][0]]}, None) == {"batchItemFailures": []}


def test_malformed_message_does_not_block_valid_sibling(services):
    ddb, bedrock, _ = services
    batch = {"Records": [{"messageId": "poison", "body": "bad-json"}, record()]}
    assert handler(batch, None) == {"batchItemFailures": [{"itemIdentifier": "poison"}]}
    ddb.put_item.assert_called_once()
    bedrock.converse.assert_called_once()


def test_model_timeout_preserves_checkpoint_and_prevents_second_invocation(services):
    ddb, bedrock, sns = services
    bedrock.converse.side_effect = ReadTimeoutError(endpoint_url="https://example.invalid")
    batch = {"Records": [record()]}
    failure = {"batchItemFailures": [{"itemIdentifier": "m1"}]}
    assert handler(batch, None) == failure
    ddb.put_item.side_effect = aws_error("ConditionalCheckFailedException", "PutItem")
    ddb.get_item.return_value = {
        "Item": {"status": "PROCESSING", "message_id": "m1", "lock_until": 1}
    }

    assert handler(batch, None) == failure
    bedrock.converse.assert_called_once()
    ddb.delete_item.assert_not_called()
    sns.publish.assert_not_called()


def test_sns_retry_uses_completed_triage(services):
    ddb, bedrock, sns = services
    sns.publish.side_effect = aws_error("InternalError", "Publish")
    batch = {"Records": [record()]}
    assert handler(batch, None) == {"batchItemFailures": [{"itemIdentifier": "m1"}]}
    ddb.put_item.side_effect = aws_error("ConditionalCheckFailedException", "PutItem")
    ddb.get_item.return_value = {"Item": {"status": "TRIAGED", "alert_status": "PENDING"}}
    sns.publish.side_effect = None

    assert handler(batch, None) == {"batchItemFailures": []}
    assert sns.publish.call_count == 2
    bedrock.converse.assert_called_once()


def test_out_of_range_confidence_never_publishes(services):
    ddb, bedrock, sns = services
    bedrock.converse.return_value = model_reply(confidence=1.5)
    assert handler({"Records": [record()]}, None) == {
        "batchItemFailures": [{"itemIdentifier": "m1"}]
    }
    ddb.update_item.assert_not_called()
    ddb.delete_item.assert_not_called()
    sns.publish.assert_not_called()


def test_guardrail_masked_json_is_stored(services):
    ddb, bedrock, sns = services
    bedrock.converse.return_value = {
        **model_reply(severity="P3", recommended_action="Contact {EMAIL}"),
        "stopReason": "guardrail_intervened",
    }
    assert handler({"Records": [record()]}, None) == {"batchItemFailures": []}
    stored = ddb.update_item.call_args.kwargs["ExpressionAttributeValues"][":triage"]
    assert stored["recommended_action"] == "Contact {EMAIL}"
    sns.publish.assert_not_called()


def test_guardrail_block_without_json_is_isolated(services):
    ddb, bedrock, sns = services
    bedrock.converse.return_value = {
        "stopReason": "guardrail_intervened",
        "output": {"message": {"content": [{"text": "Ticket content was blocked."}]}},
    }
    assert handler({"Records": [record()]}, None) == {
        "batchItemFailures": [{"itemIdentifier": "m1"}]
    }
    ddb.update_item.assert_not_called()
    sns.publish.assert_not_called()


def test_ingested_message_reaches_worker_through_shared_contract(services):
    ddb, _, sns = services
    with patch("ingest.handler.sqs_client") as sqs:
        result = ingest({"body": json.dumps(TICKET)}, None)
    assert result["statusCode"] == 202
    queued = sqs.return_value.send_message.call_args.kwargs["MessageBody"]

    result = handler({"Records": [{"messageId": "queued-message", "body": queued}]}, None)

    assert result == {"batchItemFailures": []}
    assert ddb.put_item.call_args.kwargs["Item"]["ticket_id"] == TICKET["ticket_id"]
    assert json.loads(sns.publish.call_args.kwargs["Message"])["ticket_id"] == TICKET["ticket_id"]
