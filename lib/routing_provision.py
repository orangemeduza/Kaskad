#!/usr/bin/env python3
"""Provisioning helper for Kaskad S-UI + Cloudflare WARP + Proxy URI parsing."""

from __future__ import annotations

import argparse
import base64
import datetime as dt
import http.cookiejar
import json
import os
import secrets
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Any

try:
    from sui_routing_policy import (
        build_vpn_routing_sui_config,
        build_warp_google_endpoint,
        ensure_extra_warp_rules,
    )
except ImportError:
    from lib.sui_routing_policy import (  # type: ignore[no-redef]
        build_vpn_routing_sui_config,
        build_warp_google_endpoint,
        ensure_extra_warp_rules,
    )

try:
    from gemini_region_check import (
        GEMINI_URL,
        cmd_test_gemini_regions,
        curl_client_path,
        gemini_region_verdict,
        parse_gemini,
    )
except ImportError:
    from lib.gemini_region_check import (  # type: ignore[no-redef]
        GEMINI_URL,
        cmd_test_gemini_regions,
        curl_client_path,
        gemini_region_verdict,
        parse_gemini,
    )

CF_WARP_API_BASE = "https://api.cloudflareclient.com/v0a2158"
CF_DEFAULT_PUBKEY = "bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo="
CF_DEFAULT_HOST = "162.159.192.1"
CF_DEFAULT_PORT = 2408

SAGERNET_GEOSITE_BASE = "https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set"
SAGERNET_GEOIP_BASE = "https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set"

AI_RULE_SETS = [
    "geosite-openai",
    "geosite-anthropic",
    "geosite-google-gemini",
    "geosite-perplexity",
    "geosite-xai",
    "geosite-deepseek",
]

AI_DOMAIN_SUFFIXES = [
    "openai.com",
    "chatgpt.com",
    "oaistatic.com",
    "oaiusercontent.com",
    "sora.com",
    "anthropic.com",
    "claude.ai",
    "claudeusercontent.com",
    "gemini.google.com",
    "aistudio.google.com",
    "makersuite.google.com",
    "notebooklm.google.com",
    "perplexity.ai",
    "pplx.ai",
    "x.ai",
    "grok.com",
    "copilot.microsoft.com",
    "deepseek.com",
    "mistral.ai",
    "huggingface.co",
]

RU_GEO_RULE_SETS = [
    "geosite-category-ru",
    "geosite-category-gov-ru",
    "geosite-category-media-ru",
    "geoip-ru",
]

RU_DOMAIN_SUFFIXES = [
    "ru",
    "su",
    "xn--p1ai",       # .рф
    "xn--80adxhks",   # .москва
    "xn--p1acf",      # .рус
    "gosuslugi.ru",
    "sberbank.ru",
    "tbank.ru",
    "tinkoff.ru",
    "vtb.ru",
    "alfabank.ru",
    "nalog.ru",
    "mos.ru",
    "rzd.ru",
    "ozon.ru",
    "wb.ru",
    "wildberries.ru",
    "avito.ru",
    "kinopoisk.ru",
    "yandex.ru",
    "vk.com",
]


# ---------------------------------------------------------------------------
# Key-value .env helpers (matching lib/common.sh format without quotes)
# ---------------------------------------------------------------------------

def env_read_all(path: str) -> dict[str, str]:
    result: dict[str, str] = {}
    if not os.path.isfile(path):
        return result
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        for raw in f:
            line = raw.rstrip("\r\n")
            if not line or line.lstrip().startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            result[k] = v
    return result


def env_write_updates(path: str, updates: dict[str, str]) -> None:
    os.makedirs(os.path.dirname(os.path.abspath(path)), exist_ok=True)
    lines: list[str] = []
    if os.path.isfile(path):
        with open(path, "r", encoding="utf-8", errors="replace") as f:
            lines = [ln.rstrip("\r\n") for ln in f]

    written: set[str] = set()
    out: list[str] = []
    for line in lines:
        if "=" in line and not line.lstrip().startswith("#"):
            k, _ = line.split("=", 1)
            if k in updates:
                if k not in written:
                    out.append(f"{k}={updates[k]}")
                    written.add(k)
                continue
        out.append(line)

    for k, v in updates.items():
        if k not in written:
            out.append(f"{k}={v}")

    tmp_path = f"{path}.tmp.{os.getpid()}"
    with open(tmp_path, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(out) + "\n")
    os.chmod(tmp_path, 0o600)
    os.replace(tmp_path, path)


# ---------------------------------------------------------------------------
# X25519 WireGuard keypair generation (OpenSSL + pure-Python RFC 7748 fallback)
# ---------------------------------------------------------------------------

def _x25519_scalarmult_base_pure(priv32: bytes) -> bytes:
    p = (1 << 255) - 19
    a24 = 121665
    k_list = bytearray(priv32)
    k_list[0] &= 248
    k_list[31] &= 127
    k_list[31] |= 64
    k = int.from_bytes(k_list, "little")
    u = 9

    x_1 = u
    x_2 = 1
    z_2 = 0
    x_3 = u
    z_3 = 1
    swap = 0

    for t in range(254, -1, -1):
        k_t = (k >> t) & 1
        swap ^= k_t
        if swap:
            x_2, x_3 = x_3, x_2
            z_2, z_3 = z_3, z_2
        swap = k_t

        a = (x_2 + z_2) % p
        aa = (a * a) % p
        b = (x_2 - z_2) % p
        bb = (b * b) % p
        e = (aa - bb) % p
        c = (x_3 + z_3) % p
        d = (x_3 - z_3) % p
        da = (d * a) % p
        cb = (c * b) % p
        x_3 = pow(da + cb, 2, p)
        z_3 = (x_1 * pow(da - cb, 2, p)) % p
        x_2 = (aa * bb) % p
        z_2 = (e * (aa + a24 * e)) % p

    if swap:
        x_2, x_3 = x_3, x_2
        z_2, z_3 = z_3, z_2

    res = (x_2 * pow(z_2, p - 2, p)) % p
    return res.to_bytes(32, "little")


def generate_wg_keypair() -> tuple[str, str]:
    try:
        priv_der = subprocess.check_output(
            ["openssl", "genpkey", "-algorithm", "X25519", "-outform", "DER"],
            stderr=subprocess.DEVNULL,
            timeout=5,
        )
        pub_der = subprocess.check_output(
            ["openssl", "pkey", "-inform", "DER", "-pubout", "-outform", "DER"],
            input=priv_der,
            stderr=subprocess.DEVNULL,
            timeout=5,
        )
        if len(priv_der) >= 32 and len(pub_der) >= 32:
            priv_b64 = base64.b64encode(priv_der[-32:]).decode("ascii")
            pub_b64 = base64.b64encode(pub_der[-32:]).decode("ascii")
            return priv_b64, pub_b64
    except Exception:
        pass

    raw_priv = bytearray(secrets.token_bytes(32))
    raw_priv[0] &= 248
    raw_priv[31] &= 127
    raw_priv[31] |= 64
    raw_pub = _x25519_scalarmult_base_pure(bytes(raw_priv))
    return (
        base64.b64encode(bytes(raw_priv)).decode("ascii"),
        base64.b64encode(raw_pub).decode("ascii"),
    )


# ---------------------------------------------------------------------------
# Cloudflare WARP API registration & WARP+ license binding
# ---------------------------------------------------------------------------

def _cf_api_request(method: str, path: str, body: dict[str, Any] | None = None, token: str = "") -> dict[str, Any]:
    url = f"{CF_WARP_API_BASE}{path}"
    headers = {
        "User-Agent": "okhttp/3.12.1",
        "CF-Client-Version": "a-6.11-2223",
        "Accept": "application/json",
    }
    if token:
        headers["Authorization"] = f"Bearer {token}"

    data = None
    if body is not None:
        data = json.dumps(body).encode("utf-8")
        headers["Content-Type"] = "application/json; charset=UTF-8"

    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    with urllib.request.urlopen(req, timeout=20) as resp:
        raw = resp.read().decode("utf-8", errors="replace")
    parsed = json.loads(raw)
    if isinstance(parsed, dict) and "result" in parsed and isinstance(parsed["result"], dict):
        return parsed["result"]
    if isinstance(parsed, dict):
        return parsed
    raise RuntimeError(f"Неожиданный ответ Cloudflare WARP API: {raw[:200]}")


def _decode_client_id_reserved(client_id: str) -> list[int]:
    if not client_id:
        return [0, 0, 0]
    padded = client_id + "=" * ((4 - len(client_id) % 4) % 4)
    raw = base64.b64decode(padded)
    if len(raw) >= 3:
        return [int(raw[0]), int(raw[1]), int(raw[2])]
    return [0, 0, 0]


def _normalize_cidr(addr: str, default_prefix: int) -> str:
    addr = addr.strip()
    if not addr:
        return ""
    if "/" in addr:
        return addr
    return f"{addr}/{default_prefix}"


def cmd_warp_register(args: argparse.Namespace) -> int:
    env = env_read_all(args.env_file)
    has_existing = bool(env.get("WARP_PRIVATE_KEY") and env.get("WARP_ADDRESS_V4"))
    license_key = (args.license or "").strip()

    if has_existing and not args.force and not license_key:
        print(
            f"Используется существующий профиль WARP ({env.get('WARP_ADDRESS_V4')}, тип: {env.get('WARP_ACCOUNT_TYPE', 'free')})."
        )
        return 0

    need_new_reg = args.force or not has_existing or not env.get("WARP_DEVICE_ID") or not env.get("WARP_TOKEN")

    if need_new_reg:
        priv_key, pub_key = generate_wg_keypair()
        tos = dt.datetime.now(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
        reg_payload = {
            "key": pub_key,
            "install_id": "",
            "fcm_token": "",
            "tos": tos,
            "model": "PC",
            "serial_number": secrets.token_hex(8),
            "locale": "en_US",
        }
        try:
            reg_info = _cf_api_request("POST", "/reg", reg_payload)
        except urllib.error.HTTPError as exc:
            err_body = exc.read().decode("utf-8", errors="replace")
            print(f"Ошибка регистрации Cloudflare WARP (HTTP {exc.code}): {err_body[:300]}", file=sys.stderr)
            return 1
        except Exception as exc:
            print(f"Ошибка обращения к Cloudflare WARP API: {exc}", file=sys.stderr)
            return 1

        dev_id = str(reg_info.get("id") or "")
        api_token = str(reg_info.get("token") or "")
    else:
        priv_key = env["WARP_PRIVATE_KEY"]
        dev_id = env["WARP_DEVICE_ID"]
        api_token = env["WARP_TOKEN"]
        reg_info = _cf_api_request("GET", f"/reg/{dev_id}", token=api_token)

    if license_key:
        try:
            _cf_api_request(
                "PUT",
                f"/reg/{dev_id}/account",
                body={"license": license_key},
                token=api_token,
            )
            reg_info = _cf_api_request("GET", f"/reg/{dev_id}", token=api_token)
        except urllib.error.HTTPError as exc:
            err_body = exc.read().decode("utf-8", errors="replace")
            print(
                f"Предупреждение: не удалось применить ключ WARP+ (HTTP {exc.code}): {err_body[:240]}. Продолжаю с базовым WARP.",
                file=sys.stderr,
            )
            license_key = ""
        except Exception as exc:
            print(f"Предупреждение: ошибка привязки ключа WARP+: {exc}", file=sys.stderr)
            license_key = ""

    cfg = reg_info.get("config") or {}
    iface_addrs = (cfg.get("interface") or {}).get("addresses") or {}
    v4 = _normalize_cidr(str(iface_addrs.get("v4") or "172.16.0.2"), 32)
    v6 = _normalize_cidr(str(iface_addrs.get("v6") or ""), 128)
    reserved = _decode_client_id_reserved(str(cfg.get("client_id") or ""))

    peers = cfg.get("peers") or []
    peer0 = peers[0] if peers and isinstance(peers[0], dict) else {}
    peer_pub = str(peer0.get("public_key") or CF_DEFAULT_PUBKEY)
    ep_obj = peer0.get("endpoint") or {}
    ep_v4 = str(ep_obj.get("v4") or f"{CF_DEFAULT_HOST}:{CF_DEFAULT_PORT}")
    if ":" in ep_v4 and not ep_v4.startswith("["):
        ep_host, ep_port_s = ep_v4.rsplit(":", 1)
        ep_port = int(ep_port_s) if ep_port_s.isdigit() else 0
    else:
        ep_host, ep_port = ep_v4 or CF_DEFAULT_HOST, 0

    if ep_port <= 0:
        ports_list = [int(p) for p in (ep_obj.get("ports") or []) if str(p).isdigit() and int(p) > 0]
        if CF_DEFAULT_PORT in ports_list:
            ep_port = CF_DEFAULT_PORT
        elif ports_list:
            ep_port = ports_list[0]
        else:
            ep_port = CF_DEFAULT_PORT

    acct = reg_info.get("account") or {}
    acct_type = str(acct.get("account_type") or ("warp+" if acct.get("warp_plus") else "free"))

    updates = {
        "WARP_DEVICE_ID": dev_id,
        "WARP_TOKEN": api_token,
        "WARP_PRIVATE_KEY": priv_key,
        "WARP_PUBLIC_KEY": peer_pub,
        "WARP_ENDPOINT_HOST": ep_host,
        "WARP_ENDPOINT_PORT": str(ep_port),
        "WARP_ADDRESS_V4": v4,
        "WARP_ADDRESS_V6": v6,
        "WARP_RESERVED": ",".join(str(x) for x in reserved),
        "WARP_ACCOUNT_TYPE": acct_type,
    }
    if license_key:
        updates["WARP_LICENSE_KEY"] = license_key

    env_write_updates(args.env_file, updates)
    print(f"Профиль Cloudflare WARP готов: {v4} ({acct_type}), endpoint {ep_host}:{ep_port}, reserved={reserved}")
    return 0


# ---------------------------------------------------------------------------
# Proxy URI parser -> sing-box outbound JSON
# ---------------------------------------------------------------------------

def _b64_decode_loose(data: str) -> bytes:
    s = data.strip().replace("-", "+").replace("_", "/")
    s += "=" * ((4 - len(s) % 4) % 4)
    return base64.b64decode(s)


def _apply_tls_and_transport(
    outbound: dict[str, Any],
    qs: dict[str, list[str]],
    default_sni: str,
    force_tls: bool = False,
) -> None:
    def q1(key: str, default: str = "") -> str:
        vals = qs.get(key)
        return vals[0] if vals else default

    security = q1("security", "tls" if force_tls else "none").lower()
    if security in ("tls", "reality") or force_tls:
        sni = q1("sni") or q1("peer") or default_sni
        insecure = q1("allowInsecure", q1("insecure", "0")).lower() in ("1", "true", "yes")
        tls_obj: dict[str, Any] = {
            "enabled": True,
            "server_name": sni,
            "insecure": insecure,
        }
        alpn_raw = q1("alpn")
        if alpn_raw:
            tls_obj["alpn"] = [x.strip() for x in urllib.parse.unquote(alpn_raw).split(",") if x.strip()]

        fp = q1("fp")
        if fp or security == "reality":
            tls_obj["utls"] = {"enabled": True, "fingerprint": fp or "chrome"}

        if security == "reality":
            tls_obj["reality"] = {
                "enabled": True,
                "public_key": q1("pbk"),
                "short_id": q1("sid"),
            }
        outbound["tls"] = tls_obj

    net_type = q1("type", "tcp").lower()
    if net_type == "ws":
        ws_headers: dict[str, str] = {}
        host_hdr = q1("host")
        if host_hdr:
            ws_headers["Host"] = host_hdr
        outbound["transport"] = {
            "type": "ws",
            "path": q1("path", "/"),
            **({"headers": ws_headers} if ws_headers else {}),
        }
    elif net_type == "grpc":
        outbound["transport"] = {
            "type": "grpc",
            "service_name": q1("serviceName", q1("path", "")),
        }
    elif net_type in ("httpupgrade", "h2", "http"):
        t_type = "httpupgrade" if net_type == "httpupgrade" else "http"
        tr: dict[str, Any] = {"type": t_type, "path": q1("path", "/")}
        host_hdr = q1("host")
        if host_hdr:
            tr["host"] = [host_hdr] if t_type == "http" else host_hdr
        outbound["transport"] = tr


def parse_proxy_uri(uri: str, tag: str = "proxy-ai") -> dict[str, Any]:
    raw = uri.strip()
    if not raw:
        raise ValueError("Пустая ссылка прокси.")

    # Поддержка краткой записи host:port или host:port:user:pass как SOCKS5
    if "://" not in raw:
        parts = raw.split(":")
        if len(parts) == 2 and parts[1].isdigit():
            return {
                "type": "socks",
                "tag": tag,
                "server": parts[0],
                "server_port": int(parts[1]),
                "version": "5",
            }
        if len(parts) == 4 and parts[1].isdigit():
            return {
                "type": "socks",
                "tag": tag,
                "server": parts[0],
                "server_port": int(parts[1]),
                "version": "5",
                "username": parts[2],
                "password": parts[3],
            }
        raise ValueError("Укажите ссылку со схемой (vless://, socks5://, http://, ss://, trojan://, hy2://, vmess://).")

    scheme = raw.split("://", 1)[0].lower()

    if scheme == "vmess":
        b64_part = raw.split("://", 1)[1].split("#", 1)[0]
        vm = json.loads(_b64_decode_loose(b64_part).decode("utf-8"))
        host = str(vm.get("add") or "")
        port = int(vm.get("port") or 443)
        uuid = str(vm.get("id") or "")
        aid = int(vm.get("aid") or 0)
        scy = str(vm.get("scy") or "auto")
        if not host or not uuid:
            raise ValueError("Некорректная ссылка vmess:// (отсутствует add или id).")
        out: dict[str, Any] = {
            "type": "vmess",
            "tag": tag,
            "server": host,
            "server_port": port,
            "uuid": uuid,
            "security": scy,
            "alter_id": aid,
        }
        qs_fake: dict[str, list[str]] = {
            "type": [str(vm.get("net") or "tcp")],
            "security": ["tls" if str(vm.get("tls") or "").lower() == "tls" else "none"],
            "sni": [str(vm.get("sni") or vm.get("host") or host)],
            "host": [str(vm.get("host") or "")],
            "path": [str(vm.get("path") or "/")],
            "fp": [str(vm.get("fp") or "")],
        }
        _apply_tls_and_transport(out, qs_fake, host)
        return out

    if scheme == "ss":
        body = raw[5:].split("#", 1)[0]
        if "@" not in body:
            decoded = _b64_decode_loose(body).decode("utf-8")
            raw_norm = "ss://" + decoded
        else:
            userinfo, hostpart = body.rsplit("@", 1)
            if ":" not in urllib.parse.unquote(userinfo):
                userinfo_dec = _b64_decode_loose(userinfo).decode("utf-8")
                method, password = userinfo_dec.split(":", 1)
                raw_norm = f"ss://{urllib.parse.quote(method)}:{urllib.parse.quote(password)}@{hostpart}"
            else:
                raw_norm = "ss://" + body
        u = urllib.parse.urlsplit(raw_norm)
        if not u.hostname or not u.port or not u.username:
            raise ValueError("Некорректная ссылка Shadowsocks (ss://).")
        return {
            "type": "shadowsocks",
            "tag": tag,
            "server": u.hostname,
            "server_port": int(u.port),
            "method": urllib.parse.unquote(u.username),
            "password": urllib.parse.unquote(u.password or ""),
        }

    u = urllib.parse.urlsplit(raw)
    if not u.hostname or not u.port:
        raise ValueError(f"В ссылке {scheme}:// не указан сервер или порт.")

    host = u.hostname
    port = int(u.port)
    user = urllib.parse.unquote(u.username or "")
    pwd = urllib.parse.unquote(u.password or "")
    qs = urllib.parse.parse_qs(u.query, keep_blank_values=False)

    if scheme in ("socks", "socks5", "socks5h"):
        out = {
            "type": "socks",
            "tag": tag,
            "server": host,
            "server_port": port,
            "version": "5",
        }
        if user:
            out["username"] = user
            out["password"] = pwd
        return out

    if scheme in ("http", "https"):
        out = {
            "type": "http",
            "tag": tag,
            "server": host,
            "server_port": port,
        }
        if user:
            out["username"] = user
            out["password"] = pwd
        if scheme == "https":
            out["tls"] = {"enabled": True, "server_name": host}
        return out

    if scheme == "vless":
        if not user:
            raise ValueError("В ссылке vless:// отсутствует UUID пользователя.")
        out = {
            "type": "vless",
            "tag": tag,
            "server": host,
            "server_port": port,
            "uuid": user,
            "packet_encoding": "xudp",
        }
        flow = (qs.get("flow") or [""])[0]
        if flow:
            out["flow"] = flow
        _apply_tls_and_transport(out, qs, host)
        return out

    if scheme == "trojan":
        if not user:
            raise ValueError("В ссылке trojan:// отсутствует пароль.")
        out = {
            "type": "trojan",
            "tag": tag,
            "server": host,
            "server_port": port,
            "password": user,
        }
        _apply_tls_and_transport(out, qs, host, force_tls=True)
        return out

    if scheme in ("hy2", "hysteria2"):
        auth_pw = f"{user}:{pwd}" if pwd else user
        sni = (qs.get("sni") or [host])[0]
        insecure = (qs.get("insecure") or qs.get("allowInsecure") or ["0"])[0].lower() in ("1", "true", "yes")
        out = {
            "type": "hysteria2",
            "tag": tag,
            "server": host,
            "server_port": port,
            "password": auth_pw,
            "tls": {
                "enabled": True,
                "server_name": sni,
                "insecure": insecure,
            },
        }
        obfs = (qs.get("obfs") or [""])[0]
        if obfs == "salamander":
            out["obfs"] = {
                "type": "salamander",
                "password": (qs.get("obfs-password") or [""])[0],
            }
        return out

    raise ValueError(
        f"Неподдерживаемая схема '{scheme}://'. Поддерживаются: vless, socks5, http, https, ss, trojan, hy2, vmess."
    )


# ---------------------------------------------------------------------------
# S-UI Panel API Client (/api/login -> /api/load -> /api/save)
# ---------------------------------------------------------------------------

class SuiClient:
    def __init__(self, base_url: str, username: str, password: str) -> None:
        # base_url example: http://172.28.200.20:2095/app/
        self.base_url = base_url.rstrip("/") + "/"
        parsed = urllib.parse.urlsplit(self.base_url)
        self.origin = f"{parsed.scheme}://{parsed.netloc}"
        self.username = username
        self.password = password
        self.jar = http.cookiejar.CookieJar()
        self.opener = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(self.jar))

    def _req(self, method: str, rel_path: str, form: dict[str, str] | None = None) -> dict[str, Any]:
        url = urllib.parse.urljoin(self.base_url, rel_path.lstrip("/"))
        headers = {
            "Origin": self.origin,
            "Referer": self.base_url,
            "Accept": "application/json",
        }
        data = None
        if form is not None:
            data = urllib.parse.urlencode(form).encode("utf-8")
            headers["Content-Type"] = "application/x-www-form-urlencoded; charset=UTF-8"

        req = urllib.request.Request(url, data=data, headers=headers, method=method)
        with self.opener.open(req, timeout=25) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
        obj = json.loads(raw)
        if not isinstance(obj, dict):
            raise RuntimeError(f"Некорректный JSON от S-UI ({rel_path}): {raw[:200]}")
        if not obj.get("success", False):
            raise RuntimeError(f"S-UI отклонил запрос ({rel_path}): {obj.get('msg') or raw[:200]}")
        return obj

    def wait_and_login(self, retries: int = 25, delay: float = 1.0) -> None:
        last_err: Exception | None = None
        for _ in range(retries):
            try:
                self._req("POST", "api/login", {"user": self.username, "pass": self.password})
                return
            except Exception as exc:
                last_err = exc
                time.sleep(delay)
        raise RuntimeError(f"Не удалось войти в API S-UI ({self.base_url}): {last_err}")

    def load_all(self) -> dict[str, Any]:
        res = self._req("GET", "api/load")
        data = res.get("obj")
        return data if isinstance(data, dict) else {}

    def save(self, obj_type: str, action: str, payload: dict[str, Any] | str | int) -> dict[str, Any]:
        if action == "del":
            if isinstance(payload, dict) and "id" in payload:
                data = json.dumps(str(payload["id"]))
            else:
                data = json.dumps(str(payload))
        else:
            if not isinstance(payload, dict):
                raise TypeError("save(): для action != del ожидается dict")
            data = json.dumps(payload, ensure_ascii=False)
        return self._req(
            "POST",
            "api/save",
            {
                "object": obj_type,
                "action": action,
                "data": data,
            },
        )

    def restart_sb(self) -> None:
        try:
            self._req("POST", "api/restartSb", {})
        except Exception:
            pass

    def check_outbound(self, tag: str, link: str = "https://www.cloudflare.com/cdn-cgi/trace") -> dict[str, Any]:
        q = urllib.parse.urlencode({"tag": tag, "link": link})
        return self._req("GET", f"api/checkOutbound?{q}")

    def status(self) -> dict[str, Any]:
        res = self._req("GET", "api/status?r=full")
        obj = res.get("obj")
        return obj if isinstance(obj, dict) else {}


def _build_default_sui_config(ai_outbound_tag: str, ru_outbound_tag: str = "warp-out") -> dict[str, Any]:
    rule_sets: list[dict[str, Any]] = []
    for tag in RU_GEO_RULE_SETS:
        if tag.startswith("geoip-"):
            url = f"{SAGERNET_GEOIP_BASE}/{tag}.srs"
        else:
            url = f"{SAGERNET_GEOSITE_BASE}/{tag}.srs"
        rule_sets.append(
            {
                "tag": tag,
                "type": "remote",
                "format": "binary",
                "url": url,
                "update_interval": "24h",
            }
        )

    for tag in AI_RULE_SETS:
        rule_sets.append(
            {
                "tag": tag,
                "type": "remote",
                "format": "binary",
                "url": f"{SAGERNET_GEOSITE_BASE}/{tag}.srs",
                "update_interval": "24h",
            }
        )

    return {
        "log": {
            "level": "info",
            "timestamp": True,
        },
        "dns": {
            "servers": [
                {
                    "tag": "dns-direct",
                    "type": "https",
                    "server": "1.1.1.1",
                    "server_port": 443,
                    "path": "/dns-query",
                },
                {
                    "tag": "dns-ru",
                    "type": "https",
                    "server": "77.88.8.8",
                    "server_port": 443,
                    "path": "/dns-query",
                    "detour": ru_outbound_tag,
                },
            ],
            "rules": [
                {
                    "domain_suffix": ["ru", "su", "xn--p1ai", "xn--80adxhks", "xn--p1acf"],
                    "server": "dns-ru",
                },
                {
                    "rule_set": ["geosite-category-ru", "geosite-category-gov-ru", "geosite-category-media-ru"],
                    "server": "dns-ru",
                },
            ],
            "final": "dns-direct",
            "strategy": "ipv4_only",
        },
        "route": {
            "auto_detect_interface": True,
            "default_domain_resolver": "dns-direct",
            "rule_set": rule_sets,
            "rules": [
                {
                    "action": "sniff",
                },
                {
                    "protocol": ["dns"],
                    "action": "hijack-dns",
                },
                {
                    "action": "route",
                    "ip_is_private": True,
                    "outbound": "direct",
                },
                {
                    "action": "route",
                    "domain_suffix": AI_DOMAIN_SUFFIXES,
                    "outbound": ai_outbound_tag,
                },
                {
                    "action": "route",
                    "rule_set": AI_RULE_SETS,
                    "outbound": ai_outbound_tag,
                },
                {
                    "action": "route",
                    "domain_suffix": RU_DOMAIN_SUFFIXES,
                    "outbound": ru_outbound_tag,
                },
                {
                    "action": "route",
                    "rule_set": RU_GEO_RULE_SETS,
                    "outbound": ru_outbound_tag,
                },
            ],
            "final": "direct",
        },
        "experimental": {
            "cache_file": {
                "enabled": True,
                "path": "cache.db",
            }
        },
    }


def _find_by_tag(items: Any, tag: str) -> dict[str, Any] | None:
    if not isinstance(items, list):
        return None
    for item in items:
        if isinstance(item, dict) and item.get("tag") == tag:
            return item
    return None


def _upsert_object(client: SuiClient, obj_type: str, existing_list: Any, payload: dict[str, Any]) -> None:
    tag = str(payload["tag"])
    found = _find_by_tag(existing_list, tag)
    if found and "id" in found:
        merged = dict(payload)
        merged["id"] = found["id"]
        client.save(obj_type, "edit", merged)
    else:
        client.save(obj_type, "new", payload)


def _default_warp_google_env_file(routing_env_file: str) -> str:
    etc = os.path.dirname(os.path.abspath(routing_env_file))
    return os.path.join(etc, "warp-google.env")


def _docker_volume_mountpoint(volume_name: str) -> str:
    try:
        return subprocess.check_output(
            ["docker", "volume", "inspect", "-f", "{{ .Mountpoint }}", volume_name],
            text=True,
            stderr=subprocess.DEVNULL,
            timeout=15,
        ).strip()
    except Exception:
        return ""


def _kaskad_home() -> str:
    return os.environ.get("KASKAD_HOME", "/opt/kaskad")


def _config_is_uninitialized(cfg: dict[str, Any]) -> bool:
    route = cfg.get("route")
    if not isinstance(route, dict):
        return True
    rules = route.get("rules")
    if not isinstance(rules, list) or len(rules) <= 2:
        return True
    raw = json.dumps(cfg)
    return "warp-google" not in raw or "fakeip-google" not in raw


KASKAD_REQUIRED_OUTBOUND_TAGS = ("direct",)
KASKAD_REQUIRED_ENDPOINT_TAGS = ("warp-out", "warp-google")


def _sui_core_objects_missing(outbounds: Any, endpoints: Any) -> bool:
    for tag in KASKAD_REQUIRED_OUTBOUND_TAGS:
        if _find_by_tag(outbounds, tag) is None:
            return True
    for tag in KASKAD_REQUIRED_ENDPOINT_TAGS:
        if _find_by_tag(endpoints, tag) is None:
            return True
    return False


def _config_needs_kaskad_reapply(cfg: dict[str, Any], *, adguard_enabled: bool) -> bool:
    if not isinstance(cfg, dict) or _config_is_uninitialized(cfg):
        return True
    dns_raw = json.dumps(cfg.get("dns") or {})
    has_adguard_dns = '"tag": "adguard"' in dns_raw
    if adguard_enabled and not has_adguard_dns:
        return True
    if not adguard_enabled and has_adguard_dns:
        return True
    # Старая политика: detour direct на DNS до AGH — sing-box падает, если outbound direct удалили в UI S-UI.
    if has_adguard_dns and '"detour": "direct"' in dns_raw:
        return True
    return False


def _singbox_is_running(client: SuiClient) -> bool:
    try:
        st = client.status()
    except Exception:
        st = {}
    sb_info = st.get("singbox") if isinstance(st.get("singbox"), dict) else {}
    running_flag = sb_info.get("running")
    if running_flag is True:
        return True
    if running_flag is False:
        return False
    # S-UI 1.6.x иногда не отдаёт running — проверяем реальный dial через direct.
    try:
        res = client.check_outbound("direct", "https://www.cloudflare.com/cdn-cgi/trace")
        obj = res.get("obj") if isinstance(res.get("obj"), dict) else {}
        return bool(obj.get("OK"))
    except Exception:
        return False


def _save_routing_config_and_restart(client: SuiClient, cfg: dict[str, Any]) -> bool:
    client.save("config", "set", cfg)
    client.restart_sb()
    time.sleep(2.0)
    return _singbox_is_running(client)


def _adguard_dns_params(routing_env: dict[str, str], vpn_env: dict[str, str]) -> tuple[str | None, str | None, str]:
    """Возвращает (adguard_server_ip, awgnet_cidr, ru_dns_server_tag)."""
    enabled = str(routing_env.get("AGH_ENABLED", "0")).strip().lower() in ("1", "true", "yes", "on")
    if not enabled:
        return None, None, "cf-warp"

    server = (routing_env.get("AGH_SERVER") or "").strip()
    if not server:
        return None, None, "cf-warp"

    awgnet = (vpn_env.get("AWG_DOCKER_SUBNET") or "172.28.200.0/24").strip()
    ru_mode = (routing_env.get("AGH_RU_DNS") or "adguard").strip().lower()
    ru_tag = "adguard" if ru_mode in ("adguard", "agh", "1", "on", "yes", "true") else "cf-warp"
    return server, awgnet, ru_tag


def _patch_ai_outbound_in_existing_config(cfg: dict[str, Any], new_ai_tag: str) -> bool:
    route = cfg.get("route")
    if not isinstance(route, dict):
        return False
    rules = route.get("rules")
    if not isinstance(rules, list):
        return False

    changed = False
    for rule in rules:
        if not isinstance(rule, dict):
            continue
        rs = rule.get("rule_set")
        ds = rule.get("domain_suffix")
        is_ai_rule = (isinstance(rs, list) and "geosite-openai" in rs) or (
            isinstance(ds, list) and "chatgpt.com" in ds
        )
        if is_ai_rule and rule.get("outbound") != new_ai_tag:
            rule["outbound"] = new_ai_tag
            changed = True
    return changed


def cmd_provision_sui(args: argparse.Namespace) -> int:
    env = env_read_all(args.env_file)
    sui_url = args.sui_url
    user = env.get("SUI_USER", "admin")
    password = env.get("SUI_PLAIN_PASSWORD", "")
    if not password:
        print("В routing.env не задан SUI_PLAIN_PASSWORD.", file=sys.stderr)
        return 1

    # Проверяем наличие WARP-профиля (основной warp-out)
    if not env.get("WARP_PRIVATE_KEY"):
        rc = cmd_warp_register(
            argparse.Namespace(env_file=args.env_file, force=False, license=env.get("WARP_LICENSE_KEY", ""))
        )
        if rc != 0:
            return rc
        env = env_read_all(args.env_file)

    warp_google_env_file = (args.warp_google_env_file or "").strip() or _default_warp_google_env_file(args.env_file)
    google_env = env_read_all(warp_google_env_file)
    if not google_env.get("WARP_PRIVATE_KEY"):
        rc = cmd_warp_register(argparse.Namespace(env_file=warp_google_env_file, force=False, license=""))
        if rc != 0:
            return rc
        google_env = env_read_all(warp_google_env_file)
    if not google_env.get("WARP_GOOGLE_PEER_HOST"):
        env_write_updates(warp_google_env_file, {"WARP_GOOGLE_PEER_HOST": "188.114.99.1"})
        google_env = env_read_all(warp_google_env_file)

    db_mount = _docker_volume_mountpoint("kaskad_sui_db")
    if db_mount:
        ensure_extra_warp_rules(
            db_mount,
            os.path.join(_kaskad_home(), "templates", "routing", "extra-warp.json"),
        )

    reserved = [int(x) for x in env.get("WARP_RESERVED", "0,0,0").split(",") if x.strip().isdigit()]
    while len(reserved) < 3:
        reserved.append(0)
    reserved = reserved[:3]

    warp_addrs = [env.get("WARP_ADDRESS_V4", "172.16.0.2/32")]
    if env.get("WARP_ADDRESS_V6"):
        warp_addrs.append(env["WARP_ADDRESS_V6"])

    raw_warp_port = env.get("WARP_ENDPOINT_PORT", str(CF_DEFAULT_PORT)).strip()
    warp_port = int(raw_warp_port) if raw_warp_port.isdigit() and int(raw_warp_port) > 0 else CF_DEFAULT_PORT

    warp_endpoint_obj: dict[str, Any] = {
        "type": "wireguard",
        "tag": "warp-out",
        "system": False,
        "mtu": 1280,
        "address": warp_addrs,
        "private_key": env["WARP_PRIVATE_KEY"],
        "peers": [
            {
                "address": env.get("WARP_ENDPOINT_HOST", CF_DEFAULT_HOST),
                "port": warp_port,
                "public_key": env.get("WARP_PUBLIC_KEY", CF_DEFAULT_PUBKEY),
                "allowed_ips": ["0.0.0.0/0", "::/0"],
                "persistent_keepalive_interval": 25,
                "reserved": reserved,
            }
        ],
    }

    tun_inbound_obj: dict[str, Any] = {
        "type": "tun",
        "tag": "awg-tun-in",
        "interface_name": "sb-tun0",
        "address": ["198.18.0.1/30"],
        "mtu": 1400,
        "auto_route": True,
        "auto_redirect": True,
        "strict_route": False,
    }

    direct_outbound_obj: dict[str, Any] = {
        "type": "direct",
        "tag": "direct",
    }

    ai_proxy_uri = env.get("AI_PROXY_URI", "").strip()
    ai_outbound_obj: dict[str, Any] | None = None
    optional_ai_tag: str | None = None
    if ai_proxy_uri:
        ai_outbound_obj = parse_proxy_uri(ai_proxy_uri, tag="proxy-ai")
        optional_ai_tag = "proxy-ai"

    client = SuiClient(sui_url, user, password)
    client.wait_and_login()
    state = client.load_all()

    outbounds = state.get("outbounds") or []
    endpoints = state.get("endpoints") or []
    inbounds = state.get("inbounds") or []
    cur_cfg = state.get("config") or {}
    if isinstance(cur_cfg, str):
        try:
            cur_cfg = json.loads(cur_cfg)
        except Exception:
            cur_cfg = {}
    if not isinstance(cur_cfg, dict):
        cur_cfg = {}

    core_was_broken = _sui_core_objects_missing(outbounds, endpoints)

    # 1. Сохраняем outbounds (direct и опциональный proxy-ai)
    _upsert_object(client, "outbounds", outbounds, direct_outbound_obj)
    if ai_outbound_obj is not None:
        _upsert_object(client, "outbounds", outbounds, ai_outbound_obj)
    elif args.clear_proxy:
        old_proxy = _find_by_tag(outbounds, "proxy-ai")
        if old_proxy and "id" in old_proxy:
            client.save("outbounds", "del", {"id": old_proxy["id"]})

    # 2. Сохраняем endpoints Cloudflare WARP (warp-out + отдельный warp-google для Gemini)
    _upsert_object(client, "endpoints", endpoints, warp_endpoint_obj)
    warp_google_endpoint_obj = build_warp_google_endpoint(google_env)
    _upsert_object(client, "endpoints", endpoints, warp_google_endpoint_obj)

    # 3. Сохраняем TUN inbound для приёма трафика из amneziawg-ui
    # В S-UI повторный save("inbounds", "edit") для активного auto_redirect вызывает ошибку
    # "only one auto-redirect can be configured", поэтому не трогаем уже созданный awg-tun-in
    existing_tun = _find_by_tag(inbounds, "awg-tun-in")
    if existing_tun is None:
        client.save("inbounds", "new", tun_inbound_obj)

    # 4. Сохраняем или аккуратно обновляем конфиг маршрутизации и DNS
    block_doh = str(env.get("SUI_BLOCK_DOH_DOT", "0")).strip().lower() in ("1", "true", "yes", "on")
    vpn_env = env_read_all(os.path.join(os.path.dirname(os.path.abspath(args.env_file)), "vpn.env"))
    if not vpn_env.get("AWG_DOCKER_SUBNET"):
        vpn_env_path = "/etc/kaskad/vpn.env"
        if os.path.isfile(vpn_env_path):
            vpn_env = env_read_all(vpn_env_path)
    agh_server, awgnet_cidr, ru_dns_tag = _adguard_dns_params(env, vpn_env)

    adguard_enabled = bool(agh_server)
    force_dns_refresh = args.reset_rules or (
        adguard_enabled
        and not _config_is_uninitialized(cur_cfg)
        and json.dumps(cur_cfg.get("dns") or {}).find('"tag": "adguard"') < 0
    )

    needs_full_config = (
        args.reset_rules
        or force_dns_refresh
        or core_was_broken
        or _config_needs_kaskad_reapply(cur_cfg, adguard_enabled=adguard_enabled)
    )

    if needs_full_config:
        new_cfg = build_vpn_routing_sui_config(
            ai_outbound_tag=optional_ai_tag,
            ru_outbound_tag="warp-out",
            block_doh_dot=block_doh,
            adguard_server=agh_server,
            awgnet_cidr=awgnet_cidr,
            ru_dns_server_tag=ru_dns_tag,
        )
        running = _save_routing_config_and_restart(client, new_cfg)
        if not running:
            print(
                "sing-box не поднялся после применения конфигурации — повторная попытка.",
                file=sys.stderr,
            )
            running = _save_routing_config_and_restart(client, new_cfg)
    elif optional_ai_tag and _patch_ai_outbound_in_existing_config(cur_cfg, optional_ai_tag):
        running = _save_routing_config_and_restart(client, cur_cfg)
    else:
        client.restart_sb()
        time.sleep(1.5)
        running = _singbox_is_running(client)

    if not running:
        new_cfg = build_vpn_routing_sui_config(
            ai_outbound_tag=optional_ai_tag,
            ru_outbound_tag="warp-out",
            block_doh_dot=block_doh,
            adguard_server=agh_server,
            awgnet_cidr=awgnet_cidr,
            ru_dns_server_tag=ru_dns_tag,
        )
        running = _save_routing_config_and_restart(client, new_cfg)
    if not running:
        print(
            "Предупреждение: ядро sing-box в S-UI не подтвердило статус running — проверьте 'kaskad routing logs'.",
            file=sys.stderr,
        )
        return 1
    else:
        ai_note = f", OpenAI/… -> {optional_ai_tag}" if optional_ai_tag else ""
        doh_note = ", DoH/DoT блок включён" if block_doh else ", DoH/DoT не блокируется"
        agh_note = ""
        if agh_server:
            agh_note = f", DNS -> adguard ({agh_server}), .ru DNS -> {ru_dns_tag}"
        print(
            f"Конфигурация S-UI применена (Google+Gemini -> warp-google, YouTube -> direct, ru -> warp-out{ai_note}, final -> direct{doh_note}{agh_note})."
        )
    return 0


def cmd_parse_proxy(args: argparse.Namespace) -> int:
    try:
        parsed = parse_proxy_uri(args.uri, tag=args.tag)
    except Exception as exc:
        print(f"{exc}", file=sys.stderr)
        return 1
    print(json.dumps(parsed, ensure_ascii=False, indent=2))
    return 0


def cmd_check_singbox(args: argparse.Namespace) -> int:
    env = env_read_all(args.env_file)
    user = env.get("SUI_USER", "admin")
    password = env.get("SUI_PLAIN_PASSWORD", "")
    if not password:
        print("Не задан пароль S-UI в routing.env.", file=sys.stderr)
        return 1

    client = SuiClient(args.sui_url, user, password)
    try:
        client.wait_and_login(retries=8, delay=0.75)
    except Exception as exc:
        print(f"{exc}", file=sys.stderr)
        return 1
    return 0 if _singbox_is_running(client) else 1


def cmd_test_outbounds(args: argparse.Namespace) -> int:
    env = env_read_all(args.env_file)
    user = env.get("SUI_USER", "admin")
    password = env.get("SUI_PLAIN_PASSWORD", "")
    if not password:
        print("Не задан пароль S-UI в routing.env.", file=sys.stderr)
        return 1

    client = SuiClient(args.sui_url, user, password)
    client.wait_and_login(retries=5, delay=0.8)
    state = client.load_all()

    tags = ["direct", "warp-out", "warp-google"]
    if _find_by_tag(state.get("outbounds"), "proxy-ai"):
        tags.append("proxy-ai")

    for tag in tags:
        try:
            res = client.check_outbound(tag, "https://www.cloudflare.com/cdn-cgi/trace")
            print(f"  [{tag}] -> {json.dumps(res.get('obj'), ensure_ascii=False)}")
        except Exception as exc:
            print(f"  [{tag}] -> ошибка проверки: {exc}")
    return 0


WARP_GOOGLE_PEER_CANDIDATES: list[tuple[str, int]] = [
    ("188.114.99.1", 500),
    ("188.114.99.1", 2408),
    ("188.114.98.1", 500),
    ("188.114.98.1", 2408),
    ("188.114.96.1", 2408),
    ("188.114.97.1", 2408),
    ("162.159.193.1", 2408),
    ("162.159.195.1", 2408),
    ("162.159.192.1", 2408),
]


def cmd_test_gemini_with_fix(args: argparse.Namespace) -> int:
    rc = cmd_test_gemini_regions(args)
    if rc == 0 or not getattr(args, "fix_peer", False):
        return rc

    env_file = (getattr(args, "env_file", "") or "").strip()
    sui_url = (getattr(args, "sui_url", "") or "").strip()
    if not env_file or not sui_url:
        print("WARN: --fix-peer требует --env-file и --sui-url", file=sys.stderr)
        return rc

    warp_google_env_file = (getattr(args, "warp_google_env_file", "") or "").strip() or _default_warp_google_env_file(
        env_file
    )
    env = env_read_all(env_file)
    genv = env_read_all(warp_google_env_file)
    if not genv.get("WARP_PRIVATE_KEY"):
        print(f"WARN: {warp_google_env_file} не содержит WARP_PRIVATE_KEY", file=sys.stderr)
        return rc

    user = env.get("SUI_USER") or "admin"
    password = env.get("SUI_PLAIN_PASSWORD") or env.get("SUI_PASSWORD") or "admin"
    client = SuiClient(sui_url, user, password)
    client.wait_and_login(retries=5)

    cur_peer = genv.get("WARP_GOOGLE_PEER_HOST", "")
    cur_port = int(genv.get("WARP_ENDPOINT_PORT", "2408") or "2408")
    ordered = [c for c in WARP_GOOGLE_PEER_CANDIDATES if c != (cur_peer, cur_port)] + [(cur_peer, cur_port)]

    awg = args.awg_container.strip() or "amneziawg-ui"
    print("")
    print("=== Автоподбор чистого WARP peer для warp-google (--fix-peer) ===")
    for peer, port in ordered:
        if not peer:
            continue
        genv_try = dict(genv)
        genv_try["WARP_ENDPOINT_PORT"] = str(port)
        ep_obj = build_warp_google_endpoint(genv_try, peer_host=peer)
        data = client.load_all()
        _upsert_object(client, "endpoints", data.get("endpoints", []), ep_obj)
        time.sleep(2.5)
        c_rc, html, _ = curl_client_path(awg, GEMINI_URL, timeout=14)
        parsed = parse_gemini(html) if c_rc == 0 else {"ok": False, "error": f"curl rc={c_rc}"}
        st, msg = gemini_region_verdict(parsed)
        print(f"  [{peer}:{port}] -> {st}: {msg}", flush=True)
        if st == "PASS":
            env_write_updates(
                warp_google_env_file,
                {"WARP_GOOGLE_PEER_HOST": peer, "WARP_ENDPOINT_PORT": str(port)},
            )
            print(f"  Сохранён рабочий peer: {peer}:{port} ({warp_google_env_file})")
            print("")
            return cmd_test_gemini_regions(args)

    print("FAIL: не удалось подобрать WARP peer без rtQCxc=-180/sorry", file=sys.stderr)
    return 1


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="Kaskad S-UI & WARP provisioner")
    sub = p.add_subparsers(dest="cmd", required=True)

    p_warp = sub.add_parser("warp-register")
    p_warp.add_argument("--env-file", required=True)
    p_warp.add_argument("--force", action="store_true")
    p_warp.add_argument("--license", default="")
    p_warp.set_defaults(func=cmd_warp_register)

    p_proxy = sub.add_parser("parse-proxy")
    p_proxy.add_argument("--uri", required=True)
    p_proxy.add_argument("--tag", default="proxy-ai")
    p_proxy.set_defaults(func=cmd_parse_proxy)

    p_sui = sub.add_parser("provision-sui")
    p_sui.add_argument("--env-file", required=True)
    p_sui.add_argument("--sui-url", required=True)
    p_sui.add_argument("--reset-rules", action="store_true")
    p_sui.add_argument("--clear-proxy", action="store_true")
    p_sui.add_argument(
        "--warp-google-env-file",
        default="",
        help="Путь к warp-google.env (второй профиль WARP для Gemini); по умолчанию рядом с routing.env",
    )
    p_sui.set_defaults(func=cmd_provision_sui)

    p_test = sub.add_parser("test-outbounds")
    p_test.add_argument("--env-file", required=True)
    p_test.add_argument("--sui-url", required=True)
    p_test.set_defaults(func=cmd_test_outbounds)

    p_health = sub.add_parser("check-singbox")
    p_health.add_argument("--env-file", required=True)
    p_health.add_argument("--sui-url", required=True)
    p_health.set_defaults(func=cmd_check_singbox)

    p_gemini = sub.add_parser("test-gemini-regions")
    p_gemini.add_argument("--awg-container", default="amneziawg-ui")
    p_gemini.add_argument("--skip-doh-sim", action="store_true")
    p_gemini.add_argument("--fix-peer", action="store_true", help="При FAIL подобрать другой WARP peer для warp-google")
    p_gemini.add_argument("--env-file", default="")
    p_gemini.add_argument("--warp-google-env-file", default="")
    p_gemini.add_argument("--sui-url", default="")
    p_gemini.set_defaults(func=cmd_test_gemini_with_fix)

    return p


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    return int(args.func(args))


if __name__ == "__main__":
    sys.exit(main())
