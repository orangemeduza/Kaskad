from __future__ import annotations

from aiogram.types import (
    InlineKeyboardButton,
    InlineKeyboardMarkup,
    KeyboardButton,
    ReplyKeyboardMarkup,
)

from bot.metrics_store import AlertRule

REPLY_MAIN = "Главная"
REPLY_CLIENTS = "Клиенты"
REPLY_MONITOR = "Мониторинг"

REPLY_KEYBOARD = ReplyKeyboardMarkup(
    keyboard=[
        [
            KeyboardButton(text=REPLY_MAIN),
            KeyboardButton(text=REPLY_CLIENTS),
            KeyboardButton(text=REPLY_MONITOR),
        ],
    ],
    resize_keyboard=True,
    is_persistent=True,
)

_CHART_METRICS: tuple[tuple[str, str], ...] = (
    ("summary", "Сводка"),
    ("cpu", "CPU"),
    ("ram", "RAM"),
    ("disk", "Диск"),
    ("net", "Сеть"),
    ("online", "Онлайн"),
)

_CHART_PERIODS: tuple[tuple[str, str], ...] = (
    ("1h", "1ч"),
    ("6h", "6ч"),
    ("24h", "24ч"),
    ("7d", "7д"),
)

_ALERT_SHORT_LABELS: dict[str, str] = {
    "cpu": "CPU",
    "ram": "RAM",
    "disk": "Диск",
    "net": "Сеть",
    "online_min": "Онлайн",
}


def nav_after_config_keyboard(client_id: str | None = None) -> InlineKeyboardMarkup:
    rows: list[list[InlineKeyboardButton]] = []
    if client_id:
        rows.append(
            [
                InlineKeyboardButton(
                    text="🗑 Удалить клиента",
                    callback_data=f"del:askc:{client_id}",
                )
            ]
        )
    rows.append(
        [
            InlineKeyboardButton(text="Клиенты", callback_data="list:0"),
            InlineKeyboardButton(text="Главная", callback_data="menu"),
        ]
    )
    return InlineKeyboardMarkup(inline_keyboard=rows)


def delete_confirm_keyboard(client_id: str, page: int) -> InlineKeyboardMarkup:
    return InlineKeyboardMarkup(
        inline_keyboard=[
            [
                InlineKeyboardButton(
                    text="🗑 Да, удалить",
                    callback_data=f"del:ok:{client_id}:{page}",
                ),
                InlineKeyboardButton(
                    text="Отмена",
                    callback_data=f"list:{page}",
                ),
            ],
        ]
    )


def menu_inline_keyboard() -> InlineKeyboardMarkup:
    return InlineKeyboardMarkup(
        inline_keyboard=[
            [InlineKeyboardButton(text="Клиенты", callback_data="list:0")],
            [InlineKeyboardButton(text="Новый клиент", callback_data="new")],
            [InlineKeyboardButton(text="📊 Мониторинг", callback_data="mon:status")],
            [InlineKeyboardButton(text="Обновить", callback_data="refresh:menu")],
        ]
    )


def monitor_inline_keyboard() -> InlineKeyboardMarkup:
    return InlineKeyboardMarkup(
        inline_keyboard=[
            [
                InlineKeyboardButton(
                    text="📈 Графики", callback_data="mon:chart:summary:24h"
                ),
                InlineKeyboardButton(
                    text="🔔 Алерты", callback_data="alerts:menu"
                ),
            ],
            [
                InlineKeyboardButton(text="Обновить", callback_data="mon:refresh"),
                InlineKeyboardButton(text="Главная", callback_data="menu"),
            ],
        ]
    )


def chart_inline_keyboard(metric: str, period: str) -> InlineKeyboardMarkup:
    period_row = [
        InlineKeyboardButton(
            text=f"• {label} •" if key == period else label,
            callback_data=f"mon:chart:{metric}:{key}",
        )
        for key, label in _CHART_PERIODS
    ]
    metric_row_1 = [
        InlineKeyboardButton(
            text=f"• {label} •" if key == metric else label,
            callback_data=f"mon:chart:{key}:{period}",
        )
        for key, label in _CHART_METRICS[:3]
    ]
    metric_row_2 = [
        InlineKeyboardButton(
            text=f"• {label} •" if key == metric else label,
            callback_data=f"mon:chart:{key}:{period}",
        )
        for key, label in _CHART_METRICS[3:]
    ]
    nav_row = [
        InlineKeyboardButton(
            text="🔄 Обновить", callback_data=f"mon:chart:{metric}:{period}"
        ),
        InlineKeyboardButton(text="🔔 Алерты", callback_data="alerts:menu"),
        InlineKeyboardButton(text="← Мониторинг", callback_data="mon:status"),
    ]
    return InlineKeyboardMarkup(
        inline_keyboard=[period_row, metric_row_1, metric_row_2, nav_row]
    )


def alerts_inline_keyboard(rules: list[AlertRule]) -> InlineKeyboardMarkup:
    rows: list[list[InlineKeyboardButton]] = []
    for rule in rules:
        short = _ALERT_SHORT_LABELS.get(rule.metric, rule.metric)
        toggle_label = f"{'🟢' if rule.enabled else '⚪'} {short}"
        thr_str = (
            f"{int(rule.threshold)}"
            if rule.metric == "online_min"
            else f"{rule.threshold:g}"
        )
        rows.append(
            [
                InlineKeyboardButton(
                    text=toggle_label,
                    callback_data=f"alerts:toggle:{rule.metric}",
                ),
                InlineKeyboardButton(
                    text=f"✏️ Порог: {thr_str}",
                    callback_data=f"alerts:set:{rule.metric}",
                ),
            ]
        )
    rows.append(
        [
            InlineKeyboardButton(text="← Мониторинг", callback_data="mon:status"),
            InlineKeyboardButton(text="Главная", callback_data="menu"),
        ]
    )
    return InlineKeyboardMarkup(inline_keyboard=rows)
