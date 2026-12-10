#!/usr/bin/env python3
"""Парсер vless:// ссылок в параметры и словарь прокси Mihomo.

Модуль намеренно не ходит в сеть и ничего не знает про файлы: его можно
тестировать отдельно (см. tests/test_vless_url.py).
"""

from __future__ import annotations

import re
import urllib.parse
from dataclasses import dataclass, field
from typing import Any

UUID_RE = re.compile(
    r"^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-"
    r"[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"
)

FINGERPRINTS = {
    "chrome",
    "firefox",
    "safari",
    "ios",
    "android",
    "edge",
    "360",
    "qq",
    "random",
}

SUPPORTED_NETWORKS = {"tcp", "ws", "grpc", "h2"}

# Типы транспорта, которые Mihomo не умеет (или не умеет в нужном виде).
UNSUPPORTED_NETWORKS = {
    "kcp": "mKCP",
    "mkcp": "mKCP",
    "quic": "QUIC",
    "xhttp": "XHTTP",
    "splithttp": "XHTTP",
    "httpupgrade": None,  # обрабатывается отдельно, см. parse_vless_url
}


class VlessUrlError(ValueError):
    """Ссылка битая, неполная или содержит неподдерживаемый транспорт."""


@dataclass
class VlessParams:
    """Разобранная VLESS-ссылка."""

    name: str
    server: str
    port: int
    uuid: str
    network: str = "tcp"
    security: str = "none"  # none | tls | reality
    servername: str = ""
    flow: str = ""
    client_fingerprint: str = "chrome"
    skip_cert_verify: bool = False
    public_key: str = ""
    short_id: str = ""
    ws_path: str = ""
    ws_host: str = ""
    http_upgrade: bool = False
    grpc_service_name: str = ""
    h2_path: str = ""
    h2_host: str = ""
    alpn: list[str] = field(default_factory=list)
    udp: bool = True
    support_x25519mlkem768: bool = True
    encryption: str = ""
    raw_query: dict[str, str] = field(default_factory=dict)


def _first(query: dict[str, str], *keys: str) -> str:
    for key in keys:
        value = query.get(key.lower())
        if value:
            return value
    return ""


def _as_bool(value: str, default: bool = False) -> bool:
    if not value:
        return default
    return value.strip().lower() in {"1", "true", "yes", "on"}


def _normalize_fingerprint(value: str) -> str:
    value = (value or "").strip().lower()
    if value in {"", "randomized"}:
        return "chrome" if value == "" else "random"
    if value not in FINGERPRINTS:
        raise VlessUrlError(
            f"Неизвестный отпечаток fp={value!r}. "
            f"Допустимо: {', '.join(sorted(FINGERPRINTS))}"
        )
    return value


def parse_vless_url(url: str) -> VlessParams:
    """Разобрать vless:// ссылку. Бросает VlessUrlError с понятным текстом."""

    url = (url or "").strip()
    if not url:
        raise VlessUrlError("Пустая ссылка")
    if not url.lower().startswith("vless://"):
        raise VlessUrlError("Ссылка должна начинаться с vless://")

    parts = urllib.parse.urlsplit(url)

    if "@" not in parts.netloc:
        raise VlessUrlError("В ссылке нет UUID@хост:порт")
    userinfo, _, _hostport = parts.netloc.rpartition("@")
    ui = urllib.parse.unquote(userinfo)
    if ":" in ui:
        raise VlessUrlError("VLESS не использует пароль в userinfo (uuid:pass@...)")
    uuid = ui
    if not UUID_RE.match(uuid):
        raise VlessUrlError(f"Некорректный UUID: {uuid!r}")

    try:
        server = parts.hostname or ""
    except ValueError as exc:  # pragma: no cover - защита от битого netloc
        raise VlessUrlError(f"Некорректный хост: {exc}") from exc
    if not server:
        raise VlessUrlError("Не указан хост VLESS-сервера")

    try:
        port = parts.port or 443
    except ValueError as exc:
        raise VlessUrlError(f"Некорректный порт: {exc}") from exc
    if not 1 <= port <= 65535:
        raise VlessUrlError(f"Порт вне диапазона: {port}")

    raw_query = {
        key.lower(): values[-1]
        for key, values in urllib.parse.parse_qs(
            parts.query, keep_blank_values=True
        ).items()
    }
    query = {key: val for key, val in raw_query.items() if val != ""}

    # --- транспорт ---------------------------------------------------------
    type_raw = _first(query, "type", "network", "net").lower()
    http_upgrade = False
    if type_raw in {"", "tcp", "raw"}:
        network = "tcp"
    elif type_raw in {"ws", "websocket"}:
        network = "ws"
    elif type_raw in {"grpc", "gun"}:
        network = "grpc"
    elif type_raw in {"h2", "http", "http2"}:
        network = "h2"
    elif type_raw == "httpupgrade":
        network = "ws"
        http_upgrade = True
    elif type_raw in UNSUPPORTED_NETWORKS:
        label = UNSUPPORTED_NETWORKS[type_raw] or type_raw
        raise VlessUrlError(
            f"Транспорт {label} ({type_raw}) не поддерживается Mihomo. "
            "Нужен tcp, ws, grpc, h2 или httpupgrade."
        )
    else:
        raise VlessUrlError(
            f"Неизвестный транспорт type={type_raw!r}. "
            "Ожидается tcp, ws, grpc, h2 или httpupgrade."
        )

    # --- безопасность ------------------------------------------------------
    security_raw = (query.get("security") or "").strip().lower()
    public_key = _first(query, "pbk", "publickey", "public_key")
    if not security_raw:
        tls_flag = (query.get("tls") or "").strip().lower()
        if public_key:
            security = "reality"
        elif tls_flag in {"1", "true", "tls", "yes"}:
            security = "tls"
        else:
            security = "none"
    elif security_raw in {"reality"}:
        security = "reality"
    elif security_raw in {"tls", "xtls"}:
        security = "tls"
    elif security_raw in {"none", "false", "0"}:
        security = "none"
    else:
        raise VlessUrlError(f"Неизвестный security={security_raw!r}")

    if security == "reality" and not public_key:
        raise VlessUrlError(
            "security=reality требует public key (pbk=...). "
            "Проверьте, что скопировали ссылку целиком."
        )

    short_id = _first(query, "sid", "shortid", "short_id")
    fingerprint = _normalize_fingerprint(_first(query, "fp", "fingerprint"))

    ws_host = urllib.parse.unquote(_first(query, "host"))
    path_value = urllib.parse.unquote(_first(query, "path"))
    sni = _first(query, "sni", "servername", "server_name", "peer")
    if not sni:
        sni = ws_host or server

    flow = _first(query, "flow")
    if flow and network != "tcp":
        raise VlessUrlError(
            f"flow={flow} допустим только для type=tcp (у вас {network})"
        )
    if flow and security not in {"tls", "reality"}:
        raise VlessUrlError(
            f"flow={flow} требует security=tls или reality (у вас {security})"
        )

    grpc_service_name = _first(query, "servicename", "service_name")
    alpn_raw = _first(query, "alpn")
    alpn = [item.strip() for item in alpn_raw.split(",") if item.strip()]

    # VLESS Encryption (Xray 25.9+), например:
    # mlkem768x25519plus.native.0rtt.<key>. Mihomo 1.19+ поддерживает этот формат.
    encryption = urllib.parse.unquote(_first(query, "encryption")).strip()
    if encryption and not re.fullmatch(r"[A-Za-z0-9._-]+", encryption):
        raise VlessUrlError(
            "encryption=... содержит недопустимые символы. "
            "Ожидается формат вида mlkem768x25519plus.native.0rtt.<key>"
        )

    skip_cert_verify = _as_bool(
        _first(query, "allowinsecure", "insecure", "skip-cert-verify")
    )
    # UDP включён по умолчанию; udp=0 в ссылке его выключает.
    udp = True
    if "udp" in query:
        udp = _as_bool(query["udp"], default=True)

    name = urllib.parse.unquote(parts.fragment or "").strip() or "vless"

    return VlessParams(
        name=name,
        server=server,
        port=port,
        uuid=uuid,
        network=network,
        security=security,
        servername=sni,
        flow=flow,
        client_fingerprint=fingerprint,
        skip_cert_verify=skip_cert_verify,
        public_key=public_key,
        short_id=short_id,
        ws_path=path_value or ("/" if network == "ws" else ""),
        ws_host=ws_host,
        http_upgrade=http_upgrade,
        grpc_service_name=grpc_service_name,
        h2_path=path_value or ("/" if network == "h2" else ""),
        h2_host=ws_host,
        alpn=alpn,
        udp=udp,
        encryption=encryption,
        raw_query=raw_query,
    )


def build_mihomo_proxy(params: VlessParams, name: str | None = None) -> dict[str, Any]:
    """Собрать словарь прокси для config.yaml Mihomo."""

    proxy: dict[str, Any] = {
        "name": name or params.name,
        "type": "vless",
        "server": params.server,
        "port": params.port,
        "uuid": params.uuid,
        "network": params.network,
        "udp": params.udp,
        "tls": params.security in {"tls", "reality"},
        "skip-cert-verify": params.skip_cert_verify,
    }
    if params.servername:
        proxy["servername"] = params.servername
    if params.client_fingerprint:
        proxy["client-fingerprint"] = params.client_fingerprint
    if params.flow:
        proxy["flow"] = params.flow
    if params.alpn:
        proxy["alpn"] = params.alpn
    if params.encryption and params.encryption.lower() != "none":
        proxy["encryption"] = params.encryption

    if params.security == "reality":
        reality: dict[str, Any] = {
            "public-key": params.public_key,
            "short-id": params.short_id,
        }
        if params.support_x25519mlkem768:
            reality["support-x25519mlkem768"] = True
        proxy["reality-opts"] = reality

    if params.network == "ws":
        ws_opts: dict[str, Any] = {"path": params.ws_path or "/"}
        if params.ws_host:
            ws_opts["headers"] = {"Host": params.ws_host}
        if params.http_upgrade:
            ws_opts["v2ray-http-upgrade"] = True
        proxy["ws-opts"] = ws_opts
    elif params.network == "grpc":
        proxy["grpc-opts"] = {"grpc-service-name": params.grpc_service_name}
    elif params.network == "h2":
        h2_opts: dict[str, Any] = {"path": params.h2_path or "/"}
        if params.h2_host:
            h2_opts["host"] = [params.h2_host]
        proxy["h2-opts"] = h2_opts

    return proxy


def public_summary(params: VlessParams) -> dict[str, Any]:
    """Безопасная сводка для вывода в консоль (без uuid и ключей)."""

    return {
        "name": params.name,
        "server": params.server,
        "port": params.port,
        "network": params.network,
        "security": params.security,
        "servername": params.servername,
        "flow": params.flow,
        "udp": params.udp,
        "http_upgrade": params.http_upgrade,
    }
