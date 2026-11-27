"""Создание и отправка зашифрованного бэкапа /etc/amnezia через Telegram.

Шифрование: AES-256 (pyzipper). Пароль задаётся через BACKUP_PASSWORD в .env (обязательно).
Архив открывается в 7-Zip / WinRAR вводом пароля — специального ПО не нужно,
либо восстанавливается на новом VPS командой `kaskad vpn restore <archive.zip>`.
"""

import asyncio
import io
import logging
from datetime import datetime, timezone
from pathlib import Path

import pyzipper
from aiogram import Bot
from aiogram.types import BufferedInputFile

from bot.config import Settings

log = logging.getLogger(__name__)

# Путь внутри контейнера бота, куда примонтирован том панели
AMNEZIA_DATA_PATH = Path("/amnezia-data")


def _make_zip(password: str) -> bytes:
    """Пакует содержимое AMNEZIA_DATA_PATH в AES-256 zip-архив в памяти."""
    if not AMNEZIA_DATA_PATH.exists():
        raise FileNotFoundError(
            f"Том панели не найден: {AMNEZIA_DATA_PATH}\n"
            "Проверьте подключение тома amneziawg-ui_data в kaskad bot configure."
        )

    buf = io.BytesIO()
    added = 0

    with pyzipper.AESZipFile(
        buf,
        mode="w",
        compression=pyzipper.ZIP_DEFLATED,
        encryption=pyzipper.WZ_AES,
    ) as zf:
        zf.setpassword(password.encode())
        for path in sorted(AMNEZIA_DATA_PATH.rglob("*")):
            if path.is_file():
                zf.write(path, path.relative_to(AMNEZIA_DATA_PATH))
                added += 1

    if added == 0:
        raise RuntimeError("Том примонтирован, но пуст — панель ещё не запускалась?")

    return buf.getvalue()


async def send_backup(bot: Bot, settings: Settings, *, trigger: str = "manual") -> None:
    """Создаёт AES-256 zip-бэкап и рассылает всем администраторам."""
    if not settings.allowed_user_ids:
        log.warning("backup: allowed_user_ids пуст, некому отправлять")
        return

    ts = datetime.now(timezone.utc).strftime("%Y-%m-%dT%H-%M")
    filename = f"amnezia-backup-{ts}.zip"

    log.info("backup: creating encrypted archive (trigger=%s)", trigger)
    try:
        data = await asyncio.to_thread(_make_zip, settings.backup_password)
    except Exception as exc:
        log.error("backup: failed to create zip: %s", exc)
        for user_id in settings.allowed_user_ids:
            try:
                await bot.send_message(user_id, f"❌ Бэкап не удался:\n<code>{exc}</code>")
            except Exception:
                pass
        return

    size_kb = len(data) / 1024
    caption = (
        f"🔒 <b>Бэкап AmneziaWG</b> · AES-256\n"
        f"Дата: {ts[:10]} {ts[11:].replace('-', ':')}\n"
        f"Размер: {size_kb:.1f} КБ\n"
        f"Триггер: {trigger}"
    )

    log.info(
        "backup: sending %s (%.1f KB) to %d admin(s)",
        filename, size_kb, len(settings.allowed_user_ids),
    )
    for user_id in settings.allowed_user_ids:
        try:
            await bot.send_document(
                user_id,
                BufferedInputFile(data, filename=filename),
                caption=caption,
            )
        except Exception as exc:
            log.error("backup: send to %s failed: %s", user_id, exc)
