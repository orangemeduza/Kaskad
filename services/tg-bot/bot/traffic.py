import re

_UNIT_MULTIPLIERS = {
    "b": 1,
    "kb": 1024,
    "kib": 1024,
    "mb": 1024**2,
    "mib": 1024**2,
    "gb": 1024**3,
    "gib": 1024**3,
    "tb": 1024**4,
    "tib": 1024**4,
}


def parse_traffic_field(value: str) -> int:
    cleaned = (value or "").strip().lower()
    if not cleaned:
        return 0
    match = re.search(
        r"([\d.]+)\s*(b|kb|kib|mb|mib|gb|gib|tb|tib)\b",
        cleaned,
    )
    if not match:
        return 0
    amount = float(match.group(1))
    unit = match.group(2)
    return int(amount * _UNIT_MULTIPLIERS[unit])


def format_bytes_total(total_bytes: int) -> str:
    if total_bytes < 0:
        total_bytes = 0
    gib = 1024**3
    if total_bytes >= gib:
        value = total_bytes / gib
        if value >= 100:
            return f"{value:.0f} ГБ"
        if value >= 10:
            return f"{value:.1f} ГБ"
        return f"{value:.2f} ГБ"
    mib = 1024**2
    if total_bytes >= mib:
        value = total_bytes / mib
        if value >= 100:
            return f"{value:.0f} МБ"
        if value >= 10:
            return f"{value:.1f} МБ"
        return f"{value:.2f} МБ"
    if total_bytes >= 1024:
        return f"{total_bytes / 1024:.1f} КБ"
    return f"{total_bytes} Б"


def client_is_online(peer: dict | None, status: str) -> bool:
    if (status or "").lower() == "suspended":
        return False
    if not peer:
        return False
    return bool(peer.get("online"))


def format_peer_traffic(peer: dict | None) -> str:
    data = peer or {}
    received = format_bytes_total(parse_traffic_field(str(data.get("received") or "")))
    sent = format_bytes_total(parse_traffic_field(str(data.get("sent") or "")))
    return f"↓{received} ↑{sent}"
