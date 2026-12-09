#!/usr/bin/env bash
# check-vless.sh - проверка, что Mihomo реально подключился к VLESS-серверу.
#
# Ничего не меняет в конфигурации. Проверяет:
#   1) валидность settings.yaml и доступность controller API;
#   2) TCP-доступность VLESS-сервера;
#   3) TLS-рукопожатие с указанным SNI (fallback REALITY);
#   4) состояние прокси VLESS и группы PROXY-FAILOVER;
#   5) принудительный delay-тест через VLESS (реальный HTTPS-запрос);
#   6) сквозную проверку туннеля и внешний IP во временном контейнере;
#   7) при наличии share-ссылки (--link-file) — сверку параметров.
#
# Использование:
#   sudo ./scripts/check-vless.sh
#   sudo ./scripts/check-vless.sh --link-file ~/vless.txt
#   sudo ./scripts/check-vless.sh --no-egress
#
# Секреты (uuid, public key, short id, controller secret) не печатаются.

set -euo pipefail

# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

LINK_FILE=""
SKIP_EGRESS=0
for arg in "$@"; do
  case "$arg" in
    --link-file) LINK_FILE="__NEXT__" ;;
    --no-egress) SKIP_EGRESS=1 ;;
    --allow-placeholder) ALLOW_PLACEHOLDER=1 ;;
    --help|-h)
      grep -E '^#( |$)' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *)
      if [[ "$LINK_FILE" == "__NEXT__" ]]; then
        [[ "$arg" == --* ]] && die "--link-file требует путь к файлу"
        LINK_FILE="$arg"
      else
        die "Неизвестный аргумент: $arg"
      fi
      ;;
  esac
done
if [[ "$LINK_FILE" == "__NEXT__" ]]; then
  die "--link-file требует путь к файлу"
fi

require_root "$@"
export ALLOW_PLACEHOLDER="${ALLOW_PLACEHOLDER:-1}"
load_settings_env

PASS=0
FAIL=0
WARN=0
pass() { PASS=$((PASS + 1)); printf '  %sPASS%s  %s\n' "${C_GRN}" "${C_RESET}" "$*"; }
fail() { FAIL=$((FAIL + 1)); printf '  %sFAIL%s  %s\n' "${C_RED}" "${C_RESET}" "$*"; }
warn() { WARN=$((WARN + 1)); printf '  %sWARN%s  %s\n' "${C_YEL}" "${C_RESET}" "$*"; }
info() { printf '  %s\n' "$*"; }

CURLRC="$(mktemp)"
chmod 600 "$CURLRC"
SECRET="$(cat "${CONTROLLER_SECRET_FILE}")"
printf 'header = "Authorization: Bearer %s"\nsilent\nshow-error\nmax-time = 12\n' "$SECRET" > "$CURLRC"
unset SECRET

api_get() {
  curl -K "$CURLRC" "http://${CONTROLLER_HOST}:${CONTROLLER_PORT}$1" 2>/dev/null || true
}

json_get() {
  # $1 - json, $2 - python-выражение над словарём d
  python3 -c "import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    sys.exit(1)
v=($2)
print('' if v is None else v)" <<< "$1" 2>/dev/null || true
}

cleanup() {
  rm -f "$CURLRC"
  if [[ -n "${TEST_NAME:-}" ]]; then
    docker rm -f "$TEST_NAME" >/dev/null 2>&1 || true
  fi
  if [[ -n "${TEST_DIR:-}" ]]; then
    rm -rf "$TEST_DIR"
  fi
}
trap cleanup EXIT

printf '\n%s=== Проверка VLESS ===%s\n' "${C_BOLD}" "${C_RESET}"
info "Сервер: ${VLESS_SERVER}:${VLESS_PORT}  SNI: ${VLESS_SNI:-—}  flow: ${VLESS_FLOW:-—}  fp: ${VLESS_FP:-—}"

# --------------------------------------------------------------------------- #
printf '\n%s[1] Настройки и API%s\n' "${C_BOLD}" "${C_RESET}"
# --------------------------------------------------------------------------- #
if ! "${PYTHON_BIN}" "${SCRIPT_DIR}/generate_config.py" --dry-run >/dev/null 2>&1; then
  fail "settings.yaml не проходит валидацию (запустите: python3 scripts/generate_config.py --dry-run)"
else
  pass "settings.yaml валиден"
fi

meta="$(api_get /version)"
if [[ -n "$meta" ]]; then
  pass "Controller API отвечает (${meta})"
else
  fail "Controller API недоступен на ${CONTROLLER_HOST}:${CONTROLLER_PORT}"
fi

# --------------------------------------------------------------------------- #
printf '\n%s[2] Сеть до сервера%s\n' "${C_BOLD}" "${C_RESET}"
# --------------------------------------------------------------------------- #
CONNECT_HOST="${VLESS_SERVER_IP:-$VLESS_SERVER}"
if timeout 6 bash -c "exec 3<>/dev/tcp/${CONNECT_HOST}/${VLESS_PORT}" 2>/dev/null; then
  pass "TCP ${CONNECT_HOST}:${VLESS_PORT} открыт"
else
  fail "TCP ${CONNECT_HOST}:${VLESS_PORT} недоступен"
fi

if command -v openssl >/dev/null 2>&1; then
  tls_out="$(timeout 12 openssl s_client -connect "${CONNECT_HOST}:${VLESS_PORT}" \
      -servername "${VLESS_SNI:-$VLESS_SERVER}" -brief </dev/null 2>&1 || true)"
  if grep -q "CONNECTION ESTABLISHED" <<< "$tls_out"; then
    cert="$(grep -m1 "Peer certificate" <<< "$tls_out" | sed 's/^Peer certificate: //')"
    pass "TLS-рукопожатие с SNI ${VLESS_SNI:-—} прошло"
    info "сертификат: ${cert:-не удалось прочитать} (для REALITY это fallback-сертификат, так и должно быть)"
  else
    warn "TLS-рукопожатие не удалось: $(head -1 <<< "$tls_out")"
  fi
else
  warn "openssl не найден — проверка TLS пропущена"
fi

# --------------------------------------------------------------------------- #
printf '\n%s[3] Состояние прокси%s\n' "${C_BOLD}" "${C_RESET}"
# --------------------------------------------------------------------------- #
vless_json="$(api_get /proxies/VLESS)"
alive="$(json_get "$vless_json" 'd.get("alive")')"
last_delay="$(json_get "$vless_json" '(d.get("history") or [{}])[-1].get("delay")')"
if [[ "$alive" == "True" ]]; then
  pass "VLESS: alive=true, последний delay=${last_delay:-—} мс"
else
  fail "VLESS: alive=${alive:-unknown} (сервер не прошёл проверку)"
fi

group_json="$(api_get /proxies/PROXY-FAILOVER)"
group_now="$(json_get "$group_json" 'd.get("now")')"
if [[ "$group_now" == "VLESS" ]]; then
  pass "PROXY-FAILOVER: now=VLESS (трафик идёт через туннель)"
elif [[ -n "$group_now" ]]; then
  warn "PROXY-FAILOVER: now=${group_now} (VLESS вытеснен, работает fallback)"
else
  warn "PROXY-FAILOVER: состояние недоступно"
fi

# --------------------------------------------------------------------------- #
printf '\n%s[4] Принудительный тест через VLESS%s\n' "${C_BOLD}" "${C_RESET}"
# --------------------------------------------------------------------------- #
delay_json="$(api_get "/proxies/VLESS/delay?timeout=8000&url=https%3A%2F%2Fwww.gstatic.com%2Fgenerate_204")"
delay_ms="$(json_get "$delay_json" 'd.get("delay")')"
if [[ -n "$delay_ms" ]]; then
  pass "HTTPS через VLESS: ${delay_ms} мс"
else
  msg="$(json_get "$delay_json" 'd.get("message")')"
  fail "HTTPS через VLESS не прошёл${msg:+: $msg}"
fi

# --------------------------------------------------------------------------- #
printf '\n%s[5] Журнал Mihomo%s\n' "${C_BOLD}" "${C_RESET}"
# --------------------------------------------------------------------------- #
logs="$(docker logs --tail 400 "$GATEWAY_NAME" 2>&1 || true)"
if grep -q "REALITY authentication failed" <<< "$logs"; then
  fail "В журнале: REALITY authentication failed — сервер отклонил ключ/SNI"
  info "проверьте public_key, short_id и servername в settings.yaml (см. --link-file)"
elif grep -q "REALITY Authentication: false" <<< "$logs"; then
  fail "В журнале: REALITY Authentication: false"
elif [[ -n "$delay_ms" ]]; then
  pass "Ошибок REALITY в последних строках журнала нет"
else
  warn "В журнале production-контейнера явной ошибки нет — причина проверяется в разделе [6]"
fi

# --------------------------------------------------------------------------- #
printf '\n%s[6] Сквозная проверка временным экземпляром%s\n' "${C_BOLD}" "${C_RESET}"
# --------------------------------------------------------------------------- #
# Отдельный контейнер только с VLESS-прокси и MATCH,VLESS-ONLY в debug-режиме.
# Он не зависит от production-правил и показывает, работает ли сам туннель.
if [[ "$SKIP_EGRESS" == "1" ]]; then
  warn "пропущено по --no-egress"
else
  TEST_DIR="$(mktemp -d)"
  chmod 700 "$TEST_DIR"
  TEST_PORT="$(python3 - <<'PY'
import socket
s = socket.socket()
s.bind(("127.0.0.1", 0))
print(s.getsockname()[1])
s.close()
PY
)"
  if ! python3 - "$PROJECT_DIR" "$SETTINGS_FILE" "$TEST_DIR/config.yaml" "$TEST_PORT" <<'PY'
import sys
from pathlib import Path

project_dir, settings_file, out_file, port = sys.argv[1:5]
sys.path.insert(0, str(Path(project_dir) / "scripts"))
import gwcommon  # noqa: E402
import yaml  # noqa: E402

normalized = gwcommon.validate_settings(
    gwcommon.load_settings(settings_file), allow_placeholder=True
)
proxy = gwcommon.build_mihomo_config(normalized, "vless-check")["proxies"][0]
config = {
    "mixed-port": int(port),
    "allow-lan": False,
    "bind-address": "127.0.0.1",
    "mode": "rule",
    "log-level": "debug",
    "ipv6": False,
    "proxies": [proxy],
    "proxy-groups": [{"name": "VLESS-ONLY", "type": "select", "proxies": [proxy["name"]]}],
    "rules": ["MATCH,VLESS-ONLY"],
}
Path(out_file).write_text(yaml.safe_dump(config, sort_keys=False, allow_unicode=True), encoding="utf-8")
PY
  then
    fail "не удалось собрать временный конфиг для теста туннеля"
  else
    chmod 600 "$TEST_DIR/config.yaml"
    TEST_NAME="mihomo-vless-check-$$"
    if docker run -d --rm --name "$TEST_NAME" --network host \
         -v "${TEST_DIR}:/root/.config/mihomo" \
         --entrypoint /mihomo "${MIHOMO_IMAGE}:${MIHOMO_VERSION}" \
         -d /root/.config/mihomo >/dev/null 2>&1; then
      ready=0
      for _ in $(seq 1 40); do
        if (exec 3<>"/dev/tcp/127.0.0.1/${TEST_PORT}") 2>/dev/null; then
          exec 3>&- 2>/dev/null || true
          ready=1
          break
        fi
        sleep 0.25
      done
      if [[ "$ready" != "1" ]]; then
        fail "временный VLESS-экземпляр не поднялся"
      else
        direct_ip="$(curl -sS --max-time 10 https://api.ipify.org 2>/dev/null || true)"
        tunnel_ip="$(curl -sS --max-time 25 --proxy "http://127.0.0.1:${TEST_PORT}" https://api.ipify.org 2>/dev/null || true)"
        probe_logs="$(docker logs "$TEST_NAME" 2>&1 || true)"
        if [[ -z "$tunnel_ip" ]]; then
          fail "через туннель нет выхода в интернет"
          reason="$(grep -E "REALITY authentication failed|REALITY Authentication: false|connect error|i/o timeout|context deadline exceeded|unexpected eof|xtls" <<< "$probe_logs" | tail -1 || true)"
          if [[ -n "$reason" ]]; then
            info "причина: $(sed -E 's/^time="[^"]*" //' <<< "$reason")"
          fi
        elif [[ -n "$direct_ip" && "$tunnel_ip" == "$direct_ip" ]]; then
          warn "IP через туннель совпал с прямым (${tunnel_ip}) — проверьте сервер"
        else
          pass "внешний IP через VLESS: ${tunnel_ip} (напрямую: ${direct_ip:-—})"
        fi
      fi
      docker rm -f "$TEST_NAME" >/dev/null 2>&1 || true
      TEST_NAME=""
    else
      fail "не удалось запустить временный контейнер (образ ${MIHOMO_IMAGE}:${MIHOMO_VERSION})"
    fi
  fi
  rm -rf "$TEST_DIR"
  TEST_DIR=""
fi

# --------------------------------------------------------------------------- #
printf '\n%s[7] Сверка с share-ссылкой%s\n' "${C_BOLD}" "${C_RESET}"
# --------------------------------------------------------------------------- #
if [[ -z "$LINK_FILE" ]]; then
  info "не задано — пропущено (sudo ./scripts/check-vless.sh --link-file ~/vless.txt)"
elif [[ ! -f "$LINK_FILE" ]]; then
  fail "файл не найден: $LINK_FILE"
else
  link_rc=0
  python3 - "$SETTINGS_FILE" "$LINK_FILE" <<'PY' || link_rc=$?
import base64
import sys
from pathlib import Path
from urllib.parse import parse_qs, unquote, urlparse

import yaml

settings_path, link_path = sys.argv[1], sys.argv[2]
settings = yaml.safe_load(Path(settings_path).read_text(encoding="utf-8"))["vless"]

text = Path(link_path).read_text(encoding="utf-8", errors="ignore")
if "vless://" not in text:
    compact = "".join(text.split())
    try:
        text = base64.b64decode(compact + "=" * (-len(compact) % 4)).decode("utf-8", "ignore")
    except Exception:
        pass
links = [line.strip() for line in text.splitlines() if "vless://" in line]
if not links:
    print("  FAIL  в файле нет vless:// ссылки")
    sys.exit(1)
link = unquote(links[0][links[0].index("vless://"):])
parsed = urlparse(link)
query = parse_qs(parsed.query, keep_blank_values=True)

fields = [
    ("сервер (host)", parsed.hostname or "", str(settings.get("server", ""))),
    ("порт", str(parsed.port or ""), str(settings.get("port", ""))),
    ("uuid", (parsed.username or "").strip(), str(settings.get("uuid", ""))),
    ("sni", (query.get("sni") or [""])[0], str(settings.get("servername") or "")),
    ("public_key (pbk)", (query.get("pbk") or [""])[0], str(settings.get("public_key") or "")),
    ("short_id (sid)", (query.get("sid") or [""])[0], str(settings.get("short_id") or "")),
    ("flow", (query.get("flow") or [""])[0], str(settings.get("flow") or "")),
    ("fp", (query.get("fp") or [""])[0], str(settings.get("client_fingerprint") or "")),
    ("network (type)", (query.get("type") or ["tcp"])[0], str(settings.get("network") or "tcp")),
]
mismatch = 0
fp_warn = False
for label, link_value, settings_value in fields:
    if link_value == settings_value:
        print(f"  PASS  {label}: совпадает")
    elif label == "fp":
        # Отпечаток — предпочтение, а не ключ. Если REALITY проходит,
        # другой fp допустим (ML-KEM должен поддерживаться профилем).
        fp_warn = True
        print("  WARN  fp: отличается от ссылки (допустимо, если REALITY проходит)")
    else:
        mismatch += 1
        # Значения не печатаем: uuid/pbk/sid — секреты.
        shown = label in {"сервер (host)", "порт", "network (type)"}
        left = repr(link_value) if shown else "<из ссылки>"
        right = repr(settings_value) if shown else "<в settings.yaml>"
        print(f"  FAIL  {label}: {left} != {right}")

security = (query.get("security") or [""])[0]
if security == "reality":
    print("  PASS  security: reality")
else:
    mismatch += 1
    print(f"  FAIL  security: {security or '—'} != reality")
if query.get("spx"):
    print("  INFO  spx есть в ссылке — это параметр spiderX (Xray); Mihomo его не использует")
if fp_warn and not mismatch:
    print("  INFO  отличается только fp — критичных расхождений нет")
sys.exit(1 if mismatch else (2 if fp_warn else 0))
PY
  case "$link_rc" in
    0) pass "share-ссылка не содержит критичных расхождений" ;;
    2) warn "share-ссылка: отличается только fp (допустимо при рабочем REALITY)" ;;
    *) fail "share-ссылка отличается от settings.yaml — перепишите поля из ссылки" ;;
  esac
fi

# --------------------------------------------------------------------------- #
printf '\n%s[Итог]%s  PASS: %d, WARN: %d, FAIL: %d\n' "${C_BOLD}" "${C_RESET}" "$PASS" "$WARN" "$FAIL"
# --------------------------------------------------------------------------- #
if [[ "$FAIL" -eq 0 ]]; then
  printf 'VLESS подключён и пропускает трафик.\n'
  exit 0
fi
printf 'VLESS НЕ работает. Если есть REALITY authentication failed —\n'
printf 'public_key/short_id/servername в settings.yaml не совпадают с сервером.\n'
exit 1
