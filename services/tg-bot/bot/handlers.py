import asyncio
import html
import logging
import random
import re

from aiogram import Bot, F, Router
from aiogram.exceptions import TelegramBadRequest
from aiogram.filters import Command, CommandStart, StateFilter
from aiogram.fsm.context import FSMContext
from aiogram.fsm.state import State, StatesGroup
from aiogram.types import (
    BufferedInputFile,
    CallbackQuery,
    InlineKeyboardButton,
    InlineKeyboardMarkup,
    InputMediaPhoto,
    Message,
)

from bot.backup import send_backup
from bot.config import Settings
from bot.keyboards import (
    REPLY_CLIENTS,
    REPLY_KEYBOARD,
    REPLY_MAIN,
    REPLY_MONITOR,
    alerts_inline_keyboard,
    chart_inline_keyboard,
    delete_confirm_keyboard,
    menu_inline_keyboard,
    monitor_inline_keyboard,
    nav_after_config_keyboard,
)
from bot.monitor import ALERT_META, PERIODS, MonitorService
from bot.online_cache import OnlineCache
from bot.panel_client import PanelClient, PanelError
from bot.qr_image import QR_MAX_CHARS, config_to_png

try:
    from transliterate import translit
except ImportError:
    translit = None

log = logging.getLogger(__name__)
router = Router()

PAGE_SIZE = 100

# Таблица транслитерации ГОСТ/ISO на случай, если библиотека transliterate не установлена
TRANSLIT_MAP = {
    'а': 'a', 'б': 'b', 'в': 'v', 'г': 'g', 'д': 'd', 'е': 'e', 'ё': 'yo',
    'ж': 'zh', 'з': 'z', 'и': 'i', 'й': 'y', 'к': 'k', 'л': 'l', 'м': 'm',
    'н': 'n', 'о': 'o', 'п': 'p', 'р': 'r', 'с': 's', 'т': 't', 'у': 'u',
    'ф': 'f', 'х': 'kh', 'ц': 'ts', 'ч': 'ch', 'ш': 'sh', 'щ': 'shch',
    'ъ': '', 'ы': 'y', 'ь': '', 'э': 'e', 'ю': 'yu', 'я': 'ya',
    'А': 'A', 'Б': 'B', 'В': 'V', 'Г': 'G', 'Д': 'D', 'Е': 'E', 'Ё': 'Yo',
    'Ж': 'Zh', 'З': 'Z', 'И': 'I', 'Й': 'Y', 'К': 'K', 'Л': 'L', 'М': 'M',
    'Н': 'N', 'О': 'O', 'П': 'P', 'Р': 'R', 'С': 'S', 'Т': 'T', 'У': 'U',
    'Ф': 'F', 'Х': 'Kh', 'Ц': 'Ts', 'Ч': 'Ch', 'Ш': 'Sh', 'Щ': 'Shch',
    'Ъ': '', 'Ы': 'Y', 'Ь': '', 'Э': 'E', 'Ю': 'Yu', 'Я': 'Ya',
}


class NewClient(StatesGroup):
    waiting_name = State()


class AlertConfig(StatesGroup):
    waiting_threshold = State()


def _menu_text(clients_total: int, online: int | None) -> str:
    online_part = "—" if online is None else str(online)
    return (
        "Управление клиентами\n"
        f"Клиентов: {clients_total}, онлайн 🟢: {online_part}"
    )


def _client_button_label(client: dict) -> str:
    traffic = client.get("traffic_human", "?")
    if client.get("status") == "suspended":
        return f"{client['name']} · {traffic} · отключён"
    if traffic == "?":
        return f"{client['name']} · {traffic}"
    online_mark = "🟢" if client.get("is_online") else ""
    return f"{client['name']} · {traffic} · {online_mark}"


def _clients_keyboard(clients: list[dict], page: int) -> InlineKeyboardMarkup:
    start = page * PAGE_SIZE
    chunk = clients[start : start + PAGE_SIZE]
    rows: list[list[InlineKeyboardButton]] = []
    for client in chunk:
        label = _client_button_label(client)
        if len(label) > 60:
            label = label[:57] + "..."
        rows.append(
            [InlineKeyboardButton(text=label, callback_data=f"cfg:{client['id']}")]
        )

    nav: list[InlineKeyboardButton] = []
    if page > 0:
        nav.append(InlineKeyboardButton(text="←", callback_data=f"list:{page - 1}"))
    pages = max(1, (len(clients) + PAGE_SIZE - 1) // PAGE_SIZE)
    nav.append(InlineKeyboardButton(text=f"{page + 1}/{pages}", callback_data="noop"))
    if start + PAGE_SIZE < len(clients):
        nav.append(InlineKeyboardButton(text="→", callback_data=f"list:{page + 1}"))
    if nav:
        rows.append(nav)
    rows.append(
        [
            InlineKeyboardButton(text="Обновить", callback_data=f"refresh:list:{page}"),
            InlineKeyboardButton(text="Главная", callback_data="menu"),
        ]
    )
    rows.append(
        [
            InlineKeyboardButton(text="Новый клиент", callback_data="new"),
            InlineKeyboardButton(text="🗑 Удалить", callback_data=f"del:list:{page}"),
        ]
    )
    return InlineKeyboardMarkup(inline_keyboard=rows)


def _delete_clients_keyboard(clients: list[dict], page: int) -> InlineKeyboardMarkup:
    start = page * PAGE_SIZE
    chunk = clients[start : start + PAGE_SIZE]
    rows: list[list[InlineKeyboardButton]] = []
    for client in chunk:
        label = f"🗑 {_client_button_label(client)}"
        if len(label) > 60:
            label = label[:57] + "..."
        rows.append(
            [
                InlineKeyboardButton(
                    text=label,
                    callback_data=f"del:ask:{client['id']}:{page}",
                )
            ]
        )

    nav: list[InlineKeyboardButton] = []
    if page > 0:
        nav.append(InlineKeyboardButton(text="←", callback_data=f"del:list:{page - 1}"))
    pages = max(1, (len(clients) + PAGE_SIZE - 1) // PAGE_SIZE)
    nav.append(InlineKeyboardButton(text=f"{page + 1}/{pages}", callback_data="noop"))
    if start + PAGE_SIZE < len(clients):
        nav.append(InlineKeyboardButton(text="→", callback_data=f"del:list:{page + 1}"))
    if nav:
        rows.append(nav)
    rows.append(
        [
            InlineKeyboardButton(text="← К клиентам", callback_data=f"list:{page}"),
            InlineKeyboardButton(text="Главная", callback_data="menu"),
        ]
    )
    return InlineKeyboardMarkup(inline_keyboard=rows)


def _safe_filename(name: str) -> str:
    if translit:
        try:
            translated = translit(name, "ru", reversed=True)
        except Exception:
            translated = name
    else:
        translated = "".join(TRANSLIT_MAP.get(char, char) for char in name)

    cleaned = re.sub(r"[^a-zA-Z]", "", translated)
    if not cleaned:
        cleaned = "client"

    rand_num = random.randint(100000, 999999)
    return f"{cleaned}{rand_num}"


def _valid_name(name: str) -> str | None:
    cleaned = name.strip()
    if not cleaned or len(cleaned) > 64 or any(ord(char) < 32 for char in cleaned):
        return None
    return cleaned


async def _tell_panel_error(message: Message, exc: PanelError) -> None:
    await message.answer(
        html.escape(str(exc)),
        reply_markup=REPLY_KEYBOARD,
    )


async def _safe_edit_text(
    message: Message,
    text: str,
    reply_markup: InlineKeyboardMarkup | None = None,
) -> None:
    try:
        await message.edit_text(text, reply_markup=reply_markup)
    except TelegramBadRequest as exc:
        if "message is not modified" not in str(exc).lower():
            raise


def _online_from_cache(online_cache: OnlineCache) -> int | None:
    count, available = online_cache.snapshot()
    return None if not available else count


async def _fetch_menu_text(panel: PanelClient, online_cache: OnlineCache) -> str:
    clients = await panel.list_clients()
    return _menu_text(len(clients), _online_from_cache(online_cache))


async def _open_menu(
    message: Message,
    panel: PanelClient,
    online_cache: OnlineCache,
    edit: bool,
    *,
    setup_reply_keyboard: bool = False,
) -> None:
    text = await _fetch_menu_text(panel, online_cache)
    markup = menu_inline_keyboard()
    if edit:
        await _safe_edit_text(message, text, reply_markup=markup)
    elif setup_reply_keyboard:
        await message.answer(text, reply_markup=REPLY_KEYBOARD)
        await message.answer("Действия:", reply_markup=markup)
    else:
        await message.answer(text, reply_markup=markup)


async def _send_bundle(message: Message, panel: PanelClient, client_id: str, fallback_name: str) -> None:
    configs = await panel.get_configs(client_id)
    name = configs["name"] or fallback_name
    base = _safe_filename(name)
    title = html.escape(name)
    if len(configs["clean"]) > QR_MAX_CHARS:
        await message.answer(
            f"<b>{title}</b>\n"
            "Конфиг длиннее 2000 символов, QR не помещается. Ниже файл .conf."
        )
    else:
        png = config_to_png(configs["clean"])
        await message.answer_photo(
            BufferedInputFile(png, filename=f"{base}-qr.png"),
            caption=(
                f"<b>{title}</b>\n"
                "QR из конфига клиента. Сканируйте в AmneziaWG/Amnezia VPN/Default VPN"
            ),
        )
    await message.answer_document(
        BufferedInputFile(configs["full"].encode("utf-8"), filename=f"{base}.conf"),
        caption=f"{title}.conf",
    )
    vpn_url = panel.get_vpn_url(configs["full"], client_name=name)
    link = html.escape(vpn_url)
    note = (
        f"<b>{title}</b>\n"
        "Ссылка для приложения Amnezia VPN/Default VPN.\n"
    )
    if len(note) + len(link) + 20 > 4000:
        await message.answer(note)
        await message.answer_document(
            BufferedInputFile(vpn_url.encode("utf-8"), filename=f"{base}-amnezia.txt"),
            caption="vpn://",
        )
        await message.answer(
            "Готово.",
            reply_markup=nav_after_config_keyboard(client_id),
        )
        return
    await message.answer(
        f"{note}\n<code>{link}</code>",
        reply_markup=nav_after_config_keyboard(client_id),
    )


async def _show_clients(
    message: Message,
    panel: PanelClient,
    online_cache: OnlineCache,
    page: int,
    edit: bool,
) -> None:
    clients, _, _ = await panel.list_clients_with_traffic()
    online_count, online_available = online_cache.snapshot()
    show_online = online_available and online_count is not None
    if not clients:
        text = "Клиентов пока нет."
        keyboard = InlineKeyboardMarkup(
            inline_keyboard=[
                [InlineKeyboardButton(text="Новый клиент", callback_data="new")],
                [
                    InlineKeyboardButton(text="Обновить", callback_data="refresh:list:0"),
                    InlineKeyboardButton(text="Главная", callback_data="menu"),
                ],
            ]
        )
    else:
        pages = max(1, (len(clients) + PAGE_SIZE - 1) // PAGE_SIZE)
        page = min(max(page, 0), pages - 1)
        online_display = "—" if not show_online else str(online_count)
        text = (
            "Выберите клиента — пришлю QR, файл .conf и ссылку vpn://.\n"
            f"Онлайн: {online_display}"
        )
        keyboard = _clients_keyboard(clients, page)

    if edit:
        await _safe_edit_text(message, text, reply_markup=keyboard)
    else:
        await message.answer(text, reply_markup=keyboard)


async def _show_delete_clients(
    message: Message,
    panel: PanelClient,
    page: int,
    edit: bool,
) -> None:
    clients, _, _ = await panel.list_clients_with_traffic()
    if not clients:
        text = "Клиентов для удаления нет."
        keyboard = nav_after_config_keyboard()
    else:
        pages = max(1, (len(clients) + PAGE_SIZE - 1) // PAGE_SIZE)
        page = min(max(page, 0), pages - 1)
        text = "🗑 <b>Удаление клиента</b>\nВыберите клиента для удаления:"
        keyboard = _delete_clients_keyboard(clients, page)

    if edit:
        await _safe_edit_text(message, text, reply_markup=keyboard)
    else:
        await message.answer(text, reply_markup=keyboard)


@router.message(CommandStart())
async def cmd_start(
    message: Message,
    state: FSMContext,
    panel: PanelClient,
    online_cache: OnlineCache,
) -> None:
    await state.clear()
    try:
        await _open_menu(
            message, panel, online_cache, edit=False, setup_reply_keyboard=True
        )
    except PanelError as exc:
        await _tell_panel_error(message, exc)


@router.message(Command("menu"), StateFilter("*"))
@router.message(F.text == REPLY_MAIN, StateFilter("*"))
async def cmd_menu(
    message: Message,
    state: FSMContext,
    panel: PanelClient,
    online_cache: OnlineCache,
) -> None:
    await state.clear()
    try:
        await _open_menu(message, panel, online_cache, edit=False)
    except PanelError as exc:
        await _tell_panel_error(message, exc)


@router.message(Command("cancel"), StateFilter("*"))
async def cmd_cancel(
    message: Message,
    state: FSMContext,
    panel: PanelClient,
    online_cache: OnlineCache,
) -> None:
    await state.clear()
    try:
        await message.answer("Отменено.")
        await _open_menu(message, panel, online_cache, edit=False)
    except PanelError as exc:
        await _tell_panel_error(message, exc)


@router.callback_query(F.data == "menu")
async def on_menu(
    callback: CallbackQuery,
    state: FSMContext,
    panel: PanelClient,
    online_cache: OnlineCache,
) -> None:
    await state.clear()
    await callback.answer()
    if callback.message is None:
        return
    try:
        text = await _fetch_menu_text(panel, online_cache)
    except PanelError as exc:
        await _tell_panel_error(callback.message, exc)
        return
    await _safe_edit_text(callback.message, text, reply_markup=menu_inline_keyboard())


@router.callback_query(F.data == "refresh:menu")
async def on_refresh_menu(
    callback: CallbackQuery,
    state: FSMContext,
    panel: PanelClient,
    online_cache: OnlineCache,
) -> None:
    await state.clear()
    await callback.answer("Обновлено")
    if callback.message is None:
        return
    try:
        text = await _fetch_menu_text(panel, online_cache)
    except PanelError as exc:
        await _tell_panel_error(callback.message, exc)
        return
    await _safe_edit_text(callback.message, text, reply_markup=menu_inline_keyboard())


@router.callback_query(F.data == "noop")
async def on_noop(callback: CallbackQuery) -> None:
    await callback.answer()


def _parse_list_page(data: str) -> int:
    try:
        return int(data.rsplit(":", 1)[-1])
    except ValueError:
        return 0


@router.callback_query(F.data.startswith("list:"))
async def on_list(
    callback: CallbackQuery, panel: PanelClient, online_cache: OnlineCache
) -> None:
    await callback.answer()
    if callback.message is None or callback.data is None:
        return
    page = _parse_list_page(callback.data)
    try:
        await _show_clients(callback.message, panel, online_cache, page, edit=True)
    except PanelError as exc:
        await _tell_panel_error(callback.message, exc)


@router.callback_query(F.data.startswith("refresh:list:"))
async def on_refresh_list(
    callback: CallbackQuery, panel: PanelClient, online_cache: OnlineCache
) -> None:
    await callback.answer("Обновлено")
    if callback.message is None or callback.data is None:
        return
    page = _parse_list_page(callback.data)
    try:
        await _show_clients(callback.message, panel, online_cache, page, edit=True)
    except PanelError as exc:
        await _tell_panel_error(callback.message, exc)


@router.message(Command("clients"), StateFilter("*"))
@router.message(F.text == REPLY_CLIENTS, StateFilter("*"))
async def cmd_clients(
    message: Message,
    panel: PanelClient,
    online_cache: OnlineCache,
    state: FSMContext,
) -> None:
    await state.clear()
    try:
        await _show_clients(message, panel, online_cache, 0, edit=False)
    except PanelError as exc:
        await _tell_panel_error(message, exc)


@router.callback_query(F.data.startswith("cfg:"))
async def on_config(callback: CallbackQuery, panel: PanelClient) -> None:
    await callback.answer()
    if callback.message is None or callback.data is None:
        return
    client_id = callback.data.split(":", 1)[1]
    if not client_id:
        return
    try:
        await _send_bundle(callback.message, panel, client_id, client_id)
    except PanelError as exc:
        await _tell_panel_error(callback.message, exc)


@router.callback_query(F.data == "new")
async def on_new(callback: CallbackQuery, state: FSMContext) -> None:
    await callback.answer()
    await state.set_state(NewClient.waiting_name)
    if callback.message is None:
        return
    await callback.message.answer(
        "Имя нового клиента. Свободный текст, до 64 символов.\nОтмена: /cancel"
    )


@router.message(Command("new"))
async def cmd_new(message: Message, state: FSMContext) -> None:
    await state.set_state(NewClient.waiting_name)
    await message.answer(
        "Имя нового клиента. Свободный текст, до 64 символов.\nОтмена: /cancel"
    )


@router.message(NewClient.waiting_name, F.text)
async def on_name(
    message: Message,
    state: FSMContext,
    panel: PanelClient,
    bot: Bot,
    settings: Settings,
) -> None:
    raw = message.text or ""
    if raw.startswith("/"):
        await message.answer("Сейчас жду имя клиента. Отмена: /cancel")
        return
    name = _valid_name(raw)
    if name is None:
        await message.answer("Имя должно быть от 1 до 64 символов, без переводов строки.")
        return
    try:
        created = await panel.create_client(name)
    except PanelError as exc:
        await _tell_panel_error(message, exc)
        return
    await state.clear()
    log.info("created client id=%s", created["id"])
    await message.answer(f"Клиент <b>{html.escape(created['name'])}</b> создан.")
    try:
        await _send_bundle(message, panel, created["id"], created["name"])
    except PanelError as exc:
        await _tell_panel_error(message, exc)
        return

    # Бэкап после создания нового клиента — фоновая задача, не задерживает ответ
    asyncio.create_task(
        send_backup(bot, settings, trigger=f"новый клиент «{name}»")
    )


def _parse_delete_target(data: str, prefix: str) -> tuple[str, int]:
    rest = data[len(prefix) :]
    if ":" not in rest:
        return rest, 0
    client_id, raw_page = rest.rsplit(":", 1)
    try:
        return client_id, max(0, int(raw_page))
    except ValueError:
        return rest, 0


async def _find_client_name(panel: PanelClient, client_id: str) -> str | None:
    clients = await panel.list_clients()
    for client in clients:
        if client["id"] == client_id:
            return client["name"]
    return None


@router.message(Command("delete"), StateFilter("*"))
async def cmd_delete(
    message: Message,
    state: FSMContext,
    panel: PanelClient,
) -> None:
    await state.clear()
    try:
        await _show_delete_clients(message, panel, 0, edit=False)
    except PanelError as exc:
        await _tell_panel_error(message, exc)


@router.callback_query(F.data.startswith("del:list:"))
async def on_delete_list(
    callback: CallbackQuery,
    state: FSMContext,
    panel: PanelClient,
) -> None:
    await state.clear()
    await callback.answer()
    if callback.message is None or callback.data is None:
        return
    page = _parse_list_page(callback.data)
    try:
        await _show_delete_clients(callback.message, panel, page, edit=True)
    except PanelError as exc:
        await _tell_panel_error(callback.message, exc)


@router.callback_query(F.data.startswith("del:ask:"))
@router.callback_query(F.data.startswith("del:askc:"))
async def on_delete_ask(
    callback: CallbackQuery,
    state: FSMContext,
    panel: PanelClient,
) -> None:
    await state.clear()
    if callback.message is None or callback.data is None:
        await callback.answer()
        return

    from_config = callback.data.startswith("del:askc:")
    if from_config:
        client_id = callback.data[len("del:askc:") :]
        page = 0
    else:
        client_id, page = _parse_delete_target(callback.data, "del:ask:")

    if not client_id:
        await callback.answer()
        return

    try:
        client_name = await _find_client_name(panel, client_id)
    except PanelError as exc:
        await callback.answer()
        await _tell_panel_error(callback.message, exc)
        return

    if client_name is None:
        await callback.answer("Клиент уже не найден на панели", show_alert=True)
        if not from_config:
            try:
                await _show_delete_clients(callback.message, panel, page, edit=True)
            except PanelError as exc:
                await _tell_panel_error(callback.message, exc)
        return

    await callback.answer()
    text = (
        f"🗑 Удалить клиента <b>{html.escape(client_name)}</b>?\n\n"
        "Конфиг клиента перестанет работать, действие необратимо."
    )
    markup = delete_confirm_keyboard(client_id, page)
    if from_config:
        await callback.message.answer(text, reply_markup=markup)
    else:
        await _safe_edit_text(callback.message, text, reply_markup=markup)


@router.callback_query(F.data.startswith("del:ok:"))
async def on_delete_confirm(
    callback: CallbackQuery,
    state: FSMContext,
    panel: PanelClient,
    online_cache: OnlineCache,
    bot: Bot,
    settings: Settings,
) -> None:
    await state.clear()
    if callback.message is None or callback.data is None:
        await callback.answer()
        return

    client_id, _ = _parse_delete_target(callback.data, "del:ok:")
    if not client_id:
        await callback.answer()
        return

    try:
        client_name = await _find_client_name(panel, client_id) or client_id
        await panel.delete_client(client_id)
    except PanelError as exc:
        await callback.answer()
        await _tell_panel_error(callback.message, exc)
        return

    log.info("deleted client id=%s name=%s", client_id, client_name)
    await online_cache.refresh(panel)
    await callback.answer("Клиент удалён")
    await _safe_edit_text(
        callback.message,
        f"🗑 Клиент <b>{html.escape(client_name)}</b> удалён.",
        reply_markup=nav_after_config_keyboard(),
    )

    # Бэкап после удаления клиента — фоновая задача, не задерживает ответ
    asyncio.create_task(
        send_backup(bot, settings, trigger=f"удалён клиент «{client_name}»")
    )


@router.message(Command("backup"), StateFilter("*"))
async def cmd_backup(
    message: Message,
    bot: Bot,
    settings: Settings,
) -> None:
    """Немедленно создать и прислать бэкап конфигурации панели."""
    await message.answer("⏳ Создаю бэкап…")
    await send_backup(bot, settings, trigger="ручной запрос")


# --- Мониторинг сервера, графики и настройка алертов ---

_VALID_CHART_METRICS = {"summary", "cpu", "ram", "disk", "net", "online"}


async def _show_monitor(
    message: Message,
    monitor: MonitorService,
    *,
    edit: bool,
) -> None:
    text = monitor.format_status_text()
    markup = monitor_inline_keyboard()
    if edit and not message.photo:
        await _safe_edit_text(message, text, reply_markup=markup)
    else:
        await message.answer(text, reply_markup=markup)


async def _show_alerts(
    message: Message,
    monitor: MonitorService,
    *,
    edit: bool,
) -> None:
    text = monitor.format_alerts_text()
    markup = alerts_inline_keyboard(monitor.store.list_rules())
    if edit and not message.photo:
        await _safe_edit_text(message, text, reply_markup=markup)
    else:
        await message.answer(text, reply_markup=markup)


@router.message(Command("monitor"), StateFilter("*"))
@router.message(F.text == REPLY_MONITOR, StateFilter("*"))
async def cmd_monitor(
    message: Message,
    state: FSMContext,
    monitor: MonitorService,
) -> None:
    await state.clear()
    await _show_monitor(message, monitor, edit=False)


@router.callback_query(F.data == "mon:status")
async def on_monitor_status(
    callback: CallbackQuery,
    state: FSMContext,
    monitor: MonitorService,
) -> None:
    await state.clear()
    await callback.answer()
    if callback.message is None:
        return
    await _show_monitor(callback.message, monitor, edit=True)


@router.callback_query(F.data == "mon:refresh")
async def on_monitor_refresh(
    callback: CallbackQuery,
    state: FSMContext,
    monitor: MonitorService,
) -> None:
    await state.clear()
    await callback.answer("Обновлено")
    if callback.message is None:
        return
    await _show_monitor(callback.message, monitor, edit=True)


@router.callback_query(F.data.startswith("mon:chart:"))
async def on_monitor_chart(
    callback: CallbackQuery,
    state: FSMContext,
    monitor: MonitorService,
) -> None:
    await state.clear()
    if callback.message is None or callback.data is None:
        await callback.answer()
        return

    parts = callback.data.split(":")
    metric = parts[2] if len(parts) > 2 and parts[2] in _VALID_CHART_METRICS else "summary"
    period = parts[3] if len(parts) > 3 and parts[3] in PERIODS else "24h"
    period_label = PERIODS[period][0]

    await callback.answer("Рисую график…")
    png = await monitor.build_chart_png(metric, period)
    markup = chart_inline_keyboard(metric, period)
    caption = f"📈 <b>График мониторинга</b> · период: <b>{period_label}</b>"
    photo = BufferedInputFile(png, filename=f"monitor-{metric}-{period}.png")

    if callback.message.photo:
        try:
            await callback.message.edit_media(
                InputMediaPhoto(media=photo, caption=caption),
                reply_markup=markup,
            )
            return
        except TelegramBadRequest as exc:
            if "message is not modified" in str(exc).lower():
                return
            log.debug("edit_media fallback to answer_photo: %s", exc)

    await callback.message.answer_photo(
        photo=photo,
        caption=caption,
        reply_markup=markup,
    )


@router.message(Command("alerts"), StateFilter("*"))
async def cmd_alerts(
    message: Message,
    state: FSMContext,
    monitor: MonitorService,
) -> None:
    await state.clear()
    await _show_alerts(message, monitor, edit=False)


@router.callback_query(F.data == "alerts:menu")
async def on_alerts_menu(
    callback: CallbackQuery,
    state: FSMContext,
    monitor: MonitorService,
) -> None:
    await state.clear()
    await callback.answer()
    if callback.message is None:
        return
    await _show_alerts(callback.message, monitor, edit=True)


@router.callback_query(F.data.startswith("alerts:toggle:"))
async def on_alerts_toggle(
    callback: CallbackQuery,
    monitor: MonitorService,
) -> None:
    if callback.message is None or callback.data is None:
        await callback.answer()
        return
    metric = callback.data.split(":", 2)[2]
    rule = monitor.store.get_rule(metric)
    if rule is None:
        await callback.answer("Правило не найдено", show_alert=True)
        return
    updated = monitor.store.set_rule_enabled(metric, not rule.enabled)
    monitor.reset_rule_state(metric)
    state_lbl = "включён" if (updated and updated.enabled) else "выключен"
    await callback.answer(f"Алерт {state_lbl}")
    await _show_alerts(callback.message, monitor, edit=True)


@router.callback_query(F.data.startswith("alerts:set:"))
async def on_alerts_set_start(
    callback: CallbackQuery,
    state: FSMContext,
    monitor: MonitorService,
) -> None:
    if callback.message is None or callback.data is None:
        await callback.answer()
        return
    metric = callback.data.split(":", 2)[2]
    rule = monitor.store.get_rule(metric)
    if rule is None or metric not in ALERT_META:
        await callback.answer("Правило не найдено", show_alert=True)
        return

    meta = ALERT_META[metric]
    await state.set_state(AlertConfig.waiting_threshold)
    await state.update_data(alert_metric=metric)
    await callback.answer()

    cur_str = f"{int(rule.threshold)}" if metric == "online_min" else f"{rule.threshold:g}"
    await callback.message.answer(
        f"✏️ Введите новый порог для <b>{meta['title']}</b>\n"
        f"Ожидается: {meta['hint']}\n"
        f"Текущее значение: <b>{cur_str}</b>\n\n"
        "Отмена: /cancel"
    )


@router.message(AlertConfig.waiting_threshold, F.text)
async def on_alerts_threshold_input(
    message: Message,
    state: FSMContext,
    monitor: MonitorService,
) -> None:
    raw = (message.text or "").strip().replace(",", ".")
    if raw.startswith("/"):
        await message.answer("Сейчас жду число для порога алерта. Отмена: /cancel")
        return

    data = await state.get_data()
    metric = str(data.get("alert_metric", ""))
    if metric not in ALERT_META:
        await state.clear()
        await _show_alerts(message, monitor, edit=False)
        return

    try:
        value = float(raw)
    except ValueError:
        await message.answer("Введите число (например 85). Отмена: /cancel")
        return

    if metric in ("cpu", "ram", "disk"):
        if not (1.0 <= value <= 100.0):
            await message.answer("Значение должно быть от 1 до 100 (%). Отмена: /cancel")
            return
    elif metric == "net":
        if not (0.1 <= value <= 100000.0):
            await message.answer("Значение должно быть от 0.1 до 100000 Мбит/с. Отмена: /cancel")
            return
    elif metric == "online_min":
        if value < 0 or value != int(value):
            await message.answer("Введите целое число ≥ 0. Отмена: /cancel")
            return
        value = float(int(value))

    monitor.store.set_rule_threshold(metric, value)
    monitor.store.set_rule_enabled(metric, True)
    monitor.reset_rule_state(metric)
    await state.clear()

    meta = ALERT_META[metric]
    val_str = f"{int(value)}" if metric == "online_min" else f"{value:g}"
    unit = meta["unit"]
    suffix = f" {unit}" if unit and unit != "%" else unit
    op_html = html.escape(meta["op"])
    await message.answer(
        f"✅ Порог для <b>{meta['title']}</b> обновлён: <b>{op_html} {val_str}{suffix}</b> (алерт включён)."
    )
    await _show_alerts(message, monitor, edit=False)
