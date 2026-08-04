"""
Mahadata / WhatsApp webhook receiver.

Platform docs:
  https://kbx.mahadata.io/id/developer/portal-webhooks/

Auth: Static Bearer Token (Authorization: Bearer <token>) on every delivery.
Events (standard): message.inbound, message.status.sent|delivered|read|failed
"""

from __future__ import annotations

import json
import logging
from contextlib import asynccontextmanager
from typing import Any

from fastapi import FastAPI, Request, Response, status
from fastapi.responses import JSONResponse

from app.auth import verify_bearer_token
from app.config import Settings, get_settings
from app.logging_setup import setup_logging
from app.storage import append_raw_payload, ensure_log_dir

logger = logging.getLogger(__name__)


@asynccontextmanager
async def lifespan(app: FastAPI):
    settings = get_settings()
    ensure_log_dir(settings.webhook_payload_path)
    setup_logging(settings.log_level, settings.app_log_path)
    logger.info(
        "Webhook service started | payload_log=%s | app_log=%s",
        settings.webhook_payload_path,
        settings.app_log_path,
    )
    yield
    logger.info("Webhook service shutting down")


app = FastAPI(
    title="Mahadata WhatsApp Webhook",
    description=(
        "Receives WhatsApp-related webhook events from the Mahadata platform "
        "using Static Bearer authentication, stores payloads as-is, and writes app logs."
    ),
    version="1.0.0",
    lifespan=lifespan,
)


def _event_hint_from_body(raw_body: bytes) -> str | None:
    """Best-effort event type extraction for app logs only; never alters stored raw body."""
    try:
        data: Any = json.loads(raw_body)
    except (json.JSONDecodeError, UnicodeDecodeError):
        return None

    if not isinstance(data, dict):
        return None

    for key in ("event", "event_type", "type", "name"):
        value = data.get(key)
        if isinstance(value, str) and value:
            return value

    # Meta-style WhatsApp Cloud API envelope (if platform forwards it)
    try:
        change = data["entry"][0]["changes"][0]
        field = change.get("field")
        if field:
            return str(field)
    except (KeyError, IndexError, TypeError):
        pass

    return None


@app.get("/health")
async def health() -> dict[str, str]:
    """Liveness probe for Docker / load balancers (no auth)."""
    return {"status": "ok"}


@app.get("/")
async def root() -> dict[str, str]:
    return {
        "service": "mahadata-whatsapp-webhook",
        "docs": "/docs",
        "webhook": "POST /webhook",
        "health": "GET /health",
    }


@app.post("/webhook")
async def webhook(request: Request) -> Response:
    """
    Receive Mahadata webhook deliveries.

    - Requires Authorization: Bearer <BEARER_TOKEN>
    - Stores the request body as-is into the payload log file
    - Writes structured info into the application log
    - Returns 200 quickly so the platform marks delivery as success
    """
    settings: Settings = get_settings()
    verify_bearer_token(request, settings)

    raw_body = await request.body()
    content_type = request.headers.get("content-type")
    remote = request.client.host if request.client else None
    event_hint = _event_hint_from_body(raw_body)

    logger.info(
        "Webhook received | bytes=%d | content_type=%s | remote=%s | event=%s",
        len(raw_body),
        content_type,
        remote,
        event_hint or "unknown",
    )

    if raw_body:
        # Also mirror a truncated preview into app log for ops visibility
        preview = raw_body.decode("utf-8", errors="replace")
        if len(preview) > 2000:
            preview = preview[:2000] + "…(truncated)"
        logger.info("Webhook payload preview: %s", preview)
    else:
        logger.warning("Webhook received with empty body")

    try:
        append_raw_payload(
            settings.webhook_payload_path,
            raw_body,
            content_type=content_type,
            remote_addr=remote,
            event_hint=event_hint,
        )
    except OSError as exc:
        # Still acknowledge to avoid infinite retries if disk is full —
        # but surface the failure clearly in app logs.
        logger.exception("Failed to persist webhook payload: %s", exc)
        return JSONResponse(
            status_code=status.HTTP_500_INTERNAL_SERVER_ERROR,
            content={"status": "error", "detail": "Failed to store webhook payload"},
        )

    return JSONResponse(
        status_code=status.HTTP_200_OK,
        content={"status": "ok", "received": True},
    )


# Optional alias: some platforms allow arbitrary paths; /webhooks is common
@app.post("/webhooks")
async def webhooks_alias(request: Request) -> Response:
    return await webhook(request)
