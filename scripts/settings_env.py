#!/usr/bin/env python3
"""
settings_env.py - экспортирует настройки в виде shell-переменных для bash-скриптов.

Пример:
    eval "$(python3 scripts/settings_env.py --settings settings.yaml)"

Секреты НЕ выводятся. Вместо секрета выводится путь к файлу с ним.
Режим --providers печатает TSV: name<TAB>url<TAB>format<TAB>ext<TAB>interval
"""

from __future__ import annotations

import argparse
import json
import os
import shlex
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import gwcommon  # noqa: E402


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--settings", default=str(gwcommon.PROJECT_DIR / "settings.yaml"))
    ap.add_argument("--providers", action="store_true")
    ap.add_argument("--json", action="store_true")
    ap.add_argument("--allow-placeholder", action="store_true")
    args = ap.parse_args()

    allow_placeholder = args.allow_placeholder or os.environ.get("ALLOW_PLACEHOLDER") == "1"
    try:
        normalized = gwcommon.validate_settings(
            gwcommon.load_settings(args.settings),
            allow_placeholder=allow_placeholder,
            check_interface=True,
        )
    except gwcommon.SettingsError as exc:
        sys.stderr.write(f"ERROR: {exc}\n")
        return 1

    r = normalized["routing"]
    if args.providers:
        for name, p in r["rule_providers"].items():
            print(f"{name}\t{p['url']}\t{p['format']}\t{p['ext']}\t{p['interval']}")
        return 0

    if args.json:
        print(json.dumps(gwcommon.build_summary(normalized), ensure_ascii=False, indent=2))
        return 0

    g = normalized["general"]
    n = normalized["network"]
    d = normalized["dns"]
    v = normalized["vless"]
    dk = normalized["docker"]
    fw = n["firewall"]

    vless_ip = v["server"] if gwcommon._is_ip(v["server"]) else ""
    values = {
        "GATEWAY_NAME": g["gateway_name"],
        "MIHOMO_VERSION": g["mihomo_version"],
        "MIHOMO_IMAGE": g["mihomo_image"],
        "GATEWAY_TZ": g["timezone"],
        "PROJECT_DIR_SETTING": g["project_dir"],
        "LAN_IFACE": n["lan_interface"],
        "LAN_ADDR": n["lan_address"],
        "LAN_CIDR": n["lan_cidr"],
        "UPSTREAM_GW": n["upstream_gateway"],
        "LAN_DNS": n["lan_dns"],
        "IPV4_FORWARDING": "true" if n["ipv4_forwarding"] else "false",
        "IPV6_ENABLED": "true" if n["ipv6_enabled"] else "false",
        "IPV6_BLOCK_FORWARDED": "true" if n["ipv6_block_forwarded"] else "false",
        "TUN_DEV": n["tun"]["device"],
        "TUN_STACK": n["tun"]["stack"],
        "TUN_MTU": str(n["tun"]["mtu"]),
        "FIREWALL_MODE": fw["mode"],
        "MANAGE_FORWARD_RULES": "true" if fw["manage_forward_rules"] else "false",
        "DNS_HIJACK": "true" if fw["dns_hijack"] else "false",
        "DNS_HIJACK_EXCLUDE": " ".join(fw["dns_hijack_exclude"]),
        "EXCLUDED_ROUTES": " ".join(n["excluded_routes"]),
        "VLESS_SERVER": v["server"],
        "VLESS_SERVER_IP": vless_ip,
        "VLESS_PORT": str(v["port"]),
        "VLESS_NETWORK": v["network"],
        "VLESS_SNI": v["servername"] or "",
        "VLESS_FLOW": v.get("flow") or "",
        "VLESS_FP": v.get("client_fingerprint") or "",
        "CONTROLLER_HOST": dk["controller_host"],
        "CONTROLLER_PORT": str(dk["controller_port"]),
        "MIXED_PORT": str(dk["mixed_port"]),
        "CONTROLLER_SECRET_FILE": str(gwcommon.PROJECT_DIR / gwcommon.SECRET_REL),
        "DNS_LISTEN": d["listen"],
        "DNS_FAKE_IP_RANGE": d["fake_ip_range"],
        "BACKUP_KEEP": str(normalized["backup"]["keep"]),
        "BACKUP_DIR": normalized["backup"]["dir"],
    }
    for key, val in values.items():
        print(f"export {key}={shlex.quote(str(val))}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
