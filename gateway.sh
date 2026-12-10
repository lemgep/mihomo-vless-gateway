#!/usr/bin/env bash
# shellcheck shell=bash
# gateway.sh - управление простым VLESS-шлюзом.
#
#   status                 состояние контейнера, TUN и правил
#   test [--transit]       проверка VLESS и (опционально) транзита из netns
#   start|stop|restart     управление контейнером
#   update                 обновить образ Mihomo и перезапустить
#   logs [--follow]        логи Mihomo
#   reconfigure            заменить VLESS-ссылку
#   routeros               команды для MikroTik
#   uninstall [--purge]    остановить шлюз и убрать правила

set -euo pipefail

# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

usage() {
  grep -E '^#( |$)' "$0" | grep -v 'shellcheck' | sed 's/^# \{0,1\}//'
}

case "${1:-}" in
  help|--help|-h) usage; exit 0 ;;
esac

require_root "${ORIGINAL_ARGS[@]}"

need_gateway() {
  [[ -f "${GATEWAY_FILE}" ]] || die "Нет ${GATEWAY_FILE}. Сначала: sudo ./setup.sh"
  load_gateway_env
}

cmd_status() {
  need_gateway
  local name status rc=0
  name="$(container_name)"
  status="$(docker inspect -f '{{.State.Status}} health={{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "${name}" 2>/dev/null || echo missing)"
  printf 'container        : %s\n' "${status}"
  printf 'image            : %s\n' "$(image_ref)"
  printf 'lan              : %s (%s) via %s\n' "${LAN_ADDR}" "${LAN_CIDR}" "${LAN_IFACE}"
  printf 'vless            : %s:%s\n' "${VLESS_SERVER}" "${VLESS_PORT}"
  bash "${PROJECT_DIR}/net/routing.sh" status || rc=1
  return "${rc}"
}

cmd_test() {
  need_gateway
  local transit=0 rc=0 code egress proxy="127.0.0.1:${MIXED_PORT:-7890}"
  [[ "${1:-}" == "--transit" ]] && transit=1

  if ! "${PYTHON_BIN}" -c 'import socket, sys; socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=3).close()' \
       127.0.0.1 "${MIXED_PORT:-7890}" 2>/dev/null; then
    err "Mihomo не слушает ${proxy} (mixed-port)."
    info "Проверьте: ss -ltnp | grep -E ':(${MIXED_PORT:-7890}|9090)\\b'"
    info "И логи: sudo ./gateway.sh logs | grep -iE 'listen|bind|error'"
    return 1
  fi

  local url
  code=""
  for url in \
    "https://www.gstatic.com/generate_204" \
    "https://cp.cloudflare.com/generate_204" \
    "https://connectivitycheck.gstatic.com/generate_204"; do
    code="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 12 \
      -x "http://${proxy}" "$url" 2>/dev/null || true)"
    [[ "$code" == "204" ]] && break
  done
  if [[ "$code" == "204" ]]; then
    ok "VLESS: HTTP 204 через ${proxy} (${url})"
  else
    err "VLESS: ожидался 204, получено '${code:-нет ответа}'"
    info "Проверьте TCP до сервера: nc -vz ${VLESS_SERVER} ${VLESS_PORT}"
    rc=1
  fi

  egress="$(curl -sS --max-time 15 -x "http://${proxy}" \
    https://api.ipify.org 2>/dev/null || true)"
  if [[ -n "$egress" ]]; then
    printf 'внешний IP через VLESS: %s\n' "$egress"
  else
    warn "не удалось получить внешний IP"
  fi

  if [[ "$transit" == "1" && "$rc" == "0" ]]; then
    _test_transit || rc=1
  fi
  return "${rc}"
}

_test_transit() {
  local ns="mgw-test" code test_table="mihomo_gw_test"
  _cleanup_transit() {
    nft delete table inet "${test_table}" 2>/dev/null || true
    while iptables -D FORWARD -i mgw-test1 -o "${TUN_DEV}" \
      -m comment --comment mihomo-gw-test -j ACCEPT 2>/dev/null; do :; done
    while iptables -D FORWARD -i "${TUN_DEV}" -o mgw-test1 \
      -m comment --comment mihomo-gw-test -j ACCEPT 2>/dev/null; do :; done
    ip link del mgw-test1 2>/dev/null || true
    ip netns del "${ns}" 2>/dev/null || true
  }
  trap _cleanup_transit EXIT
  _cleanup_transit
  if ! nft list table inet "${NFT_TABLE}" >/dev/null 2>&1; then
    err "Нет nft-таблицы ${NFT_TABLE}: сначала примените routing.sh apply"
    return 1
  fi
  ip netns add "${ns}"
  ip link add mgw-test0 type veth peer name mgw-test1
  ip link set mgw-test0 netns "${ns}"
  ip addr add 10.199.0.1/24 dev mgw-test1
  ip link set mgw-test1 up
  ip -n "${ns}" addr add 10.199.0.2/24 dev mgw-test0
  ip -n "${ns}" link set mgw-test0 up
  ip -n "${ns}" route add default via 10.199.0.1
  # Отдельная временная таблица: удаляется целиком, ничего не оставляет.
  nft add table inet "${test_table}"
  nft add chain inet "${test_table}" pre \
    '{ type filter hook prerouting priority mangle; policy accept; }'
  nft add rule inet "${test_table}" pre iifname mgw-test1 \
    ip saddr 10.199.0.0/24 meta mark set "${FWMARK}"
  # FORWARD по умолчанию DROP (Docker); разрешаем только тестовый veth.
  if ! iptables -I FORWARD 1 -i mgw-test1 -o "${TUN_DEV}" \
       -m comment --comment mihomo-gw-test -j ACCEPT 2>/dev/null; then
    err "Не удалось добавить iptables ACCEPT (mgw-test1 -> ${TUN_DEV})."
    info "iptables -V: $(iptables -V 2>&1 | head -1)"
    return 1
  fi
  if ! iptables -I FORWARD 1 -i "${TUN_DEV}" -o mgw-test1 \
       -m comment --comment mihomo-gw-test -j ACCEPT 2>/dev/null; then
    err "Не удалось добавить iptables ACCEPT (${TUN_DEV} -> mgw-test1)."
    info "iptables -V: $(iptables -V 2>&1 | head -1)"
    return 1
  fi
  if ! iptables -S FORWARD 2>/dev/null | grep -q 'DOCKER-USER'; then
    warn "В FORWARD нет DOCKER-USER: iptables не видит правила Docker."
    warn "iptables -V: $(iptables -V 2>&1 | head -1)"
    warn "Проверьте: update-alternatives --display iptables"
  fi

  local errtmp
  errtmp="$(mktemp)"
  # IP-литерал и обычный HTTP: без DNS в netns и без TLS-фильтрации VPS.
  # 1.1.1.1 на :80 отвечает 301 — этого достаточно, чтобы увидеть транзит.
  code="$(ip netns exec "${ns}" curl -sS -o /dev/null -w '%{http_code}' \
    --max-time 20 http://1.1.1.1/ 2>"${errtmp}" || true)"
  _cleanup_transit
  trap - EXIT
  if [[ "$code" == 2* || "$code" == 3* ]]; then
    rm -f "${errtmp}"
    ok "Транзит из netns (клиент 10.199.0.2) работает: HTTP ${code}"
    return 0
  fi
  err "Транзит из netns не работает: '${code:-нет ответа}'"
  [[ -s "${errtmp}" ]] && sed 's/^/    /' "${errtmp}" >&2
  rm -f "${errtmp}"
  info "diagnostics: iptables=$(iptables -V 2>&1 | head -1)"
  info "diagnostics: FORWARD=$(iptables -S FORWARD 2>/dev/null | tr '\n' ';' | cut -c1-400)"
  info "diagnostics: rp_filter=$(sysctl -n net.ipv4.conf.all.rp_filter 2>/dev/null)/$(sysctl -n net.ipv4.conf.default.rp_filter 2>/dev/null)"
  info "diagnostics: ip rule=$(ip rule show | tr '\n' ';')"
  info "diagnostics: table ${TABLE_ID}=$(ip route show table "${TABLE_ID}" 2>&1 | tr '\n' ';')"
  return 1
}

cmd_start()   { need_gateway; render_config render >/dev/null; compose up -d; wait_for_tun "${TUN_DEV}" 45; bash "${PROJECT_DIR}/net/routing.sh" apply; ok "Запущено"; }
cmd_stop()    { need_gateway; compose down; bash "${PROJECT_DIR}/net/routing.sh" remove || true; ok "Остановлено"; }
cmd_restart() { need_gateway; render_config render >/dev/null; compose up -d --force-recreate --remove-orphans; wait_for_tun "${TUN_DEV}" 45; bash "${PROJECT_DIR}/net/routing.sh" apply; ok "Перезапущено"; }

cmd_update() {
  need_gateway
  compose pull
  render_config render >/dev/null
  compose up -d --remove-orphans
  wait_for_tun "${TUN_DEV}" 45 || die "TUN ${TUN_DEV} не появился"
  bash "${PROJECT_DIR}/net/routing.sh" apply
  ok "Образ обновлён"
}

cmd_logs() {
  need_gateway
  if [[ "${1:-}" == "--follow" || "${1:-}" == "-f" ]]; then
    compose logs --tail 100 -f
  else
    compose logs --tail 100
  fi
}

cmd_routeros() {
  need_gateway
  "${PYTHON_BIN}" "${PY_RENDER}" --gateway "${GATEWAY_FILE}" routeros
}

cmd_reconfigure() {
  need_gateway
  local url_arg="" url_stdin=0 url
  while (( $# )); do
    case "$1" in
      --url)       url_arg="${2:-}"; shift ;;
      --url=*)     url_arg="${1#*=}" ;;
      --url-stdin) url_stdin=1 ;;
      *) die "Неизвестный аргумент: $1" ;;
    esac
    shift
  done

  if [[ -n "$url_arg" ]]; then
    warn "Ссылка передана аргументом и могла попасть в history/ps."
    url="$url_arg"
  elif [[ "$url_stdin" == "1" ]]; then
    url="$(cat)"
  else
    printf 'Вставьте новую VLESS-ссылку: ' >&2
    IFS= read -r -s url || true
    printf '\n' >&2
  fi
  url="${url//$'\r'/}"
  [[ -n "$url" ]] || die "Пустая ссылка"

  printf '%s' "$url" | "${PYTHON_BIN}" "${PY_RENDER}" --gateway "${GATEWAY_FILE}" \
    init --url-stdin --reuse
  validate_config_with_image
  compose up -d --force-recreate --remove-orphans
  wait_for_tun "${TUN_DEV}" 45 || die "TUN ${TUN_DEV} не появился"
  bash "${PROJECT_DIR}/net/routing.sh" apply
  cmd_test
}

cmd_uninstall() {
  local purge=0
  [[ "${1:-}" == "--purge" ]] && purge=1
  confirm "Остановить шлюз и убрать правила?" || exit 0

  compose down || true
  systemctl disable --now mihomo-routing.service >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/mihomo-routing.service
  systemctl daemon-reload
  if [[ -f "${GATEWAY_FILE}" ]]; then
    bash "${PROJECT_DIR}/net/routing.sh" remove || true
  else
    warn "gateway.yaml не найден — удаляю только nft-таблицу"
    nft delete table inet mihomo_gw 2>/dev/null || true
  fi

  if [[ "$purge" == "1" ]]; then
    rm -f "${GATEWAY_FILE}" "${PROJECT_DIR}/.env"
    rm -rf "${PROJECT_DIR}/generated" "${PROJECT_DIR}/data"
    ok "Удалены gateway.yaml, .env, generated/, data/"
  else
    ok "Конфигурация сохранена (gateway.yaml, generated/, data/)"
  fi
}

case "${1:-}" in
  status)      cmd_status ;;
  test)        shift; cmd_test "$@" ;;
  start)       cmd_start ;;
  stop)        cmd_stop ;;
  restart)     cmd_restart ;;
  update)      cmd_update ;;
  logs)        shift; cmd_logs "$@" ;;
  reconfigure) shift; cmd_reconfigure "$@" ;;
  routeros)    cmd_routeros ;;
  uninstall)   shift; cmd_uninstall "$@" ;;
  help|--help|-h) usage ;;
  *)
    usage
    exit 2
    ;;
esac
