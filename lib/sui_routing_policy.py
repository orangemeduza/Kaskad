#!/usr/bin/env python3
"""Sing-box / S-UI routing policy for Kaskad VPN clients (Gemini + RU via WARP)."""

from __future__ import annotations

import ipaddress
import json
import os
from typing import Any

CF_DEFAULT_PUBKEY = "bmXOC+F1FxEMF9dyiK2H5/1SUtzH0JuVo51h2wPfgyo="
CF_DEFAULT_PORT = 2408

SAGERNET_GEOSITE_BASE = "https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set"
META_GEOIP_GOOGLE = "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo/geoip/google.srs"
ROSGEO_GEOIP_RU = "https://cdn.jsdelivr.net/gh/hydraponique/roscomvpn-geoip/release/sing-box/direct.srs"

# Gemini / Google AI — только warp-google (IPv6 resolve)
GEMINI_DOMAIN_SUFFIXES = [
    "gemini.google",
    "gemini.google.com",
    "geminiweb-pa.clients6.google.com",
    "waa-pa.clients6.google.com",
    "bard.google.com",
    "aistudio.google.com",
    "makersuite.google.com",
    "alkalimakersuite-pa.clients6.google.com",
    "generativelanguage.googleapis.com",
    "proactivebackend-pa.googleapis.com",
    "robinfrontend-pa.googleapis.com",
    "geller-pa.googleapis.com",
    "assistant-s3-pa.googleapis.com",
    "notebooklm.google",
    "notebooklm.google.com",
    "labs.google",
    "deepmind.com",
    "deepmind.google",
    "ai.google",
    "ai.google.dev",
    "idx.dev",
    "jules.google.com",
    "opal.withgoogle.com",
    # Один egress с gemini (иначе /sorry/index и капча идут через warp-out → bac1≠bac5)
    "www.google.com",
    "accounts.google.com",
    "ogs.google.com",
    "consent.google.com",
    "apis.google.com",
    "recaptcha.net",
]

# Точные хосты Gemini для route-options override_address:
# если клиент резолвил домен через DoH/Private DNS и пришёл на сырой IPv4 (142.251.x.x),
# sing-box подменяет destination на домен из SNI ДО action=resolve (ipv6_only) -> уходит по IPv6 warp-google.
GEMINI_OVERRIDE_DOMAINS = [
    "gemini.google.com",
    "gemini.google",
    "geminiweb-pa.clients6.google.com",
    "waa-pa.clients6.google.com",
    "alkalimakersuite-pa.clients6.google.com",
    "generativelanguage.googleapis.com",
    "proactivebackend-pa.googleapis.com",
    "robinfrontend-pa.googleapis.com",
    "geller-pa.googleapis.com",
    "assistant-s3-pa.googleapis.com",
    "aistudio.google.com",
    "makersuite.google.com",
    "bard.google.com",
    "notebooklm.google.com",
    "labs.google",
    "ai.google.dev",
    "deepmind.google",
    "jules.google.com",
    "www.google.com",
    "google.com",
    "google.nl",
    "google.ru",
    "accounts.google.com",
    "ogs.google.com",
    "consent.google.com",
    "apis.google.com",
    "recaptcha.net",
    "www.recaptcha.net",
    "www.gstatic.com",
    "gstatic.com",
]

GEMINI_RULE_SETS = ["geosite-google-gemini"]

# YouTube — по умолчанию direct (IP VPS = стабильный GL=RU без рекламы и на полной скорости)
YOUTUBE_DOMAIN_SUFFIXES = [
    "youtube.com",
    "youtu.be",
    "yt.be",
    "googlevideo.com",
    "ytimg.com",
    "youtube-nocookie.com",
    "ggpht.com",
    "youtubei.googleapis.com",
]

YOUTUBE_RULE_SETS = ["geosite-youtube"]

# Остальной Google (Поиск, Play, …) — warp-out
GOOGLE_OTHER_SUFFIXES = [
    "google.com",
    "google.nl",
    "google.ru",
    "googleapis.com",
    "gstatic.com",
    "googleusercontent.com",
    "goog",
    "1e100.net",
    "gvt1.com",
    "gvt2.com",
    "gvt3.com",
    "goo.gl",
    "g.co",
    "gle",
    "withgoogle.com",
    "abc.xyz",
    "dns.google",
    # recaptcha.net — в GEMINI (sorry/капча); не дублировать здесь первичный маршрут
    "chromium.org",
    "appspot.com",
    "firebaseio.com",
]

GOOGLE_OTHER_RULE_SETS = [
    "geosite-google",
    "geosite-google-play",
]

ALL_GOOGLE_DNS_SUFFIXES = GEMINI_DOMAIN_SUFFIXES + YOUTUBE_DOMAIN_SUFFIXES + GOOGLE_OTHER_SUFFIXES

RU_DOMAIN_SUFFIXES = [
    ".ru",
    ".su",
    ".рф",
    "xn--p1ai",
    ".tatar",
    ".children",
    "yandex.com",
    "yandex.net",
    "yastatic.net",
    "yandex.ru",
    "vk.com",
    "vkuseraudio.net",
    "vkuservideo.net",
    "userapi.com",
    "vk.ru",
    "mycdn.me",
    "2ip.io",
    "mail.ru",
    "ok.ru",
    "ozon.ru",
    "wildberries.ru",
]

# Для обратной совместимости с proxy-ai (OpenAI, Claude, …) при provision
OPTIONAL_AI_SUFFIXES = [
    "openai.com",
    "chatgpt.com",
    "oaistatic.com",
    "oaiusercontent.com",
    "sora.com",
    "anthropic.com",
    "claude.ai",
    "claudeusercontent.com",
    "perplexity.ai",
    "pplx.ai",
    "x.ai",
    "grok.com",
    "copilot.microsoft.com",
    "deepseek.com",
    "mistral.ai",
    "huggingface.co",
]

OPTIONAL_AI_RULE_SETS = [
    "geosite-openai",
    "geosite-anthropic",
    "geosite-perplexity",
    "geosite-xai",
    "geosite-deepseek",
]

GOOGLE_V4_PREFIXES = [
    ipaddress.ip_network("34.64.0.0/10"),
    ipaddress.ip_network("35.192.0.0/12"),
    ipaddress.ip_network("35.208.0.0/12"),
    ipaddress.ip_network("64.233.160.0/19"),
    ipaddress.ip_network("66.102.0.0/20"),
    ipaddress.ip_network("72.14.192.0/18"),
    ipaddress.ip_network("74.125.0.0/16"),
    ipaddress.ip_network("142.250.0.0/15"),
    ipaddress.ip_network("172.217.0.0/16"),
    ipaddress.ip_network("173.194.0.0/16"),
    ipaddress.ip_network("209.85.128.0/17"),
    ipaddress.ip_network("216.58.192.0/19"),
]


def is_google_related_cidr(cidr: str) -> bool:
    try:
        net = ipaddress.ip_network(cidr, strict=False)
    except ValueError:
        return False
    if net.version != 4:
        return False
    for g in GOOGLE_V4_PREFIXES:
        if net.subnet_of(g) or g.subnet_of(net) or net.overlaps(g):
            return True
    if net.prefixlen >= 32:
        s = str(net.network_address)
        if s.startswith(("142.250.", "172.217.", "173.194.", "74.125.", "64.233.", "216.58.", "209.85.")):
            return True
    return False


def sanitize_extra_warp_document(doc: dict[str, Any]) -> dict[str, Any]:
    rules = doc.get("rules")
    if not isinstance(rules, list) or not rules:
        return doc
    cidr_list = rules[0].get("ip_cidr")
    if not isinstance(cidr_list, list):
        return doc
    rules[0]["ip_cidr"] = [c for c in cidr_list if not is_google_related_cidr(c)]
    return doc


def ensure_extra_warp_rules(db_dir: str, template_path: str) -> None:
    rules_dir = os.path.join(db_dir, "rules")
    os.makedirs(rules_dir, exist_ok=True)
    dest = os.path.join(rules_dir, "extra-warp.json")
    if os.path.isfile(dest):
        with open(dest, encoding="utf-8") as f:
            doc = json.load(f)
        doc = sanitize_extra_warp_document(doc)
        with open(dest, "w", encoding="utf-8", newline="\n") as f:
            json.dump(doc, f, ensure_ascii=False, indent=2)
            f.write("\n")
        return
    if os.path.isfile(template_path):
        with open(template_path, encoding="utf-8") as f:
            doc = json.load(f)
        with open(dest, "w", encoding="utf-8", newline="\n") as f:
            json.dump(doc, f, ensure_ascii=False, indent=2)
            f.write("\n")


def _google_quic_reject_rule_sets() -> list[str]:
    return GEMINI_RULE_SETS + YOUTUBE_RULE_SETS + GOOGLE_OTHER_RULE_SETS + ["geoip-google"]


def build_vpn_routing_sui_config(
    *,
    ai_outbound_tag: str | None = None,
    ru_outbound_tag: str = "warp-out",
    gemini_outbound_tag: str = "warp-google",
    youtube_outbound_tag: str = "direct",
    google_outbound_tag: str = "warp-google",
    block_doh_dot: bool = False,
    adguard_server: str | None = None,
    awgnet_cidr: str | None = None,
    ru_dns_server_tag: str = "cf-warp",
) -> dict[str, Any]:
    """Политика: Google+Gemini -> warp-google (единый IPv6); YouTube -> direct; RU -> warp-out; final direct.
    QUIC (UDP/443) для Google глушится. DoH/DoT по умолчанию НЕ блокируются (block_doh_dot=True — жёсткий режим).
    With adguard_server: dns.final -> adguard; ru_dns_server_tag может быть adguard (вариант Б).
    """
    extra_warp_rule = {
        "tag": "extra-warp",
        "type": "local",
        "format": "source",
        "path": "/app/db/rules/extra-warp.json",
    }

    remote_rule_sets = [
        extra_warp_rule,
        {
            "tag": "geosite-google",
            "type": "remote",
            "format": "binary",
            "url": f"{SAGERNET_GEOSITE_BASE}/geosite-google.srs",
            "download_detour": "direct",
            "update_interval": "24h",
        },
        {
            "tag": "geosite-google-gemini",
            "type": "remote",
            "format": "binary",
            "url": f"{SAGERNET_GEOSITE_BASE}/geosite-google-gemini.srs",
            "download_detour": "direct",
            "update_interval": "24h",
        },
        {
            "tag": "geosite-youtube",
            "type": "remote",
            "format": "binary",
            "url": f"{SAGERNET_GEOSITE_BASE}/geosite-youtube.srs",
            "download_detour": "direct",
            "update_interval": "24h",
        },
        {
            "tag": "geosite-google-play",
            "type": "remote",
            "format": "binary",
            "url": f"{SAGERNET_GEOSITE_BASE}/geosite-google-play.srs",
            "download_detour": "direct",
            "update_interval": "24h",
        },
        {
            "tag": "geoip-google",
            "type": "remote",
            "format": "binary",
            "url": META_GEOIP_GOOGLE,
            "download_detour": "direct",
            "update_interval": "24h",
        },
        {
            "tag": "geosite-ru",
            "type": "remote",
            "format": "binary",
            "url": f"{SAGERNET_GEOSITE_BASE}/geosite-category-ru.srs",
            "download_detour": "direct",
            "update_interval": "24h",
        },
        {
            "tag": "geoip-ru",
            "type": "remote",
            "format": "binary",
            "url": ROSGEO_GEOIP_RU,
            "download_detour": "direct",
            "update_interval": "24h",
        },
    ]

    if ai_outbound_tag and ai_outbound_tag not in (gemini_outbound_tag, google_outbound_tag):
        for tag in OPTIONAL_AI_RULE_SETS:
            remote_rule_sets.append(
                {
                    "tag": tag,
                    "type": "remote",
                    "format": "binary",
                    "url": f"{SAGERNET_GEOSITE_BASE}/{tag}.srs",
                    "download_detour": "direct",
                    "update_interval": "24h",
                }
            )

    dns_servers: list[dict[str, Any]] = [
        {"tag": "cf-direct", "type": "udp", "server": "1.1.1.1", "server_port": 53},
        {
            "tag": "cf-warp",
            "type": "udp",
            "server": "1.1.1.1",
            "server_port": 53,
            "detour": ru_outbound_tag,
        },
        {"tag": "fakeip-google", "type": "fakeip", "inet4_range": "198.19.0.0/16"},
    ]
    if adguard_server:
        # Без detour: DNS до AGH в сети Docker идёт через ядро; не требует outbound «direct» при dial.
        # Маршрут до подсети AWG — отдельным route.rule (direct), outbound direct всегда восстанавливает provision.
        dns_servers.append(
            {
                "tag": "adguard",
                "type": "udp",
                "server": adguard_server,
                "server_port": 53,
            }
        )

    ru_dns_tag = ru_dns_server_tag if adguard_server else "cf-warp"

    dns = {
        "servers": dns_servers,
        "rules": [
            {
                "query_type": ["A"],
                "domain_suffix": ALL_GOOGLE_DNS_SUFFIXES,
                "server": "fakeip-google",
            },
            {
                "query_type": ["A"],
                "rule_set": GEMINI_RULE_SETS + YOUTUBE_RULE_SETS + GOOGLE_OTHER_RULE_SETS,
                "server": "fakeip-google",
            },
            {
                "query_type": ["AAAA", "HTTPS"],
                "domain_suffix": ALL_GOOGLE_DNS_SUFFIXES,
                "action": "predefined",
                "rcode": "NOERROR",
            },
            {
                "query_type": ["AAAA", "HTTPS"],
                "rule_set": GEMINI_RULE_SETS + YOUTUBE_RULE_SETS + GOOGLE_OTHER_RULE_SETS,
                "action": "predefined",
                "rcode": "NOERROR",
            },
            {
                "domain_suffix": RU_DOMAIN_SUFFIXES,
                "server": ru_dns_tag,
            },
            {"rule_set": ["geosite-ru"], "server": ru_dns_tag},
        ],
        "final": "adguard" if adguard_server else "cf-direct",
        "strategy": "ipv4_only",
    }

    route_rules: list[dict[str, Any]] = [
        {"action": "sniff"},
        {"protocol": ["dns"], "action": "hijack-dns"},
    ]

    if block_doh_dot:
        doh_ips = [
            "8.8.8.8/32",
            "8.8.4.4/32",
            "1.1.1.1/32",
            "1.0.0.1/32",
            "9.9.9.9/32",
            "149.112.112.112/32",
            "94.140.14.14/32",
            "94.140.15.15/32",
        ]
        doh_domains = [
            "dns.google",
            "dns.google.com",
            "cloudflare-dns.com",
            "mozilla.cloudflare-dns.com",
            "chrome.cloudflare-dns.com",
            "dns.quad9.net",
            "dns.adguard-dns.com",
            "doh.opendns.com",
        ]
        route_rules.append({"action": "reject", "port": [853]})
        route_rules.append({"action": "reject", "port": [443], "ip_cidr": doh_ips})
        route_rules.append({"action": "reject", "port": [443], "domain": doh_domains})

    if adguard_server and awgnet_cidr:
        route_rules.append(
            {
                "action": "route",
                "ip_cidr": [awgnet_cidr],
                "outbound": "direct",
            }
        )
    elif adguard_server:
        route_rules.append(
            {
                "action": "route",
                "ip_cidr": [f"{adguard_server}/32"],
                "outbound": "direct",
            }
        )

    route_rules.append({"action": "reject", "ip_is_private": True})
    route_rules.append(
        {
            "action": "reject",
            "network": ["udp"],
            "port": [443],
            "domain_suffix": ALL_GOOGLE_DNS_SUFFIXES,
        }
    )
    route_rules.append(
        {
            "action": "reject",
            "network": ["udp"],
            "port": [443],
            "rule_set": _google_quic_reject_rule_sets(),
        }
    )

    if ai_outbound_tag and ai_outbound_tag not in (gemini_outbound_tag, google_outbound_tag):
        route_rules.append(
            {"action": "route", "domain_suffix": OPTIONAL_AI_SUFFIXES, "outbound": ai_outbound_tag}
        )
        route_rules.append(
            {"action": "route", "rule_set": OPTIONAL_AI_RULE_SETS, "outbound": ai_outbound_tag}
        )

    # При DoH/Private DNS клиент приходит на сырой IPv4 (142.251.x.x):
    # route-options override_address возвращает FQDN по SNI, чтобы следующий action=resolve (ipv6_only) сработал.
    for host in GEMINI_OVERRIDE_DOMAINS:
        route_rules.append(
            {
                "action": "route-options",
                "domain": [host],
                "override_address": host,
            }
        )

    route_rules.extend(
        [
            {
                "action": "resolve",
                "server": "cf-direct",
                "strategy": "ipv6_only",
                "domain_suffix": GEMINI_DOMAIN_SUFFIXES,
            },
            {
                "action": "resolve",
                "server": "cf-direct",
                "strategy": "ipv6_only",
                "rule_set": GEMINI_RULE_SETS,
            },
            {"action": "route", "domain_suffix": GEMINI_DOMAIN_SUFFIXES, "outbound": gemini_outbound_tag},
            {"action": "route", "rule_set": GEMINI_RULE_SETS, "outbound": gemini_outbound_tag},
            {
                "action": "resolve",
                "server": "cf-direct",
                "strategy": "ipv4_only" if youtube_outbound_tag == "direct" else "prefer_ipv6",
                "domain_suffix": YOUTUBE_DOMAIN_SUFFIXES,
            },
            {
                "action": "resolve",
                "server": "cf-direct",
                "strategy": "ipv4_only" if youtube_outbound_tag == "direct" else "prefer_ipv6",
                "rule_set": YOUTUBE_RULE_SETS,
            },
            {"action": "route", "domain_suffix": YOUTUBE_DOMAIN_SUFFIXES, "outbound": youtube_outbound_tag},
            {"action": "route", "rule_set": YOUTUBE_RULE_SETS, "outbound": youtube_outbound_tag},
            {
                "action": "resolve",
                "server": "cf-direct",
                "strategy": "ipv6_only" if google_outbound_tag == gemini_outbound_tag else "prefer_ipv6",
                "domain_suffix": GOOGLE_OTHER_SUFFIXES,
            },
            {
                "action": "resolve",
                "server": "cf-direct",
                "strategy": "ipv6_only" if google_outbound_tag == gemini_outbound_tag else "prefer_ipv6",
                "rule_set": GOOGLE_OTHER_RULE_SETS,
            },
            {"action": "route", "domain_suffix": GOOGLE_OTHER_SUFFIXES, "outbound": google_outbound_tag},
            {"action": "route", "rule_set": GOOGLE_OTHER_RULE_SETS, "outbound": google_outbound_tag},
            {"action": "route", "rule_set": ["geoip-google"], "outbound": google_outbound_tag},
            {
                "rule_set": ["extra-warp"],
                "rule_set_ip_cidr_match_source": False,
                "action": "route",
                "outbound": ru_outbound_tag,
            },
            {"action": "route", "domain_suffix": RU_DOMAIN_SUFFIXES, "outbound": ru_outbound_tag},
            {"action": "route", "rule_set": ["geosite-ru", "geoip-ru"], "outbound": ru_outbound_tag},
        ]
    )

    return {
        "log": {"level": "warn", "timestamp": True},
        "dns": dns,
        "route": {
            "auto_detect_interface": True,
            "default_domain_resolver": {"server": "cf-direct", "strategy": "ipv4_only"},
            "rule_set": remote_rule_sets,
            "rules": route_rules,
            "final": "direct",
        },
        "experimental": {
            "cache_file": {"enabled": True, "path": "cache.db", "store_fakeip": True},
        },
    }


def build_warp_google_endpoint(env: dict[str, str], *, peer_host: str | None = None) -> dict[str, Any]:
    reserved = [int(x) for x in env.get("WARP_RESERVED", "0,0,0").split(",") if x.strip().isdigit()]
    while len(reserved) < 3:
        reserved.append(0)
    reserved = reserved[:3]

    warp_addrs = [env.get("WARP_ADDRESS_V4", "172.16.0.2/32")]
    if env.get("WARP_ADDRESS_V6"):
        warp_addrs.append(env["WARP_ADDRESS_V6"])

    raw_port = env.get("WARP_ENDPOINT_PORT", str(CF_DEFAULT_PORT)).strip()
    warp_port = int(raw_port) if raw_port.isdigit() and int(raw_port) > 0 else CF_DEFAULT_PORT

    peer = peer_host or env.get("WARP_GOOGLE_PEER_HOST", "188.114.99.1")

    return {
        "type": "wireguard",
        "tag": "warp-google",
        "system": False,
        "mtu": 1280,
        "address": warp_addrs,
        "private_key": env["WARP_PRIVATE_KEY"],
        "peers": [
            {
                "address": peer,
                "port": warp_port,
                "public_key": env.get("WARP_PUBLIC_KEY", CF_DEFAULT_PUBKEY),
                "allowed_ips": ["0.0.0.0/0", "::/0"],
                "persistent_keepalive_interval": 25,
                "reserved": reserved,
            }
        ],
    }