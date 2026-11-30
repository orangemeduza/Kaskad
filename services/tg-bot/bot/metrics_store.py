from __future__ import annotations

import logging
import os
import sqlite3
import time
from dataclasses import dataclass
from pathlib import Path

log = logging.getLogger(__name__)

RETENTION_DAYS = 7
PRUNE_INTERVAL_SEC = 3600

METRIC_ORDER = ("cpu", "ram", "disk", "net", "online_min")


@dataclass(frozen=True)
class SampleRow:
    ts: int
    cpu_pct: float
    ram_pct: float
    ram_used_mb: int
    ram_total_mb: int
    disk_pct: float
    disk_used_gb: float
    disk_total_gb: float
    net_rx_mbps: float
    net_tx_mbps: float
    online_clients: int | None


@dataclass(frozen=True)
class AlertRule:
    metric: str
    enabled: bool
    threshold: float
    sustain_checks: int


def _resolve_db_path() -> Path:
    configured = os.environ.get("METRICS_DB_PATH", "").strip()
    if configured:
        return Path(configured)
    default_dir = Path("/data")
    if default_dir.is_dir() and os.access(default_dir, os.W_OK):
        return default_dir / "metrics.db"
    return Path("data") / "metrics.db"


class MetricsStore:
    """Лёгкое SQLite-хранилище метрик (7 дней) и настраиваемых правил алертов."""

    def __init__(self, db_path: Path | None = None) -> None:
        self.db_path = db_path or _resolve_db_path()
        self.db_path.parent.mkdir(parents=True, exist_ok=True)
        self._conn = sqlite3.connect(str(self.db_path), check_same_thread=False)
        self._conn.execute("PRAGMA journal_mode=WAL")
        self._conn.execute("PRAGMA synchronous=NORMAL")
        self._conn.execute("PRAGMA busy_timeout=5000")
        self._last_prune_ts = 0

    def init_db(self, default_online_min: int | None = None) -> None:
        with self._conn:
            self._conn.execute(
                """
                CREATE TABLE IF NOT EXISTS samples (
                    ts INTEGER PRIMARY KEY,
                    cpu_pct REAL NOT NULL,
                    ram_pct REAL NOT NULL,
                    ram_used_mb INTEGER NOT NULL,
                    ram_total_mb INTEGER NOT NULL,
                    disk_pct REAL NOT NULL,
                    disk_used_gb REAL NOT NULL,
                    disk_total_gb REAL NOT NULL,
                    net_rx_mbps REAL NOT NULL,
                    net_tx_mbps REAL NOT NULL,
                    online_clients INTEGER
                )
                """
            )
            self._conn.execute(
                """
                CREATE TABLE IF NOT EXISTS alert_rules (
                    metric TEXT PRIMARY KEY,
                    enabled INTEGER NOT NULL,
                    threshold REAL NOT NULL,
                    sustain_checks INTEGER NOT NULL DEFAULT 1
                )
                """
            )

            defaults = [
                ("cpu", 1, 85.0, 3),
                ("ram", 1, 85.0, 3),
                ("disk", 1, 85.0, 1),
                ("net", 0, 100.0, 3),
                (
                    "online_min",
                    1 if default_online_min is not None else 0,
                    float(default_online_min if default_online_min is not None else 1),
                    1,
                ),
            ]
            self._conn.executemany(
                """
                INSERT OR IGNORE INTO alert_rules (metric, enabled, threshold, sustain_checks)
                VALUES (?, ?, ?, ?)
                """,
                defaults,
            )

    def insert_sample(self, sample: SampleRow) -> None:
        with self._conn:
            self._conn.execute(
                """
                INSERT OR REPLACE INTO samples (
                    ts, cpu_pct, ram_pct, ram_used_mb, ram_total_mb,
                    disk_pct, disk_used_gb, disk_total_gb,
                    net_rx_mbps, net_tx_mbps, online_clients
                ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                """,
                (
                    sample.ts,
                    sample.cpu_pct,
                    sample.ram_pct,
                    sample.ram_used_mb,
                    sample.ram_total_mb,
                    sample.disk_pct,
                    sample.disk_used_gb,
                    sample.disk_total_gb,
                    sample.net_rx_mbps,
                    sample.net_tx_mbps,
                    sample.online_clients,
                ),
            )
        self._maybe_prune()

    def _maybe_prune(self) -> None:
        now = int(time.time())
        if now - self._last_prune_ts < PRUNE_INTERVAL_SEC:
            return
        cutoff = now - RETENTION_DAYS * 86400
        with self._conn:
            self._conn.execute("DELETE FROM samples WHERE ts < ?", (cutoff,))
        self._last_prune_ts = now

    def get_samples(self, since_ts: int) -> list[SampleRow]:
        cur = self._conn.execute(
            """
            SELECT ts, cpu_pct, ram_pct, ram_used_mb, ram_total_mb,
                   disk_pct, disk_used_gb, disk_total_gb,
                   net_rx_mbps, net_tx_mbps, online_clients
            FROM samples
            WHERE ts >= ?
            ORDER BY ts ASC
            """,
            (since_ts,),
        )
        return [SampleRow(*row) for row in cur.fetchall()]

    def get_latest_sample(self) -> SampleRow | None:
        cur = self._conn.execute(
            """
            SELECT ts, cpu_pct, ram_pct, ram_used_mb, ram_total_mb,
                   disk_pct, disk_used_gb, disk_total_gb,
                   net_rx_mbps, net_tx_mbps, online_clients
            FROM samples
            ORDER BY ts DESC
            LIMIT 1
            """
        )
        row = cur.fetchone()
        return SampleRow(*row) if row else None

    def list_rules(self) -> list[AlertRule]:
        cur = self._conn.execute(
            "SELECT metric, enabled, threshold, sustain_checks FROM alert_rules"
        )
        by_name = {
            row[0]: AlertRule(
                metric=row[0],
                enabled=bool(row[1]),
                threshold=float(row[2]),
                sustain_checks=int(row[3]),
            )
            for row in cur.fetchall()
        }
        ordered: list[AlertRule] = []
        for name in METRIC_ORDER:
            if name in by_name:
                ordered.append(by_name[name])
        for name, rule in by_name.items():
            if name not in METRIC_ORDER:
                ordered.append(rule)
        return ordered

    def get_rule(self, metric: str) -> AlertRule | None:
        cur = self._conn.execute(
            "SELECT metric, enabled, threshold, sustain_checks FROM alert_rules WHERE metric = ?",
            (metric,),
        )
        row = cur.fetchone()
        if not row:
            return None
        return AlertRule(
            metric=row[0],
            enabled=bool(row[1]),
            threshold=float(row[2]),
            sustain_checks=int(row[3]),
        )

    def set_rule_enabled(self, metric: str, enabled: bool) -> AlertRule | None:
        with self._conn:
            self._conn.execute(
                "UPDATE alert_rules SET enabled = ? WHERE metric = ?",
                (1 if enabled else 0, metric),
            )
        return self.get_rule(metric)

    def set_rule_threshold(self, metric: str, threshold: float) -> AlertRule | None:
        with self._conn:
            self._conn.execute(
                "UPDATE alert_rules SET threshold = ? WHERE metric = ?",
                (float(threshold), metric),
            )
        return self.get_rule(metric)

    def close(self) -> None:
        try:
            self._conn.close()
        except Exception as exc:
            log.debug("sqlite close ignored: %s", exc)
