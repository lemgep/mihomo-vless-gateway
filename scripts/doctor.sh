#!/usr/bin/env bash
# shellcheck shell=bash
# doctor.sh - диагностика шлюза. Только читает состояние, ничего не меняет
# (кроме временного netns при --transit, который удаляется в конце).
#
# Коды возврата: 0 = всё критичное в порядке, 1 = есть ошибки.
#
# Использование:
#   sudo ./scripts/doctor.sh              # базовая диагностика
#   sudo ./scripts/doctor.sh --transit    # + реальный тест транзита LAN-клиента
#   sudo ./scripts/doctor.sh --verbose    # показывать подробности команд

set -euo pipefail

# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

TRANSIT=0
VERBOSE=0
for arg in "$@"; do
  case "$arg" in
    --transit) TRANSIT=1 ;;
    --verbose|-v) VERBOSE=1 ;;
    --allow-placeholder) ALLOW_PLACEHOLDER=1 ;;
    --help|-h)
      grep -E '^#( |$)' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *) die "Неизвестный аргумент: $arg" ;;
  esac
done

require_root "$@"
# Диагностика должна работать и в режиме инфраструктурного теста с заглушкой.
export ALLOW_PLACEHOLDER="${ALLOW_PLACEHOLDER:-1}"
load_settings_env

PASS=0
FAIL=0
WARN=0
FAILED_ITEMS=()

pass() { PASS=$((PASS + 1)); printf '  %sPASS%s  %s\n' "${C_GRN}" "${C_RESET}" "$*"; }
fail() { FAIL=$((FAIL + 1)); FAILED_ITEMS+=("$*"); printf '  %sFAIL%s  %s\n' "${C_RED}" "${C_RESET}" "$*"; }
warn() { WARN=$((WARN + 1)); printf '  %sWARN%s  %s\n' "${C_YEL}" "${C_RESET}" "$*"; }
section() { printf '\n%s[%s]%s\n' "${C_BOLD}" "$*" "${C_RESET}"; }
detail() { [[ "$VERBOSE" == "1" ]] && printf '        %s\n' "$*" || true; }

# --------------------------------------------------------------------------- #
section "1. Система и Docker"
# --------------------------------------------------------------------------- #
# shellcheck disable=SC1091
. /etc/os-release 2>/dev/null || true
detail "OS: ${PRETTY_NAME:-unknown}; kernel: $(uname -r); arch: $(uname -m)"
if docker version >/dev/null 2>&1; then
  pass "Docker daemon доступен ($(docker version --format '{{.Server.Version}}' 2>/dev/null))"
else
  fail "Docker daemon недоступен"
fi
if docker compose version >/dev/null 2>&1; then
  pass "Docker Compose v2 доступен"
else
  fail "Docker Compose v2 недоступен"
fi
if [[ -c /dev/net/tun ]]; then
  pass "/dev/net/tun присутствует"
else
  fail "/dev/net/tun отсутствует"
fi
if [[ "$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo 0)" == "1" ]]; then
  pass "net.ipv4.ip_forward=1"
else
  fail "net.ipv4.ip_forward=0 (транзит невозможен)"
fi
if [[ -f /etc/sysctl.d/99-mihomo-gateway.conf ]]; then
  detail "sysctl drop-in: /etc/sysctl.d/99-mihomo-gateway.conf"
else
  warn "Нет /etc/sysctl.d/99-mihomo-gateway.conf (после перезагрузки forwarding может сброситься)"
fi

# --------------------------------------------------------------------------- #
section "2. Настройки и файлы"
# --------------------------------------------------------------------------- #
if [[ -f "$SETTINGS_FILE" ]]; then
  if "${PYTHON_BIN}" "$SCRIPT_DIR/settings_env.py" --settings "$SETTINGS_FILE" \
        ${ALLOW_PLACEHOLDER:+--allow-placeholder} >/dev/null 2>&1; then
    pass "settings.yaml проходит валидацию"
  else
    fail "settings.yaml не проходит валидацию (запустите generate_config.py для деталей)"
  fi
  local_perm="$(stat -c '%a' "$SETTINGS_FILE" 2>/dev/null || echo '?')"
  if [[ "$local_perm" == "600" ]]; then
    pass "settings.yaml права 600"
  else
    warn "settings.yaml права $local_perm (рекомендуется 600)"
  fi
else
  fail "Нет $SETTINGS_FILE"
fi

for f in "$PROJECT_DIR/data/config.yaml" "$PROJECT_DIR/.env"; do
  if [[ -f "$f" ]]; then
    detail "$f: $(stat -c '%a %s байт' "$f")"
  else
    fail "Отсутствует $f (запустите deploy.sh)"
  fi
done

if [[ -f "$PROJECT_DIR/generated/gateway.json" ]]; then
  on_placeholder="$("${PYTHON_BIN}" - "$PROJECT_DIR/generated/gateway.json" <<'PY' 2>/dev/null || echo unknown
import json,sys
print("1" if json.load(open(sys.argv[1])).get("vless_server_is_placeholder") else "0")
PY
)"
  if [[ "$on_placeholder" == "1" ]]; then
    warn "VLESS-сервер — заглушка: реального проксирования нет, работает DIRECT-fallback"
  else
    pass "VLESS-сервер задан (не заглушка)"
  fi
else
  warn "Нет generated/gateway.json"
fi

# --------------------------------------------------------------------------- #
section "3. Контейнер"
# --------------------------------------------------------------------------- #
NAME="$(container_name)"
if docker inspect "$NAME" >/dev/null 2>&1; then
  state="$(docker inspect -f '{{.State.Status}}' "$NAME" 2>/dev/null)"
  health="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$NAME" 2>/dev/null)"
  restarts="$(docker inspect -f '{{.RestartCount}}' "$NAME" 2>/dev/null)"
  image="$(docker inspect -f '{{.Config.Image}}' "$NAME" 2>/dev/null)"
  detail "state=$state health=$health restarts=$restarts image=$image"
  if [[ "$state" == "running" ]]; then
    pass "Контейнер $NAME запущен"
  else
    fail "Контейнер $NAME в состоянии $state"
  fi
  case "$health" in
    healthy) pass "Healthcheck: healthy" ;;
    starting) warn "Healthcheck: starting" ;;
    unhealthy) fail "Healthcheck: unhealthy" ;;
    none) warn "Healthcheck не настроен" ;;
  esac
  if [[ "${restarts:-0}" -gt 0 ]]; then
    warn "RestartCount=$restarts (были перезапуски)"
  fi
  if [[ "$image" == "$(image_ref)" ]]; then
    pass "Образ соответствует settings.yaml: $image"
  else
    warn "Образ контейнера $image не совпадает с $(image_ref)"
  fi
else
  fail "Контейнер $NAME не существует (deploy.sh не выполнялся?)"
fi

# --------------------------------------------------------------------------- #
section "4. TUN и маршрутизация"
# --------------------------------------------------------------------------- #
if ip link show "$TUN_DEV" >/dev/null 2>&1; then
  tun_addr="$(ip -4 -o addr show dev "$TUN_DEV" 2>/dev/null | awk '{print $4}' | head -1)"
  pass "TUN $TUN_DEV существует (${tun_addr:-без IPv4})"
else
  fail "TUN $TUN_DEV отсутствует"
fi
if nft list table inet mihomo_gw >/dev/null 2>&1; then
  pass "nft-таблица inet mihomo_gw присутствует"
  nft_out="$(nft list table inet mihomo_gw 2>/dev/null || true)"
  if grep -q "iifname \"${LAN_IFACE}\" ip saddr ${LAN_CIDR}.*meta mark set" <<< "$nft_out"; then
    pass "production-правило: ${LAN_CIDR} via ${LAN_IFACE} -> mark 0x1"
  else
    fail "нет production-правила mark для ${LAN_IFACE}"
  fi
else
  fail "nft-таблица inet mihomo_gw отсутствует"
fi
ip_rules_out="$(ip rule show 2>/dev/null || true)"
if grep -q "fwmark 0x1 lookup 100" <<< "$ip_rules_out"; then
  pass "ip rule: fwmark 0x1 -> table 100"
else
  fail "Нет правила fwmark 0x1 -> table 100"
fi
if ip route show table 100 2>/dev/null | grep -q "^default dev ${TUN_DEV}"; then
  pass "table 100: default dev ${TUN_DEV}"
else
  fail "В table 100 нет маршрута default dev ${TUN_DEV}"
fi
if [[ "$MANAGE_FORWARD_RULES" == "true" ]]; then
  fwd_ok=1
  iptables -w 5 -C FORWARD -i "$LAN_IFACE" -o "$TUN_DEV" -m comment --comment mihomo-gateway -j ACCEPT >/dev/null 2>&1 || fwd_ok=0
  iptables -w 5 -C FORWARD -i "$TUN_DEV" -o "$LAN_IFACE" -m comment --comment mihomo-gateway -j ACCEPT >/dev/null 2>&1 || fwd_ok=0
  if [[ "$fwd_ok" == "1" ]]; then
    pass "ACCEPT в FORWARD для ${LAN_IFACE} <-> ${TUN_DEV}"
  else
    fail "Нет ACCEPT в FORWARD (Docker блокирует транзит)"
  fi
fi
if systemctl is-active --quiet mihomo-gateway-net.service 2>/dev/null; then
  pass "Watchdog mihomo-gateway-net.service активен"
else
  warn "Watchdog mihomo-gateway-net.service не активен"
fi

# --------------------------------------------------------------------------- #
section "5. Controller API"
# --------------------------------------------------------------------------- #
SECRET_FILE="$PROJECT_DIR/data/controller.secret"
if [[ -f "$SECRET_FILE" ]]; then
  curl_cfg="$(mktemp)"
  chmod 600 "$curl_cfg"
  {
    printf 'header = "Authorization: Bearer %s"\n' "$(cat "$SECRET_FILE")"
    printf 'silent\nshow-error\nmax-time = 5\n'
  } > "$curl_cfg"
  if api_out="$(curl -K "$curl_cfg" "http://127.0.0.1:${CONTROLLER_PORT}/version" 2>/dev/null)"; then
    pass "Controller отвечает на 127.0.0.1:${CONTROLLER_PORT} ($(printf '%s' "$api_out" | head -c 80))"
    if curl -K "$curl_cfg" "http://127.0.0.1:${CONTROLLER_PORT}/proxies/PROXY-FAILOVER" 2>/dev/null \
        | grep -q '"now"'; then
      pass "Группа PROXY-FAILOVER доступна через API"
    else
      warn "Не удалось прочитать PROXY-FAILOVER через API"
    fi
  else
    fail "Controller не отвечает на 127.0.0.1:${CONTROLLER_PORT}"
  fi
  rm -f "$curl_cfg"
else
  warn "Нет data/controller.secret (secret задан вручную?) — пропуск API-проверок"
fi
ss_out="$(ss -H -lnt 2>/dev/null || true)"
if grep -qE "0\.0\.0\.0:${CONTROLLER_PORT}\b|\*:${CONTROLLER_PORT}\b|\[::\]:${CONTROLLER_PORT}\b" <<< "$ss_out"; then
  fail "Controller слушает не только loopback (порт ${CONTROLLER_PORT})!"
else
  pass "Controller не опубликован наружу"
fi

# --------------------------------------------------------------------------- #
section "6. DNS"
# --------------------------------------------------------------------------- #
if command -v dig >/dev/null 2>&1; then
  dns_out="$(dig +short +time=3 +tries=1 @"$LAN_ADDR" example.com A 2>/dev/null | head -1)"
  if [[ -n "$dns_out" ]]; then
    pass "DNS @${LAN_ADDR} отвечает (example.com -> $dns_out)"
  else
    fail "DNS @${LAN_ADDR} не отвечает"
  fi
  if [[ "$DNS_FAKE_IP_RANGE" == */* ]]; then
    fake_prefix="$(printf '%s' "${DNS_FAKE_IP_RANGE%%/*}" | cut -d. -f1-2)"
    openai_ip="$(dig +short +time=3 +tries=1 @"$LAN_ADDR" api.openai.com A 2>/dev/null | head -1)"
    if [[ -n "$openai_ip" ]]; then
      if [[ "$openai_ip" == "$fake_prefix".* ]]; then
        pass "fake-ip работает (api.openai.com -> $openai_ip)"
      else
        warn "api.openai.com вернул реальный IP $openai_ip (fake-ip не применился?)"
      fi
    else
      fail "DNS не разрешает api.openai.com"
    fi
  fi
else
  warn "dig не установлен — DNS-проверки пропущены"
fi

# --------------------------------------------------------------------------- #
section "7. Прокси и rule-providers"
# --------------------------------------------------------------------------- #
if [[ -n "$MIXED_PORT" && "$MIXED_PORT" != "0" ]]; then
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 10 \
          --proxy "http://127.0.0.1:${MIXED_PORT}" \
          https://www.gstatic.com/generate_204 2>/dev/null || echo 000)"
  if [[ "$code" == "204" ]]; then
    pass "Через mixed-прокси 127.0.0.1:${MIXED_PORT} есть выход в интернет (204)"
  else
    fail "Через mixed-прокси нет выхода (HTTP $code)"
  fi
  code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 12 \
          --proxy "http://127.0.0.1:${MIXED_PORT}" \
          https://api.openai.com/v1/models 2>/dev/null || echo 000)"
  case "$code" in
    000) fail "api.openai.com через прокси недоступен (таймаут/ошибка TLS)" ;;
    401|403|404|200) pass "api.openai.com через прокси доступен (HTTP $code — ожидаемо без ключа)" ;;
    *) warn "api.openai.com через прокси вернул HTTP $code" ;;
  esac
else
  warn "mixed-port выключен — проверка прокси пропущена"
fi

for pfile in "$PROJECT_DIR/data/rules"/*; do
  [[ -e "$pfile" ]] || continue
  base="$(basename "$pfile")"
  case "$base" in
    *.mrs)
      if [[ "$(head -c 4 "$pfile" | od -An -tx1 | tr -d ' \n')" == "28b52ffd" ]]; then
        pass "rule-provider $base (MRS, $(stat -c %s "$pfile") байт)"
      else
        fail "rule-provider $base: неверная сигнатура MRS"
      fi
      ;;
    *)
      if [[ -s "$pfile" ]]; then
        pass "rule-provider $base ($(stat -c %s "$pfile") байт)"
      else
        fail "rule-provider $base пуст"
      fi
      ;;
  esac
done
if ! compgen -G "$PROJECT_DIR/data/rules/*" >/dev/null; then
  warn "В data/rules нет файлов правил (Mihomo скачает по interval)"
fi

# --------------------------------------------------------------------------- #
section "8. Транзит LAN-клиента (симуляция через veth)"
# --------------------------------------------------------------------------- #
#  Реального второго хоста в LAN нет, поэтому клиент создаётся в отдельном
#  netns на veth. Чтобы проверить именно production-путь, на время теста
#  поднимается ЗЕРКАЛО правил eth0 для тестового интерфейса (mark + DNS DNAT
#  + ACCEPT в FORWARD). Правила eth0 проверяются статически в разделе 4.
# --------------------------------------------------------------------------- #
if [[ "$TRANSIT" == "1" ]]; then
  NS="mihomo-doctor-client"
  HOST_VETH="mh-hst0"
  CLI_VETH="mh-cli0"
  GW_VETH="169.254.77.1"
  CLI_VETH_IP="169.254.77.2"
  TEST_TABLE="mihomo_gw_test"
  TEST_COMMENT="mihomo-gateway-test"
  CLIENT_IP=""
  TEST_ROUTE_ADDED=0

  cleanup_transit() {
    nft delete table inet "$TEST_TABLE" 2>/dev/null || true
    ip netns del "$NS" 2>/dev/null || true
    ip link del "$HOST_VETH" 2>/dev/null || true
    if [[ "$TEST_ROUTE_ADDED" == "1" && -n "$CLIENT_IP" ]]; then
      ip route del "$CLIENT_IP/32" dev "$HOST_VETH" 2>/dev/null || true
    fi
    for pair in "${HOST_VETH}:${TUN_DEV}" "${TUN_DEV}:${HOST_VETH}"; do
      in_if="${pair%%:*}"; out_if="${pair##*:}"
      while iptables -w 5 -C FORWARD -i "$in_if" -o "$out_if" \
            -m comment --comment "$TEST_COMMENT" -j ACCEPT >/dev/null 2>&1; do
        iptables -w 5 -D FORWARD -i "$in_if" -o "$out_if" \
          -m comment --comment "$TEST_COMMENT" -j ACCEPT
      done
    done
  }
  trap cleanup_transit EXIT
  cleanup_transit

  for last in 240 241 242 243 244 245 246 247 248 249 250 251 252 253 254; do
    cand="$(printf '%s' "$LAN_ADDR" | cut -d. -f1-3).${last}"
    if ! ping -c1 -W1 -I "$LAN_IFACE" "$cand" >/dev/null 2>&1 \
       && ! ip neigh show | grep -q " ${cand} "; then
      CLIENT_IP="$cand"
      break
    fi
  done

  transit_err="$(mktemp)"
  if [[ -z "$CLIENT_IP" ]]; then
    warn "Не удалось подобрать свободный IP в ${LAN_CIDR} для теста — пропуск"
  elif ip link add "$HOST_VETH" type veth peer name "$CLI_VETH" 2>"$transit_err" \
       && ip netns add "$NS" 2>>"$transit_err" \
       && ip link set "$CLI_VETH" netns "$NS" 2>>"$transit_err"; then
    ip addr add "${GW_VETH}/30" dev "$HOST_VETH"
    ip link set "$HOST_VETH" up
    ip route replace "${CLIENT_IP}/32" dev "$HOST_VETH"
    TEST_ROUTE_ADDED=1

    ip netns exec "$NS" ip link set lo up
    ip netns exec "$NS" ip link set "$CLI_VETH" up
    ip netns exec "$NS" ip addr add "${CLI_VETH_IP}/30" dev "$CLI_VETH"
    ip netns exec "$NS" ip addr add "${CLIENT_IP}/32" dev "$CLI_VETH"
    ip netns exec "$NS" ip route add default via "$GW_VETH" dev "$CLI_VETH" src "$CLIENT_IP"

    # Зеркало production-правил (mark + DNS DNAT) для тестового интерфейса.
    {
      echo "table inet ${TEST_TABLE} {"
      echo "  chain prerouting_mangle {"
      echo "    type filter hook prerouting priority mangle; policy accept;"
      echo "    iifname \"${HOST_VETH}\" ip saddr ${CLIENT_IP} udp dport 53 return"
      echo "    iifname \"${HOST_VETH}\" ip saddr ${CLIENT_IP} tcp dport 53 return"
      echo "    iifname \"${HOST_VETH}\" ip saddr ${CLIENT_IP} meta mark set 0x1"
      echo "  }"
      echo "  chain prerouting_dnat {"
      echo "    type nat hook prerouting priority dstnat; policy accept;"
      echo "    iifname \"${HOST_VETH}\" ip saddr ${CLIENT_IP} udp dport 53 dnat ip to ${LAN_ADDR}:53"
      echo "    iifname \"${HOST_VETH}\" ip saddr ${CLIENT_IP} tcp dport 53 dnat ip to ${LAN_ADDR}:53"
      echo "  }"
      echo "}"
    } > "$transit_err"
    if ! nft -f "$transit_err"; then
      warn "не удалось применить тестовые nft-правила: $(tr '\n' ' ' < "$transit_err")"
      cleanup_transit
    else
      iptables -w 5 -I FORWARD 1 -i "$HOST_VETH" -o "$TUN_DEV" \
        -m comment --comment "$TEST_COMMENT" -j ACCEPT
      iptables -w 5 -I FORWARD 1 -i "$TUN_DEV" -o "$HOST_VETH" \
        -m comment --comment "$TEST_COMMENT" -j ACCEPT
      detail "клиент ${CLIENT_IP} (veth ${HOST_VETH}), mark->table 100, DNS DNAT -> ${LAN_ADDR}:53"

      dns_direct="$(ip netns exec "$NS" dig +short +time=3 +tries=1 @"$LAN_ADDR" example.com A 2>/dev/null \
                    | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -1 || true)"
      if [[ -n "$dns_direct" ]]; then
        pass "Транзитный клиент: DNS @${LAN_ADDR} -> ${dns_direct}"
      else
        fail "Транзитный клиент: DNS @${LAN_ADDR} не работает"
      fi

      dns_hijack="$(ip netns exec "$NS" dig +short +time=3 +tries=1 @8.8.8.8 example.com A 2>/dev/null \
                    | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -1 || true)"
      if [[ -n "$dns_hijack" ]]; then
        pass "Транзитный клиент: DNS hijack (8.8.8.8 -> Mihomo) -> ${dns_hijack}"
      else
        fail "Транзитный клиент: DNS hijack не работает"
      fi

      # В netns нет своего /etc/resolv.conf, поэтому имя резолвим через Mihomo
      # (dig), а curl направляем на полученный fake-IP через --resolve.
      if [[ -n "$dns_direct" ]]; then
        direct_code="$(ip netns exec "$NS" curl -s -o /dev/null -w '%{http_code}' \
            --max-time 15 --resolve "example.com:443:${dns_direct}" \
            https://example.com 2>/dev/null || true)"
      else
        direct_code="000"
      fi
      direct_code="${direct_code:-000}"
      if [[ "$direct_code" == "200" ]]; then
        pass "Транзитный клиент: https://example.com (DIRECT) -> 200"
      else
        fail "Транзитный клиент: https://example.com -> HTTP ${direct_code}"
      fi

      dns_openai="$(ip netns exec "$NS" dig +short +time=3 +tries=1 @"$LAN_ADDR" api.openai.com A 2>/dev/null \
                    | grep -E '^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$' | head -1 || true)"
      if [[ -n "$dns_openai" ]]; then
        openai_code="$(ip netns exec "$NS" curl -s -o /dev/null -w '%{http_code}' \
            --max-time 20 --resolve "api.openai.com:443:${dns_openai}" \
            https://api.openai.com/v1/models 2>/dev/null || true)"
      else
        openai_code="000"
      fi
      openai_code="${openai_code:-000}"
      case "$openai_code" in
        401|403|404|200) pass "Транзитный клиент: api.openai.com -> HTTP ${openai_code} (маршрут работает)" ;;
        000) fail "Транзитный клиент: api.openai.com -> 000 (нет соединения)" ;;
        *) warn "Транзитный клиент: api.openai.com -> HTTP ${openai_code}" ;;
      esac
      cleanup_transit
    fi
  else
    warn "veth недоступен: $(tr '\n' ' ' < "$transit_err")"
    cleanup_transit
  fi
  rm -f "$transit_err"
else
  detail "Запустите с --transit для проверки от отдельного LAN-клиента"
fi

section "Итог"
# --------------------------------------------------------------------------- #
printf 'PASS: %d, WARN: %d, FAIL: %d\n' "$PASS" "$WARN" "$FAIL"
if (( FAIL > 0 )); then
  printf 'Ошибки:\n'
  for item in "${FAILED_ITEMS[@]}"; do
    printf '  - %s\n' "$item"
  done
  exit 1
fi
exit 0
