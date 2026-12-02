#!/bin/bash
# AdGuard Home — фильтрующий DNS для VPN-клиентов (интеграция с S-UI / sing-box)

adguard_is_enabled() {
    [[ -f "$ROUTING_ENV_FILE" ]] || return 1
    [[ "$(env_get "$ROUTING_ENV_FILE" "AGH_ENABLED" "0")" == "1" ]]
}

adguard_is_installed() {
    [[ -f "${ADGUARD_RUNTIME_DIR}/docker-compose.yml" ]]
}

adguard_is_running() {
    command -v docker &>/dev/null || return 1
    docker ps --format '{{.Names}}' 2>/dev/null | grep -qx "$KASKAD_ADGUARD_CONTAINER"
}

adguard_get_internal_ip() {
    local ip=""
    if command -v docker &>/dev/null && adguard_is_running; then
        ip=$(docker inspect -f "{{with index .NetworkSettings.Networks \"${KASKAD_DOCKER_NET}\"}}{{.IPAddress}}{{end}}" \
            "$KASKAD_ADGUARD_CONTAINER" 2>/dev/null | tr -d '[:space:]' || true)
    fi
    if [[ -z "$ip" ]]; then
        ip=$(kaskad_get_awgnet_ip "$KASKAD_AGH_IP_OFFSET")
    fi
    printf '%s' "$ip"
}

adguard_panel_external_url() {
    local mode port pub_ip domain
    mode=$(env_get "$ROUTING_ENV_FILE" "AGH_WEB_MODE" "local")
    port=$(env_get "$ROUTING_ENV_FILE" "AGH_WEB_PORT" "3080")
    domain=$(env_get "$ROUTING_ENV_FILE" "AGH_WEB_DOMAIN" "")
    pub_ip=$(detect_public_ipv4)
    pub_ip="${pub_ip:-<SERVER_IP>}"

    case "$mode" in
        caddy) echo "https://${domain}/" ;;
        local) echo "http://127.0.0.1:${port}/ (SSH-туннель: ssh -L ${port}:127.0.0.1:${port} root@${pub_ip})" ;;
        public) echo "http://${pub_ip}:${port}/" ;;
        *) echo "http://127.0.0.1:${port}/" ;;
    esac
}

adguard_render_configs() {
    ensure_kaskad_dirs

    local image mode web_port agh_ip=""
    image=$(env_get "$ROUTING_ENV_FILE" "AGH_IMAGE" "adguard/adguardhome:latest")
    mode=$(env_get "$ROUTING_ENV_FILE" "AGH_WEB_MODE" "local")
    web_port=$(env_get "$ROUTING_ENV_FILE" "AGH_WEB_PORT" "3080")

    if kaskad_awgnet_supports_static_ip; then
        agh_ip=$(kaskad_get_awgnet_ip "$KASKAD_AGH_IP_OFFSET")
    fi

    py3_cmd - \
        "${KASKAD_HOME}/templates/adguard/docker-compose.yml.tpl" \
        "${ADGUARD_RUNTIME_DIR}/docker-compose.yml" \
        "$image" "$mode" "$web_port" "$agh_ip" <<'PY'
import pathlib, sys

tpl_path, out_path, image, mode, web_port, agh_ip = sys.argv[1:7]
tpl = pathlib.Path(tpl_path).read_text(encoding="utf-8")

ports = []
if mode == "public":
    ports.append(f'      - "{web_port}:80/tcp"')
elif mode == "local":
    ports.append(f'      - "127.0.0.1:{web_port}:80/tcp"')

ports_block = "    ports:\n" + "\n".join(ports) if ports else ""
agh_ip_block = f"        ipv4_address: {agh_ip}\n" if agh_ip else ""

rendered = (
    tpl.replace("__AGH_IMAGE__", image)
       .replace("__PORTS_BLOCK__", ports_block)
       .replace("__AGH_IP_BLOCK__", agh_ip_block)
)
pathlib.Path(out_path).write_text(rendered, encoding="utf-8", newline="\n")
PY
}

# Встроенные user_rules (новые установки — из шаблона; существующие — merge в том conf).
adguard_sync_user_rules() {
    adguard_is_enabled || return 0
    command -v docker &>/dev/null || return 0

    local has_conf tmp merged changed="" vol="$KASKAD_ADGUARD_CONF_VOLUME"
    has_conf=$(docker run --rm -v "${vol}:/conf:ro" alpine:3.20 \
        sh -c 'test -f /conf/AdGuardHome.yaml && echo 1 || echo 0' 2>/dev/null || echo "0")
    [[ "$has_conf" == "1" ]] || return 0

    tmp=$(mktemp)
    merged="${tmp}.merged"
    docker run --rm -v "${vol}:/conf:ro" alpine:3.20 cat /conf/AdGuardHome.yaml >"$tmp" 2>/dev/null || {
        rm -f "$tmp"
        return 0
    }

    py3_cmd "${KASKAD_HOME}/lib/adguard_user_rules.py" merge --in "$tmp" --out "$merged" --print-changed \
        | tr -d '[:space:]' >"${tmp}.chg" || {
        rm -f "$tmp" "$merged" "${tmp}.chg"
        return 0
    }
    changed=$(cat "${tmp}.chg" 2>/dev/null || echo "0")

    if [[ "$changed" == "1" ]]; then
        docker run --rm \
            -v "${vol}:/conf" \
            -v "${merged}:/patch/AdGuardHome.yaml:ro" \
            alpine:3.20 sh -c 'cp /patch/AdGuardHome.yaml /conf/AdGuardHome.yaml && chmod 600 /conf/AdGuardHome.yaml'
        log_info "AdGuard Home: применено user rule — блок DNS-SD (*._dns-sd._udp.*.in-addr.arpa)."
        ADGUARD_USER_RULES_CHANGED=1
    fi

    rm -f "$tmp" "$merged" "${tmp}.chg"
}

adguard_seed_conf_if_missing() {
    ensure_adguard_docker_volumes

    local has_conf=0
    has_conf=$(docker run --rm -v "${KASKAD_ADGUARD_CONF_VOLUME}:/conf:ro" alpine:3.20 \
        sh -c 'test -f /conf/AdGuardHome.yaml && echo 1 || echo 0' 2>/dev/null || echo "0")

    if [[ "$has_conf" == "1" ]]; then
        return 0
    fi

    log_info "Инициализирую AdGuardHome.yaml (предустановка фильтров, DNS :53 только в Docker-сети)..."
    docker run --rm \
        -v "${KASKAD_ADGUARD_CONF_VOLUME}:/conf" \
        -v "${KASKAD_HOME}/templates/adguard/AdGuardHome.yaml.tpl:/src/AdGuardHome.yaml:ro" \
        alpine:3.20 sh -c 'cp /src/AdGuardHome.yaml /conf/AdGuardHome.yaml && chmod 600 /conf/AdGuardHome.yaml'
}

adguard_sync_firewall() {
    local prev_mode="${1:-}" prev_port="${2:-}"
    local new_mode new_port
    new_mode=$(env_get "$ROUTING_ENV_FILE" "AGH_WEB_MODE" "local")
    new_port=$(env_get "$ROUTING_ENV_FILE" "AGH_WEB_PORT" "3080")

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

    local doh_enabled
    doh_enabled=$(env_get "$ROUTING_ENV_FILE" "AGH_DOH_ENABLED" "0")
    if [[ "$doh_enabled" == "1" ]]; then
        fw_open_port "853" "tcp"
    fi

    if fw_is_ufw_active && declare -F ufw_sync_all &>/dev/null; then
        ufw_sync_all
    fi
}

adguard_apply() {
    adguard_is_enabled || return 0

    ensure_base_packages
    ensure_docker

    local subnet
    subnet=$(env_get "$VPN_ENV_FILE" "AWG_DOCKER_SUBNET" "172.28.200.0/24")
    ensure_shared_docker_resources "$subnet"
    ensure_adguard_docker_volumes

    adguard_render_configs
    adguard_seed_conf_if_missing
    ADGUARD_USER_RULES_CHANGED=0
    adguard_sync_user_rules

    log_info "Запускаю AdGuard Home (${KASKAD_ADGUARD_CONTAINER})..."
    (
        cd "$ADGUARD_RUNTIME_DIR"
        docker_compose_cmd up -d --remove-orphans
    )

    if [[ "${ADGUARD_USER_RULES_CHANGED:-0}" == "1" ]] && adguard_is_running; then
        (cd "$ADGUARD_RUNTIME_DIR" && docker_compose_cmd restart) >/dev/null 2>&1 || true
    fi

    local ip
    ip=$(adguard_get_internal_ip)
    env_set "$ROUTING_ENV_FILE" "AGH_SERVER" "$ip"
    log_ok "AdGuard Home готов, DNS для sing-box: ${ip}:53 (порт 53 не опубликован наружу)."
}

adguard_stop_if_disabled() {
    if adguard_is_enabled; then
        return 0
    fi
    if adguard_is_installed; then
        (cd "$ADGUARD_RUNTIME_DIR" && docker_compose_cmd stop) >/dev/null 2>&1 || true
    fi
}

adguard_short_badge() {
    if ! adguard_is_enabled; then
        printf '%s' "выкл"
        return 0
    fi
    if adguard_is_running; then
        printf '%s' "ON"
    else
        printf '%s' "stopped"
    fi
}

adguard_print_summary() {
    if ! adguard_is_enabled; then
        echo -e "  AdGuard Home      : ${YELLOW}выключен (AGH_ENABLED=0)${NC}"
        return 0
    fi

    local state_str="${RED}остановлен${NC}"
    adguard_is_running && state_str="${GREEN}запущен${NC}"

    local mode url ip ru_dns
    mode=$(env_get "$ROUTING_ENV_FILE" "AGH_WEB_MODE" "local")
    url=$(adguard_panel_external_url)
    ip=$(env_get "$ROUTING_ENV_FILE" "AGH_SERVER" "$(adguard_get_internal_ip)")
    ru_dns=$(env_get "$ROUTING_ENV_FILE" "AGH_RU_DNS" "adguard")

    echo -e "  AdGuard Home      : ${state_str} (DNS ${CYAN}${ip}:53${NC}, веб: ${WHITE}${mode}${NC})"
    echo -e "  URL панели AGH    : ${GREEN}${url}${NC}"
    echo -e "  DNS для .ru       : ${CYAN}${ru_dns}${NC} (трафик сайтов .ru по-прежнему → WARP)"
}

adguard_prompt_enable_settings() {
  local def_enabled="${1:-1}"
  local enabled="$def_enabled"
  local prev_enabled
  prev_enabled=$(env_get "$ROUTING_ENV_FILE" "AGH_ENABLED" "0")
  [[ -n "$prev_enabled" && "$prev_enabled" == "1" ]] && def_enabled="1"

  echo ""
  echo -e "${CYAN}--- AdGuard Home (блокировка рекламы в DNS для VPN-клиентов) ---${NC}"
  if prompt_yes_no "Включить AdGuard Home на этом сервере?" "$([[ "$def_enabled" == "1" ]] && echo y || echo n)"; then
      enabled="1"
  else
      enabled="0"
      env_set "$ROUTING_ENV_FILE" "AGH_ENABLED" "0"
      return 0
  fi

  local prev_mode prev_port prev_domain
  prev_mode=$(env_get "$ROUTING_ENV_FILE" "AGH_WEB_MODE" "local")
  prev_port=$(env_get "$ROUTING_ENV_FILE" "AGH_WEB_PORT" "3080")
  prev_domain=$(env_get "$ROUTING_ENV_FILE" "AGH_WEB_DOMAIN" "$(env_get "$ROUTING_ENV_FILE" "SUI_WEB_DOMAIN" "")")

  echo -e "${CYAN}Режим веб-панели AdGuard Home:${NC}"
  echo -e "  1) ${YELLOW}local${NC}  — 127.0.0.1 (SSH-туннель)"
  echo -e "  2) ${GREEN}public${NC} — 0.0.0.0"
  echo -e "  3) ${CYAN}caddy${NC}  — HTTPS по домену"

  local def_m="1" m_choice="" mode="$prev_mode"
  [[ "$prev_mode" == "public" ]] && def_m="2"
  [[ "$prev_mode" == "caddy" ]] && def_m="3"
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
          prompt_input domain "Домен для панели AdGuard (A-запись на VPS)" "$prev_domain"
          [[ -n "$domain" && "$domain" == *.* ]] && break
          log_error "Укажите корректный домен."
      done
  else
      while true; do
          prompt_input web_port "TCP-порт веб-панели AdGuard" "$prev_port"
          is_valid_port "$web_port" && break
          log_error "Порт должен быть числом 1..65535."
      done
  fi

  env_set "$ROUTING_ENV_FILE" "AGH_ENABLED" "$enabled"
  env_set "$ROUTING_ENV_FILE" "AGH_IMAGE" "$(env_get "$ROUTING_ENV_FILE" "AGH_IMAGE" "adguard/adguardhome:latest")"
  env_set "$ROUTING_ENV_FILE" "AGH_WEB_MODE" "$mode"
  env_set "$ROUTING_ENV_FILE" "AGH_WEB_PORT" "$web_port"
  env_set "$ROUTING_ENV_FILE" "AGH_WEB_DOMAIN" "$domain"
  # Вариант Б: DNS-запросы .ru / geosite-ru через AdGuard (трафик HTTP — всё ещё WARP)
  env_set "$ROUTING_ENV_FILE" "AGH_RU_DNS" "adguard"
}

# Идемпотентная установка/включение AdGuard на уже работающем S-UI (без полного мастера routing)
adguard_apply_defaults_env() {
    env_set "$ROUTING_ENV_FILE" "AGH_ENABLED" "1"
    env_set "$ROUTING_ENV_FILE" "AGH_RU_DNS" "adguard"
    env_set "$ROUTING_ENV_FILE" "AGH_IMAGE" "$(env_get "$ROUTING_ENV_FILE" "AGH_IMAGE" "adguard/adguardhome:latest")"
    env_set "$ROUTING_ENV_FILE" "AGH_WEB_MODE" "$(env_get "$ROUTING_ENV_FILE" "AGH_WEB_MODE" "local")"
    env_set "$ROUTING_ENV_FILE" "AGH_WEB_PORT" "$(env_get "$ROUTING_ENV_FILE" "AGH_WEB_PORT" "3080")"
    env_set "$ROUTING_ENV_FILE" "AGH_DOH_ENABLED" "$(env_get "$ROUTING_ENV_FILE" "AGH_DOH_ENABLED" "0")"
}

adguard_provision_sui_dns() {
    local reset_rules="${1:-0}"
    routing_is_installed || die "Сначала установите маршрутизацию: kaskad routing install"
    routing_is_running || die "Контейнер ${KASKAD_SUI_CONTAINER} не запущен."

    local api_url prov_args=()
    api_url=$(routing_internal_api_url)
    [[ "$reset_rules" == "1" ]] && prov_args+=("--reset-rules")

    py3_cmd "${KASKAD_HOME}/lib/routing_provision.py" provision-sui \
        --env-file "$ROUTING_ENV_FILE" \
        --warp-google-env-file "$WARP_GOOGLE_ENV_FILE" \
        --sui-url "$api_url" \
        "${prov_args[@]}"
}

adguard_install_cmd() {
    local reset_rules="1"
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --no-reset-sui) reset_rules="0"; shift ;;
            *) die "Неизвестный параметр: $1 (доступно: --no-reset-sui)" ;;
        esac
    done

    routing_is_installed || die "AdGuard работает в связке с S-UI — выполните сначала: kaskad routing install"

    adguard_apply_defaults_env
    adguard_sync_firewall "" ""
    adguard_apply

    if vpn_is_installed; then
        vpn_render_configs
        (cd "$VPN_RUNTIME_DIR" && docker_compose_cmd up -d --remove-orphans) >/dev/null 2>&1 || true
    fi

    log_info "Обновляю DNS-политику sing-box (final + .ru -> AdGuard)..."
    adguard_provision_sui_dns "$reset_rules"

    if fw_is_ufw_active && declare -F ufw_sync_all &>/dev/null; then
        ufw_sync_all
    fi

    routing_reapply_if_enabled || true
    log_ok "AdGuard Home установлен и подключён к S-UI."
    adguard_print_summary
}

adguard_disable_cmd() {
    [[ -f "$ROUTING_ENV_FILE" ]] && env_set "$ROUTING_ENV_FILE" "AGH_ENABLED" "0"
    adguard_stop_if_disabled
    if routing_is_running; then
        adguard_provision_sui_dns "1"
    fi
    log_ok "AdGuard Home отключён, DNS в S-UI снова без фильтрации AGH."
}

adguard_cli() {
    local subcmd="${1:-menu}"
    shift || true

    case "$subcmd" in
        menu)
            echo -e "${MAGENTA}AdGuard Home + S-UI${NC}"
            adguard_print_summary
            echo ""
            echo "  kaskad adguard install [--no-reset-sui]  — развернуть AGH и прописать DNS в sing-box"
            echo "  kaskad adguard disable                   — остановить AGH и убрать из DNS"
            echo "  kaskad adguard status | restart | logs [N]"
            ;;
        install|enable|apply)
            adguard_install_cmd "$@"
            ;;
        disable|off)
            adguard_disable_cmd
            ;;
        status)
            adguard_print_summary
            ;;
        restart)
            adguard_is_enabled || die "AdGuard выключен (AGH_ENABLED=0)."
            (cd "$ADGUARD_RUNTIME_DIR" && docker_compose_cmd restart)
            sleep 2
            adguard_apply
            adguard_provision_sui_dns "0"
            log_ok "AdGuard Home перезапущен."
            ;;
        stop)
            (cd "$ADGUARD_RUNTIME_DIR" && docker_compose_cmd stop) && log_ok "AdGuard Home остановлен."
            ;;
        logs)
            local n="${1:-60}"
            adguard_is_installed || die "AdGuard ещё не развёрнут."
            (cd "$ADGUARD_RUNTIME_DIR" && docker_compose_cmd logs --tail="$n")
            ;;
        *)
            die "Неизвестная команда adguard: ${subcmd}. Доступно: install, disable, status, restart, stop, logs"
            ;;
    esac
}