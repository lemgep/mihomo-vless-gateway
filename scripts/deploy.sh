#!/usr/bin/env bash
# shellcheck shell=bash
# deploy.sh - первичная установка и запуск шлюза.
#
# Идемпотентен. Перед запуском делает backup, валидирует config.yaml тем же
# образом Mihomo, что и в рантайме, и только после успешного healthcheck
# останавливает старую systemd-службу (если указан --stop-old).

set -euo pipefail

# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

ALLOW_PLACEHOLDER="${ALLOW_PLACEHOLDER:-0}"
NO_BOOTSTRAP=0
NO_PULL=0
STOP_OLD=0
INSTALL_DOCKER=0
for arg in "$@"; do
  case "$arg" in
    --allow-placeholder) ALLOW_PLACEHOLDER=1 ;;
    --no-bootstrap)      NO_BOOTSTRAP=1 ;;
    --no-pull)           NO_PULL=1 ;;
    --stop-old)          STOP_OLD=1 ;;
    --install-docker)    INSTALL_DOCKER=1 ;;
    --yes|-y)            ASSUME_YES=1 ;;
    --help|-h)
      grep -E '^#( |$)' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *) die "Неизвестный аргумент: $arg" ;;
  esac
done
export ALLOW_PLACEHOLDER

require_root "$@"
print_banner "Portable Mihomo Gateway: deploy"

cd "${PROJECT_DIR}"

# --------------------------------------------------------------------------- #
# 0. settings.yaml
# --------------------------------------------------------------------------- #
if [[ ! -f "${SETTINGS_FILE}" ]]; then
  [[ -f settings.example.yaml ]] || die "Нет ни settings.yaml, ни settings.example.yaml"
  cp settings.example.yaml settings.yaml
  chmod 600 settings.yaml
  chown "${SUDO_USER:-root}:${SUDO_USER:-root}" settings.yaml 2>/dev/null || true
  warn "Создан settings.yaml из settings.example.yaml. Заполните его и запустите снова."
  die "Остановлено: сначала настройте settings.yaml"
fi

# --------------------------------------------------------------------------- #
# 1. Host bootstrap
# --------------------------------------------------------------------------- #
if [[ "$NO_BOOTSTRAP" == "0" ]]; then
  bootstrap_args=(--yes)
  [[ "$INSTALL_DOCKER" == "1" ]] && bootstrap_args+=(--install-docker)
  "${SCRIPT_DIR}/install.sh" "${bootstrap_args[@]}"
else
  info "Пропуск host bootstrap (--no-bootstrap)"
fi

load_settings_env
IMAGE="$(image_ref)"

# --------------------------------------------------------------------------- #
# 2. Генерация конфигурации
# --------------------------------------------------------------------------- #
gen_args=()
[[ "$ALLOW_PLACEHOLDER" == "1" ]] && gen_args+=(--allow-placeholder)
if ! "${PYTHON_BIN}" "${SCRIPT_DIR}/generate_config.py" \
      --settings "${SETTINGS_FILE}" "${gen_args[@]}"; then
  die "Генерация конфигурации не удалась. Исправьте settings.yaml."
fi

mkdir -p data/rules logs backups
install -m 600 generated/config.yaml data/config.yaml
ok "config.yaml скопирован в data/config.yaml (600)"

if [[ "$ALLOW_PLACEHOLDER" == "1" ]]; then
  warn "Используется заглушка VLESS-сервера: проксирование работать не будет,"
  warn "трафик уйдёт в DIRECT через PROXY-FAILOVER. Это режим инфраструктурного теста."
fi

# --------------------------------------------------------------------------- #
# 3. Образ и geodata
# --------------------------------------------------------------------------- #
if [[ "$NO_PULL" == "0" ]]; then
  info "Загрузка образа ${IMAGE}..."
  docker pull "${IMAGE}"
else
  docker image inspect "${IMAGE}" >/dev/null 2>&1 || die "Образ ${IMAGE} отсутствует локально (--no-pull)"
fi

info "Обновление geodata из образа..."
tmp_geo="$(mktemp -d)"
if docker run --rm --entrypoint /bin/sh "${IMAGE}" \
      -c 'tar -C /root/.config/mihomo -cf - geoip.dat geoip.metadb geosite.dat' \
      | tar -C "${tmp_geo}" -xf -; then
  install -m 644 "${tmp_geo}/geoip.dat"     data/geoip.dat
  install -m 644 "${tmp_geo}/geoip.metadb"  data/geoip.metadb
  install -m 644 "${tmp_geo}/geosite.dat"   data/geosite.dat
  ok "geodata обновлена"
else
  rm -rf "${tmp_geo}"
  die "Не удалось извлечь geodata из образа ${IMAGE}"
fi
rm -rf "${tmp_geo}"

# --------------------------------------------------------------------------- #
# 4. Валидация конфигурации тем же бинарником
# --------------------------------------------------------------------------- #
info "Проверка data/config.yaml (mihomo -t)..."
if ! docker run --rm \
      -v "${PROJECT_DIR}/data:/root/.config/mihomo" \
      --entrypoint /mihomo "${IMAGE}" -t -d /root/.config/mihomo; then
  die "Mihomo отверг конфигурацию. Запуск отменён, текущий шлюз не изменён."
fi
ok "Конфигурация Mihomo валидна"

# --------------------------------------------------------------------------- #
# 5. Backup перед изменениями
# --------------------------------------------------------------------------- #
if [[ -x "${SCRIPT_DIR}/backup.sh" ]]; then
  "${SCRIPT_DIR}/backup.sh" --tag pre-deploy >/dev/null 2>&1 && \
    info "Создан backup (pre-deploy)" || warn "backup не создан"
fi

# --------------------------------------------------------------------------- #
# 6. Запуск контейнера
# --------------------------------------------------------------------------- #
info "Запуск контейнера..."
compose up -d --force-recreate --remove-orphans

if ! wait_for_tun 45; then
  compose logs --tail 80 || true
  die "TUN-интерфейс ${TUN_DEV} не появился. Смотрите логи выше."
fi
ok "TUN ${TUN_DEV} создан"

# --------------------------------------------------------------------------- #
# 7. Транзитная маршрутизация + firewall
# --------------------------------------------------------------------------- #
info "Применение маршрутизации/firewall..."
if ! "${SCRIPT_DIR}/net-setup.sh" apply; then
  warn "Первая попытка apply не удалась, повтор через 3 сек..."
  sleep 3
  "${SCRIPT_DIR}/net-setup.sh" apply || die "net-setup.sh apply не удался"
fi

if systemctl list-unit-files mihomo-gateway-net.service >/dev/null 2>&1; then
  systemctl enable mihomo-gateway-net.service >/dev/null 2>&1 || true
  systemctl restart mihomo-gateway-net.service || warn "не удалось запустить watchdog"
  ok "Watchdog маршрутизации запущен"
fi

# --------------------------------------------------------------------------- #
# 8. Healthcheck
# --------------------------------------------------------------------------- #
info "Ожидание healthcheck..."
if ! wait_for_health 90; then
  compose ps || true
  compose logs --tail 100 || true
  die "Контейнер не стал healthy. Откат: sudo ./scripts/rollback.sh --last"
fi
ok "Контейнер healthy"

# --------------------------------------------------------------------------- #
# 9. Остановка старой systemd-службы Mihomo (только по явному флагу)
# --------------------------------------------------------------------------- #
ACTIVE_OLD=()
for svc in mihomo clash clash-meta mihomo-meta; do
  if systemctl is-active --quiet "${svc}.service" 2>/dev/null; then
    ACTIVE_OLD+=("${svc}.service")
  fi
done
if (( ${#ACTIVE_OLD[@]} > 0 )); then
  if [[ "$STOP_OLD" == "1" ]]; then
    for svc in "${ACTIVE_OLD[@]}"; do
      info "Остановка и отключение старой службы ${svc}..."
      systemctl disable --now "${svc}" || warn "не удалось остановить ${svc}"
    done
    ok "Старые службы остановлены"
  else
    warn "Активны старые службы Mihomo: ${ACTIVE_OLD[*]}"
    warn "Два экземпляра не должны управлять сетью одновременно."
    warn "После проверки выполните: sudo ./scripts/deploy.sh --stop-old --no-bootstrap --no-pull"
    warn "или: sudo systemctl disable --now ${ACTIVE_OLD[*]}"
  fi
fi

# --------------------------------------------------------------------------- #
# 10. Итог
# --------------------------------------------------------------------------- #
print_banner "deploy завершён"
cat >&2 <<EOF
Шлюз запущен.
  LAN:        ${LAN_ADDR} (${LAN_CIDR}) via ${LAN_IFACE}
  upstream:   ${UPSTREAM_GW}
  TUN:        ${TUN_DEV} (${TUN_STACK})
  Mihomo:     ${IMAGE}
  controller: ${CONTROLLER_HOST}:${CONTROLLER_PORT} (loopback, secret)
  DNS:        ${DNS_LISTEN}

Проверка:
  sudo ./scripts/doctor.sh
  sudo ./scripts/doctor.sh --transit   # тест транзита от отдельного netns-клиента

Клиенты: на MikroTik DHCP gateway/DNS -> ${LAN_ADDR}. Сначала проверьте на одном клиенте.
EOF
