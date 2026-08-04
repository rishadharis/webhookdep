"""Application configuration loaded from environment variables."""

from functools import lru_cache
from pathlib import Path

from pydantic import Field
from pydantic_settings import BaseSettings, SettingsConfigDict


class Settings(BaseSettings):
    model_config = SettingsConfigDict(
        env_file=".env",
        env_file_encoding="utf-8",
        extra="ignore",
    )

    verify_token: str = Field(
        ...,
        description="Meta-style hub.verify_token for webhook subscription handshake",
        min_length=8,
    )
    host: str = "0.0.0.0"
    port: int = 8080
    log_level: str = "INFO"
    webhook_log_dir: Path = Path("/app/logs")
    webhook_log_file: str = "webhook_payloads.jsonl"
    app_log_file: str = "app.log"

    @property
    def webhook_payload_path(self) -> Path:
        return self.webhook_log_dir / self.webhook_log_file

    @property
    def app_log_path(self) -> Path:
        return self.webhook_log_dir / self.app_log_file


@lru_cache
def get_settings() -> Settings:
    return Settings()
