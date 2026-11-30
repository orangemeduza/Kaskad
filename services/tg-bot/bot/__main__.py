import asyncio
import logging
import sys

from aiogram import Bot, Dispatcher
from aiogram.client.default import DefaultBotProperties
from aiogram.enums import ParseMode
from aiogram.fsm.storage.memory import MemoryStorage
from aiogram.types import BotCommand

from bot.access import AllowlistMiddleware
from bot.config import load_settings
from bot.handlers import router
from bot.metrics_store import MetricsStore
from bot.monitor import MonitorService
from bot.online_cache import OnlineCache
from bot.panel_client import PanelClient

log = logging.getLogger(__name__)


async def run() -> None:
    settings = load_settings()
    logging.basicConfig(
        level=logging.INFO,
        format="%(asctime)s %(levelname)s %(name)s: %(message)s",
    )
    logging.getLogger("httpx").setLevel(logging.WARNING)
    logging.getLogger("httpcore").setLevel(logging.WARNING)

    log.info("Запуск бота...")

    panel = PanelClient(settings)
    online_cache = OnlineCache()
    metrics_store = MetricsStore()
    monitor = MonitorService(online_cache=online_cache, store=metrics_store)
    bot = Bot(
        settings.bot_token,
        default=DefaultBotProperties(parse_mode=ParseMode.HTML),
    )
    dispatcher = Dispatcher(storage=MemoryStorage())
    dispatcher["panel"] = panel
    dispatcher["online_cache"] = online_cache
    dispatcher["monitor"] = monitor
    dispatcher["settings"] = settings
    access = AllowlistMiddleware(settings.allowed_user_ids)
    dispatcher.message.outer_middleware(access)
    dispatcher.callback_query.outer_middleware(access)
    dispatcher.include_router(router)

    if not settings.allowed_user_ids:
        log.warning("TELEGRAM_ALLOWED_USER_ID пуст; бот будет только отвечать id отправителя")

    await bot.set_my_commands(
        [
            BotCommand(command="start", description="Главное меню"),
            BotCommand(command="menu", description="Главное меню"),
            BotCommand(command="clients", description="Список клиентов"),
            BotCommand(command="new", description="Новый клиент"),
            BotCommand(command="delete", description="Удалить клиента"),
            BotCommand(command="monitor", description="Мониторинг сервера"),
            BotCommand(command="alerts", description="Настройка алертов"),
            BotCommand(command="backup", description="Бэкап конфигурации панели"),
            BotCommand(command="cancel", description="Отменить ввод"),
        ]
    )

    log.info("Команды установлены, запускаем первичный сбор метрик и онлайна...")
    await monitor.start_init(settings)
    await monitor.poll_once(panel, bot, settings)
    poll_task = asyncio.create_task(monitor.run_poll_loop(panel, bot, settings))

    log.info("Бот готов к работе. Начинаем polling Telegram...")
    try:
        await dispatcher.start_polling(bot)
    finally:
        poll_task.cancel()
        try:
            await poll_task
        except asyncio.CancelledError:
            pass
        metrics_store.close()
        await panel.aclose()
        await bot.session.close()


def main() -> None:
    if hasattr(sys.stdout, "reconfigure"):
        sys.stdout.reconfigure(encoding="utf-8", errors="replace")
        sys.stderr.reconfigure(encoding="utf-8", errors="replace")
    try:
        asyncio.run(run())
    except Exception as exc:
        print(f"FATAL: {exc}", file=sys.stderr, flush=True)
        raise SystemExit(1) from exc


if __name__ == "__main__":
    main()
