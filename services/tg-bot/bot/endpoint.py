import base64
import ipaddress
import json
import re
import struct
import zlib

from bot.wg_pubkey import wg_public_key as _wg_public_key

_ENDPOINT_LINE = re.compile(r"^(?P<prefix>\s*Endpoint\s*=\s*)(?P<value>\S+)", re.MULTILINE)
_COMMENT_ENDPOINT = re.compile(r"^(?P<prefix>#\s*Server Endpoint:\s*)(?P<value>\S+)", re.MULTILINE)


def parse_endpoint_override(value: str) -> tuple[str, str | None]:
    """Разбирает CLIENT_ENDPOINT на (host, port_override).

    Поддерживает:
      - domain.com / 1.2.3.4             -> ('domain.com', None)
      - domain.com:55555 / 1.2.3.4:55555 -> ('1.2.3.4', '55555')
      - [2001:db8::1]                    -> ('2001:db8::1', None)
      - [2001:db8::1]:55555              -> ('2001:db8::1', '55555')
      - 2001:db8::1                      -> ('2001:db8::1', None)
    """
    text = value.strip()
    if not text:
        return "", None
    if "://" in text:
        text = text.split("://", 1)[1]
    text = text.split("/", 1)[0].strip()
    if not text:
        return "", None

    if text.startswith("["):
        if "]:" in text:
            host, port_part = text[1:].split("]:", 1)
            if _is_valid_port(port_part):
                return host.strip(), port_part
            return host.strip(), None
        if text.endswith("]"):
            return text[1:-1].strip(), None

    # Нескобочный IPv6 (2+ двоеточия)
    if text.count(":") > 1:
        return text, None

    if ":" in text:
        host, port_part = text.rsplit(":", 1)
        if _is_valid_port(port_part):
            return host.strip(), port_part
        return host.strip(), None

    return text, None


def _is_valid_port(port_str: str) -> bool:
    return port_str.isdigit() and 1 <= int(port_str) <= 65535


def normalize_endpoint(value: str) -> str:
    host, _ = parse_endpoint_override(value)
    return host


def _extract_existing_port(raw_endpoint: str) -> str | None:
    text = raw_endpoint.strip()
    if text.startswith("[") and "]:" in text:
        port = text.rsplit("]:", 1)[1]
        return port if _is_valid_port(port) else None
    if text.count(":") == 1:
        port = text.rsplit(":", 1)[1]
        return port if _is_valid_port(port) else None
    return None


def _format_host_port(host: str, port: str | None) -> str:
    is_ipv6 = ":" in host and not host.startswith("[")
    if port:
        return f"[{host}]:{port}" if is_ipv6 else f"{host}:{port}"
    return f"[{host}]" if is_ipv6 else host


def rewrite_conf(config: str, endpoint: str) -> str:
    host, port_override = parse_endpoint_override(endpoint)
    if not host:
        return config

    def _swap(match: re.Match[str]) -> str:
        current = match.group("value")
        cur_port = _extract_existing_port(current)
        final_port = port_override or cur_port
        return f"{match.group('prefix')}{_format_host_port(host, final_port)}"

    updated = _ENDPOINT_LINE.sub(_swap, config, count=1)
    return _COMMENT_ENDPOINT.sub(_swap, updated, count=1)


_AWG_INTERFACE_KEYS = (
    "DisableCookies",
    "H1",
    "H2",
    "H3",
    "H4",
    "HeaderProtectionKey",
    "Jc",
    "Jmax",
    "Jmin",
    "RandomTrailers",
    "S1",
    "S2",
    "S3",
    "S4",
)


def build_vpn_url_from_conf(full_config: str, *, description: str = "") -> str:
    kv = _parse_wg_conf(full_config)
    if not kv.get("PrivateKey") or not kv.get("PublicKey"):
        raise ValueError("conf is missing WireGuard keys")

    host, port = _split_host_port(kv.get("Endpoint", ""))
    client_pub = _wg_public_key(kv["PrivateKey"])
    address = kv.get("Address", "")
    client_ip = address.split("/", 1)[0].strip()
    subnet_address, subnet_cidr = _guess_subnet(address)

    awg_fields = {key: kv[key] for key in _AWG_INTERFACE_KEYS if key in kv}
    allowed_ips = [part.strip() for part in kv.get("AllowedIPs", "").split(",") if part.strip()]

    last_config = {
        **awg_fields,
        "allowed_ips": allowed_ips,
        "clientId": client_pub,
        "client_ip": client_ip,
        "client_priv_key": kv["PrivateKey"],
        "client_pub_key": client_pub,
        "config": full_config.strip(),
        "hostName": host,
        "mtu": kv.get("MTU", "1280"),
        "persistent_keep_alive": kv.get("PersistentKeepalive", "25"),
        "port": int(port),
        "psk_key": kv.get("PresharedKey", ""),
        "server_pub_key": kv["PublicKey"],
    }

    is_v3 = "HeaderProtectionKey" in kv or "H1" in kv
    container = "amnezia-awg2" if is_v3 else "amnezia-awg"
    dns_parts = [part.strip() for part in kv.get("DNS", "").split(",") if part.strip()]

    document = {
        "containers": [
            {
                "awg": {
                    **awg_fields,
                    "last_config": json.dumps(last_config, separators=(",", ":"), ensure_ascii=False),
                    "port": port,
                    "protocol_version": "3.1" if is_v3 else "1.0",
                    "subnet_address": subnet_address,
                    "subnet_cidr": subnet_cidr,
                    "transport_proto": "udp",
                },
                "container": container,
            }
        ],
        "defaultContainer": container,
        "description": description or _conf_description(full_config),
        "hostName": host,
    }
    if dns_parts:
        document["dns1"] = dns_parts[0]
    if len(dns_parts) > 1:
        document["dns2"] = dns_parts[1]

    return _encode_vpn_payload(document)


def rewrite_vpn_url(vpn_url: str, endpoint: str) -> str:
    host, port_override = parse_endpoint_override(endpoint)
    if not host or not vpn_url.startswith("vpn://"):
        return vpn_url
    payload = vpn_url[len("vpn://") :]
    document = _decode_vpn_payload(payload)
    if not isinstance(document, dict):
        raise ValueError("vpn:// is not a JSON object")
    _replace_endpoint(document, host, port_override, endpoint)
    _sync_default_container(document)
    return _encode_vpn_payload(document)


def _replace_endpoint(
    node: object,
    host: str,
    port_override: str | None,
    raw_endpoint: str,
) -> None:
    if isinstance(node, dict):
        for key, value in list(node.items()):
            if key == "hostName" and isinstance(value, str):
                node[key] = host
            elif key == "port" and port_override is not None:
                node[key] = int(port_override) if isinstance(value, int) else port_override
            elif key == "last_config" and isinstance(value, str):
                try:
                    inner = json.loads(value)
                except json.JSONDecodeError:
                    continue
                _replace_endpoint(inner, host, port_override, raw_endpoint)
                config = inner.get("config")
                if isinstance(config, str):
                    inner["config"] = rewrite_conf(config, raw_endpoint)
                node[key] = json.dumps(inner, separators=(",", ":"), ensure_ascii=False)
            else:
                _replace_endpoint(value, host, port_override, raw_endpoint)
    elif isinstance(node, list):
        for item in node:
            _replace_endpoint(item, host, port_override, raw_endpoint)


def _sync_default_container(document: dict) -> None:
    containers = document.get("containers")
    if not isinstance(containers, list):
        return
    names = [
        item.get("container")
        for item in containers
        if isinstance(item, dict) and isinstance(item.get("container"), str)
    ]
    if len(names) == 1 and document.get("defaultContainer") != names[0]:
        document["defaultContainer"] = names[0]


def _decode_vpn_payload(payload: str) -> object:
    raw = _b64decode_bytes(payload)
    try:
        text = zlib.decompress(raw[4:]).decode("utf-8")
    except zlib.error:
        text = raw.decode("utf-8")
    return json.loads(text)


def _encode_vpn_payload(document: dict) -> str:
    raw = json.dumps(document, separators=(",", ":"), ensure_ascii=False).encode()
    compressed = struct.pack(">I", len(raw)) + zlib.compress(raw, 9)
    encoded = base64.urlsafe_b64encode(compressed).decode().rstrip("=")
    return "vpn://" + encoded


def _parse_wg_conf(config: str) -> dict[str, str]:
    values: dict[str, str] = {}
    for line in config.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#") or stripped.startswith("["):
            continue
        if "=" not in stripped:
            continue
        key, value = stripped.split("=", 1)
        values[key.strip()] = value.strip()
    return values


def _conf_description(config: str) -> str:
    server = ""
    client = ""
    for line in config.splitlines():
        text = line.strip()
        if text.startswith("# Server:"):
            server = text.removeprefix("# Server:").strip()
        elif text.startswith("# Client:"):
            client = text.removeprefix("# Client:").strip()
    if server and client:
        return f"{server} — {client}"
    return server or client


def _split_host_port(endpoint: str) -> tuple[str, str]:
    text = endpoint.strip()
    if not text:
        return "", "51820"
    if text.startswith("[") and "]:" in text:
        host, port = text[1:].split("]:", 1)
        return host, port or "51820"
    if text.count(":") > 1:
        return text.strip("[]"), "51820"
    if ":" in text:
        host, _, port = text.rpartition(":")
        return host, port or "51820"
    return text, "51820"


def _guess_subnet(address: str) -> tuple[str, str]:
    if "/" not in address:
        return "10.0.0.1", "24"
    iface = ipaddress.ip_interface(address)
    if iface.network.prefixlen >= 32:
        network = ipaddress.ip_network(f"{iface.ip}/24", strict=False)
    else:
        network = iface.network
    server = network.network_address + 1
    return str(server), str(network.prefixlen)


def _b64decode_bytes(payload: str) -> bytes:
    padded = payload + ("=" * (-len(payload) % 4))
    try:
        return base64.urlsafe_b64decode(padded)
    except Exception:
        return base64.b64decode(padded, validate=False)
