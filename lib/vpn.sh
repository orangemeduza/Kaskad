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

    local agh_mode="local" agh_domain="" agh_doh="0"
    if [[ -f "$ROUTING_ENV_FILE" ]]; then
        agh_mode=$(env_get "$ROUTING_ENV_FILE" "AGH_WEB_MODE" "local")
        agh_domain=$(env_get "$ROUTING_ENV_FILE" "AGH_WEB_DOMAIN" "")
        agh_doh=$(env_get "$ROUTING_ENV_FILE" "AGH_DOH_ENABLED" "0")
    fi

    local need_caddy
    need_caddy=$(vpn_compute_need_caddy)

    # Caddyfile при режиме caddy (для AmneziaWG UI и/или S-UI)
    if [[ "$need_caddy" -eq 1 ]]; then
        [[ "$mode" == "caddy" && -z "$domain" ]] && die "Для режима caddy необходимо указать WEB_UI_DOMAIN."
        py3_cmd - "${VPN_RUNTIME_DIR}/Caddyfile" "$mode" "$domain" "$sui_mode" "$sui_domain" "$sui_path" \
            "$agh_mode" "$agh_domain" "$agh_doh" <<'PY'
import pathlib, sys

out_path, vpn_mode, vpn_domain, sui_mode, sui_domain, sui_path, agh_mode, agh_domain, agh_doh = sys.argv[1:10]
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
    if agh_mode == "caddy" and agh_domain:
        doh_handle = ""
        if agh_doh == "1":
            doh_handle = f"""
    handle /dns-query {{
        reverse_proxy kaskad-adguard:80
    }}
"""
        blocks.append(
            f"""{agh_domain} {{
    encode zstd gzip{doh_handle}
    reverse_proxy kaskad-adguard:80
}}
"""
        )

pathlib.Path(out_path).write_text("\n".join(blocks), encoding="utf-8", newline="\n")
PY
    else
        rm -f "${VPN_RUNTIME_DIR}/Caddyfile"
    fi

    kaskad_reconcile_system_caddy "$need_caddy"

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

    local need_caddy
    need_caddy=$(vpn_compute_need_caddy)
    if [[ "$need_caddy" -eq 1 ]] && docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$KASKAD_CADDY_CONTAINER"; then
        docker restart "$KASKAD_CADDY_CONTAINER" >/dev/null 2>&1 && log_info "Контейнер ${KASKAD_CADDY_CONTAINER} перезапущен (применён Caddyfile)."
    fi

    vpn_sync_local_bot_credentials
    if declare -F bot_sync_panel_with_vpn_mode &>/dev/null; then
        bot_sync_panel_with_vpn_mode || true
    fi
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
        domain=""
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
        domain=""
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

# --- МОДУЛЬ ЯДРА AMNEZIAWG (DKMS KERNEL DATAPATH) ---

vpn_detect_virt() {
    local virt=""
    if command -v systemd-detect-virt &>/dev/null; then
        virt=$(systemd-detect-virt 2>/dev/null || true)
    fi
    if [[ -z "$virt" ]]; then
        if [[ -d /proc/vz && ! -d /proc/bc ]]; then
            virt="openvz"
        elif grep -qaE 'container=lxc|libpod' /proc/1/environ 2>/dev/null; then
            virt="lxc"
        else
            virt="none"
        fi
    fi
    printf '%s' "${virt:-none}"
}

vpn_virt_supports_dkms() {
    if command -v systemd-detect-virt &>/dev/null && systemd-detect-virt --container &>/dev/null; then
        return 1
    fi
    local virt
    virt=$(vpn_detect_virt)
    case "$virt" in
        openvz|lxc|lxc-libvirt|systemd-nspawn|docker|podman|wsl|container*)
            return 1
            ;;
        *)
            return 0
            ;;
    esac
}

vpn_is_kernel_module_loaded() {
    [[ -d /sys/module/amneziawg ]]
}

vpn_kernel_module_version() {
    local ver=""
    if [[ -r /sys/module/amneziawg/version ]]; then
        ver=$(tr -d '[:space:]' < /sys/module/amneziawg/version 2>/dev/null || true)
    fi
    local pkg_ver=""
    if command -v dpkg-query &>/dev/null; then
        pkg_ver=$(dpkg-query -W -f='${Version}' amneziawg-dkms 2>/dev/null || true)
    fi
    if [[ -n "$ver" && -n "$pkg_ver" ]]; then
        printf '%s (dkms %s)' "$ver" "$pkg_ver"
    elif [[ -n "$ver" ]]; then
        printf '%s' "$ver"
    elif [[ -n "$pkg_ver" ]]; then
        printf 'dkms %s' "$pkg_ver"
    fi
}

# Определяет фактический режим активных туннелей внутри контейнера:
#   kernel    — интерфейс работает через ядерный драйвер amneziawg.ko
#   userspace — интерфейс работает через userspace TUN (amneziawg-go / proxy)
#   idle      — контейнер запущен, но активных интерфейсов ещё нет
#   stopped   — контейнер остановлен
vpn_active_datapath_mode() {
    if ! vpn_is_running; then
        printf 'stopped'
        return 0
    fi
    local res=""
    res=$(docker exec "$KASKAD_AWG_CONTAINER" sh -c '
        if ip link show type amneziawg 2>/dev/null | grep -q "^[0-9]*:"; then
            echo "kernel"
        elif ip -o link show 2>/dev/null | grep -qE "^[0-9]+: (wg|awg)"; then
            echo "userspace"
        else
            echo "idle"
        fi
    ' 2>/dev/null || echo "unknown")
    printf '%s' "${res:-unknown}"
}

vpn_kernel_short_badge() {
    local dp
    dp=$(vpn_active_datapath_mode)
    case "$dp" in
        kernel)
            printf '%b' "${GREEN}kmod${NC}"
            ;;
        userspace)
            if vpn_is_kernel_module_loaded; then
                printf '%b' "${YELLOW}go (нужен рестарт VPN)${NC}"
            else
                printf '%b' "${YELLOW}userspace${NC}"
            fi
            ;;
        *)
            if vpn_is_kernel_module_loaded; then
                printf '%b' "${GREEN}kmod загружен${NC}"
            else
                printf '%b' "${YELLOW}не установлен${NC}"
            fi
            ;;
    esac
}

vpn_datapath_summary_line() {
    local dp ver
    dp=$(vpn_active_datapath_mode)
    ver=$(vpn_kernel_module_version)
    case "$dp" in
        kernel)
            printf '%b' "${GREEN}kernel space (amneziawg.ko${ver:+, ${ver}})${NC}"
            ;;
        userspace)
            if vpn_is_kernel_module_loaded; then
                printf '%b' "${YELLOW}userspace (модуль загружен — перезапустите VPN для перехода в ядро)${NC}"
            else
                printf '%b' "${YELLOW}userspace (amneziawg-go, без DKMS)${NC}"
            fi
            ;;
        idle)
            if vpn_is_kernel_module_loaded; then
                printf '%b' "${GREEN}готов kernel space (${ver:-amneziawg.ko})${NC}, туннелей пока нет"
            else
                printf '%b' "${YELLOW}userspace (amneziawg-go)${NC}, туннелей пока нет"
            fi
            ;;
        *)
            if vpn_is_kernel_module_loaded; then
                printf '%b' "${CYAN}модуль ядра загружен (${ver:-amneziawg.ko})${NC}"
            else
                printf '%b' "${YELLOW}userspace (DKMS не установлен)${NC}"
            fi
            ;;
    esac
}

_vpn_prepare_apt_locks() {
    if command -v systemctl &>/dev/null; then
        local svc state start_mono now_mono
        for svc in apt-daily.service apt-daily-upgrade.service; do
            state=$(systemctl show -p ActiveState --value "$svc" 2>/dev/null || true)
            if [[ "$state" == "activating" ]]; then
                start_mono=$(systemctl show -p ExecMainStartTimestampMonotonic --value "$svc" 2>/dev/null || echo "0")
                now_mono=$(awk '{printf "%.0f", $1 * 1000000}' /proc/uptime 2>/dev/null || echo "0")
                # Если фоновый apt-daily завис дольше 10 минут (600 млн мкс), аккуратно снимаем только update
                if [[ "$svc" == "apt-daily.service" && "$start_mono" =~ ^[0-9]+$ && "$now_mono" =~ ^[0-9]+$ ]] \
                    && (( start_mono > 0 && (now_mono - start_mono) > 600000000 )); then
                    log_warn "Обнаружен зависший фоновый ${svc} (>10 мин) — останавливаю его для освобождения APT lock..."
                    systemctl stop "$svc" >/dev/null 2>&1 || systemctl kill --kill-who=all "$svc" >/dev/null 2>&1 || true
                    sleep 1
                fi
            fi
        done
    fi

    if command -v fuser &>/dev/null; then
        local waited=0
        while fuser /var/lib/apt/lists/lock /var/lib/dpkg/lock-frontend /var/lib/dpkg/lock >/dev/null 2>&1; do
            if (( waited == 0 )); then
                log_info "Ожидаю завершения фонового процесса APT/dpkg..."
            fi
            sleep 2
            waited=$((waited + 2))
            if (( waited >= 180 )); then
                log_warn "Фоновый процесс APT удерживает блокировку дольше 180с."
                break
            fi
        done
    fi
}

_vpn_setup_amnezia_apt_repo() {
    if grep -Rqs "ppa.launchpadcontent.net/amnezia/ppa" /etc/apt/sources.list /etc/apt/sources.list.d/ 2>/dev/null; then
        log_info "Репозиторий Amnezia PPA уже подключён."
        return 0
    fi

    local os_id="" codename="" ver_id=""
    if [[ -f /etc/os-release ]]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        os_id="${ID:-}"
        codename="${VERSION_CODENAME:-}"
        ver_id="${VERSION_ID:-}"
    fi

    local suite="noble"
    if [[ "$os_id" == "ubuntu" && -n "$codename" ]]; then
        if curl -fsSLI --max-time 8 "https://ppa.launchpadcontent.net/amnezia/ppa/ubuntu/dists/${codename}/Release" >/dev/null 2>&1; then
            suite="$codename"
        else
            suite="noble"
        fi
    elif [[ "$os_id" == "debian" ]]; then
        local major="${ver_id%%.*}"
        if [[ "$major" =~ ^[0-9]+$ ]] && (( major <= 12 )); then
            suite="jammy"
        else
            suite="noble"
        fi
    fi

    mkdir -p /etc/apt/keyrings
    local key_file="/etc/apt/keyrings/amnezia.asc"
    local key_fp="0x75C9DD72C799870E310542E24166F2C257290828"

    log_info "Добавляю официальный GPG-ключ и репозиторий Amnezia PPA (suite: ${suite})..."
    if curl -fsSL --max-time 15 "https://keyserver.ubuntu.com/pks/lookup?op=get&search=${key_fp}" -o "$key_file" \
        && grep -q "BEGIN PGP PUBLIC KEY BLOCK" "$key_file" 2>/dev/null; then
        chmod 644 "$key_file"
        cat > /etc/apt/sources.list.d/amnezia-kaskad.list <<EOF
deb [signed-by=${key_file}] https://ppa.launchpadcontent.net/amnezia/ppa/ubuntu ${suite} main
EOF
        return 0
    fi

    rm -f "$key_file"
    if [[ "$os_id" == "ubuntu" ]]; then
        log_warn "Прямая загрузка ключа с keyserver не удалась, пробую через add-apt-repository..."
        export DEBIAN_FRONTEND=noninteractive
        apt-get -o DPkg::Lock::Timeout=120 update -qq >/dev/null
        apt-get -o DPkg::Lock::Timeout=120 install -y -qq software-properties-common gnupg >/dev/null
        add-apt-repository -y ppa:amnezia/ppa >/dev/null
        return 0
    fi

    return 1
}

# Безопасная проверка совместимости загруженного модуля ядра с живыми конфигами сервера
# ДО перезапуска рабочего контейнера VPN (не трогает рабочий интерфейс и порт)
vpn_probe_kernel_compat() {
    vpn_is_kernel_module_loaded || return 1
    if ! vpn_is_running; then
        return 0
    fi

    docker exec "$KASKAD_AWG_CONTAINER" sh -c '
        set -e
        confs=$(ls /etc/amnezia/amneziawg/*.conf 2>/dev/null || true)
        [ -z "$confs" ] && exit 0

        cleanup() {
            ip link del kaskadprobe0 2>/dev/null || true
            rm -f /tmp/kaskadprobe0.conf 2>/dev/null || true
        }
        trap cleanup EXIT INT TERM

        for cfg in $confs; do
            cleanup
            ip link add kaskadprobe0 type amneziawg
            # Оставляем секцию [Interface] со всеми обфускационными ключами 2.0/3.0/3.1,
            # убирая только директивы awg-quick и ListenPort, чтобы не занимать боевой UDP-порт
            awg-quick strip "$cfg" | sed -E "/^\[Peer\]/,\$d; /^[[:space:]]*ListenPort[[:space:]]*=/d" > /tmp/kaskadprobe0.conf
            awg setconf kaskadprobe0 /tmp/kaskadprobe0.conf
            cleanup
        done
    '
}

_vpn_rollback_to_userspace() {
    log_warn "Выполняю автоматический откат на userspace (amneziawg-go), чтобы сохранить работу VPN..."
    rm -f /etc/modules-load.d/amneziawg.conf
    if vpn_is_installed; then
        (cd "$VPN_RUNTIME_DIR" && docker_compose_cmd stop) >/dev/null 2>&1 || true
    fi
    modprobe -r amneziawg >/dev/null 2>&1 || true
    if vpn_is_installed; then
        (cd "$VPN_RUNTIME_DIR" && docker_compose_cmd up -d) >/dev/null 2>&1 || true
        sleep 2
        if declare -F routing_reapply_if_enabled &>/dev/null; then
            routing_reapply_if_enabled || true
        fi
    fi
}

vpn_switch_container_to_kernel() {
    if ! vpn_is_installed || ! vpn_is_running; then
        return 0
    fi

    local had_confs=0
    if docker exec "$KASKAD_AWG_CONTAINER" sh -c 'ls /etc/amnezia/amneziawg/*.conf >/dev/null 2>&1'; then
        had_confs=1
    fi

    log_info "Плавно перезапускаю контейнер ${KASKAD_AWG_CONTAINER} для перехода на ядерный драйвер..."
    (cd "$VPN_RUNTIME_DIR" && docker_compose_cmd restart)

    local attempt=0 dp="unknown"
    while (( attempt < 24 )); do
        sleep 0.5
        if vpn_is_running; then
            dp=$(vpn_active_datapath_mode)
            if [[ "$had_confs" -eq 0 && "$dp" != "stopped" ]]; then
                break
            fi
            if [[ "$dp" == "kernel" ]]; then
                break
            fi
        fi
        attempt=$((attempt + 1))
    done

    if declare -F routing_reapply_if_enabled &>/dev/null; then
        routing_reapply_if_enabled || true
    fi

    if [[ "$had_confs" -eq 1 && "$dp" != "kernel" ]]; then
        log_error "Туннель не перешёл в режим kernel (текущий статус: ${dp})."
        _vpn_rollback_to_userspace
        return 1
    fi

    return 0
}

vpn_install_kernel_module() {
    local auto_yes=0 no_restart=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -y|--yes)        auto_yes=1; shift ;;
            --no-restart)    no_restart=1; shift ;;
            *) die "Неизвестный параметр vpn install-kernel: $1 (доступно: --yes, --no-restart)" ;;
        esac
    done

    local virt kver
    virt=$(vpn_detect_virt)
    kver=$(uname -r)

    log_info "Проверка окружения: ядро=${kver}, виртуализация=${virt}"
    if ! vpn_virt_supports_dkms; then
        die "Обнаружена контейнерная виртуализация (${virt}). Установка собственных модулей ядра DKMS недоступна на уровне хостера — VPN продолжит штатно работать через userspace (amneziawg-go)."
    fi

    ensure_base_packages
    ensure_kernel_panic_timeout 10
    log_ok "Страховка sysctl активирована: kernel.panic=$(sysctl -n kernel.panic 2>/dev/null || echo 10)s"

    export DEBIAN_FRONTEND=noninteractive
    _vpn_prepare_apt_locks
    local apt_opts=(-o DPkg::Lock::Timeout=120 -o Acquire::http::Timeout=30 -o Acquire::https::Timeout=30)
    log_info "Обновляю индекс пакетов APT (ожидание фоновых блокировок до 120с при необходимости)..."
    apt-get "${apt_opts[@]}" update -qq >/dev/null || die "Не удалось выполнить apt-get update."

    if [[ ! -d "/lib/modules/${kver}/build" ]]; then
        log_info "Устанавливаю заголовочные файлы текущего ядра (linux-headers-${kver})..."
        if ! apt-get "${apt_opts[@]}" install -y -qq "linux-headers-${kver}" >/dev/null 2>&1; then
            log_error "Не удалось установить пакет linux-headers-${kver}."
            log_warn "Если ядро системы недавно обновлялось, перезагрузите сервер (reboot), чтобы загрузиться в актуальное ядро, и повторите команду."
            return 1
        fi
    fi

    if [[ ! -d "/lib/modules/${kver}/build" ]]; then
        die "Каталог /lib/modules/${kver}/build отсутствует даже после установки заголовков. Компиляция DKMS невозможна."
    fi

    _vpn_setup_amnezia_apt_repo || die "Не удалось подключить репозиторий Amnezia PPA."

    log_info "Устанавливаю dkms, компилятор и собираю модуль amneziawg-dkms (обычно 20–45 сек)..."
    _vpn_prepare_apt_locks
    apt-get "${apt_opts[@]}" update -qq >/dev/null || die "Не удалось обновить индекс APT после подключения PPA."
    if ! apt-get "${apt_opts[@]}" install -y dkms build-essential amneziawg-dkms; then
        die "Ошибка при установке/сборке пакета amneziawg-dkms. Текущий VPN в Docker не затронут."
    fi

    mkdir -p /etc/modules-load.d
    echo "amneziawg" > /etc/modules-load.d/amneziawg.conf

    if ! modprobe amneziawg; then
        rm -f /etc/modules-load.d/amneziawg.conf
        die "Не удалось загрузить модуль 'modprobe amneziawg'. Текущий VPN в Docker не затронут."
    fi

    log_ok "Модуль ядра amneziawg загружен ($(vpn_kernel_module_version))."

    log_info "Проверяю совместимость модуля ядра с текущей конфигурацией сервера (без остановки VPN)..."
    if ! vpn_probe_kernel_compat; then
        log_error "Загруженный модуль ядра не поддерживает часть параметров текущего серверного конфига AmneziaWG."
        rm -f /etc/modules-load.d/amneziawg.conf
        modprobe -r amneziawg >/dev/null 2>&1 || true
        die "Модуль выгружен, живой VPN-сервер оставлен на userspace (amneziawg-go) без обрыва клиентов."
    fi
    log_ok "Проверка совместимости пройдена успешно."

    if [[ "$no_restart" -eq 1 ]]; then
        log_info "Флаг --no-restart указан: переход контейнера на модуль ядра произойдёт при следующем 'kaskad vpn restart'."
        return 0
    fi

    if vpn_is_running; then
        if [[ "$(vpn_active_datapath_mode)" == "kernel" ]]; then
            log_ok "Контейнер ${KASKAD_AWG_CONTAINER} уже работает в режиме kernel space."
        else
            if [[ "$auto_yes" -eq 0 && "${KASKAD_NONINTERACTIVE:-0}" != "1" ]]; then
                if ! prompt_yes_no "Перезапустить контейнер VPN сейчас (~1–2 сек), чтобы переключить трафик на модуль ядра?" "y"; then
                    log_info "Модуль установлен и загружен. Для активации позже выполните: kaskad vpn restart"
                    return 0
                fi
            fi
            vpn_switch_container_to_kernel || die "Переход на kernel mode завершился с откатом на userspace."
            log_ok "Трафик AmneziaWG успешно переведён в ядро Linux (amneziawg.ko)!"
        fi
    else
        log_ok "Модуль ядра готов и будет автоматически использован при запуске контейнера VPN."
    fi
}

vpn_remove_kernel_module() {
    local auto_yes=0
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -y|--yes) auto_yes=1; shift ;;
            *) die "Неизвестный параметр vpn remove-kernel: $1" ;;
        esac
    done

    if [[ "$auto_yes" -eq 0 && "${KASKAD_NONINTERACTIVE:-0}" != "1" ]]; then
        prompt_yes_no "Выгрузить и удалить DKMS-модуль amneziawg (вернуть VPN на userspace amneziawg-go)?" "n" || return 0
    fi

    rm -f /etc/modules-load.d/amneziawg.conf
    local was_running=0
    vpn_is_running && was_running=1

    if [[ "$was_running" -eq 1 ]]; then
        log_info "Временно останавливаю контейнер ${KASKAD_AWG_CONTAINER} для освобождения модуля ядра..."
        (cd "$VPN_RUNTIME_DIR" && docker_compose_cmd stop)
    fi

    modprobe -r amneziawg >/dev/null 2>&1 || true

    if dpkg -s amneziawg-dkms &>/dev/null; then
        log_info "Удаляю пакет amneziawg-dkms..."
        export DEBIAN_FRONTEND=noninteractive
        apt-get remove --purge -y -qq amneziawg-dkms >/dev/null || true
    fi

    if [[ "$was_running" -eq 1 ]]; then
        log_info "Запускаю контейнер ${KASKAD_AWG_CONTAINER} в режиме userspace..."
        (cd "$VPN_RUNTIME_DIR" && docker_compose_cmd up -d)
        sleep 2
        if declare -F routing_reapply_if_enabled &>/dev/null; then
            routing_reapply_if_enabled || true
        fi
    fi

    log_ok "Модуль ядра amneziawg отключён, VPN работает в режиме userspace (amneziawg-go)."
}

vpn_kernel_status() {
    local virt kver kpanic mod_loaded="нет" mod_ver="-" autoload="нет"
    virt=$(vpn_detect_virt)
    kver=$(uname -r)
    kpanic=$(sysctl -n kernel.panic 2>/dev/null || echo "0")
    if vpn_is_kernel_module_loaded; then
        mod_loaded="${GREEN}да${NC}"
        mod_ver=$(vpn_kernel_module_version)
    else
        mod_loaded="${YELLOW}нет${NC}"
    fi
    [[ -f /etc/modules-load.d/amneziawg.conf ]] && autoload="${GREEN}да (/etc/modules-load.d/amneziawg.conf)${NC}" || autoload="${YELLOW}нет${NC}"

    echo -e "${CYAN}--- Статус ускорения ядра AmneziaWG (DKMS) ---${NC}"
    echo -e "  Ядро хоста        : ${WHITE}${kver}${NC} (virt: ${CYAN}${virt}${NC})"
    echo -e "  Поддержка DKMS    : $(vpn_virt_supports_dkms && echo -e "${GREEN}поддерживается${NC}" || echo -e "${RED}недоступна (контейнер хостера)${NC}")"
    echo -e "  Модуль в ядре     : ${mod_loaded} (${WHITE}${mod_ver:-—}${NC})"
    echo -e "  Автозагрузка      : ${autoload}"
    echo -e "  kernel.panic      : ${GREEN}${kpanic}s${NC}"
    echo -e "  Активный движок   : $(vpn_datapath_summary_line)"
}

vpn_kernel_menu_interactive() {
    clear
    echo -e "${MAGENTA}╔══════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${MAGENTA}║      Ускорение VPN: ядерный модуль AmneziaWG (DKMS)          ║${NC}"
    echo -e "${MAGENTA}╚══════════════════════════════════════════════════════════════╝${NC}"
    echo ""
    vpn_kernel_status
    echo ""
    echo -e "  1) Установить / Обновить модуль ядра DKMS и переключить VPN в kernel space"
    echo -e "  2) Отключить и удалить модуль DKMS (вернуться на userspace amneziawg-go)"
    echo -e "  0) Назад"
    echo -e "──────────────────────────────────────────────────────────────"
    local ch=""
    read -rp "Ваш выбор: " ch
    case "$ch" in
        1)
            echo ""
            vpn_install_kernel_module || true
            pause_enter
            ;;
        2)
            echo ""
            vpn_remove_kernel_module || true
            pause_enter
            ;;
        *) ;;
    esac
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
    echo -e "  Движок туннеля    : $(vpn_datapath_summary_line)"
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
        echo -e "  9) Ускорение CPU: модуль ядра AmneziaWG DKMS (движок: $(vpn_kernel_short_badge))"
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
            9) vpn_kernel_menu_interactive ;;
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
        install-kernel|kernel-install|dkms)
            vpn_install_kernel_module "$@"
            ;;
        remove-kernel|kernel-remove|uninstall-kernel)
            vpn_remove_kernel_module "$@"
            ;;
        kernel-status|kmod-status)
            vpn_kernel_status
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
            if declare -F routing_reapply_if_enabled &>/dev/null; then
                sleep 1
                routing_reapply_if_enabled || true
            fi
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
            die "Неизвестная команда vpn: ${subcmd}. Доступно: menu, install, configure, install-kernel, kernel-status, remove-kernel, apply, status, restart, stop, logs, backup, restore"
            ;;
    esac
}
