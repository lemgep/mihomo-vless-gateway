#!/usr/bin/env bash
# shellcheck shell=bash
# uninstall.sh - удаление шлюза с хоста.
#
# По умолчанию удаляет ТОЛЬКО установленные компоненты:
#   * контейнер и сетевые правила проекта;
#   * systemd-unit watchdog;
#   * sysctl drop-in.
# Файлы проекта, settings.yaml, backups и сам образ НЕ удаляются.
#
# Флаги:
#   --purge         удалить runtime-данные (generated/, data/, logs/, .env, backups/)
#   --remove-image  удалить Docker-образ, указанный в settings.yaml
#   --yes           без интерактивного подтверждения
#
# ВНИМАНИЕ: перед удалением убедитесь, что клиенты больше не используют этот
# шлюз (DHCP на MikroTik переключён обратно), иначе они останутся без сети.

set -euo pipefail

# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

PURGE=0
REMOVE_IMAGE=0
while (( $# > 0 )); do
  case "$1" in
    --purge) PURGE=1; shift ;;
    --remove-image) REMOVE_IMAGE=1; shift ;;
    --yes|-y) ASSUME_YES=1; shift ;;
    --help|-h) grep -E '^#( |$)' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "Неизвестный аргумент: $1" ;;
  esac
done

require_root "$@"
cd "$PROJECT_DIR"
print_banner "Portable Mihomo Gateway: uninstall"

if [[ -f "$SETTINGS_FILE" ]]; then
  export ALLOW_PLACEHOLDER="${ALLOW_PLACEHOLDER:-1}"
  load_settings_env || true
fi

cat >&2 <<EOF
Будет выполнено:
  * остановка watchdog и удаление его systemd-unit;
  * удаление nft-таблицы и правил маршрутизации проекта;
  * остановка и удаление контейнера;
  * удаление /etc/sysctl.d/99-mihomo-gateway.conf.
$( [[ "$PURGE" == "1" ]] && echo "  * УДАЛЕНИЕ generated/, data/, logs/, .env, backups/ (--purge)" )
$( [[ "$REMOVE_IMAGE" == "1" ]] && echo "  * УДАЛЕНИЕ Docker-образа $(image_ref) (--remove-image)" )
settings.yaml НЕ удаляется.
EOF

if ! confirm "Продолжить удаление?"; then
  die "Отменено пользователем"
fi

# 1. Watchdog
if systemctl list-unit-files mihomo-gateway-net.service >/dev/null 2>&1; then
  systemctl disable --now mihomo-gateway-net.service 2>/dev/null || true
  rm -f /etc/systemd/system/mihomo-gateway-net.service
  systemctl daemon-reload
  ok "systemd-unit watchdog удалён"
fi

# 2. Правила сети (до остановки контейнера, чтобы снять fwmark/NAT аккуратно)
if [[ -x "$SCRIPT_DIR/net-setup.sh" && -n "${LAN_IFACE:-}" ]]; then
  "$SCRIPT_DIR/net-setup.sh" remove || warn "не удалось полностью удалить сетевые правила"
else
  # Минимальная очистка даже без settings.yaml.
  nft delete table inet mihomo_gw 2>/dev/null || true
  while ip rule del fwmark 0x1 table 100 2>/dev/null; do :; done
  ip route del default dev mihomo0 table 100 2>/dev/null || true
fi

# 3. Контейнер
if docker inspect "$(container_name)" >/dev/null 2>&1; then
  compose down --remove-orphans || warn "compose down завершился с ошибкой"
  ok "Контейнер удалён"
else
  info "Контейнер не найден — пропуск"
fi

# 4. sysctl
if [[ -f /etc/sysctl.d/99-mihomo-gateway.conf ]]; then
  rm -f /etc/sysctl.d/99-mihomo-gateway.conf
  ok "sysctl drop-in удалён (текущее значение ip_forward сохранится до перезагрузки)"
fi

# 5. Опционально: образ
if [[ "$REMOVE_IMAGE" == "1" ]]; then
  if docker image inspect "$(image_ref)" >/dev/null 2>&1; then
    docker image rm "$(image_ref)" || warn "не удалось удалить образ"
    ok "Образ удалён"
  else
    info "Образ отсутствует"
  fi
fi

# 6. Опционально: данные
if [[ "$PURGE" == "1" ]]; then
  if ! confirm "Точно удалить данные, ВКЛЮЧАЯ backups/? Это необратимо."; then
    warn "Удаление данных отменено; компоненты уже удалены."
    exit 0
  fi
  rm -rf "$PROJECT_DIR/generated" "$PROJECT_DIR/data" "$PROJECT_DIR/logs" \
         "$PROJECT_DIR/backups" "$PROJECT_DIR/.env"
  ok "Runtime-данные и backups удалены"
fi

ok "Uninstall завершён"
cat >&2 <<EOF
Напоминание: проверьте, что DHCP на MikroTik больше не указывает
gateway/DNS ${LAN_ADDR:-192.168.210.137}. Иначе клиенты останутся без сети.

Полное удаление проекта (при необходимости):
  rm -rf ${PROJECT_DIR}
EOF
