#!/bin/bash
# Установка и настройка fail2ban (jail sshd + banaction ufw), синхронизация с портами SSH Kaskad

KASKAD_F2B_JAIL="/etc/fail2ban/jail.d/99-kaskad.local"
KASKAD_F2B_MARKER_BEGIN="# BEGIN KASKAD FAIL2BAN"

_fail2ban_normalize_ignoreip() {
    local s="${1:-}"
    s="${s//,/ }"
    s=$(printf '%s' "$s" | tr -s '[:space:]' ' ' | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
    printf '%s' "$s"
}

fail2ban_ensure_env_file() {
    ensure_kaskad_dirs
    if [[ -f "$FAIL2BAN_ENV_FILE" ]]; then
        return 0
    fi
    cat >"$FAIL2BAN_ENV_FILE" <<'EOF'
F2B_ENABLED=1
F2B_MAXRETRY=5
F2B_FINDTIME=10m
F2B_BANTIME=1h
F2B_IGNOREIP=
EOF
    chmod 600 "$FAIL2BAN_ENV_FILE"
}

ensure_fail2ban_package() {
    if command -v fail2ban-client &>/dev/null && dpkg -s fail2ban &>/dev/null 2>&1; then
        return 0
    fi
    log_info "Устанавливаю пакет fail2ban..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >/dev/null
    apt-get install -y -qq fail2ban >/dev/null || die "Не удалось установить пакет fail2ban."
}

fail2ban_is_installed() {
    command -v fail2ban-client &>/dev/null && [[ -f "$KASKAD_F2B_JAIL" ]]
}

fail2ban_is_active() {
    command -v fail2ban-client &>/dev/null || return 1
    systemctl is-active --quiet fail2ban 2>/dev/null || return 1
    fail2ban-client status sshd &>/dev/null
}

fail2ban_render_jail() {
    local tpl="${KASKAD_HOME}/templates/fail2ban/kaskad.local.tpl"
    [[ -f "$tpl" ]] || die "Не найден шаблон: ${tpl}"

    fail2ban_ensure_env_file
    local ssh_ports maxretry findtime bantime
    if declare -F ufw_detect_ssh_ports &>/dev/null; then
        ssh_ports=$(ufw_detect_ssh_ports)
    else
        ssh_ports="22"
    fi
    [[ -z "$ssh_ports" ]] && ssh_ports="22"

    maxretry=$(env_get "$FAIL2BAN_ENV_FILE" "F2B_MAXRETRY" "5")
    findtime=$(env_get "$FAIL2BAN_ENV_FILE" "F2B_FINDTIME" "10m")
    bantime=$(env_get "$FAIL2BAN_ENV_FILE" "F2B_BANTIME" "1h")
    local ignore_extra
    ignore_extra=$(_fail2ban_normalize_ignoreip "$(env_get "$FAIL2BAN_ENV_FILE" "F2B_IGNOREIP" "")")

    mkdir -p /etc/fail2ban/jail.d
    sed -e "s|@SSH_PORTS@|${ssh_ports}|g" \
        -e "s|@MAXRETRY@|${maxretry}|g" \
        -e "s|@FINDTIME@|${findtime}|g" \
        -e "s|@BANTIME@|${bantime}|g" \
        -e "s|@IGNOREIP@|${ignore_extra:+ }${ignore_extra}|g" \
        "$tpl" >"$KASKAD_F2B_JAIL"
    chmod 0644 "$KASKAD_F2B_JAIL"
}

fail2ban_apply() {
    ensure_fail2ban_package
    fail2ban_ensure_env_file
    env_set "$FAIL2BAN_ENV_FILE" "F2B_ENABLED" "1"
    fail2ban_render_jail

    systemctl enable fail2ban >/dev/null 2>&1 || true
    systemctl restart fail2ban >/dev/null 2>&1 || die "Не удалось запустить fail2ban."

    sleep 1
    if ! fail2ban_is_active; then
        log_warn "Служба fail2ban запущена, но jail sshd не активен — проверьте: fail2ban-client status"
        journalctl -u fail2ban -n 15 --no-pager 2>/dev/null || true
        return 1
    fi

    local ssh_ports banned
    ssh_ports=$(env_get "$FAIL2BAN_ENV_FILE" "F2B_SSH_PORTS" "")
    if declare -F ufw_detect_ssh_ports &>/dev/null; then
        env_set "$FAIL2BAN_ENV_FILE" "F2B_SSH_PORTS" "$(ufw_detect_ssh_ports)"
    fi
    banned=$(fail2ban-client status sshd 2>/dev/null | awk -F: '/Currently banned/ {gsub(/^[ \t]+/,"",$2); print $2}' || echo "?")
    log_ok "fail2ban активен (jail sshd, порты SSH: $(env_get "$FAIL2BAN_ENV_FILE" F2B_SSH_PORTS 22), в бане сейчас: ${banned})."
}

fail2ban_sync() {
    if [[ ! -f "$FAIL2BAN_ENV_FILE" ]] || [[ "$(env_get "$FAIL2BAN_ENV_FILE" "F2B_ENABLED" "0")" != "1" ]]; then
        log_warn "fail2ban не настроен Kaskad (F2B_ENABLED≠1). Выполните: kaskad fail2ban install"
        return 1
    fi
    fail2ban_render_jail
    if systemctl is-active --quiet fail2ban 2>/dev/null; then
        fail2ban-client reload >/dev/null 2>&1 || systemctl restart fail2ban
        log_ok "Конфигурация fail2ban перезагружена."
    else
        fail2ban_apply
    fi
}

fail2ban_disable_apply() {
    local force="${1:-0}"
    if [[ "$force" != "1" ]]; then
        echo -e "\n${YELLOW}Отключение fail2ban снимает автобан IP при брутфорсе SSH.${NC}"
        if ! prompt_yes_no "Выключить fail2ban и удалить jail Kaskad?" "n"; then
            return 0
        fi
    fi

    if [[ -f "$FAIL2BAN_ENV_FILE" ]]; then
        env_set "$FAIL2BAN_ENV_FILE" "F2B_ENABLED" "0"
    fi
    rm -f "$KASKAD_F2B_JAIL"
    if systemctl is-active --quiet fail2ban 2>/dev/null; then
        fail2ban-client reload >/dev/null 2>&1 || systemctl restart fail2ban
    fi
    log_ok "fail2ban jail Kaskad отключён (файл ${KASKAD_F2B_JAIL} удалён)."
}

fail2ban_unban_all() {
    fail2ban_is_active || die "fail2ban / jail sshd не активен."
    fail2ban-client unban --all >/dev/null 2>&1 || true
    log_ok "Все IP разбанены в fail2ban."
}

fail2ban_configure_interactive() {
    fail2ban_ensure_env_file
    local maxretry findtime bantime ignoreip
    maxretry=$(env_get "$FAIL2BAN_ENV_FILE" "F2B_MAXRETRY" "5")
    findtime=$(env_get "$FAIL2BAN_ENV_FILE" "F2B_FINDTIME" "10m")
    bantime=$(env_get "$FAIL2BAN_ENV_FILE" "F2B_BANTIME" "1h")
    ignoreip=$(env_get "$FAIL2BAN_ENV_FILE" "F2B_IGNOREIP" "")

    echo -e "${WHITE}Текущие параметры брутфорс-защиты SSH:${NC}"
    echo -e "  maxretry (попыток) : ${CYAN}${maxretry}${NC}"
    echo -e "  findtime (окно)    : ${CYAN}${findtime}${NC}"
    echo -e "  bantime (бан)      : ${CYAN}${bantime}${NC}"
    echo -e "  ignoreip (доп.)    : ${CYAN}${ignoreip:-нет}${NC}"
    echo ""

    prompt_input maxretry "maxretry — неудачных попыток до бана" "$maxretry"
    prompt_input findtime "findtime — окно наблюдения (например 10m)" "$findtime"
    prompt_input bantime "bantime — длительность бана (например 1h, 1d)" "$bantime"
    prompt_input ignoreip "Доп. ignoreip через пробел (ваш дом. IP / подсети), Enter — без изменений" "$ignoreip"

    env_set "$FAIL2BAN_ENV_FILE" "F2B_MAXRETRY" "$maxretry"
    env_set "$FAIL2BAN_ENV_FILE" "F2B_FINDTIME" "$findtime"
    env_set "$FAIL2BAN_ENV_FILE" "F2B_BANTIME" "$bantime"
    env_set "$FAIL2BAN_ENV_FILE" "F2B_IGNOREIP" "$ignoreip"
    fail2ban_sync
}

fail2ban_short_badge() {
    if ! command -v fail2ban-client &>/dev/null; then
        echo -e "${YELLOW}нет${NC}"
        return 0
    fi
    if fail2ban_is_active; then
        echo -e "${GREEN}ON${NC}"
    elif [[ -f "$KASKAD_F2B_JAIL" ]]; then
        echo -e "${RED}jail OFF${NC}"
    else
        echo -e "${YELLOW}OFF${NC}"
    fi
}

fail2ban_print_summary() {
    echo -e "${CYAN}--- fail2ban (брутфорс SSH) ---${NC}"
    if ! command -v fail2ban-client &>/dev/null; then
        echo -e "  Пакет           : ${YELLOW}не установлен${NC}"
        return 0
    fi
    local state enabled ssh_ports banned total
    if fail2ban_is_active; then
        state="${GREEN}активен (sshd)${NC}"
        banned=$(fail2ban-client status sshd 2>/dev/null | awk -F: '/Currently banned/ {gsub(/^[ \t]+/,"",$2); print $2}')
        total=$(fail2ban-client status sshd 2>/dev/null | awk -F: '/Total banned/ {gsub(/^[ \t]+/,"",$2); print $2}')
    else
        state="${YELLOW}не активен${NC}"
        banned="—"
        total="—"
    fi
    enabled=$(env_get "$FAIL2BAN_ENV_FILE" "F2B_ENABLED" "0")
    ssh_ports=$(env_get "$FAIL2BAN_ENV_FILE" "F2B_SSH_PORTS" "")
    [[ -z "$ssh_ports" ]] && declare -F ufw_detect_ssh_ports &>/dev/null && ssh_ports=$(ufw_detect_ssh_ports)
    echo -e "  Kaskad enabled  : $( [[ "$enabled" == "1" ]] && echo -e "${GREEN}да${NC}" || echo -e "${YELLOW}нет${NC}" )"
    echo -e "  Служба / jail   : ${state}"
    echo -e "  Порты SSH       : ${GREEN}${ssh_ports:-?}${NC}"
    echo -e "  В бане / всего  : ${CYAN}${banned:-0}${NC} / ${CYAN}${total:-0}${NC}"
    local mr ft bt
    mr=$(env_get "$FAIL2BAN_ENV_FILE" "F2B_MAXRETRY" "5")
    ft=$(env_get "$FAIL2BAN_ENV_FILE" "F2B_FINDTIME" "10m")
    bt=$(env_get "$FAIL2BAN_ENV_FILE" "F2B_BANTIME" "1h")
    echo -e "  maxretry/window : ${mr} за ${ft}, бан ${bt}"
}

fail2ban_print_detailed_status() {
    fail2ban_print_summary
    if fail2ban_is_active; then
        echo ""
        echo -e "${CYAN}--- fail2ban-client status sshd ---${NC}"
        fail2ban-client status sshd 2>/dev/null || true
    fi
    if [[ -f "$KASKAD_F2B_JAIL" ]]; then
        echo ""
        echo -e "${CYAN}--- ${KASKAD_F2B_JAIL} ---${NC}"
        sed -n '1,40p' "$KASKAD_F2B_JAIL"
    fi
}

fail2ban_prompt_enable_if_inactive() {
    local ctx="${1:-сервера}"
    if fail2ban_is_active; then
        return 0
    fi
    if [[ "${KASKAD_SKIP_F2B_PROMPT:-0}" == "1" || "${KASKAD_NONINTERACTIVE:-0}" == "1" ]]; then
        return 0
    fi
    echo ""
    if prompt_yes_no "Включить fail2ban для защиты SSH на ${ctx}?" "y"; then
        fail2ban_apply
    fi
}

fail2ban_menu() {
    while true; do
        clear
        echo -e "${MAGENTA}╔══════════════════════════════════════════════════════════════╗${NC}"
        echo -e "${MAGENTA}║          fail2ban — защита SSH от брутфорса (jail sshd)       ║${NC}"
        echo -e "${MAGENTA}╚══════════════════════════════════════════════════════════════╝${NC}"
        echo ""
        fail2ban_print_summary
        echo ""
        echo -e "  1) ${GREEN}Установить / включить fail2ban${NC} (apt + jail sshd + ufw ban)"
        echo -e "  2) Перенастроить параметры (maxretry, bantime, ignoreip)"
        echo -e "  3) Синхронизировать порты SSH с текущим sshd / UFW"
        echo -e "  4) Показать статус и забаненные IP"
        echo -e "  5) Разбанить все IP"
        echo -e "  6) ${RED}Отключить jail Kaskad${NC}"
        echo -e "  0) Назад"
        echo -e "──────────────────────────────────────────────────────────────"
        local choice=""
        read -rp "Ваш выбор: " choice

        case "$choice" in
            1) fail2ban_apply; pause_enter ;;
            2) fail2ban_configure_interactive; pause_enter ;;
            3) fail2ban_sync; pause_enter ;;
            4) echo ""; fail2ban_print_detailed_status; pause_enter ;;
            5) fail2ban_unban_all; pause_enter ;;
            6) fail2ban_disable_apply 0; pause_enter ;;
            0) return 0 ;;
            *) ;;
        esac
    done
}

fail2ban_cli() {
    local subcmd="${1:-menu}"
    shift || true

    case "$subcmd" in
        menu)
            fail2ban_menu
            ;;
        install|enable|on)
            fail2ban_ensure_env_file
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --yes|-y) shift ;;
                    --maxretry) env_set "$FAIL2BAN_ENV_FILE" "F2B_MAXRETRY" "${2:-}"; shift 2 ;;
                    --findtime) env_set "$FAIL2BAN_ENV_FILE" "F2B_FINDTIME" "${2:-}"; shift 2 ;;
                    --bantime)  env_set "$FAIL2BAN_ENV_FILE" "F2B_BANTIME" "${2:-}"; shift 2 ;;
                    --ignoreip) env_set "$FAIL2BAN_ENV_FILE" "F2B_IGNOREIP" "${2:-}"; shift 2 ;;
                    *) die "Неизвестный параметр fail2ban install: $1" ;;
                esac
            done
            fail2ban_apply
            ;;
        sync|reload)
            fail2ban_sync
            ;;
        status|list)
            fail2ban_print_detailed_status
            ;;
        unban)
            fail2ban_unban_all
            ;;
        disable|off)
            local force=0
            [[ "${1:-}" == "--yes" || "${1:-}" == "-y" ]] && force=1
            fail2ban_disable_apply "$force"
            ;;
        config|configure)
            fail2ban_configure_interactive
            ;;
        *)
            die "Неизвестная команда fail2ban: ${subcmd}. Доступно: menu, install, sync, status, unban, disable, config"
            ;;
    esac
}