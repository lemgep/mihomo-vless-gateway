# Portable Mihomo Gateway

Переносимый шлюз на Ubuntu/Debian: **Mihomo в Docker** + **VLESS REALITY** +
**TUN-транзит для LAN-клиентов** + **failover VLESS → DIRECT**.

Проект рассчитан на перенос на другой сервер: достаточно изменить один файл
`settings.yaml` и выполнить `sudo ./scripts/deploy.sh`.

```
LAN-клиенты ──► Ubuntu (192.168.1.10) ────► TUN mihomo0 ──► Mihomo
                        │                                   ├─ VLESS REALITY ──► VPS
                        │                                   └─ DIRECT ──► MikroTik ──► Internet
                        └─ DNS :53 (fake-IP), DHCP выдаёт MikroTik
```

Адреса на схеме — пример. Реальные значения задаются в `settings.yaml`
(см. раздел 17 про другую подсеть).

---

## Содержание

1. [Что это и как устроено](#1-что-это-и-как-устроено)
2. [Требования](#2-требования)
3. [Состав проекта](#3-состав-проекта)
4. [Быстрый старт](#4-быстрый-старт)
5. [settings.yaml — полный справочник](#5-settingsyaml--полный-справочник)
6. [Схема сети и путь трафика](#6-схема-сети-и-путь-трафика)
7. [Правила маршрутизации и rule-providers](#7-правила-маршрутизации-и-rule-providers)
8. [DNS, fake-IP и защита от утечек](#8-dns-fake-ip-и-защита-от-утечек)
9. [Failover VLESS → DIRECT](#9-failover-vless--direct)
10. [Настройка MikroTik (DHCP)](#10-настройка-mikrotik-dhcp)
11. [Firewall, NAT и маршрутизация на хосте](#11-firewall-nat-и-маршрутизация-на-хосте)
12. [Безопасность](#12-безопасность)
13. [Скрипты и эксплуатация](#13-скрипты-и-эксплуатация)
14. [Обновления и версии](#14-обновления-и-версии)
15. [Миграция существующего Mihomo](#15-миграция-существующего-mihomo)
16. [Диагностика и устранение неполадок](#16-диагностика-и-устранение-неполадок)
17. [Развёртывание в другой подсети](#17-развёртывание-в-другой-подсети)
18. [Перенос на другой сервер](#18-перенос-на-другой-сервер)
19. [Ограничения и важные предупреждения](#19-ограничения-и-важные-предупреждения)
20. [Backup, rollback, stop, uninstall](#20-backup-rollback-stop-uninstall)
21. [Проверка проекта (selftest) и честный статус тестов](#21-проверка-проекта-selftest-и-честный-статус-тестов)

---

## 1. Что это и как устроено

Шлюз выполняет три функции:

1. **DNS-сервер** для LAN: Mihomo слушает `192.168.1.10:53`, работает в
   режиме `fake-ip`, локальные имена резолвятся отдельно (`+.lan`, `+.local`,
   `+.home.arpa`).
2. **Прозрачный прокси**: трафик LAN-клиентов попадает в TUN `mihomo0`,
   Mihomo применяет правила и отправляет соединения либо в VLESS-туннель,
   либо напрямую (`DIRECT`).
3. **Отказоустойчивость**: если VLESS недоступен, группа `PROXY-FAILOVER`
   переключается на `DIRECT`; когда VLESS восстанавливается — возвращается
   обратно. Проверка идёт реальным HTTPS-запросом через прокси.

Весь рантайм Mihomo — в Docker Compose с `network_mode: host` и
`cap_add: NET_ADMIN` (без `privileged: true`).

Ключевые решения:

* версия Mihomo зафиксирована (`v1.19.34`), образ `metacubex/mihomo`;
* маршрутизация TUN управляется этим проектом, а не `auto-route` — так
  исключается заворачивание трафика самого хоста и служебных интерфейсов;
* правила firewall — отдельная nft-таблица `inet mihomo_gw`, которую можно
  удалить целиком, не затронув чужие правила;
* секреты хранятся только в `settings.yaml` (600) и `data/controller.secret`
  (600), не попадают в git и архив.

## 2. Требования

| Параметр | Требование |
|---|---|
| ОС | Ubuntu 22.04+/Debian 12+ (проверялось на Ubuntu 26.04) |
| Ядро | с `CONFIG_TUN`, `nf_tables`, `ip_route`, policy routing |
| Архитектура | `amd64` или `arm64` (официальный образ multi-arch) |
| Права | root/sudo |
| ПО | Docker Engine 24+, Docker Compose v2, `python3` + PyYAML, `nftables`, `iptables-nft`, `iproute2`, `curl`, `dig` (для диагностики) |
| Сеть | статический/зарезервированный IP шлюза в LAN; `/dev/net/tun` |

`install.sh` проверяет всё перечисленное, умеет доустановить Docker
(`--install-docker`), включает IPv4 forwarding и не меняет IP-адрес сервера,
default gateway и правила SSH.

## 3. Состав проекта

```
mihomo-gateway/
├── settings.yaml                  # ЕДИНСТВЕННЫЙ файл для правки (секреты, 600)
├── settings.example.yaml          # пример для другого сервера (заглушки)
├── compose.yaml                   # Docker Compose (host network, NET_ADMIN)
├── Dockerfile                     # опциональная сборка из официального релиза
├── .gitignore                     # исключает секреты/данные
├── .gitattributes                 # LF для скриптов/конфигов
├── SECURITY.md                    # политика безопасности и отчёты об уязвимостях
├── config/templates/
│   └── openai-domains.yaml        # проверяемый базовый список доменов OpenAI
├── generated/                     # config.yaml, .env, gateway.json (600)
├── data/                          # рантайм Mihomo: config, secret, rules, geo
│   └── rules/                     # скачанные rule-providers (MRS)
├── logs/                          # каталог для выгрузки логов/диагностики
├── backups/                       # backup-архивы и legacy-копии (700)
├── systemd/
│   └── mihomo-gateway-net.service.in
└── scripts/
    ├── lib.sh                     # общие функции
    ├── gwcommon.py                # валидация + генерация конфигурации
    ├── generate_config.py         # CLI генератора
    ├── settings_env.py            # экспорт настроек для bash
    ├── install.sh                 # bootstrap хоста (идемпотентный)
    ├── deploy.sh                  # установка/запуск
    ├── stop.sh                    # остановка
    ├── update.sh                  # обновление версии
    ├── update-rules.sh            # обновление rule-providers
    ├── doctor.sh                  # диагностика (+ реальный тест транзита)
    ├── check-vless.sh             # проверка подключения к VLESS-серверу
    ├── backup.sh                  # резервное копирование
    ├── rollback.sh                # откат из backup
    ├── migrate.sh                 # миграция старого Mihomo
    ├── uninstall.sh               # удаление компонентов
    └── selftest.sh                # автономные проверки проекта
```

## 4. Быстрый старт

### 4.0. Получить проект

```bash
git clone git@github.com:lemgep/mihomo-vless-gateway.git mihomo-gateway
cd mihomo-gateway
```

Репозиторий приватный, поэтому используется SSH. Если SSH недоступен,
клонируйте по HTTPS с personal access token или скачайте архив
(Code → Download ZIP) и распакуйте его.

### 4.1. Заполнить settings.yaml

```bash
cp settings.example.yaml settings.yaml   # если файла ещё нет
chmod 600 settings.yaml
nano settings.yaml
```

Минимум, что нужно изменить:

```yaml
network:
  lan_interface: "auto"        # или явно eth0/enp1s0
  lan_address: "192.168.1.10"
  lan_cidr: "192.168.1.0/24"
  upstream_gateway: "192.168.1.1"
  lan_dns: "192.168.1.10"   # обязан совпадать с lan_address

vless:
  server: "203.0.113.10"       # <-- IP/домен вашего VLESS-сервера
  port: 3094
  uuid: "..."                  # из вашей ссылки vless://
  servername: "..."
  public_key: "..."
  short_id: "..."
  client_fingerprint: "firefox"  # chrome или firefox (оба поддерживают ML-KEM)
  support_x25519mlkem768: true   # Xray 26.9.8+ требует ML-KEM
```

> **Важно:** пока `vless.server` содержит `REPLACE_WITH_VLESS_SERVER_IP`,
> `deploy.sh` откажется запускаться без флага `--allow-placeholder`.
> Флаг нужен только для инфраструктурного теста: реального проксирования не
> будет, весь трафик уйдёт в `DIRECT` через failover.

### 4.2. Проверить настройки

```bash
python3 scripts/generate_config.py --dry-run
```

Ошибки печатаются человекочитаемо и не приводят к запуску.

### 4.3. Установить и запустить

```bash
sudo ./scripts/install.sh             # проверки хоста, sysctl, systemd
sudo ./scripts/deploy.sh              # генерация, проверка, запуск
sudo ./scripts/doctor.sh --transit    # диагностика + тест LAN-клиента
```

Если Docker ещё не установлен:

```bash
sudo ./scripts/install.sh --install-docker
# или сразу:
sudo ./scripts/deploy.sh --install-docker
```

### 4.4. Переключить клиентов

На MikroTik в DHCP выдать `gateway = 192.168.1.10` и
`dns-server = 192.168.1.10` (см. раздел 10). Сначала проверьте на одном
клиенте, затем — на остальных.

## 5. settings.yaml — полный справочник

Все поля валидируются. Неизвестные значения в перечислениях, некорректные
IP/CIDR, пустые резолверы и т.п. останавливают запуск.

### general

| Поле | Описание |
|---|---|
| `gateway_name` | имя контейнера/compose-проекта |
| `timezone` | IANA-таймзона (например `Europe/Moscow`) |
| `mihomo_version` | зафиксированная версия, тег образа (`v1.19.34`) |
| `mihomo_image` | официальный образ (`metacubex/mihomo`) |
| `project_dir` | пусто = автоопределение |
| `log_level` | `silent/error/warning/info/debug` |
| `restart_policy` | `unless-stopped/always/on-failure/no` |

### network

| Поле | Описание |
|---|---|
| `lan_interface` | `auto` (поиск по `lan_address`) или имя интерфейса |
| `lan_address` | IP этого сервера в LAN (не меняется проектом) |
| `lan_cidr` | подсеть LAN |
| `upstream_gateway` | MikroTik; **не меняется** |
| `lan_dns` | DNS для клиентов; должен совпадать с `lan_address` |
| `ipv4_forwarding` | включить `net.ipv4.ip_forward` |
| `ipv6.enabled` | поддержка IPv6 в Mihomo (по умолчанию `false`) |
| `ipv6.block_forwarded` | блокировать транзитный IPv6 (опционально) |
| `excluded_routes` | CIDR, всегда идущие `DIRECT` (приватные сети, multicast) |
| `tun.device` | имя TUN (`mihomo0`) |
| `tun.stack` | `mixed/gvisor/system/mips` |
| `tun.mtu` | MTU TUN |
| `tun.auto_route` | **должно быть `false`** — маршрутами управляет проект |
| `tun.auto_redirect` | **должно быть `false`** — во избежание конфликтов |
| `tun.auto_detect_interface` | автоопределение внешнего интерфейса Mihomo |
| `firewall.mode` | `nftables` (рекомендуется) или `iptables` |
| `firewall.manage_forward_rules` | добавлять ACCEPT в Docker FORWARD |
| `firewall.dns_hijack` | принудительно возвращать DNS клиентов в Mihomo |
| `firewall.dns_hijack_exclude` | адреса, чей DNS не перехватывать |

### dns

| Поле | Описание |
|---|---|
| `enable` | включить DNS Mihomo |
| `listen` | пусто = `<lan_address>:53` |
| `enhanced_mode` | `fake-ip` (рекомендуется) или `redir-host` |
| `fake_ip_range` | диапазон fake-IP; из него выводится адрес TUN |
| `fake_ip_filter` | домены/шаблоны, которым не выдавать fake-IP |
| `default_nameserver` | bootstrap-резолверы (только IP) |
| `nameserver` | основные резолверы (DoH/DoT/UDP) |
| `direct_nameserver` | резолверы для `DIRECT`-соединений |
| `proxy_server_nameserver` | резолверы для домена VLESS-сервера |
| `local_dns` | локальный DNS для локальных имён (пусто = выкл.) |
| `local_domains` | зоны локальных имён |
| `use_hosts` | учитывать `/etc/hosts` |

### vless

| Поле | Описание |
|---|---|
| `name` | имя прокси в Mihomo |
| `server` | IP/домен VLESS-сервера |
| `port` | порт |
| `uuid` | UUID пользователя |
| `network` | `tcp/ws/grpc` |
| `udp` | поддержка UDP |
| `tls` | TLS (для REALITY — `true`) |
| `servername` | SNI |
| `public_key` | REALITY public key |
| `short_id` | REALITY short id |
| `flow` | `xtls-rprx-vision` или пусто |
| `client_fingerprint` | `chrome/firefox/safari/...`; для Xray 26.9.8+ нужен профиль с поддержкой ML-KEM (`chrome`, `firefox`) |
| `support_x25519mlkem768` | `true` для Xray 26.9.8+ (гибридный ключ REALITY), `false` только для старых серверов |
| `skip_cert_verify` | не отключайте без причины |
| `ws_path`, `ws_host` | для `network: ws` |
| `grpc_service_name` | для `network: grpc` |

### routing

| Поле | Описание |
|---|---|
| `openai_domains` | добавляются к базовому списку OpenAI |
| `proxy_domains` | принудительно через VLESS |
| `direct_domains` | принудительно напрямую |
| `direct_geoip` | GEOIP-коды, всегда `DIRECT` (например `RU`) |
| `failover.enabled` | включить группу `PROXY-FAILOVER` |
| `failover.health_check_url` | HTTPS-URL проверки |
| `failover.interval` | период проверки, сек |
| `failover.timeout_ms` | таймаут проверки |
| `failover.max_failed_times` | сколько ошибок до переключения |
| `failover.expected_status` | ожидаемый HTTP-код |
| `failover.lazy` | ленивая проверка |
| `rule_providers.<name>` | `enabled/behavior/format/url/interval/purpose` |

### docker

| Поле | Описание |
|---|---|
| `controller.host` | только `127.0.0.1/::1/localhost` |
| `controller.port` | порт API (loopback) |
| `controller.secret` | `auto` = сгенерировать в `data/controller.secret` |
| `mixed_port` | локальный mixed-прокси для диагностики |
| `allow_lan` | не публиковать mixed-прокси в LAN |
| `bind_address` | loopback |
| `healthcheck.*` | интервал/таймаут/повторы/start_period |
| `log_rotation.*` | ротация Docker logs (`max-size`, `max-file`) |

### backup

| Поле | Описание |
|---|---|
| `keep` | сколько backup-архивов хранить |
| `dir` | каталог backup (по умолчанию `./backups`) |

## 6. Схема сети и путь трафика

```
Клиент 192.168.1.50
   │  gateway/DNS = 192.168.1.10
   ▼
Ubuntu eth0 192.168.1.10
   │  nft prerouting: saddr 192.168.1.0/24 → meta mark 0x1
   │  ip rule: fwmark 0x1 → table 100
   ▼
table 100: default dev mihomo0
   ▼
Mihomo (контейнер, host network)
   ├─ DNS :53 → fake-IP 198.19.x.x
   ├─ правило DIRECT → выход через eth0 → MikroTik
   └─ правило PROXY-FAILOVER → VLESS REALITY → VPS
```

Почему `auto-route: false`:

* Mihomo не трогает таблицу маршрутизации хоста;
* трафик самого хоста (apt, SSH, Docker) не заворачивается в туннель;
* маршрутами управляет `scripts/net-setup.sh`, их легко удалить;
* исключены localhost, LAN, gateway, MikroTik, адрес VLESS-сервера.

TUN-адрес выводится Mihomo из `fake_ip_range`: для `198.19.0.1/16` это
`198.19.0.1/30`. Это нормальное поведение, адрес вручную не задаётся.

## 7. Правила маршрутизации и rule-providers

Порядок правил (сверху вниз):

1. **Локальное и служебное → DIRECT**
   `IP-CIDR` из `excluded_routes`, локальные зоны (`+.lan`, `+.local`,
   `+.home.arpa`), пользовательские `direct_domains`.
2. **OpenAI / ChatGPT → VLESS**
   базовый список `config/templates/openai-domains.yaml` + `openai_domains`.
3. **Заблокированное в РФ (РКН) → VLESS**
   MRS rule-provider `rkn`.
4. **Зарубежные геоблокировки → VLESS**
   MRS rule-provider `geoblock`.
5. **GEOIP, RU → DIRECT**
6. **MATCH, DIRECT** — всё остальное напрямую.

`REJECT` в этих правилах не используется.

Группы: `VLESS`, `PROXY-FAILOVER` и `DIRECT-GROUP` (содержит встроенный
`DIRECT`). Имя `DIRECT` зарезервировано Mihomo и не может использоваться для
пользовательской группы — попытка создать группу `DIRECT` вызывает цикл
маршрутизации.

Базовый список OpenAI включает: `chatgpt.com`, `chat.openai.com`,
`openai.com`, `api.openai.com`, `platform.openai.com`, `auth.openai.com`,
`cdn.openai.com`, `images.openai.com`, `oaistatic.com`, `oaiusercontent.com`,
`oaistatsig.com`, `openaiapi-site.azureedge.net`, `openaicom.imgix.net`,
`workos.com`, `workoscdn.com`, `challenges.cloudflare.com`, `statsig.com`,
`statsigapi.net`, `featuregates.org`, `sora.com`.

> Официальная страница OpenAI «Network requests» на момент подготовки
> отдавала 404, поэтому список собран из доменов, указанных в задаче, и
> публично документированных конечных точек. Он расширяется через
> `routing.openai_domains` без правки шаблона.

### Rule-providers

Используются MRS-списки (компактный бинарный формат Mihomo):

| Имя | Назначение | Источник |
|---|---|---|
| `rkn` | заблокировано в РФ | `Noktomezo/RussiaFancyLists`, `blacklist-mihomo/domains/full-sld.mrs` |
| `geoblock` | зарубежные геоблокировки | `Noktomezo/RussiaFancyLists`, `geoblock-mihomo/full.mrs` |

Почему именно эти источники: официальный пример
`jutsu-dev/ru-route-lists` (`examples/mihomo.yaml`) ссылается на те же самые
MRS-файлы RussiaFancyLists, поэтому они выбраны как курируемые. Наборы
`legiz-ru/mihomo-rule-sets` также рассматривались, но их `ru-bundle`
включает allowlist «доступно из РФ» и привёл бы к лишнему проксированию
российских сайтов, поэтому в базовую конфигурацию не включён.

* Mihomo сам обновляет их по `interval` (86400 сек) и хранит в `data/rules/`.
* `scripts/update-rules.sh` обновляет вручную: скачивает во временный файл,
  проверяет MRS-сигнатуру (`28 b5 2f fd`) и размер, затем атомарно заменяет.
* При ошибке скачивания/проверки **сохраняется последняя рабочая версия**.
* После замены скрипт просит Mihomo перечитать провайдер через API; если API
  недоступен, файл подхватится по интервалу.

## 8. DNS, fake-IP и защита от утечек

* Mihomo слушает DNS на `lan_address:53` (в этой конфигурации
  `192.168.1.10:53`).
* `fake-ip` выдаёт клиентам адреса из `198.19.0.0/16`; Mihomo сопоставляет
  их с доменами и применяет правил маршрутизации.
* `fake_ip_filter` исключает локальные зоны, captive-portal-проверки и домен
  VLESS-сервера (если он задан доменом, а не IP) — чтобы не получить петлю.
* `tun.dns-hijack: ["any:53", "tcp://any:53"]` + nft `redirect to :53`
  заставляют клиентов использовать DNS шлюза, даже если они прописали
  `8.8.8.8` вручную. Исключения — `dns_hijack_exclude`.
* `direct_nameserver` — публичный DoH: MikroTik `192.168.1.1` не отвечает
  на DNS-запросы (connection refused), поэтому использовать его как
  локальный резолвер нельзя.
* Для локальных имён можно указать `local_dns` (например, DNS MikroTik или
  AD) и `local_domains`; эти зоны не попадут в fake-IP и будут резолвиться
  указанным сервером.
* Если на хосте работает `systemd-resolved`, он не должен слушать
  `192.168.1.10:53`; `install.sh` предупреждает о конфликте.

Проверка:

```bash
dig +short @192.168.1.10 example.com
dig +short @192.168.1.10 api.openai.com   # должен вернуть 198.19.x.x
```

## 9. Failover VLESS → DIRECT

Группа `PROXY-FAILOVER`:

```yaml
type: fallback
proxies: [VLESS, DIRECT]
url: https://www.gstatic.com/generate_204
interval: 180
timeout: 5000
max-failed-times: 3
expected-status: 204
```

* Проверка — реальный HTTPS-запрос через прокси (не просто открытие TCP-порта).
* После `max_failed_times` подряд группа переключается на `DIRECT`.
* Когда VLESS снова отвечает `204`, трафик возвращается в туннель.
* `lazy: false` — проверять всегда, даже без активного трафика.

Проверка статуса:

```bash
sudo ./scripts/doctor.sh
# или через API (secret не печатается):
curl -H "Authorization: Bearer $(cat data/controller.secret)" \
  http://127.0.0.1:9090/proxies/PROXY-FAILOVER
```

## 10. Настройка MikroTik (DHCP)

Проект **не изменяет MikroTik автоматически**. Нужно вручную переключить
DHCP так, чтобы клиенты использовали Ubuntu-шлюз:

```
IP → DHCP Server → Networks → <ваша LAN-сеть>:
    Gateway:     192.168.1.10
    DNS Servers: 192.168.1.10
```

Через CLI (RouterOS):

```routeros
/ip dhcp-server network set [find address=192.168.1.0/24] \
    gateway=192.168.1.10 dns-server=192.168.1.10
```

Рекомендации:

* сначала переключите **одного** клиента (или отдельный DHCP-пул), проверьте
  интернет, DNS и ChatGPT;
* убедитесь, что сам MikroTik не раздаёт `192.168.1.1` как DNS;
* если нужен локальный DNS (AD), укажите его в `dns.local_dns`;
* на клиентах выполните `ipconfig /renew` (Windows) или переподключите сеть.

Откат: верните в DHCP прежние `gateway`/`dns-server` (по умолчанию
`192.168.1.1`) и переподключите клиентов.

## 11. Firewall, NAT и маршрутизация на хосте

Проект добавляет только именованные, легко удаляемые правила.

### nftables

Отдельная таблица `inet mihomo_gw`:

* `prerouting_mangle` (hook prerouting, priority mangle):
  трафик `iifname <LAN_IFACE>, saddr <LAN_CIDR>` получает `meta mark 0x1`.
  Исключены: LAN↔LAN, LAN↔gateway, LAN↔шлюз, loopback/link-local/multicast/
  broadcast, DNS (53), адрес VLESS-сервера.
* `prerouting_dnat` (hook prerouting, priority dstnat): DNS hijack —
  `udp/tcp dport 53 redirect to :53` для клиентов (кроме
  `dns_hijack_exclude`).
* Опционально `forward_ipv6`: блокировка транзитного IPv6.

### Policy routing

```
ip rule add fwmark 0x1 table 100 priority 1000
ip route replace default dev mihomo0 table 100
```

Таблица `100` — только этого проекта. Удаление:

```bash
sudo ./scripts/net-setup.sh remove
```

### Docker и FORWARD

Docker ставит `FORWARD policy DROP`. Для транзита добавляются два правила с
комментарием `mihomo-gateway`:

```
iptables -I FORWARD 1 -i <LAN_IFACE> -o mihomo0 -m comment --comment mihomo-gateway -j ACCEPT
iptables -I FORWARD 1 -i mihomo0 -o <LAN_IFACE> -m comment --comment mihomo-gateway -j ACCEPT
```

Они не трогают чужие цепочки; удаляются по комментарию. Совместимость:
`nftables` + `iptables-nft` (Ubuntu по умолчанию). `iptables-legacy` не
рекомендуется.

### Устойчивость после перезагрузки

* sysctl: `/etc/sysctl.d/99-mihomo-gateway.conf` (IPv4 forwarding, loose
  rp_filter).
* systemd `mihomo-gateway-net.service` — watchdog: ждёт появления TUN и
  восстанавливает правила, если контейнер перезапустился или правила
  исчезли.
* Docker `restart: unless-stopped` — контейнер поднимается после ребута.

## 12. Безопасность

* Dashboard/API Mihomo слушает **только `127.0.0.1:9090`**; `install.sh` и
  `doctor.sh` проверяют, что порт не опубликован наружу.
* Controller secret генерируется автоматически (`secrets.token_hex(32)`) и
  хранится в `data/controller.secret` с правами `600`.
* `settings.yaml`, `.env`, `generated/`, `data/`, `logs/`, `backups/`
  исключены в `.gitignore` и не попадают в `mihomo-gateway-deploy.tar.gz`.
* Секреты не выводятся в логах скриптов и в отчётах.
* Политика безопасности и порядок приватного отчёта об уязвимости —
  в [SECURITY.md](SECURITY.md).
* `privileged: true` не используется; контейнеру нужен только `NET_ADMIN`.
* DNS клиентов перехватывается, чтобы исключить утечки через сторонние
  резолверы (кроме явных исключений).
* Доступ к API — через SSH-туннель:

```bash
ssh -L 9090:127.0.0.1:9090 user@192.168.1.10
# затем откройте http://127.0.0.1:9090/ui и введите secret из data/controller.secret
```

## 13. Скрипты и эксплуатация

| Скрипт | Назначение |
|---|---|
| `install.sh` | bootstrap хоста (Docker/TUN/sysctl/nft/systemd), идемпотентен |
| `deploy.sh` | генерация + проверка + запуск; `--allow-placeholder`, `--no-bootstrap`, `--no-pull`, `--stop-old`, `--install-docker` |
| `stop.sh` | остановка контейнера и снятие правил (`--keep-net`) |
| `update.sh` | обновление версии с backup и автооткатом |
| `update-rules.sh` | ручное обновление rule-providers с проверкой формата |
| `doctor.sh` | диагностика; `--transit` — реальный тест LAN-клиента; `--verbose` |
| `check-vless.sh` | проверка VLESS: TCP/TLS, API, delay-тест, сквозной туннель, сверка с share-ссылкой |
| `backup.sh` | backup в `backups/`; `--tag <имя>`; ротация |
| `rollback.sh` | откат `--last` или `--file <архив>`; `--no-deploy` |
| `migrate.sh` | аудит/`--apply` миграция старого Mihomo |
| `uninstall.sh` | удаление компонентов; `--purge`, `--remove-image` |
| `selftest.sh` | автономные проверки проекта без изменения сети |

Типовые операции:

```bash
sudo ./scripts/doctor.sh --transit        # полная проверка
sudo ./scripts/backup.sh --tag manual     # backup
sudo ./scripts/update-rules.sh            # обновить MRS
sudo ./scripts/update.sh                  # обновить Mihomo
sudo ./scripts/stop.sh                    # остановить
sudo ./scripts/deploy.sh --no-bootstrap --no-pull   # быстрый перезапуск
```

Логи:

```bash
docker logs --tail 200 mihomo-gateway
docker compose logs -f
```

Docker пишет stdout Mihomo в json-file с ротацией (`log_rotation`), поэтому
отдельный logrotate не нужен. Каталог `logs/` предназначен для выгрузки
диагностических срезов (например, `docker logs > logs/diag-$(date +%F).log`).

## 14. Обновления и версии

Версия зафиксирована в `general.mihomo_version` (не `latest`).

1. Прочитайте release notes Mihomo.
2. Измените `mihomo_version`.
3. Выполните `sudo ./scripts/update.sh`.

`update.sh`:

* создаёт backup (`pre-update`);
* генерирует конфиг и проверяет его `mihomo -t` **новым** образом;
* обновляет geodata (`geoip.dat`, `geoip.metadb`, `geosite.dat`) из образа;
* запускает контейнер, ждёт TUN и healthcheck;
* обновляет rule-providers (некритично);
* при любой ошибке откатывается к предыдущему состоянию и восстанавливает
  healthy-статус.

Откат вручную:

```bash
sudo ./scripts/rollback.sh --last
```

Dockerfile позволяет собрать собственный образ с проверкой SHA-256 бинарника
официального релиза:

```bash
docker build --build-arg MIHOMO_VERSION=v1.19.34 -t metacubex/mihomo:v1.19.34 .
```

Контрольные суммы для `v1.19.34`:

* amd64: `223fab877e5795ce780ba39902e5f0b1113c1256ae244a7160f1165e017e9ccc`
* arm64: `daaf78a6240a282cdfd75bcbf98fe321f6bd52765cc29e79f344191198f0b50f`

## 15. Миграция существующего Mihomo

```bash
sudo ./scripts/migrate.sh            # только аудит, ничего не меняет
sudo ./scripts/migrate.sh --apply    # backup + остановка старого + deploy
```

Что делает `--apply`:

1. Находит systemd-службы `mihomo/clash/clash-meta/mihomo-meta`, отдельные
   процессы и каталоги `/etc/mihomo`, `/etc/clash`, `/root/.config/mihomo`,
   `/opt/mihomo`.
2. Сохраняет unit-файлы, конфигурации и бинарник в `backups/legacy-<ts>/`
   вместе с `RESTORE.txt`.
3. Отключает и останавливает старые службы/процессы.
4. Запускает `deploy.sh --stop-old` — два экземпляра одновременно не
   работают.
5. Старые файлы **не удаляются**; восстановление описано в `RESTORE.txt`.

На этом сервере ранее был только бинарник `/usr/local/bin/mihomo` v1.19.22
без конфига и службы — он не используется контейнером и не удаляется.

## 16. Диагностика и устранение неполадок

### Проверка, подключился ли VLESS

```bash
sudo ./scripts/check-vless.sh
sudo ./scripts/check-vless.sh --link-file ~/vless.txt   # + сверка с share-ссылкой
```

Скрипт ничего не меняет и не печатает секреты. Он проверяет TCP/TLS до
сервера, состояние `VLESS` и `PROXY-FAILOVER` через API, делает
принудительный HTTPS-запрос через VLESS, поднимает временный контейнер
только с этим прокси и показывает внешний IP. С `--link-file` он сверяет
`server`, `port`, `uuid`, `sni`, `pbk`, `sid`, `flow`, `fp`, `type` и
`security` с `settings.yaml`. Расхождение `fp` считается предупреждением:
отпечаток — предпочтение, а не ключ (важно лишь, чтобы профиль поддерживал
ML-KEM).

Признаки успеха: `VLESS: alive=true`, `PROXY-FAILOVER: now=VLESS`,
`HTTPS через VLESS: N мс`, внешний IP отличается от прямого.

Если в разделе `[6]` видно `REALITY authentication failed` — сервер
доступен, но отверг клиента. Причины по порядку:

1. `public_key`, `short_id` или `servername` не совпадают с сервером —
   сверьте через `--link-file`;
2. сервер на Xray-core 26.9.8+ требует гибридный ключ `X25519MLKEM768`,
   а в `settings.yaml` стоит `support_x25519mlkem768: false` либо
   `client_fingerprint` не `chrome`. Включите `support_x25519mlkem768: true`
   (по умолчанию так и есть) и используйте `client_fingerprint: "chrome"`;
3. IP относится к другому серверу, чем ключи.

Это подтверждённая несовместимость: Mihomo не отправляет ML-KEM без
явного флага `reality-opts.support-x25519mlkem768`, а Xray 26.9.8+
отклоняет такое рукопожатие. Xray-клиент с теми же данными при этом
подключается.

Запускайте:

```bash
sudo ./scripts/doctor.sh --transit --verbose
```

Проверяются: Docker, TUN, nft, ip rule/table 100, ACCEPT в FORWARD,
controller API (без вывода секрета), DNS/fake-IP, выход через mixed-прокси,
OpenAI, rule-providers, реальный транзит от клиента в netns.

Частые проблемы:

| Симптом | Причина / решение |
|---|---|
| `TUN mihomo0 не появился` | образ не запустился, нет `/dev/net/tun`, ошибка в config.yaml → `docker logs` |
| Клиенты без интернета | не включён `ip_forward`, нет ACCEPT в FORWARD, не применены правила → `net-setup.sh status`, `doctor.sh` |
| DNS-утечка/не работает DNS | занят порт 53 (systemd-resolved), неверный `lan_dns`, конфликт `listen` |
| `api.openai.com` не через прокси | правило/список; проверьте `doctor.sh` и статус `PROXY-FAILOVER` |
| VLESS не работает, но интернет есть | ожидаемый failover на DIRECT; запустите `check-vless.sh`, проверьте `vless.server`, `public_key`, `short_id`, SNI и порт |
| Петля/потеря связи с VPS | адрес VLESS должен быть исключён из TUN-маршрута (проект делает это) |
| После ребута нет транзита | не включён `mihomo-gateway-net.service` / sysctl; `doctor.sh` |
| Порт 9090 занят | старый экземпляр Mihomo; `ss -lntp` |

Просмотр правил:

```bash
nft list table inet mihomo_gw
ip rule show
ip route show table 100
iptables -S FORWARD | grep mihomo-gateway
```

## 17. Развёртывание в другой подсети

Проект не привязан к `192.168.1.0/24`: все адреса — параметры в
`settings.yaml`. IP самому серверу проект **не назначает** — его нужно
задать средствами ОС (netplan/NetworkManager) до запуска.

### 17.1. Что обязательно изменить

| Параметр | Пример | Правило |
|---|---|---|
| `network.lan_interface` | `enp1s0` | `auto` ищет интерфейс по `lan_address`; при нескольких NIC/алиасах укажите имя явно (`ip -br addr`) |
| `network.lan_address` | `10.20.30.5` | статический IP этого сервера в новой подсети |
| `network.lan_cidr` | `10.20.30.0/24` | подсеть, клиенты которой пойдут через шлюз |
| `network.upstream_gateway` | `10.20.30.1` | реальный шлюз (обычно MikroTik), доступный напрямую |
| `network.lan_dns` | `10.20.30.5` | **обязан совпадать** с `lan_address` |
| `dns.fake_ip_range` | `198.19.0.1/16` | не должен пересекаться с `lan_cidr` |
| `routing.direct_geoip` | `RU` | GEOIP-коды, которые всегда идут напрямую |
| `vless.*` | — | сервер, порт, UUID, SNI, ключи, flow |

`vless.server` может быть IP или доменом. Домен резолвится через
`dns.proxy_server_nameserver` независимо от fake-IP.

### 17.2. Пример: переход на `10.20.30.0/24`

```yaml
network:
  lan_interface: "auto"        # или "enp1s0"
  lan_address: "10.20.30.5"
  lan_cidr: "10.20.30.0/24"
  upstream_gateway: "10.20.30.1"
  lan_dns: "10.20.30.5"

dns:
  fake_ip_range: "198.19.0.1/16"

routing:
  direct_geoip: ["RU"]

vless:
  server: "203.0.113.10"       # ваш VLESS-сервер
  port: 3094
  # uuid / servername / public_key / short_id / flow — из ссылки vless://
```

Полный рабочий пример со всеми полями — `settings.example.yaml` (там
намеренно другая подсеть и заглушки секретов).

Проверка без применения:

```bash
python3 scripts/generate_config.py --dry-run
```

### 17.3. Назначить IP серверу (пример netplan)

Ubuntu/Debian, `/etc/netplan/50-static.yaml`:

```yaml
network:
  version: 2
  ethernets:
    enp1s0:
      addresses: [10.20.30.5/24]
      routes:
        - to: default
          via: 10.20.30.1
      nameservers:
        addresses: [10.20.30.1]
```

```bash
sudo chmod 600 /etc/netplan/50-static.yaml
sudo netplan try      # применить с автооткатом
```

Если адрес выдаётся по DHCP, закрепите его резервированием на MikroTik, а в
`settings.yaml` укажите фактический адрес. Имя интерфейса узнайте через
`ip -br addr`.

### 17.4. Порядок запуска

```bash
sudo ./scripts/install.sh --install-docker
python3 scripts/generate_config.py --dry-run
sudo ./scripts/deploy.sh
sudo ./scripts/check-vless.sh
sudo ./scripts/doctor.sh --transit
```

`install.sh` не меняет IP и default gateway. `deploy.sh` генерирует конфиг,
проверяет его и запускает контейнер.

### 17.5. Частые ошибки при смене подсети

* `lan_dns != lan_address` — валидатор остановит запуск.
* `lan_address` не входит в `lan_cidr` — ошибка валидации.
* `upstream_gateway` из старой подсети — сервер не выпустит трафик.
* `lan_interface: auto` неоднозначен (несколько NIC) — задайте имя явно.
* `fake_ip_range` пересекается с LAN — выберите другой диапазон, например
  `198.18.0.1/16` (он тоже не должен пересекаться с LAN).
* В LAN остался старый DNS (обычно `.1`), а DHCP не переключён — клиенты
  пойдут мимо шлюза. См. раздел 10.
* Docker-сеть пересекается с новой LAN (актуально для `172.17.0.0/16`):
  проверьте `docker network ls` и `docker network inspect`.
* В LAN включён IPv6 — клиенты могут обойти IPv4-шлюз. Отключите IPv6 или
  включите `network.ipv6.block_forwarded`.

### 17.6. Несколько подсетей / VLAN

Один экземпляр обслуживает **один** `lan_cidr`. Для нескольких VLAN есть
два варианта:

* отдельный экземпляр на каждый L3-сегмент. Учтите, что имя TUN, таблица
  `100` и fwmark `0x1` в коде фиксированы — потребуется доработка, чтобы
  экземпляры не конфликтовали;
* один шлюз в сервисном VLAN, а маршрутизацией между VLAN занимается
  MikroTik (policy routing на его стороне).

Проект не настраивает MikroTik и не меняет маршруты между VLAN.

## 18. Перенос на другой сервер

1. Создайте архив **без секретов**:

```bash
cd ~
tar -czf mihomo-gateway-deploy.tar.gz \
  --exclude='mihomo-gateway/settings.yaml' \
  --exclude='mihomo-gateway/.env' \
  --exclude='mihomo-gateway/generated' \
  --exclude='mihomo-gateway/data' \
  --exclude='mihomo-gateway/logs' \
  --exclude='mihomo-gateway/backups' \
  --exclude='mihomo-gateway/.git' \
  --exclude='mihomo-gateway/__pycache__' \
  mihomo-gateway
```

или используйте `scripts/backup.sh` (он тоже исключает лишнее, но содержит
секреты — передавайте только по защищённому каналу).

2. На новом сервере:

```bash
tar -xzf mihomo-gateway-deploy.tar.gz
cd mihomo-gateway
cp settings.example.yaml settings.yaml
chmod 600 settings.yaml
nano settings.yaml      # новый LAN, интерфейс, gateway, VLESS
sudo ./scripts/install.sh --install-docker
sudo ./scripts/deploy.sh
sudo ./scripts/doctor.sh --transit
```

Чек-лист перед запуском:

- [ ] `lan_address` входит в `lan_cidr`, `lan_dns == lan_address`
- [ ] `upstream_gateway` — реальный шлюз нового сервера
- [ ] `lan_interface` определён (`ip -br addr`) или `auto` однозначен
- [ ] `vless.server` заполнен, UUID/ключи/SNI актуальны
- [ ] `fake_ip_range` не пересекается с LAN
- [ ] на новом сервере нет другого Mihomo/Clash на тех же портах
- [ ] MikroTik DHCP будет переключён отдельно

## 19. Ограничения и важные предупреждения

* **`network_mode: host`** — контейнер использует сетевой стек хоста.
  Секция `ports:` не действует; Mihomo слушает адреса хоста. Поэтому
  административные порты обязательно ограничены loopback.
* **TUN и `NET_ADMIN`** — без `/dev/net/tun` и capability контейнер не
  создаст интерфейс. `privileged: true` не требуется.
* **IPv6** — проект ориентирован на IPv4. Если MikroTik раздаёт IPv6,
  клиенты могут обходить шлюз. Отключите IPv6 в LAN или включите
  `network.ipv6.block_forwarded`. Полноценный IPv6-транзит не реализован.
* **Автоматическое изменение MikroTik не выполняется** — DHCP меняется
  вручную; сначала тестируйте на одном клиенте.
* **Правила маршрутизации — только для трафика из `lan_cidr` через
  `lan_interface`.** Трафик самого хоста остаётся прямым (это осознанно).
* **Rule-providers зависят от внешних источников.** При недоступности
  GitHub остаётся последняя рабочая версия; новые списки не применяются.
* **OpenAI-список расширяемый.** Официальная страница с перечнем сетей
  была недоступна; список основан на заданных доменах и документированных
  endpoints.
* **Failover — не балансировка.** Активен только первый доступный прокси,
  при недоступности VLESS трафик идёт напрямую (без шифрования).
* **Не запускайте два Mihomo одновременно.** `migrate.sh`/`deploy.sh`
  останавливают старые службы; проверяйте `ss -lntp`.
* **Изменение `lan_address`/`upstream_gateway` в settings.yaml не меняет
  сеть хоста** — это лишь параметры правил. Сначала настройте сеть
  средствами ОС, затем обновите settings и выполните deploy.

## 20. Backup, rollback, stop, uninstall

### Backup

```bash
sudo ./scripts/backup.sh --tag before-change
```

Содержимое: `settings.yaml`, `.env`, `generated/`, `data/config.yaml`,
`data/controller.secret`, `data/rules/`, `compose.yaml`, `Dockerfile`,
`README.md`, `config/`, `systemd/`, `MANIFEST.txt`. Права архива `600`,
ротация — `backup.keep`.

### Rollback

```bash
sudo ./scripts/rollback.sh --last
sudo ./scripts/rollback.sh --file backups/backup-20261208-120000-pre-update.tar.gz
sudo ./scripts/rollback.sh --last --no-deploy    # только файлы
```

Перед откатом создаётся `pre-rollback` backup. После восстановления конфиг
проверяется `mihomo -t`, контейнер запускается, правила применяются,
ожидается `healthy`.

### Stop

```bash
sudo ./scripts/stop.sh              # остановить и снять правила
sudo ./scripts/stop.sh --keep-net   # остановить, оставив правила (не рекомендуется)
```

### Uninstall

```bash
sudo ./scripts/uninstall.sh                    # компоненты, файлы сохраняются
sudo ./scripts/uninstall.sh --remove-image     # + удалить образ
sudo ./scripts/uninstall.sh --purge            # + generated/data/logs/.env/backups
```

`settings.yaml` не удаляется. Перед удалением переключите DHCP на MikroTik,
иначе клиенты останутся без шлюза/DNS.

## 21. Проверка проекта (selftest) и честный статус тестов

Автономная проверка (не меняет сеть):

```bash
sudo ./scripts/selftest.sh
```

Проверяет синтаксис, валидацию (включая негативные кейсы), структуру
`config.yaml` (TUN, fake-IP, группы, порядок правил, отсутствие REJECT,
failover), синтаксис nft (`nft -c`), `docker compose config`, наличие файлов
и `.gitignore`.

Реальный тест транзита:

```bash
sudo ./scripts/doctor.sh --transit
```

Создаёт временный netns-клиент на veth-паре. Так как второго физического
хоста в LAN нет, на время теста для тестового интерфейса поднимается
**зеркало** production-правил (`mark 0x1`, DNS DNAT на Mihomo, ACCEPT в
FORWARD). Это проверяет реальный путь пакета через TUN, fake-IP, DIRECT и
VLESS/failover; сами production-правила для `eth0` проверяются отдельно по
`nft list`. В конце теста netns, veth, временные nft/iptables-правила и
маршрут удаляются.

### Что проверено на этом сервере (2026-12-08 — 2026-12-09)

Развёртывание выполнено на Ubuntu 26.04.1 (x86_64), Mihomo v1.19.34.
VLESS-сервер: `203.0.113.10:3094`, Xray-core 26.11.x, SNI
`www.example.com`, REALITY + XTLS Vision. Реальные IP/SNI в этом разделе
заменены заглушками.

* **selftest**: 39 PASS, 1 SKIP, 0 FAIL (синтаксис, негативные кейсы
  валидации, структура правил, `nft -c`, `docker compose config`,
  `mihomo -t`). SKIP — проверка, для которой нужна заглушка `vless.server`.
* **doctor --transit**: 30 PASS, 0 WARN, 0 FAIL. Проверены TUN, nft,
  fwmark/table 100, FORWARD, controller (loopback), fake-IP DNS, DNS hijack,
  выход через mixed-прокси, OpenAI, rule-providers и транзит от
  изолированного клиента: `https://example.com` → 200,
  `api.openai.com` → 401 (маршрут работает, API-ключа нет).
* **check-vless.sh**: 0 FAIL. `VLESS.alive=true`, delay 59–73 мс,
  `PROXY-FAILOVER.now=VLESS`, внешний IP через туннель `203.0.113.10`
  (напрямую `198.51.100.20`). Все критичные поля share-ссылки совпадают;
  `fp` отличается (`firefox` вместо `chrome` из ссылки) — это WARN,
  REALITY при этом работает.
* **История отладки**: сначала в `settings.yaml` были другие `sni`,
  `short_id` и `client_fingerprint`, чем в ссылке — после сверки исправлены.
  Затем осталась несовместимость: Xray-core 26.9.8+ требует в REALITY
  гибридный ключ `X25519MLKEM768`, а Mihomo не отправляет его без
  `reality-opts.support-x25519mlkem768`. Эталонный клиент Xray с теми же
  данными подключался, что подтвердило исправность сервера и ссылки.
  Добавлен параметр `vless.support_x25519mlkem768` (по умолчанию `true`),
  используется `client_fingerprint: "firefox"` (проверены также `chrome`).
* **Failover**: временная блокировка `203.0.113.10:3094` отдельной
  nft-таблицей → `PROXY-FAILOVER.now=DIRECT`, `VLESS.alive=false`;
  после снятия блокировки и health-check → `VLESS.alive=true`,
  `now=VLESS`. Обе ветки переключения проверены на живом туннеле.
* **Перезапуск контейнера и Docker daemon**: контейнер автоматически
  поднимается (`restart: unless-stopped`), TUN восстанавливается, правила
  сохраняются; healthcheck `healthy`.
* **Watchdog**: после ручного удаления nft-таблицы, ip rule и маршрута
  table 100 правила восстановлены за один цикл; в журнале указана причина.
* **backup / rollback**: создан архив (600, без логов и backups), откат
  восстановил файлы, перезапустил контейнер и вернул `healthy`.
* **stop / deploy**: `stop.sh` удаляет контейнер, TUN и только свои правила;
  повторный `deploy.sh` возвращает рабочее состояние.
* **uninstall / deploy**: `uninstall.sh` удалил unit, sysctl, правила и
  контейнер, сохранив `settings.yaml` и данные; повторный deploy восстановил
  всё.
* **update.sh**: повторное применение той же версии прошло с backup,
  проверкой конфига, healthcheck и обновлением rule-providers.
* **update-rules.sh**: MRS скачаны, проверены по сигнатуре и перечитаны
  Mihomo через API (`rkn` 7.1M, `geoblock` 9.8K).
* **Dockerfile**: собран из официального релиза с проверкой SHA-256;
  бинарник v1.19.34 успешно проверил конфигурацию.
* **Переносимость**: `mihomo-gateway-deploy.tar.gz` (≈65 КБ) не содержит
  секретов/данных; после распаковки в `/tmp` пример `settings.example.yaml`
  сгенерировал конфиг, который принял `mihomo -t`.

### Что не проверено и почему

* **Полная перезагрузка хоста** агентом не выполнялась: это оборвало бы
  текущую сессию. Косвенно проверены все механизмы reboot-устойчивости:
  `systemctl is-enabled` для watchdog, `restart: unless-stopped`,
  `/etc/sysctl.d/99-mihomo-gateway.conf`, восстановление правил watchdog'ом
  после их удаления. Рекомендуется выполнить `sudo reboot` в окно
  обслуживания и затем `sudo ./scripts/doctor.sh --transit`.
* **Реальный физический LAN-клиент и MikroTik DHCP** — транзит проверен
  изолированным netns-клиентом с зеркалом production-правил; реальный
  коммутатор/клиент не переключался. DHCP на MikroTik проект не меняет.
* **Скорость и стабильность на длительном интервале** — измерен только
  delay 59–73 мс; длительных нагрузочных тестов не было.
* **Перенос на второй физический сервер** — проверена генерация конфига
  из `settings.example.yaml` в `/tmp`; полный `install.sh`/`deploy.sh` на
  другой машине не выполнялся.

---

**Лицензии/источники:** Mihomo — MetaCubeX (GPL-3.0); rule-providers —
Noktomezo/RussiaFancyLists (см. условия репозитория). Проект не изменяет
MikroTik и не хранит секреты в git.
