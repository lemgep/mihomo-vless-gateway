#!/usr/bin/env bash
# shellcheck shell=bash
# migrate.sh - безопасная миграция существующего Mihomo/Clash на контейнер.
#
# По умолчанию только АУДИТ (ничего не меняет).
#   sudo ./scripts/migrate.sh
#
# С --apply:
#   * сохраняет unit-файлы и каталоги старой конфигурации в backups/legacy-*;
#   * отключает и останавливает старые systemd-службы (не удаляет их);
#   * останавливает отдельные процессы mihomo/clash-meta, если они не в Docker;
#   * запускает deploy.sh (если не указан --no-deploy).
#
# Два экземпляра одновременно не запускаются: старые службы останавливаются
# ДО запуска контейнера и только после создания резервных копий.

set -euo pipefail

# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

APPLY=0
NO_DEPLOY=0
while (( $# > 0 )); do
  case "$1" in
    --apply) APPLY=1; shift ;;
    --no-deploy) NO_DEPLOY=1; shift ;;
    --yes|-y) ASSUME_YES=1; shift ;;
    --help|-h) grep -E '^#( |$)' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "Неизвестный аргумент: $1" ;;
  esac
done

require_root "$@"
# Аудит/миграция должны работать и при заглушке VLESS.
export ALLOW_PLACEHOLDER="${ALLOW_PLACEHOLDER:-1}"
cd "$PROJECT_DIR"
print_banner "Portable Mihomo Gateway: migrate (режим: $([[ $APPLY == 1 ]] && echo apply || echo audit))"

SERVICES=()
UNITS=()
for svc in mihomo clash clash-meta mihomo-meta; do
  unit="$(systemctl list-unit-files "${svc}.service" 2>/dev/null | awk -v u="${svc}.service" '$1==u {print $1}' | head -1 || true)"
  if [[ -n "$unit" ]]; then
    SERVICES+=("$svc")
    UNITS+=("$unit")
    state="$(systemctl is-active "$svc" 2>/dev/null || true)"
    en="$(systemctl is-enabled "$svc" 2>/dev/null || true)"
    info "Найдена служба: ${svc}.service (active=${state:-no}, enabled=${en:-no})"
  fi
done

# Отдельные процессы (не Docker): comm или путь.
mapfile -t PROC_LINES < <(
  ps -eo pid=,ppid=,comm=,args= 2>/dev/null | while read -r pid ppid comm args; do
    case "$comm" in mihomo|clash|clash-meta) ;; *) continue ;; esac
    case "$args" in *mihomo-gateway/scripts/*) continue ;; esac
    # Процессы внутри Docker/containerd — это не legacy-экземпляр.
    cg="$(cat "/proc/${pid}/cgroup" 2>/dev/null || true)"
    case "$cg" in *docker*|*containerd*|*kubepods*) continue ;; esac
    echo "$pid $ppid $comm $args"
  done
)
if (( ${#PROC_LINES[@]} > 0 )); then
  for line in "${PROC_LINES[@]}"; do
    info "Найден процесс: $line"
  done
else
  info "Отдельных процессов mihomo/clash (вне Docker) не найдено"
fi

# Каталоги старых конфигураций.
LEGACY_DIRS=()
for d in /etc/mihomo /etc/clash /etc/clash-meta /root/.config/mihomo /opt/mihomo; do
  [[ -e "$d" ]] && LEGACY_DIRS+=("$d") && info "Найден каталог конфигурации: $d"
done
if [[ -x /usr/local/bin/mihomo ]]; then
  info "Найден бинарник /usr/local/bin/mihomo: $(/usr/local/bin/mihomo -v 2>/dev/null | head -1 || echo '?')"
fi

# Конфликтующие порты.
if [[ -f "$SETTINGS_FILE" ]]; then
  load_settings_env || true
  if [[ -n "${CONTROLLER_PORT:-}" ]] && ss -H -lnt "sport = :${CONTROLLER_PORT}" 2>/dev/null | grep -q .; then
    if docker inspect "$(container_name)" >/dev/null 2>&1; then
      info "Порт ${CONTROLLER_PORT} занят текущим контейнером проекта"
    else
      warn "Порт ${CONTROLLER_PORT} уже занят (вероятно старым Mihomo)"
    fi
  fi
fi

if [[ "$APPLY" == "0" ]]; then
  print_banner "Аудит завершён (изменений нет)"
  cat >&2 <<EOF
Чтобы выполнить миграцию:
  sudo ./scripts/migrate.sh --apply

Скрипт сначала сохранит старые unit-файлы и конфигурации в backups/legacy-*,
затем остановит старые службы и запустит deploy.sh.
EOF
  exit 0
fi

if (( ${#SERVICES[@]} == 0 && ${#PROC_LINES[@]} == 0 && ${#LEGACY_DIRS[@]} == 0 )); then
  info "Мигрировать нечего: существующий Mihomo не обнаружен."
  if [[ "$NO_DEPLOY" == "0" ]]; then
    exec "$SCRIPT_DIR/deploy.sh"
  fi
  exit 0
fi

# --------------------------------------------------------------------------- #
# Backup legacy
# --------------------------------------------------------------------------- #
LEGACY_BACKUP="$PROJECT_DIR/backups/legacy-$(timestamp)"
mkdir -p "$LEGACY_BACKUP"
chmod 700 "$PROJECT_DIR/backups" "$LEGACY_BACKUP"

for svc in "${SERVICES[@]}"; do
  for f in "/etc/systemd/system/${svc}.service" "/lib/systemd/system/${svc}.service" \
           "/usr/lib/systemd/system/${svc}.service"; do
    [[ -f "$f" ]] && cp -a "$f" "$LEGACY_BACKUP/"
  done
  systemctl cat "$svc" > "$LEGACY_BACKUP/${svc}.service.cat.txt" 2>/dev/null || true
done
for d in "${LEGACY_DIRS[@]}"; do
  safe="$(printf '%s' "$d" | sed 's|^/||; s|/|_|g')"
  cp -a "$d" "$LEGACY_BACKUP/$safe" 2>/dev/null || warn "не удалось скопировать $d"
done
if [[ -f /etc/systemd/system/mihomo.service ]]; then
  cp -a /etc/systemd/system/mihomo.service "$LEGACY_BACKUP/" 2>/dev/null || true
fi
if [[ -x /usr/local/bin/mihomo ]]; then
  cp -a /usr/local/bin/mihomo "$LEGACY_BACKUP/mihomo.binary" 2>/dev/null || true
fi
cat > "$LEGACY_BACKUP/RESTORE.txt" <<EOF
Резервная копия существующего Mihomo/Clash перед миграцией.
Создано: $(date -Is)

Восстановление (пример):
  sudo systemctl disable --now mihomo-gateway
  sudo systemctl stop  mihomo-gateway-net   # если установлен watchdog

  sudo cp <unit-файл из этого каталога> /etc/systemd/system/
  sudo systemctl daemon-reload
  sudo systemctl enable --now <имя-службы>

  # каталоги конфигурации возвращаются на свои места:
  # /etc/mihomo, /root/.config/mihomo и т.п. — из подкаталогов этого архива.

Контейнер проекта удаляется командой: sudo ./scripts/uninstall.sh
EOF
ok "Старые файлы сохранены: $LEGACY_BACKUP"

if ! confirm "Остановить старые службы/процессы и запустить шлюз?"; then
  die "Отменено. Резервная копия сохранена."
fi

# --------------------------------------------------------------------------- #
# Остановка старого
# --------------------------------------------------------------------------- #
for svc in "${SERVICES[@]}"; do
  systemctl disable --now "$svc" 2>/dev/null || warn "не удалось остановить ${svc}.service"
done
for line in "${PROC_LINES[@]}"; do
  pid="$(printf '%s' "$line" | awk '{print $1}')"
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
    info "Остановка процесса PID $pid..."
    kill "$pid" 2>/dev/null || true
  fi
done
sleep 2
for line in "${PROC_LINES[@]}"; do
  pid="$(printf '%s' "$line" | awk '{print $1}')"
  if [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null; then
    warn "PID $pid всё ещё жив после SIGTERM"
  fi
done
ok "Старые экземпляры остановлены"

# --------------------------------------------------------------------------- #
# Deploy
# --------------------------------------------------------------------------- #
if [[ "$NO_DEPLOY" == "0" ]]; then
  "$SCRIPT_DIR/deploy.sh" --stop-old --yes || die "deploy.sh завершился с ошибкой. Старый Mihomo сохранён в $LEGACY_BACKUP"
else
  warn "Запуск пропущен (--no-deploy). Выполните: sudo ./scripts/deploy.sh"
fi

print_banner "Миграция завершена"
echo "Старая конфигурация: $LEGACY_BACKUP" >&2
echo "Проверка: sudo ./scripts/doctor.sh --transit" >&2
