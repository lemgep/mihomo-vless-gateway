# =============================================================================
#  OPTIONAL: воспроизводимая сборка Mihomo Gateway из официального релиза
# -----------------------------------------------------------------------------
#  Официальный образ metacubex/mihomo уже существует, поддерживается и
#  используется по умолчанию (см. compose.yaml). Этот Dockerfile нужен, если
#  требуется собственная сборка с проверкой SHA-256 бинарника релиза.
#
#  Сборка:
#      docker build --build-arg MIHOMO_VERSION=v1.19.34 -t metacubex/mihomo:v1.19.34 .
#
#  Контрольные суммы берутся из digest официальных GitHub Releases
#  (MetaCubeX/mihomo, tag v1.19.34). При смене версии обновите SHA256_*.
# =============================================================================

ARG MIHOMO_VERSION=v1.19.34

# Стадия 1: geodata (geoip.dat, geoip.metadb, geosite.dat) из официального образа.
FROM metacubex/mihomo:${MIHOMO_VERSION} AS geodata

# Стадия 2: минимальный рантайм с проверенным бинарником из официального релиза.
FROM alpine:3.22

ARG MIHOMO_VERSION=v1.19.34
ARG TARGETARCH
ARG SHA256_AMD64=223fab877e5795ce780ba39902e5f0b1113c1256ae244a7160f1165e017e9ccc
ARG SHA256_ARM64=daaf78a6240a282cdfd75bcbf98fe321f6bd52765cc29e79f344191198f0b50f

RUN apk add --no-cache ca-certificates tzdata iptables wget

RUN set -eux; \
    target="${TARGETARCH:-}"; \
    if [ -z "$target" ]; then \
      case "$(uname -m)" in \
        x86_64)  target="amd64" ;; \
        aarch64|arm64) target="arm64" ;; \
        *) echo "Unsupported host arch: $(uname -m)" >&2; exit 1 ;; \
      esac; \
    fi; \
    case "$target" in \
      amd64) arch="amd64"; sha="${SHA256_AMD64}" ;; \
      arm64) arch="arm64"; sha="${SHA256_ARM64}" ;; \
      *) echo "Unsupported TARGETARCH: $target" >&2; exit 1 ;; \
    esac; \
    file="mihomo-linux-${arch}-${MIHOMO_VERSION}.gz"; \
    url="https://github.com/MetaCubeX/mihomo/releases/download/${MIHOMO_VERSION}/${file}"; \
    wget -O "/tmp/${file}" "${url}"; \
    echo "${sha}  /tmp/${file}" | sha256sum -c -; \
    gzip -dc "/tmp/${file}" > /mihomo; \
    chmod +x /mihomo; \
    rm -f "/tmp/${file}"; \
    /mihomo -v

COPY --from=geodata /root/.config/mihomo/geoip.dat /root/.config/mihomo/geoip.dat
COPY --from=geodata /root/.config/mihomo/geoip.metadb /root/.config/mihomo/geoip.metadb
COPY --from=geodata /root/.config/mihomo/geosite.dat /root/.config/mihomo/geosite.dat

VOLUME ["/root/.config/mihomo/"]

ENTRYPOINT ["/mihomo"]
