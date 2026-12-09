#!/usr/bin/env bash
# shellcheck shell=bash
# backup.sh - резервная копия настроек и сгенерированных данных.
#
# В архив попадают: settings.yaml, .env, generated/, data/ (config, secret,
# rules; без тяжёлой geodata), compose.yaml и MANIFEST.
# Логи, backups и кэш исключаются. Права архива: 600.

set -euo pipefail

# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

TAG="manual"
while (( $# > 0 )); do
  case "$1" in
    --tag) TAG="${2:-manual}"; shift 2 ;;
    --tag=*) TAG="${1#*=}"; shift ;;
    --help|-h)
      grep -E '^#( |$)' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *) die "Неизвестный аргумент: $1" ;;
  esac
done

require_root "$@"

# Backup — сервисная операция: заглушка VLESS не должна её блокировать.
export ALLOW_PLACEHOLDER="${ALLOW_PLACEHOLDER:-1}"

KEEP=10
BACKUP_ROOT="${PROJECT_DIR}/backups"
if [[ -f "${SETTINGS_FILE}" ]]; then
  # Настройки могут быть невалидны — backup всё равно должен работать.
  # shellcheck disable=SC1090
  eval "$("${PYTHON_BIN}" "${SCRIPT_DIR}/settings_env.py" --settings "${SETTINGS_FILE}" 2>/dev/null)" || true
  KEEP="${BACKUP_KEEP:-10}"
  [[ -n "${BACKUP_DIR:-}" ]] || BACKUP_DIR="./backups"
  if [[ "${BACKUP_DIR}" = /* ]]; then
    BACKUP_ROOT="${BACKUP_DIR}"
  else
    BACKUP_ROOT="${PROJECT_DIR}/${BACKUP_DIR#./}"
  fi
fi
mkdir -p "${BACKUP_ROOT}"
chmod 700 "${BACKUP_ROOT}"

TS="$(timestamp)"
SAFE_TAG="$(printf '%s' "$TAG" | tr -c 'A-Za-z0-9_.-' '_')"
OUT="${BACKUP_ROOT}/backup-${TS}-${SAFE_TAG}.tar.gz"

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
mkdir -p "${WORK}/payload"

# Собираем только нужное.
for item in settings.yaml .env compose.yaml Dockerfile README.md config systemd; do
  if [[ -e "${PROJECT_DIR}/${item}" ]]; then
    cp -a "${PROJECT_DIR}/${item}" "${WORK}/payload/"
  fi
done
mkdir -p "${WORK}/payload/generated"
if [[ -d "${PROJECT_DIR}/generated" ]]; then
  cp -a "${PROJECT_DIR}/generated/." "${WORK}/payload/generated/" 2>/dev/null || true
fi

mkdir -p "${WORK}/payload/data/rules"
if [[ -f "${PROJECT_DIR}/data/config.yaml" ]]; then
  cp -a "${PROJECT_DIR}/data/config.yaml" "${WORK}/payload/data/"
fi
if [[ -f "${PROJECT_DIR}/data/controller.secret" ]]; then
  cp -a "${PROJECT_DIR}/data/controller.secret" "${WORK}/payload/data/"
fi
if [[ -d "${PROJECT_DIR}/data/rules" ]]; then
  cp -a "${PROJECT_DIR}/data/rules/." "${WORK}/payload/data/rules/" 2>/dev/null || true
fi

VERSION="unknown"
IMAGE="unknown"
if [[ -f "${PROJECT_DIR}/generated/gateway.json" ]]; then
  VERSION="$("${PYTHON_BIN}" - "${PROJECT_DIR}/generated/gateway.json" <<'PY' 2>/dev/null || echo unknown
import json,sys
d=json.load(open(sys.argv[1]))
print(d.get("mihomo_version","unknown"))
PY
)"
  IMAGE="$("${PYTHON_BIN}" - "${PROJECT_DIR}/generated/gateway.json" <<'PY' 2>/dev/null || echo unknown
import json,sys
d=json.load(open(sys.argv[1]))
print(d.get("mihomo_image","unknown"))
PY
)"
fi

cat > "${WORK}/payload/MANIFEST.txt" <<EOF
Portable Mihomo Gateway backup
created: $(date -Is)
host: $(hostname)
tag: ${TAG}
mihomo_version: ${VERSION}
mihomo_image: ${IMAGE}
project_dir: ${PROJECT_DIR}
EOF

tar -C "${WORK}/payload" -czf "${OUT}" .
chmod 600 "${OUT}"

# Ротация: оставляем KEEP последних архивов.
mapfile -t old < <(ls -1t "${BACKUP_ROOT}"/backup-*.tar.gz 2>/dev/null | tail -n +"$((KEEP + 1))")
if (( ${#old[@]} > 0 )); then
  rm -f "${old[@]}"
fi

echo "${OUT}"
