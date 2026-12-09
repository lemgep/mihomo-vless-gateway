#!/usr/bin/env python3
"""generate_config.py - валидирует settings.yaml и генерирует config.yaml/.env."""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent))

import gwcommon  # noqa: E402


def main() -> int:
    ap = argparse.ArgumentParser(description="Генератор конфигурации Mihomo Gateway")
    ap.add_argument("--settings", default=str(gwcommon.PROJECT_DIR / "settings.yaml"))
    ap.add_argument(
        "--allow-placeholder",
        action="store_true",
        help="разрешить заглушку vless.server (для dry-run/тестов)",
    )
    ap.add_argument("--dry-run", action="store_true", help="только проверить, не писать файлы")
    ap.add_argument(
        "--no-interface-check",
        action="store_true",
        help="не проверять наличие LAN-интерфейса (для генерации на другом хосте)",
    )
    ap.add_argument("--json", action="store_true", help="вывести сводку в JSON")
    args = ap.parse_args()

    try:
        normalized, config, _secret = gwcommon.generate(
            args.settings,
            allow_placeholder=args.allow_placeholder,
            check_interface=not args.no_interface_check,
            dry_run=args.dry_run,
            create_secret=not args.dry_run,
        )
    except gwcommon.SettingsError as exc:
        sys.stderr.write(f"ERROR: {exc}\n")
        return 1

    summary = gwcommon.build_summary(normalized)
    if args.dry_run:
        print("OK: settings.yaml валиден (dry-run, файлы не записаны)")
    else:
        print("OK: конфигурация сгенерирована")
        print(f"  config : {gwcommon.PROJECT_DIR / 'generated' / 'config.yaml'}")
        print(f"  env    : {gwcommon.PROJECT_DIR / '.env'}")
    if args.json:
        print(json.dumps(summary, ensure_ascii=False, indent=2))
    else:
        print(f"  gateway: {summary['gateway_name']}")
        print(f"  lan    : {summary['lan_address']} ({summary['lan_cidr']}) if={summary['lan_interface']}")
        print(f"  tun    : {summary['tun_device']} stack={summary['tun_stack']}")
        print(f"  vless  : {summary['vless_server']} (placeholder={summary['vless_server_is_placeholder']})")
        print(f"  failover: {summary['failover_enabled']}")
        print(f"  providers: {', '.join(summary['rule_providers']) or '-'}")
        print(f"  openai domains: {summary['openai_domains_count']}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
