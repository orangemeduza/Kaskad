import os
from dataclasses import dataclass

from dotenv import load_dotenv


def _as_bool(value: str) -> bool:
    return value.strip().lower() in {"1", "true", "yes", "on"}


def _required(name: str) -> str:
    value = os.environ.get(name, "").strip()
    if not value:
        raise ValueError(f"Заполните {name} в .env")
    return value


@dataclass(frozen=True)
class Settings:
    bot_token: str
    allowed_user_ids: frozenset[int]
    panel_url: str
    panel_user: str
    panel_password: str
    panel_ssl_verify: bool
    server_id: str
    allowed_ips: str
    client_endpoint: str
    online_alert_min: int | None
    backup_password: str  # обязательный — бот не стартует без него


def _optional_positive_int(name: str) -> int | None:
    raw = os.environ.get(name, "").strip()
    if not raw:
        return None
    if not raw.isdigit():
        raise ValueError(f"{name} должен быть неотрицательным целым числом или пустым")
    return int(raw)


def load_settings() -> Settings:
    load_dotenv()
    raw_ids = os.environ.get("TELEGRAM_ALLOWED_USER_ID", "").strip()
    allowed: set[int] = set()
    if raw_ids:
        for part in raw_ids.split(","):
            piece = part.strip()
            if not piece:
                continue
            if not piece.isdigit():
                raise ValueError(
                    "TELEGRAM_ALLOWED_USER_ID должен быть числом или списком чисел через запятую"
                )
            allowed.add(int(piece))

    panel_url = _required("PANEL_URL").rstrip("/")
    return Settings(
        bot_token=_required("TELEGRAM_BOT_TOKEN"),
        allowed_user_ids=frozenset(allowed),
        panel_url=panel_url,
        panel_user=_required("PANEL_USER"),
        panel_password=_required("PANEL_PASSWORD"),
        panel_ssl_verify=_as_bool(os.environ.get("PANEL_SSL_VERIFY", "true")),
        server_id=_required("SERVER_ID"),
        allowed_ips=os.environ.get("ALLOWED_IPS", "0.0.0.0/0, ::/0").strip()
        or "0.0.0.0/0, ::/0",
        client_endpoint=os.environ.get("CLIENT_ENDPOINT", "").strip(),
        online_alert_min=_optional_positive_int("ONLINE_ALERT_MIN"),
        backup_password=_required("BACKUP_PASSWORD"),
    )
