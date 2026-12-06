"""Offline configuration shared by handler tests."""

import pytest


@pytest.fixture(autouse=True)
def configure_environment(monkeypatch):
    for name, value in {
        "AWS_EC2_METADATA_DISABLED": "true",
        "AWS_DEFAULT_REGION": "us-east-1",
        "QUEUE_URL": "https://example.invalid/escalateiq-tickets-queue",
        "TABLE_NAME": "escalateiq-triage-records",
        "SNS_TOPIC_ARN": "escalateiq-p1-alerts",
        "BEDROCK_MODEL_ID": "us.anthropic.claude-haiku-4-5-20251001-v1:0",
        "GUARDRAIL_ID": "testguard",
        "GUARDRAIL_VERSION": "1",
        "LOG_LEVEL": "INFO",
    }.items():
        monkeypatch.setenv(name, value)
