# VPN для Keenetic — Meridian-style

Аналог Meridian VPN, переписанный с нуля для роутеров Keenetic с Entware.  
Не использует VK/DION транспорт — работает напрямую по TCP (`mode=raw`).

## Архитектура

```
[LAN клиенты]
      │  iptables mangle (mark)
      ▼
[Keenetic роутер]  ──TCP:56000──▶  [VPN Gateway]  ──TUN+NAT──▶  [Интернет]
      │                                   │
      │  /state/policy-request.json       │
      ▼                                   ▼
[vpn-core]  (TUN vpntun0)         [wdttraw0 TUN]
      │
      │  panel :18443
      ▼
[vpn-panel]  (веб-интерфейс управления режимами)
```

### Компоненты

| Файл | Назначение |
|------|-----------|
| `keenetic/install.sh` | Установщик для Keenetic/Entware (аналог `meridian.sh`) |
| `keenetic/entrypoint.sh` | Entrypoint контейнера (аналог оригинального `entrypoint.sh`) |
| `server/cmd/api/` | Go API сервер: `/v1/health`, `/v1/key`, `/v1/relay-links` |
| `server/cmd/gateway/` | Go VPN шлюз: принимает TCP, форвардит через TUN + NAT |
| `server/cmd/vpn-core/` | Go VPN клиент: подключается к шлюзу, поднимает TUN на роутере |
| `server/internal/db/` | SQLite БД ключей и сессий |
| `server/internal/tunnel/` | TUN-интерфейс (Linux `/dev/net/tun`) |
| `server/internal/gateway/` | Логика шлюза (пул IP, форвардинг пакетов) |

## Сборка

```bash
cd keenetic/server

# API сервер (amd64 Linux)
go build -o vpn-api ./cmd/api

# Шлюз (amd64 Linux, нужен root + TUN)
go build -o vpn-gateway ./cmd/gateway

# Клиент для Keenetic (кросс-компиляция)
# MIPS (Keenetic Start, Lite, 4G)
GOOS=linux GOARCH=mips go build -o vpn-core-mips ./cmd/vpn-core

# ARM (Keenetic Ultra, Giga, Hero)
GOOS=linux GOARCH=arm GOARM=7 go build -o vpn-core-arm ./cmd/vpn-core

# ARM64 (Keenetic Peak)
GOOS=linux GOARCH=arm64 go build -o vpn-core-arm64 ./cmd/vpn-core

# Docker
docker build --target api     -t vpn-api .
docker build --target gateway -t vpn-gateway .
```

## Серверная установка

### 1. API сервер

```bash
# Создать директорию для БД
mkdir -p /var/lib/vpn-api

# Запустить API сервер
./vpn-api \
  -listen :8443 \
  -db /var/lib/vpn-api/keys.db \
  -peer YOUR_GATEWAY_IP:56000 \
  -relay YOUR_RELAY_IP:56004 \
  -admin-key YOUR_SECRET_ADMIN_KEY

# Создать ключ для клиента
curl -s -X POST http://localhost:8443/admin/keys \
  -H "X-Admin-Key: YOUR_SECRET_ADMIN_KEY" \
  -H "Content-Type: application/json" \
  -d '{"expires_in":"8760h"}'
```

### 2. VPN шлюз

```bash
# Запустить шлюз (требует root и TUN)
./vpn-gateway \
  -listen :56000 \
  -tun wdttraw0 \
  -tun-addr 10.100.0.1/16 \
  -pool 10.100.1.0/24 \
  -nat-iface eth0
```

## Установка на Keenetic

```bash
# Установить Entware (если не установлен)
# https://help.keenetic.com/hc/ru/articles/360021214380

# Запустить установщик
wget -O /tmp/install.sh https://your-server/install.sh
sh /tmp/install.sh install
# Введите ключ активации при запросе
```

## Режимы маршрутизации

После установки управляется через `policy-request.json` или веб-панель:

| Режим | Описание |
|-------|---------|
| `off` | VPN выключен, весь трафик идёт напрямую |
| `black` | Только указанные IP/домены идут через VPN (режим "списка") |
| `white` | Весь трафик через VPN кроме исключений |

```bash
# Включить black-режим с конкретными IP
cat > /opt/etc/vpn-state/policy-request.json << 'EOF'
{
  "schema": 1,
  "request_id": "$(head -c 32 /dev/urandom | hexdump -ve '%02x' | head -c 64)",
  "mode": "black",
  "prefixes": ["1.2.3.0/24", "5.6.7.8/32"],
  "domains": ["example.com"],
  "wildcards": []
}
EOF
```

## Структура /state/

```
/state/
├── key                     — сессионный токен (chmod 600)
├── device-id.txt           — persistent device ID
├── peer                    — адрес шлюза
├── vpn.conf                — конфигурация (source при старте)
├── supervisor.sh           — скрипт управления vpn-core
├── policy-watcher.sh       — обработчик policy-request.json
├── policy-request.json     — запросы от панели (читает watcher)
├── policy-host-status.json — ответ watchera панели
├── relay-links.json        — данные сессии от API
└── ui-identity/
    ├── panel.crt           — TLS сертификат панели
    └── panel.key           — TLS ключ панели
```

## Отличия от Meridian

| Meridian | Эта реализация |
|----------|---------------|
| RouterOS `.rsc` скрипты | POSIX shell + crond |
| VK/DION WebRTC транспорт | TCP `mode=raw` |
| ARM64 OCI контейнер | Native Entware + опционально Docker |
| RouterOS firewall API | iptables + ip rule напрямую |
| `meridian-panel` (бинарь) | Нужно реализовать (`vpn-panel`) |

## TODO

- [ ] `vpn-panel` — веб-панель управления (Go, встроенный HTTP)
- [ ] `vpn-panel-edge` — TLS reverse proxy для панели  
- [ ] Верификатор ключа при установке (`meridian-installer` аналог)
- [ ] Поддержка доменов через dnsmasq ipset (для `mode=black` с доменами)
- [ ] IPv6 поддержка в шлюзе
- [ ] Механизм обновления бинарей (`VERSION_CLIENT` + `SHA256SUMS`)
