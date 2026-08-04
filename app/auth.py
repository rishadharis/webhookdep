"""Bearer token authentication for Mahadata Static Bearer webhooks.

Mahadata (bearer_static) sends:
    Authorization: Bearer <token>
on every webhook delivery. See:
https://kbx.mahadata.io/id/developer/portal-webhooks/
"""

from __future__ import annotations

import logging
import secrets

from fastapi import HTTPException, Request, status

from app.config import Settings

logger = logging.getLogger(__name__)


def extract_bearer_token(authorization: str | None) -> str | None:
    """Parse `Authorization: Bearer <token>` and return the token, or None."""
    if not authorization:
        return None
    parts = authorization.split(None, 1)
    if len(parts) != 2:
        return None
    scheme, token = parts
    if scheme.lower() != "bearer" or not token.strip():
        return None
    return token.strip()


def verify_bearer_token(request: Request, settings: Settings) -> None:
    """Raise 401 if the request does not carry a valid Bearer token."""
    token = extract_bearer_token(request.headers.get("Authorization"))
    if token is None:
        logger.warning(
            "Rejected webhook: missing or malformed Authorization header from %s",
            request.client.host if request.client else "unknown",
        )
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Missing or invalid Authorization header. Expected: Bearer <token>",
            headers={"WWW-Authenticate": "Bearer"},
        )

    # Constant-time compare (bytes) to reduce timing side-channels.
    # Encode first so unequal lengths never raise ValueError.
    expected = settings.bearer_token.encode("utf-8")
    provided = token.encode("utf-8")
    if len(provided) != len(expected) or not secrets.compare_digest(provided, expected):
        logger.warning(
            "Rejected webhook: invalid Bearer token from %s",
            request.client.host if request.client else "unknown",
        )
        raise HTTPException(
            status_code=status.HTTP_401_UNAUTHORIZED,
            detail="Invalid Bearer token",
            headers={"WWW-Authenticate": "Bearer"},
        )
