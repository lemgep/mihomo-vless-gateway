# Простой VLESS-шлюз

Разворачивает Linux-VM как шлюз: вы вставляете `vless://` ссылку, а шлюз
отправляет в VLESS весь трафик, который пришлёт основной роутер.

Что здесь **не** используется:

* fake-IP и DNS-сервер на шлюзе;
* rule-providers, geosite/geoip и списки доменов;
* прозрачное проксирование по SNI;
* открытые наружу порты.

Клиенты резолвят DNS через роутер как обычно, шлюз получает готовые IP-пакеты
и туннелирует их. Решение «что проксировать» принимает роутер.

```
клиент ──► роутер ──► 192.168.1.10 ──► mihomo0 (TUN) ──► VLESS ──► VPS
   DNS ──► роутер (без изменений)          весь трафик
```

## Требования

* Ubuntu/Debian, root;
* Docker Engine + Compose v2 (можно поставить через `--install-docker`);
* TUN в ядре (`/dev/net/tun`);
* статический IP или DHCP-резервация для VM;
* исходящий доступ к VLESS-серверу.

## Быстрый старт

```bash
git clone git@github.com:lemgep/mihomo-vless-gateway.git
cd mihomo-vless-gateway
sudo ./setup.sh
```

Скрипт попросит вставить ссылку скрытым вводом, определит интерфейс и шлюз по
default route, сгенерирует конфиг, запустит контейнер, применит правила и
проверит туннель. В конце он напечатает готовые команды для MikroTik.

Если Docker ещё не установлен:

```bash
sudo ./setup.sh --install-docker
```

Полезные флаги: `--iface eth0`, `--mtu 1400`, `--no-test`, `--force`.

## Управление

```bash
sudo ./gateway.sh status        # контейнер, TUN, ip rule, table 100
sudo ./gateway.sh test          # 204 через VLESS + внешний IP
sudo ./gateway.sh test --transit# ещё и проверка транзита из netns
sudo ./gateway.sh logs -f
sudo ./gateway.sh reconfigure   # заменить VLESS-ссылку
sudo ./gateway.sh routeros      # команды для MikroTik
sudo ./gateway.sh restart
sudo ./gateway.sh update        # обновить образ
sudo ./gateway.sh uninstall [--purge]
```

## Настройка роутера

`sudo ./gateway.sh routeros` печатает три варианта с подставленными адресами.
Выберите один.

### A. Клиенты получают шлюз по DHCP (быстро, без hairpin)

```routeros
/ip dhcp-server network set [find address="192.168.1.0/24"] gateway=192.168.1.10
```

Клиент отправляет трафик сразу на VM, роутер только коммутирует. DNS остаётся
на роутере. Это самый быстрый режим.

### B. Роутер отправляет в шлюз весь трафик LAN

```routeros
/routing table add name=vless fib
/ip firewall mangle
add chain=prerouting src-address=192.168.1.10 action=accept comment="mihomo-gw: gateway itself"
add chain=prerouting src-address=192.168.1.0/24 dst-address=192.168.1.0/24 action=accept comment="mihomo-gw: lan"
add chain=prerouting src-address=192.168.1.0/24 action=mark-routing new-routing-mark=vless comment="mihomo-gw: to vless"
/ip route add dst-address=0.0.0.0/0 gateway=192.168.1.10 routing-table=vless comment="mihomo-gw"
```

Строка `src-address=192.168.1.10 action=accept` обязательна: без неё трафик
самой VM вернётся в неё же.

В этом режиме пакет идёт `клиент → роутер → VM`, то есть через L3-форвардинг
роутера. На слабом роутере это медленнее, чем режим A.

### C. Только выбранные клиенты

```routeros
/ip firewall address-list add list=via-vless address=192.168.1.100 comment="PC1"
/routing table add name=vless fib
/ip firewall mangle add chain=prerouting src-address-list=via-vless action=mark-routing new-routing-mark=vless comment="mihomo-gw"
/ip route add dst-address=0.0.0.0/0 gateway=192.168.1.10 routing-table=vless comment="mihomo-gw"
```

### Откат

```routeros
/ip firewall mangle remove [find comment~"mihomo-gw"]
/ip route remove [find comment="mihomo-gw"]
/routing table remove [find name="vless"]
```

Для других роутеров принцип тот же: policy routing трафика в `192.168.1.10`.

## Как устроено

* `data/config.yaml` — единственный прокси и правило `MATCH,VLESS`;
  `dns.enable: false`, без fake-IP.
* `net/routing.sh` создаёт таблицу nft `inet mihomo_gw`: помечает `fwmark 0x1`
  форвардящийся трафик из LAN, исключая локальную подсеть, upstream-шлюз и
  IP VLESS-сервера.
* `ip rule` отправляет помеченные пакеты в таблицу `100`, где
  `default dev mihomo0`.
* `systemd/mihomo-routing.service` — watchdog: переприменяет правила, если
  контейнер пересоздал TUN.
* `setup.sh` пишет `/etc/sysctl.d/99-mihomo-gateway.conf`
  (`ip_forward=1`, `rp_filter=2`).

Файлы:

```
gateway.yaml          настройки + VLESS-ссылка (600)
generated/config.yaml сгенерированный конфиг Mihomo (600)
data/config.yaml      копия для контейнера (600)
data/controller.secret
.env                  версия образа/порты для compose
```

## Проверка

```bash
sudo ./gateway.sh test
ip route show table 100
nft list table inet mihomo_gw
docker compose ps
```

На клиенте после настройки роутера:

```bash
curl -s https://api.ipify.org    # должен показать IP VPS
```

## Ограничения

* Потолок скорости — канал VM и CPU: трафик проходит через один vCPU и
  шифрование VLESS.
* В режиме B добавляется L3-хоп через роутер (hairpin).
* Разделения по доменам внутри шлюза нет: что роутер прислал, то и уходит в
  VLESS. Выбор делает роутер по src/dst.
* UDP идёт через VLESS, если сервер это разрешает; QUIC может вести себя
  хуже TCP.

## Диагностика

**TUN не появился**

```bash
ls -l /dev/net/tun
sudo ./gateway.sh logs
```

**`test` возвращает не 204**

```bash
sudo ./gateway.sh logs -f          # смотрите ошибки VLESS/REALITY
sudo ./gateway.sh reconfigure      # проверьте ссылку
```

**Транзит не работает, а `test` проходит**

```bash
sudo ./gateway.sh test --transit
sudo ./gateway.sh status
```

Если Docker ставит `FORWARD DROP`, `routing.sh` добавляет ACCEPT-правила для
`eth0 ↔ mihomo0`; проверьте `iptables -S FORWARD | grep mihomo-gateway`.

**Медленно / рвутся большие загрузки**

Уменьшите MTU: поправьте `tun.mtu` в `gateway.yaml` (например, 1360–1400) и
выполните `sudo ./gateway.sh restart`.

## Обновление и удаление

```bash
git pull
sudo ./gateway.sh update          # docker compose pull + перезапуск
sudo ./gateway.sh uninstall       # остановить, конфиг сохранить
sudo ./gateway.sh uninstall --purge
```

## Безопасность

`vless://` содержит UUID и ключи. Ссылка хранится в `gateway.yaml` с правами
`600`, вводится скрытым вводом и не попадает в shell history. Не коммитьте
`gateway.yaml`, `generated/`, `data/`, `.env`. Подробнее — `SECURITY.md`.

## Старая версия

Версия с fake-IP, DNS-сервером и rule-providers сохранена тегом:

```bash
git checkout v1-legacy
```

Переход с v1 на v2:

```bash
git checkout main && git pull
sudo ./setup.sh --force      # уберёт watchdog/nft-таблицу v1 и пересоздаст контейнер
```

`--force` нужен, потому что в старой установке уже есть `data/config.yaml`,
но нет `gateway.yaml`.
