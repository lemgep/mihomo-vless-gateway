#!/usr/bin/env python3
"""Тесты генерации конфига Mihomo (без Docker и без сети)."""

from __future__ import annotations

import sys
import tempfile
import unittest
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "py"))

import render_config as rc  # noqa: E402

REALITY = (
    "vless://11111111-2222-3333-4444-555555555555@203.0.113.10:3094"
    "?type=tcp&security=reality&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
    "&fp=firefox&sni=reality.example.com&sid=0123456789abcdef&flow=xtls-rprx-vision"
    "#Reality"
)


def make_gateway() -> dict:
    return {
        "version": 2,
        "vless_url": REALITY,
        "vless_server_ips": ["203.0.113.10"],
        "network": {
            "lan_interface": "eth0",
            "lan_address": "10.20.30.5",
            "lan_cidr": "10.20.30.0/24",
            "upstream_gateway": "10.20.30.1",
        },
        "tun": {"device": "mihomo0", "stack": "mixed", "mtu": 1400},
        "mihomo": {
            "image": "metacubex/mihomo",
            "version": "v1.19.34",
            "container_name": "mihomo-gateway",
            "mixed_port": 7890,
            "controller_port": 9090,
        },
    }


class RenderTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = tempfile.TemporaryDirectory()
        self.root = Path(self.tmp.name)
        self._saved = (rc.PROJECT_DIR, rc.GENERATED_DIR, rc.DATA_DIR)
        rc.PROJECT_DIR = self.root
        rc.GENERATED_DIR = self.root / "generated"
        rc.DATA_DIR = self.root / "data"

    def tearDown(self) -> None:
        rc.PROJECT_DIR, rc.GENERATED_DIR, rc.DATA_DIR = self._saved
        self.tmp.cleanup()

    def test_render_files(self) -> None:
        gateway_file = self.root / "gateway.yaml"
        config = rc.render_files(make_gateway(), gateway_file)

        self.assertEqual(config["rules"], ["MATCH,VLESS"])
        self.assertFalse(config["dns"]["enable"])
        self.assertEqual(config["tun"]["device"], "mihomo0")
        self.assertEqual(config["tun"]["mtu"], 1400)
        self.assertFalse(config["tun"]["auto-route"])
        self.assertEqual(config["proxies"][0]["type"], "vless")
        self.assertEqual(
            config["proxies"][0]["reality-opts"]["public-key"],
            "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA",
        )

        generated = self.root / "generated" / "config.yaml"
        data = self.root / "data" / "config.yaml"
        self.assertTrue(generated.is_file())
        self.assertTrue(data.is_file())
        self.assertEqual(generated.stat().st_mode & 0o777, 0o600)
        self.assertEqual(data.stat().st_mode & 0o777, 0o600)

        text = generated.read_text(encoding="utf-8")
        self.assertNotIn("fake-ip", text.lower())
        self.assertNotIn("rule-providers", text)
        loaded = yaml.safe_load(text)
        self.assertEqual(loaded["rules"], ["MATCH,VLESS"])

        env = (self.root / ".env").read_text(encoding="utf-8")
        self.assertIn("MIHOMO_VERSION=v1.19.34", env)
        self.assertIn("MIHOMO_IMAGE=metacubex/mihomo", env)

        secret_file = self.root / "data" / "controller.secret"
        self.assertEqual(secret_file.stat().st_mode & 0o777, 0o600)
        self.assertEqual(
            secret_file.read_text(encoding="utf-8").strip(), config["secret"]
        )

    def test_secret_is_stable_across_renders(self) -> None:
        gateway = make_gateway()
        first = rc.render_files(gateway, self.root / "gateway.yaml")
        second = rc.render_files(gateway, self.root / "gateway.yaml")
        self.assertEqual(first["secret"], second["secret"])


if __name__ == "__main__":
    unittest.main()
