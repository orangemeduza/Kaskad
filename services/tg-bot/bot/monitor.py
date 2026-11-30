from __future__ import annotations

import asyncio
import html
import logging
import time
from dataclasses import dataclass, field

from aiogram import Bot

from bot.charts import render_chart
from bot.config import Settings
from bot.metrics_store import AlertRule, MetricsStore, SampleRow
from bot.online_cache import OnlineCache, POLL_INTERVAL_SEC
from bot.panel_client import PanelClient
from bot.sys_metrics import HostMetricsCollector, HostSnapshot, format_uptime

log = logging.getLogger(__name__)

PERIODS: dict[str, tuple[str, int]] = {
    "1h": ("1ч", 3600),
    "6h": ("6ч", 6 * 3600),
    "24h": ("24ч", 24 * 3600),
    "7d": ("7д", 7 * 86400),
}

ALERT_META: dict[str, dict[str, str]] = {
    "cpu": {
        "title": "CPU",
        "unit": "%",
        "op": "≥",
        "hint": "процент загрузки CPU (1–100)",
    },
    "ram": {
        "title": "RAM",
        "unit": "%",
        "op": "≥",
        "hint": "процент занятой RAM (1–100)",
    },
    "disk": {
        "title": "Диск",
        "unit": "%",
        "op": "≥",
        "hint": "процент заполнения диска / (1–100)",
    },
    "net": {
        "title": "Сеть",
        "unit": "Мбит/с",
        "op": "≥",
        "hint": "суммарная скорость Rx+Tx в Мбит/с (например 100)",
    },
    "online_min": {
        "title": "Онлайн клиентов",
        "unit": "шт",
        "op": "<",
        "hint": "минимальное число клиентов онлайн (целое ≥ 0)",
    },
}

# Гистерезис для восстановления (чтобы не слать спам при колебаниях у порога)
RECOVERY_HYSTERESIS_RATIO = 0.05


@dataclass
class _RuleRuntime:
    breach_streak: int = 0
    active: bool = False


@dataclass
class MonitorService:
    online_cache: OnlineCache
    store: MetricsStore
    collector: HostMetricsCollector = field(default_factory=HostMetricsCollector)
    latest_host: HostSnapshot | None = None
    _states: dict[str, _RuleRuntime] = field(default_factory=dict, repr=False)

    async def start_init(self, settings: Settings) -> None:
        self.store.init_db(default_online_min=settings.online_alert_min)
        self.collector.prime()
        await asyncio.sleep(0.4)

    async def poll_once(
        self,
        panel: PanelClient,
        bot: Bot,
        settings: Settings,
    ) -> None:
        await self.online_cache.refresh(panel)
        snap = await asyncio.to_thread(self.collector.collect)
        self.latest_host = snap

        online_count, online_avail = self.online_cache.snapshot()
        online_val = online_count if online_avail else None

        sample = SampleRow(
            ts=snap.ts,
            cpu_pct=snap.cpu_pct,
            ram_pct=snap.ram_pct,
            ram_used_mb=snap.ram_used_mb,
            ram_total_mb=snap.ram_total_mb,
            disk_pct=snap.disk_pct,
            disk_used_gb=snap.disk_used_gb,
            disk_total_gb=snap.disk_total_gb,
            net_rx_mbps=snap.net_rx_mbps,
            net_tx_mbps=snap.net_tx_mbps,
            online_clients=online_val,
        )
        try:
            self.store.insert_sample(sample)
        except Exception as exc:
            log.warning("metrics store insert failed: %s", exc)

        await self._evaluate_alerts(sample, bot, settings)

    async def run_poll_loop(
        self,
        panel: PanelClient,
        bot: Bot,
        settings: Settings,
    ) -> None:
        while True:
            await asyncio.sleep(POLL_INTERVAL_SEC)
            try:
                await self.poll_once(panel, bot, settings)
            except Exception as exc:
                log.warning("monitor poll iteration failed: %s", exc)

    def reset_rule_state(self, metric: str) -> None:
        self._states.pop(metric, None)

    async def _evaluate_alerts(
        self,
        sample: SampleRow,
        bot: Bot,
        settings: Settings,
    ) -> None:
        if not settings.allowed_user_ids:
            return

        rules = self.store.list_rules()
        for rule in rules:
            state = self._states.setdefault(rule.metric, _RuleRuntime())
            if not rule.enabled:
                state.breach_streak = 0
                state.active = False
                continue

            value = self._extract_metric_value(sample, rule.metric)
            if value is None:
                continue

            breached, recovered = self._check_thresholds(rule, value)

            if breached:
                state.breach_streak += 1
                if state.breach_streak >= max(1, rule.sustain_checks) and not state.active:
                    state.active = True
                    text = self._format_alert_message(rule, value, sample, recovered=False)
                    await self._broadcast(bot, settings, text)
            else:
                state.breach_streak = 0
                if state.active and recovered:
                    state.active = False
                    text = self._format_alert_message(rule, value, sample, recovered=True)
                    await self._broadcast(bot, settings, text)

    @staticmethod
    def _extract_metric_value(sample: SampleRow, metric: str) -> float | None:
        if metric == "cpu":
            return sample.cpu_pct
        if metric == "ram":
            return sample.ram_pct
        if metric == "disk":
            return sample.disk_pct
        if metric == "net":
            return round(sample.net_rx_mbps + sample.net_tx_mbps, 2)
        if metric == "online_min":
            return float(sample.online_clients) if sample.online_clients is not None else None
        return None

    @staticmethod
    def _check_thresholds(rule: AlertRule, value: float) -> tuple[bool, bool]:
        if rule.metric == "online_min":
            breached = value < rule.threshold
            recovered = value >= rule.threshold
            return breached, recovered
        breached = value >= rule.threshold
        recovery_level = rule.threshold * (1.0 - RECOVERY_HYSTERESIS_RATIO)
        recovered = value <= recovery_level
        return breached, recovered

    @staticmethod
    def _format_alert_message(
        rule: AlertRule,
        value: float,
        sample: SampleRow,
        *,
        recovered: bool,
    ) -> str:
        meta = ALERT_META.get(rule.metric, {"title": rule.metric, "unit": "", "op": "≥"})
        title = meta["title"]
        unit = meta["unit"]

        if rule.metric == "online_min":
            val_str = f"{int(value)}"
            thr_str = f"{int(rule.threshold)}"
            if not recovered:
                return (
                    f"⚠️ <b>Алерт: {title}</b>\n"
                    f"Онлайн упал до <b>{val_str}</b> (порог: &lt; {thr_str}).\n"
                    "Возможны проблемы у пользователей с подключением к VPN."
                )
            return (
                f"✅ <b>Восстановлено: {title}</b>\n"
                f"Онлайн снова <b>{val_str}</b> (порог: {thr_str})."
            )

        suffix = f" {unit}" if unit and unit != "%" else unit
        extra = ""
        if rule.metric == "ram":
            extra = f" ({sample.ram_used_mb}/{sample.ram_total_mb} МБ)"
        elif rule.metric == "disk":
            extra = f" ({sample.disk_used_gb:.1f}/{sample.disk_total_gb:.1f} ГБ)"
        elif rule.metric == "net":
            extra = f" (↓ {sample.net_rx_mbps:.1f} / ↑ {sample.net_tx_mbps:.1f} Мбит/с)"

        if not recovered:
            return (
                f"⚠️ <b>Алерт: {title}</b>\n"
                f"Текущее значение: <b>{value:g}{suffix}</b>{extra}\n"
                f"Порог: ≥ {rule.threshold:g}{suffix}"
            )
        return (
            f"✅ <b>Восстановлено: {title}</b>\n"
            f"Значение вернулось в норму: <b>{value:g}{suffix}</b>{extra} "
            f"(порог: {rule.threshold:g}{suffix})."
        )

    @staticmethod
    async def _broadcast(bot: Bot, settings: Settings, text: str) -> None:
        for user_id in settings.allowed_user_ids:
            try:
                await bot.send_message(user_id, text)
            except Exception as exc:
                log.warning("alert send to %s failed: %s", user_id, exc)

    def format_status_text(self) -> str:
        snap = self.latest_host
        online_count, online_avail = self.online_cache.snapshot()
        online_str = "—" if not online_avail or online_count is None else str(online_count)

        if snap is None:
            return (
                "📊 <b>Мониторинг сервера</b>\n\n"
                "Данные ещё собираются, обновите через пару секунд.\n"
                f"Онлайн клиентов 🟢: <b>{online_str}</b>"
            )

        rules = self.store.list_rules()
        active_alerts = sum(1 for r in rules if r.enabled)

        return (
            "📊 <b>Мониторинг сервера</b>\n\n"
            f"🖥 <b>CPU:</b> {snap.cpu_pct:.1f}% "
            f"(LA: {snap.load_1:.2f} / {snap.load_5:.2f} / {snap.load_15:.2f})\n"
            f"🧠 <b>RAM:</b> {snap.ram_pct:.1f}% "
            f"({snap.ram_used_mb} / {snap.ram_total_mb} МБ)\n"
            f"💾 <b>Диск (/):</b> {snap.disk_pct:.1f}% "
            f"({snap.disk_used_gb:.1f} / {snap.disk_total_gb:.1f} ГБ)\n"
            f"🌐 <b>Сеть:</b> ↓ {snap.net_rx_mbps:.2f} / ↑ {snap.net_tx_mbps:.2f} Мбит/с\n"
            f"🟢 <b>Онлайн VPN:</b> {online_str}\n"
            f"⏱ <b>Uptime:</b> {format_uptime(snap.uptime_sec)}\n\n"
            f"🔔 Активных правил алертов: <b>{active_alerts}/{len(rules)}</b>"
        )

    def format_alerts_text(self) -> str:
        rules = self.store.list_rules()
        lines = [
            "🔔 <b>Настройка алертов</b>",
            "Нажмите на правило, чтобы включить/выключить его или изменить порог:\n",
        ]
        for rule in rules:
            meta = ALERT_META.get(rule.metric, {"title": rule.metric, "unit": "", "op": "≥"})
            icon = "🟢" if rule.enabled else "⚪"
            status = "ВКЛ" if rule.enabled else "ВЫКЛ"
            unit = meta["unit"]
            suffix = f" {unit}" if unit and unit != "%" else unit
            thr_str = f"{int(rule.threshold)}" if rule.metric == "online_min" else f"{rule.threshold:g}"
            sustain = f" ({rule.sustain_checks} мин подряд)" if rule.sustain_checks > 1 else ""
            op_html = html.escape(meta["op"])
            lines.append(
                f"{icon} <b>{meta['title']}</b>: {status} · {op_html} {thr_str}{suffix}{sustain}"
            )
        return "\n".join(lines)

    async def build_chart_png(self, metric: str, period_key: str) -> bytes:
        label, period_sec = PERIODS.get(period_key, PERIODS["24h"])
        since_ts = int(time.time()) - period_sec
        samples = self.store.get_samples(since_ts)
        thresholds: dict[str, float | None] = {}
        for rule in self.store.list_rules():
            thresholds[rule.metric] = rule.threshold if rule.enabled else None
        return await asyncio.to_thread(
            render_chart, samples, metric, label, period_sec, thresholds
        )
