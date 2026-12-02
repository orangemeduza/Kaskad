#!/bin/bash
# Модуль маршрутизации трафика VPN-клиентов через S-UI (sing-box) и Cloudflare WARP

KASKAD_ROUTING_WATCH_SERVICE="kaskad-routing-watch.service"
KASKAD_ROUTING_WATCH_PATH="/etc/systemd/system/${KASKAD_ROUTING_WATCH_SERVICE}"

routing_is_installed() {
    [[ -f "${ROUTING_RUNTIME_DIR}/docker-compose.yml" && -f "$ROUTING_ENV_FILE" ]]
}

routing_is_running() {
    command -v docker &>/dev/null || return 1
    docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$KASKAD_SUI_CONTAINER"
}

routing_is_enabled() {
    [[ -f "$ROUTING_ENV_FILE" ]] || return 1
    [[ "$(env_get "$ROUTING_ENV_FILE" "ROUTING_ENABLED" "0")" == "1" ]]
}

routing_list_target_vpn_containers() {
    command -v docker &>/dev/null || return 0
    local running extra_csv p
    running=$(docker ps --format '{{.Names}}' 2>/dev/null || true)
    [[ -z "$running" ]] && return 0

    local candidates=("$KASKAD_AWG_CONTAINER" "amneziawg-ui-app-1" "amnezia-awg2" "amnezia-awg" "amnezia-wireguard")
    extra_csv=$(env_get "$ROUTING_ENV_FILE" "ROUTING_EXTRA_CONTAINERS" "")
    if [[ -n "$extra_csv" ]]; then
        local IFS=','
        for p in $extra_csv; do
            p="${p// /}"
            [[ -n "$p" ]] && candidates+=("$p")
        done
    fi

    local seen_list="" ct
    for ct in "${candidates[@]}"; do
        [[ -z "$ct" ]] && continue
        [[ ",${seen_list}," == *",${ct},"* ]] && continue
        if [[ $'\n'"${running}"$'\n' == *$'\n'"${ct}"$'\n'* ]]; then
            seen_list="${seen_list:+${seen_list},}${ct}"
            printf '%s\n' "$ct"
        fi
    done
}

routing_is_target_vpn_container() {
    local target="$1"
    [[ -z "$target" ]] && return 1
    case "$target" in
        "$KASKAD_AWG_CONTAINER"|amneziawg-ui-app-1|amnezia-awg2|amnezia-awg|amnezia-wireguard) return 0 ;;
    esac
    local extra_csv p IFS=','
    extra_csv=$(env_get "$ROUTING_ENV_FILE" "ROUTING_EXTRA_CONTAINERS" "")
    for p in $extra_csv; do
        [[ "${p// /}" == "$target" ]] && return 0
    done
    return 1
}

routing_is_active_in_awg() {
    command -v docker &>/dev/null || return 1
    local ct rules_out
    while IFS= read -r ct; do
        [[ -z "$ct" ]] && continue
        rules_out=$(docker exec "$ct" ip rule show </dev/null 2>/dev/null || true)
        if [[ "$rules_out" == *"lookup 200"* ]]; then
            return 0
        fi
    done < <(routing_list_target_vpn_containers)
    return 1
}

routing_short_badge() {
    if ! routing_is_installed; then
        echo -e "${YELLOW}не установлен${NC}"
        return 0
    fi
    if ! routing_is_running; then
        echo -e "${RED}S-UI stopped${NC}"
        return 0
    fi
    if routing_is_enabled && routing_is_active_in_awg; then
        echo -e "${GREEN}ON (S-UI + WARP)${NC}"
    elif routing_is_enabled; then
        echo -e "${YELLOW}ожидание VPN${NC}"
    else
        echo -e "${YELLOW}пауза (прямой VPS)${NC}"
    fi
}

routing_normalize_web_path() {
    local p="${1:-/app/}"
    p="/${p#/}"
    p="${p%/}/"
    [[ "$p" == "//" ]] && p="/app/"
    printf '%s' "$p"
}

routing_panel_external_url() {
    local mode port domain web_path pub_ip
    mode=$(env_get "$ROUTING_ENV_FILE" "SUI_WEB_MODE" "local")
    port=$(env_get "$ROUTING_ENV_FILE" "SUI_WEB_PORT" "2095")
    domain=$(env_get "$ROUTING_ENV_FILE" "SUI_WEB_DOMAIN" "")
    web_path=$(routing_normalize_web_path "$(env_get "$ROUTING_ENV_FILE" "SUI_WEB_PATH" "/app/")")
    pub_ip=$(detect_public_ipv4)
    pub_ip="${pub_ip:-<SERVER_IP>}"

    case "$mode" in
        caddy) echo "https://${domain}${web_path}" ;;
        local) echo "http://127.0.0.1:${port}${web_path} (SSH-туннель: ssh -L ${port}:127.0.0.1:${port} root@${pub_ip})" ;;
        *)     echo "http://${pub_ip}:${port}${web_path}" ;;
    esac
}

routing_get_sui_internal_ip() {
    local ip=""
    if command -v docker &>/dev/null && routing_is_running; then
        ip=$(docker inspect -f "{{with index .NetworkSettings.Networks \"${KASKAD_DOCKER_NET}\"}}{{.IPAddress}}{{end}}" "$KASKAD_SUI_CONTAINER" 2>/dev/null | tr -d '[:space:]' || true)
    fi
    if [[ -z "$ip" ]]; then
        ip=$(kaskad_get_awgnet_ip 20)
    fi
    printf '%s' "$ip"
}

routing_internal_api_url() {
    local sui_ip web_path
    sui_ip=$(routing_get_sui_internal_ip)
    web_path=$(routing_normalize_web_path "$(env_get "$ROUTING_ENV_FILE" "SUI_WEB_PATH" "/app/")")
    printf 'http://%s:2095%s' "$sui_ip" "$web_path"
}

routing_ensure_kernel_modules() {
    if command -v modprobe &>/dev/null; then
        local mod
        for mod in tun nft_chain_nat nft_redir nft_tproxy nf_conntrack nfnetlink_queue; do
            modprobe "$mod" 2>/dev/null || true
        done
    fi
}

routing_render_configs() {
    ensure_kaskad_dirs

    local image mode web_port sui_ip=""
    image=$(env_get "$ROUTING_ENV_FILE" "SUI_IMAGE" "alireza7/s-ui:latest")
    mode=$(env_get "$ROUTING_ENV_FILE" "SUI_WEB_MODE" "local")
    web_port=$(env_get "$ROUTING_ENV_FILE" "SUI_WEB_PORT" "2095")

    if kaskad_awgnet_supports_static_ip; then
        sui_ip=$(kaskad_get_awgnet_ip 20)
    fi

    py3_cmd - \
        "${KASKAD_HOME}/templates/routing/docker-compose.yml.tpl" \
        "${ROUTING_RUNTIME_DIR}/docker-compose.yml" \
        "$image" "$mode" "$web_port" "$sui_ip" <<'PY'
import pathlib, sys

tpl_path, out_path, image, mode, web_port, sui_ip = sys.argv[1:7]
tpl = pathlib.Path(tpl_path).read_text(encoding="utf-8")

ports = []
if mode == "public":
    ports.append(f'      - "{web_port}:2095/tcp"')
elif mode == "local":
    ports.append(f'      - "127.0.0.1:{web_port}:2095/tcp"')

ports_block = "    ports:\n" + "\n".join(ports) if ports else ""
sui_ip_block = f"        ipv4_address: {sui_ip}\n" if sui_ip else ""

rendered = (
    tpl.replace("__SUI_IMAGE__", image)
       .replace("__PORTS_BLOCK__", ports_block)
       .replace("__SUI_IP_BLOCK__", sui_ip_block)
)
pathlib.Path(out_path).write_text(rendered, encoding="utf-8", newline="\n")
PY
}

routing_sync_firewall() {
    local prev_mode="${1:-}" prev_port="${2:-}"
    local new_mode new_port
    new_mode=$(env_get "$ROUTING_ENV_FILE" "SUI_WEB_MODE" "local")
    new_port=$(env_get "$ROUTING_ENV_FILE" "SUI_WEB_PORT" "2095")

    if [[ "$prev_mode" == "public" && -n "$prev_port" ]]; then
        if [[ "$new_mode" != "public" || "$prev_port" != "$new_port" ]]; then
            fw_close_port "$prev_port" "tcp"
        fi
    fi

    if [[ "$new_mode" == "public" ]]; then
        fw_open_port "$new_port" "tcp"
    elif [[ "$new_mode" == "caddy" ]]; then
        fw_open_port "80" "tcp"
        fw_open_port "443" "tcp"
        fw_open_port "443" "udp"
    fi

    if fw_is_ufw_active && declare -F ufw_sync_all &>/dev/null; then
        ufw_sync_all
    fi
}

_routing_ensure_container_on_awgnet() {
    local ct="$1"
    local offset="${2:-11}"
    local cur_ip
    cur_ip=$(docker inspect -f "{{with index .NetworkSettings.Networks \"${KASKAD_DOCKER_NET}\"}}{{.IPAddress}}{{end}}" "$ct" 2>/dev/null | tr -d '[:space:]' || true)
    if [[ -n "$cur_ip" ]]; then
        return 0
    fi

    if kaskad_awgnet_supports_static_ip; then
        local target_ip
        target_ip=$(kaskad_get_awgnet_ip "$offset")
        docker network connect --ip "$target_ip" "$KASKAD_DOCKER_NET" "$ct" >/dev/null 2>&1 \
            || docker network connect "$KASKAD_DOCKER_NET" "$ct" >/dev/null 2>&1 || true
    else
        docker network connect "$KASKAD_DOCKER_NET" "$ct" >/dev/null 2>&1 || true
    fi
}

# Применяет правила ip rule / table 200 внутри контейнеров VPN (amneziawg-ui + оригинальная AmneziaVPN amnezia-awg*)
routing_apply_awg_gateway() {
    if ! routing_is_running; then
        log_warn "Контейнер ${KASKAD_SUI_CONTAINER} не запущен — пропускаю заворот трафика для сохранения доступа в сеть."
        return 1
    fi

    local targets=() ct
    while IFS= read -r ct; do
        [[ -n "$ct" ]] && targets+=("$ct")
    done < <(routing_list_target_vpn_containers)

    if [[ ${#targets[@]} -eq 0 ]]; then
        log_warn "Контейнеры VPN сейчас не запущены — заворот трафика применится автоматически при их старте."
        return 0
    fi

    local sui_ip awgnet_subnet
    sui_ip=$(routing_get_sui_internal_ip)
    [[ -z "$sui_ip" ]] && die "Не удалось определить внутренний IP контейнера ${KASKAD_SUI_CONTAINER}."
    awgnet_subnet=$(kaskad_get_awgnet_subnet)

    local offset=11
    for ct in "${targets[@]}"; do
        if [[ "$ct" != "$KASKAD_AWG_CONTAINER" ]]; then
            _routing_ensure_container_on_awgnet "$ct" "$offset"
            offset=$((offset + 1))
        fi

        docker exec -e SUI_IP="$sui_ip" -e AWGNET_SUBNET="$awgnet_subnet" "$ct" sh -eu -c '
            AWG_DEV=$(ip -4 route get "$SUI_IP" 2>/dev/null | awk "{for(i=1;i<=NF;i++) if(\$i==\"dev\") {print \$(i+1); exit}}")
            AWG_DEV="${AWG_DEV:-eth0}"

            while ip rule del pref 100 2>/dev/null; do :; done
            while ip rule del pref 101 2>/dev/null; do :; done
            while ip rule del pref 102 2>/dev/null; do :; done
            ip route flush table 200 2>/dev/null || true

            sysctl -qw net.ipv4.conf.all.rp_filter=0 net.ipv4.conf.default.rp_filter=0 2>/dev/null || true
            for ifc in eth0 eth1 eth2 "$AWG_DEV"; do
                sysctl -qw "net.ipv4.conf.${ifc}.rp_filter=0" "net.ipv4.conf.${ifc}.send_redirects=0" 2>/dev/null || true
            done
            sysctl -qw net.ipv4.conf.all.send_redirects=0 2>/dev/null || true

            ip route replace default via "$SUI_IP" dev "$AWG_DEV" table 200

            # 100: собственный трафик контейнера (внешние UDP пакеты VPN, Web UI) идёт напрямую через шлюз хоста
            ip rule add pref 100 iif lo lookup main
            # 101: локальные подсети (wg_*, awg*, eth*) обслуживаются таблицей main
            ip rule add pref 101 lookup main suppress_prefixlength 0
            # 102: интернет-трафик VPN-клиентов направляется в kaskad-sui (sing-box TUN)
            ip rule add pref 102 lookup 200

            if command -v iptables >/dev/null 2>&1; then
                iptables -C FORWARD -o "$AWG_DEV" -j ACCEPT 2>/dev/null \
                    || iptables -A FORWARD -o "$AWG_DEV" -j ACCEPT 2>/dev/null || true
                iptables -C FORWARD -i "$AWG_DEV" -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null \
                    || iptables -A FORWARD -i "$AWG_DEV" -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || true
                iptables -t nat -C POSTROUTING ! -s "$AWGNET_SUBNET" -o "$AWG_DEV" -j MASQUERADE 2>/dev/null \
                    || iptables -t nat -A POSTROUTING ! -s "$AWGNET_SUBNET" -o "$AWG_DEV" -j MASQUERADE 2>/dev/null || true
                iptables -t mangle -C FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null \
                    || iptables -t mangle -A FORWARD -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --clamp-mss-to-pmtu 2>/dev/null || true
            fi
        '
    done
}

routing_remove_awg_gateway() {
    command -v docker &>/dev/null || return 0
    local ct
    while IFS= read -r ct; do
        [[ -z "$ct" ]] && continue
        docker exec "$ct" sh -c '
            while ip rule del pref 100 2>/dev/null; do :; done
            while ip rule del pref 101 2>/dev/null; do :; done
            while ip rule del pref 102 2>/dev/null; do :; done
            ip route flush table 200 2>/dev/null || true
        ' </dev/null 2>/dev/null || true
    done < <(routing_list_target_vpn_containers)
}

routing_reapply_if_enabled() {
    if routing_is_enabled && routing_is_running; then
        routing_apply_awg_gateway || true
    fi
}

# Восстанавливает outbound/endpoints и политику sing-box, если ядро не running (частый сбой после правок в UI S-UI).
routing_singbox_autorepair_if_needed() {
    routing_is_enabled || return 0
    routing_is_running || return 0

    local api_url cooldown_file now last
    api_url=$(routing_internal_api_url)
    cooldown_file="${KASKAD_RUNTIME}/.routing_singbox_repair_ts"
    now=$(date +%s)
    last="0"
    [[ -f "$cooldown_file" ]] && last=$(cat "$cooldown_file" 2>/dev/null || echo "0")
    if [[ "$((now - last))" -lt 90 ]]; then
        return 0
    fi

    if py3_cmd "${KASKAD_HOME}/lib/routing_provision.py" check-singbox \
        --env-file "$ROUTING_ENV_FILE" \
        --sui-url "$api_url"; then
        return 0
    fi

    log_warn "sing-box не работает — восстанавливаю конфигурацию Kaskad (provision-sui --reset-rules)..."
    echo "$now" >"$cooldown_file" 2>/dev/null || true
    py3_cmd "${KASKAD_HOME}/lib/routing_provision.py" warp-register \
        --env-file "$WARP_GOOGLE_ENV_FILE" >/dev/null 2>&1 || true
    py3_cmd "${KASKAD_HOME}/lib/routing_provision.py" provision-sui \
        --env-file "$ROUTING_ENV_FILE" \
        --warp-google-env-file "$WARP_GOOGLE_ENV_FILE" \
        --sui-url "$api_url" \
        --reset-rules \
        || log_warn "Автовосстановление sing-box не завершилось успешно — см. kaskad routing logs"
    routing_apply_awg_gateway || true
}

routing_provision_sui_cli() {
    routing_is_installed || die "Модуль маршрутизации не установлен."
    routing_is_running || die "Контейнер ${KASKAD_SUI_CONTAINER} не запущен."

    local reset_rules="1"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --no-reset-rules) reset_rules="0"; shift ;;
            *) die "Неизвестный аргумент: $1" ;;
        esac
    done

    local api_url prov_args=()
    api_url=$(routing_internal_api_url)
    [[ "$reset_rules" == "1" ]] && prov_args+=("--reset-rules")

    log_info "Применяю конфигурацию S-UI (выходы WARP + правила Kaskad)..."
    py3_cmd "${KASKAD_HOME}/lib/routing_provision.py" warp-register \
        --env-file "$WARP_GOOGLE_ENV_FILE" >/dev/null 2>&1 || true
    py3_cmd "${KASKAD_HOME}/lib/routing_provision.py" provision-sui \
        --env-file "$ROUTING_ENV_FILE" \
        --warp-google-env-file "$WARP_GOOGLE_ENV_FILE" \
        --sui-url "$api_url" \
        "${prov_args[@]}" || die "Не удалось применить конфигурацию S-UI."

    routing_is_enabled && routing_apply_awg_gateway || true
    log_ok "Конфигурация sing-box в S-UI восстановлена."
}

# Фоновый вотчдог на базе docker events: восстанавливает ip rule при рестарте контейнеров VPN
# и страхует клиентов (fail-open на прямой VPS), если контейнер kaskad-sui остановлен
routing_watch_daemon_loop() {
    routing_reapply_if_enabled || true
    local repair_tick=0

    while true; do
        if ! command -v docker &>/dev/null; then
            sleep 5
            continue
        fi

        repair_tick=$((repair_tick + 1))
        if [[ $((repair_tick % 20)) -eq 0 ]]; then
            routing_singbox_autorepair_if_needed || true
        fi

        while IFS=' ' read -r ev_action ev_name; do
            [[ -z "$ev_action" ]] && continue
            if ! routing_is_enabled; then
                continue
            fi

            if routing_is_target_vpn_container "$ev_name" && [[ "$ev_action" == "start" ]]; then
                sleep 2
                routing_reapply_if_enabled || true
            elif [[ "$ev_name" == "$KASKAD_SUI_CONTAINER" && "$ev_action" == "start" ]]; then
                sleep 2
                routing_reapply_if_enabled || true
            elif [[ "$ev_name" == "$KASKAD_SUI_CONTAINER" && ( "$ev_action" == "die" || "$ev_action" == "stop" ) ]]; then
                local fail_open
                fail_open=$(env_get "$ROUTING_ENV_FILE" "ROUTING_FAIL_OPEN" "1")
                if [[ "$fail_open" == "1" ]]; then
                    sleep 1
                    if ! routing_is_running; then
                        routing_remove_awg_gateway || true
                    fi
                fi
            fi
        done < <(
            docker events \
                --filter "type=container" \
                --filter "event=start" \
                --filter "event=die" \
                --filter "event=stop" \
                --format '{{.Action}} {{.Actor.Attributes.name}}' 2>/dev/null || true
        )
        sleep 3
    done
}

routing_install_watch_service() {
    command -v systemctl &>/dev/null || return 0
    cat > "$KASKAD_ROUTING_WATCH_PATH" <<EOF
[Unit]
Description=Kaskad VPN -> S-UI Routing Gateway Watchdog
After=docker.service
Requires=docker.service

[Service]
Type=simple
ExecStart=/usr/local/bin/kaskad routing watch-daemon
Restart=always
RestartSec=3

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload >/dev/null 2>&1 || true
    systemctl enable --now "$KASKAD_ROUTING_WATCH_SERVICE" >/dev/null 2>&1 || true
}

routing_remove_watch_service() {
    command -v systemctl &>/dev/null || return 0
    systemctl disable --now "$KASKAD_ROUTING_WATCH_SERVICE" >/dev/null 2>&1 || true
}

routing_sync_sui_credentials_and_path() {
    local user pass web_path
    user=$(env_get "$ROUTING_ENV_FILE" "SUI_USER" "admin")
    pass=$(env_get "$ROUTING_ENV_FILE" "SUI_PLAIN_PASSWORD" "")
    web_path=$(routing_normalize_web_path "$(env_get "$ROUTING_ENV_FILE" "SUI_WEB_PATH" "/app/")")

    # Ждём первичной инициализации /app/db/s-ui.db внутри контейнера
    local i
    for ((i = 1; i <= 20; i++)); do
        if docker exec "$KASKAD_SUI_CONTAINER" test -f /app/db/s-ui.db 2>/dev/null; then
            break
        fi
        sleep 1
    done

    docker exec "$KASKAD_SUI_CONTAINER" ./sui setting -port 2095 -path "$web_path" >/dev/null 2>&1 || true
    if [[ -n "$user" && -n "$pass" ]]; then
        docker exec "$KASKAD_SUI_CONTAINER" ./sui admin -username "$user" -password "$pass" >/dev/null 2>&1 || true
    fi

    (
        cd "$ROUTING_RUNTIME_DIR"
        docker_compose_cmd restart sui >/dev/null 2>&1 || docker_compose_cmd up -d
    )
}

routing_apply() {
    local reset_rules="${1:-0}"
    ensure_base_packages
    enable_forwarding_and_bbr
    routing_ensure_kernel_modules
    ensure_docker

    local subnet
    subnet=$(env_get "$VPN_ENV_FILE" "AWG_DOCKER_SUBNET" "172.28.200.0/24")
    ensure_shared_docker_resources "$subnet"
    ensure_sui_docker_volumes

    adguard_apply
    adguard_stop_if_disabled

    routing_render_configs

    log_info "Запускаю контейнер маршрутизации S-UI (${KASKAD_SUI_CONTAINER})..."
    (
        cd "$ROUTING_RUNTIME_DIR"
        docker_compose_cmd up -d --remove-orphans
    )

    log_info "Синхронизирую учётные данные администратора и путь панели S-UI..."
    routing_sync_sui_credentials_and_path

    local api_url prov_args=()
    api_url=$(routing_internal_api_url)
    [[ "$reset_rules" == "1" ]] && prov_args+=("--reset-rules")

    log_info "Настраиваю Cloudflare WARP (warp-out + warp-google), выходы и правила маршрутизации в S-UI..."
    py3_cmd "${KASKAD_HOME}/lib/routing_provision.py" warp-register \
        --env-file "$WARP_GOOGLE_ENV_FILE" >/dev/null 2>&1 || true
    py3_cmd "${KASKAD_HOME}/lib/routing_provision.py" provision-sui \
        --env-file "$ROUTING_ENV_FILE" \
        --warp-google-env-file "$WARP_GOOGLE_ENV_FILE" \
        --sui-url "$api_url" \
        "${prov_args[@]}"

    # Если S-UI использует Caddy (или перестал использовать Caddy), синхронизируем стек VPN/Caddy
    if vpn_is_installed; then
        vpn_render_configs
        (cd "$VPN_RUNTIME_DIR" && docker_compose_cmd up -d --remove-orphans) >/dev/null 2>&1 || true
    fi

    if routing_is_enabled; then
        routing_install_watch_service
        routing_apply_awg_gateway
        log_ok "Маршрутизация трафика клиентов AmneziaWG через S-UI активна!"
    else
        routing_remove_awg_gateway
        log_info "Контейнер S-UI готов, но перехват трафика VPN сейчас отключён (включить: kaskad routing enable)."
    fi
}

routing_enable_cmd() {
    routing_is_installed || die "Модуль маршрутизации ещё не настроен. Выполните: kaskad routing install"
    if ! routing_is_running; then
        (cd "$ROUTING_RUNTIME_DIR" && docker_compose_cmd up -d)
        sleep 2
    fi
    env_set "$ROUTING_ENV_FILE" "ROUTING_ENABLED" "1"
    routing_install_watch_service
    routing_apply_awg_gateway
    log_ok "Перехват VPN активен (Gemini -> warp-google, Google/ru -> WARP, остальное -> IP VPS; см. routing install --reset-rules)."
}

routing_disable_cmd() {
    [[ -f "$ROUTING_ENV_FILE" ]] && env_set "$ROUTING_ENV_FILE" "ROUTING_ENABLED" "0"
    routing_remove_watch_service
    routing_remove_awg_gateway
    log_ok "Перехват трафика отключён — все клиенты VPN теперь идут напрямую через IP этого VPS (без разрыва сессий)."
}

routing_set_proxy_cli() {
    routing_is_installed || die "Сначала установите модуль маршрутизации: kaskad routing install"
    local uri="${1:-}"
    [[ -z "$uri" ]] && die "Использование: kaskad routing set-proxy <URI прокси или 'off'>"

    local api_url
    api_url=$(routing_internal_api_url)

    if [[ "$uri" == "off" || "$uri" == "none" || "$uri" == "clear" ]]; then
        env_set "$ROUTING_ENV_FILE" "AI_PROXY_URI" ""
        py3_cmd "${KASKAD_HOME}/lib/routing_provision.py" provision-sui \
            --env-file "$ROUTING_ENV_FILE" \
            --warp-google-env-file "$WARP_GOOGLE_ENV_FILE" \
            --sui-url "$api_url" \
            --clear-proxy
        log_ok "Внешний прокси proxy-ai удалён (трафик ИИ переведён на $(env_get "$ROUTING_ENV_FILE" "AI_FALLBACK_OUTBOUND" "warp-out"))."
        return 0
    fi

    # Предварительная валидация ссылки до записи в env
    py3_cmd "${KASKAD_HOME}/lib/routing_provision.py" parse-proxy --uri "$uri" >/dev/null \
        || die "Не удалось распознать ссылку прокси. Поддерживаются: vless://, socks5://, http://, ss://, trojan://, hy2://, vmess://"

    env_set "$ROUTING_ENV_FILE" "AI_PROXY_URI" "$uri"
    py3_cmd "${KASKAD_HOME}/lib/routing_provision.py" provision-sui \
        --env-file "$ROUTING_ENV_FILE" \
        --warp-google-env-file "$WARP_GOOGLE_ENV_FILE" \
        --sui-url "$api_url"
    log_ok "Прокси для нейросетей (proxy-ai) обновлён в S-UI и применён к ядру sing-box."
}

routing_warp_regen_cli() {
    ensure_kaskad_dirs
    local license_key=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --license|-l) license_key="$2"; shift 2 ;;
            *) die "Неизвестный аргумент warp-regen: $1" ;;
        esac
    done

    py3_cmd "${KASKAD_HOME}/lib/routing_provision.py" warp-register \
        --env-file "$ROUTING_ENV_FILE" \
        --force \
        ${license_key:+--license "$license_key"}

    if routing_is_installed && routing_is_running; then
        local api_url
        api_url=$(routing_internal_api_url)
        py3_cmd "${KASKAD_HOME}/lib/routing_provision.py" provision-sui \
            --env-file "$ROUTING_ENV_FILE" \
            --warp-google-env-file "$WARP_GOOGLE_ENV_FILE" \
            --sui-url "$api_url"
    fi
}

routing_test_gemini_cli() {
    routing_is_installed || die "Модуль маршрутизации не установлен."
    routing_is_running || die "Контейнер ${KASKAD_SUI_CONTAINER} не запущен."
    routing_is_enabled || log_warn "Перехват VPN выключен — table 200 может быть пустой; включите: kaskad routing enable"
    vpn_is_installed || die "VPN (AmneziaWG UI) не установлен — некуда слать трафик как у клиентов."
    command -v docker &>/dev/null || die "docker не найден."
    docker ps --format '{{.Names}}' | grep -qx "${KASKAD_AWG_CONTAINER}" \
        || die "Контейнер ${KASKAD_AWG_CONTAINER} не запущен."

    local api_url
    api_url=$(routing_internal_api_url)

    echo ""
    py3_cmd "${KASKAD_HOME}/lib/routing_provision.py" test-gemini-regions \
        --awg-container "${KASKAD_AWG_CONTAINER}" \
        --env-file "$ROUTING_ENV_FILE" \
        --warp-google-env-file "$WARP_GOOGLE_ENV_FILE" \
        --sui-url "$api_url" \
        "$@"
}

routing_test_cli() {
    routing_is_installed || die "Модуль маршрутизации не установлен."
    routing_is_running || die "Контейнер ${KASKAD_SUI_CONTAINER} не запущен."

    local pub_ip api_url
    pub_ip=$(detect_public_ipv4)
    api_url=$(routing_internal_api_url)

    echo -e "${CYAN}--- Проверка выходных каналов маршрутизации (S-UI / sing-box) ---${NC}"
    echo -e "  Прямой IP хоста VPS : ${GREEN}${pub_ip:-не определён}${NC}"
    echo -e "  Статус перехвата AWG: $(routing_is_active_in_awg && echo -e "${GREEN}активен (lookup 200)${NC}" || echo -e "${YELLOW}выключен${NC}")"
    echo ""
    log_info "Тестирую выходы через ядро S-UI (cloudflare.com/cdn-cgi/trace)..."
    py3_cmd "${KASKAD_HOME}/lib/routing_provision.py" test-outbounds \
        --env-file "$ROUTING_ENV_FILE" \
        --sui-url "$api_url"
}

routing_configure_interactive() {
    clear
    echo -e "${MAGENTA}╔══════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${MAGENTA}║    Настройка маршрутизации VPN: S-UI (sing-box) + WARP       ║${NC}"
    echo -e "${MAGENTA}╚══════════════════════════════════════════════════════════════╝${NC}"
    echo ""

    ensure_base_packages
    ensure_kaskad_dirs

    if ! vpn_is_installed; then
        log_warn "Модуль VPN (AmneziaWG UI) ещё не установлен на этом сервере."
        echo -e "  Вы можете настроить S-UI сейчас, но для маршрутизации клиентов также потребуется 'kaskad vpn install'."
        echo ""
    fi

    local prev_image prev_mode prev_port prev_domain prev_path prev_user prev_pass prev_warp_lic prev_proxy prev_ai_fb
    prev_image=$(env_get "$ROUTING_ENV_FILE" "SUI_IMAGE" "alireza7/s-ui:latest")
    prev_mode=$(env_get "$ROUTING_ENV_FILE" "SUI_WEB_MODE" "local")
    prev_port=$(env_get "$ROUTING_ENV_FILE" "SUI_WEB_PORT" "2095")
    prev_domain=$(env_get "$ROUTING_ENV_FILE" "SUI_WEB_DOMAIN" "$(env_get "$VPN_ENV_FILE" "WEB_UI_DOMAIN" "")")
    prev_path=$(env_get "$ROUTING_ENV_FILE" "SUI_WEB_PATH" "/app/")
    prev_user=$(env_get "$ROUTING_ENV_FILE" "SUI_USER" "$(env_get "$VPN_ENV_FILE" "WEB_UI_USER" "admin")")
    prev_pass=$(env_get "$ROUTING_ENV_FILE" "SUI_PLAIN_PASSWORD" "$(env_get "$VPN_ENV_FILE" "WEB_UI_PLAIN_PASSWORD" "")")
    prev_warp_lic=$(env_get "$ROUTING_ENV_FILE" "WARP_LICENSE_KEY" "")
    prev_proxy=$(env_get "$ROUTING_ENV_FILE" "AI_PROXY_URI" "")
    prev_ai_fb=$(env_get "$ROUTING_ENV_FILE" "AI_FALLBACK_OUTBOUND" "warp-out")

    # 1. Режим публикации панели S-UI
    echo -e "${CYAN}Режим доступа к веб-панели маршрутизации S-UI:${NC}"
    echo -e "  1) ${YELLOW}local${NC}  — только 127.0.0.1:<PORT> через SSH-туннель (рекомендуется для безопасности)"
    echo -e "  2) ${GREEN}public${NC} — открытый TCP-порт 0.0.0.0:<PORT> (HTTP)"
    echo -e "  3) ${CYAN}caddy${NC}  — авто-HTTPS через Caddy по домену (можно указать тот же домен, что у VPN, или отдельный)"

    local def_m="1"
    [[ "$prev_mode" == "public" ]] && def_m="2"
    [[ "$prev_mode" == "caddy" ]] && def_m="3"

    local m_choice="" mode="$prev_mode"
    while true; do
        prompt_input m_choice "Выберите режим (1/2/3)" "$def_m"
        case "$m_choice" in
            1|local)  mode="local";  break ;;
            2|public) mode="public"; break ;;
            3|caddy)  mode="caddy";  break ;;
            *) log_error "Введите 1, 2 или 3." ;;
        esac
    done

    local web_port="$prev_port" domain="$prev_domain"
    if [[ "$mode" == "caddy" ]]; then
        while true; do
            prompt_input domain "Домен для S-UI (A-запись на этот VPS)" "$prev_domain"
            [[ -n "$domain" && "$domain" == *.* ]] && break
            log_error "Укажите корректный домен."
        done
    else
        while true; do
            prompt_input web_port "TCP-порт веб-панели S-UI" "$prev_port"
            is_valid_port "$web_port" && break
            log_error "Порт должен быть числом 1..65535."
        done
    fi

    local web_path=""
    prompt_input web_path "URL-префикс панели S-UI" "$prev_path"
    web_path=$(routing_normalize_web_path "$web_path")

    # 2. Учётные данные S-UI
    echo ""
    local user="" plain_pass=""
    while true; do
        prompt_input user "Логин администратора S-UI" "$prev_user"
        [[ -n "$user" ]] && break
    done
    prompt_secret plain_pass "Пароль администратора S-UI" "$prev_pass"

    # 3. Нативный Cloudflare WARP (для сайтов .ru / .рф / банков / госуслуг)
    echo ""
    echo -e "${CYAN}--- Cloudflare WARP (нативный WireGuard-клиент внутри sing-box) ---${NC}"
    local warp_lic=""
    read -rp "Ключ лицензии WARP+ [Enter — бесплатный WARP${prev_warp_lic:+, сейчас задан ключ}]: " warp_lic
    warp_lic="${warp_lic:-$prev_warp_lic}"

    # 4. Прокси для нейросетей (ChatGPT, Claude, Gemini, Perplexity, Grok и др.)
    echo ""
    echo -e "${CYAN}--- Внешний прокси proxy-ai (OpenAI / Claude / Perplexity, не Gemini) ---${NC}"
    echo -e "  Gemini идёт через отдельный WARP warp-google; поддерживаются: ${WHITE}vless://, socks5://, http://, ss://, trojan://, hy2://, vmess://${NC}"
    echo -e "  (Пусто / 'none' — только Gemini/Google/WARP-шаблон без proxy-ai)"
    local ai_proxy="" ai_fallback="$prev_ai_fb"
    prompt_input ai_proxy "Ссылка прокси для нейросетей" "${prev_proxy:-none}"
    if [[ "$ai_proxy" == "none" || "$ai_proxy" == "off" || -z "$ai_proxy" ]]; then
        ai_proxy=""
        local fb_choice=""
        prompt_input fb_choice "Куда направлять нейросети, пока внешний прокси не указан? (1 = через WARP, 2 = напрямую с VPS)" "1"
        [[ "$fb_choice" == "2" ]] && ai_fallback="direct" || ai_fallback="warp-out"
    else
        while ! py3_cmd "${KASKAD_HOME}/lib/routing_provision.py" parse-proxy --uri "$ai_proxy" >/dev/null; do
            log_error "Ссылка не распознана. Проверьте формат или введите 'none', чтобы пропустить."
            prompt_input ai_proxy "Ссылка прокси для нейросетей" "none"
            if [[ "$ai_proxy" == "none" || "$ai_proxy" == "off" || -z "$ai_proxy" ]]; then
                ai_proxy=""
                break
            fi
        done
    fi

    adguard_prompt_enable_settings

    local reset_rules="0"
    if routing_is_installed; then
        echo ""
        if prompt_yes_no "Перезаписать правила S-UI шаблоном Kaskad (Gemini->warp-google, Google/ru->WARP, QUIC reject, DoH открыт)?" "n"; then
            reset_rules="1"
        fi
    elif adguard_is_enabled; then
        reset_rules="1"
    fi

    local enable_now="1"
    echo ""
    if ! prompt_yes_no "Сразу включить маршрутизацию трафика клиентов AmneziaWG через S-UI?" "y"; then
        enable_now="0"
    fi

    env_set "$ROUTING_ENV_FILE" "SUI_IMAGE" "$prev_image"
    env_set "$ROUTING_ENV_FILE" "SUI_WEB_MODE" "$mode"
    env_set "$ROUTING_ENV_FILE" "SUI_WEB_PORT" "$web_port"
    env_set "$ROUTING_ENV_FILE" "SUI_WEB_DOMAIN" "$domain"
    env_set "$ROUTING_ENV_FILE" "SUI_WEB_PATH" "$web_path"
    env_set "$ROUTING_ENV_FILE" "SUI_USER" "$user"
    env_set "$ROUTING_ENV_FILE" "SUI_PLAIN_PASSWORD" "$plain_pass"
    env_set "$ROUTING_ENV_FILE" "AI_PROXY_URI" "$ai_proxy"
    env_set "$ROUTING_ENV_FILE" "AI_FALLBACK_OUTBOUND" "$ai_fallback"
    env_set "$ROUTING_ENV_FILE" "ROUTING_ENABLED" "$enable_now"
    env_set "$ROUTING_ENV_FILE" "ROUTING_FAIL_OPEN" "$(env_get "$ROUTING_ENV_FILE" "ROUTING_FAIL_OPEN" "1")"

    log_info "Подготавливаю профиль Cloudflare WARP..."
    py3_cmd "${KASKAD_HOME}/lib/routing_provision.py" warp-register \
        --env-file "$ROUTING_ENV_FILE" \
        ${warp_lic:+--license "$warp_lic"}

    local agh_prev_mode agh_prev_port
    agh_prev_mode=$(env_get "$ROUTING_ENV_FILE" "AGH_WEB_MODE" "local")
    agh_prev_port=$(env_get "$ROUTING_ENV_FILE" "AGH_WEB_PORT" "3080")
    adguard_sync_firewall "$agh_prev_mode" "$agh_prev_port"

    routing_sync_firewall "$prev_mode" "$prev_port"
    routing_apply "$reset_rules"

    echo ""
    routing_print_summary
    pause_enter
}

routing_configure_flags() {
    ensure_base_packages
    ensure_kaskad_dirs

    local prev_mode prev_port
    prev_mode=$(env_get "$ROUTING_ENV_FILE" "SUI_WEB_MODE" "local")
    prev_port=$(env_get "$ROUTING_ENV_FILE" "SUI_WEB_PORT" "2095")

    local mode="$prev_mode"
    local web_port="$prev_port"
    local domain
    domain=$(env_get "$ROUTING_ENV_FILE" "SUI_WEB_DOMAIN" "")
    local web_path
    web_path=$(env_get "$ROUTING_ENV_FILE" "SUI_WEB_PATH" "/app/")
    local user
    user=$(env_get "$ROUTING_ENV_FILE" "SUI_USER" "$(env_get "$VPN_ENV_FILE" "WEB_UI_USER" "admin")")
    local plain_pass
    plain_pass=$(env_get "$ROUTING_ENV_FILE" "SUI_PLAIN_PASSWORD" "$(env_get "$VPN_ENV_FILE" "WEB_UI_PLAIN_PASSWORD" "")")
    local warp_lic
    warp_lic=$(env_get "$ROUTING_ENV_FILE" "WARP_LICENSE_KEY" "")
    local ai_proxy
    ai_proxy=$(env_get "$ROUTING_ENV_FILE" "AI_PROXY_URI" "")
    local ai_fb
    ai_fb=$(env_get "$ROUTING_ENV_FILE" "AI_FALLBACK_OUTBOUND" "warp-out")
    local enable_now
    enable_now=$(env_get "$ROUTING_ENV_FILE" "ROUTING_ENABLED" "1")
    local image
    image=$(env_get "$ROUTING_ENV_FILE" "SUI_IMAGE" "alireza7/s-ui:latest")
    local reset_rules="0"

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --web-mode)     mode="$2"; shift 2 ;;
            --web-port)     web_port="$2"; shift 2 ;;
            --domain)       domain="$2"; shift 2 ;;
            --web-path)     web_path="$2"; shift 2 ;;
            --user)         user="$2"; shift 2 ;;
            --password)     plain_pass="$2"; shift 2 ;;
            --warp-license) warp_lic="$2"; shift 2 ;;
            --ai-proxy)     ai_proxy="$2"; shift 2 ;;
            --ai-fallback)  ai_fb="$2"; shift 2 ;;
            --disable)      enable_now="0"; shift ;;
            --enable)       enable_now="1"; shift ;;
            --reset-rules)  reset_rules="1"; shift ;;
            --adguard)      env_set "$ROUTING_ENV_FILE" "AGH_ENABLED" "1"; env_set "$ROUTING_ENV_FILE" "AGH_RU_DNS" "adguard"; shift ;;
            --no-adguard)   env_set "$ROUTING_ENV_FILE" "AGH_ENABLED" "0"; shift ;;
            --image)        image="$2"; shift 2 ;;
            *) die "Неизвестный параметр routing install: $1" ;;
        esac
    done

    [[ "$mode" != "public" && "$mode" != "local" && "$mode" != "caddy" ]] && die "--web-mode должен быть local, public или caddy."
    if [[ "$mode" == "caddy" ]]; then
        [[ -z "$domain" ]] && die "Для --web-mode caddy укажите --domain <fqdn>."
    else
        is_valid_port "$web_port" || die "Некорректный --web-port: $web_port"
    fi
    web_path=$(routing_normalize_web_path "$web_path")

    if [[ -n "$ai_proxy" ]]; then
        py3_cmd "${KASKAD_HOME}/lib/routing_provision.py" parse-proxy --uri "$ai_proxy" >/dev/null \
            || die "Некорректный --ai-proxy URI."
    fi

    if [[ -z "$plain_pass" ]]; then
        plain_pass=$(generate_password 20)
        log_info "Автоматически сгенерирован пароль S-UI: ${YELLOW}${plain_pass}${NC}"
    fi

    env_set "$ROUTING_ENV_FILE" "SUI_IMAGE" "$image"
    env_set "$ROUTING_ENV_FILE" "SUI_WEB_MODE" "$mode"
    env_set "$ROUTING_ENV_FILE" "SUI_WEB_PORT" "$web_port"
    env_set "$ROUTING_ENV_FILE" "SUI_WEB_DOMAIN" "$domain"
    env_set "$ROUTING_ENV_FILE" "SUI_WEB_PATH" "$web_path"
    env_set "$ROUTING_ENV_FILE" "SUI_USER" "$user"
    env_set "$ROUTING_ENV_FILE" "SUI_PLAIN_PASSWORD" "$plain_pass"
    env_set "$ROUTING_ENV_FILE" "AI_PROXY_URI" "$ai_proxy"
    env_set "$ROUTING_ENV_FILE" "AI_FALLBACK_OUTBOUND" "$ai_fb"
    env_set "$ROUTING_ENV_FILE" "ROUTING_ENABLED" "$enable_now"
    env_set "$ROUTING_ENV_FILE" "ROUTING_FAIL_OPEN" "1"

    if [[ "$(env_get "$ROUTING_ENV_FILE" "AGH_ENABLED" "0")" == "1" ]]; then
        env_set "$ROUTING_ENV_FILE" "AGH_RU_DNS" "$(env_get "$ROUTING_ENV_FILE" "AGH_RU_DNS" "adguard")"
        env_set "$ROUTING_ENV_FILE" "AGH_WEB_MODE" "$(env_get "$ROUTING_ENV_FILE" "AGH_WEB_MODE" "local")"
        env_set "$ROUTING_ENV_FILE" "AGH_WEB_PORT" "$(env_get "$ROUTING_ENV_FILE" "AGH_WEB_PORT" "3080")"
    fi

    py3_cmd "${KASKAD_HOME}/lib/routing_provision.py" warp-register \
        --env-file "$ROUTING_ENV_FILE" \
        ${warp_lic:+--license "$warp_lic"}

    adguard_sync_firewall \
        "$(env_get "$ROUTING_ENV_FILE" "AGH_WEB_MODE" "local")" \
        "$(env_get "$ROUTING_ENV_FILE" "AGH_WEB_PORT" "3080")"
    routing_sync_firewall "$prev_mode" "$prev_port"
    [[ "$(env_get "$ROUTING_ENV_FILE" "AGH_ENABLED" "0")" == "1" && "$reset_rules" != "1" ]] && reset_rules="1"
    routing_apply "$reset_rules"
    routing_print_summary
}

routing_print_summary() {
    if ! routing_is_installed; then
        echo -e "  Маршрутизация S-UI: ${YELLOW}не установлена${NC}"
        return 0
    fi

    local state_str="${RED}остановлен${NC}"
    routing_is_running && state_str="${GREEN}запущен${NC}"

    local hook_str="${YELLOW}выключен (трафик напрямую с VPS)${NC}"
    if routing_is_enabled && routing_is_active_in_awg; then
        local joined_cts="" _ct _rules
        while IFS= read -r _ct; do
            [[ -z "$_ct" ]] && continue
            _rules=$(docker exec "$_ct" ip rule show </dev/null 2>/dev/null || true)
            if [[ "$_rules" == *"lookup 200"* ]]; then
                joined_cts="${joined_cts:+${joined_cts}, }${_ct}"
            fi
        done < <(routing_list_target_vpn_containers)
        hook_str="${GREEN}активен (${joined_cts} -> S-UI)${NC}"
    elif routing_is_enabled; then
        hook_str="${YELLOW}включён, ожидает запуска контейнера VPN${NC}"
    fi

    local mode user pass url warp_v4 warp_type ai_proxy ai_fb ai_desc
    mode=$(env_get "$ROUTING_ENV_FILE" "SUI_WEB_MODE" "local")
    user=$(env_get "$ROUTING_ENV_FILE" "SUI_USER" "admin")
    pass=$(env_get "$ROUTING_ENV_FILE" "SUI_PLAIN_PASSWORD" "(скрыт)")
    url=$(routing_panel_external_url)
    warp_v4=$(env_get "$ROUTING_ENV_FILE" "WARP_ADDRESS_V4" "не создан")
    warp_type=$(env_get "$ROUTING_ENV_FILE" "WARP_ACCOUNT_TYPE" "free")
    ai_proxy=$(env_get "$ROUTING_ENV_FILE" "AI_PROXY_URI" "")
    ai_fb=$(env_get "$ROUTING_ENV_FILE" "AI_FALLBACK_OUTBOUND" "warp-out")

    if [[ -n "$ai_proxy" ]]; then
        local scheme="${ai_proxy%%://*}"
        ai_desc="внешний прокси proxy-ai (${scheme}://...)"
    else
        ai_desc="${ai_fb} (свой прокси не задан)"
    fi

    echo -e "${CYAN}--- Маршрутизация клиентов S-UI (sing-box + WARP) ---${NC}"
    echo -e "  Контейнер S-UI    : ${state_str}"
    echo -e "  Заворот клиентов  : ${hook_str}"
    echo -e "  Режим панели S-UI : ${WHITE}${mode}${NC}"
    echo -e "  URL панели S-UI   : ${GREEN}${url}${NC}"
    echo -e "  Логин / Пароль    : ${YELLOW}${user}${NC} / ${YELLOW}${pass}${NC}"
    echo -e "  Cloudflare WARP   : ${CYAN}${warp_v4}${NC} (${warp_type}) -> сайты .ru / .рф / РФ"
    echo -e "  Маршрут ИИ        : ${CYAN}${ai_desc}${NC}"
    adguard_print_summary
}

routing_menu() {
    while true; do
        clear
        echo -e "${MAGENTA}╔══════════════════════════════════════════════════════════════╗${NC}"
        echo -e "${MAGENTA}║    Маршрутизация трафика VPN: S-UI (sing-box) + WARP         ║${NC}"
        echo -e "${MAGENTA}╚══════════════════════════════════════════════════════════════╝${NC}"
        echo ""
        routing_print_summary
        echo ""
        echo -e "  1) ${GREEN}Установить / Перенастроить S-UI + WARP + базовые правила${NC}"
        echo -e "  2) Включить заворот трафика клиентов AmneziaWG через S-UI"
        echo -e "  3) Отключить заворот трафика (пустить всех клиентов напрямую с VPS)"
        echo -e "  4) Задать / сменить прокси для нейросетей (vless / socks5 / ss / trojan / hy2)"
        echo -e "  5) Перевыпустить аккаунт Cloudflare WARP / привязать ключ WARP+"
        echo -e "  6) Проверить работу выходных каналов (Direct / WARP / Proxy AI)"
        echo -e "  7) ${GREEN}Проверка региона Gemini и YouTube (путь клиента VPN)${NC}"
        echo -e "  8) Перезапустить контейнер S-UI"
        echo -e "  9) Показать последние логи S-UI / sing-box"
        echo -e " 10) ${GREEN}AdGuard Home${NC} (установить / отключить фильтрующий DNS)"
        echo -e "  0) Назад в главное меню"
        echo -e "──────────────────────────────────────────────────────────────"
        local choice=""
        read -rp "Ваш выбор: " choice

        case "$choice" in
            1) routing_configure_interactive ;;
            2)
                routing_is_installed || { log_warn "Сначала выполните установку (пункт 1)."; pause_enter; continue; }
                routing_enable_cmd
                pause_enter
                ;;
            3)
                routing_disable_cmd
                pause_enter
                ;;
            4)
                routing_is_installed || { log_warn "Сначала выполните установку (пункт 1)."; pause_enter; continue; }
                echo ""
                local new_uri=""
                prompt_input new_uri "Вставьте URI прокси (vless://, socks5://, ss://, hy2://...) или 'off' для удаления"
                [[ -n "$new_uri" ]] && routing_set_proxy_cli "$new_uri" || true
                pause_enter
                ;;
            5)
                echo ""
                local lic=""
                read -rp "Лицензионный ключ WARP+ [Enter — бесплатный WARP]: " lic
                if [[ -n "$lic" ]]; then
                    routing_warp_regen_cli --license "$lic"
                else
                    routing_warp_regen_cli
                fi
                pause_enter
                ;;
            6)
                echo ""
                routing_test_cli || true
                pause_enter
                ;;
            7)
                echo ""
                routing_test_gemini_cli || true
                pause_enter
                ;;
            8)
                routing_is_installed || { log_warn "S-UI не установлен."; pause_enter; continue; }
                (cd "$ROUTING_RUNTIME_DIR" && docker_compose_cmd restart)
                sleep 1
                routing_reapply_if_enabled || true
                log_ok "Контейнер S-UI перезапущен."
                pause_enter
                ;;
            9)
                routing_is_installed || { log_warn "S-UI не установлен."; pause_enter; continue; }
                echo ""
                (cd "$ROUTING_RUNTIME_DIR" && docker_compose_cmd logs --tail=60)
                pause_enter
                ;;
            10)
                echo ""
                if adguard_is_enabled && adguard_is_running; then
                    adguard_print_summary
                    echo ""
                    if prompt_yes_no "Отключить AdGuard Home?" "n"; then
                        adguard_disable_cmd
                    else
                        adguard_cli status
                    fi
                elif prompt_yes_no "Установить AdGuard Home (DNS .ru + остальное через фильтр, трафик .ru → WARP)?" "y"; then
                    adguard_install_cmd
                fi
                pause_enter
                ;;
            0) return 0 ;;
            *) ;;
        esac
    done
}

routing_cli() {
    local subcmd="${1:-menu}"
    shift || true

    case "$subcmd" in
        menu)
            routing_menu
            ;;
        install|configure)
            if [[ $# -gt 0 ]]; then
                routing_configure_flags "$@"
            else
                routing_configure_interactive
            fi
            ;;
        apply)
            routing_apply "${1:-0}"
            ;;
        enable|on)
            routing_enable_cmd
            ;;
        disable|off)
            routing_disable_cmd
            ;;
        set-proxy|proxy)
            routing_set_proxy_cli "${1:-}"
            ;;
        warp-regen|warp)
            routing_warp_regen_cli "$@"
            ;;
        test|check)
            routing_test_cli
            ;;
        test-gemini|test-gemini-regions|gemini)
            routing_test_gemini_cli "$@"
            ;;
        status)
            routing_print_summary
            if routing_is_installed && command -v docker &>/dev/null; then
                echo ""
                (cd "$ROUTING_RUNTIME_DIR" && docker_compose_cmd ps) || true
            fi
            ;;
        restart)
            routing_is_installed || die "S-UI не установлен."
            (cd "$ROUTING_RUNTIME_DIR" && docker_compose_cmd restart)
            sleep 1
            routing_reapply_if_enabled || true
            log_ok "S-UI перезапущен."
            ;;
        stop)
            routing_is_installed || die "S-UI не установлен."
            routing_remove_awg_gateway
            (cd "$ROUTING_RUNTIME_DIR" && docker_compose_cmd stop)
            log_ok "Контейнер S-UI остановлен (трафик клиентов переведён напрямую на VPS)."
            ;;
        logs)
            routing_is_installed || die "S-UI не установлен."
            (cd "$ROUTING_RUNTIME_DIR" && docker_compose_cmd logs --tail="${1:-60}")
            ;;
        watch-daemon)
            routing_watch_daemon_loop
            ;;
        provision|repair)
            routing_provision_sui_cli "$@"
            ;;
        *)
            die "Неизвестная команда routing: ${subcmd}. Доступно: menu, install, enable, disable, set-proxy, warp-regen, provision, repair, test, test-gemini, status, restart, stop, logs"
            ;;
    esac
}
