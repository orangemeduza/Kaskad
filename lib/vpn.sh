#!/bin/bash
# Модуль 2: Развёртывание и управление VPN-узлом AmneziaWG UI (+ опциональный Caddy HTTPS)

vpn_is_installed() {
    [[ -f "${VPN_RUNTIME_DIR}/docker-compose.yml" && -f "$VPN_ENV_FILE" ]]
}

vpn_is_running() {
    command -v docker &>/dev/null || return 1
    docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$KASKAD_AWG_CONTAINER"
}

vpn_panel_external_url() {
    local mode port domain pub_ip
    mode=$(env_get "$VPN_ENV_FILE" "WEB_UI_MODE" "public")
    port=$(env_get "$VPN_ENV_FILE" "WEB_UI_PORT" "54845")
    domain=$(env_get "$VPN_ENV_FILE" "WEB_UI_DOMAIN" "")
    pub_ip=$(detect_public_ipv4)
    pub_ip="${pub_ip:-<SERVER_IP>}"

    case "$mode" in
        caddy)  echo "https://${domain}" ;;
        local)  echo "http://127.0.0.1:${port} (через SSH-туннель: ssh -L ${port}:127.0.0.1:${port} root@${pub_ip})" ;;
        *)      echo "http://${pub_ip}:${port}" ;;
    esac
}

vpn_render_configs() {
    ensure_kaskad_dirs

    local image udp_ports mode web_port domain user plain_pass pass_hash
    image=$(env_get "$VPN_ENV_FILE" "AWG_IMAGE" "myceliummesh/amneziawg-ui:latest")
    udp_ports=$(env_get "$VPN_ENV_FILE" "AWG_UDP_PORTS" "54844")
    mode=$(env_get "$VPN_ENV_FILE" "WEB_UI_MODE" "public")
    web_port=$(env_get "$VPN_ENV_FILE" "WEB_UI_PORT" "54845")
    domain=$(env_get "$VPN_ENV_FILE" "WEB_UI_DOMAIN" "")
    user=$(env_get "$VPN_ENV_FILE" "WEB_UI_USER" "admin")
    plain_pass=$(env_get "$VPN_ENV_FILE" "WEB_UI_PLAIN_PASSWORD" "")
    pass_hash=$(env_get "$VPN_ENV_FILE" "WEB_UI_PASSWORD_HASH" "")

    if [[ -z "$pass_hash" && -n "$plain_pass" ]]; then
        pass_hash=$(sha256_base64 "$plain_pass")
        env_set "$VPN_ENV_FILE" "WEB_UI_PASSWORD_HASH" "$pass_hash"
    fi
    [[ -z "$pass_hash" ]] && die "Не задан пароль панели (WEB_UI_PASSWORD_HASH пуст)."

    # app.env для контейнера amneziawg-ui (без кавычек, чтобы хеш с '=' передался как есть)
    local app_env="${VPN_RUNTIME_DIR}/app.env"
    cat > "$app_env" <<EOF
WEB_UI_USER=${user}
WEB_UI_PASSWORD=${pass_hash}
EOF
    chmod 600 "$app_env"

    local sui_mode="local" sui_domain="" sui_path="/app/"
    if [[ -f "$ROUTING_ENV_FILE" ]]; then
        sui_mode=$(env_get "$ROUTING_ENV_FILE" "SUI_WEB_MODE" "local")
        sui_domain=$(env_get "$ROUTING_ENV_FILE" "SUI_WEB_DOMAIN" "")
        sui_path=$(env_get "$ROUTING_ENV_FILE" "SUI_WEB_PATH" "/app/")
    fi

    local need_caddy=0
    [[ "$mode" == "caddy" ]] && need_caddy=1
    [[ "$sui_mode" == "caddy" && -n "$sui_domain" ]] && need_caddy=1

    # Caddyfile при режиме caddy (для AmneziaWG UI и/или S-UI)
    if [[ "$need_caddy" -eq 1 ]]; then
        [[ "$mode" == "caddy" && -z "$domain" ]] && die "Для режима caddy необходимо указать WEB_UI_DOMAIN."
        py3_cmd - "${VPN_RUNTIME_DIR}/Caddyfile" "$mode" "$domain" "$sui_mode" "$sui_domain" "$sui_path" <<'PY'
import pathlib, sys

out_path, vpn_mode, vpn_domain, sui_mode, sui_domain, sui_path = sys.argv[1:7]
sui_prefix = "/" + sui_path.strip("/") if sui_path.strip("/") else "/app"

blocks = []
if vpn_mode == "caddy" and sui_mode == "caddy" and vpn_domain and vpn_domain == sui_domain:
    blocks.append(
        f"""{vpn_domain} {{
    encode zstd gzip
    @sui path {sui_prefix} {sui_prefix}/* /sub /sub/*
    handle @sui {{
        reverse_proxy kaskad-sui:2095
    }}
    handle {{
        reverse_proxy amneziawg-ui:54845
    }}
}}
"""
    )
else:
    if vpn_mode == "caddy" and vpn_domain:
        blocks.append(
            f"""{vpn_domain} {{
    encode zstd gzip
    reverse_proxy amneziawg-ui:54845
}}
"""
        )
    if sui_mode == "caddy" and sui_domain:
        blocks.append(
            f"""{sui_domain} {{
    encode zstd gzip
    reverse_proxy kaskad-sui:2095
}}
"""
        )

pathlib.Path(out_path).write_text("\n".join(blocks), encoding="utf-8", newline="\n")
PY
    fi

    local awg_ip=""
    if kaskad_awgnet_supports_static_ip; then
        awg_ip=$(kaskad_get_awgnet_ip 10)
    fi

    # Генерация docker-compose.yml из шаблона
    py3_cmd - \
        "${KASKAD_HOME}/templates/vpn/docker-compose.yml.tpl" \
        "${VPN_RUNTIME_DIR}/docker-compose.yml" \
        "$image" "$udp_ports" "$mode" "$web_port" "$need_caddy" "$awg_ip" <<'PY'
import pathlib, sys

tpl_path, out_path, image, udp_csv, mode, web_port, need_caddy, awg_ip = sys.argv[1:9]
tpl = pathlib.Path(tpl_path).read_text(encoding="utf-8")

ports = []
if mode == "public":
    ports.append(f'      - "{web_port}:54845/tcp"')
elif mode == "local":
    ports.append(f'      - "127.0.0.1:{web_port}:54845/tcp"')

for p in [x.strip() for x in udp_csv.split(",") if x.strip()]:
    ports.append(f'      - "{p}:{p}/udp"')

ports_block = "    ports:\n" + "\n".join(ports) if ports else ""
awg_ip_block = f"        ipv4_address: {awg_ip}\n" if awg_ip else ""

if need_caddy == "1":
    caddy_service = """
  caddy:
    image: caddy:2-alpine
    container_name: kaskad-caddy
    restart: unless-stopped
    ports:
      - "80:80/tcp"
      - "443:443/tcp"
      - "443:443/udp"
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - caddy_data:/data
      - caddy_config:/config
    networks:
      - awgnet
    depends_on:
      - app"""
    caddy_volumes = """  caddy_data:
  caddy_config:"""
else:
    caddy_service = ""
    caddy_volumes = ""

rendered = (
    tpl.replace("__AWG_IMAGE__", image)
       .replace("__PORTS_BLOCK__", ports_block)
       .replace("__AWG_IP_BLOCK__", awg_ip_block)
       .replace("__CADDY_SERVICE_BLOCK__", caddy_service)
       .replace("__CADDY_VOLUMES_BLOCK__", caddy_volumes)
)
pathlib.Path(out_path).write_text(rendered, encoding="utf-8", newline="\n")
PY
}

vpn_sync_firewall() {
    local prev_udp="$1" prev_mode="$2" prev_web_port="$3"
    local new_udp new_mode new_web_port
    new_udp=$(env_get "$VPN_ENV_FILE" "AWG_UDP_PORTS" "54844")
    new_mode=$(env_get "$VPN_ENV_FILE" "WEB_UI_MODE" "public")
    new_web_port=$(env_get "$VPN_ENV_FILE" "WEB_UI_PORT" "54845")

    # Закрываем старые UDP-порты, которых больше нет в списке
    if [[ -n "$prev_udp" && "$prev_udp" != "$new_udp" ]]; then
        local IFS=',' p
        for p in $prev_udp; do
            if [[ ",${new_udp}," != *",${p},"* ]]; then
                fw_close_port "$p" "udp"
            fi
        done
    fi

    # Закрываем старый TCP-порт панели, если сменился порт или режим стал не public
    if [[ "$prev_mode" == "public" && -n "$prev_web_port" ]]; then
        if [[ "$new_mode" != "public" || "$prev_web_port" != "$new_web_port" ]]; then
            fw_close_port "$prev_web_port" "tcp"
        fi
    fi

    # Открываем актуальные UDP-порты
    local IFS=',' p
    for p in $new_udp; do
        [[ -n "$p" ]] && fw_open_port "$p" "udp"
    done

    # Открываем порты веб-интерфейса согласно режиму
    if [[ "$new_mode" == "public" ]]; then
        fw_open_port "$new_web_port" "tcp"
    elif [[ "$new_mode" == "caddy" ]]; then
        fw_open_port "80" "tcp"
        fw_open_port "443" "tcp"
        fw_open_port "443" "udp"
    fi

    # При активном UFW выполняем полную сверку правил (включая DOCKER-USER и закрытие 54845 в режиме local)
    if fw_is_ufw_active && declare -F ufw_sync_all &>/dev/null; then
        ufw_sync_all
    fi
}

vpn_sync_local_bot_credentials() {
    if [[ ! -f "$BOT_ENV_FILE" ]]; then
        return 0
    fi
    local bot_local
    bot_local=$(env_get "$BOT_ENV_FILE" "BOT_PANEL_LOCAL" "1")
    [[ "$bot_local" != "1" ]] && return 0

    local user plain_pass cur_bot_user cur_bot_pass
    user=$(env_get "$VPN_ENV_FILE" "WEB_UI_USER" "admin")
    plain_pass=$(env_get "$VPN_ENV_FILE" "WEB_UI_PLAIN_PASSWORD" "")
    [[ -z "$plain_pass" ]] && return 0

    cur_bot_user=$(env_get "$BOT_ENV_FILE" "PANEL_USER" "")
    cur_bot_pass=$(env_get "$BOT_ENV_FILE" "PANEL_PASSWORD" "")

    if [[ "$cur_bot_user" != "$user" || "$cur_bot_pass" != "$plain_pass" ]]; then
        log_info "Обновляю логин/пароль панели в настройках локального Telegram-бота..."
        env_set "$BOT_ENV_FILE" "PANEL_USER" "$user"
        env_set "$BOT_ENV_FILE" "PANEL_PASSWORD" "$plain_pass"
        if [[ -f "${BOT_RUNTIME_DIR}/docker-compose.yml" ]]; then
            cp -f "$BOT_ENV_FILE" "${BOT_RUNTIME_DIR}/.env"
            chmod 600 "${BOT_RUNTIME_DIR}/.env"
            if docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$KASKAD_BOT_CONTAINER"; then
                (cd "$BOT_RUNTIME_DIR" && docker_compose_cmd up -d) >/dev/null 2>&1 || true
                log_ok "Контейнер Telegram-бота перезапущен с новым паролем панели."
            fi
        fi
    fi
}

vpn_apply() {
    ensure_base_packages
    enable_forwarding_and_bbr
    ensure_docker

    local subnet
    subnet=$(env_get "$VPN_ENV_FILE" "AWG_DOCKER_SUBNET" "172.28.200.0/24")
    ensure_shared_docker_resources "$subnet"

    vpn_render_configs

    log_info "Запускаю стек AmneziaWG UI..."
    (
        cd "$VPN_RUNTIME_DIR"
        docker_compose_cmd up -d --remove-orphans
    )

    vpn_sync_local_bot_credentials
    if declare -F routing_reapply_if_enabled &>/dev/null; then
        routing_reapply_if_enabled || true
    fi
    log_ok "VPN-узел AmneziaWG UI активен."
}

vpn_configure_interactive() {
    clear
    echo -e "${MAGENTA}╔══════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${MAGENTA}║        Настройка / Перенастройка AmneziaWG UI (Docker)       ║${NC}"
    echo -e "${MAGENTA}╚══════════════════════════════════════════════════════════════╝${NC}"
    echo ""

    ensure_base_packages
    ensure_kaskad_dirs

    local prev_udp prev_mode prev_web_port prev_domain prev_user prev_pass prev_subnet prev_image
    prev_image=$(env_get "$VPN_ENV_FILE" "AWG_IMAGE" "myceliummesh/amneziawg-ui:latest")
    prev_udp=$(env_get "$VPN_ENV_FILE" "AWG_UDP_PORTS" "54844")
    prev_mode=$(env_get "$VPN_ENV_FILE" "WEB_UI_MODE" "public")
    prev_web_port=$(env_get "$VPN_ENV_FILE" "WEB_UI_PORT" "54845")
    prev_domain=$(env_get "$VPN_ENV_FILE" "WEB_UI_DOMAIN" "")
    prev_user=$(env_get "$VPN_ENV_FILE" "WEB_UI_USER" "admin")
    prev_pass=$(env_get "$VPN_ENV_FILE" "WEB_UI_PLAIN_PASSWORD" "")
    prev_subnet=$(env_get "$VPN_ENV_FILE" "AWG_DOCKER_SUBNET" "172.28.200.0/24")

    # 1. UDP порты VPN
    local udp_ports=""
    while true; do
        prompt_input udp_ports "UDP-порт(ы) AmneziaWG через запятую (например 54844 или 54844,51820)" "$prev_udp"
        if is_valid_port_list "$udp_ports"; then
            udp_ports=$(normalize_port_list "$udp_ports")
            break
        fi
        log_error "Некорректный список портов (допустимы числа 1..65535 через запятую)."
    done

    # 2. Режим публикации Web UI
    echo ""
    echo -e "${CYAN}Режим доступа к веб-панели AmneziaWG UI:${NC}"
    echo -e "  1) ${GREEN}public${NC} — открытый TCP-порт 0.0.0.0:<PORT> (HTTP)"
    echo -e "  2) ${YELLOW}local${NC}  — только 127.0.0.1:<PORT> (для SSH-туннеля или своего Nginx)"
    echo -e "  3) ${CYAN}caddy${NC}  — авто-HTTPS через Caddy по домену (Let's Encrypt, порты 80/443)"
    local default_choice="1"
    [[ "$prev_mode" == "local" ]] && default_choice="2"
    [[ "$prev_mode" == "caddy" ]] && default_choice="3"

    local mode_choice="" mode="$prev_mode"
    while true; do
        prompt_input mode_choice "Выберите режим (1/2/3)" "$default_choice"
        case "$mode_choice" in
            1|public) mode="public"; break ;;
            2|local)  mode="local";  break ;;
            3|caddy)  mode="caddy";  break ;;
            *) log_error "Введите 1, 2 или 3." ;;
        esac
    done

    local web_port="$prev_web_port"
    local domain="$prev_domain"
    if [[ "$mode" == "caddy" ]]; then
        while true; do
            prompt_input domain "Домен для веб-панели (A-запись должна указывать на этот VPS)" "$prev_domain"
            [[ -n "$domain" && "$domain" == *.* ]] && break
            log_error "Укажите корректное доменное имя (например panel.example.com)."
        done
    else
        while true; do
            prompt_input web_port "Внешний TCP-порт веб-панели" "$prev_web_port"
            is_valid_port "$web_port" && break
            log_error "Порт должен быть числом 1..65535."
        done
    fi

    # 3. Учётные данные Web UI
    echo ""
    local user="" plain_pass="" pass_hash=""
    while true; do
        prompt_input user "Логин администратора веб-панели" "$prev_user"
        [[ -n "$user" ]] && break
        log_error "Логин не может быть пустым."
    done

    prompt_secret plain_pass "Пароль администратора веб-панели" "$prev_pass"
    pass_hash=$(sha256_base64 "$plain_pass")

    # Сохраняем конфигурацию
    env_set "$VPN_ENV_FILE" "AWG_IMAGE" "$prev_image"
    env_set "$VPN_ENV_FILE" "AWG_UDP_PORTS" "$udp_ports"
    env_set "$VPN_ENV_FILE" "WEB_UI_MODE" "$mode"
    env_set "$VPN_ENV_FILE" "WEB_UI_PORT" "$web_port"
    env_set "$VPN_ENV_FILE" "WEB_UI_DOMAIN" "$domain"
    env_set "$VPN_ENV_FILE" "WEB_UI_USER" "$user"
    env_set "$VPN_ENV_FILE" "WEB_UI_PLAIN_PASSWORD" "$plain_pass"
    env_set "$VPN_ENV_FILE" "WEB_UI_PASSWORD_HASH" "$pass_hash"
    env_set "$VPN_ENV_FILE" "AWG_DOCKER_SUBNET" "$prev_subnet"

    vpn_sync_firewall "$prev_udp" "$prev_mode" "$prev_web_port"
    vpn_apply

    echo ""
    vpn_print_summary
    echo -e "${YELLOW}Примечание:${NC} убедитесь, что внутри веб-панели сервер AmneziaWG настроен на порт из списка (${udp_ports})."
    ufw_prompt_enable_if_inactive "этого VPN-сервера"
    pause_enter
}

vpn_configure_flags() {
    ensure_base_packages
    ensure_kaskad_dirs

    local prev_udp prev_mode prev_web_port
    prev_udp=$(env_get "$VPN_ENV_FILE" "AWG_UDP_PORTS" "54844")
    prev_mode=$(env_get "$VPN_ENV_FILE" "WEB_UI_MODE" "public")
    prev_web_port=$(env_get "$VPN_ENV_FILE" "WEB_UI_PORT" "54845")

    local udp_ports="$prev_udp"
    local mode="$prev_mode"
    local web_port="$prev_web_port"
    local domain
    domain=$(env_get "$VPN_ENV_FILE" "WEB_UI_DOMAIN" "")
    local user
    user=$(env_get "$VPN_ENV_FILE" "WEB_UI_USER" "admin")
    local plain_pass
    plain_pass=$(env_get "$VPN_ENV_FILE" "WEB_UI_PLAIN_PASSWORD" "")
    local subnet
    subnet=$(env_get "$VPN_ENV_FILE" "AWG_DOCKER_SUBNET" "172.28.200.0/24")
    local image
    image=$(env_get "$VPN_ENV_FILE" "AWG_IMAGE" "myceliummesh/amneziawg-ui:latest")

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --udp-ports) udp_ports="$2"; shift 2 ;;
            --web-mode)  mode="$2"; shift 2 ;;
            --web-port)  web_port="$2"; shift 2 ;;
            --domain)    domain="$2"; shift 2 ;;
            --user)      user="$2"; shift 2 ;;
            --password)  plain_pass="$2"; shift 2 ;;
            --subnet)    subnet="$2"; shift 2 ;;
            --image)     image="$2"; shift 2 ;;
            *) die "Неизвестный параметр vpn install/configure: $1" ;;
        esac
    done

    is_valid_port_list "$udp_ports" || die "Некорректный --udp-ports: $udp_ports"
    udp_ports=$(normalize_port_list "$udp_ports")
    [[ "$mode" != "public" && "$mode" != "local" && "$mode" != "caddy" ]] && die "--web-mode должен быть public, local или caddy."
    if [[ "$mode" == "caddy" ]]; then
        [[ -z "$domain" ]] && die "Для --web-mode caddy требуется --domain <fqdn>."
    else
        is_valid_port "$web_port" || die "Некорректный --web-port: $web_port"
    fi

    if [[ -z "$plain_pass" ]]; then
        plain_pass=$(generate_password 20)
        log_info "Автоматически сгенерирован пароль панели: ${YELLOW}${plain_pass}${NC}"
    fi
    local pass_hash
    pass_hash=$(sha256_base64 "$plain_pass")

    env_set "$VPN_ENV_FILE" "AWG_IMAGE" "$image"
    env_set "$VPN_ENV_FILE" "AWG_UDP_PORTS" "$udp_ports"
    env_set "$VPN_ENV_FILE" "WEB_UI_MODE" "$mode"
    env_set "$VPN_ENV_FILE" "WEB_UI_PORT" "$web_port"
    env_set "$VPN_ENV_FILE" "WEB_UI_DOMAIN" "$domain"
    env_set "$VPN_ENV_FILE" "WEB_UI_USER" "$user"
    env_set "$VPN_ENV_FILE" "WEB_UI_PLAIN_PASSWORD" "$plain_pass"
    env_set "$VPN_ENV_FILE" "WEB_UI_PASSWORD_HASH" "$pass_hash"
    env_set "$VPN_ENV_FILE" "AWG_DOCKER_SUBNET" "$subnet"

    vpn_sync_firewall "$prev_udp" "$prev_mode" "$prev_web_port"
    vpn_apply
    vpn_print_summary
}

vpn_print_summary() {
    if ! vpn_is_installed; then
        echo -e "  VPN AmneziaWG UI: ${YELLOW}не установлен${NC}"
        return 0
    fi

    local state_str="${RED}остановлен${NC}"
    vpn_is_running && state_str="${GREEN}запущен${NC}"

    local udp_ports mode user plain_pass url
    udp_ports=$(env_get "$VPN_ENV_FILE" "AWG_UDP_PORTS" "54844")
    mode=$(env_get "$VPN_ENV_FILE" "WEB_UI_MODE" "public")
    user=$(env_get "$VPN_ENV_FILE" "WEB_UI_USER" "admin")
    plain_pass=$(env_get "$VPN_ENV_FILE" "WEB_UI_PLAIN_PASSWORD" "(скрыт/внешний)")
    url=$(vpn_panel_external_url)

    echo -e "${CYAN}--- Параметры VPN-узла AmneziaWG UI ---${NC}"
    echo -e "  Статус контейнера : ${state_str}"
    echo -e "  Режим Web UI      : ${WHITE}${mode}${NC}"
    echo -e "  Адрес панели      : ${GREEN}${url}${NC}"
    echo -e "  Логин панели      : ${YELLOW}${user}${NC}"
    echo -e "  Пароль панели     : ${YELLOW}${plain_pass}${NC}"
    echo -e "  UDP-порт(ы) VPN   : ${CYAN}${udp_ports}${NC}"
}

vpn_menu() {
    while true; do
        clear
        echo -e "${MAGENTA}╔══════════════════════════════════════════════════════════════╗${NC}"
        echo -e "${MAGENTA}║          Модуль 2: VPN-сервер AmneziaWG Web UI               ║${NC}"
        echo -e "${MAGENTA}╚══════════════════════════════════════════════════════════════╝${NC}"
        echo ""
        vpn_print_summary
        echo ""
        echo -e "  1) Установить / Перенастроить VPN (порты, пароль, режим Web UI / Caddy)"
        echo -e "  2) Перезапустить контейнер VPN"
        echo -e "  3) Остановить контейнер VPN"
        echo -e "  4) Показать последние логи AmneziaWG UI"
        echo -e "  5) Создать локальный AES-256 бэкап (.zip)"
        echo -e "  6) Восстановить данные из .zip бэкапа (от Telegram-бота)"
        echo -e "  7) Фаервол UFW для этого сервера (статус: $(ufw_short_badge))"
        echo -e "  8) Маршрутизация клиентов S-UI + WARP (статус: $(routing_short_badge))"
        echo -e "  0) Назад в главное меню"
        echo -e "──────────────────────────────────────────────────────────────"
        local choice=""
        read -rp "Ваш выбор: " choice

        case "$choice" in
            1) vpn_configure_interactive ;;
            2)
                vpn_is_installed || { log_warn "Сначала установите VPN (пункт 1)."; pause_enter; continue; }
                (cd "$VPN_RUNTIME_DIR" && docker_compose_cmd restart)
                if declare -F routing_reapply_if_enabled &>/dev/null; then
                    sleep 1
                    routing_reapply_if_enabled || true
                fi
                log_ok "Контейнер VPN перезапущен."
                pause_enter
                ;;
            3)
                vpn_is_installed || { log_warn "VPN не установлен."; pause_enter; continue; }
                (cd "$VPN_RUNTIME_DIR" && docker_compose_cmd stop)
                log_ok "Контейнер VPN остановлен."
                pause_enter
                ;;
            4)
                vpn_is_installed || { log_warn "VPN не установлен."; pause_enter; continue; }
                echo ""
                (cd "$VPN_RUNTIME_DIR" && docker_compose_cmd logs --tail=50)
                pause_enter
                ;;
            5) migrate_local_backup_interactive ;;
            6) migrate_restore_zip_interactive ;;
            7) ufw_menu ;;
            8) routing_menu ;;
            0) return 0 ;;
            *) ;;
        esac
    done
}

vpn_cli() {
    local subcmd="${1:-menu}"
    shift || true

    case "$subcmd" in
        menu)
            vpn_menu
            ;;
        install|configure)
            if [[ $# -gt 0 ]]; then
                vpn_configure_flags "$@"
            else
                vpn_configure_interactive
            fi
            ;;
        apply)
            vpn_apply
            ;;
        status|credentials)
            vpn_print_summary
            if vpn_is_installed && command -v docker &>/dev/null; then
                echo ""
                (cd "$VPN_RUNTIME_DIR" && docker_compose_cmd ps) || true
            fi
            ;;
        restart)
            vpn_is_installed || die "VPN ещё не установлен. Выполните: kaskad vpn install"
            (cd "$VPN_RUNTIME_DIR" && docker_compose_cmd restart)
            log_ok "VPN перезапущен."
            ;;
        stop)
            vpn_is_installed || die "VPN ещё не установлен."
            (cd "$VPN_RUNTIME_DIR" && docker_compose_cmd stop)
            log_ok "VPN остановлен."
            ;;
        logs)
            vpn_is_installed || die "VPN ещё не установлен."
            (cd "$VPN_RUNTIME_DIR" && docker_compose_cmd logs --tail="${1:-50}")
            ;;
        backup)
            migrate_local_backup_cli "$@"
            ;;
        restore)
            [[ $# -lt 1 ]] && die "Использование: kaskad vpn restore <путь_к_архиву.zip> [--password <пароль>]"
            migrate_restore_zip_cli "$@"
            ;;
        *)
            die "Неизвестная команда vpn: ${subcmd}. Доступно: menu, install, configure, apply, status, restart, stop, logs, backup, restore"
            ;;
    esac
}
