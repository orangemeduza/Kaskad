#!/usr/bin/env python3
"""Синхронизация встроенных user_rules AdGuard Home для Kaskad."""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

# Уникальный маркер в комментарии правила — для идемпотентного merge.
KASKAD_DNS_SD_MARKER = "Kaskad: DNS-SD in-addr.arpa"
KASKAD_DNS_SD_COMMENT = f"! {KASKAD_DNS_SD_MARKER} (Bonjour / Apple, шум с VPN-клиентов)"
KASKAD_DNS_SD_RULE = r"/^.*\._dns-sd\._udp\.[0-9.]+\.in-addr\.arpa$/"

_RULE_PRESENT_RE = re.compile(
    r"\_dns-sd\.\_udp\.|"
    + re.escape(KASKAD_DNS_SD_MARKER)
)


def _rule_already_present(text: str) -> bool:
    return bool(_RULE_PRESENT_RE.search(text))


def merge_adguard_user_rules(text: str) -> tuple[str, bool]:
    if _rule_already_present(text):
        return text, False

    entry_lines = "\n".join(
        (
            "user_rules:",
            f"  - '{KASKAD_DNS_SD_COMMENT}'",
            f"  - '{KASKAD_DNS_SD_RULE}'",
        )
    )

    if re.search(r"^user_rules:\s*\[\s*\]\s*$", text, re.MULTILINE):
        new_text, n = re.subn(
            r"^user_rules:\s*\[\s*\]\s*$",
            entry_lines,
            text,
            count=1,
            flags=re.MULTILINE,
        )
        if n:
            return new_text, True

    if re.search(r"^user_rules:\s*$", text, re.MULTILINE):
        insert = (
            f"  - '{KASKAD_DNS_SD_COMMENT}'\n"
            f"  - '{KASKAD_DNS_SD_RULE}'\n"
        )
        new_text, n = re.subn(
            r"^(user_rules:\s*)$",
            r"\1\n" + insert,
            text,
            count=1,
            flags=re.MULTILINE,
        )
        if n:
            return new_text, True

    # fallback: пустой блок не найден — дописать в конец (AGH подхватит)
    suffix = "\n" + entry_lines + "\n"
    return text.rstrip() + suffix + "\n", True


def cmd_merge(args: argparse.Namespace) -> int:
    src = Path(args.in_path)
    dst = Path(args.out_path)
    text = src.read_text(encoding="utf-8")
    merged, changed = merge_adguard_user_rules(text)
    dst.write_text(merged, encoding="utf-8", newline="\n")
    if args.print_changed:
        print("1" if changed else "0", end="")
    return 0


def main() -> int:
    parser = argparse.ArgumentParser(description="Kaskad AdGuard user_rules merge")
    sub = parser.add_subparsers(dest="cmd", required=True)
    p_merge = sub.add_parser("merge")
    p_merge.add_argument("--in", dest="in_path", required=True)
    p_merge.add_argument("--out", dest="out_path", required=True)
    p_merge.add_argument(
        "--print-changed",
        action="store_true",
        help="stdout: 1 if modified else 0",
    )
    p_merge.set_defaults(func=cmd_merge)
    args = parser.parse_args()
    return args.func(args)


if __name__ == "__main__":
    sys.exit(main() or 0)