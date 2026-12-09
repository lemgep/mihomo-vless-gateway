#!/usr/bin/env bash
# shellcheck shell=bash
# lib.sh - общие функции скриптов Portable Mihomo Gateway.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(cd "${SCRIPT_DIR}/.." && pwd)"
SETTINGS_FILE="${SETTINGS_FILE:-${PROJECT_DIR}/settings.yaml}"
PYTHON_BIN="${PYTHON_BIN:-python3}"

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

# Сохраняем исходные аргументы ДО того, как скрипт начнёт их разбирать.
# Это нужно, чтобы sudo-перезапуск не потерял флаги (--keep-net и т.п.).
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

load_settings_env() {
  local raw args=()
  if [[ "${ALLOW_PLACEHOLDER:-0}" == "1" ]]; then
    args+=(--allow-placeholder)
  fi
  if ! raw="$("${PYTHON_BIN}" "${SCRIPT_DIR}/settings_env.py" --settings "${SETTINGS_FILE}" "${args[@]}")"; then
    die "Ошибка валидации ${SETTINGS_FILE}"
  fi
  # shellcheck disable=SC2086
  eval "${raw}"
}

generate_config() {
  local extra=("$@")
  "${PYTHON_BIN}" "${SCRIPT_DIR}/generate_config.py" \
    --settings "${SETTINGS_FILE}" "${extra[@]}"
}

settings_hash() {
  sha256sum "${SETTINGS_FILE}" 2>/dev/null | awk '{print $1}'
}

confirm() {
  local prompt="${1:-Продолжить?}" answer
  if [[ "${ASSUME_YES:-0}" == "1" ]]; then
    return 0
  fi
  read -r -p "${prompt} [y/N] " answer
  [[ "${answer}" =~ ^[YyДд]$ ]]
}

image_ref() {
  printf '%s:%s' "${MIHOMO_IMAGE}" "${MIHOMO_VERSION}"
}

validate_with_image() {
  local image
  image="$(image_ref)"
  info "Проверка config.yaml бинарником Mihomo из образа ${image}..."
  docker run --rm \
    -v "${PROJECT_DIR}/generated/config.yaml:/root/.config/mihomo/config.yaml:ro" \
    --entrypoint /mihomo \
    "${image}" -t -d /root/.config/mihomo
}

container_name() {
  printf '%s' "${GATEWAY_NAME:-mihomo-gateway}"
}

wait_for_tun() {
  local timeout="${1:-40}" i=0
  while (( i < timeout )); do
    if ip link show "${TUN_DEV}" >/dev/null 2>&1; then
      return 0
    fi
    sleep 1
    (( i++ )) || true
  done
  return 1
}

wait_for_health() {
  local timeout="${1:-90}" i=0 name status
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

print_banner() {
  printf '%s\n' "${C_BOLD}=== ${1} ===${C_RESET}" >&2
}
