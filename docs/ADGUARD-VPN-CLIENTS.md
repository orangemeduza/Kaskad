# AdGuard Home + VPN-клиенты (Kaskad)

## Как это работает

При включённом AdGuard Home (`AGH_ENABLED=1`) DNS-запросы клиентов AmneziaWG перехватываются **sing-box** в S-UI. Резолв:

| Категория | DNS-сервер в sing-box |
|-----------|------------------------|
| Google / Gemini (A) | `fakeip-google` |
| Домены `.ru`, `geosite-ru` | **AdGuard** (вариант Б, `AGH_RU_DNS=adguard`) |
| Остальное | **AdGuard** (`dns.final`) |

HTTP/HTTPS-трафик на `.ru` по-прежнему уходит в **WARP** (`warp-out`); меняется только DNS (реклама на `.ru` режется, CDN может быть не «российским»).

## Телефон (Android / iOS)

1. Отключите **Частный DNS** / **Private DNS** (`dns.adguard-dns.com`, «Автоматически» с DoH) — иначе запросы обойдут VPN-туннель.
2. В профиле AmneziaWG оставьте DNS по умолчанию (или `10.x` из `.conf`); резолв пойдёт через S-UI.
3. Подключите VPN и проверьте: в панели AdGuard Home (SSH-туннель на порт `AGH_WEB_PORT`, по умолчанию `3080`) должны появляться запросы.
4. Тест блокировки: откройте сайт с рекламой — в AGH Query Log домены из фильтров должны быть «Blocked».

Опционально: жёсткий режим без DoH на устройстве — в `/etc/kaskad/routing.env` задайте `SUI_BLOCK_DOH_DOT=1` и выполните `kaskad routing install --reset-rules`.

## DoH без VPN (опционально)

В `routing.env`:

- `AGH_WEB_MODE=caddy`
- `AGH_WEB_DOMAIN=dns.example.com`
- `AGH_DOH_ENABLED=1`

После `kaskad vpn install` (или пересборки Caddy) DoH будет по `https://dns.example.com/dns-query`. Ограничьте доступ по ClientID в AdGuard Home.

## CLI

```bash
kaskad routing install              # мастер спросит про AdGuard
kaskad routing install --adguard    # без вопросов, .ru DNS -> adguard
kaskad routing install --reset-rules # перезаписать sing-box DNS-политику
```

Проверка маршрутизации: `kaskad routing test`.

## Встроенные user rules (Kaskad)

При `kaskad adguard install` / `adguard apply` / `adguard restart` в конфиг AdGuard (шаблон или merge в существующий том) добавляется правило:

- блок `*._dns-sd._udp.*.in-addr.arpa` — шум Apple Bonjour / DNS-SD с VPN-клиентов (на домашний AirPlay не влияет).

Обновление после `kaskad update`: `kaskad adguard restart`.