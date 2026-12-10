#!/usr/bin/env bash
# shellcheck shell=bash
# common.sh - общие функции простого VLESS-шлюза.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
GATEWAY_FILE="${GATEWAY_FILE:-${PROJECT_DIR}/gateway.yaml}"
PYTHON_BIN="${PYTHON_BIN:-python3}"
PY_RENDER="${PROJECT_DIR}/py/render_config.py"

if [[ -t 2 ]]; then
  C_RESET=$'\033[0m'; C_RED=$'\033[31m'; C_GRN=$'\033[32m'
  C_YEL=$'\033[33m'; C_BLU=$'\033[34m'; C_BOLD=$'\033[1m'
else
  C_RESET=""; C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""; C_BOLD=""
fi

log()   { printf '%s [%-5s] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" "$2" >&2; }
info()  { log INFO  "$*"; }
warn()  { log WARN  "$*"; }
err()   { log ERROR "$*"; }
ok()    { log OK    "$*"; }
die()   { err "$*"; exit 1; }

ORIGINAL_ARGS=("$@")

require_root() {
  if [[ ${EUID} -ne 0 ]]; then
    command -v sudo >/dev/null 2>&1 || die "Нужны права root (sudo не найден)"
    info "Перезапуск с sudo..."
    exec sudo -E bash "$0" "${ORIGINAL_ARGS[@]}"
  fi
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "Не найдена команда: $1"
}

timestamp() { date '+%Y%m%d-%H%M%S'; }

compose() {
  ( cd "${PROJECT_DIR}" && docker compose \
      --project-directory "${PROJECT_DIR}" \
      --env-file "${PROJECT_DIR}/.env" "$@" )
}

load_gateway_env() {
  local raw
  if ! raw="$("${PYTHON_BIN}" "${PY_RENDER}" --gateway "${GATEWAY_FILE}" env)"; then
    die "Ошибка чтения ${GATEWAY_FILE}"
  fi
  # shellcheck disable=SC2086
  eval "${raw}"
}

render_config() {
  "${PYTHON_BIN}" "${PY_RENDER}" --gateway "${GATEWAY_FILE}" "$@"
}

confirm() {
  local prompt="${1:-Продолжить?}" answer
  if [[ "${ASSUME_YES:-0}" == "1" ]]; then
    return 0
  fi
  read -r -p "${prompt} [y/N] " answer
  [[ "${answer}" =~ ^[YyДд]$ ]]
}

print_banner() {
  printf '%s\n' "${C_BOLD}=== ${1} ===${C_RESET}" >&2
}

image_ref() {
  local image version
  image="$(awk -F= '/^MIHOMO_IMAGE=/{print $2}' "${PROJECT_DIR}/.env" 2>/dev/null || true)"
  version="$(awk -F= '/^MIHOMO_VERSION=/{print $2}' "${PROJECT_DIR}/.env" 2>/dev/null || true)"
  printf '%s:%s' "${image:-metacubex/mihomo}" "${version:-v1.19.34}"
}

container_name() {
  local name
  name="$(awk -F= '/^COMPOSE_PROJECT_NAME=/{print $2}' "${PROJECT_DIR}/.env" 2>/dev/null || true)"
  printf '%s' "${name:-mihomo-gateway}"
}

wait_for_tun() {
  local device="${1:-mihomo0}" timeout="${2:-45}" i=0
  while (( i < timeout )); do
    if ip link show "${device}" >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
    (( i++ )) || true
  done
  return 1
}

wait_for_health() {
  local timeout="${1:-60}" i=0 name status
  name="$(container_name)"
  while (( i < timeout )); do
    status="$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "${name}" 2>/dev/null || echo missing)"
    case "${status}" in
      healthy) return 0 ;;
      unhealthy) return 1 ;;
      missing) return 1 ;;
    esac
    sleep 2
    (( i += 2 )) || true
  done
  return 1
}

validate_config_with_image() {
  local image
  image="$(image_ref)"
  info "Проверка config.yaml бинарником Mihomo из образа ${image}..."
  docker run --rm \
    -v "${PROJECT_DIR}/generated:/cfg:ro" \
    --entrypoint /mihomo \
    "${image}" -t -d /cfg
}
