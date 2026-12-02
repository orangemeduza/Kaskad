# Kaskad — Платформа для VPN (AmneziaWG UI), Каскадных мостов, Маршрутизации S-UI + WARP, Telegram-бота и Миграции

Модульная платформа для **Ubuntu / Debian**, объединяющая в одном репозитории и единой CLI/TUI-команде `kaskad`:

1. **Каскадный мост (`kaskad bridge`)** — переадресация трафика на промежуточном VPS: `iptables` DNAT (IPv4 → IPv4, одинаковые или разные порты) и `socat` systemd-релеи (IPv4 → IPv6) + включение **Google BBR**.
2. **VPN-узел (`kaskad vpn`)** — автоматическое развёртывание и перенастройка `myceliummesh/amneziawg-ui` в Docker с кастомными UDP-портами, автоматическим SHA-256 хешированием пароля и тремя режимами публикации веб-панели:
   - `public` — открытый кастомный TCP-порт `0.0.0.0:<PORT>`;
   - `local` — закрытый порт `127.0.0.1:<PORT>` (для SSH-туннеля или своего Nginx);
   - `caddy` — автоматический HTTPS (Let's Encrypt) по домену через контейнер `caddy:2-alpine`;
   - опциональное ядерное ускорение **`kaskad vpn install-kernel`** (`amneziawg-dkms` + `kernel.panic=10` + автопроверка виртуализации и совместимости конфига с автооткатом), переводящее шифрование внутри Docker-контейнера с userspace `amneziawg-go` напрямую в ядро Linux для кратного снижения нагрузки на CPU.
3. **Маршрутизация трафика клиентов (`kaskad routing`)** — селективная маршрутизация выходного трафика VPN-клиентов на конечном сервере через веб-панель **S-UI (`alireza7/s-ui` на базе `sing-box`)** и нативный **Cloudflare WARP**:
   - два профиля WARP: **`warp-out`** (основной, в т.ч. Google/РФ) и отдельный **`warp-google`** (`/etc/kaskad/warp-google.env`) для **Gemini** с резолвом `ipv6_only`;
   - предзаполненные правила (`lib/sui_routing_policy.py`, применяются при `routing install` / `provision-sui --reset-rules`): **Gemini/AI Google** → `warp-google`; остальной **Google/YouTube** → `warp-out`; **РФ** (домены, `geosite-ru`, `geoip-ru`, `extra-warp.json` без Google-CIDR) → `warp-out`; **final** → `direct` (IP VPS); для Google — FakeIP DNS и блок **QUIC** (UDP/443), DoH/DoT по умолчанию **не** режутся (жёсткий режим: `SUI_BLOCK_DOH_DOT=1` в `routing.env`);
   - опционально **AdGuard Home** (`lib/adguard.sh`, `AGH_ENABLED=1`): фильтрующий DNS в Docker (`172.28.200.30`); sing-box шлёт `dns.final` и **DNS для `.ru` / geosite-ru** в AdGuard (**вариант Б**), трафик `.ru` в интернет — по-прежнему WARP; см. [docs/ADGUARD-VPN-CLIENTS.md](docs/ADGUARD-VPN-CLIENTS.md);
   - опционально: внешний прокси **`proxy-ai`** только для OpenAI/Claude/Perplexity и др. (не для Gemini) — `kaskad routing set-proxy <URI>`;
   - удобное визуальное управление выходами и правилами в веб-интерфейсе **S-UI** (`local` / `public` / `caddy`), мгновенное включение/отключение без обрыва VPN-сессий.
4. **Telegram-бот управления (`kaskad bot`)** — встроенный бот (`services/tg-bot`) в общей Docker-сети с панелью (без проблем с hairpin NAT и сертификатами), с автопоиском `SERVER_ID`, выдачей QR / `.conf` / ссылок `vpn://`, подменой `CLIENT_ENDPOINT` (включая кастомный порт `IP:PORT` моста), мониторингом онлайна и отправкой зашифрованных **AES-256 `.zip` бэкапов** в Telegram.
5. **Бэкап, Восстановление и SSH-миграция (`kaskad migrate`)** — перенос живого сервера (VPN + S-UI + Telegram-бот) на новый VPS по SSH (по паролю или ключу) за один запуск, а также восстановление узла напрямую из `.zip`-бэкапа.
6. **Фаервол UFW с защитой Docker (`kaskad ufw`)** — работает как на **каскадном мосту** (с `iptables` DNAT и `socat`), так и на **конечном сервере с Docker**: внедряет фильтрацию цепочки `DOCKER-USER` в `/etc/ufw/after.rules` и `/etc/ufw/after6.rules`, закрывая опубликованные порты контейнеров от обхода UFW, автоматически определяет активные порты SSH и синхронизирует правила с модулями VPN, S-UI, Caddy и Bridge.
7. **fail2ban (`kaskad fail2ban`)** — установка и jail **sshd** с `banaction = ufw`, автоподхват портов SSH из Kaskad, настройки в `/etc/kaskad/fail2ban.env`, drop-in `/etc/fail2ban/jail.d/99-kaskad.local`.

Все этапы **идемпотентны**: любой модуль можно запускать отдельно, перезапускать повторно для смены портов, паролей, доменов или прокси без потери данных клиентов. Все настройки хранятся в `/etc/kaskad/` (`chmod 600`).

---

## Быстрая установка на VPS

Под `root` на Ubuntu / Debian:

```bash
curl -fsSL https://raw.githubusercontent.com/orangemeduza/kascad/main/install.sh -o install.sh && bash install.sh
```

Либо из локального клона репозитория:

```bash
chmod +x install.sh && ./install.sh
```

После установки в системе глобально доступна команда:

```bash
kaskad
```

---

## Типовые сценарии развёртывания

### Сценарий А: Зарубежный VPS (VPN + Telegram-бот + Маршрутизация S-UI / WARP)

1. Установите `kaskad` и выберите в меню пункт **5) Под ключ: развернуть VPN + Telegram-бота пошагово** (либо поэтапно пункты **2** и **3**).
2. На этапе VPN укажите желаемый UDP-порт (по умолчанию `54844`), режим веб-панели (`public` / `local` / `caddy`) и пароль администратора (или нажмите Enter для автогенерации).
3. Откройте веб-панель и создайте сервер внутри AmneziaWG UI на выбранном UDP-порту.
4. На этапе Telegram-бота укажите токен от `@BotFather`. Скрипт сам подключится к локальной панели внутри Docker-сети, подставит логин/пароль и автоматически найдёт `SERVER_ID`.
5. Если перед этим сервером стоит промежуточный мост (RU VPS), укажите его адрес в `CLIENT_ENDPOINT` (например `185.10.20.30` или `185.10.20.30:55555`, если на мосту используется другой входной порт).
6. Напишите боту `/start` в Telegram — если список админов был пуст, бот пришлёт ваш числовой ID. Привяжите его одной командой:
   ```bash
   kaskad bot allow 123456789
   ```
7. **(Опционально) Включите умную маршрутизацию клиентов через S-UI + WARP**: выберите пункт **7) Маршрутизация трафика S-UI + WARP** (или выполните `kaskad routing install`). Мастер автоматически зарегистрирует профиль Cloudflare WARP, предложит вставить ссылку внешнего прокси для нейросетей и преднастроит веб-панель S-UI, где вы сможете визуально редактировать любые правила и выходы.

### Сценарий Б: Промежуточный VPS (Каскадный мост)

На промежуточном сервере достаточно запустить `kaskad` → **1) Каскадный мост** (или выполнить одну команду без установки Docker):

```bash
# Проброс UDP 54844 -> зарубежный сервер 45.10.20.30:54844
kaskad bridge add udp 54844 45.10.20.30 54844

# Или с кастомным входным портом (вход 51820 -> выход 45.10.20.30:54844)
kaskad bridge add udp 51820 45.10.20.30 54844

# Или IPv4 -> IPv6 через systemd socat relay
kaskad bridge add-ipv6 udp 54844 2a01:dead:beef::1 54844
```

При повторном выполнении `kaskad bridge add` на том же входящем порту (например, после переезда зарубежного VPN на новый IP) старое правило автоматически заменяется новым.

---

## Переезд на новый сервер и работа с бэкапами

### Вариант 1: Прямая SSH-миграция со старого сервера (`kaskad migrate`)

На текущем VPN-сервере запустите:

```bash
kaskad migrate
```

Мастер запросит IP, порт и пароль (или SSH-ключ) нового VPS, позволит сразу поменять порты/пароль/режим панели при желании, перенесёт `/opt/kaskad`, развернёт Docker, скопирует том `/etc/amnezia` и базу правил `S-UI` (`s-ui.db`), аккуратно остановит старый контейнер бота (чтобы не возник конфликт Telegram polling) и запустит обновлённый стек на новом сервере.

### Вариант 2: Восстановление из AES-256 `.zip` бэкапа

Telegram-бот по команде `/backup` (а также `kaskad vpn backup`) создаёт зашифрованный архив `amnezia-backup-YYYY-MM-DDTHH-MM.zip`.

Чтобы поднять новый сервер из этого файла:
1. Установите `kaskad` на чистый VPS и загрузите `.zip` файл (например в `/root/backup.zip`).
2. Выполните:
   ```bash
   kaskad vpn restore /root/backup.zip
   ```
   Скрипт запросит `BACKUP_PASSWORD`, инициализирует VPN-стек (и при наличии в архиве — стек маршрутизации S-UI + WARP), распакует конфигурации и запустит панель со всеми клиентами.

---

## Справочник CLI-команд

```bash
kaskad                                         # Главное интерактивное меню с дашбордом статусов
kaskad status                                  # Полная сводка: IP, BBR, UFW, Мост, VPN, S-UI/WARP, Бот
kaskad bbr                                     # Активировать IPv4/IPv6 Forwarding + Google BBR
kaskad update                                  # Обновить код в /opt/kaskad из Git без потери настроек

# Мост (Bridge)
kaskad bridge                                  # Меню каскадного моста
kaskad bridge list                             # Показать правила iptables DNAT и socat relay
kaskad bridge add <udp|tcp> <in> <ip4> [out]   # Создать/заменить правило iptables DNAT
kaskad bridge add-ipv6 <udp|tcp> <in> <ip6> [out] # Создать/заменить systemd socat relay (IPv4->IPv6)
kaskad bridge del <udp|tcp> <in_port>          # Удалить переадресацию на указанном порту
kaskad bridge flush [--yes]                    # Очистить все правила iptables

# VPN-сервер (AmneziaWG UI)
kaskad vpn                                     # Меню управления VPN
kaskad vpn install                             # Интерактивный мастер установки / перенастройки
kaskad vpn configure --udp-ports 54844,51820 --web-mode caddy --domain panel.example.com --user admin --password MyPassword
kaskad vpn install-kernel [--yes]              # Установить DKMS-модуль ядра amneziawg + kernel.panic=10
kaskad vpn kernel-status                       # Проверить статус DKMS-модуля и режим (kernel / userspace)
kaskad vpn remove-kernel [--yes]               # Отключить DKMS-модуль и вернуться на amneziawg-go
kaskad vpn status                              # Адрес панели, логин/пароль, порты и статус контейнера
kaskad vpn restart | stop | logs [N]           # Управление контейнером VPN
kaskad vpn backup [-o /root] [-p pass]         # Локальный AES-256 .zip бэкап (включая базу S-UI)
kaskad vpn restore <archive.zip> [-p pass]     # Восстановление из .zip / .tar.gz бэкапа

# Маршрутизация трафика клиентов (S-UI / sing-box + Cloudflare WARP)
kaskad routing                                 # Интерактивное меню маршрутизации
kaskad routing install                         # Мастер установки S-UI + автогенерации WARP + правил
kaskad routing install --web-mode local --web-port 2095 --ai-proxy "vless://..."
kaskad routing enable | disable                # Включить / отключить заворот клиентов без разрыва VPN
kaskad routing set-proxy <URI|off>             # Задать / сменить прокси для нейросетей (proxy-ai)
kaskad routing warp-regen [--license <KEY>]    # Перевыпустить профиль WARP или привязать ключ WARP+
kaskad routing test                            # Проверить выходные каналы (direct / warp-out / proxy-ai)
kaskad routing test-gemini                     # Регион Gemini/YouTube через путь клиента (table 200 → S-UI)
kaskad routing status | restart | stop | logs [N]
kaskad adguard install                         # AdGuard Home + DNS в sing-box (.ru через AGH)
kaskad adguard disable | status | restart | logs [N]

# Telegram-бот
kaskad bot                                     # Меню управления ботом
kaskad bot install                             # Интерактивный мастер настройки и сборки бота
kaskad bot allow <TELEGRAM_USER_ID>            # Добавить ID администратора и применить
kaskad bot endpoint <HOST_OR_HOST:PORT>        # Обновить CLIENT_ENDPOINT (например IP моста)
kaskad bot sync-server                         # Заново выбрать SERVER_ID из API панели
kaskad bot status | restart | rebuild | stop | logs [N]

# Фаервол UFW (+ защита Docker и моста)
kaskad ufw                                     # Интерактивное меню UFW
kaskad ufw enable [--ssh-port 22] [--yes]      # Включить UFW + защиту DOCKER-USER и синхронизировать порты
kaskad ufw sync                                # Пересинхронизировать правила с модулями Мост / VPN / S-UI / Caddy
kaskad ufw status                              # Статус UFW, защиты Docker и нумерованный список правил
kaskad ufw allow 8443/tcp                      # Открыть кастомный порт (и на хосте, и в Docker -p 8443:8443)
kaskad ufw allow 8080/tcp --docker 80          # Открыть порт контейнера с ремаппингом (-p 8080:80)
kaskad ufw del 8443/tcp                        # Закрыть кастомный порт
kaskad ufw disable [--yes]                     # Отключить UFW и снять перехват DOCKER-USER

# fail2ban (брутфорс SSH)
kaskad fail2ban                                # Интерактивное меню fail2ban
kaskad fail2ban install [--yes]                # apt install + jail sshd + UFW ban
kaskad fail2ban sync | status | unban          # Синхронизация портов SSH / статус / разбанить все
kaskad fail2ban disable [--yes]                # Удалить jail Kaskad

# Миграция
kaskad migrate                                 # Интерактивный перенос VPN (+ S-UI и Бота) на новый VPS по SSH
```

---

## Структура проекта

```text
kaskad/
├── install.sh                         # Bootstrap-установщик в /opt/kaskad + симлинк /usr/local/bin/kaskad
├── bin/
│   └── kaskad                         # Главный CLI-диспетчер и интерактивное меню
├── lib/
│   ├── common.sh                      # Работа с /etc/kaskad/*.env, пароли, SHA-256, Docker-пулы и сети
│   ├── sys.sh                         # BBR, sysctl forwarding, системные проверки
│   ├── ufw.sh                         # Управление UFW, защита DOCKER-USER, авто-SSH и синхронизация портов
│   ├── fail2ban.sh                    # fail2ban sshd + banaction ufw
│   ├── bridge.sh                      # Модуль каскадного моста (iptables DNAT + socat IPv6)
│   ├── vpn.sh                         # Модуль AmneziaWG UI + режимы public / local / Caddy HTTPS
│   ├── adguard.sh                     # AdGuard Home (фильтрующий DNS для S-UI)
│   ├── routing.sh                     # Модуль маршрутизации клиентов через S-UI (sing-box) и WARP
│   ├── routing_provision.py           # WARP / WARP+, warp-google, provision S-UI API
│   ├── sui_routing_policy.py          # Маршруты sing-box (Gemini, Google, RU, DNS, QUIC)
│   ├── gemini_region_check.py         # Smoke: регион Gemini / YouTube через table 200 (как VPN-клиент)
│   ├── bot.sh                         # Модуль Telegram-бота + автоопределение SERVER_ID
│   └── migrate.sh                     # Локальные AES-256 бэкапы, restore из .zip и SSH-миграция
├── templates/
│   ├── fail2ban/
│   │   └── kaskad.local.tpl
│   ├── vpn/
│   │   ├── docker-compose.yml.tpl
│   │   └── Caddyfile.tpl
│   ├── adguard/
│   │   ├── docker-compose.yml.tpl
│   │   └── AdGuardHome.yaml.tpl       # Преднастройка фильтров (без мастера :53)
│   ├── routing/
│   │   ├── docker-compose.yml.tpl
│   │   └── extra-warp.json            # IP-CIDR для РФ/WARP (без Google-префиксов)
│   └── bot/
│       └── docker-compose.yml.tpl
└── services/
    └── tg-bot/                        # Исходный код Telegram-бота (Python 3.12 / aiogram / pyzipper)
        ├── Dockerfile
        ├── requirements.txt
        ├── .env.example
        └── bot/
```
