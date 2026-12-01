#!/bin/bash
# Модуль 3: Развёртывание и управление Telegram-ботом AmneziaWG

bot_is_installed() {
    [[ -f "${BOT_RUNTIME_DIR}/docker-compose.yml" && -f "$BOT_ENV_FILE" ]]
}

bot_is_running() {
    command -v docker &>/dev/null || return 1
    docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$KASKAD_BOT_CONTAINER"
}

# Возвращает URL панели, доступный с ХОСТА для проверки API (GET /api/servers)
_bot_resolve_host_panel_url() {
    local is_local="$1"
    local configured_url="$2"

    if [[ "$is_local" == "1" ]] && vpn_is_running; then
        local cip=""
        cip=$(docker inspect -f "{{with index .NetworkSettings.Networks \"${KASKAD_DOCKER_NET}\"}}{{.IPAddress}}{{end}}" "$KASKAD_AWG_CONTAINER" 2>/dev/null || true)
        if [[ -n "$cip" ]]; then
            printf 'http://%s:54845' "$cip"
            return 0
        fi
    fi
    printf '%s' "$configured_url"
}

# Запрашивает список серверов из панели: выводит строки формата "id|name|port"
bot_fetch_panel_servers() {
    local api_url="$1"
    local user="$2"
    local password="$3"
    local ssl_verify="$4"

    API_URL="$api_url" API_USER="$user" API_PASS="$password" API_VERIFY="$ssl_verify" py3_cmd - <<'PY'
import base64, json, os, ssl, sys, urllib.request

url = os.environ["API_URL"].rstrip("/") + "/api/servers"
user = os.environ["API_USER"]
pw = os.environ["API_PASS"]
verify = os.environ.get("API_VERIFY", "true").lower() in ("1", "true", "yes", "on")

token = base64.b64encode(f"{user}:{pw}".encode("utf-8")).decode("ascii")
req = urllib.request.Request(url, headers={"Authorization": f"Basic {token}", "Accept": "application/json"})

ctx = None
if url.startswith("https://") and not verify:
    ctx = ssl._create_unverified_context()

try:
    with urllib.request.urlopen(req, timeout=8, context=ctx) as resp:
        data = json.loads(resp.read().decode("utf-8"))
except Exception as exc:
    print(f"__ERR__|{exc}", file=sys.stderr)
    sys.exit(1)

items = data if isinstance(data, list) else (data.get("servers") if isinstance(data, dict) else [])
if not isinstance(items, list):
    items = []

for item in items:
    if isinstance(item, dict) and "id" in item:
        sid = str(item["id"]).replace("|", "")
        name = str(item.get("name") or sid).replace("|", " ")
        port = str(item.get("port") or item.get("listen_port") or "")
        print(f"{sid}|{name}|{port}")
PY
}

bot_select_server_id_interactive() {
    local __outvar="$1"
    local is_local="$2"
    local panel_url="$3"
    local panel_user="$4"
    local panel_pass="$5"
    local ssl_verify="$6"
    local current_id="${7:-}"

    while true; do
        local host_url raw_output
        host_url=$(_bot_resolve_host_panel_url "$is_local" "$panel_url")
        log_info "Запрашиваю список серверов из панели (${host_url})..."

        if raw_output=$(bot_fetch_panel_servers "$host_url" "$panel_user" "$panel_pass" "$ssl_verify" 2>/dev/null); then
            local servers=() line
            while IFS= read -r line; do
                [[ -n "$line" ]] && servers+=("$line")
            done <<< "$raw_output"

            if [[ ${#servers[@]} -eq 1 ]]; then
                local sid sname sport
                IFS='|' read -r sid sname sport <<< "${servers[0]}"
                log_ok "Найден сервер в панели: ${sname} (id=${sid}${sport:+, port=${sport}})"
                local chosen=""
                prompt_input chosen "SERVER_ID для бота" "$sid"
                printf -v "$__outvar" '%s' "$chosen"
                return 0
            elif [[ ${#servers[@]} -gt 1 ]]; then
                echo -e "${CYAN}Найдено несколько серверов в панели:${NC}"
                local i=1 entry sid sname sport
                for entry in "${servers[@]}"; do
                    IFS='|' read -r sid sname sport <<< "$entry"
                    echo -e "  ${YELLOW}[$i]${NC} ${sname} — id: ${GREEN}${sid}${NC}${sport:+ (UDP ${sport})}"
                    ((i++))
                done
                local pick=""
                prompt_input pick "Выберите номер сервера (1..${#servers[@]}) или введите SERVER_ID вручную" "1"
                if [[ "$pick" =~ ^[0-9]+$ ]] && (( pick >= 1 && pick <= ${#servers[@]} )); then
                    IFS='|' read -r sid _ _ <<< "${servers[$((pick-1))]}"
                    printf -v "$__outvar" '%s' "$sid"
                    return 0
                elif [[ -n "$pick" ]]; then
                    printf -v "$__outvar" '%s' "$pick"
                    return 0
                fi
            else
                log_warn "В панели AmneziaWG UI пока не создано ни одного сервера."
                if vpn_is_installed; then
                    echo -e "  Откройте панель: ${GREEN}$(vpn_panel_external_url)${NC}"
                    echo -e "  Создайте сервер в веб-интерфейсе и нажмите Enter для повторной проверки."
                fi
                local manual_or_retry=""
                read -rp "Нажмите Enter для повторного поиска (или впишите SERVER_ID вручную): " manual_or_retry
                if [[ -n "$manual_or_retry" ]]; then
                    printf -v "$__outvar" '%s' "$manual_or_retry"
                    return 0
                fi
                continue
            fi
        else
            log_warn "Не удалось автоматически получить список серверов из панели (проверьте доступность панели и пароль)."
            local manual_id=""
            while true; do
                prompt_input manual_id "Введите SERVER_ID вручную" "${current_id:-server-1}"
                [[ -n "$manual_id" ]] && break
            done
            printf -v "$__outvar" '%s' "$manual_id"
            return 0
        fi
    done
}

bot_render_configs() {
    ensure_kaskad_dirs

    local is_local extra_host mount_vol="0" use_net="0"
    is_local=$(env_get "$BOT_ENV_FILE" "BOT_PANEL_LOCAL" "1")
    extra_host=$(env_get "$BOT_ENV_FILE" "BOT_EXTRA_HOST" "")

    if [[ "$is_local" == "1" ]]; then
        mount_vol="1"
        use_net="1"
    else
        # Если том локально всё же есть, монтируем только по явному флагу
        mount_vol=$(env_get "$BOT_ENV_FILE" "BOT_MOUNT_VOLUME" "0")
    fi

    # Формируем .env для контейнера бота и каталог данных мониторинга
    mkdir -p "${BOT_RUNTIME_DIR}/data"
    cp -f "$BOT_ENV_FILE" "${BOT_RUNTIME_DIR}/.env"
    chmod 600 "${BOT_RUNTIME_DIR}/.env"

    py3_cmd - \
        "${KASKAD_HOME}/templates/bot/docker-compose.yml.tpl" \
        "${BOT_RUNTIME_DIR}/docker-compose.yml" \
        "${KASKAD_HOME}/services/tg-bot" \
        "$mount_vol" "$use_net" "$extra_host" <<'PY'
import pathlib, sys

tpl_path, out_path, build_ctx, mount_vol, use_net, extra_host = sys.argv[1:7]
tpl = pathlib.Path(tpl_path).read_text(encoding="utf-8")

vol_lines = [
    "    volumes:",
    "      - ./data:/data",
    "      - /:/host-root:ro",
]
if mount_vol == "1":
    vol_lines.append("      - amnezia_data:/amnezia-data:ro")
    vol_root = "\nvolumes:\n  amnezia_data:\n    external: true\n    name: amneziawg-ui_data"
else:
    vol_root = ""
vol_svc = "\n".join(vol_lines)

if use_net == "1":
    net_svc = "    networks:\n      - awgnet"
    net_root = "\nnetworks:\n  awgnet:\n    external: true\n    name: kaskad_awgnet"
else:
    net_svc = ""
    net_root = ""

if extra_host.strip():
    eh_block = f'    extra_hosts:\n      - "{extra_host.strip()}"'
else:
    eh_block = ""

lines_out = []
rendered = (
    tpl.replace("__BOT_BUILD_CONTEXT__", build_ctx)
       .replace("__VOLUMES_SERVICE_BLOCK__", vol_svc)
       .replace("__NETWORKS_SERVICE_BLOCK__", net_svc)
       .replace("__EXTRA_HOSTS_BLOCK__", eh_block)
       .replace("__VOLUMES_ROOT_BLOCK__", vol_root)
       .replace("__NETWORKS_ROOT_BLOCK__", net_root)
)
# Убираем пустые строки внутри блока сервиса от пустых плейсхолдеров
cleaned = "\n".join(line for line in rendered.splitlines() if line != "") + "\n"
pathlib.Path(out_path).write_text(cleaned, encoding="utf-8", newline="\n")
PY
}

# Когда панель VPN в local/public, бот на том же VPS должен ходить в awgnet, а не в внешний HTTPS.
bot_sync_panel_with_vpn_mode() {
    [[ -f "$BOT_ENV_FILE" ]] || return 0
    vpn_is_installed || return 0

    local mode
    mode=$(env_get "$VPN_ENV_FILE" "WEB_UI_MODE" "public")
    [[ "$mode" == "caddy" ]] && return 0

    local bot_local panel_url need=0
    bot_local=$(env_get "$BOT_ENV_FILE" "BOT_PANEL_LOCAL" "1")
    panel_url=$(env_get "$BOT_ENV_FILE" "PANEL_URL" "")

    [[ "$bot_local" != "1" ]] && need=1
    [[ "$panel_url" != "http://amneziawg-ui:54845" ]] && need=1
    [[ "$need" -eq 0 ]] && return 0

    log_info "Панель VPN в режиме «${mode}»: переключаю Telegram-бота на локальный доступ (Docker awgnet)..."
    env_set "$BOT_ENV_FILE" "BOT_PANEL_LOCAL" "1"
    env_set "$BOT_ENV_FILE" "PANEL_URL" "http://amneziawg-ui:54845"
    env_set "$BOT_ENV_FILE" "PANEL_SSL_VERIFY" "false"
    env_set "$BOT_ENV_FILE" "BOT_EXTRA_HOST" ""

    local user plain_pass
    user=$(env_get "$VPN_ENV_FILE" "WEB_UI_USER" "admin")
    plain_pass=$(env_get "$VPN_ENV_FILE" "WEB_UI_PLAIN_PASSWORD" "")
    [[ -n "$user" ]] && env_set "$BOT_ENV_FILE" "PANEL_USER" "$user"
    [[ -n "$plain_pass" ]] && env_set "$BOT_ENV_FILE" "PANEL_PASSWORD" "$plain_pass"

    if bot_is_installed; then
        bot_apply 0
    fi
    log_ok "Telegram-бот использует локальную панель AmneziaWG UI."
}

bot_apply() {
    local do_build="${1:-1}"
    ensure_base_packages
    ensure_docker

    local is_local
    is_local=$(env_get "$BOT_ENV_FILE" "BOT_PANEL_LOCAL" "1")
    if [[ "$is_local" == "1" ]]; then
        local subnet
        subnet=$(env_get "$VPN_ENV_FILE" "AWG_DOCKER_SUBNET" "172.28.200.0/24")
        ensure_shared_docker_resources "$subnet"
    fi

    bot_render_configs

    if [[ "$do_build" == "1" ]]; then
        log_info "Собираю и запускаю контейнер Telegram-бота..."
        (cd "$BOT_RUNTIME_DIR" && docker_compose_cmd up -d --build --remove-orphans)
    else
        log_info "Перезапускаю контейнер Telegram-бота с обновлённой конфигурацией..."
        (cd "$BOT_RUNTIME_DIR" && docker_compose_cmd up -d --remove-orphans)
    fi

    log_ok "Telegram-бот запущен."
}

bot_configure_interactive() {
    clear
    echo -e "${MAGENTA}╔══════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${MAGENTA}║        Настройка / Перенастройка Telegram-бота AmneziaWG     ║${NC}"
    echo -e "${MAGENTA}╚══════════════════════════════════════════════════════════════╝${NC}"
    echo ""

    ensure_base_packages
    ensure_kaskad_dirs

    local prev_token prev_allowed prev_local prev_url prev_user prev_pass prev_ssl
    local prev_srv_id prev_ips prev_endpoint prev_alert prev_bkp_pass prev_extra_host

    prev_token=$(env_get "$BOT_ENV_FILE" "TELEGRAM_BOT_TOKEN" "")
    prev_allowed=$(env_get "$BOT_ENV_FILE" "TELEGRAM_ALLOWED_USER_ID" "")
    prev_srv_id=$(env_get "$BOT_ENV_FILE" "SERVER_ID" "")
    prev_ips=$(env_get "$BOT_ENV_FILE" "ALLOWED_IPS" "0.0.0.0/0, ::/0")
    prev_endpoint=$(env_get "$BOT_ENV_FILE" "CLIENT_ENDPOINT" "")
    prev_alert=$(env_get "$BOT_ENV_FILE" "ONLINE_ALERT_MIN" "")
    prev_bkp_pass=$(env_get "$BOT_ENV_FILE" "BACKUP_PASSWORD" "")
    prev_extra_host=$(env_get "$BOT_ENV_FILE" "BOT_EXTRA_HOST" "")

    local default_local="n"
    vpn_is_installed && default_local="y"
    prev_local=$(env_get "$BOT_ENV_FILE" "BOT_PANEL_LOCAL" "")
    if [[ "$prev_local" == "1" ]]; then default_local="y"; elif [[ "$prev_local" == "0" ]]; then default_local="n"; fi

    # 1. Токен и администраторы
    local bot_token=""
    while true; do
        prompt_input bot_token "TELEGRAM_BOT_TOKEN (от @BotFather)" "$prev_token"
        [[ -n "$bot_token" ]] && break
        log_error "Токен бота обязателен."
    done

    local allowed_ids=""
    echo -e "${WHITE}Подсказка: можно оставить пустым — тогда при /start бот пришлёт ваш ID,${NC}"
    echo -e "${WHITE}после чего вы добавите его командой: kaskad bot allow <ID>${NC}"
    prompt_input allowed_ids "TELEGRAM_ALLOWED_USER_ID (число или список через запятую)" "$prev_allowed"

    # 2. Подключение к панели (локальная в Docker или внешняя)
    echo ""
    local is_local="0" panel_url="" panel_user="" panel_pass="" ssl_verify="true" extra_host=""
    if vpn_is_installed && prompt_yes_no "Подключить бота к локальной панели AmneziaWG UI на этом же сервере?" "$default_local"; then
        is_local="1"
        panel_url="http://amneziawg-ui:54845"
        ssl_verify="false"
        panel_user=$(env_get "$VPN_ENV_FILE" "WEB_UI_USER" "admin")
        panel_pass=$(env_get "$VPN_ENV_FILE" "WEB_UI_PLAIN_PASSWORD" "")
        log_ok "Автоподстановка локальной панели: ${panel_url} (пользователь: ${panel_user})"
        if [[ -z "$panel_pass" ]]; then
            prompt_secret panel_pass "Пароль от локальной панели AmneziaWG UI" "$(env_get "$BOT_ENV_FILE" "PANEL_PASSWORD" "")"
        fi
    else
        is_local="0"
        prev_url=$(env_get "$BOT_ENV_FILE" "PANEL_URL" "https://panel.example.com")
        prev_user=$(env_get "$BOT_ENV_FILE" "PANEL_USER" "admin")
        prev_pass=$(env_get "$BOT_ENV_FILE" "PANEL_PASSWORD" "")
        prev_ssl=$(env_get "$BOT_ENV_FILE" "PANEL_SSL_VERIFY" "true")

        while true; do
            prompt_input panel_url "URL панели AmneziaWG UI (без слэша в конце)" "$prev_url"
            [[ -n "$panel_url" ]] && break
        done
        prompt_input panel_user "Логин панели (PANEL_USER)" "$prev_user"
        prompt_secret panel_pass "Пароль панели (PANEL_PASSWORD)" "$prev_pass"
        prompt_input ssl_verify "Проверять TLS-сертификат (true/false)" "$prev_ssl"
        prompt_input extra_host "extra_hosts при hairpin NAT (например panel.domain.com:host-gateway, иначе пусто)" "$prev_extra_host"
    fi

    # 3. Определение SERVER_ID
    echo ""
    local server_id=""
    bot_select_server_id_interactive server_id "$is_local" "$panel_url" "$panel_user" "$panel_pass" "$ssl_verify" "$prev_srv_id"

    # 4. Endpoint для клиентов (например IP моста Kaskad), AllowedIPs, алерты и пароль бэкапов
    echo ""
    local pub_ip
    pub_ip=$(detect_public_ipv4)
    echo -e "${WHITE}CLIENT_ENDPOINT подменяет адрес в выдаваемых .conf, QR и vpn://.${NC}"
    echo -e "${WHITE}Укажите IP/домен каскадного моста (можно с портом IP:PORT), IP этого VPS (${pub_ip:-...}) или оставьте пустым.${NC}"
    local client_endpoint=""
    prompt_input client_endpoint "CLIENT_ENDPOINT" "$prev_endpoint"

    local allowed_ips=""
    prompt_input allowed_ips "ALLOWED_IPS клиентского туннеля" "$prev_ips"

    local online_alert=""
    prompt_input online_alert "ONLINE_ALERT_MIN (порог алерта онлайна, пусто — выкл)" "$prev_alert"

    echo ""
    local backup_pass=""
    prompt_secret backup_pass "BACKUP_PASSWORD (пароль AES-256 для zip-бэкапов в Telegram)" "$prev_bkp_pass"

    # Запись в /etc/kaskad/bot.env
    env_set "$BOT_ENV_FILE" "BOT_PANEL_LOCAL" "$is_local"
    env_set "$BOT_ENV_FILE" "BOT_EXTRA_HOST" "$extra_host"
    env_set "$BOT_ENV_FILE" "TELEGRAM_BOT_TOKEN" "$bot_token"
    env_set "$BOT_ENV_FILE" "TELEGRAM_ALLOWED_USER_ID" "$allowed_ids"
    env_set "$BOT_ENV_FILE" "PANEL_URL" "${panel_url%/}"
    env_set "$BOT_ENV_FILE" "PANEL_USER" "$panel_user"
    env_set "$BOT_ENV_FILE" "PANEL_PASSWORD" "$panel_pass"
    env_set "$BOT_ENV_FILE" "PANEL_SSL_VERIFY" "$ssl_verify"
    env_set "$BOT_ENV_FILE" "SERVER_ID" "$server_id"
    env_set "$BOT_ENV_FILE" "ALLOWED_IPS" "$allowed_ips"
    env_set "$BOT_ENV_FILE" "CLIENT_ENDPOINT" "$client_endpoint"
    env_set "$BOT_ENV_FILE" "ONLINE_ALERT_MIN" "$online_alert"
    env_set "$BOT_ENV_FILE" "BACKUP_PASSWORD" "$backup_pass"

    bot_apply 1

    echo ""
    bot_print_summary
    if [[ -z "$allowed_ids" ]]; then
        echo -e "${YELLOW}Следующий шаг:${NC} напишите боту /start в Telegram, скопируйте ваш ID и выполните:"
        echo -e "  ${GREEN}kaskad bot allow <ВАШ_ID>${NC}"
    fi
    pause_enter
}

bot_configure_flags() {
    ensure_base_packages
    ensure_kaskad_dirs

    local is_local="0"
    vpn_is_installed && is_local="1"
    is_local=$(env_get "$BOT_ENV_FILE" "BOT_PANEL_LOCAL" "$is_local")

    local bot_token allowed_ids panel_url panel_user panel_pass ssl_verify
    local server_id allowed_ips client_endpoint online_alert backup_pass extra_host

    bot_token=$(env_get "$BOT_ENV_FILE" "TELEGRAM_BOT_TOKEN" "")
    allowed_ids=$(env_get "$BOT_ENV_FILE" "TELEGRAM_ALLOWED_USER_ID" "")
    panel_url=$(env_get "$BOT_ENV_FILE" "PANEL_URL" "http://amneziawg-ui:54845")
    panel_user=$(env_get "$BOT_ENV_FILE" "PANEL_USER" "$(env_get "$VPN_ENV_FILE" "WEB_UI_USER" "admin")")
    panel_pass=$(env_get "$BOT_ENV_FILE" "PANEL_PASSWORD" "$(env_get "$VPN_ENV_FILE" "WEB_UI_PLAIN_PASSWORD" "")")
    ssl_verify=$(env_get "$BOT_ENV_FILE" "PANEL_SSL_VERIFY" "false")
    server_id=$(env_get "$BOT_ENV_FILE" "SERVER_ID" "")
    allowed_ips=$(env_get "$BOT_ENV_FILE" "ALLOWED_IPS" "0.0.0.0/0, ::/0")
    client_endpoint=$(env_get "$BOT_ENV_FILE" "CLIENT_ENDPOINT" "")
    online_alert=$(env_get "$BOT_ENV_FILE" "ONLINE_ALERT_MIN" "")
    backup_pass=$(env_get "$BOT_ENV_FILE" "BACKUP_PASSWORD" "")
    extra_host=$(env_get "$BOT_ENV_FILE" "BOT_EXTRA_HOST" "")

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --token)           bot_token="$2"; shift 2 ;;
            --allowed-ids)     allowed_ids="$2"; shift 2 ;;
            --local-panel)     is_local="1"; panel_url="http://amneziawg-ui:54845"; ssl_verify="false"; shift ;;
            --panel-url)       is_local="0"; panel_url="$2"; shift 2 ;;
            --panel-user)      panel_user="$2"; shift 2 ;;
            --panel-password)  panel_pass="$2"; shift 2 ;;
            --ssl-verify)      ssl_verify="$2"; shift 2 ;;
            --server-id)       server_id="$2"; shift 2 ;;
            --endpoint)        client_endpoint="$2"; shift 2 ;;
            --allowed-ips)     allowed_ips="$2"; shift 2 ;;
            --alert-min)       online_alert="$2"; shift 2 ;;
            --backup-password) backup_pass="$2"; shift 2 ;;
            --extra-host)      extra_host="$2"; shift 2 ;;
            *) die "Неизвестный параметр bot install/configure: $1" ;;
        esac
    done

    [[ -z "$bot_token" ]] && die "Укажите --token <TELEGRAM_BOT_TOKEN>."
    [[ -z "$panel_pass" ]] && die "Не задан пароль панели (--panel-password или локальный vpn.env)."

    if [[ -z "$server_id" ]]; then
        local host_url raw_srv
        host_url=$(_bot_resolve_host_panel_url "$is_local" "$panel_url")
        if raw_srv=$(bot_fetch_panel_servers "$host_url" "$panel_user" "$panel_pass" "$ssl_verify" 2>/dev/null); then
            server_id=$(echo "$raw_srv" | head -1 | cut -d'|' -f1)
        fi
        [[ -z "$server_id" ]] && die "Не удалось определить SERVER_ID автоматически. Передайте --server-id <id>."
    fi

    if [[ -z "$backup_pass" ]]; then
        backup_pass=$(generate_password 20)
        log_info "Автоматически сгенерирован BACKUP_PASSWORD: ${YELLOW}${backup_pass}${NC}"
    fi

    env_set "$BOT_ENV_FILE" "BOT_PANEL_LOCAL" "$is_local"
    env_set "$BOT_ENV_FILE" "BOT_EXTRA_HOST" "$extra_host"
    env_set "$BOT_ENV_FILE" "TELEGRAM_BOT_TOKEN" "$bot_token"
    env_set "$BOT_ENV_FILE" "TELEGRAM_ALLOWED_USER_ID" "$allowed_ids"
    env_set "$BOT_ENV_FILE" "PANEL_URL" "${panel_url%/}"
    env_set "$BOT_ENV_FILE" "PANEL_USER" "$panel_user"
    env_set "$BOT_ENV_FILE" "PANEL_PASSWORD" "$panel_pass"
    env_set "$BOT_ENV_FILE" "PANEL_SSL_VERIFY" "$ssl_verify"
    env_set "$BOT_ENV_FILE" "SERVER_ID" "$server_id"
    env_set "$BOT_ENV_FILE" "ALLOWED_IPS" "$allowed_ips"
    env_set "$BOT_ENV_FILE" "CLIENT_ENDPOINT" "$client_endpoint"
    env_set "$BOT_ENV_FILE" "ONLINE_ALERT_MIN" "$online_alert"
    env_set "$BOT_ENV_FILE" "BACKUP_PASSWORD" "$backup_pass"

    bot_apply 1
    bot_print_summary
}

bot_allow_user() {
    local new_id="$1"
    [[ ! "$new_id" =~ ^[0-9]+$ ]] && die "Telegram ID должен состоять только из цифр: $new_id"
    [[ ! -f "$BOT_ENV_FILE" ]] && die "Конфиг бота не найден. Сначала выполните: kaskad bot install"

    local cur updated
    cur=$(env_get "$BOT_ENV_FILE" "TELEGRAM_ALLOWED_USER_ID" "")
    updated=$(CUR="$cur" NEW_ID="$new_id" py3_cmd - <<'PY'
import os
cur = [x.strip() for x in os.environ["CUR"].split(",") if x.strip()]
nid = os.environ["NEW_ID"].strip()
if nid not in cur:
    cur.append(nid)
print(",".join(cur))
PY
)
    env_set "$BOT_ENV_FILE" "TELEGRAM_ALLOWED_USER_ID" "$updated"
    log_ok "TELEGRAM_ALLOWED_USER_ID обновлён: ${updated}"

    if bot_is_installed; then
        bot_apply 0
    fi
}

bot_set_endpoint() {
    local ep="$1"
    [[ ! -f "$BOT_ENV_FILE" ]] && die "Конфиг бота не найден. Сначала выполните: kaskad bot install"
    env_set "$BOT_ENV_FILE" "CLIENT_ENDPOINT" "$ep"
    log_ok "CLIENT_ENDPOINT обновлён: ${ep:-<пусто (как в панели)>}"
    if bot_is_installed; then
        bot_apply 0
    fi
}

bot_sync_server_id() {
    [[ ! -f "$BOT_ENV_FILE" ]] && die "Конфиг бота не найден. Сначала выполните: kaskad bot install"
    local is_local panel_url panel_user panel_pass ssl_verify cur_id new_id=""
    is_local=$(env_get "$BOT_ENV_FILE" "BOT_PANEL_LOCAL" "1")
    panel_url=$(env_get "$BOT_ENV_FILE" "PANEL_URL" "http://amneziawg-ui:54845")
    panel_user=$(env_get "$BOT_ENV_FILE" "PANEL_USER" "admin")
    panel_pass=$(env_get "$BOT_ENV_FILE" "PANEL_PASSWORD" "")
    ssl_verify=$(env_get "$BOT_ENV_FILE" "PANEL_SSL_VERIFY" "false")
    cur_id=$(env_get "$BOT_ENV_FILE" "SERVER_ID" "")

    bot_select_server_id_interactive new_id "$is_local" "$panel_url" "$panel_user" "$panel_pass" "$ssl_verify" "$cur_id"
    env_set "$BOT_ENV_FILE" "SERVER_ID" "$new_id"
    log_ok "SERVER_ID обновлён: ${new_id}"
    if bot_is_installed; then
        bot_apply 0
    fi
}

bot_print_summary() {
    if ! bot_is_installed; then
        echo -e "  Telegram-бот    : ${YELLOW}не установлен${NC}"
        return 0
    fi

    local state_str="${RED}остановлен${NC}"
    bot_is_running && state_str="${GREEN}запущен${NC}"

    local panel_url srv_id allowed endpoint bkp_pass
    panel_url=$(env_get "$BOT_ENV_FILE" "PANEL_URL" "")
    srv_id=$(env_get "$BOT_ENV_FILE" "SERVER_ID" "")
    allowed=$(env_get "$BOT_ENV_FILE" "TELEGRAM_ALLOWED_USER_ID" "")
    endpoint=$(env_get "$BOT_ENV_FILE" "CLIENT_ENDPOINT" "")
    bkp_pass=$(env_get "$BOT_ENV_FILE" "BACKUP_PASSWORD" "")

    echo -e "${CYAN}--- Параметры Telegram-бота ---${NC}"
    echo -e "  Статус контейнера : ${state_str}"
    echo -e "  Связь с панелью   : ${WHITE}${panel_url}${NC} (SERVER_ID: ${YELLOW}${srv_id}${NC})"
    echo -e "  Администраторы ID : ${GREEN}${allowed:-не заданы (режим показа ID)}${NC}"
    echo -e "  CLIENT_ENDPOINT   : ${CYAN}${endpoint:-по умолчанию из панели}${NC}"
    echo -e "  Пароль zip-бэкапа : ${YELLOW}${bkp_pass}${NC}"
}

bot_menu() {
    while true; do
        clear
        echo -e "${MAGENTA}╔══════════════════════════════════════════════════════════════╗${NC}"
        echo -e "${MAGENTA}║            Модуль 3: Telegram-бот управления VPN             ║${NC}"
        echo -e "${MAGENTA}╚══════════════════════════════════════════════════════════════╝${NC}"
        echo ""
        bot_print_summary
        echo ""
        echo -e "  1) Установить / Перенастроить бота (мастер настройки)"
        echo -e "  2) Добавить Telegram ID администратора"
        echo -e "  3) Изменить CLIENT_ENDPOINT (IP или IP:PORT каскадного моста)"
        echo -e "  4) Подтянуть SERVER_ID из панели заново"
        echo -e "  5) Пересобрать и перезапустить контейнер бота"
        echo -e "  6) Остановить бота"
        echo -e "  7) Показать логи бота"
        echo -e "  0) Назад в главное меню"
        echo -e "──────────────────────────────────────────────────────────────"
        local choice=""
        read -rp "Ваш выбор: " choice

        case "$choice" in
            1) bot_configure_interactive ;;
            2)
                local tid=""
                prompt_input tid "Введите числовой Telegram ID администратора"
                [[ -n "$tid" ]] && bot_allow_user "$tid"
                pause_enter
                ;;
            3)
                local cur_ep new_ep=""
                cur_ep=$(env_get "$BOT_ENV_FILE" "CLIENT_ENDPOINT" "")
                prompt_input new_ep "Новый CLIENT_ENDPOINT (IP, домен или IP:PORT; пусто — сбросить)" "$cur_ep"
                bot_set_endpoint "$new_ep"
                pause_enter
                ;;
            4)
                bot_sync_server_id
                pause_enter
                ;;
            5)
                bot_is_installed || { log_warn "Сначала установите бота (пункт 1)."; pause_enter; continue; }
                bot_apply 1
                pause_enter
                ;;
            6)
                bot_is_installed || { log_warn "Бот не установлен."; pause_enter; continue; }
                (cd "$BOT_RUNTIME_DIR" && docker_compose_cmd stop)
                log_ok "Контейнер бота остановлен."
                pause_enter
                ;;
            7)
                bot_is_installed || { log_warn "Бот не установлен."; pause_enter; continue; }
                echo ""
                (cd "$BOT_RUNTIME_DIR" && docker_compose_cmd logs --tail=50)
                pause_enter
                ;;
            0) return 0 ;;
            *) ;;
        esac
    done
}

bot_cli() {
    local subcmd="${1:-menu}"
    shift || true

    case "$subcmd" in
        menu)
            bot_menu
            ;;
        install|configure)
            if [[ $# -gt 0 ]]; then
                bot_configure_flags "$@"
            else
                bot_configure_interactive
            fi
            ;;
        apply)
            bot_apply "${1:-1}"
            ;;
        allow)
            [[ $# -lt 1 ]] && die "Использование: kaskad bot allow <TELEGRAM_USER_ID>"
            bot_allow_user "$1"
            ;;
        endpoint)
            bot_set_endpoint "${1:-}"
            ;;
        sync-server)
            bot_sync_server_id
            ;;
        status)
            bot_print_summary
            if bot_is_installed && command -v docker &>/dev/null; then
                echo ""
                (cd "$BOT_RUNTIME_DIR" && docker_compose_cmd ps) || true
            fi
            ;;
        restart)
            bot_is_installed || die "Бот ещё не установлен. Выполните: kaskad bot install"
            bot_apply 0
            ;;
        rebuild)
            bot_is_installed || die "Бот ещё не установлен."
            bot_apply 1
            ;;
        stop)
            bot_is_installed || die "Бот ещё не установлен."
            (cd "$BOT_RUNTIME_DIR" && docker_compose_cmd stop)
            log_ok "Бот остановлен."
            ;;
        logs)
            bot_is_installed || die "Бот ещё не установлен."
            (cd "$BOT_RUNTIME_DIR" && docker_compose_cmd logs --tail="${1:-50}")
            ;;
        *)
            die "Неизвестная команда bot: ${subcmd}. Доступно: menu, install, configure, allow, endpoint, sync-server, status, restart, rebuild, stop, logs"
            ;;
    esac
}
