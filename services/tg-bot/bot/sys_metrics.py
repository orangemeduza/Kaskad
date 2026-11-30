from __future__ import annotations

import logging
import os
import time
from dataclasses import dataclass

log = logging.getLogger(__name__)

HOST_ROOT_PATH = "/host-root"
HOST_NET_DEV_PATH = "/proc/1/net/dev"
FALLBACK_NET_DEV_PATH = "/proc/net/dev"

_VIRTUAL_IFACE_PREFIXES = (
    "lo",
    "docker",
    "br-",
    "veth",
    "wg",
    "awg",
    "tun",
    "tap",
    "virbr",
    "tailscale",
    "sing",
    "dummy",
    "sit",
    "ip6tnl",
)


@dataclass(frozen=True)
class HostSnapshot:
    ts: int
    cpu_pct: float
    load_1: float
    load_5: float
    load_15: float
    ram_pct: float
    ram_used_mb: int
    ram_total_mb: int
    disk_pct: float
    disk_used_gb: float
    disk_total_gb: float
    net_rx_mbps: float
    net_tx_mbps: float
    uptime_sec: int


def _read_cpu_times() -> tuple[int, int] | None:
    """Возвращает (idle_ticks, total_ticks) из /proc/stat."""
    try:
        with open("/proc/stat", "r", encoding="utf-8") as fh:
            line = fh.readline()
    except OSError:
        return None
    parts = line.split()
    if len(parts) < 5 or parts[0] != "cpu":
        return None
    values = [int(x) for x in parts[1:]]
    idle = values[3] + (values[4] if len(values) > 4 else 0)
    total = sum(values)
    return idle, total


def _read_meminfo() -> tuple[float, int, int]:
    """Возвращает (ram_pct, used_mb, total_mb) из /proc/meminfo."""
    info: dict[str, int] = {}
    try:
        with open("/proc/meminfo", "r", encoding="utf-8") as fh:
            for line in fh:
                if ":" not in line:
                    continue
                key, rest = line.split(":", 1)
                if key in ("MemTotal", "MemAvailable", "MemFree", "Buffers", "Cached"):
                    fields = rest.strip().split()
                    if fields and fields[0].isdigit():
                        info[key] = int(fields[0])
    except OSError:
        return 0.0, 0, 0

    total_kb = info.get("MemTotal", 0)
    if total_kb <= 0:
        return 0.0, 0, 0
    avail_kb = info.get("MemAvailable")
    if avail_kb is None:
        avail_kb = info.get("MemFree", 0) + info.get("Buffers", 0) + info.get("Cached", 0)
    used_kb = max(0, total_kb - avail_kb)
    pct = round(100.0 * used_kb / total_kb, 1)
    return pct, round(used_kb / 1024), round(total_kb / 1024)


def _read_disk_usage() -> tuple[float, float, float]:
    """Возвращает (disk_pct, used_gb, total_gb) для корневого раздела хоста."""
    path = HOST_ROOT_PATH if os.path.isdir(HOST_ROOT_PATH) else "/"
    try:
        st = os.statvfs(path)
    except (OSError, AttributeError):
        return 0.0, 0.0, 0.0
    total = st.f_blocks * st.f_frsize
    if total <= 0:
        return 0.0, 0.0, 0.0
    free_all = st.f_bfree * st.f_frsize
    avail = st.f_bavail * st.f_frsize
    used = max(0, total - free_all)
    # Как в df: процент считается от used + avail (без учёта root-резерва)
    denom = used + avail
    pct = round(100.0 * used / denom, 1) if denom > 0 else 0.0
    gib = 1024 ** 3
    return pct, round(used / gib, 2), round(total / gib, 2)


def _read_loadavg() -> tuple[float, float, float]:
    try:
        with open("/proc/loadavg", "r", encoding="utf-8") as fh:
            parts = fh.read().split()
        if len(parts) >= 3:
            return float(parts[0]), float(parts[1]), float(parts[2])
    except (OSError, ValueError):
        pass
    return 0.0, 0.0, 0.0


def _read_uptime() -> int:
    try:
        with open("/proc/uptime", "r", encoding="utf-8") as fh:
            first = fh.read().split()[0]
        return int(float(first))
    except (OSError, ValueError, IndexError):
        return 0


def _is_virtual_iface(name: str) -> bool:
    return any(name == prefix or name.startswith(prefix) for prefix in _VIRTUAL_IFACE_PREFIXES)


def _read_net_bytes() -> tuple[int, int] | None:
    """Суммирует (rx_bytes, tx_bytes) по физическим сетевым интерфейсам хоста."""
    path = HOST_NET_DEV_PATH if os.path.exists(HOST_NET_DEV_PATH) else FALLBACK_NET_DEV_PATH
    try:
        with open(path, "r", encoding="utf-8") as fh:
            lines = fh.readlines()
    except OSError:
        return None

    phys_rx = 0
    phys_tx = 0
    phys_count = 0
    fallback_rx = 0
    fallback_tx = 0

    for line in lines[2:]:
        if ":" not in line:
            continue
        iface, data = line.split(":", 1)
        iface = iface.strip()
        cols = data.split()
        if len(cols) < 10:
            continue
        try:
            rx = int(cols[0])
            tx = int(cols[8])
        except ValueError:
            continue

        if iface != "lo":
            fallback_rx += rx
            fallback_tx += tx
        if not _is_virtual_iface(iface):
            phys_rx += rx
            phys_tx += tx
            phys_count += 1

    if phys_count > 0:
        return phys_rx, phys_tx
    return fallback_rx, fallback_tx


class HostMetricsCollector:
    """Собирает метрики Linux-хоста без внешних зависимостей (только /proc и statvfs)."""

    def __init__(self) -> None:
        self._prev_cpu: tuple[int, int] | None = None
        self._prev_net: tuple[int, int] | None = None
        self._prev_net_ts: float | None = None

    def prime(self) -> None:
        """Снимает базовую точку счётчиков, чтобы первый опрос сразу дал точные дельты."""
        self._prev_cpu = _read_cpu_times()
        self._prev_net = _read_net_bytes()
        self._prev_net_ts = time.monotonic()

    def collect(self) -> HostSnapshot:
        now_ts = int(time.time())
        now_mono = time.monotonic()

        # CPU %
        cpu_pct = 0.0
        cur_cpu = _read_cpu_times()
        if cur_cpu is not None and self._prev_cpu is not None:
            d_idle = cur_cpu[0] - self._prev_cpu[0]
            d_total = cur_cpu[1] - self._prev_cpu[1]
            if d_total > 0:
                cpu_pct = round(max(0.0, min(100.0, 100.0 * (1.0 - d_idle / d_total))), 1)
        self._prev_cpu = cur_cpu

        # Network Mbps
        rx_mbps = 0.0
        tx_mbps = 0.0
        cur_net = _read_net_bytes()
        if (
            cur_net is not None
            and self._prev_net is not None
            and self._prev_net_ts is not None
        ):
            dt = now_mono - self._prev_net_ts
            if dt > 0.1:
                d_rx = max(0, cur_net[0] - self._prev_net[0])
                d_tx = max(0, cur_net[1] - self._prev_net[1])
                rx_mbps = round((d_rx * 8.0) / (dt * 1_000_000.0), 2)
                tx_mbps = round((d_tx * 8.0) / (dt * 1_000_000.0), 2)
        self._prev_net = cur_net
        self._prev_net_ts = now_mono

        ram_pct, ram_used_mb, ram_total_mb = _read_meminfo()
        disk_pct, disk_used_gb, disk_total_gb = _read_disk_usage()
        load_1, load_5, load_15 = _read_loadavg()
        uptime_sec = _read_uptime()

        return HostSnapshot(
            ts=now_ts,
            cpu_pct=cpu_pct,
            load_1=load_1,
            load_5=load_5,
            load_15=load_15,
            ram_pct=ram_pct,
            ram_used_mb=ram_used_mb,
            ram_total_mb=ram_total_mb,
            disk_pct=disk_pct,
            disk_used_gb=disk_used_gb,
            disk_total_gb=disk_total_gb,
            net_rx_mbps=rx_mbps,
            net_tx_mbps=tx_mbps,
            uptime_sec=uptime_sec,
        )


def format_uptime(seconds: int) -> str:
    if seconds <= 0:
        return "—"
    days, rem = divmod(seconds, 86400)
    hours, rem = divmod(rem, 3600)
    mins = rem // 60
    parts: list[str] = []
    if days:
        parts.append(f"{days}д")
    if hours or days:
        parts.append(f"{hours}ч")
    parts.append(f"{mins}м")
    return " ".join(parts)
