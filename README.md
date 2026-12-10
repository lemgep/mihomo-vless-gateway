# Простой VLESS-шлюз

Одна VM — один туннель. Вы вставляете `vless://` ссылку, и весь трафик,
который пришлёт основной роутер, уходит в VLESS.

Без fake-IP, DNS-сервера, rule-providers, geosite/geoip и списков доменов.
Клиенты резолвят DNS через роутер как обычно — шлюз получает готовые IP-пакеты
и туннелирует их.

```
клиент ──► роутер ──► 192.168.1.10 ──► mihomo0 (TUN) ──► VLESS ──► VPS
   DNS ──► роутер (без изменений)          весь трафик
```

## Требования

* Ubuntu/Debian, root;
* Docker Engine + Compose v2;
* `/dev/net/tun` в ядре;
* статический IP (или DHCP-резервация) для VM.

## Установка

```bash
git clone git@github.com:lemgep/mihomo-vless-gateway.git
cd mihomo-vless-gateway
sudo ./setup.sh
```

Скрипт спросит ссылку скрытым вводом, определит интерфейс и шлюз по default
route, сгенерирует конфиг, запустит контейнер, применит правила, проверит
туннель и напечатает команды для MikroTik.

```bash
sudo ./setup.sh --install-docker   # если Docker ещё не установлен
```

Флаги: `--iface eth0`, `--mtu 1400`, `--no-test`, `--force` (заменить
установку v1).

## Управление

```bash
sudo ./gateway.sh status         # контейнер, TUN, ip rule, table 100
sudo ./gateway.sh test           # 204 через VLESS + внешний IP
sudo ./gateway.sh test --transit # плюс проверка транзита из netns
sudo ./gateway.sh reconfigure    # заменить VLESS-ссылку
sudo ./gateway.sh routeros       # команды для MikroTik
sudo ./gateway.sh logs -f
sudo ./gateway.sh restart
sudo ./gateway.sh update         # обновить образ
sudo ./gateway.sh uninstall [--purge]
```

## Настройка роутера

`sudo ./gateway.sh routeros` печатает три варианта с вашими адресами.
Выберите один; DNS оставьте на роутере.

**A. Клиенты получают шлюз по DHCP** — быстро, без hairpin:

```routeros
/ip dhcp-server network set [find address="192.168.1.0/24"] gateway=192.168.1.10
```

**B. Весь трафик LAN через шлюз:**

```routeros
/routing table add name=vless fib
/ip firewall mangle
add chain=prerouting src-address=192.168.1.10 action=accept comment="mihomo-gw"
add chain=prerouting src-address=192.168.1.0/24 dst-address=192.168.1.0/24 action=accept comment="mihomo-gw"
add chain=prerouting src-address=192.168.1.0/24 action=mark-routing new-routing-mark=vless comment="mihomo-gw"
/ip route add dst-address=0.0.0.0/0 gateway=192.168.1.10 routing-table=vless comment="mihomo-gw"
```

Строка `src-address=192.168.1.10 action=accept` обязательна, иначе трафик
самой VM вернётся в неё же.

**C. Только выбранные клиенты** — адрес-лист `via-vless` (команды печатает
`gateway.sh routeros`).

Откат:

```routeros
/ip firewall mangle remove [find comment~"mihomo-gw"]
/ip route remove [find comment="mihomo-gw"]
/routing table remove [find name="vless"]
```

## Как устроено

* в конфиге Mihomo один прокси и одно правило `MATCH,VLESS`,
  `dns.enable: false`;
* `net/routing.sh` создаёт nft-таблицу `inet mihomo_gw`: форвардящийся трафик
  из LAN получает `fwmark 0x1`, исключая локальную сеть, upstream и IP
  VLESS-сервера;
* `ip rule` отправляет помеченные пакеты в table `100`, где
  `default dev mihomo0`;
* `systemd/mihomo-routing.service` переприменяет правила, если контейнер
  пересоздал TUN;
* `setup.sh` включает `ip_forward=1` и `rp_filter=2` через sysctl.

Секреты и генерируемые файлы: `gateway.yaml` (ссылка), `generated/`, `data/`,
`.env` — права `600`, в git не коммитятся.

## Диагностика

```bash
ls -l /dev/net/tun          # нет TUN → проверьте устройство и логи
sudo ./gateway.sh logs -f   # ошибки VLESS/REALITY
sudo ./gateway.sh test --transit
```

* `test` не возвращает 204 → проверьте ссылку через `gateway.sh reconfigure`.
* Транзит не работает, а `test` проходит → `gateway.sh status`, правила nft;
  при `FORWARD DROP` от Docker `routing.sh` добавляет ACCEPT для
  `eth0 ↔ mihomo0`.
* Рвутся большие загрузки → уменьшите `tun.mtu` в `gateway.yaml` (1360–1400)
  и выполните `gateway.sh restart`.

## Обновление и удаление

```bash
git pull
sudo ./gateway.sh update
sudo ./gateway.sh uninstall          # конфиг сохранить
sudo ./gateway.sh uninstall --purge  # удалить и gateway.yaml
```

## Безопасность

`vless://` содержит UUID и ключи. Ссылка хранится в `gateway.yaml` с правами
`600` и вводится скрытым вводом. Не публикуйте `gateway.yaml`, `generated/`,
`data/`, `.env` и логи. Подробнее — [`SECURITY.md`](SECURITY.md).

## Старая версия

Версия с fake-IP, DNS и rule-providers — тег `v1-legacy`:

```bash
git checkout v1-legacy
```

Переход с v1: `sudo ./setup.sh --force` (уберёт unit и nft-таблицу v1).
`--force` нужен, потому что в старой установке есть `data/config.yaml`,
но нет `gateway.yaml`.
