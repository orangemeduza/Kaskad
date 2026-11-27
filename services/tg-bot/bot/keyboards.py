from aiogram.types import (
    InlineKeyboardButton,
    InlineKeyboardMarkup,
    KeyboardButton,
    ReplyKeyboardMarkup,
)

REPLY_MAIN = "Главная"
REPLY_CLIENTS = "Клиенты"

REPLY_KEYBOARD = ReplyKeyboardMarkup(
    keyboard=[
        [
            KeyboardButton(text=REPLY_MAIN),
            KeyboardButton(text=REPLY_CLIENTS),
        ],
    ],
    resize_keyboard=True,
    is_persistent=True,
)


def nav_after_config_keyboard() -> InlineKeyboardMarkup:
    return InlineKeyboardMarkup(
        inline_keyboard=[
            [
                InlineKeyboardButton(text="Клиенты", callback_data="list:0"),
                InlineKeyboardButton(text="Главная", callback_data="menu"),
            ],
        ]
    )


def menu_inline_keyboard() -> InlineKeyboardMarkup:
    return InlineKeyboardMarkup(
        inline_keyboard=[
            [InlineKeyboardButton(text="Клиенты", callback_data="list:0")],
            [InlineKeyboardButton(text="Новый клиент", callback_data="new")],
            [InlineKeyboardButton(text="Обновить", callback_data="refresh:menu")],
        ]
    )
