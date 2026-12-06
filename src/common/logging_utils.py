"""Emit structured events without attaching request bodies or exception messages."""

import json
import logging
import os
import re
from datetime import UTC, datetime

_TICKET_ID = re.compile(r"[A-Za-z0-9_-]{1,128}")
_TIERS = frozenset({"enterprise", "pro", "standard"})


def logger(name):
    """Use a dedicated handler so Lambda's root formatter cannot prefix our JSON."""
    log = logging.getLogger(name)
    log.setLevel(os.getenv("LOG_LEVEL", "INFO").upper())
    if not log.handlers:
        handler = logging.StreamHandler()
        handler.setFormatter(logging.Formatter("%(message)s"))
        log.addHandler(handler)
    log.propagate = False
    return log


def event(log, level, name, **fields):
    log.log(
        level,
        json.dumps(
            {
                "timestamp": datetime.now(UTC).isoformat(),
                "level": logging.getLevelName(level),
                "event": name,
                **fields,
            }
        ),
    )


def reject_non_json_constant(value):
    raise ValueError(f"invalid JSON constant {value}")


def parse_ticket(body):
    """Validate and project both API payloads and queue messages."""
    data = json.loads(body, parse_constant=reject_non_json_constant)
    if not isinstance(data, dict):
        raise ValueError("expected a ticket object")
    ticket_id = data.get("ticket_id")
    tier = data.get("customer_tier")
    description = data.get("description")
    if not isinstance(ticket_id, str) or not _TICKET_ID.fullmatch(ticket_id):
        raise ValueError("invalid ticket_id")
    if not isinstance(tier, str) or tier not in _TIERS:
        raise ValueError("invalid customer_tier")
    if not isinstance(description, str) or not description.strip() or len(description) > 4000:
        raise ValueError("invalid description")
    # Reject escaped lone surrogates before they reach AWS SDK request serialization.
    description.encode("utf-8")
    return {"ticket_id": ticket_id, "customer_tier": tier, "description": description.strip()}
