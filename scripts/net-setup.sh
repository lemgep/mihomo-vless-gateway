#!/usr/bin/env bash
# shellcheck shell=bash
# net-setup.sh - управление транзитной маршрутизацией и firewall на хосте.
#
# Команды:
#   apply   - применить правила (идемпотентно)
#   remove  - удалить ТОЛЬКО правила этого проекта
#   status  - показать состояние
#   watch   - демон: поддерживать правила после перезапуска контейнера/хоста
#
# Проект не трогает чужие правила: только свою таблицу nft и свои ACCEPT-правила
# в цепочке FORWARD с comment "mihomo-gateway".

set -euo pipefail

# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

require_root "$@"

# Сетевые правила не зависят от доступности VLESS-сервера: применяем их
# и в режиме инфраструктурного теста с заглушкой.
export ALLOW_PLACEHOLDER="${ALLOW_PLACEHOLDER:-1}"
load_settings_env

FWMARK="0x1"
TABLE_ID="100"
RULE_PRIORITY="1000"
NFT_TABLE_NAME="mihomo_gw"
COMMENT="mihomo-gateway"
WATCH_INTERVAL="${WATCH_INTERVAL:-5}"
WATCH_LOCK="${WATCH_LOCK:-/run/mihomo-gateway-net.lock}"

tun_present() { ip link show "${TUN_DEV}" >/dev/null 2>&1; }
nft_table_exists() { nft list table inet "${NFT_TABLE_NAME}" >/dev/null 2>&1; }

ensure_sysctl() {
  if [[ "${IPV4_FORWARDING}" == "true" ]]; then
    sysctl -qw net.ipv4.ip_forward=1
    sysctl -qw net.ipv4.conf.all.forwarding=1
    sysctl -qw net.ipv4.conf.all.rp_filter=2
    sysctl -qw net.ipv4.conf.default.rp_filter=2
  fi
}

build_nft_file() {
  local tmp="$1"
  {
    echo "table inet ${NFT_TABLE_NAME} {"

    # --- mangle: помечаем транзитный трафик LAN, который должен уйти в TUN ---
    echo "  chain prerouting_mangle {"
    echo "    type filter hook prerouting priority mangle; policy accept;"

    # Локальная подсеть, шлюз, сам шлюз — не проксируем (остаётся L2/локально).
    echo "    iifname \"${LAN_IFACE}\" ip saddr ${LAN_CIDR} ip daddr ${LAN_CIDR} return"
    echo "    iifname \"${LAN_IFACE}\" ip saddr ${LAN_CIDR} ip daddr ${UPSTREAM_GW} return"
    echo "    iifname \"${LAN_IFACE}\" ip saddr ${LAN_CIDR} ip daddr ${LAN_ADDR} return"

    # Служебные диапазоны: не отправляем в TUN.
    echo "    iifname \"${LAN_IFACE}\" ip saddr ${LAN_CIDR} ip daddr 127.0.0.0/8 return"
    echo "    iifname \"${LAN_IFACE}\" ip saddr ${LAN_CIDR} ip daddr 169.254.0.0/16 return"
    echo "    iifname \"${LAN_IFACE}\" ip saddr ${LAN_CIDR} ip daddr 224.0.0.0/4 return"
    echo "    iifname \"${LAN_IFACE}\" ip saddr ${LAN_CIDR} ip daddr 255.255.255.255/32 return"

    # DNS обрабатывается локально (Mihomo), не заворачиваем в TUN.
    if [[ "${DNS_HIJACK}" == "true" ]]; then
      echo "    iifname \"${LAN_IFACE}\" ip saddr ${LAN_CIDR} udp dport 53 return"
      echo "    iifname \"${LAN_IFACE}\" ip saddr ${LAN_CIDR} tcp dport 53 return"
    fi

    # Соединение с самим VLESS-сервером не должно уходить в TUN (защита от петли).
    if [[ -n "${VLESS_SERVER_IP}" ]]; then
      echo "    iifname \"${LAN_IFACE}\" ip saddr ${LAN_CIDR} ip daddr ${VLESS_SERVER_IP} return"
    fi

    # Всё остальное от LAN — в таблицу 100 (TUN).
    echo "    iifname \"${LAN_IFACE}\" ip saddr ${LAN_CIDR} meta mark set ${FWMARK}"
    echo "  }"

    # --- DNS hijack: принудительно отдаём клиентский DNS в Mihomo ---
    if [[ "${DNS_HIJACK}" == "true" ]]; then
      echo "  chain prerouting_dnat {"
      echo "    type nat hook prerouting priority dstnat; policy accept;"
      echo "    iifname \"${LAN_IFACE}\" ip saddr ${LAN_CIDR} ip daddr ${LAN_ADDR} return"
      for ex in ${DNS_HIJACK_EXCLUDE}; do
        echo "    iifname \"${LAN_IFACE}\" ip saddr ${LAN_CIDR} ip daddr ${ex} return"
      done
      echo "    iifname \"${LAN_IFACE}\" ip saddr ${LAN_CIDR} udp dport 53 redirect to :53"
      echo "    iifname \"${LAN_IFACE}\" ip saddr ${LAN_CIDR} tcp dport 53 redirect to :53"
      echo "  }"
    fi

    # --- Опциональная блокировка транзитного IPv6 ---
    if [[ "${IPV6_BLOCK_FORWARDED}" == "true" ]]; then
      echo "  chain forward_ipv6 {"
      echo "    type filter hook forward priority 0; policy accept;"
      echo "    meta nfproto ipv6 iifname \"${LAN_IFACE}\" drop"
      echo "  }"
    fi

    echo "}"
  } > "${tmp}"
}

apply_nft() {
  local tmp
  tmp="$(mktemp)"
  build_nft_file "${tmp}"
  if nft_table_exists; then
    nft delete table inet "${NFT_TABLE_NAME}"
  fi
  if ! nft -f "${tmp}"; then
    rm -f "${tmp}"
    err "nftables: не удалось применить правила"
    return 1
  fi
  rm -f "${tmp}"
}

apply_ip_rules() {
  # Удаляем возможные дубли нашего правила и добавляем заново.
  while ip rule del fwmark "${FWMARK}" table "${TABLE_ID}" 2>/dev/null; do :; done
  ip rule add fwmark "${FWMARK}" table "${TABLE_ID}" priority "${RULE_PRIORITY}"
  ip route replace default dev "${TUN_DEV}" table "${TABLE_ID}"
}

forward_rule_present() {
  local in_if="$1" out_if="$2"
  iptables -w 5 -C FORWARD -i "${in_if}" -o "${out_if}" \
    -m comment --comment "${COMMENT}" -j ACCEPT >/dev/null 2>&1
}

apply_forward_rules() {
  [[ "${MANAGE_FORWARD_RULES}" == "true" ]] || return 0
  local pair
  for pair in "${LAN_IFACE}:${TUN_DEV}" "${TUN_DEV}:${LAN_IFACE}"; do
    local in_if="${pair%%:*}" out_if="${pair##*:}"
    if ! forward_rule_present "${in_if}" "${out_if}"; then
      iptables -w 5 -I FORWARD 1 -i "${in_if}" -o "${out_if}" \
        -m comment --comment "${COMMENT}" -j ACCEPT
    fi
  done
}

remove_forward_rules() {
  local pair
  for pair in "${LAN_IFACE}:${TUN_DEV}" "${TUN_DEV}:${LAN_IFACE}"; do
    local in_if="${pair%%:*}" out_if="${pair##*:}"
    while iptables -w 5 -C FORWARD -i "${in_if}" -o "${out_if}" \
          -m comment --comment "${COMMENT}" -j ACCEPT >/dev/null 2>&1; do
      iptables -w 5 -D FORWARD -i "${in_if}" -o "${out_if}" \
        -m comment --comment "${COMMENT}" -j ACCEPT
    done
  done
}

ip_rules_present() {
  local out
  out="$(ip rule show 2>/dev/null || true)"
  grep -q "fwmark ${FWMARK} lookup ${TABLE_ID}" <<< "$out"
}

route_present() {
  local out
  out="$(ip route show table "${TABLE_ID}" 2>/dev/null || true)"
  grep -q "^default dev ${TUN_DEV}" <<< "$out"
}

is_applied() {
  nft_table_exists || return 1
  ip_rules_present || return 1
  route_present || return 1
  if [[ "${MANAGE_FORWARD_RULES}" == "true" ]]; then
    forward_rule_present "${LAN_IFACE}" "${TUN_DEV}" || return 1
    forward_rule_present "${TUN_DEV}" "${LAN_IFACE}" || return 1
  fi
  return 0
}

cmd_apply() {
  if ! tun_present; then
    err "TUN-интерфейс ${TUN_DEV} ещё не создан"
    return 3
  fi
  ensure_sysctl
  apply_nft
  apply_ip_rules
  apply_forward_rules
  ok "Маршрутизация и firewall применены (TUN=${TUN_DEV}, LAN=${LAN_CIDR} via ${LAN_IFACE})"
}

cmd_remove() {
  if nft_table_exists; then
    nft delete table inet "${NFT_TABLE_NAME}"
    info "удалена nft-таблица inet ${NFT_TABLE_NAME}"
  fi
  while ip rule del fwmark "${FWMARK}" table "${TABLE_ID}" 2>/dev/null; do :; done
  ip route del default dev "${TUN_DEV}" table "${TABLE_ID}" 2>/dev/null || true
  remove_forward_rules
  ok "Правила проекта удалены (чужие правила не затронуты)"
}

cmd_status() {
  local rc=0
  printf 'TUN %-10s : ' "${TUN_DEV}"
  if tun_present; then echo "OK"; else echo "MISSING"; rc=1; fi
  printf 'nft table        : '
  if nft_table_exists; then echo "OK"; else echo "MISSING"; rc=1; fi
  printf 'ip rule fwmark   : '
  if ip_rules_present; then echo "OK"; else echo "MISSING"; rc=1; fi
  printf 'route table %-3s  : ' "${TABLE_ID}"
  if route_present; then echo "OK"; else echo "MISSING"; rc=1; fi
  if [[ "${MANAGE_FORWARD_RULES}" == "true" ]]; then
    printf 'forward rules    : '
    if forward_rule_present "${LAN_IFACE}" "${TUN_DEV}" && \
       forward_rule_present "${TUN_DEV}" "${LAN_IFACE}"; then
      echo "OK"
    else
      echo "MISSING"; rc=1
    fi
  fi
  return "${rc}"
}

cmd_watch() {
  exec 9>"${WATCH_LOCK}"
  if ! flock -n 9; then
    info "watch уже запущен (lock ${WATCH_LOCK})"
    exit 0
  fi
  trap 'info "watch остановлен"; exit 0' TERM INT
  local last_hash
  last_hash="$(settings_hash)"
  info "watch запущен: интерфейс ${TUN_DEV}, LAN ${LAN_CIDR} via ${LAN_IFACE}"
  while true; do
    local current_hash
    current_hash="$(settings_hash || true)"
    if [[ -n "${current_hash}" && "${current_hash}" != "${last_hash}" ]]; then
      info "settings.yaml изменился — перечитываю"
      # shellcheck disable=SC2086
      if ! eval "$("${PYTHON_BIN}" "${SCRIPT_DIR}/settings_env.py" --settings "${SETTINGS_FILE}")"; then
        warn "новые настройки некорректны, продолжаю со старыми"
      else
        last_hash="${current_hash}"
      fi
    fi
    if tun_present; then
      if ! is_applied; then
        local why=""
        nft_table_exists || why+="nft "
        ip_rules_present || why+="ip-rule "
        route_present || why+="route "
        if [[ "${MANAGE_FORWARD_RULES}" == "true" ]]; then
          forward_rule_present "${LAN_IFACE}" "${TUN_DEV}" || why+="fwd-in "
          forward_rule_present "${TUN_DEV}" "${LAN_IFACE}" || why+="fwd-out "
        fi
        info "правила отсутствуют/устарели (${why:-unknown}) — применяю"
        if ! cmd_apply; then
          warn "не удалось применить правила, повтор через ${WATCH_INTERVAL}s"
        fi
      fi
    fi
    sleep "${WATCH_INTERVAL}"
  done
}

# Печать nft-конфигурации без применения (для проверки синтаксиса/аудита).
cmd_render() {
  build_nft_file /dev/stdout
}

case "${1:-}" in
  apply)  cmd_apply ;;
  remove) cmd_remove ;;
  status) cmd_status ;;
  watch)  cmd_watch ;;
  render) cmd_render ;;
  *)
    cat >&2 <<EOF
Использование: $0 {apply|remove|status|watch|render}
EOF
    exit 2
    ;;
esac
