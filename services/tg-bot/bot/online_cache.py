import asyncio
import logging
from dataclasses import dataclass, field

from aiogram import Bot

from bot.config import Settings
from bot.panel_client import PanelClient, PanelError

log = logging.getLogger(__name__)

POLL_INTERVAL_SEC = 60


@dataclass
class OnlineCache:
    """Кэш числа клиентов онлайн; обновляется фоновой задачей раз в минуту."""

    count: int | None = None
    traffic_available: bool = False
    _alert_active: bool = field(default=False, repr=False)

    def snapshot(self) -> tuple[int | None, bool]:
        if not self.traffic_available:
            return None, False
        return self.count, True

    async def refresh(self, panel: PanelClient) -> None:
        try:
            count, available = await panel.count_online_clients()
        except PanelError as exc:
            log.warning("online poll failed: %s", exc)
            return
        self.traffic_available = available
        if available:
            self.count = count
        else:
            self.count = None

    async def poll_once(
        self,
        panel: PanelClient,
        bot: Bot,
        settings: Settings,
    ) -> None:
        await self.refresh(panel)
        await self._maybe_alert(bot, settings)

    async def run_poll_loop(
        self,
        panel: PanelClient,
        bot: Bot,
        settings: Settings,
    ) -> None:
        while True:
            await asyncio.sleep(POLL_INTERVAL_SEC)
            await self.poll_once(panel, bot, settings)

    async def _maybe_alert(self, bot: Bot, settings: Settings) -> None:
        threshold = settings.online_alert_min
        if threshold is None or not settings.allowed_user_ids:
            return
        if not self.traffic_available or self.count is None:
            return

        below = self.count < threshold
        if below and not self._alert_active:
            text = (
                "⚠️ Подключённых клиентов онлайн слишком мало: "
                f"<b>{self.count}</b> (порог {threshold}).\n"
                "Возможны проблемы у пользователей с подключением к VPN."
            )
            for user_id in settings.allowed_user_ids:
                try:
                    await bot.send_message(user_id, text)
                except Exception as exc:
                    log.warning("online alert to %s failed: %s", user_id, exc)
            self._alert_active = True
        elif not below:
            self._alert_active = False
