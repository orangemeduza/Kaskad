#!/usr/bin/env python3
"""Проверка региона Gemini / YouTube через путь VPN-клиента (ip rule table 200 → kaskad-sui)."""

from __future__ import annotations

import argparse
import json
import re
import shutil
import subprocess
import sys

UA = (
    "Mozilla/5.0 (Linux; Android 14; Pixel 8) "
    "AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Mobile Safari/537.36"
)

GEMINI_URL = "https://gemini.google.com/app"
YOUTUBE_URL = "https://www.youtube.com/"
TRACE_URL = "https://www.cloudflare.com/cdn-cgi/trace"
# EU consent interstitial (NL и др.) без этого не отдаёт ytcfg / INNERTUBE_* .
YOUTUBE_CONSENT_COOKIE = "CONSENT=YES+; SOCS=CAI"
# Mobile UA редиректит www → m; в netns клиента нет DNS для m.youtube.com без --resolve.
YOUTUBE_REDIRECT_HOSTS = ("m.youtube.com", "consent.youtube.com")


def _sh_quote(s: str) -> str:
    return "'" + s.replace("'", "'\"'\"'") + "'"


def _run(cmd: list[str], timeout: int = 45) -> subprocess.CompletedProcess[str]:
    return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, errors="replace")


def docker_running(name: str) -> bool:
    r = _run(["docker", "inspect", "-f", "{{.State.Running}}", name], timeout=15)
    return r.returncode == 0 and r.stdout.strip() == "true"


def awg_netns_pid(awg_container: str) -> int:
    r = _run(["docker", "inspect", "-f", "{{.State.Pid}}", awg_container], timeout=15)
    if r.returncode != 0:
        raise RuntimeError(f"не удалось получить PID контейнера {awg_container}")
    return int(r.stdout.strip())


def _nsenter(awg_container: str, shell_script: str, *, timeout: int = 45) -> subprocess.CompletedProcess[str]:
    pid = awg_netns_pid(awg_container)
    return _run(["nsenter", "-t", str(pid), "-n", "sh", "-eu", "-c", shell_script], timeout=timeout)


def awg_table200_ready(awg_container: str) -> tuple[bool, str]:
    if not shutil.which("nsenter"):
        return False, "nsenter не найден (ожидается Linux-хост с util-linux)"
    r = _nsenter(awg_container, "ip route show table 200 2>/dev/null", timeout=15)
    if r.returncode != 0 or not r.stdout.strip():
        return False, "таблица маршрутизации 200 пуста (включите: kaskad routing enable)"
    if "via" not in r.stdout:
        return False, f"неожиданная table 200: {r.stdout.strip()[:120]}"
    return True, r.stdout.strip().splitlines()[0]


_CLIENT_RULE_PREF = 90


def _client_path_prefix() -> str:
    return (
        f"ip rule add pref {_CLIENT_RULE_PREF} from all lookup 200 2>/dev/null || true; "
        f"trap 'ip rule del pref {_CLIENT_RULE_PREF} lookup 200 2>/dev/null || true' EXIT; "
    )


def resolve_client_path(awg_container: str, hostname: str, *, timeout: int = 12) -> list[str]:
    if not shutil.which("dig"):
        return []
    script = (
        _client_path_prefix()
        + f"dig +short +time=4 A {hostname} @1.1.1.1 2>/dev/null | head -n 8"
    )
    r = _nsenter(awg_container, script, timeout=timeout + 10)
    if r.returncode != 0:
        return []
    ips = [ln.strip() for ln in r.stdout.splitlines() if ln.strip() and "." in ln]
    return ips


def curl_client_path(
    awg_container: str,
    url: str,
    *,
    extra_args: list[str] | None = None,
    timeout: int = 25,
    force_resolve_ip: str = "",
    also_resolve_hosts: list[str] | None = None,
) -> tuple[int, str, str]:
    if not shutil.which("docker"):
        return 2, "", "docker не найден"
    if not shutil.which("curl"):
        return 2, "", "curl не найден на хосте VPS"
    if not shutil.which("nsenter"):
        return 2, "", "nsenter не найден на хосте VPS"

    from urllib.parse import urlparse

    host = urlparse(url).hostname or ""
    port = urlparse(url).port or (443 if url.startswith("https") else 80)

    resolve_args: list[str] = list(extra_args or [])
    if force_resolve_ip and host:
        resolve_args = ["--resolve", f"{host}:{port}:{force_resolve_ip}", *resolve_args]
    else:
        hosts: list[str] = []
        if host:
            hosts.append(host)
        for h in also_resolve_hosts or []:
            if h and h not in hosts:
                hosts.append(h)
        for h in hosts:
            ips = resolve_client_path(awg_container, h)
            if ips:
                resolve_args.extend(["--resolve", f"{h}:{port}:{ips[0]}"])

    extra = " ".join(_sh_quote(a) for a in resolve_args)
    script = (
        _client_path_prefix()
        + f"curl -4 -sS -L --max-time {int(timeout)} -A {_sh_quote(UA)} {extra} {_sh_quote(url)}"
    )
    r = _nsenter(awg_container, script, timeout=timeout + 15)
    return r.returncode, r.stdout, r.stderr


def parse_gemini(html: str) -> dict[str, object]:
    out: dict[str, object] = {"ok": False}
    low = html.lower()
    out["sorry_captcha"] = (
        "our systems have detected unusual traffic" in low
        or ("<title>sorry" in low and "google.com/sorry" in low)
    )
    m = re.search(r"window\.WIZ_global_data\s*=\s*(\{.*?\});", html, re.S)
    if not m:
        out["error"] = "нет WIZ_global_data в ответе"
        out["blocked_phrase"] = any(
            x in low for x in ("not available in your country", "not supported", "unavailable in your")
        )
        return out
    try:
        d = json.loads(m.group(1))
    except json.JSONDecodeError as exc:
        out["error"] = f"JSON: {exc}"
        return out
    out["MuJWjd"] = d.get("MuJWjd")
    out["FL1an"] = d.get("FL1an")
    out["rtQCxc"] = d.get("rtQCxc")
    out["ok"] = True
    out["blocked_phrase"] = any(
        x in low for x in ("not available in your country", "not supported", "unavailable in your")
    )
    return out


def _first_country_code(matches: list[str]) -> str | None:
    for m in matches:
        if re.fullmatch(r"[A-Za-z]{2}", m):
            return m.upper()
    return None


def parse_youtube_gl(html: str) -> dict[str, object]:
    low = html.lower()
    consent_wall = "consent.youtube.com" in low or "before you continue" in low
    if consent_wall:
        return {"gl": None, "hl": None, "all_gl": [], "error": "страница consent YouTube (нет региона)"}

    gl_m = re.findall(r'"INNERTUBE_CONTEXT_GL":"([^"]+)"', html)
    hl_m = re.findall(r'"INNERTUBE_CONTEXT_HL":"([^"]+)"', html)
    gl = _first_country_code(gl_m)
    hl = hl_m[0] if hl_m else None

    if gl is None:
        gl = _first_country_code(re.findall(r'"GL":"([^"]+)"', html))
    if hl is None:
        hl_m2 = re.findall(r'"HL":"([^"]+)"', html)
        if hl_m2:
            hl = hl_m2[0]

    if gl is None:
        gl = _first_country_code(re.findall(r'"gl"\s*:\s*"([A-Za-z]{2})"', html))

    if gl is None and len(html) < 2048:
        return {
            "gl": None,
            "hl": hl,
            "all_gl": gl_m[:3],
            "error": f"короткий ответ ({len(html)} байт), вероятен редирект без -L или блок",
        }

    return {
        "gl": gl,
        "hl": hl,
        "all_gl": (gl_m or ([gl] if gl else []))[:3],
    }


def parse_trace(text: str) -> dict[str, str]:
    kv: dict[str, str] = {}
    for ln in text.splitlines():
        if "=" in ln:
            k, v = ln.split("=", 1)
            kv[k.strip()] = v.strip()
    return kv


def gemini_region_verdict(parsed: dict[str, object]) -> tuple[str, str]:
    """Возвращает (status, message): PASS | WARN | FAIL."""
    if parsed.get("sorry_captcha"):
        return "FAIL", "Google вернул /sorry (unusual traffic / капча 429) — смените WARP_GOOGLE_PEER_HOST"
    if parsed.get("blocked_phrase"):
        return "FAIL", "в HTML признаки «регион не поддерживается»"
    if not parsed.get("ok"):
        return "FAIL", str(parsed.get("error") or "не удалось разобрать ответ Gemini")
    rt = parsed.get("rtQCxc")
    mj = parsed.get("MuJWjd")
    fl = parsed.get("FL1an")
    if rt == -180:
        return (
            "FAIL",
            "rtQCxc=-180 (Google маркирует egress WARP как RU; часто префикс 2a09:bac1:… — смените "
            "WARP_GOOGLE_PEER_HOST, напр. 188.114.99.1 или 188.114.98.1, затем kaskad routing provision)",
        )
    if mj is False:
        return "FAIL", "MuJWjd=False (Gemini недоступен в этом регионе)"
    if fl is False:
        return "WARN", "FL1an=False"
    if rt == -60:
        return "PASS", "rtQCxc=-60 (типичный EU/NL для рабочего Gemini)"
    return "PASS", f"rtQCxc={rt} MuJWjd={mj} FL1an={fl}"


def real_gemini_ipv4() -> str:
    r = _run(["dig", "+short", "+time=3", "A", "gemini.google.com", "@1.1.1.1"], timeout=10)
    for ln in r.stdout.splitlines():
        ln = ln.strip()
        if ln and "." in ln and not ln.startswith("198.19."):
            return ln
    return ""


def cmd_test_gemini_regions(args: argparse.Namespace) -> int:
    awg = args.awg_container.strip() or "amneziawg-ui"
    failures = 0

    print("=== Проверка региона Gemini / YouTube (путь клиента: table 200 → S-UI / sing-box) ===")
    if not docker_running(awg):
        print(f"FAIL: контейнер {awg} не запущен", file=sys.stderr)
        return 1
    if not docker_running("kaskad-sui"):
        print("FAIL: контейнер kaskad-sui не запущен", file=sys.stderr)
        return 1

    ready, route_line = awg_table200_ready(awg)
    if not ready:
        print(f"FAIL: {route_line}", file=sys.stderr)
        return 1
    print(f"  Маршрут клиента : {route_line}")

    rc, trace_out, trace_err = curl_client_path(awg, TRACE_URL, timeout=12)
    if rc == 0:
        tr = parse_trace(trace_out)
        print(
            f"  Trace (как клиент): ip={tr.get('ip', '?')} loc={tr.get('loc', '?')} warp={tr.get('warp', '?')}"
        )
    else:
        print(f"  WARN: trace не получен ({trace_err.strip() or rc})")
        failures += 0

    # --- Gemini: обычный резолв через sing-box (FakeIP / hijack-dns) ---
    rc, body, err = curl_client_path(awg, GEMINI_URL, timeout=28)
    if rc != 0:
        print(f"FAIL: Gemini HTTP: {err.strip() or 'curl exit ' + str(rc)}", file=sys.stderr)
        failures += 1
    else:
        g = parse_gemini(body)
        status, msg = gemini_region_verdict(g)
        print(f"  Gemini (DNS через S-UI): {status} — {msg}")
        print(f"    MuJWjd={g.get('MuJWjd')} FL1an={g.get('FL1an')} rtQCxc={g.get('rtQCxc')}")
        if status == "FAIL":
            failures += 1
        elif status == "WARN":
            print("    (предупреждение, не фатально)")

    # --- Gemini: симуляция Private DNS / DoH (подключение к сырому IPv4 142.251.x.x) ---
    if not args.skip_doh_sim:
        rip = real_gemini_ipv4()
        if rip:
            resolve = f"gemini.google.com:443:{rip}"
            rc2, body2, err2 = curl_client_path(
                awg,
                GEMINI_URL,
                extra_args=["--resolve", resolve],
                timeout=28,
            )
            if rc2 != 0:
                print(f"  WARN: Gemini (симуляция DoH → {rip}): curl {err2.strip() or rc2}")
            else:
                g2 = parse_gemini(body2)
                st2, msg2 = gemini_region_verdict(g2)
                print(f"  Gemini (DoH-sim, IP {rip}): {st2} — {msg2}")
                print(f"    MuJWjd={g2.get('MuJWjd')} FL1an={g2.get('FL1an')} rtQCxc={g2.get('rtQCxc')}")
                if st2 == "FAIL":
                    failures += 1
        else:
            print("  WARN: не удалось получить реальный A gemini.google.com для DoH-sim")

    # --- YouTube (через правила Google → warp-out) ---
    rc, yt_body, yt_err = curl_client_path(
        awg,
        YOUTUBE_URL,
        extra_args=["-b", YOUTUBE_CONSENT_COOKIE],
        also_resolve_hosts=list(YOUTUBE_REDIRECT_HOSTS),
        timeout=28,
    )
    if rc != 0:
        print(f"  WARN: YouTube HTTP: {yt_err.strip() or rc}")
    else:
        yt = parse_youtube_gl(yt_body)
        gl = yt.get("gl")
        print(f"  YouTube INNERTUBE_CONTEXT_GL: {gl!s} (hl={yt.get('hl')})")
        if yt.get("error"):
            print(f"    ({yt['error']})")
        if gl == "RU":
            print("    (GL=RU — для YouTube это может быть ожидаемо; для Gemini смотрите строку выше)")

    print("")
    if failures:
        print(f"Итог: FAIL ({failures} критичных проверок)")
        return 1
    print("Итог: PASS (Gemini по пути клиента в допустимом регионе)")
    return 0


def build_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(description="Gemini / YouTube region check via VPN client routing table 200")
    p.add_argument("--awg-container", default="amneziawg-ui", help="Контейнер AmneziaWG UI")
    p.add_argument("--skip-doh-sim", action="store_true", help="Не симулировать Private DNS (сырой IPv4)")
    p.set_defaults(func=cmd_test_gemini_regions)
    return p


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    return int(args.func(args))


if __name__ == "__main__":
    sys.exit(main())