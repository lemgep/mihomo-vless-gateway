#!/usr/bin/env python3
"""Генератор конфигурации простого VLESS-шлюза.

Подкоманды:
    init       разобрать vless://, определить сеть и записать gateway.yaml,
               generated/config.yaml, data/config.yaml и .env
    render     перегенерировать файлы из существующего gateway.yaml
    check-url  только проверить ссылку (ничего не пишет)
    env        вывести shell-переменные для bash-скриптов
    routeros   вывести готовые команды для MikroTik
    summary    короткая сводка по конфигурации
"""

from __future__ import annotations

import argparse
import ipaddress
import json
import os
import shlex
import subprocess
import sys
from pathlib import Path
from typing import Any

import yaml

sys.path.insert(0, str(Path(__file__).resolve().parent))

from vless_url import (  # noqa: E402
    VlessUrlError,
    build_mihomo_proxy,
    parse_vless_url,
    public_summary,
)

PROJECT_DIR = Path(__file__).resolve().parent.parent
DEFAULT_GATEWAY_FILE = PROJECT_DIR / "gateway.yaml"
GENERATED_DIR = PROJECT_DIR / "generated"
DATA_DIR = PROJECT_DIR / "data"

DEFAULT_IMAGE = "metacubex/mihomo"
DEFAULT_VERSION = "v1.19.34"
DEFAULT_MTU = 1400
DEFAULT_TUN = "mihomo0"
DEFAULT_MIXED_PORT = 7890
DEFAULT_CONTROLLER_PORT = 9090


def die(message: str, code: int = 1) -> None:
    sys.stderr.write(f"ERROR: {message}\n")
    raise SystemExit(code)


def _write(path: Path, text: str, mode: int = 0o600) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(path.name + ".tmp")
    tmp.write_text(text, encoding="utf-8")
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def _read_url(args: argparse.Namespace) -> str:
    if getattr(args, "url_stdin", False):
        return sys.stdin.read().strip()
    if getattr(args, "url", None):
        return args.url.strip()
    die("Укажите ссылку: --url-stdin (безопасно) или --url")


def _ip_json(*args: str) -> list[dict[str, Any]]:
    try:
        proc = subprocess.run(
            ["ip", "-j", *args], check=True, capture_output=True, text=True
        )
    except FileNotFoundError:
        die("Команда 'ip' не найдена. Установите пакет iproute2.")
    except subprocess.CalledProcessError as exc:
        die(f"Не удалось выполнить 'ip -j {' '.join(args)}': {exc.stderr.strip()}")
    try:
        return json.loads(proc.stdout or "[]")
    except json.JSONDecodeError:
        die("Не удалось разобрать вывод 'ip -j'. Нужен iproute2 >= 4.15.")


def detect_network(iface: str | None = None) -> dict[str, str]:
    """Определить LAN-интерфейс, адрес/маску и upstream-шлюз по default route."""

    routes = _ip_json("route", "show", "default")
    if not routes:
        die("Не найден default route. Настройте сеть VM и повторите.")

    route = min(routes, key=lambda item: int(item.get("metric") or 0))
    route_dev = str(route.get("dev") or "")
    upstream = str(route.get("gateway") or "")
    dev = iface or route_dev
    if not dev:
        die("Не удалось определить сетевой интерфейс (нет dev у default route).")
    if not upstream:
        die("Не удалось определить upstream-шлюз из default route.")
    if iface and route_dev and iface != route_dev:
        sys.stderr.write(
            f"WARNING: интерфейс {iface} отличается от default route ({route_dev}); "
            f"upstream взят из default route: {upstream}\n"
        )

    addrs = _ip_json("-4", "addr", "show", "dev", dev)
    if not addrs:
        die(f"Интерфейс {dev} не найден.")
    inet = None
    for addr in addrs[0].get("addr_info", []):
        if addr.get("family") == "inet" and addr.get("scope", "global") == "global":
            inet = addr
            break
    if not inet:
        die(f"На интерфейсе {dev} нет глобального IPv4-адреса.")

    address = str(inet["local"])
    prefix = int(inet["prefixlen"])
    cidr = str(ipaddress.ip_network(f"{address}/{prefix}", strict=False))

    try:
        same_subnet = ipaddress.ip_address(upstream) in ipaddress.ip_network(cidr)
    except ValueError:
        same_subnet = False
    if not same_subnet:
        sys.stderr.write(
            f"WARNING: шлюз {upstream} не входит в подсеть {cidr}. "
            "Проверьте сетевое окружение.\n"
        )

    return {
        "lan_interface": dev,
        "lan_address": address,
        "lan_cidr": cidr,
        "upstream_gateway": upstream,
    }


def resolve_server_ips(server: str) -> list[str]:
    """Best-effort: IPv4-адреса VLESS-сервера для исключения из маркировки."""

    try:
        addr = ipaddress.ip_address(server)
        return [server] if addr.version == 4 else []
    except ValueError:
        pass
    try:
        proc = subprocess.run(
            ["getent", "ahostsv4", server],
            capture_output=True,
            text=True,
            timeout=5,
        )
    except FileNotFoundError:
        sys.stderr.write("WARNING: getent не найден, IP VLESS-сервера не определён\n")
        return []
    except subprocess.TimeoutExpired:
        sys.stderr.write(f"WARNING: таймаут DNS для {server}\n")
        return []

    ips: list[str] = []
    for line in proc.stdout.splitlines():
        fields = line.split()
        if not fields:
            continue
        try:
            addr = ipaddress.ip_address(fields[-1])
        except ValueError:
            continue
        if addr.version == 4 and str(addr) not in ips:
            ips.append(str(addr))
    if not ips:
        sys.stderr.write(f"WARNING: не удалось разрешить {server} в IPv4\n")
    return ips


def load_gateway(path: Path) -> dict[str, Any]:
    if not path.is_file():
        die(f"Не найден {path}. Сначала выполните: sudo ./setup.sh")
    with path.open("r", encoding="utf-8") as handle:
        data = yaml.safe_load(handle) or {}
    for key in ("vless_url", "network", "tun", "mihomo"):
        if key not in data:
            die(f"{path}: отсутствует секция {key!r}. Перезапустите setup.sh")
    return data


def load_secret(path: Path) -> str:
    if path.is_file():
        secret = path.read_text(encoding="utf-8").strip()
        if secret:
            return secret
    secret = os.urandom(16).hex()
    _write(path, secret + "\n", 0o600)
    return secret


def build_config(gateway: dict[str, Any]) -> dict[str, Any]:
    params = parse_vless_url(str(gateway["vless_url"]))
    proxy = build_mihomo_proxy(params)
    secret = load_secret(DATA_DIR / "controller.secret")
    tun_cfg = gateway.get("tun") or {}
    mihomo_cfg = gateway.get("mihomo") or {}

    return {
        "mixed-port": int(mihomo_cfg.get("mixed_port", DEFAULT_MIXED_PORT)),
        "allow-lan": False,
        "bind-address": "127.0.0.1",
        "mode": "rule",
        "log-level": "warning",
        "ipv6": False,
        "unified-delay": True,
        "tcp-concurrent": True,
        "external-controller": (
            f"127.0.0.1:{int(mihomo_cfg.get('controller_port', DEFAULT_CONTROLLER_PORT))}"
        ),
        "secret": secret,
        "dns": {"enable": False},
        "tun": {
            "enable": True,
            "stack": str(tun_cfg.get("stack", "mixed")),
            "device": str(tun_cfg.get("device", DEFAULT_TUN)),
            "auto-route": False,
            "auto-redirect": False,
            "auto-detect-interface": True,
            "strict-route": False,
            "mtu": int(tun_cfg.get("mtu", DEFAULT_MTU)),
        },
        "proxies": [proxy],
        "proxy-groups": [
            {"name": "VLESS", "type": "select", "proxies": [proxy["name"]]},
        ],
        "rules": ["MATCH,VLESS"],
    }


def render_files(gateway: dict[str, Any], gateway_path: Path) -> dict[str, Any]:
    GENERATED_DIR.mkdir(parents=True, exist_ok=True)
    DATA_DIR.mkdir(parents=True, exist_ok=True)

    config = build_config(gateway)
    header = (
        "# Сгенерировано py/render_config.py. Не редактируйте вручную.\n"
        f"# Источник: {gateway_path.name}\n"
    )
    body = yaml.safe_dump(config, sort_keys=False, allow_unicode=True)
    _write(GENERATED_DIR / "config.yaml", header + body, 0o600)
    _write(DATA_DIR / "config.yaml", header + body, 0o600)

    mihomo_cfg = gateway.get("mihomo") or {}
    env_lines = [
        f"MIHOMO_IMAGE={mihomo_cfg.get('image', DEFAULT_IMAGE)}",
        f"MIHOMO_VERSION={mihomo_cfg.get('version', DEFAULT_VERSION)}",
        f"COMPOSE_PROJECT_NAME={mihomo_cfg.get('container_name', 'mihomo-gateway')}",
        f"CONTROLLER_PORT={int(mihomo_cfg.get('controller_port', DEFAULT_CONTROLLER_PORT))}",
        f"MIXED_PORT={int(mihomo_cfg.get('mixed_port', DEFAULT_MIXED_PORT))}",
        f"TUN_DEVICE={gateway.get('tun', {}).get('device', DEFAULT_TUN)}",
    ]
    _write(PROJECT_DIR / ".env", "\n".join(env_lines) + "\n", 0o600)
    return config


def cmd_init(args: argparse.Namespace) -> int:
    url = _read_url(args)
    params = parse_vless_url(url)

    if args.reuse:
        gateway = load_gateway(Path(args.gateway))
        network = dict(gateway["network"])
        tun = dict(gateway["tun"])
        mihomo = dict(gateway["mihomo"])
    else:
        network = detect_network(args.iface)
        tun = {
            "device": args.tun_device or DEFAULT_TUN,
            "stack": "mixed",
            "mtu": int(args.mtu or DEFAULT_MTU),
        }
        mihomo = {
            "image": args.image or DEFAULT_IMAGE,
            "version": args.version or DEFAULT_VERSION,
            "container_name": "mihomo-gateway",
            "mixed_port": DEFAULT_MIXED_PORT,
            "controller_port": DEFAULT_CONTROLLER_PORT,
        }

    if args.iface and args.iface != network.get("lan_interface"):
        network = detect_network(args.iface)
    if args.mtu:
        tun["mtu"] = int(args.mtu)
    if args.image:
        mihomo["image"] = args.image
    if args.version:
        mihomo["version"] = args.version

    server_ips = resolve_server_ips(params.server)
    gateway = {
        "version": 2,
        "vless_url": url,
        "vless_server_ips": server_ips,
        "network": network,
        "tun": tun,
        "mihomo": mihomo,
    }

    gateway_path = Path(args.gateway)
    body = (
        "# Настройки простого VLESS-шлюза. Файл содержит секреты (chmod 600).\n"
        + yaml.safe_dump(gateway, sort_keys=False, allow_unicode=True)
    )
    _write(gateway_path, body, 0o600)
    config = render_files(gateway, gateway_path)

    summary = {
        "gateway_file": str(gateway_path),
        "vless": public_summary(params),
        "vless_server_ips": server_ips,
        "network": network,
        "tun": tun,
        "mihomo": mihomo,
        "rules": config["rules"],
    }
    if args.json:
        print(json.dumps(summary, ensure_ascii=False, indent=2))
    else:
        _print_summary(summary)
    return 0


def cmd_render(args: argparse.Namespace) -> int:
    gateway_path = Path(args.gateway)
    gateway = load_gateway(gateway_path)
    render_files(gateway, gateway_path)
    print(f"OK: {GENERATED_DIR / 'config.yaml'} и {DATA_DIR / 'config.yaml'} обновлены")
    return 0


def cmd_check_url(args: argparse.Namespace) -> int:
    params = parse_vless_url(_read_url(args))
    print(json.dumps(public_summary(params), ensure_ascii=False, indent=2))
    return 0


def cmd_summary(args: argparse.Namespace) -> int:
    gateway = load_gateway(Path(args.gateway))
    params = parse_vless_url(str(gateway["vless_url"]))
    summary = {
        "vless": public_summary(params),
        "vless_server_ips": gateway.get("vless_server_ips", []),
        "network": gateway["network"],
        "tun": gateway["tun"],
        "mihomo": gateway["mihomo"],
    }
    print(json.dumps(summary, ensure_ascii=False, indent=2))
    return 0


def cmd_env(args: argparse.Namespace) -> int:
    gateway = load_gateway(Path(args.gateway))
    network = gateway["network"]
    tun = gateway["tun"]
    params = parse_vless_url(str(gateway["vless_url"]))
    ips = " ".join(gateway.get("vless_server_ips") or [])

    values = {
        "LAN_IFACE": network["lan_interface"],
        "LAN_ADDR": network["lan_address"],
        "LAN_CIDR": network["lan_cidr"],
        "UPSTREAM_GW": network["upstream_gateway"],
        "TUN_DEV": tun.get("device", DEFAULT_TUN),
        "TUN_MTU": str(tun.get("mtu", DEFAULT_MTU)),
        "MIXED_PORT": str((gateway.get("mihomo") or {}).get("mixed_port", DEFAULT_MIXED_PORT)),
        "CONTROLLER_PORT": str(
            (gateway.get("mihomo") or {}).get("controller_port", DEFAULT_CONTROLLER_PORT)
        ),
        "VLESS_SERVER": params.server,
        "VLESS_PORT": str(params.port),
        "VLESS_SERVER_IPS": ips,
        "FWMARK": "0x1",
        "TABLE_ID": "100",
        "RULE_PRIORITY": "1000",
        "NFT_TABLE": "mihomo_gw",
    }
    for key, value in values.items():
        print(f"export {key}={shlex.quote(str(value))}")
    return 0


def cmd_routeros(args: argparse.Namespace) -> int:
    gateway = load_gateway(Path(args.gateway))
    network = gateway["network"]
    lan_cidr = network["lan_cidr"]
    gw = network["lan_address"]
    tun = gateway["tun"].get("device", DEFAULT_TUN)

    out: list[str] = []
    out.append("# Mihomo-шлюз: " + gw + " (" + lan_cidr + ")")
    out.append("# Выберите ОДИН режим. DNS оставьте на роутере.")
    out.append("")
    out.append("## Режим A — клиенты получают шлюз по DHCP (быстро, без hairpin)")
    out.append(f'/ip dhcp-server network set [find address="{lan_cidr}"] gateway={gw}')
    out.append("")
    out.append("## Режим B — роутер отправляет в шлюз трафик всех LAN-клиентов")
    out.append("/routing table add name=vless fib")
    out.append("/ip firewall mangle")
    out.append(
        f'add chain=prerouting src-address={gw} action=accept '
        'comment="mihomo-gw: gateway itself"'
    )
    out.append(
        f'add chain=prerouting src-address={lan_cidr} dst-address={lan_cidr} '
        'action=accept comment="mihomo-gw: lan"'
    )
    out.append(
        f'add chain=prerouting src-address={lan_cidr} action=mark-routing '
        'new-routing-mark=vless comment="mihomo-gw: to vless"'
    )
    out.append(
        f'/ip route add dst-address=0.0.0.0/0 gateway={gw} '
        'routing-table=vless comment="mihomo-gw"'
    )
    out.append("")
    out.append("## Режим C — только выбранные клиенты (адрес-лист на роутере)")
    client_ip = str(ipaddress.ip_network(lan_cidr, strict=False).network_address + 99)
    out.append(
        f'/ip firewall address-list add list=via-vless address={client_ip} '
        'comment="PC1: замените на адрес клиента"'
    )
    out.append("/routing table add name=vless fib")
    out.append(
        f'/ip firewall mangle add chain=prerouting src-address-list=via-vless '
        f'dst-address={lan_cidr} action=accept comment="mihomo-gw: lan"'
    )
    out.append(
        '/ip firewall mangle add chain=prerouting src-address-list=via-vless '
        'action=mark-routing new-routing-mark=vless comment="mihomo-gw"'
    )
    out.append(
        f'/ip route add dst-address=0.0.0.0/0 gateway={gw} '
        'routing-table=vless comment="mihomo-gw"'
    )
    out.append("")
    out.append("## Откат")
    out.append('/ip firewall mangle remove [find comment~"mihomo-gw"]')
    out.append('/ip route remove [find comment="mihomo-gw"]')
    out.append('/routing table remove [find name="vless"]')
    out.append("")
    out.append(f"# Проверка на шлюзе: ip route show table 100 | grep {tun}")
    print("\n".join(out))
    return 0


def _print_summary(summary: dict[str, Any]) -> None:
    vless = summary["vless"]
    network = summary["network"]
    print("OK: конфигурация создана")
    print(f"  ссылка   : {vless['name']} ({vless['server']}:{vless['port']})")
    print(
        f"  транспорт: {vless['network']}, security={vless['security']}, "
        f"sni={vless['servername']}"
    )
    print(
        f"  шлюз     : {network['lan_address']} ({network['lan_cidr']}) "
        f"via {network['lan_interface']}"
    )
    print(f"  upstream : {network['upstream_gateway']}")
    print(f"  TUN      : {summary['tun'].get('device')} mtu={summary['tun'].get('mtu')}")
    print(f"  правила  : {', '.join(summary['rules'])}")
    print("  файлы    : gateway.yaml (600), generated/config.yaml, data/config.yaml")


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Генератор VLESS-шлюза")
    parser.add_argument(
        "--gateway", default=str(DEFAULT_GATEWAY_FILE), help="путь к gateway.yaml"
    )
    sub = parser.add_subparsers(dest="command", required=True)

    init = sub.add_parser("init", help="создать gateway.yaml и конфиги")
    init.add_argument("--url", help="VLESS-ссылка (попадает в ps/history)")
    init.add_argument("--url-stdin", action="store_true", help="читать ссылку из stdin")
    init.add_argument("--iface", help="LAN-интерфейс (по умолчанию из default route)")
    init.add_argument("--mtu", type=int, help=f"MTU TUN (по умолчанию {DEFAULT_MTU})")
    init.add_argument("--tun-device", help=f"имя TUN (по умолчанию {DEFAULT_TUN})")
    init.add_argument("--image", help=f"образ Mihomo (по умолчанию {DEFAULT_IMAGE})")
    init.add_argument("--version", help=f"версия Mihomo (по умолчанию {DEFAULT_VERSION})")
    init.add_argument("--reuse", action="store_true", help="сохранить сеть/TUN из gateway.yaml")
    init.add_argument("--json", action="store_true")
    init.set_defaults(func=cmd_init)

    render = sub.add_parser("render", help="перегенерировать конфиги")
    render.set_defaults(func=cmd_render)

    check = sub.add_parser("check-url", help="проверить ссылку без записи файлов")
    check.add_argument("--url")
    check.add_argument("--url-stdin", action="store_true")
    check.set_defaults(func=cmd_check_url)

    env = sub.add_parser("env", help="shell-переменные для bash")
    env.set_defaults(func=cmd_env)

    routeros = sub.add_parser("routeros", help="команды для MikroTik")
    routeros.set_defaults(func=cmd_routeros)

    summary = sub.add_parser("summary", help="сводка в JSON")
    summary.set_defaults(func=cmd_summary)
    return parser


def main() -> int:
    parser = build_parser()
    args = parser.parse_args()
    try:
        return int(args.func(args))
    except VlessUrlError as exc:
        die(f"VLESS-ссылка: {exc}")
    except (OSError, yaml.YAMLError) as exc:
        die(f"Ошибка ввода-вывода/конфигурации: {exc}")


if __name__ == "__main__":
    raise SystemExit(main())
