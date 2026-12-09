#!/usr/bin/env python3
"""
gwcommon.py - общая логика Portable Mihomo Gateway.

Содержит:
  * загрузку и строгую валидацию settings.yaml;
  * автоопределение LAN-интерфейса;
  * построение итогового config.yaml для Mihomo;
  * построение .env для docker compose;
  * работу с controller secret.

Модуль не содержит секретов в исходниках и не печатает их.
"""

from __future__ import annotations

import ipaddress
import json
import os
import re
import secrets
import shutil
import subprocess
import sys
from pathlib import Path
from typing import Any

try:
    import yaml
except ImportError:  # pragma: no cover
    sys.stderr.write(
        "FATAL: не найден PyYAML. Установите python3-yaml\n"
        "       sudo apt-get install -y python3-yaml\n"
    )
    raise SystemExit(2)

PROJECT_DIR = Path(__file__).resolve().parent.parent
PLACEHOLDER_SERVER = "REPLACE_WITH_VLESS_SERVER_IP"
SECRET_REL = Path("data") / "controller.secret"
OPENAI_TEMPLATE = PROJECT_DIR / "config" / "templates" / "openai-domains.yaml"

LOG_LEVELS = {"silent", "error", "warning", "info", "debug"}
RESTART_POLICIES = {"unless-stopped", "always", "on-failure", "no"}
STACKS = {"mixed", "gvisor", "system", "mips"}
NETWORKS = {"tcp", "ws", "grpc"}
BEHAVIORS = {"domain", "ipcidr", "classical"}
FORMATS = {"mrs", "yaml", "text"}
FINGERPRINTS = {
    "chrome", "firefox", "safari", "ios", "android", "edge", "360",
    "qq", "random", "randomized",
}
FLOWS = {"", "xtls-rprx-vision", "xtls-rprx-vision-udp443"}


class SettingsError(Exception):
    """Ошибка конфигурации. Сообщение безопасно показывать пользователю."""


# --------------------------------------------------------------------------- #
#  Утилиты
# --------------------------------------------------------------------------- #
def _get(d: Any, *keys: str, default: Any = None) -> Any:
    cur = d
    for k in keys:
        if not isinstance(cur, dict) or k not in cur:
            return default
        cur = cur[k]
    return cur


def _is_ipv4(value: str) -> bool:
    try:
        ipaddress.IPv4Address(str(value))
        return True
    except (ValueError, TypeError):
        return False


def _is_ip(value: str) -> bool:
    try:
        ipaddress.ip_address(str(value))
        return True
    except (ValueError, TypeError):
        return False


def _net(value: str) -> ipaddress._BaseNetwork:
    return ipaddress.ip_network(str(value), strict=False)


_HOST_RE = re.compile(r"^(?=.{1,253}$)(?!-)[A-Za-z0-9_-]{1,63}(?<!-)(\.(?!-)[A-Za-z0-9_-]{1,63}(?<!-))*\.?$")
_UUID_RE = re.compile(r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$")
_KEY_RE = re.compile(r"^[A-Za-z0-9_-]{43,44}=?$")
_SHORTID_RE = re.compile(r"^[0-9a-fA-F]{0,16}$")
_IFACE_RE = re.compile(r"^[A-Za-z0-9_.:-]{1,15}$")
_PROVIDER_RE = re.compile(r"^[a-z0-9][a-z0-9_-]{0,31}$")
_DURATION_RE = re.compile(r"^\d+(ms|s|m|h)$")


def clean_domain(value: str) -> str:
    """Нормализует домен для DOMAIN-SUFFIX."""
    d = str(value).strip().lower()
    for prefix in ("+.", "*.", "."):
        if d.startswith(prefix):
            d = d[len(prefix):]
    return d.rstrip(".")


def is_placeholder_server(server: str) -> bool:
    s = str(server).strip()
    return s == PLACEHOLDER_SERVER or s.startswith("REPLACE_WITH") or s == ""


# --------------------------------------------------------------------------- #
#  Автоопределение интерфейса
# --------------------------------------------------------------------------- #
def list_ipv4_addresses() -> list[dict[str, str]]:
    """Возвращает [{ifname, address, prefixlen}] из `ip -o -4 addr`."""
    result: list[dict[str, str]] = []
    try:
        out = subprocess.check_output(
            ["ip", "-o", "-4", "addr", "show"], text=True, stderr=subprocess.DEVNULL
        )
    except (OSError, subprocess.CalledProcessError):
        return result
    for line in out.splitlines():
        # 2: eth0    inet 192.168.210.137/24 brd ...
        parts = line.split()
        if len(parts) < 4 or parts[2] != "inet":
            continue
        ifname = parts[1].rstrip(":")
        addr = parts[3].split("/")[0]
        prefix = parts[3].split("/")[1] if "/" in parts[3] else ""
        result.append({"ifname": ifname, "address": addr, "prefixlen": prefix})
    return result


def detect_interface(lan_address: str) -> str | None:
    candidates = [a["ifname"] for a in list_ipv4_addresses() if a["address"] == lan_address]
    # исключаем виртуальные интерфейсы, если есть физический
    physical = [c for c in candidates if not c.startswith(("docker", "br-", "veth", "virbr"))]
    if len(physical) == 1:
        return physical[0]
    if len(candidates) == 1:
        return candidates[0]
    return None


def interface_exists(ifname: str) -> bool:
    return Path(f"/sys/class/net/{ifname}").exists()


# --------------------------------------------------------------------------- #
#  Загрузка и валидация
# --------------------------------------------------------------------------- #
def load_settings(path: str | Path) -> dict:
    p = Path(path)
    if not p.is_file():
        raise SettingsError(f"Файл настроек не найден: {p}")
    try:
        data = yaml.safe_load(p.read_text(encoding="utf-8"))
    except yaml.YAMLError as exc:
        raise SettingsError(f"Некорректный YAML в {p}: {exc}") from exc
    if not isinstance(data, dict):
        raise SettingsError(f"{p}: ожидается YAML-объект (mapping) верхнего уровня")
    return data


def validate_settings(
    raw: dict,
    *,
    allow_placeholder: bool = False,
    check_interface: bool = True,
) -> dict:
    """Валидирует и нормализует настройки. Возвращает dict с derived-полями."""
    errors: list[str] = []
    warnings: list[str] = []

    def err(msg: str) -> None:
        errors.append(msg)

    def warn(msg: str) -> None:
        warnings.append(msg)

    # ---- обязательные секции -------------------------------------------------
    for section in ("general", "network", "dns", "vless", "routing", "docker"):
        if not isinstance(raw.get(section), dict):
            err(f"Отсутствует обязательная секция '{section}' (YAML mapping)")
    if errors:
        raise SettingsError("Ошибки настроек:\n  - " + "\n  - ".join(errors))

    g = raw["general"]
    n = raw["network"]
    d = raw["dns"]
    v = raw["vless"]
    r = raw["routing"]
    dk = raw["docker"]

    # ---- general ------------------------------------------------------------
    if not str(g.get("gateway_name", "")).strip():
        err("general.gateway_name не может быть пустым")
    version = str(g.get("mihomo_version", "")).strip()
    if not re.match(r"^v?\d+\.\d+\.\d+(-[A-Za-z0-9.]+)?$", version):
        err(f"general.mihomo_version='{version}' не похож на зафиксированную версию (пример: v1.19.34)")
    if version.lower() == "latest":
        err("general.mihomo_version не может быть 'latest'")
    if not str(g.get("mihomo_image", "")).strip():
        err("general.mihomo_image пуст")
    if str(g.get("log_level", "")).lower() not in LOG_LEVELS:
        err(f"general.log_level должен быть одним из {sorted(LOG_LEVELS)}")
    if str(g.get("restart_policy", "")).lower() not in RESTART_POLICIES:
        err(f"general.restart_policy должен быть одним из {sorted(RESTART_POLICIES)}")
    tz = str(g.get("timezone", "")).strip()
    if not tz:
        err("general.timezone пуст")
    elif Path("/usr/share/zoneinfo").is_dir() and not (Path("/usr/share/zoneinfo") / tz).exists():
        warn(f"Часовой пояс '{tz}' не найден в /usr/share/zoneinfo")

    # ---- network ------------------------------------------------------------
    lan_addr = str(n.get("lan_address", "")).strip()
    lan_cidr_raw = str(n.get("lan_cidr", "")).strip()
    gw = str(n.get("upstream_gateway", "")).strip()
    lan_dns = str(n.get("lan_dns", lan_addr)).strip()

    if not _is_ipv4(lan_addr):
        err(f"network.lan_address='{lan_addr}' не IPv4")
        lan_net = None
    else:
        try:
            lan_net = _net(lan_cidr_raw)
        except ValueError:
            err(f"network.lan_cidr='{lan_cidr_raw}' некорректен")
            lan_net = None
        if lan_net is not None:
            if lan_net.version != 4:
                err("network.lan_cidr должен быть IPv4")
            elif ipaddress.IPv4Address(lan_addr) not in lan_net:
                err(f"network.lan_address {lan_addr} не входит в {lan_cidr_raw}")
    if not _is_ipv4(gw):
        err(f"network.upstream_gateway='{gw}' не IPv4")
    elif gw == lan_addr:
        err("network.upstream_gateway не может совпадать с lan_address")
    if not _is_ipv4(lan_dns):
        err(f"network.lan_dns='{lan_dns}' не IPv4")
    elif lan_dns != lan_addr:
        err(
            "network.lan_dns должен совпадать с lan_address: "
            "Mihomo слушает DNS на адресе этого хоста"
        )
    if not isinstance(n.get("ipv4_forwarding"), bool):
        err("network.ipv4_forwarding должен быть true/false")

    ipv6 = n.get("ipv6") or {}
    if not isinstance(ipv6, dict):
        err("network.ipv6 должен быть mapping")
        ipv6 = {}

    excluded = n.get("excluded_routes") or []
    if not isinstance(excluded, list) or not all(isinstance(x, str) for x in excluded):
        err("network.excluded_routes должен быть списком CIDR-строк")
        excluded = []
    for cidr in excluded:
        try:
            _net(cidr)
        except ValueError:
            err(f"network.excluded_routes: некорректный CIDR '{cidr}'")

    tun = n.get("tun") or {}
    if not isinstance(tun, dict):
        err("network.tun должен быть mapping")
        tun = {}
    tun_dev = str(tun.get("device", "mihomo0")).strip()
    if not _IFACE_RE.match(tun_dev):
        err(f"network.tun.device='{tun_dev}' некорректное имя интерфейса")
    if str(tun.get("stack", "")).lower() not in STACKS:
        err(f"network.tun.stack должен быть одним из {sorted(STACKS)}")
    try:
        mtu = int(tun.get("mtu", 1500))
        if not 576 <= mtu <= 9000:
            err("network.tun.mtu должен быть 576..9000")
    except (TypeError, ValueError):
        err("network.tun.mtu должен быть числом")
        mtu = 1500

    fw = n.get("firewall") or {}
    if not isinstance(fw, dict):
        err("network.firewall должен быть mapping")
        fw = {}
    if str(fw.get("mode", "nftables")) not in ("nftables", "iptables"):
        err("network.firewall.mode: поддерживаются 'nftables' и 'iptables' (iptables-nft)")
    dns_hijack = bool(fw.get("dns_hijack", True))
    dns_hijack_exclude = fw.get("dns_hijack_exclude") or []
    if not isinstance(dns_hijack_exclude, list):
        err("network.firewall.dns_hijack_exclude должен быть списком")
        dns_hijack_exclude = []
    for item in dns_hijack_exclude:
        try:
            _net(item)
        except (ValueError, TypeError):
            err(f"network.firewall.dns_hijack_exclude: некорректный адрес '{item}'")

    lan_iface_setting = str(n.get("lan_interface", "auto")).strip()
    if lan_iface_setting and lan_iface_setting != "auto":
        if not _IFACE_RE.match(lan_iface_setting):
            err(f"network.lan_interface='{lan_iface_setting}' некорректное имя")
        lan_iface = lan_iface_setting
        if check_interface and not interface_exists(lan_iface):
            err(f"network.lan_interface '{lan_iface}' не существует на этом хосте")
    else:
        if check_interface:
            lan_iface = detect_interface(lan_addr) or ""
            if not lan_iface:
                err(
                    "Не удалось однозначно определить LAN-интерфейс по адресу "
                    f"{lan_addr}. Укажите network.lan_interface явно (ip -br addr)."
                )
        else:
            lan_iface = "auto"

    # ---- dns ----------------------------------------------------------------
    if not isinstance(d.get("enable"), bool):
        err("dns.enable должен быть true/false")
    dns_listen = str(d.get("listen", "") or "").strip()
    if not dns_listen:
        dns_listen = f"{lan_addr}:53"
    else:
        if ":" not in dns_listen:
            err("dns.listen должен быть в формате host:port или пустым")
        else:
            host, _, port = dns_listen.rpartition(":")
            if not _is_ip(host):
                err(f"dns.listen: '{host}' должен быть IP-адресом")
            if host != lan_addr:
                err(f"dns.listen должен слушать lan_address ({lan_addr}), а не {host}")
            try:
                if int(port) != 53:
                    warn("dns.listen использует не 53 порт; клиенты по умолчанию используют 53")
            except ValueError:
                err("dns.listen: некорректный порт")
    enhanced = str(d.get("enhanced_mode", "fake-ip"))
    if enhanced not in ("fake-ip", "redir-host"):
        err("dns.enhanced_mode должен быть 'fake-ip' или 'redir-host'")
    fake_range_raw = str(d.get("fake_ip_range", "")).strip()
    try:
        fake_net = _net(fake_range_raw)
        if fake_net.version != 4:
            err("dns.fake_ip_range должен быть IPv4")
        if lan_net is not None and fake_net.overlaps(lan_net):
            err("dns.fake_ip_range пересекается с network.lan_cidr")
    except ValueError:
        err(f"dns.fake_ip_range='{fake_range_raw}' некорректен")
        fake_net = None

    def _strlist(key: str, required: bool = False) -> list[str]:
        val = d.get(key) or []
        if not isinstance(val, list) or not all(isinstance(x, str) for x in val):
            err(f"dns.{key} должен быть списком строк")
            return []
        if required and not val:
            err(f"dns.{key} не может быть пустым")
        return [x.strip() for x in val if x.strip()]

    fake_filter = _strlist("fake_ip_filter")
    default_ns = _strlist("default_nameserver", required=True)
    nameserver = _strlist("nameserver", required=True)
    direct_ns = _strlist("direct_nameserver", required=True)
    proxy_ns = _strlist("proxy_server_nameserver", required=True)
    local_dns = str(d.get("local_dns", "") or "").strip()
    if local_dns and not _is_ip(local_dns):
        err(f"dns.local_dns='{local_dns}' должен быть IP или пустым")
    local_domains = _strlist("local_domains")

    # ---- vless --------------------------------------------------------------
    server = str(v.get("server", "")).strip()
    server_placeholder = is_placeholder_server(server)
    if server_placeholder:
        if not allow_placeholder:
            err(
                "vless.server не заполнен. Впишите IP/домен VLESS-сервера в settings.yaml "
                "(поле vless.server). Для dry-run используйте --allow-placeholder."
            )
        effective_server = "203.0.113.10"  # TEST-NET-3, только для валидации
    else:
        if not (_is_ip(server) or _HOST_RE.match(server)):
            err(f"vless.server='{server}' не IP и не корректный hostname")
        effective_server = server

    try:
        vless_port = int(v.get("port", 0))
        if not 1 <= vless_port <= 65535:
            err("vless.port должен быть 1..65535")
    except (TypeError, ValueError):
        err("vless.port должен быть числом")
        vless_port = 0

    uuid = str(v.get("uuid", "")).strip()
    if not _UUID_RE.match(uuid):
        err("vless.uuid имеет некорректный формат (ожидается 8-4-4-4-12 hex)")

    network = str(v.get("network", "tcp")).strip()
    if network not in NETWORKS:
        err(f"vless.network должен быть одним из {sorted(NETWORKS)}")

    servername = str(v.get("servername", "")).strip()
    if not _HOST_RE.match(servername):
        err(f"vless.servername='{servername}' некорректный hostname")

    public_key = str(v.get("public_key", "")).strip()
    if not _KEY_RE.match(public_key):
        err("vless.public_key должен быть base64url-ключом REALITY (~43 символа)")

    short_id = str(v.get("short_id", "")).strip()
    if not _SHORTID_RE.match(short_id) or len(short_id) % 2 != 0:
        err("vless.short_id должен быть hex-строкой чётной длины (0..16)")

    flow = str(v.get("flow", "") or "").strip()
    if flow not in FLOWS:
        err(f"vless.flow должен быть одним из {sorted(FLOWS)}")
    cfp = str(v.get("client_fingerprint", "chrome")).strip()
    if cfp not in FINGERPRINTS:
        err(f"vless.client_fingerprint='{cfp}' не поддерживается")

    # Xray-core 26.9.8+ требует в REALITY гибридный ключ X25519MLKEM768.
    # Mihomo не включает его без явного флага support-x25519mlkem768.
    mlkem_raw = v.get("support_x25519mlkem768", True)
    if isinstance(mlkem_raw, bool):
        support_mlkem = mlkem_raw
    elif str(mlkem_raw).strip().lower() in ("true", "yes", "1", "on"):
        support_mlkem = True
    elif str(mlkem_raw).strip().lower() in ("false", "no", "0", "off"):
        support_mlkem = False
    else:
        err("vless.support_x25519mlkem768 должен быть true или false")

    # ---- routing ------------------------------------------------------------
    fail = r.get("failover") or {}
    if not isinstance(fail, dict):
        err("routing.failover должен быть mapping")
        fail = {}
    fail_enabled = bool(fail.get("enabled", True))
    health_url = str(fail.get("health_check_url", "")).strip()
    if fail_enabled and not re.match(r"^https?://", health_url):
        err("routing.failover.health_check_url должен начинаться с http(s)://")
    try:
        fail_interval = int(fail.get("interval", 180))
        if not 10 <= fail_interval <= 86400:
            err("routing.failover.interval должен быть 10..86400 секунд")
    except (TypeError, ValueError):
        err("routing.failover.interval должен быть числом")
        fail_interval = 180
    try:
        fail_timeout = int(fail.get("timeout_ms", 5000))
        if not 500 <= fail_timeout <= 60000:
            err("routing.failover.timeout_ms должен быть 500..60000")
    except (TypeError, ValueError):
        err("routing.failover.timeout_ms должен быть числом")
        fail_timeout = 5000
    try:
        fail_max = int(fail.get("max_failed_times", 3))
        if not 1 <= fail_max <= 20:
            err("routing.failover.max_failed_times должен быть 1..20")
    except (TypeError, ValueError):
        err("routing.failover.max_failed_times должен быть числом")
        fail_max = 3
    try:
        expected_status = int(fail.get("expected_status", 204))
        if not 100 <= expected_status <= 599:
            err("routing.failover.expected_status должен быть 100..599")
    except (TypeError, ValueError):
        err("routing.failover.expected_status должен быть числом")
        expected_status = 204

    providers_in = r.get("rule_providers") or {}
    if not isinstance(providers_in, dict):
        err("routing.rule_providers должен быть mapping")
        providers_in = {}
    providers: dict[str, dict] = {}
    for name, p in providers_in.items():
        if not _PROVIDER_RE.match(name):
            err(f"routing.rule_providers: имя '{name}' должно быть [a-z0-9_-]")
            continue
        if not isinstance(p, dict):
            err(f"routing.rule_providers.{name} должен быть mapping")
            continue
        if not bool(p.get("enabled", True)):
            continue
        behavior = str(p.get("behavior", "domain"))
        fmt = str(p.get("format", "mrs"))
        url = str(p.get("url", "")).strip()
        if behavior not in BEHAVIORS:
            err(f"rule_providers.{name}.behavior должен быть одним из {sorted(BEHAVIORS)}")
        if fmt not in FORMATS:
            err(f"rule_providers.{name}.format должен быть одним из {sorted(FORMATS)}")
        if not re.match(r"^https?://", url):
            err(f"rule_providers.{name}.url должен начинаться с http(s)://")
        try:
            interval = int(p.get("interval", 86400))
            if interval < 60:
                err(f"rule_providers.{name}.interval должен быть >= 60 секунд")
        except (TypeError, ValueError):
            err(f"rule_providers.{name}.interval должен быть числом")
            interval = 86400
        providers[name] = {
            "behavior": behavior,
            "format": fmt,
            "url": url,
            "interval": interval,
            "purpose": str(p.get("purpose", "")),
            "ext": "mrs" if fmt == "mrs" else ("yaml" if fmt == "yaml" else "txt"),
        }

    def _domlist(key: str) -> list[str]:
        val = r.get(key) or []
        if not isinstance(val, list) or not all(isinstance(x, str) for x in val):
            err(f"routing.{key} должен быть списком строк")
            return []
        return [clean_domain(x) for x in val if clean_domain(x)]

    openai_extra = _domlist("openai_domains")
    proxy_domains = _domlist("proxy_domains")
    direct_domains = _domlist("direct_domains")
    geoip = r.get("direct_geoip") or []
    if not isinstance(geoip, list) or not all(isinstance(x, str) for x in geoip):
        err("routing.direct_geoip должен быть списком кодов стран")
        geoip = []

    openai_base: list[str] = []
    if OPENAI_TEMPLATE.is_file():
        try:
            tpl = yaml.safe_load(OPENAI_TEMPLATE.read_text(encoding="utf-8")) or {}
            openai_base = [clean_domain(x) for x in (tpl.get("domains") or []) if clean_domain(x)]
        except yaml.YAMLError:
            warn("Не удалось прочитать config/templates/openai-domains.yaml")
    openai_domains = list(dict.fromkeys(openai_base + openai_extra))

    # ---- docker -------------------------------------------------------------
    ctrl = dk.get("controller") or {}
    if not isinstance(ctrl, dict):
        err("docker.controller должен быть mapping")
        ctrl = {}
    ctrl_host = str(ctrl.get("host", "127.0.0.1")).strip()
    if ctrl_host not in ("127.0.0.1", "::1", "localhost"):
        err("docker.controller.host должен быть loopback (127.0.0.1): dashboard нельзя публиковать")
    try:
        ctrl_port = int(ctrl.get("port", 9090))
        if not 1 <= ctrl_port <= 65535:
            err("docker.controller.port должен быть 1..65535")
    except (TypeError, ValueError):
        err("docker.controller.port должен быть числом")
        ctrl_port = 9090
    try:
        mixed_port = int(dk.get("mixed_port", 7890))
        if mixed_port != 0 and not 1 <= mixed_port <= 65535:
            err("docker.mixed_port должен быть 0 (выключен) или 1..65535")
    except (TypeError, ValueError):
        err("docker.mixed_port должен быть числом")
        mixed_port = 7890
    if mixed_port and mixed_port == ctrl_port:
        err("docker.mixed_port и docker.controller.port не должны совпадать")
    for p in (ctrl_port, mixed_port):
        if p == 53:
            err("Порт 53 занят DNS Mihomo, выберите другой административный порт")
    allow_lan = bool(dk.get("allow_lan", False))
    bind_address = str(dk.get("bind_address", "127.0.0.1")).strip()
    if not allow_lan and bind_address not in ("127.0.0.1", "::1", "localhost"):
        err("docker.bind_address должен быть loopback, если allow_lan=false")

    hc = dk.get("healthcheck") or {}
    for key, default in (("interval", "30s"), ("timeout", "5s"), ("start_period", "20s")):
        val = str(hc.get(key, default))
        if not _DURATION_RE.match(val):
            err(f"docker.healthcheck.{key}='{val}' некорректная длительность (например 30s)")
    try:
        hc_retries = int(hc.get("retries", 5))
        if not 1 <= hc_retries <= 30:
            err("docker.healthcheck.retries должен быть 1..30")
    except (TypeError, ValueError):
        err("docker.healthcheck.retries должен быть числом")
        hc_retries = 5

    lr = dk.get("log_rotation") or {}
    log_max_size = str(lr.get("max_size", "20m"))
    if not _DURATION_RE.match(log_max_size):
        err("docker.log_rotation.max_size некорректен (например 20m)")
    try:
        log_max_file = str(int(lr.get("max_file", 5)))
    except (TypeError, ValueError):
        err("docker.log_rotation.max_file должен быть числом")
        log_max_file = "5"

    backup_cfg = raw.get("backup") or {}
    try:
        backup_keep = int(backup_cfg.get("keep", 10))
        if backup_keep < 1:
            err("backup.keep должен быть >= 1")
    except (TypeError, ValueError):
        err("backup.keep должен быть числом")
        backup_keep = 10

    if errors:
        raise SettingsError("Ошибки настроек:\n  - " + "\n  - ".join(errors))

    for w in warnings:
        sys.stderr.write(f"WARN: {w}\n")

    return {
        "raw": raw,
        "general": {
            "gateway_name": str(g["gateway_name"]).strip(),
            "timezone": tz,
            "mihomo_version": version,
            "mihomo_image": str(g["mihomo_image"]).strip(),
            "project_dir": str(g.get("project_dir", "") or "").strip(),
            "log_level": str(g["log_level"]).lower(),
            "restart_policy": str(g["restart_policy"]).lower(),
        },
        "network": {
            "lan_interface": lan_iface,
            "lan_address": lan_addr,
            "lan_cidr": str(lan_net) if lan_net else lan_cidr_raw,
            "upstream_gateway": gw,
            "lan_dns": lan_dns,
            "ipv4_forwarding": bool(n.get("ipv4_forwarding", True)),
            "ipv6_enabled": bool(ipv6.get("enabled", False)),
            "ipv6_block_forwarded": bool(ipv6.get("block_forwarded", False)),
            "excluded_routes": [str(_net(x)) for x in excluded],
            "tun": {
                "device": tun_dev,
                "stack": str(tun.get("stack", "mixed")).lower(),
                "mtu": mtu,
                "auto_route": bool(tun.get("auto_route", False)),
                "auto_redirect": bool(tun.get("auto_redirect", False)),
                "auto_detect_interface": bool(tun.get("auto_detect_interface", True)),
            },
            "firewall": {
                "mode": str(fw.get("mode", "nftables")),
                "manage_forward_rules": bool(fw.get("manage_forward_rules", True)),
                "dns_hijack": dns_hijack,
                "dns_hijack_exclude": [str(_net(x)) for x in dns_hijack_exclude],
            },
        },
        "dns": {
            "enable": bool(d.get("enable", True)),
            "listen": dns_listen,
            "ipv6": bool(d.get("ipv6", False)),
            "enhanced_mode": enhanced,
            # Сохраняем исходную запись (например 198.19.0.1/16), потому что
            # Mihomo выводит адрес TUN именно из неё.
            "fake_ip_range": fake_range_raw,
            "fake_ip_filter": fake_filter,
            "default_nameserver": default_ns,
            "nameserver": nameserver,
            "direct_nameserver": direct_ns,
            "proxy_server_nameserver": proxy_ns,
            "local_dns": local_dns,
            "local_domains": local_domains,
            "use_hosts": bool(d.get("use_hosts", True)),
        },
        "vless": {
            "name": str(v.get("name", "vless-reality")).strip(),
            "server": effective_server,
            "server_is_placeholder": server_placeholder,
            "port": vless_port,
            "uuid": uuid,
            "network": network,
            "udp": bool(v.get("udp", True)),
            "tls": bool(v.get("tls", True)),
            "servername": servername,
            "public_key": public_key,
            "short_id": short_id,
            "flow": flow,
            "client_fingerprint": cfp,
            "support_x25519mlkem768": support_mlkem,
            "skip_cert_verify": bool(v.get("skip_cert_verify", False)),
            "ws_path": str(v.get("ws_path", "/") or "/"),
            "ws_host": str(v.get("ws_host", "") or ""),
            "grpc_service_name": str(v.get("grpc_service_name", "") or ""),
        },
        "routing": {
            "openai_domains": openai_domains,
            "proxy_domains": list(dict.fromkeys(proxy_domains)),
            "direct_domains": list(dict.fromkeys(direct_domains)),
            "direct_geoip": [str(x).upper() for x in geoip],
            "failover": {
                "enabled": fail_enabled,
                "health_check_url": health_url,
                "interval": fail_interval,
                "timeout_ms": fail_timeout,
                "max_failed_times": fail_max,
                "expected_status": expected_status,
                "lazy": bool(fail.get("lazy", False)),
            },
            "rule_providers": providers,
        },
        "docker": {
            "controller_host": ctrl_host,
            "controller_port": ctrl_port,
            "controller_secret_config": str(ctrl.get("secret", "auto") or "auto"),
            "mixed_port": mixed_port,
            "allow_lan": allow_lan,
            "bind_address": bind_address,
            "healthcheck": {
                "interval": str(hc.get("interval", "30s")),
                "timeout": str(hc.get("timeout", "5s")),
                "retries": hc_retries,
                "start_period": str(hc.get("start_period", "20s")),
            },
            "log_rotation": {"max_size": log_max_size, "max_file": log_max_file},
        },
        "backup": {
            "keep": backup_keep,
            "dir": str(backup_cfg.get("dir", "./backups")),
        },
    }


# --------------------------------------------------------------------------- #
#  Секрет controller
# --------------------------------------------------------------------------- #
def load_or_create_secret(
    normalized: dict, project_dir: Path = PROJECT_DIR, *, create: bool = True
) -> str:
    configured = normalized["docker"]["controller_secret_config"].strip()
    if configured and configured != "auto":
        if len(configured) < 16:
            raise SettingsError(
                "docker.controller.secret слишком короткий (минимум 16 символов) "
                "или используйте 'auto'"
            )
        return configured
    path = project_dir / SECRET_REL
    if path.is_file():
        try:
            value = path.read_text(encoding="utf-8").strip()
        except OSError:
            # Файл может быть 600 и принадлежать root (запуск dry-run без sudo).
            value = ""
        if value:
            return value
    if not create:
        return "dry-run-secret-not-real-000000000000"
    value = secrets.token_hex(32)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(value + "\n", encoding="utf-8")
    os.chmod(path, 0o600)
    return value


# --------------------------------------------------------------------------- #
#  Построение config.yaml
# --------------------------------------------------------------------------- #
def build_mihomo_config(normalized: dict, controller_secret: str) -> dict:
    g = normalized["general"]
    n = normalized["network"]
    d = normalized["dns"]
    v = normalized["vless"]
    r = normalized["routing"]
    dk = normalized["docker"]

    fail = r["failover"]
    proxy_group = "PROXY-FAILOVER" if fail["enabled"] else "VLESS"

    cfg: dict[str, Any] = {}
    if dk["mixed_port"]:
        cfg["mixed-port"] = dk["mixed_port"]
    cfg["allow-lan"] = dk["allow_lan"]
    cfg["bind-address"] = dk["bind_address"]
    cfg["mode"] = "rule"
    cfg["log-level"] = g["log_level"]
    cfg["ipv6"] = bool(n["ipv6_enabled"])
    cfg["external-controller"] = f"{dk['controller_host']}:{dk['controller_port']}"
    cfg["secret"] = controller_secret
    cfg["unified-delay"] = True
    cfg["tcp-concurrent"] = True
    cfg["find-process-mode"] = "off"
    cfg["profile"] = {"store-selected": True, "store-fake-ip": True}

    cfg["sniffer"] = {
        "enable": True,
        "force-dns-mapping": True,
        "parse-pure-ip": True,
        "sniff": {
            "TLS": {"ports": [443, 8443]},
            "HTTP": {"ports": [80, 8080, 8880]},
            "QUIC": {"ports": [443, 8443]},
        },
    }

    tun: dict[str, Any] = {
        "enable": True,
        "stack": n["tun"]["stack"],
        "device": n["tun"]["device"],
        "auto-route": n["tun"]["auto_route"],
        "auto-redirect": n["tun"]["auto_redirect"],
        "auto-detect-interface": n["tun"]["auto_detect_interface"],
        "mtu": n["tun"]["mtu"],
        "strict-route": False,
    }
    if d["enable"]:
        tun["dns-hijack"] = ["any:53", "tcp://any:53"]
    cfg["tun"] = tun

    fake_filter = list(dict.fromkeys(d["fake_ip_filter"] + d["local_domains"]))
    if not _is_ip(v["server"]):
        fake_filter.append(v["server"])  # VLESS по домену не должен попадать в fake-ip
    fake_filter = list(dict.fromkeys(fake_filter))

    dns_cfg: dict[str, Any] = {
        "enable": d["enable"],
        "listen": d["listen"],
        "ipv6": d["ipv6"],
        "enhanced-mode": d["enhanced_mode"],
        "fake-ip-range": d["fake_ip_range"],
        "fake-ip-filter": fake_filter,
        "default-nameserver": d["default_nameserver"],
        "nameserver": d["nameserver"],
        "direct-nameserver": d["direct_nameserver"],
        "proxy-server-nameserver": d["proxy_server_nameserver"],
        "use-hosts": d["use_hosts"],
    }
    if d["local_dns"] and d["local_domains"]:
        dns_cfg["nameserver-policy"] = {
            dom: [d["local_dns"]] for dom in d["local_domains"]
        }
    cfg["dns"] = dns_cfg

    proxy: dict[str, Any] = {
        "name": v["name"],
        "type": "vless",
        "server": v["server"],
        "port": v["port"],
        "uuid": v["uuid"],
        "network": v["network"],
        "udp": v["udp"],
        "tls": v["tls"],
        "servername": v["servername"],
        "client-fingerprint": v["client_fingerprint"],
        "skip-cert-verify": v["skip_cert_verify"],
        "reality-opts": {
            "public-key": v["public_key"],
            "short-id": v["short_id"],
        },
    }
    if v.get("support_x25519mlkem768", True):
        proxy["reality-opts"]["support-x25519mlkem768"] = True
    if v["flow"]:
        proxy["flow"] = v["flow"]
    if v["network"] == "ws":
        ws_opts: dict[str, Any] = {"path": v["ws_path"]}
        if v["ws_host"]:
            ws_opts["headers"] = {"Host": v["ws_host"]}
        proxy["ws-opts"] = ws_opts
    elif v["network"] == "grpc":
        proxy["grpc-opts"] = {"grpc-service-name": v["grpc_service_name"]}
    cfg["proxies"] = [proxy]

    groups: list[dict[str, Any]] = [
        {"name": "VLESS", "type": "select", "proxies": [v["name"]]},
        {"name": "DIRECT-GROUP", "type": "select", "proxies": ["DIRECT"]},
    ]
    failover_group: dict[str, Any] = {
        "name": "PROXY-FAILOVER",
        "type": "fallback",
        "proxies": ["VLESS"] + (["DIRECT"] if fail["enabled"] else []),
        "url": fail["health_check_url"],
        "interval": fail["interval"],
        "lazy": fail["lazy"],
        "timeout": fail["timeout_ms"],
        "max-failed-times": fail["max_failed_times"],
        "expected-status": fail["expected_status"],
    }
    groups.append(failover_group)
    cfg["proxy-groups"] = groups

    providers_cfg: dict[str, Any] = {}
    for name, p in r["rule_providers"].items():
        providers_cfg[name] = {
            "type": "http",
            "behavior": p["behavior"],
            "format": p["format"],
            "url": p["url"],
            "path": f"./rules/{name}.{p['ext']}",
            "interval": p["interval"],
        }
    if providers_cfg:
        cfg["rule-providers"] = providers_cfg

    rules: list[str] = []
    for cidr in n["excluded_routes"]:
        rules.append(f"IP-CIDR,{cidr},DIRECT,no-resolve")
    for dom in normalized["dns"]["local_domains"]:
        dom = clean_domain(dom)
        if dom:
            rules.append(f"DOMAIN-SUFFIX,{dom},DIRECT")
    for dom in r["direct_domains"]:
        rules.append(f"DOMAIN-SUFFIX,{dom},DIRECT")
    for dom in r["openai_domains"]:
        rules.append(f"DOMAIN-SUFFIX,{dom},{proxy_group}")
    for dom in r["proxy_domains"]:
        rules.append(f"DOMAIN-SUFFIX,{dom},{proxy_group}")
    for name in r["rule_providers"]:
        rules.append(f"RULE-SET,{name},{proxy_group}")
    for cc in r["direct_geoip"]:
        rules.append(f"GEOIP,{cc},DIRECT")
    rules.append("MATCH,DIRECT")
    cfg["rules"] = rules

    return cfg


def render_config_yaml(normalized: dict, config: dict, header: str = "") -> str:
    body = yaml.safe_dump(
        config,
        sort_keys=False,
        allow_unicode=True,
        default_flow_style=False,
        width=1000,
    )
    if header:
        body = header.rstrip("\n") + "\n" + body
    return body


# --------------------------------------------------------------------------- #
#  .env и сводка
# --------------------------------------------------------------------------- #
def build_compose_env(normalized: dict) -> dict[str, str]:
    g = normalized["general"]
    n = normalized["network"]
    dk = normalized["docker"]
    hc = dk["healthcheck"]
    lr = dk["log_rotation"]
    return {
        "COMPOSE_PROJECT_NAME": g["gateway_name"],
        "MIHOMO_IMAGE": g["mihomo_image"],
        "MIHOMO_VERSION": g["mihomo_version"],
        "MIHOMO_TZ": g["timezone"],
        "CONTROLLER_PORT": str(dk["controller_port"]),
        "TUN_DEVICE": n["tun"]["device"],
        "RESTART_POLICY": g["restart_policy"],
        "HEALTHCHECK_INTERVAL": hc["interval"],
        "HEALTHCHECK_TIMEOUT": hc["timeout"],
        "HEALTHCHECK_RETRIES": str(hc["retries"]),
        "HEALTHCHECK_START_PERIOD": hc["start_period"],
        "LOG_MAX_SIZE": lr["max_size"],
        "LOG_MAX_FILE": lr["max_file"],
        "GATEWAY_NAME": g["gateway_name"],
        "LAN_ADDRESS": n["lan_address"],
        "LAN_CIDR": n["lan_cidr"],
        "TUN_STACK": n["tun"]["stack"],
    }


def render_env(env: dict[str, str]) -> str:
    lines = ["# Сгенерировано automatically. Не редактировать вручную.", ""]
    for k, val in env.items():
        lines.append(f"{k}={val}")
    return "\n".join(lines) + "\n"


def build_summary(normalized: dict) -> dict:
    g = normalized["general"]
    n = normalized["network"]
    v = normalized["vless"]
    r = normalized["routing"]
    return {
        "gateway_name": g["gateway_name"],
        "mihomo_version": g["mihomo_version"],
        "mihomo_image": g["mihomo_image"],
        "lan_interface": n["lan_interface"],
        "lan_address": n["lan_address"],
        "lan_cidr": n["lan_cidr"],
        "upstream_gateway": n["upstream_gateway"],
        "lan_dns": n["lan_dns"],
        "tun_device": n["tun"]["device"],
        "tun_stack": n["tun"]["stack"],
        "vless_server": v["server"],
        "vless_server_is_placeholder": v["server_is_placeholder"],
        "failover_enabled": r["failover"]["enabled"],
        "rule_providers": {k: {"url": p["url"], "purpose": p["purpose"]}
                           for k, p in r["rule_providers"].items()},
        "openai_domains_count": len(r["openai_domains"]),
    }


# --------------------------------------------------------------------------- #
#  Генерация файлов
# --------------------------------------------------------------------------- #
def generate(
    settings_path: str | Path,
    *,
    output_config: Path | None = None,
    output_env: Path | None = None,
    output_summary: Path | None = None,
    allow_placeholder: bool = False,
    check_interface: bool = True,
    dry_run: bool = False,
    create_secret: bool = True,
) -> tuple[dict, dict, str]:
    raw = load_settings(settings_path)
    normalized = validate_settings(
        raw, allow_placeholder=allow_placeholder, check_interface=check_interface
    )
    controller_secret = load_or_create_secret(normalized, create=create_secret and not dry_run)
    config = build_mihomo_config(normalized, controller_secret)
    env = build_compose_env(normalized)

    if not dry_run:
        output_config = output_config or (PROJECT_DIR / "generated" / "config.yaml")
        output_env = output_env or (PROJECT_DIR / ".env")
        output_summary = output_summary or (PROJECT_DIR / "generated" / "gateway.json")
        for p in (output_config.parent, output_env.parent, output_summary.parent):
            p.mkdir(parents=True, exist_ok=True)
        (PROJECT_DIR / "data" / "rules").mkdir(parents=True, exist_ok=True)
        (PROJECT_DIR / "logs").mkdir(parents=True, exist_ok=True)

        header = (
            "# =============================================================================\n"
            f"#  Mihomo Gateway: {normalized['general']['gateway_name']}\n"
            f"#  Mihomo: {normalized['general']['mihomo_version']}\n"
            f"#  Сгенерировано из settings.yaml. НЕ РЕДАКТИРУЙТЕ ЭТОТ ФАЙЛ ВРУЧНУЮ.\n"
            "#  Содержит секреты (VLESS UUID / REALITY key / controller secret).\n"
            "#  Права доступа: 600.\n"
            "# =============================================================================\n"
        )
        output_config.write_text(render_config_yaml(normalized, config, header), encoding="utf-8")
        os.chmod(output_config, 0o600)

        output_env.write_text(render_env(env), encoding="utf-8")
        os.chmod(output_env, 0o600)

        output_summary.write_text(
            json.dumps(build_summary(normalized), ensure_ascii=False, indent=2) + "\n",
            encoding="utf-8",
        )
        os.chmod(output_summary, 0o600)

    return normalized, config, controller_secret
