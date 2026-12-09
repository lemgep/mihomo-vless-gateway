#!/usr/bin/env bash
# shellcheck shell=bash
# update.sh - обновление Mihomo/проекта с backup и автоматическим откатом.
#
# Версия задаётся в settings.yaml (general.mihomo_version). Обновление НЕ
# стирает пользовательскую конфигурацию. Перед изменениями создаётся backup.

set -euo pipefail

# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

NO_PULL=0
while (( $# > 0 )); do
  case "$1" in
    --no-pull) NO_PULL=1; shift ;;
    --allow-placeholder) ALLOW_PLACEHOLDER=1; shift ;;
    --yes|-y)  ASSUME_YES=1; shift ;;
    --help|-h) grep -E '^#( |$)' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "Неизвестный аргумент: $1" ;;
  esac
done

require_root "$@"
export ALLOW_PLACEHOLDER="${ALLOW_PLACEHOLDER:-0}"
print_banner "Portable Mihomo Gateway: update"
cd "${PROJECT_DIR}"

if [[ ! -f "${SETTINGS_FILE}" ]]; then
  die "Нет ${SETTINGS_FILE}. Обновление отменено."
fi
load_settings_env
IMAGE="$(image_ref)"
info "Целевая версия: ${IMAGE}"

# 1. Backup
PRE_BACKUP="$("${SCRIPT_DIR}/backup.sh" --tag pre-update)"
[[ -f "${PRE_BACKUP}" ]] || die "Не удалось создать backup"
ok "Backup: ${PRE_BACKUP}"

rollback_on_failure() {
  warn "Обновление не удалось — откат к предыдущему состоянию..."
  compose logs --tail 80 || true
  if [[ -x "${SCRIPT_DIR}/rollback.sh" ]]; then
    "${SCRIPT_DIR}/rollback.sh" --file "${PRE_BACKUP}" --yes --no-deploy || warn "rollback завершился с ошибкой"
    compose up -d --force-recreate --remove-orphans || true
    wait_for_tun 45 || true
    "${SCRIPT_DIR}/net-setup.sh" apply || true
    if wait_for_health 90; then
      ok "Откат успешен, шлюз снова healthy"
    else
      err "Откат не восстановил healthy-состояние. Требуется ручная диагностика: doctor.sh"
    fi
  fi
  exit 1
}

# 2. Генерация и проверка конфигурации
gen_args=()
[[ "${ALLOW_PLACEHOLDER:-0}" == "1" ]] && gen_args+=(--allow-placeholder)
"${PYTHON_BIN}" "${SCRIPT_DIR}/generate_config.py" --settings "${SETTINGS_FILE}" "${gen_args[@]}" \
  || rollback_on_failure
mkdir -p data/rules
install -m 600 generated/config.yaml data/config.yaml

# 3. Образ и geodata
if [[ "$NO_PULL" == "0" ]]; then
  docker pull "${IMAGE}" || rollback_on_failure
else
  docker image inspect "${IMAGE}" >/dev/null 2>&1 || die "Образ ${IMAGE} отсутствует (--no-pull)"
fi

tmp_geo="$(mktemp -d)"
if docker run --rm --entrypoint /bin/sh "${IMAGE}" \
      -c 'tar -C /root/.config/mihomo -cf - geoip.dat geoip.metadb geosite.dat' \
      | tar -C "${tmp_geo}" -xf -; then
  install -m 644 "${tmp_geo}/geoip.dat" data/geoip.dat
  install -m 644 "${tmp_geo}/geoip.metadb" data/geoip.metadb
  install -m 644 "${tmp_geo}/geosite.dat" data/geosite.dat
else
  rm -rf "${tmp_geo}"
  rollback_on_failure
fi
rm -rf "${tmp_geo}"

docker run --rm -v "${PROJECT_DIR}/data:/root/.config/mihomo" \
  --entrypoint /mihomo "${IMAGE}" -t -d /root/.config/mihomo \
  || rollback_on_failure
ok "Новая конфигурация валидна"

# 4. Применение
compose up -d --force-recreate --remove-orphans || rollback_on_failure
wait_for_tun 45 || rollback_on_failure
"${SCRIPT_DIR}/net-setup.sh" apply || rollback_on_failure
wait_for_health 90 || rollback_on_failure

# 5. Обновление списков правил (не критично)
if [[ -x "${SCRIPT_DIR}/update-rules.sh" ]]; then
  "${SCRIPT_DIR}/update-rules.sh" || warn "Не удалось обновить rule-providers (продолжаю)"
fi

ok "Обновление завершено: ${IMAGE}"
cat >&2 <<EOF
Проверка: sudo ./scripts/doctor.sh
Откат:    sudo ./scripts/rollback.sh --last
EOF
