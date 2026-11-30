from __future__ import annotations

from datetime import datetime
from io import BytesIO
from zoneinfo import ZoneInfo
from pathlib import Path
from typing import Sequence

from PIL import Image, ImageDraw, ImageFont

from bot.metrics_store import SampleRow

# Тёмная палитра в стиле современных дашбордов
BG_COLOR = (15, 23, 42)          # #0f172a
CARD_BG = (30, 41, 59)           # #1e293b
GRID_COLOR = (51, 65, 85)        # #334155
BORDER_COLOR = (71, 85, 105)     # #475569
TEXT_PRIMARY = (241, 245, 249)   # #f1f5f9
TEXT_MUTED = (148, 163, 184)     # #94a3b8
THRESHOLD_COLOR = (248, 113, 113)  # #f87171

_DISPLAY_TZ = ZoneInfo("Europe/Moscow")

SERIES_COLORS = {
    "cpu": (56, 189, 248),       # #38bdf8 cyan
    "ram": (167, 139, 250),      # #a78bfa violet
    "disk": (251, 191, 36),      # #fbbf24 amber
    "net_rx": (52, 211, 153),    # #34d399 emerald
    "net_tx": (251, 113, 133),   # #fb7185 rose
    "online": (74, 222, 128),    # #4ade80 green
}

_FONT_CANDIDATES = (
    "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
    "C:/Windows/Fonts/arial.ttf",
)
_BOLD_FONT_CANDIDATES = (
    "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf",
    "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf",
    "C:/Windows/Fonts/arialbd.ttf",
)


def _load_font(size: int, *, bold: bool = False) -> ImageFont.FreeTypeFont | ImageFont.ImageFont:
    candidates = _BOLD_FONT_CANDIDATES if bold else _FONT_CANDIDATES
    for path in candidates:
        if Path(path).is_file():
            try:
                return ImageFont.truetype(path, size=size)
            except OSError:
                continue
    try:
        return ImageFont.load_default(size=size)
    except TypeError:
        return ImageFont.load_default()


def _downsample(
    points: Sequence[tuple[int, float]], max_points: int = 180
) -> list[tuple[int, float]]:
    if len(points) <= max_points:
        return list(points)
    bucket_size = len(points) / max_points
    out: list[tuple[int, float]] = []
    for idx in range(max_points):
        start = int(idx * bucket_size)
        end = max(start + 1, int((idx + 1) * bucket_size))
        chunk = points[start:end]
        avg_ts = int(sum(p[0] for p in chunk) / len(chunk))
        avg_val = sum(p[1] for p in chunk) / len(chunk)
        out.append((avg_ts, avg_val))
    return out


def _draw_dashed_hline(
    draw: ImageDraw.ImageDraw,
    x0: int,
    x1: int,
    y: int,
    color: tuple[int, int, int],
    dash: int = 8,
    gap: int = 6,
) -> None:
    x = x0
    while x < x1:
        draw.line([(x, y), (min(x + dash, x1), y)], fill=color, width=2)
        x += dash + gap


def _format_time_label(ts: int, period_sec: int) -> str:
    dt = datetime.fromtimestamp(ts, tz=_DISPLAY_TZ)
    if period_sec > 86400:
        return dt.strftime("%d.%m")
    return dt.strftime("%H:%M")


def _draw_panel(
    base_img: Image.Image,
    box: tuple[int, int, int, int],
    *,
    title: str,
    subtitle: str,
    series: list[tuple[str, Sequence[tuple[int, float]], tuple[int, int, int]]],
    unit: str,
    period_sec: int,
    fixed_max: float | None = None,
    threshold: float | None = None,
    integer_y: bool = False,
) -> None:
    x0, y0, x1, y1 = box
    draw = ImageDraw.Draw(base_img)

    # Фон карточки
    draw.rounded_rectangle(box, radius=12, fill=CARD_BG, outline=BORDER_COLOR, width=1)

    font_title = _load_font(17, bold=True)
    font_sub = _load_font(13)
    font_axis = _load_font(12)

    draw.text((x0 + 16, y0 + 12), title, fill=TEXT_PRIMARY, font=font_title)
    draw.text((x0 + 16, y0 + 36), subtitle, fill=TEXT_MUTED, font=font_sub)

    # Легенда справа сверху (если >1 серии)
    if len(series) > 1:
        lx = x1 - 16
        for label, _, color in reversed(series):
            bbox = draw.textbbox((0, 0), label, font=font_axis)
            tw = bbox[2] - bbox[0]
            lx -= tw
            draw.text((lx, y0 + 14), label, fill=TEXT_PRIMARY, font=font_axis)
            lx -= 14
            draw.rectangle([(lx, y0 + 18), (lx + 9, y0 + 27)], fill=color)
            lx -= 14

    plot_left = x0 + 58
    plot_right = x1 - 18
    plot_top = y0 + 62
    plot_bottom = y1 - 30
    plot_w = max(1, plot_right - plot_left)
    plot_h = max(1, plot_bottom - plot_top)

    all_points = [pt for _, pts, _ in series for pt in pts]
    if len(all_points) < 2:
        msg = "Недостаточно данных (подождите 1–2 мин)"
        bbox = draw.textbbox((0, 0), msg, font=font_sub)
        mw = bbox[2] - bbox[0]
        mh = bbox[3] - bbox[1]
        draw.text(
            (plot_left + (plot_w - mw) // 2, plot_top + (plot_h - mh) // 2),
            msg,
            fill=TEXT_MUTED,
            font=font_sub,
        )
        return

    min_ts = min(pt[0] for pt in all_points)
    max_ts = max(pt[0] for pt in all_points)
    ts_span = max(1, max_ts - min_ts)

    raw_max = max(pt[1] for pt in all_points)
    if fixed_max is not None:
        y_max = fixed_max
    else:
        y_max = max(raw_max, threshold or 0.0) * 1.15
        if y_max <= 0:
            y_max = 10.0 if not integer_y else 5.0
        if integer_y:
            y_max = float(max(4, int(y_max) + 1))

    # Горизонтальная сетка (4 деления)
    steps = 4
    for i in range(steps + 1):
        frac = i / steps
        yv = y_max * (1.0 - frac)
        py = int(plot_top + frac * plot_h)
        draw.line([(plot_left, py), (plot_right, py)], fill=GRID_COLOR, width=1)
        if integer_y:
            lbl = f"{int(round(yv))}"
        elif y_max >= 10:
            lbl = f"{yv:.0f}{unit}"
        else:
            lbl = f"{yv:.1f}{unit}"
        bbox = draw.textbbox((0, 0), lbl, font=font_axis)
        lw = bbox[2] - bbox[0]
        draw.text((plot_left - lw - 8, py - 7), lbl, fill=TEXT_MUTED, font=font_axis)

    # Вертикальная сетка и метки времени (5 делений)
    x_ticks = 4
    for i in range(x_ticks + 1):
        frac = i / x_ticks
        px = int(plot_left + frac * plot_w)
        draw.line([(px, plot_top), (px, plot_bottom)], fill=GRID_COLOR, width=1)
        tick_ts = int(min_ts + frac * ts_span)
        lbl = _format_time_label(tick_ts, period_sec)
        bbox = draw.textbbox((0, 0), lbl, font=font_axis)
        lw = bbox[2] - bbox[0]
        tx = max(plot_left, min(px - lw // 2, plot_right - lw))
        draw.text((tx, plot_bottom + 8), lbl, fill=TEXT_MUTED, font=font_axis)

    # Полупрозрачная заливка под графиком (через RGBA overlay)
    overlay = Image.new("RGBA", base_img.size, (0, 0, 0, 0))
    odraw = ImageDraw.Draw(overlay)

    plotted_series: list[tuple[list[tuple[int, int]], tuple[int, int, int]]] = []
    for _, pts, color in series:
        ds = _downsample(pts)
        if len(ds) < 2:
            continue
        coords: list[tuple[int, int]] = []
        for ts, val in ds:
            px = int(plot_left + ((ts - min_ts) / ts_span) * plot_w)
            clamped = max(0.0, min(y_max, val))
            py = int(plot_bottom - (clamped / y_max) * plot_h)
            coords.append((px, py))
        plotted_series.append((coords, color))

        poly = [(coords[0][0], plot_bottom)] + coords + [(coords[-1][0], plot_bottom)]
        fill_alpha = 45 if len(series) == 1 else 28
        odraw.polygon(poly, fill=(color[0], color[1], color[2], fill_alpha))

    base_rgba = base_img.convert("RGBA")
    composited = Image.alpha_composite(base_rgba, overlay).convert("RGB")
    base_img.paste(composited)
    draw = ImageDraw.Draw(base_img)

    # Линии серий
    for coords, color in plotted_series:
        draw.line(coords, fill=color, width=2)

    # Пунктирная линия порога алерта
    if threshold is not None and 0 < threshold <= y_max:
        ty = int(plot_bottom - (threshold / y_max) * plot_h)
        _draw_dashed_hline(draw, plot_left, plot_right, ty, THRESHOLD_COLOR)
        t_lbl = f"порог {threshold:g}{unit}"
        bbox = draw.textbbox((0, 0), t_lbl, font=font_axis)
        tw = bbox[2] - bbox[0]
        draw.text(
            (plot_right - tw - 4, max(plot_top + 2, ty - 16)),
            t_lbl,
            fill=THRESHOLD_COLOR,
            font=font_axis,
        )


def _stats_line(values: Sequence[float], unit: str, *, integer: bool = False) -> str:
    if not values:
        return "нет данных"
    cur = values[-1]
    avg = sum(values) / len(values)
    mx = max(values)
    if integer:
        return f"сейчас: {int(cur)} · сред: {avg:.1f} · макс: {int(mx)}"
    return f"сейчас: {cur:.1f}{unit} · сред: {avg:.1f}{unit} · макс: {mx:.1f}{unit}"


def render_chart(
    samples: Sequence[SampleRow],
    metric: str,
    period_label: str,
    period_sec: int,
    thresholds: dict[str, float | None] | None = None,
) -> bytes:
    """Рендерит PNG-график (сводку 2x2 или одну метрику) и возвращает байты PNG."""
    thresholds = thresholds or {}

    if metric == "summary":
        width, height = 1040, 680
        img = Image.new("RGB", (width, height), BG_COLOR)
        draw = ImageDraw.Draw(img)
        header_font = _load_font(20, bold=True)
        draw.text(
            (20, 14),
            f"Мониторинг сервера · Сводка ({period_label})",
            fill=TEXT_PRIMARY,
            font=header_font,
        )

        pad = 16
        top_offset = 50
        col_w = (width - pad * 3) // 2
        row_h = (height - top_offset - pad * 3) // 2

        cpu_pts = [(s.ts, s.cpu_pct) for s in samples]
        ram_pts = [(s.ts, s.ram_pct) for s in samples]
        disk_pts = [(s.ts, s.disk_pct) for s in samples]
        rx_pts = [(s.ts, s.net_rx_mbps) for s in samples]
        tx_pts = [(s.ts, s.net_tx_mbps) for s in samples]

        _draw_panel(
            img,
            (pad, top_offset, pad + col_w, top_offset + row_h),
            title="CPU",
            subtitle=_stats_line([v for _, v in cpu_pts], "%"),
            series=[("CPU", cpu_pts, SERIES_COLORS["cpu"])],
            unit="%",
            period_sec=period_sec,
            fixed_max=100.0,
            threshold=thresholds.get("cpu"),
        )
        _draw_panel(
            img,
            (pad * 2 + col_w, top_offset, width - pad, top_offset + row_h),
            title="RAM",
            subtitle=_stats_line([v for _, v in ram_pts], "%"),
            series=[("RAM", ram_pts, SERIES_COLORS["ram"])],
            unit="%",
            period_sec=period_sec,
            fixed_max=100.0,
            threshold=thresholds.get("ram"),
        )
        _draw_panel(
            img,
            (pad, top_offset + row_h + pad, pad + col_w, height - pad),
            title="Диск (/)",
            subtitle=_stats_line([v for _, v in disk_pts], "%"),
            series=[("Диск", disk_pts, SERIES_COLORS["disk"])],
            unit="%",
            period_sec=period_sec,
            fixed_max=100.0,
            threshold=thresholds.get("disk"),
        )
        net_total = [s.net_rx_mbps + s.net_tx_mbps for s in samples]
        _draw_panel(
            img,
            (pad * 2 + col_w, top_offset + row_h + pad, width - pad, height - pad),
            title="Сеть (Мбит/с)",
            subtitle=_stats_line(net_total, " Мбит/с"),
            series=[
                ("Rx ↓", rx_pts, SERIES_COLORS["net_rx"]),
                ("Tx ↑", tx_pts, SERIES_COLORS["net_tx"]),
            ],
            unit="",
            period_sec=period_sec,
            threshold=thresholds.get("net"),
        )
    else:
        width, height = 960, 460
        img = Image.new("RGB", (width, height), BG_COLOR)
        box = (16, 16, width - 16, height - 16)

        if metric == "cpu":
            pts = [(s.ts, s.cpu_pct) for s in samples]
            _draw_panel(
                img,
                box,
                title=f"Загрузка CPU ({period_label})",
                subtitle=_stats_line([v for _, v in pts], "%"),
                series=[("CPU", pts, SERIES_COLORS["cpu"])],
                unit="%",
                period_sec=period_sec,
                fixed_max=100.0,
                threshold=thresholds.get("cpu"),
            )
        elif metric == "ram":
            pts = [(s.ts, s.ram_pct) for s in samples]
            extra = ""
            if samples:
                last = samples[-1]
                extra = f" ({last.ram_used_mb}/{last.ram_total_mb} МБ)"
            _draw_panel(
                img,
                box,
                title=f"Оперативная память RAM ({period_label}){extra}",
                subtitle=_stats_line([v for _, v in pts], "%"),
                series=[("RAM", pts, SERIES_COLORS["ram"])],
                unit="%",
                period_sec=period_sec,
                fixed_max=100.0,
                threshold=thresholds.get("ram"),
            )
        elif metric == "disk":
            pts = [(s.ts, s.disk_pct) for s in samples]
            extra = ""
            if samples:
                last = samples[-1]
                extra = f" ({last.disk_used_gb:.1f}/{last.disk_total_gb:.1f} ГБ)"
            _draw_panel(
                img,
                box,
                title=f"Диск / ({period_label}){extra}",
                subtitle=_stats_line([v for _, v in pts], "%"),
                series=[("Диск", pts, SERIES_COLORS["disk"])],
                unit="%",
                period_sec=period_sec,
                fixed_max=100.0,
                threshold=thresholds.get("disk"),
            )
        elif metric == "net":
            rx_pts = [(s.ts, s.net_rx_mbps) for s in samples]
            tx_pts = [(s.ts, s.net_tx_mbps) for s in samples]
            rx_vals = [v for _, v in rx_pts]
            tx_vals = [v for _, v in tx_pts]
            sub = (
                f"Rx ↓ {rx_vals[-1]:.2f} Мбит/с (макс {max(rx_vals):.2f}) · "
                f"Tx ↑ {tx_vals[-1]:.2f} Мбит/с (макс {max(tx_vals):.2f})"
                if rx_vals
                else "нет данных"
            )
            _draw_panel(
                img,
                box,
                title=f"Загрузка сети ({period_label})",
                subtitle=sub,
                series=[
                    ("Rx ↓", rx_pts, SERIES_COLORS["net_rx"]),
                    ("Tx ↑", tx_pts, SERIES_COLORS["net_tx"]),
                ],
                unit=" Мбит/с",
                period_sec=period_sec,
                threshold=thresholds.get("net"),
            )
        elif metric == "online":
            pts = [
                (s.ts, float(s.online_clients))
                for s in samples
                if s.online_clients is not None
            ]
            _draw_panel(
                img,
                box,
                title=f"Онлайн клиентов VPN ({period_label})",
                subtitle=_stats_line([v for _, v in pts], "", integer=True),
                series=[("Онлайн", pts, SERIES_COLORS["online"])],
                unit="",
                period_sec=period_sec,
                threshold=thresholds.get("online_min"),
                integer_y=True,
            )

    buf = BytesIO()
    img.save(buf, format="PNG", optimize=True)
    return buf.getvalue()
