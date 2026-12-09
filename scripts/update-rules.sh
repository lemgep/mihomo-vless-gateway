#!/usr/bin/env bash
# shellcheck shell=bash
# update-rules.sh - обновление rule-providers вручную.
#
# Скачивает списки во временный файл, проверяет формат и размер, и только потом
# атомарно заменяет рабочую версию. При ошибке сохраняется последняя рабочая
# версия. После успешной замены просит Mihomo перечитать провайдер через API.

set -euo pipefail

# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

for arg in "$@"; do
  case "$arg" in
    --allow-placeholder) ALLOW_PLACEHOLDER=1 ;;
    --yes|-y) ASSUME_YES=1 ;;
    --help|-h) grep -E '^#( |$)' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) die "Неизвестный аргумент: $arg" ;;
  esac
done
require_root "$@"
# Обновление списков не зависит от доступности VLESS-сервера.
export ALLOW_PLACEHOLDER="${ALLOW_PLACEHOLDER:-1}"
load_settings_env

mkdir -p "${PROJECT_DIR}/data/rules"
chmod 755 "${PROJECT_DIR}/data/rules"

prov_args=(--settings "${SETTINGS_FILE}" --providers)
[[ "${ALLOW_PLACEHOLDER:-0}" == "1" ]] && prov_args+=(--allow-placeholder)
provider_lines="$("${PYTHON_BIN}" "${SCRIPT_DIR}/settings_env.py" "${prov_args[@]}")"

if [[ -z "${provider_lines}" ]]; then
  warn "В settings.yaml нет включённых rule-providers"
  exit 0
fi

SECRET=""
if [[ -f "${CONTROLLER_SECRET_FILE}" ]]; then
  SECRET="$(cat "${CONTROLLER_SECRET_FILE}")"
fi

updated=0
failed=0
while IFS=$'\t' read -r name url format ext interval; do
  [[ -n "${name}" ]] || continue
  dest="${PROJECT_DIR}/data/rules/${name}.${ext}"
  tmp="${PROJECT_DIR}/data/rules/.${name}.tmp"
  info "Загрузка ${name} (${format})..."
  if ! curl -fsSL --retry 3 --retry-delay 3 --connect-timeout 15 --max-time 180 \
        -o "${tmp}" "${url}"; then
    warn "  не удалось скачать ${name}; сохраняю прошлую версию"
    rm -f "${tmp}"
    failed=$((failed + 1))
    continue
  fi

  valid=1
  size="$(stat -c %s "${tmp}" 2>/dev/null || echo 0)"
  if (( size < 100 )); then
    valid=0
  fi
  if grep -qi '<html' "${tmp}" 2>/dev/null; then
    valid=0
  fi
  case "${format}" in
    mrs)
      "${PYTHON_BIN}" - "${tmp}" <<'PY' || valid=0
import sys
with open(sys.argv[1], "rb") as fh:
    sys.exit(0 if fh.read(4) == b"\x28\xb5\x2f\xfd" else 1)
PY
      ;;
    yaml)
      grep -qE '^[[:space:]]*payload:' "${tmp}" || valid=0
      ;;
    text)
      grep -qE '[^[:space:]]' "${tmp}" || valid=0
      ;;
  esac

  if [[ "${valid}" != "1" ]]; then
    warn "  ${name}: файл не прошёл проверку формата; сохраняю прошлую версию"
    rm -f "${tmp}"
    failed=$((failed + 1))
    continue
  fi

  chmod 644 "${tmp}"
  mv -f "${tmp}" "${dest}"
  updated=$((updated + 1))
  ok "  ${name}: обновлён ($(numfmt --to=iec "${size}" 2>/dev/null || echo "${size}B"))"

  if [[ -n "${SECRET}" ]] && command -v curl >/dev/null 2>&1; then
    if curl -fsS --max-time 10 -X PUT \
          "http://${CONTROLLER_HOST}:${CONTROLLER_PORT}/providers/rules/${name}" \
          -H "Authorization: Bearer ${SECRET}" >/dev/null 2>&1; then
      info "  ${name}: Mihomo перечитал провайдер"
    else
      warn "  ${name}: API недоступен, Mihomo подхватит файл по интервалу"
    fi
  fi
done <<< "${provider_lines}"

info "Готово: обновлено=${updated}, ошибок=${failed}"
(( failed == 0 )) || exit 1
