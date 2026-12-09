#!/usr/bin/env bash
# shellcheck shell=bash
# selftest.sh - автономная проверка проекта без изменения сети.
#
# Проверяет:
#   * синтаксис Python и bash;
#   * валидацию settings.yaml (включая негативные случаи);
#   * структуру сгенерированного config.yaml (порядок правил, группы, failover);
#   * синтаксис nftables-правил (nft -c, без применения);
#   * валидность compose.yaml;
#   * при наличии образа — проверку конфигурации бинарником Mihomo.
#
# Ничего не запускает и не меняет в сети. Можно запускать на любом хосте
# после копирования проекта (нужен root для nft -c и docker).

set -euo pipefail

# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

WITH_IMAGE=1
for arg in "$@"; do
  case "$arg" in
    --no-image) WITH_IMAGE=0 ;;
    --help|-h) grep -E '^#( |$)' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "Неизвестный аргумент: $arg" ;;
  esac
done

require_root "$@"
cd "$PROJECT_DIR"

# selftest проверяет инфраструктуру и обязан работать до того, как в
# settings.yaml вписан реальный VLESS-сервер.
export ALLOW_PLACEHOLDER=1
load_settings_env

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

PASS=0
FAIL=0
SKIP=0
FAILLIST=()

pass() { PASS=$((PASS + 1)); printf '  %sPASS%s  %s\n' "$C_GRN" "$C_RESET" "$*"; }
fail() { FAIL=$((FAIL + 1)); FAILLIST+=("$*"); printf '  %sFAIL%s  %s\n' "$C_RED" "$C_RESET" "$*"; }
skip() { SKIP=$((SKIP + 1)); printf '  %sSKIP%s  %s\n' "$C_YEL" "$C_RESET" "$*"; }
section() { printf '\n%s[%s]%s\n' "$C_BOLD" "$*" "$C_RESET"; }

expect_fail() {
  local name="$1"; shift
  if "$@" >/dev/null 2>&1; then
    fail "$name (ожидалась ошибка, но проверка прошла)"
  else
    pass "$name"
  fi
}

expect_ok() {
  local name="$1"; shift
  if "$@" >/dev/null 2>&1; then
    pass "$name"
  else
    fail "$name"
    "$@" 2>&1 | tail -5 | sed 's/^/        /' || true
  fi
}

# --------------------------------------------------------------------------- #
section "1. Синтаксис"
# --------------------------------------------------------------------------- #
if "${PYTHON_BIN}" -m py_compile "$SCRIPT_DIR"/*.py; then
  pass "Python: синтаксис всех модулей"
else
  fail "Python: синтаксис"
fi

bash_ok=1
for f in "$SCRIPT_DIR"/*.sh; do
  if ! bash -n "$f"; then
    fail "bash -n $(basename "$f")"
    bash_ok=0
  fi
done
[[ "$bash_ok" == "1" ]] && pass "Bash: синтаксис всех скриптов"

# --------------------------------------------------------------------------- #
section "2. Валидация settings.yaml"
# --------------------------------------------------------------------------- #
expect_ok "settings.yaml: dry-run с --allow-placeholder" \
  "${PYTHON_BIN}" "$SCRIPT_DIR/generate_config.py" --settings "$SETTINGS_FILE" --allow-placeholder --dry-run
expect_ok "settings.example.yaml: dry-run без проверки интерфейса" \
  "${PYTHON_BIN}" "$SCRIPT_DIR/generate_config.py" --settings "$PROJECT_DIR/settings.example.yaml" --dry-run --no-interface-check

# Негативные проверки: копия настроек + точечная порча поля.
python_validate() {
  local path="$1"
  "${PYTHON_BIN}" - "$path" "$SCRIPT_DIR" <<'PY'
import sys
from pathlib import Path
sys.path.insert(0, sys.argv[2])
import gwcommon
raw = gwcommon.load_settings(sys.argv[1])
gwcommon.validate_settings(raw, allow_placeholder=True, check_interface=False)
PY
}
make_bad_settings() {
  local expr="$1"
  "${PYTHON_BIN}" - "$SETTINGS_FILE" "$TMP/bad.yaml" "$expr" <<'PY'
import sys, yaml
src, dst, expr = sys.argv[1], sys.argv[2], sys.argv[3]
d = yaml.safe_load(open(src))
keys, value = expr.split("=", 1)
cur = d
parts = keys.split(".")
for k in parts[:-1]:
    cur = cur.setdefault(k, {})
# значение: строка; числа/булевы распознаём
import json
try:
    val = json.loads(value)
except Exception:
    val = value
cur[parts[-1]] = val
with open(dst, "w") as fh:
    yaml.safe_dump(d, fh, allow_unicode=True, sort_keys=False)
PY
}

bad_cases=(
  "network.lan_dns=10.9.9.9"
  "network.lan_address=192.168.211.10"
  "vless.uuid=not-a-uuid"
  "general.mihomo_version=latest"
  "docker.controller.host=0.0.0.0"
  "dns.fake_ip_range=192.168.210.0/24"
  "routing.rule_providers.rkn.url=ftp://example.com/list.mrs"
  "dns.nameserver=[]"
  "vless.public_key=short"
  "docker.mixed_port=9090"
)
n=0
for case in "${bad_cases[@]}"; do
  n=$((n + 1))
  make_bad_settings "$case"
  expect_fail "негативный кейс #${n}: ${case}" \
    "${PYTHON_BIN}" "$SCRIPT_DIR/generate_config.py" --settings "$TMP/bad.yaml" --dry-run --no-interface-check --allow-placeholder
done

# Заглушка VLESS без флага обязана падать (если сервер реально не задан).
if grep -q 'REPLACE_WITH_VLESS_SERVER_IP' "$SETTINGS_FILE"; then
  expect_fail "заглушка vless.server без --allow-placeholder отклоняется" \
    "${PYTHON_BIN}" "$SCRIPT_DIR/generate_config.py" --settings "$SETTINGS_FILE" --dry-run
else
  skip "заглушка vless.server уже заменена реальным адресом"
fi

# --------------------------------------------------------------------------- #
section "3. Структура сгенерированного конфига"
# --------------------------------------------------------------------------- #
expect_ok "генерация config.yaml/.env" \
  "${PYTHON_BIN}" "$SCRIPT_DIR/generate_config.py" --settings "$SETTINGS_FILE" --allow-placeholder

if "${PYTHON_BIN}" - "$PROJECT_DIR/generated/config.yaml" "$PROJECT_DIR/generated/gateway.json" <<'PY'
import sys, yaml, json
cfg = yaml.safe_load(open(sys.argv[1]))
summary = json.load(open(sys.argv[2]))
errors = []

def check(cond, msg):
    if not cond:
        errors.append(msg)

check(cfg.get("tun", {}).get("enable") is True, "tun.enable != true")
check("any:53" in cfg.get("tun", {}).get("dns-hijack", []), "tun.dns-hijack отсутствует")
check(cfg.get("dns", {}).get("enhanced-mode") == "fake-ip", "dns.enhanced-mode != fake-ip")
check(cfg.get("external-controller", "").startswith("127.0.0.1:"), "controller не на loopback")
check(cfg.get("allow-lan") is False, "allow-lan должен быть false")
check(bool(cfg.get("secret")), "controller secret пуст")

groups = {g["name"]: g for g in cfg.get("proxy-groups", [])}
check("DIRECT-GROUP" in groups, "нет группы DIRECT-GROUP")
check("DIRECT" not in groups, "нельзя создавать группу с именем DIRECT")
check("PROXY-FAILOVER" in groups, "нет группы PROXY-FAILOVER")
if "PROXY-FAILOVER" in groups:
    g = groups["PROXY-FAILOVER"]
    check(g.get("type") == "fallback", "PROXY-FAILOVER не fallback")
    check(g.get("proxies", [])[0] == "VLESS", "первым в failover должен быть VLESS")
    check("DIRECT" in g.get("proxies", []), "в failover нет DIRECT")
    check(g.get("expected-status") == 204, "expected-status != 204")
    check(str(g.get("url", "")).startswith("https://"), "health-check не HTTPS")

rules = cfg.get("rules", [])
check(rules and rules[-1] == "MATCH,DIRECT", "последнее правило не MATCH,DIRECT")
check(not any("REJECT" in r for r in rules), "найден REJECT (запрещён условиями)")
check(any(r.startswith("IP-CIDR,10.0.0.0/8,DIRECT") for r in rules), "нет DIRECT для приватной сети")
idx_openai = next((i for i, r in enumerate(rules) if r.startswith("DOMAIN-SUFFIX,api.openai.com,")), None)
idx_set = next((i for i, r in enumerate(rules) if r.startswith("RULE-SET,rkn,")), None)
idx_geo = next((i for i, r in enumerate(rules) if r.startswith("GEOIP,RU,")), None)
check(idx_openai is not None, "нет правила для api.openai.com")
check(idx_set is not None, "нет RULE-SET rkn")
check(idx_geo is not None, "нет GEOIP,RU")
if None not in (idx_openai, idx_set, idx_geo):
    check(idx_openai < idx_set < idx_geo, "порядок правил нарушен (OpenAI -> RKN -> GEOIP)")
check(summary.get("openai_domains_count", 0) >= 15, "слишком мало доменов OpenAI")
for name, p in cfg.get("rule-providers", {}).items():
    check(p.get("format") == "mrs", f"provider {name} не MRS")
    check(p.get("path", "").startswith("./rules/"), f"provider {name}: path вне ./rules")
if errors:
    for e in errors:
        print("  -", e, file=sys.stderr)
    sys.exit(1)
PY
then
  pass "config.yaml: TUN, DNS, группы, порядок правил, failover"
else
  fail "config.yaml: структурные проверки"
fi

# --------------------------------------------------------------------------- #
section "4. nftables (только синтаксис)"
# --------------------------------------------------------------------------- #
if "$SCRIPT_DIR/net-setup.sh" render > "$TMP/rules.nft" 2>"$TMP/render.err"; then
  if grep -q "table inet mihomo_gw" "$TMP/rules.nft"; then
    pass "net-setup.sh render: таблица сформирована"
  else
    fail "net-setup.sh render: нет таблицы mihomo_gw"
  fi
  if grep -q "meta mark set 0x1" "$TMP/rules.nft"; then
    pass "fwmark 0x1 присутствует"
  else
    fail "fwmark 0x1 отсутствует"
  fi
  if [[ "$(grep -c 'redirect to :53' "$TMP/rules.nft" || true)" -ge 1 ]]; then
    pass "DNS hijack присутствует"
  else
    fail "DNS hijack отсутствует"
  fi
  if nft -c -f "$TMP/rules.nft" 2>"$TMP/nft.err"; then
    pass "nft -c: синтаксис правил корректен"
  else
    fail "nft -c: синтаксическая ошибка"
    sed 's/^/        /' "$TMP/nft.err" || true
  fi
else
  fail "net-setup.sh render завершился с ошибкой"
  sed 's/^/        /' "$TMP/render.err" || true
fi

# --------------------------------------------------------------------------- #
section "5. Docker Compose"
# --------------------------------------------------------------------------- #
if docker compose version >/dev/null 2>&1; then
  if docker compose --project-directory "$PROJECT_DIR" --env-file "$PROJECT_DIR/.env" \
        -f "$PROJECT_DIR/compose.yaml" config -q 2>"$TMP/compose.err"; then
    pass "compose.yaml валиден (docker compose config)"
  else
    fail "compose.yaml невалиден"
    sed 's/^/        /' "$TMP/compose.err" || true
  fi
  compose_text="$(docker compose --project-directory "$PROJECT_DIR" --env-file "$PROJECT_DIR/.env" \
        -f "$PROJECT_DIR/compose.yaml" config 2>/dev/null || true)"
  for needle in "network_mode: host" "NET_ADMIN" "restart: unless-stopped"; do
    if grep -q "$needle" <<< "$compose_text"; then
      pass "compose: $needle"
    else
      fail "compose: отсутствует $needle"
    fi
  done
  if grep -q "privileged: true" <<< "$compose_text"; then
    fail "compose: используется privileged: true (запрещено)"
  else
    pass "compose: privileged не используется"
  fi
else
  skip "Docker Compose недоступен"
fi

# --------------------------------------------------------------------------- #
section "6. Проверка конфига бинарником Mihomo"
# --------------------------------------------------------------------------- #
if [[ "$WITH_IMAGE" == "1" ]] && docker image inspect "$(image_ref)" >/dev/null 2>&1; then
  expect_ok "mihomo -t (образ $(image_ref))" \
    docker run --rm -v "$PROJECT_DIR/generated/config.yaml:/root/.config/mihomo/config.yaml:ro" \
      --entrypoint /mihomo "$(image_ref)" -t -d /root/.config/mihomo
else
  if [[ "$WITH_IMAGE" == "0" ]]; then
    skip "проверка образом отключена (--no-image)"
  else
    skip "образ $(image_ref) отсутствует локально (docker pull не выполняется)"
  fi
fi

# --------------------------------------------------------------------------- #
section "7. Файлы проекта"
# --------------------------------------------------------------------------- #
for f in README.md compose.yaml Dockerfile settings.example.yaml .gitignore \
         config/templates/openai-domains.yaml systemd/mihomo-gateway-net.service.in; do
  if [[ -f "$PROJECT_DIR/$f" ]]; then
    pass "файл: $f"
  else
    fail "нет файла: $f"
  fi
done
for item in settings.yaml .env generated/ data/ logs/ backups/; do
  if grep -qxF "$item" "$PROJECT_DIR/.gitignore" 2>/dev/null; then
    pass ".gitignore исключает $item"
  else
    fail ".gitignore НЕ исключает $item"
  fi
done

# --------------------------------------------------------------------------- #
section "Итог"
# --------------------------------------------------------------------------- #
printf 'PASS: %d, SKIP: %d, FAIL: %d\n' "$PASS" "$SKIP" "$FAIL"
if (( FAIL > 0 )); then
  printf 'Провалено:\n'
  for item in "${FAILLIST[@]}"; do printf '  - %s\n' "$item"; done
  exit 1
fi
exit 0
