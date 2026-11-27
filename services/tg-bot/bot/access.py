from aiogram import BaseMiddleware
from aiogram.types import CallbackQuery, Message, TelegramObject


class AllowlistMiddleware(BaseMiddleware):
    def __init__(self, allowed_user_ids: frozenset[int]):
        self._allowed = allowed_user_ids

    async def __call__(self, handler, event: TelegramObject, data: dict):
        user = data.get("event_from_user")
        if user is None and isinstance(event, (Message, CallbackQuery)):
            user = event.from_user
        if user is None:
            return None
        if not self._allowed:
            await self._deny(
                event,
                "Бот ещё не привязан к владельцу.\n"
                f"Ваш Telegram id: <code>{user.id}</code>\n"
                "Добавьте его командой: <code>kaskad bot allow "
                f"{user.id}</code> (или впишите в TELEGRAM_ALLOWED_USER_ID).",
                "Сначала укажите свой Telegram id через kaskad bot allow",
            )
            return None
        if user.id not in self._allowed:
            await self._deny(event, "Нет доступа.", "Нет доступа.")
            return None
        return await handler(event, data)

    async def _deny(self, event: TelegramObject, message_text: str, alert_text: str) -> None:
        if isinstance(event, Message):
            await event.answer(message_text)
        elif isinstance(event, CallbackQuery):
            await event.answer(alert_text, show_alert=True)
