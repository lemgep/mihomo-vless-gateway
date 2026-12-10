#!/usr/bin/env bash
# shellcheck shell=bash
# setup.sh - превращает Linux-VM в простой VLESS-шлюз.
#
#   sudo ./setup.sh                     # спросит ссылку скрытым вводом
#   sudo ./setup.sh --url 'vless://...' # не рекомендуется: ссылка видна в ps
#
# Скрипт: проверяет хост, готовит Docker, генерирует конфиг, запускает
# контейнер, применяет nft/ip rule и печатает команды для MikroTik.
# DHCP и DNS в сети НЕ меняет.

set -euo pipefail

# shellcheck source=lib/common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib/common.sh"

URL_ARG=""
URL_STDIN=0
IFACE=""
MTU=""
IMAGE=""
VERSION=""
INSTALL_DOCKER=0
NO_PULL=0
NO_TEST=0
FORCE=0

while (( $# )); do
  case "$1" in
    --url)            URL_ARG="${2:-}"; shift 2 ;;
    --url=*)          URL_ARG="${1#*=}"; shift ;;
    --url-stdin)      URL_STDIN=1; shift ;;
    --iface)          IFACE="${2:-}"; shift 2 ;;
    --iface=*)        IFACE="${1#*=}"; shift ;;
    --mtu)            MTU="${2:-}"; shift 2 ;;
    --mtu=*)          MTU="${1#*=}"; shift ;;
    --image)          IMAGE="${2:-}"; shift 2 ;;
    --image=*)        IMAGE="${1#*=}"; shift ;;
    --version)        VERSION="${2:-}"; shift 2 ;;
    --version=*)      VERSION="${1#*=}"; shift ;;
    --install-docker) INSTALL_DOCKER=1; shift ;;
    --no-pull)        NO_PULL=1; shift ;;
    --no-test)        NO_TEST=1; shift ;;
    --force)          FORCE=1; shift ;;
    --yes|-y)         ASSUME_YES=1; shift ;;
    --help|-h)
      grep -E '^#( |$)' "$0" | grep -v 'shellcheck' | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *) die "Неизвестный аргумент: $1" ;;
  esac
done

require_root "${ORIGINAL_ARGS[@]}"
print_banner "VLESS gateway: setup"

cd "${PROJECT_DIR}"

# --------------------------------------------------------------------------- #
# 0. Защита от случайной перезаписи чужой установки
# --------------------------------------------------------------------------- #
if [[ -f data/config.yaml && ! -f gateway.yaml && "$FORCE" == "0" ]]; then
  die "Найдена старая установка (data/config.yaml без gateway.yaml). \
Это версия v1. Используйте --force, если хотите заменить её."
fi

if [[ "$FORCE" == "1" ]]; then
  info "Убираю правила/юнит старой версии (v1)..."
  systemctl disable --now mihomo-gateway-net.service >/dev/null 2>&1 || true
  rm -f /etc/systemd/system/mihomo-gateway-net.service
  systemctl daemon-reload 2>/dev/null || true
  nft delete table inet mihomo_gw 2>/dev/null || true
  while ip rule del fwmark 0x1 table 100 2>/dev/null; do :; done
  ip route del default dev mihomo0 table 100 2>/dev/null || true
fi

# --------------------------------------------------------------------------- #
# 1. Базовые зависимости
# --------------------------------------------------------------------------- #
for cmd in ip nft python3 curl flock; do
  require_cmd "$cmd"
done
if ! command -v iptables >/dev/null 2>&1; then
  warn "iptables не найден: FORWARD-правила не будут добавлены (обычно нужны Docker)"
fi

if ! "${PYTHON_BIN}" -c 'import yaml' 2>/dev/null; then
  if command -v apt-get >/dev/null 2>&1; then
    export DEBIAN_FRONTEND=noninteractive
    info "Установка python3-yaml..."
    apt-get update -qq && apt-get install -y -qq python3-yaml
  else
    die "Нужен PyYAML: установите пакет python3-yaml"
  fi
fi

# --------------------------------------------------------------------------- #
# 2. Docker + Compose
# --------------------------------------------------------------------------- #
install_docker_apt() {
  export DEBIAN_FRONTEND=noninteractive
  info "Установка Docker Engine и Compose..."
  apt-get update -qq
  apt-get install -y -qq docker.io || die "Не удалось установить docker.io"
  apt-get install -y -qq docker-compose-v2 2>/dev/null \
    || apt-get install -y -qq docker-compose-plugin 2>/dev/null \
    || warn "Compose-плагин не установился автоматически"
}

if ! command -v docker >/dev/null 2>&1; then
  if [[ "$INSTALL_DOCKER" == "1" ]]; then
    install_docker_apt
  else
    die "Docker не установлен. Повторите: sudo ./setup.sh --install-docker"
  fi
fi
systemctl enable --now docker >/dev/null 2>&1 || true
docker info >/dev/null 2>&1 || die "Docker daemon не запущен"
if ! docker compose version >/dev/null 2>&1; then
  [[ "$INSTALL_DOCKER" == "1" ]] && install_docker_apt
fi
docker compose version >/dev/null 2>&1 || die "Docker Compose v2 не найден"
ok "Docker: $(docker version --format '{{.Server.Version}}'), Compose: $(docker compose version --short 2>/dev/null || echo v2)"

# --------------------------------------------------------------------------- #
# 3. TUN
# --------------------------------------------------------------------------- #
lsmod 2>/dev/null | grep -q '^tun ' || modprobe tun 2>/dev/null || true
if [[ ! -e /dev/net/tun ]]; then
  mkdir -p /dev/net
  mknod /dev/net/tun c 10 200 2>/dev/null || true
  chmod 666 /dev/net/tun 2>/dev/null || true
fi
[[ -c /dev/net/tun ]] || die "/dev/net/tun недоступен: включите CONFIG_TUN в ядре"
ok "TUN доступен"

# --------------------------------------------------------------------------- #
# 4. Ссылка
# --------------------------------------------------------------------------- #
if [[ -n "$URL_ARG" ]]; then
  warn "Ссылка передана аргументом и могла попасть в history/ps. \
Безопаснее запускать ./setup.sh без --url."
  URL="$URL_ARG"
elif [[ "$URL_STDIN" == "1" ]]; then
  URL="$(cat)"
else
  printf 'Вставьте VLESS-ссылку: ' >&2
  IFS= read -r -s URL || true
  printf '\n' >&2
fi
URL="${URL//$'\r'/}"
URL="${URL#"${URL%%[![:space:]]*}"}"
URL="${URL%"${URL##*[![:space:]]}"}"
[[ -n "$URL" ]] || die "Пустая VLESS-ссылка"

printf '%s' "$URL" | "${PYTHON_BIN}" "${PY_RENDER}" check-url --url-stdin >/dev/null \
  || die "Ссылка не принята. Проверьте, что скопирована целиком."

# --------------------------------------------------------------------------- #
# 5. Генерация конфигурации
# --------------------------------------------------------------------------- #
init_args=(--gateway "${GATEWAY_FILE}" init --url-stdin)
[[ -n "$IFACE" ]] && init_args+=(--iface "$IFACE")
[[ -n "$MTU" ]] && init_args+=(--mtu "$MTU")
[[ -n "$IMAGE" ]] && init_args+=(--image "$IMAGE")
[[ -n "$VERSION" ]] && init_args+=(--version "$VERSION")
if [[ -f "$GATEWAY_FILE" && -z "$IFACE" && -z "$MTU" && -z "$IMAGE" && -z "$VERSION" ]]; then
  init_args+=(--reuse)
fi

printf '%s' "$URL" | "${PYTHON_BIN}" "${PY_RENDER}" "${init_args[@]}"
load_gateway_env
ok "Конфигурация сгенерирована"

# Предварительная проверка TCP до VLESS-сервера: частая причина "self-test failed".
if ! "${PYTHON_BIN}" -c 'import socket, sys; socket.create_connection((sys.argv[1], int(sys.argv[2])), timeout=6).close()' \
     "${VLESS_SERVER}" "${VLESS_PORT}" 2>/dev/null; then
  warn "VLESS-сервер ${VLESS_SERVER}:${VLESS_PORT} не принимает TCP-соединения."
  warn "Проверьте ссылку/порт и доступность сервера: nc -vz ${VLESS_SERVER} ${VLESS_PORT}"
  warn "Продолжаю: если сервер недоступен, self-test в конце не пройдёт."
fi

# --------------------------------------------------------------------------- #
# 6. sysctl
# --------------------------------------------------------------------------- #
SYSCTL_FILE="/etc/sysctl.d/99-mihomo-gateway.conf"
cat > "${SYSCTL_FILE}" <<EOF
# Managed by mihomo-vless-gateway
net.ipv4.ip_forward = 1
net.ipv4.conf.all.forwarding = 1
net.ipv4.conf.all.rp_filter = 2
net.ipv4.conf.default.rp_filter = 2
EOF
chmod 644 "${SYSCTL_FILE}"
sysctl --system >/dev/null
ok "sysctl: ip_forward=1, rp_filter=2 (${SYSCTL_FILE})"

# --------------------------------------------------------------------------- #
# 7. Образ и проверка конфига
# --------------------------------------------------------------------------- #
if [[ "$NO_PULL" == "0" ]]; then
  compose pull
else
  docker image inspect "$(image_ref)" >/dev/null 2>&1 \
    || die "Образ $(image_ref) отсутствует локально (--no-pull)"
fi
validate_config_with_image
ok "Mihomo принял конфигурацию"

# --------------------------------------------------------------------------- #
# 8. Запуск
# --------------------------------------------------------------------------- #
compose up -d --force-recreate --remove-orphans
if ! wait_for_tun "${TUN_DEV}" 45; then
  compose logs --tail 80 || true
  die "TUN ${TUN_DEV} не появился. Смотрите логи выше."
fi
ok "TUN ${TUN_DEV} создан"

# --------------------------------------------------------------------------- #
# 9. Маршрутизация + watchdog
# --------------------------------------------------------------------------- #
bash "${PROJECT_DIR}/net/routing.sh" apply

UNIT_SRC="${PROJECT_DIR}/systemd/mihomo-routing.service.in"
UNIT_DST="/etc/systemd/system/mihomo-routing.service"
if [[ -f "$UNIT_SRC" ]]; then
  tmp_unit="$(mktemp)"
  sed "s|@PROJECT_DIR@|${PROJECT_DIR}|g" "$UNIT_SRC" > "$tmp_unit"
  install -m 644 "$tmp_unit" "$UNIT_DST"
  rm -f "$tmp_unit"
  systemctl daemon-reload
  systemctl enable mihomo-routing.service >/dev/null
  systemctl restart mihomo-routing.service
  ok "Watchdog маршрутизации запущен"
else
  warn "Не найден $UNIT_SRC — watchdog не установлен"
fi

# --------------------------------------------------------------------------- #
# 10. Проверка
# --------------------------------------------------------------------------- #
if wait_for_health 30; then
  ok "Контейнер healthy"
else
  warn "Healthcheck не прошёл за 30с (проверьте: docker compose logs)"
fi

if [[ "$NO_TEST" == "0" ]]; then
  if bash "${PROJECT_DIR}/gateway.sh" test; then
    ok "Трафик через VLESS работает"
  else
    compose logs --tail 100 || true
    die "Self-test не прошёл. Логи выше."
  fi
fi

# --------------------------------------------------------------------------- #
# 11. Итог
# --------------------------------------------------------------------------- #
print_banner "setup завершён"
cat >&2 <<EOF
Шлюз запущен.
  LAN:      ${LAN_ADDR} (${LAN_CIDR}) via ${LAN_IFACE}
  upstream: ${UPSTREAM_GW}
  TUN:      ${TUN_DEV} mtu=${TUN_MTU}
  VLESS:    ${VLESS_SERVER}:${VLESS_PORT}

DHCP и DNS не изменялись. Теперь настройте основной роутер — команды ниже.
Проверка в любой момент: sudo ./gateway.sh status && sudo ./gateway.sh test
EOF

"${PYTHON_BIN}" "${PY_RENDER}" --gateway "${GATEWAY_FILE}" routeros
