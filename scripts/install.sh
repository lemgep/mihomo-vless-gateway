#!/usr/bin/env bash
# shellcheck shell=bash
# install.sh - подготовка Linux-хоста для Portable Mihomo Gateway.
#
# Что делает:
#   * проверяет дистрибутив/архитектуру/ядро/TUN;
#   * проверяет (при необходимости ставит) Docker Engine + Compose;
#   * проверяет nftables/iptables-nft;
#   * включает IPv4 forwarding через /etc/sysctl.d (с backup);
#   * проверяет конфликты портов/служб;
#   * готовит каталоги и права;
#   * устанавливает systemd-watchdog для маршрутизации.
#
# НЕ меняет IP-адрес Ubuntu и default gateway. НЕ трогает чужие firewall-правила.
# Идемпотентен: повторный запуск безопасен.

set -euo pipefail

# shellcheck source=lib.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/lib.sh"

INSTALL_DOCKER=0
SKIP_SYSCTL=0
for arg in "$@"; do
  case "$arg" in
    --install-docker) INSTALL_DOCKER=1 ;;
    --skip-sysctl)    SKIP_SYSCTL=1 ;;
    --yes|-y)         ASSUME_YES=1 ;;
    --help|-h)
      grep -E '^#( |$)' "$0" | sed 's/^# \{0,1\}//'
      exit 0 ;;
    *) die "Неизвестный аргумент: $arg" ;;
  esac
done

require_root "$@"
print_banner "Portable Mihomo Gateway: install"

if [[ ! -f "${SETTINGS_FILE}" ]]; then
  if [[ -f "${PROJECT_DIR}/settings.example.yaml" ]]; then
    cp "${PROJECT_DIR}/settings.example.yaml" "${SETTINGS_FILE}"
    chmod 600 "${SETTINGS_FILE}"
    warn "settings.yaml отсутствовал — создан из settings.example.yaml. Отредактируйте его!"
  else
    die "Не найден ${SETTINGS_FILE}"
  fi
fi

# --------------------------------------------------------------------------- #
# 1. Дистрибутив и архитектура
# --------------------------------------------------------------------------- #
[[ -r /etc/os-release ]] || die "Не найден /etc/os-release"
# shellcheck disable=SC1091
. /etc/os-release
DISTRO_ID="${ID:-unknown}"
DISTRO_VER="${VERSION_ID:-unknown}"
ARCH="$(uname -m)"
case "$ARCH" in
  x86_64|aarch64|arm64) : ;;
  *) warn "Архитектура ${ARCH} не тестировалась (поддержаны amd64/arm64)" ;;
esac
case "$DISTRO_ID" in
  ubuntu|debian) ok "Дистрибутив: ${PRETTY_NAME:-$DISTRO_ID $DISTRO_VER} (${ARCH})" ;;
  *) warn "Дистрибутив ${DISTRO_ID} не тестировался; продолжаю с осторожностью" ;;
esac

load_settings_env
ok "Настройки прочитаны: LAN ${LAN_ADDR}/${LAN_CIDR} if=${LAN_IFACE}, gw=${UPSTREAM_GW}, TUN=${TUN_DEV}"

# --------------------------------------------------------------------------- #
# 2. Базовые утилиты
# --------------------------------------------------------------------------- #
for cmd in ip nft iptables python3 sha256sum curl ss; do
  require_cmd "$cmd"
done
"${PYTHON_BIN}" -c 'import yaml' 2>/dev/null || die "Не найден PyYAML. Установите: sudo apt-get install -y python3-yaml"
ok "Базовые утилиты присутствуют"

# --------------------------------------------------------------------------- #
# 3. Docker Engine + Compose
# --------------------------------------------------------------------------- #
install_docker_apt() {
  info "Установка Docker Engine и Compose из репозитория дистрибутива..."
  export DEBIAN_FRONTEND=noninteractive
  apt-get update -qq
  if ! apt-get install -y -qq docker.io; then
    die "Не удалось установить docker.io. Установите Docker вручную (см. README)."
  fi
  apt-get install -y -qq docker-compose-v2 2>/dev/null \
    || apt-get install -y -qq docker-compose-plugin 2>/dev/null \
    || warn "Не удалось установить compose-плагин автоматически"
}

if ! command -v docker >/dev/null 2>&1; then
  if [[ "$INSTALL_DOCKER" == "1" ]]; then
    install_docker_apt
  else
    die "Docker не установлен. Повторите с --install-docker или установите Docker вручную."
  fi
fi
systemctl enable --now docker >/dev/null 2>&1 || true
docker version >/dev/null 2>&1 || die "Docker daemon не запущен"
if ! docker compose version >/dev/null 2>&1; then
  if [[ "$INSTALL_DOCKER" == "1" ]]; then
    install_docker_apt
  fi
fi
docker compose version >/dev/null 2>&1 || die "Docker Compose (v2) не найден"
ok "Docker: $(docker version --format '{{.Server.Version}}'), Compose: $(docker compose version --short 2>/dev/null || echo v2)"

# --------------------------------------------------------------------------- #
# 4. TUN и ядро
# --------------------------------------------------------------------------- #
if ! lsmod 2>/dev/null | grep -q '^tun '; then
  modprobe tun 2>/dev/null || true
fi
if [[ ! -e /dev/net/tun ]]; then
  warn "/dev/net/tun отсутствует — создаю device node"
  mkdir -p /dev/net
  mknod /dev/net/tun c 10 200 2>/dev/null || true
  chmod 666 /dev/net/tun 2>/dev/null || true
fi
[[ -c /dev/net/tun ]] || die "/dev/net/tun недоступен. Включите CONFIG_TUN в ядре."
ok "TUN доступен: $(ls -l /dev/net/tun)"

# --------------------------------------------------------------------------- #
# 5. nftables / iptables-nft
# --------------------------------------------------------------------------- #
nft list ruleset >/dev/null 2>&1 || die "nftables недоступен (нужен CAP_NET_ADMIN/root)"
iptables -w 5 -L FORWARD -n >/dev/null 2>&1 || die "iptables (nft backend) недоступен"
if iptables -V 2>/dev/null | grep -q 'nf_tables'; then
  ok "iptables работает через nf_tables backend"
else
  warn "iptables не использует nf_tables; правила могут конфликтовать с nftables"
fi

# --------------------------------------------------------------------------- #
# 6. Проверка конфликтов портов/служб
# --------------------------------------------------------------------------- #
if ss -H -lnt "sport = :${CONTROLLER_PORT}" 2>/dev/null | grep -q .; then
  warn "Порт controller ${CONTROLLER_PORT} уже занят (возможно, старый экземпляр Mihomo)"
fi
if ss -H -lnt "sport = :${MIXED_PORT}" 2>/dev/null | grep -q .; then
  warn "Порт mixed ${MIXED_PORT} уже занят"
fi
if ss -H -lnt "dst ${LAN_DNS} and sport = :53" 2>/dev/null | grep -q .; then
  warn "DNS ${LAN_DNS}:53 уже слушается. Если это systemd-resolved — проверьте, что он не на этом адресе."
fi

OLD_SERVICES=()
for svc in mihomo clash clash-meta mihomo-meta; do
  if systemctl list-unit-files "${svc}.service" >/dev/null 2>&1 && \
     systemctl cat "${svc}.service" >/dev/null 2>&1; then
    if systemctl is-active --quiet "${svc}.service"; then
      OLD_SERVICES+=("${svc}.service")
    fi
  fi
done
if (( ${#OLD_SERVICES[@]} > 0 )); then
  warn "Обнаружены активные systemd-службы Mihomo: ${OLD_SERVICES[*]}"
  warn "Их НЕЛЬЗЯ запускать одновременно с контейнером. deploy.sh остановит их только после успешного healthcheck (--stop-old)."
fi

# --------------------------------------------------------------------------- #
# 7. sysctl (IPv4 forwarding) + backup
# --------------------------------------------------------------------------- #
SYSCTL_FILE="/etc/sysctl.d/99-mihomo-gateway.conf"
if [[ "$SKIP_SYSCTL" == "0" && "$IPV4_FORWARDING" == "true" ]]; then
  BACKUP_DIR="${PROJECT_DIR}/backups/system-$(timestamp)"
  mkdir -p "$BACKUP_DIR"
  chmod 700 "$BACKUP_DIR"
  if [[ -f "$SYSCTL_FILE" ]]; then
    cp -a "$SYSCTL_FILE" "${BACKUP_DIR}/99-mihomo-gateway.conf.bak"
  fi
  cat > "$SYSCTL_FILE" <<EOF
# Managed by Portable Mihomo Gateway
# IPv4 forwarding для транзита LAN -> TUN -> Mihomo
net.ipv4.ip_forward = 1
net.ipv4.conf.all.forwarding = 1
# Loose rp_filter: на шлюзе используется policy routing (fwmark -> table ${TABLE_ID:-100})
net.ipv4.conf.all.rp_filter = 2
net.ipv4.conf.default.rp_filter = 2
EOF
  chmod 644 "$SYSCTL_FILE"
  sysctl --system >/dev/null
  ok "sysctl применён: ip_forward=1, rp_filter=2 (${SYSCTL_FILE})"
else
  info "sysctl пропущен (--skip-sysctl или ipv4_forwarding=false)"
fi

# --------------------------------------------------------------------------- #
# 8. Каталоги и права
# --------------------------------------------------------------------------- #
TARGET_USER="${SUDO_USER:-root}"
mkdir -p "${PROJECT_DIR}"/{generated,data/rules,logs,backups}
chmod 700 "${PROJECT_DIR}/data" "${PROJECT_DIR}/generated" "${PROJECT_DIR}/backups"
chmod 755 "${PROJECT_DIR}/logs"
if [[ -f "${SETTINGS_FILE}" ]]; then
  chown "${TARGET_USER}:${TARGET_USER}" "${SETTINGS_FILE}" 2>/dev/null || true
  chmod 600 "${SETTINGS_FILE}"
fi
chmod 755 "${PROJECT_DIR}/scripts"/*.sh "${PROJECT_DIR}/scripts"/*.py 2>/dev/null || true
ok "Каталоги подготовлены; settings.yaml: 600 (${TARGET_USER})"

# --------------------------------------------------------------------------- #
# 9. systemd watchdog маршрутизации
# --------------------------------------------------------------------------- #
UNIT_SRC="${PROJECT_DIR}/systemd/mihomo-gateway-net.service.in"
UNIT_DST="/etc/systemd/system/mihomo-gateway-net.service"
if [[ -f "$UNIT_SRC" ]]; then
  tmp_unit="$(mktemp)"
  sed "s|@PROJECT_DIR@|${PROJECT_DIR}|g" "$UNIT_SRC" > "$tmp_unit"
  if [[ -f "$UNIT_DST" ]] && ! cmp -s "$tmp_unit" "$UNIT_DST"; then
    cp -a "$UNIT_DST" "${PROJECT_DIR}/backups/system-$(timestamp)-mihomo-gateway-net.service.bak"
  fi
  install -m 644 "$tmp_unit" "$UNIT_DST"
  rm -f "$tmp_unit"
  systemctl daemon-reload
  systemctl enable mihomo-gateway-net.service >/dev/null
  ok "Установлен systemd unit: ${UNIT_DST} (enabled, запустится из deploy.sh)"
else
  warn "Не найден ${UNIT_SRC}; unit не установлен"
fi

# --------------------------------------------------------------------------- #
# 10. SSH-доступ
# --------------------------------------------------------------------------- #
if systemctl is-active --quiet ssh 2>/dev/null || systemctl is-active --quiet sshd 2>/dev/null; then
  ok "SSH-служба активна (порт 22 не изменяется, INPUT не блокируется)"
else
  warn "SSH-служба не активна. Убедитесь, что у вас есть консольный доступ."
fi

# --------------------------------------------------------------------------- #
# 11. Итог
# --------------------------------------------------------------------------- #
print_banner "install завершён"
cat >&2 <<EOF
Следующие шаги:
  1. Проверьте ${SETTINGS_FILE} (особенно vless.server и сетевые параметры).
  2. Запустите: sudo ./scripts/deploy.sh
  3. Диагностика: sudo ./scripts/doctor.sh
  4. Перенесите DHCP-шлюз/DNS клиентов на ${LAN_ADDR} (инструкция в README).

Ничего в сети клиентов не изменено автоматически.
EOF
