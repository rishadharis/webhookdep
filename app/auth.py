"""Meta-style webhook verification (hub.verify_token).

Used for the subscription handshake:
  GET /webhook?hub.mode=subscribe&hub.verify_token=...&hub.challenge=...

See Meta WhatsApp Cloud API webhooks and Mahadata HMAC Token Verifikasi:
https://kbx.mahadata.io/id/developer/portal-webhooks/
"""

from __future__ import annotations

import logging
import secrets

from fastapi import HTTPException, status

from app.config import Settings

logger = logging.getLogger(__name__)


def verify_hub_subscription(
    *,
    mode: str | None,
    token: str | None,
    challenge: str | None,
    settings: Settings,
) -> str:
    """
    Validate Meta/Mahadata webhook subscription request.

    On success returns the hub.challenge string (must be echoed as plain text).
    """
    if mode != "subscribe":
        logger.warning("Webhook verify rejected: hub.mode=%r (expected subscribe)", mode)
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="Invalid hub.mode; expected subscribe",
        )

    if not token or not challenge:
        logger.warning("Webhook verify rejected: missing hub.verify_token or hub.challenge")
        raise HTTPException(
            status_code=status.HTTP_400_BAD_REQUEST,
            detail="Missing hub.verify_token or hub.challenge",
        )

    expected = settings.verify_token.encode("utf-8")
    provided = token.encode("utf-8")
    if len(provided) != len(expected) or not secrets.compare_digest(provided, expected):
        logger.warning("Webhook verify rejected: hub.verify_token mismatch")
        raise HTTPException(
            status_code=status.HTTP_403_FORBIDDEN,
            detail="hub.verify_token mismatch",
        )

    logger.info("Webhook subscription verified successfully")
    return challenge
