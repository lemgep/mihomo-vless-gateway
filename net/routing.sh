#!/usr/bin/env bash
# shellcheck shell=bash
# routing.sh - транзитная маршрутизация LAN -> TUN -> Mihomo.
#
# Команды:
#   apply   применить правила (идемпотентно)
#   remove  удалить только правила этого проекта
#   status  показать состояние
#   watch   демон: поддерживать правила после рестарта контейнера/хоста
#   render  напечатать nft-конфиг без применения

set -euo pipefail

# shellcheck source=../lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../lib/common.sh"

require_root "$@"
load_gateway_env

FWMARK="${FWMARK:-0x1}"
TABLE_ID="${TABLE_ID:-100}"
RULE_PRIORITY="${RULE_PRIORITY:-1000}"
NFT_TABLE="${NFT_TABLE:-mihomo_gw}"
COMMENT="mihomo-gateway"
WATCH_INTERVAL="${WATCH_INTERVAL:-5}"
WATCH_LOCK="${WATCH_LOCK:-/run/mihomo-gateway-net.lock}"

tun_present() { ip link show "${TUN_DEV}" >/dev/null 2>&1; }
nft_table_exists() { nft list table inet "${NFT_TABLE}" >/dev/null 2>&1; }

ensure_sysctl() {
  sysctl -qw net.ipv4.ip_forward=1
  sysctl -qw net.ipv4.conf.all.forwarding=1
  # Loose rp_filter: трафик идёт асимметрично (eth0 <-> TUN).
  sysctl -qw net.ipv4.conf.all.rp_filter=2
  sysctl -qw net.ipv4.conf.default.rp_filter=2
}

build_nft_file() {
  local tmp="$1"
  {
    echo "table inet ${NFT_TABLE} {"
    echo "  chain prerouting {"
    echo "    type filter hook prerouting priority mangle; policy accept;"

    # Локальная подсеть, upstream-шлюз и сам шлюз не проксируем.
    echo "    iifname \"${LAN_IFACE}\" ip saddr ${LAN_CIDR} ip daddr ${LAN_CIDR} return"
    echo "    iifname \"${LAN_IFACE}\" ip saddr ${LAN_CIDR} ip daddr ${UPSTREAM_GW} return"
    echo "    iifname \"${LAN_IFACE}\" ip saddr ${LAN_CIDR} ip daddr ${LAN_ADDR} return"

    # Служебные диапазоны.
    echo "    iifname \"${LAN_IFACE}\" ip saddr ${LAN_CIDR} ip daddr 127.0.0.0/8 return"
    echo "    iifname \"${LAN_IFACE}\" ip saddr ${LAN_CIDR} ip daddr 169.254.0.0/16 return"
    echo "    iifname \"${LAN_IFACE}\" ip saddr ${LAN_CIDR} ip daddr 224.0.0.0/4 return"
    echo "    iifname \"${LAN_IFACE}\" ip saddr ${LAN_CIDR} ip daddr 255.255.255.255/32 return"

    # Сам VLESS-сервер не заворачиваем (защита от петли).
    local ip
    for ip in ${VLESS_SERVER_IPS:-}; do
      echo "    iifname \"${LAN_IFACE}\" ip saddr ${LAN_CIDR} ip daddr ${ip} return"
    done

    # Всё остальное от LAN — в таблицу 100 (TUN).
    echo "    iifname \"${LAN_IFACE}\" ip saddr ${LAN_CIDR} meta mark set ${FWMARK}"
    echo "  }"
    echo "}"
  } > "${tmp}"
}

apply_nft() {
  local tmp
  tmp="$(mktemp)"
  build_nft_file "${tmp}"
  if nft_table_exists; then
    nft delete table inet "${NFT_TABLE}"
  fi
  if ! nft -f "${tmp}"; then
    rm -f "${tmp}"
    die "nftables: не удалось применить правила"
  fi
  rm -f "${tmp}"
}

apply_ip_rules() {
  while ip rule del fwmark "${FWMARK}" table "${TABLE_ID}" 2>/dev/null; do :; done
  ip rule add fwmark "${FWMARK}" table "${TABLE_ID}" priority "${RULE_PRIORITY}"
  ip route replace default dev "${TUN_DEV}" table "${TABLE_ID}"
}

forward_rule_present() {
  local in_if="$1" out_if="$2"
  command -v iptables >/dev/null 2>&1 || return 1
  iptables -w 5 -C FORWARD -i "${in_if}" -o "${out_if}" \
    -m comment --comment "${COMMENT}" -j ACCEPT >/dev/null 2>&1
}

apply_forward_rules() {
  command -v iptables >/dev/null 2>&1 || { warn "iptables не найден — FORWARD не настроен"; return 0; }
  local pair in_if out_if
  for pair in "${LAN_IFACE}:${TUN_DEV}" "${TUN_DEV}:${LAN_IFACE}"; do
    in_if="${pair%%:*}"
    out_if="${pair##*:}"
    if ! forward_rule_present "${in_if}" "${out_if}"; then
      iptables -w 5 -I FORWARD 1 -i "${in_if}" -o "${out_if}" \
        -m comment --comment "${COMMENT}" -j ACCEPT
    fi
    if ! forward_rule_present "${in_if}" "${out_if}"; then
      err "FORWARD ACCEPT ${in_if} -> ${out_if} не применился."
      err "iptables -V: $(iptables -V 2>&1 | head -1)"
      err "Проверьте backend: update-alternatives --display iptables"
      return 1
    fi
  done
  if ! iptables -w 5 -S FORWARD 2>/dev/null | grep -q 'DOCKER-USER'; then
    warn "В FORWARD нет цепочки DOCKER-USER: iptables может не видеть правила Docker."
    warn "iptables -V: $(iptables -V 2>&1 | head -1)"
  fi
}

remove_forward_rules() {
  command -v iptables >/dev/null 2>&1 || return 0
  local pair in_if out_if
  for pair in "${LAN_IFACE}:${TUN_DEV}" "${TUN_DEV}:${LAN_IFACE}"; do
    in_if="${pair%%:*}"
    out_if="${pair##*:}"
    while forward_rule_present "${in_if}" "${out_if}"; do
      iptables -w 5 -D FORWARD -i "${in_if}" -o "${out_if}" \
        -m comment --comment "${COMMENT}" -j ACCEPT || break
    done
  done
}

ip_rules_present() {
  ip rule show 2>/dev/null | grep -q "fwmark ${FWMARK} lookup ${TABLE_ID}"
}

route_present() {
  ip route show table "${TABLE_ID}" 2>/dev/null | grep -q "^default dev ${TUN_DEV}"
}

is_applied() {
  nft_table_exists || return 1
  ip_rules_present || return 1
  route_present || return 1
  return 0
}

cmd_apply() {
  if ! tun_present; then
    die "TUN-интерфейс ${TUN_DEV} не создан. Проверьте контейнер: docker compose logs"
  fi
  ensure_sysctl
  apply_nft
  apply_ip_rules
  apply_forward_rules
  ok "Маршрутизация применена: ${LAN_CIDR} -> ${TUN_DEV} (fwmark ${FWMARK}, table ${TABLE_ID})"
}

cmd_remove() {
  if nft_table_exists; then
    nft delete table inet "${NFT_TABLE}"
    info "удалена nft-таблица inet ${NFT_TABLE}"
  fi
  while ip rule del fwmark "${FWMARK}" table "${TABLE_ID}" 2>/dev/null; do :; done
  ip route del default dev "${TUN_DEV}" table "${TABLE_ID}" 2>/dev/null || true
  remove_forward_rules
  ok "Правила проекта удалены (чужие не затронуты)"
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
  return "${rc}"
}

cmd_watch() {
  exec 9>"${WATCH_LOCK}"
  if ! flock -n 9; then
    info "watch уже запущен (lock ${WATCH_LOCK})"
    exit 0
  fi
  trap 'info "watch остановлен"; exit 0' TERM INT
  info "watch запущен: ${LAN_CIDR} via ${LAN_IFACE} -> ${TUN_DEV}"
  while true; do
    if tun_present && ! is_applied; then
      info "правила отсутствуют/устарели — применяю"
      if ! cmd_apply; then
        warn "не удалось применить правила, повтор через ${WATCH_INTERVAL}s"
      fi
    fi
    sleep "${WATCH_INTERVAL}"
  done
}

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
