"""Persist raw webhook payloads as-is to a JSON Lines log file."""

from __future__ import annotations

import logging
import threading
from datetime import datetime, timezone
from pathlib import Path

logger = logging.getLogger(__name__)

_lock = threading.Lock()


def ensure_log_dir(path: Path) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)


def append_raw_payload(
    payload_path: Path,
    raw_body: bytes,
    *,
    content_type: str | None = None,
    remote_addr: str | None = None,
    event_hint: str | None = None,
) -> None:
    """
    Append the webhook body as-is into a JSONL log file.

    Each line is a small envelope so multi-line / non-JSON bodies stay recoverable:
    {
      "received_at": "...",
      "remote_addr": "...",
      "content_type": "...",
      "event_hint": "...",
      "raw": "<original body string as received>"
    }

    The `raw` field holds the exact request body string (decoded as UTF-8 with
    replacement for invalid sequences so the file remains text-safe).
    """
    ensure_log_dir(payload_path)

    # Keep original body text; replacement only if not valid UTF-8
    raw_text = raw_body.decode("utf-8", errors="replace")

    # Build envelope without re-parsing/transforming the payload structure.
    # Use json.dumps only for the envelope so special characters in raw are escaped safely.
    import json

    record = {
        "received_at": datetime.now(timezone.utc).isoformat(),
        "remote_addr": remote_addr,
        "content_type": content_type,
        "event_hint": event_hint,
        "byte_length": len(raw_body),
        "raw": raw_text,
    }
    line = json.dumps(record, ensure_ascii=False) + "\n"

    with _lock:
        with payload_path.open("a", encoding="utf-8") as fh:
            fh.write(line)

    logger.info(
        "Stored webhook payload as-is (%d bytes) -> %s",
        len(raw_body),
        payload_path,
    )
