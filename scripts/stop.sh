#!/usr/bin/env bash
# shellcheck shell=bash
# stop.sh - остановка шлюза с корректным снятием маршрутизации/firewall.
#
# По умолчанию: останавливает watchdog, удаляет правила проекта, останавливает
# контейнер. Чужие правила и системную сеть не трогает.

set -euo pipefail

# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

KEEP_NET=0
while (( $# > 0 )); do
  case "$1" in
    --keep-net) KEEP_NET=1; shift ;;
    --yes|-y)   ASSUME_YES=1; shift ;;
    --help|-h)  grep -E '^#( |$)' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "Неизвестный аргумент: $1" ;;
  esac
done

require_root "$@"
# Остановка должна работать и в режиме заглушки.
export ALLOW_PLACEHOLDER="${ALLOW_PLACEHOLDER:-1}"
load_settings_env

if systemctl list-unit-files mihomo-gateway-net.service >/dev/null 2>&1; then
  systemctl stop mihomo-gateway-net.service 2>/dev/null || true
  info "watchdog остановлен"
fi

if [[ "$KEEP_NET" == "0" ]]; then
  "${SCRIPT_DIR}/net-setup.sh" remove || warn "не удалось удалить правила маршрутизации"
else
  warn "Правила маршрутизации сохранены (--keep-net). После остановки TUN они могут «чернить» трафик."
fi

compose down --remove-orphans
ok "Контейнер остановлен"
