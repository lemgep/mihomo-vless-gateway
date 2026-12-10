#!/usr/bin/env python3
"""Тесты парсера vless:// (без сети и без Mihomo)."""

from __future__ import annotations

import sys
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "py"))

from vless_url import (  # noqa: E402
    VlessUrlError,
    build_mihomo_proxy,
    parse_vless_url,
    public_summary,
)

FIXTURES = ROOT / "tests" / "fixtures" / "links.txt"

REALITY = (
    "vless://11111111-2222-3333-4444-555555555555@203.0.113.10:3094"
    "?type=tcp&security=reality&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
    "&fp=firefox&sni=reality.example.com&sid=0123456789abcdef&flow=xtls-rprx-vision"
    "#Reality%20TCP"
)


class ParseValidTests(unittest.TestCase):
    def test_reality_full(self) -> None:
        p = parse_vless_url(REALITY)
        self.assertEqual(p.server, "203.0.113.10")
        self.assertEqual(p.port, 3094)
        self.assertEqual(p.network, "tcp")
        self.assertEqual(p.security, "reality")
        self.assertEqual(p.servername, "reality.example.com")
        self.assertEqual(p.flow, "xtls-rprx-vision")
        self.assertEqual(p.public_key, "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")
        self.assertEqual(p.short_id, "0123456789abcdef")
        self.assertEqual(p.client_fingerprint, "firefox")
        self.assertEqual(p.name, "Reality TCP")
        self.assertTrue(p.udp)

    def test_ws_tls(self) -> None:
        p = parse_vless_url(
            "vless://11111111-2222-3333-4444-555555555555@example.com:443"
            "?type=ws&security=tls&sni=cdn.example.com&host=cdn.example.com"
            "&path=%2Fws%3Fed%3D2048&fp=chrome&alpn=h2%2Chttp%2F1.1#WS"
        )
        self.assertEqual(p.network, "ws")
        self.assertTrue(p.udp)
        self.assertEqual(p.ws_path, "/ws?ed=2048")
        self.assertEqual(p.ws_host, "cdn.example.com")
        self.assertEqual(p.alpn, ["h2", "http/1.1"])

    def test_grpc(self) -> None:
        p = parse_vless_url(
            "vless://11111111-2222-3333-4444-555555555555@grpc.example.com:443"
            "?type=grpc&security=tls&serviceName=mygrpc&sni=grpc.example.com#g"
        )
        self.assertEqual(p.network, "grpc")
        self.assertEqual(p.grpc_service_name, "mygrpc")
        self.assertEqual(p.security, "tls")

    def test_httpupgrade_maps_to_ws(self) -> None:
        p = parse_vless_url(
            "vless://11111111-2222-3333-4444-555555555555@example.com:443"
            "?type=httpupgrade&security=tls&path=%2Fup&host=example.com#up"
        )
        self.assertEqual(p.network, "ws")
        self.assertTrue(p.http_upgrade)
        self.assertEqual(p.ws_path, "/up")

    def test_ipv6_and_default_port(self) -> None:
        p = parse_vless_url(
            "vless://11111111-2222-3333-4444-555555555555@[2001:db8::1]"
            "?type=tcp&security=none#v6"
        )
        self.assertEqual(p.server, "2001:db8::1")
        self.assertEqual(p.port, 443)

    def test_no_security(self) -> None:
        p = parse_vless_url(
            "vless://11111111-2222-3333-4444-555555555555@plain.example.com"
            "?type=tcp#plain"
        )
        self.assertEqual(p.security, "none")

    def test_pbk_implies_reality(self) -> None:
        p = parse_vless_url(
            "vless://11111111-2222-3333-4444-555555555555@example.com:443"
            "?type=tcp&pbk=KEY&sid=ab#r"
        )
        self.assertEqual(p.security, "reality")

    def test_udp_disabled(self) -> None:
        p = parse_vless_url(
            "vless://11111111-2222-3333-4444-555555555555@example.com:443"
            "?type=tcp&udp=0#u"
        )
        self.assertFalse(p.udp)

    def test_vless_encryption(self) -> None:
        p = parse_vless_url(
            "vless://11111111-2222-3333-4444-555555555555@example.com:48164"
            "?type=tcp&security=reality&pbk=KEY&sid=abcd"
            "&flow=xtls-rprx-vision"
            "&encryption=mlkem768x25519plus.native.0rtt.FAKE_KEY"
            "&spx=%2Fspider#enc"
        )
        self.assertEqual(
            p.encryption, "mlkem768x25519plus.native.0rtt.FAKE_KEY"
        )
        proxy = build_mihomo_proxy(p)
        self.assertEqual(
            proxy["encryption"], "mlkem768x25519plus.native.0rtt.FAKE_KEY"
        )

    def test_encryption_none_is_omitted(self) -> None:
        p = parse_vless_url(
            "vless://11111111-2222-3333-4444-555555555555@example.com:443"
            "?type=tcp&security=tls&encryption=none#e"
        )
        self.assertNotIn("encryption", build_mihomo_proxy(p))

    def test_servername_alias(self) -> None:
        p = parse_vless_url(
            "vless://11111111-2222-3333-4444-555555555555@example.com:443"
            "?type=tcp&security=tls&serverName=alias.example#s"
        )
        self.assertEqual(p.servername, "alias.example")

    def test_sni_falls_back_to_server(self) -> None:
        p = parse_vless_url(
            "vless://11111111-2222-3333-4444-555555555555@example.com:443"
            "?type=tcp&security=tls#s"
        )
        self.assertEqual(p.servername, "example.com")

    def test_all_fixtures_parse(self) -> None:
        lines = [
            line.strip()
            for line in FIXTURES.read_text(encoding="utf-8").splitlines()
            if line.strip() and not line.lstrip().startswith("#")
        ]
        self.assertGreaterEqual(len(lines), 5)
        for line in lines:
            with self.subTest(line=line):
                parse_vless_url(line)


class ParseInvalidTests(unittest.TestCase):
    def assert_invalid(self, url: str, needle: str = "") -> None:
        with self.assertRaises(VlessUrlError) as ctx:
            parse_vless_url(url)
        if needle:
            self.assertIn(needle, str(ctx.exception).lower())

    def test_empty(self) -> None:
        self.assert_invalid("", "пустая")

    def test_wrong_scheme(self) -> None:
        self.assert_invalid("vmess://abc", "vless://")

    def test_missing_at(self) -> None:
        self.assert_invalid("vless://example.com:443", "uuid")

    def test_bad_uuid(self) -> None:
        self.assert_invalid("vless://not-a-uuid@example.com:443", "uuid")

    def test_reality_without_pbk(self) -> None:
        self.assert_invalid(
            "vless://11111111-2222-3333-4444-555555555555@example.com:443"
            "?type=tcp&security=reality#r",
            "pbk",
        )

    def test_flow_with_ws(self) -> None:
        self.assert_invalid(
            "vless://11111111-2222-3333-4444-555555555555@example.com:443"
            "?type=ws&security=tls&flow=xtls-rprx-vision#f",
            "flow",
        )

    def test_flow_without_tls(self) -> None:
        self.assert_invalid(
            "vless://11111111-2222-3333-4444-555555555555@example.com:443"
            "?type=tcp&security=none&flow=xtls-rprx-vision#f",
            "flow",
        )

    def test_xhttp_unsupported(self) -> None:
        self.assert_invalid(
            "vless://11111111-2222-3333-4444-555555555555@example.com:443"
            "?type=xhttp&security=tls#x",
            "xhttp",
        )

    def test_unknown_type(self) -> None:
        self.assert_invalid(
            "vless://11111111-2222-3333-4444-555555555555@example.com:443"
            "?type=carrier-pigeon#u",
            "транспорт",
        )

    def test_bad_port(self) -> None:
        self.assert_invalid(
            "vless://11111111-2222-3333-4444-555555555555@example.com:99999",
            "порт",
        )

    def test_bad_fingerprint(self) -> None:
        self.assert_invalid(
            "vless://11111111-2222-3333-4444-555555555555@example.com:443"
            "?type=tcp&security=tls&fp=netscape#fp",
            "отпечаток",
        )

    def test_bad_encryption_chars(self) -> None:
        self.assert_invalid(
            "vless://11111111-2222-3333-4444-555555555555@example.com:443"
            "?type=tcp&security=tls&encryption=bad%20value#e",
            "encryption",
        )


class BuildProxyTests(unittest.TestCase):
    def test_reality_proxy_shape(self) -> None:
        proxy = build_mihomo_proxy(parse_vless_url(REALITY))
        self.assertEqual(proxy["type"], "vless")
        self.assertTrue(proxy["tls"])
        self.assertEqual(proxy["network"], "tcp")
        self.assertEqual(proxy["flow"], "xtls-rprx-vision")
        self.assertEqual(proxy["servername"], "reality.example.com")
        self.assertEqual(proxy["client-fingerprint"], "firefox")
        self.assertEqual(
            proxy["reality-opts"]["public-key"],
            "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        )
        self.assertEqual(proxy["reality-opts"]["short-id"], "0123456789abcdef")
        self.assertTrue(proxy["reality-opts"]["support-x25519mlkem768"])

    def test_ws_proxy_shape(self) -> None:
        p = parse_vless_url(
            "vless://11111111-2222-3333-4444-555555555555@example.com:443"
            "?type=ws&security=tls&host=cdn.example.com&path=%2Fws#ws"
        )
        proxy = build_mihomo_proxy(p)
        self.assertEqual(proxy["ws-opts"]["path"], "/ws")
        self.assertEqual(proxy["ws-opts"]["headers"], {"Host": "cdn.example.com"})

    def test_httpupgrade_proxy_shape(self) -> None:
        p = parse_vless_url(
            "vless://11111111-2222-3333-4444-555555555555@example.com:443"
            "?type=httpupgrade&security=tls&path=%2Fup#up"
        )
        proxy = build_mihomo_proxy(p)
        self.assertTrue(proxy["ws-opts"]["v2ray-http-upgrade"])

    def test_summary_has_no_secrets(self) -> None:
        summary = public_summary(parse_vless_url(REALITY))
        text = repr(summary)
        self.assertNotIn("11111111-2222-3333-4444-555555555555", text)
        self.assertNotIn("AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA", text)


if __name__ == "__main__":
    unittest.main()
