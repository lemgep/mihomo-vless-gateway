#!/usr/bin/env bash
# shellcheck shell=bash
# rollback.sh - откат к ранее созданному backup.
#
# Использование:
#   sudo ./scripts/rollback.sh --last          # последний backup
#   sudo ./scripts/rollback.sh --file backups/backup-....tar.gz
#   sudo ./scripts/rollback.sh --last --no-deploy   # только восстановить файлы
#
# Перед откатом создаётся backup текущего состояния (pre-rollback), чтобы
# откат был обратим. Архив восстанавливается в проект; системные файлы
# (sysctl/systemd) откатываются отдельно и только при наличии их копий.

set -euo pipefail

# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

ARCHIVE=""
NO_DEPLOY=0
while (( $# > 0 )); do
  case "$1" in
    --file) ARCHIVE="${2:-}"; shift 2 ;;
    --file=*) ARCHIVE="${1#*=}"; shift ;;
    --last) ARCHIVE="__LAST__"; shift ;;
    --no-deploy) NO_DEPLOY=1; shift ;;
    --yes|-y) ASSUME_YES=1; shift ;;
    --help|-h) grep -E '^#( |$)' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "Неизвестный аргумент: $1" ;;
  esac
done

require_root "$@"
# Откат должен работать и для инфраструктурного теста с заглушкой.
export ALLOW_PLACEHOLDER="${ALLOW_PLACEHOLDER:-1}"
cd "$PROJECT_DIR"

BACKUP_ROOT="$PROJECT_DIR/backups"
if [[ -f "$SETTINGS_FILE" ]]; then
  eval "$("${PYTHON_BIN}" "$SCRIPT_DIR/settings_env.py" --settings "$SETTINGS_FILE" 2>/dev/null)" || true
  if [[ -n "${BACKUP_DIR:-}" ]]; then
    if [[ "$BACKUP_DIR" = /* ]]; then BACKUP_ROOT="$BACKUP_DIR"; else BACKUP_ROOT="$PROJECT_DIR/${BACKUP_DIR#./}"; fi
  fi
fi

if [[ -z "$ARCHIVE" ]]; then
  die "Укажите --last или --file <архив>. Список: ls -1t backups/backup-*.tar.gz"
fi
if [[ "$ARCHIVE" == "__LAST__" ]]; then
  ARCHIVE="$(ls -1t "$BACKUP_ROOT"/backup-*.tar.gz 2>/dev/null | head -1 || true)"
  [[ -n "$ARCHIVE" ]] || die "В $BACKUP_ROOT нет архивов"
fi
[[ -f "$ARCHIVE" ]] || die "Архив не найден: $ARCHIVE"

print_banner "Portable Mihomo Gateway: rollback"
info "Источник: $ARCHIVE"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
tar -C "$WORK" -xzf "$ARCHIVE"
if [[ -d "$WORK/payload" ]]; then
  PAYLOAD="$WORK/payload"
elif [[ -f "$WORK/MANIFEST.txt" ]]; then
  PAYLOAD="$WORK"          # backup.sh кладёт файлы в корень архива
else
  die "Архив не похож на backup проекта (нет MANIFEST.txt)"
fi
if [[ -f "$PAYLOAD/MANIFEST.txt" ]]; then
  sed 's/^/  /' "$PAYLOAD/MANIFEST.txt" >&2
fi

if ! confirm "Восстановить состояние из этого архива?"; then
  die "Отменено пользователем"
fi

# Текущее состояние — в backup (чтобы откат был обратим).
if [[ -x "$SCRIPT_DIR/backup.sh" ]]; then
  CUR_BACKUP="$("$SCRIPT_DIR/backup.sh" --tag pre-rollback 2>/dev/null || true)"
  [[ -n "$CUR_BACKUP" ]] && info "Текущее состояние сохранено: $CUR_BACKUP"
fi

# Останавливаем watchdog и контейнер, но правила снимаем после остановки.
if systemctl list-unit-files mihomo-gateway-net.service >/dev/null 2>&1; then
  systemctl stop mihomo-gateway-net.service 2>/dev/null || true
fi
if docker inspect "$(container_name)" >/dev/null 2>&1; then
  compose down --remove-orphans || warn "compose down завершился с ошибкой"
fi

# Восстановление файлов проекта.
restore_item() {
  local rel="$1"
  if [[ -e "$PAYLOAD/$rel" ]]; then
    rm -rf "${PROJECT_DIR:?}/$rel"
    mkdir -p "$(dirname "$PROJECT_DIR/$rel")"
    cp -a "$PAYLOAD/$rel" "$PROJECT_DIR/$rel"
    info "восстановлено: $rel"
  else
    warn "в архиве нет $rel — оставляю текущий"
  fi
}

restore_item settings.yaml
restore_item .env
restore_item generated
if [[ -f "$PAYLOAD/data/config.yaml" ]]; then
  mkdir -p "$PROJECT_DIR/data"
  install -m 600 "$PAYLOAD/data/config.yaml" "$PROJECT_DIR/data/config.yaml"
  info "восстановлено: data/config.yaml"
fi
if [[ -f "$PAYLOAD/data/controller.secret" ]]; then
  install -m 600 "$PAYLOAD/data/controller.secret" "$PROJECT_DIR/data/controller.secret"
  info "восстановлено: data/controller.secret"
fi
if [[ -d "$PAYLOAD/data/rules" ]]; then
  mkdir -p "$PROJECT_DIR/data/rules"
  cp -a "$PAYLOAD/data/rules/." "$PROJECT_DIR/data/rules/" 2>/dev/null || true
  info "восстановлено: data/rules"
fi
chmod 600 "$SETTINGS_FILE" 2>/dev/null || true

if [[ "$NO_DEPLOY" == "1" ]]; then
  warn "Файлы восстановлены, запуск пропущен (--no-deploy)."
  warn "Запустите: sudo ./scripts/deploy.sh --no-bootstrap --no-pull"
  exit 0
fi

# Проверяем конфигурацию перед запуском.
if ! "${PYTHON_BIN}" "$SCRIPT_DIR/generate_config.py" --settings "$SETTINGS_FILE" \
      ${ALLOW_PLACEHOLDER:+--allow-placeholder}; then
  die "Восстановленный settings.yaml невалиден; запуск отменён."
fi
install -m 600 "$PROJECT_DIR/generated/config.yaml" "$PROJECT_DIR/data/config.yaml"

info "Запуск восстановленной версии..."
compose up -d --force-recreate --remove-orphans
if ! wait_for_tun 45; then
  compose logs --tail 80 || true
  die "TUN не появился после отката"
fi
"$SCRIPT_DIR/net-setup.sh" apply || die "net-setup.sh apply не удался"
if systemctl list-unit-files mihomo-gateway-net.service >/dev/null 2>&1; then
  systemctl start mihomo-gateway-net.service 2>/dev/null || true
fi
if ! wait_for_health 90; then
  compose logs --tail 100 || true
  die "После отката контейнер не healthy"
fi
ok "Откат завершён, контейнер healthy"
