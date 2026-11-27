#!/bin/bash
# Модуль каскадной переадресации трафика: iptables DNAT (IPv4->IPv4) и socat systemd (IPv4->IPv6)

bridge_prepare() {
    enable_forwarding_and_bbr
    ensure_bridge_packages
}

# Удаление любых существующих правил DNAT на данном (proto, in_port), включая старые IP назначения
_bridge_remove_existing_dnat_on_port() {
    local target_proto="$1"
    local target_in_port="$2"

    local raw_lines=()
    while IFS= read -r line; do
        raw_lines+=("$line")
    done < <(iptables -t nat -S PREROUTING 2>/dev/null)

    local line p_port p_proto p_dest old_ip old_port rule_args
    for line in "${raw_lines[@]:-}"; do
        [[ "$line" != "-A PREROUTING"* ]] && continue
        [[ "$line" != *"DNAT"* ]] && continue

        p_port=$(echo "$line" | grep -oP '(?<=--dport )\d+' || true)
        p_proto=$(echo "$line" | grep -oP '(?<=-p )\w+' || true)
        p_dest=$(echo "$line" | grep -oP '(?<=--to-destination )[\d\.:]+' || true)

        if [[ "$p_port" == "$target_in_port" && "$p_proto" == "$target_proto" ]]; then
            rule_args="${line#-A PREROUTING }"
            if [[ -n "$rule_args" ]]; then
                eval "iptables -t nat -D PREROUTING $rule_args" 2>/dev/null || true
            fi
            if [[ -n "$p_dest" ]]; then
                old_ip="${p_dest%:*}"
                old_port="${p_dest##*:}"
                bridge_remove_filter_rules "$target_proto" "$target_in_port" "$old_ip" "$old_port"
            fi
        fi
    done
}

bridge_delete_dnat_by_spec() {
    local target_port="$1"
    local target_proto="$2"
    local target_dest="$3"
    local deleted_any=0

    local raw_lines=()
    while IFS= read -r line; do
        raw_lines+=("$line")
    done < <(iptables -t nat -S PREROUTING 2>/dev/null)

    local line p_port p_proto p_dest rule_args
    for line in "${raw_lines[@]:-}"; do
        [[ "$line" != "-A PREROUTING"* ]] && continue
        [[ "$line" != *"DNAT"* ]] && continue

        p_port=$(echo "$line" | grep -oP '(?<=--dport )\d+' || true)
        p_proto=$(echo "$line" | grep -oP '(?<=-p )\w+' || true)
        p_dest=$(echo "$line" | grep -oP '(?<=--to-destination )[\d\.:]+' || true)

        if [[ "$p_port" == "$target_port" && "$p_proto" == "$target_proto" && "$p_dest" == "$target_dest" ]]; then
            rule_args="${line#-A PREROUTING }"
            if [[ -n "$rule_args" ]]; then
                eval "iptables -t nat -D PREROUTING $rule_args" 2>/dev/null && deleted_any=1
            fi
        fi
    done

    [[ "$deleted_any" -eq 1 ]]
}

bridge_remove_filter_rules() {
    local d_proto="$1" d_port="$2" target_ip="$3" target_port="$4"
    while iptables -D INPUT -p "$d_proto" --dport "$d_port" -j ACCEPT 2>/dev/null; do :; done
    while iptables -D FORWARD -p "$d_proto" -d "$target_ip" --dport "$target_port" -m state --state NEW,ESTABLISHED,RELATED -j ACCEPT 2>/dev/null; do :; done
    while iptables -D FORWARD -p "$d_proto" -s "$target_ip" --sport "$target_port" -m state --state ESTABLISHED,RELATED -j ACCEPT 2>/dev/null; do :; done
}

bridge_apply_iptables_rule() {
    local proto="${1,,}"
    local in_port="$2"
    local out_port="$3"
    local target_ip="$4"
    local name="${5:-Custom Rule}"

    [[ "$proto" != "tcp" && "$proto" != "udp" ]] && die "Протокол должен быть tcp или udp."
    is_valid_port "$in_port"  || die "Некорректный входящий порт: $in_port"
    is_valid_port "$out_port" || die "Некорректный исходящий порт: $out_port"
    [[ -z "$target_ip" ]]     && die "Не указан целевой IPv4-адрес."

    bridge_prepare

    local iface
    iface=$(detect_default_iface)
    [[ -z "$iface" ]] && die "Не удалось определить сетевой интерфейс по умолчанию."

    log_info "Применение правила переадресации (${name})..."

    # Идемпотентно очищаем прежнее правило на этом же входящем порту (даже если старый IP отличался)
    _bridge_remove_existing_dnat_on_port "$proto" "$in_port"

    iptables -A INPUT -p "$proto" --dport "$in_port" -j ACCEPT
    iptables -t nat -A PREROUTING -p "$proto" --dport "$in_port" -j DNAT --to-destination "${target_ip}:${out_port}"

    if ! iptables -t nat -C POSTROUTING -o "$iface" -j MASQUERADE 2>/dev/null; then
        iptables -t nat -A POSTROUTING -o "$iface" -j MASQUERADE
    fi

    iptables -A FORWARD -p "$proto" -d "$target_ip" --dport "$out_port" -m state --state NEW,ESTABLISHED,RELATED -j ACCEPT
    iptables -A FORWARD -p "$proto" -s "$target_ip" --sport "$out_port" -m state --state ESTABLISHED,RELATED -j ACCEPT

    save_iptables_persistent

    if fw_is_ufw_active; then
        ufw_sync_all
    fi

    log_ok "${name} настроен: ${proto^^} вход :${in_port} -> выход ${target_ip}:${out_port}"
}

_bridge_maybe_prompt_ufw() {
    if fw_is_ufw_active; then
        return 0
    fi
    if [[ "${_KASKAD_BRIDGE_UFW_DECLINED:-0}" == "1" ]]; then
        return 0
    fi
    if [[ "${KASKAD_SKIP_UFW_PROMPT:-0}" == "1" || "${KASKAD_NONINTERACTIVE:-0}" == "1" ]]; then
        return 0
    fi
    echo ""
    if prompt_yes_no "Включить фаервол UFW (+ защита Docker) на этом каскадном сервере?" "y"; then
        ufw_enable_interactive
    else
        _KASKAD_BRIDGE_UFW_DECLINED=1
    fi
}

bridge_configure_same_port_interactive() {
    local proto="$1"
    local name="$2"
    local target_ip="" port=""

    echo -e "\n${CYAN}--- Настройка ${name} (${proto^^}) ---${NC}"
    while true; do
        prompt_input target_ip "Введите IPv4-адрес целевого сервера"
        [[ -n "$target_ip" ]] && break
        log_error "IP-адрес не может быть пустым."
    done

    while true; do
        prompt_input port "Введите порт (одинаковый для входа и выхода)" "54844"
        is_valid_port "$port" && break
        log_error "Порт должен быть числом 1..65535."
    done

    bridge_apply_iptables_rule "$proto" "$port" "$port" "$target_ip" "$name"
    _bridge_maybe_prompt_ufw
    pause_enter
}

bridge_configure_custom_interactive() {
    echo -e "\n${CYAN}--- Кастомное правило переадресации (разные порты) ---${NC}"
    local proto="" target_ip="" in_port="" out_port=""

    while true; do
        prompt_input proto "Выберите протокол (udp / tcp)" "udp"
        proto="${proto,,}"
        [[ "$proto" == "udp" || "$proto" == "tcp" ]] && break
        log_error "Введите udp или tcp."
    done

    while true; do
        prompt_input target_ip "Введите IPv4-адрес назначения"
        [[ -n "$target_ip" ]] && break
        log_error "IP-адрес не может быть пустым."
    done

    while true; do
        prompt_input in_port "Введите ВХОДЯЩИЙ порт (на этом сервере)"
        is_valid_port "$in_port" && break
        log_error "Порт должен быть числом 1..65535."
    done

    while true; do
        prompt_input out_port "Введите ИСХОДЯЩИЙ порт (на целевом сервере)" "$in_port"
        is_valid_port "$out_port" && break
        log_error "Порт должен быть числом 1..65535."
    done

    bridge_apply_iptables_rule "$proto" "$in_port" "$out_port" "$target_ip" "Custom Rule"
    _bridge_maybe_prompt_ufw
    pause_enter
}

bridge_print_iptables_rules() {
    echo -e "${CYAN}--- Активные правила iptables DNAT (IPv4 -> IPv4) ---${NC}"
    local count=0
    if command -v iptables &>/dev/null; then
        while read -r line; do
            [[ -z "$line" ]] && continue
            local l_port l_proto l_dest
            l_port=$(echo "$line" | grep -oP '(?<=--dport )\d+' || true)
            l_proto=$(echo "$line" | grep -oP '(?<=-p )\w+' || true)
            l_dest=$(echo "$line" | grep -oP '(?<=--to-destination )[\d\.:]+' || true)
            if [[ -n "$l_port" ]]; then
                if [[ "$count" -eq 0 ]]; then
                    printf "  %-14s %-12s %-28s\n" "ВХОД (ПОРТ)" "ПРОТОКОЛ" "ЦЕЛЬ (IP:ПОРТ)"
                fi
                printf "  %-14s %-12s %-28s\n" "$l_port" "${l_proto^^}" "$l_dest"
                ((count++))
            fi
        done < <(iptables -t nat -S PREROUTING 2>/dev/null | grep "DNAT" || true)
    fi

    if [[ "$count" -eq 0 ]]; then
        echo -e "  ${YELLOW}Нет активных правил iptables DNAT.${NC}"
    fi
}

bridge_count_rules() {
    local dnat_cnt=0 socat_cnt=0
    if command -v iptables &>/dev/null; then
        dnat_cnt=$(iptables -t nat -S PREROUTING 2>/dev/null | grep -c "DNAT" || true)
    fi
    local f
    for f in /etc/systemd/system/kaskad-socat-*.service; do
        [[ -f "$f" ]] && ((socat_cnt++))
    done
    echo "${dnat_cnt} DNAT / ${socat_cnt} socat"
}

bridge_delete_iptables_interactive() {
    echo -e "\n${CYAN}--- Удаление правила iptables ---${NC}"
    local rules_list=()
    local i=1 line l_port l_proto l_dest

    while read -r line; do
        [[ "$line" != "-A PREROUTING"* ]] && continue
        [[ "$line" != *"DNAT"* ]] && continue

        l_port=$(echo "$line" | grep -oP '(?<=--dport )\d+' || true)
        l_proto=$(echo "$line" | grep -oP '(?<=-p )\w+' || true)
        l_dest=$(echo "$line" | grep -oP '(?<=--to-destination )[\d\.:]+' || true)
        if [[ -n "$l_port" && -n "$l_proto" && -n "$l_dest" ]]; then
            rules_list[$i]="${l_port}|${l_proto}|${l_dest}"
            echo -e "  ${YELLOW}[$i]${NC} Вход: ${l_port} (${l_proto^^}) -> Выход: ${l_dest}"
            ((i++))
        fi
    done < <(iptables -t nat -S PREROUTING 2>/dev/null)

    if [[ ${#rules_list[@]} -eq 0 ]]; then
        log_warn "Нет активных правил iptables."
        pause_enter
        return 0
    fi

    echo ""
    local rule_num=""
    read -rp "Номер правила для удаления (0 — отмена): " rule_num
    if [[ "$rule_num" == "0" || -z "${rules_list[$rule_num]:-}" ]]; then
        return 0
    fi

    local d_port d_proto d_dest target_ip target_port
    IFS='|' read -r d_port d_proto d_dest <<< "${rules_list[$rule_num]}"
    target_ip="${d_dest%:*}"
    target_port="${d_dest##*:}"

    if ! bridge_delete_dnat_by_spec "$d_port" "$d_proto" "$d_dest"; then
        iptables -t nat -D PREROUTING -p "$d_proto" --dport "$d_port" -j DNAT --to-destination "$d_dest" 2>/dev/null || true
    fi

    local iface
    iface=$(detect_default_iface)
    if [[ -n "$iface" ]]; then
        iptables -t nat -D PREROUTING -i "$iface" -p "$d_proto" -m "$d_proto" --dport "$d_port" -j DNAT --to-destination "$d_dest" 2>/dev/null || true
        iptables -t nat -D PREROUTING -i "$iface" -p "$d_proto" --dport "$d_port" -j DNAT --to-destination "$d_dest" 2>/dev/null || true
    fi

    bridge_remove_filter_rules "$d_proto" "$d_port" "$target_ip" "$target_port"
    save_iptables_persistent
    if fw_is_ufw_active; then
        ufw_sync_all
    fi
    log_ok "Правило удалено."
    pause_enter
}

bridge_flush_all() {
    local force="${1:-0}"
    if [[ "$force" != "1" ]]; then
        echo -e "\n${RED}ВНИМАНИЕ: Сброс всех правил переадресации iptables.${NC}"
        if ! prompt_yes_no "Вы уверены, что хотите очистить правила iptables?" "n"; then
            return 0
        fi
    fi

    local ufw_was_active=0
    fw_is_ufw_active && ufw_was_active=1

    iptables -P INPUT ACCEPT
    iptables -P FORWARD ACCEPT
    iptables -P OUTPUT ACCEPT
    iptables -t nat -F
    iptables -t mangle -F
    iptables -F
    iptables -X
    save_iptables_persistent

    # Если на этом же сервере работает Docker — восстанавливаем его цепочки NAT
    if command -v docker &>/dev/null && systemctl is-active --quiet docker 2>/dev/null; then
        log_info "Перезапускаю Docker для восстановления цепочек контейнеров..."
        systemctl restart docker || true
    fi

    # Если был включён UFW — восстанавливаем его цепочки и удаляем сброшенные правила моста из UFW
    if [[ "$ufw_was_active" -eq 1 ]]; then
        log_info "Восстанавливаю цепочки активного UFW..."
        ufw reload >/dev/null 2>&1 || true
        ufw_sync_all
    fi

    log_ok "Правила iptables очищены."
}

# ===========================================================================
# --- SOCAT IPv4 -> IPv6 RELAY ---
# ===========================================================================

_socat_svc_name() {
    local proto="${1,,}" in_port="$2"
    echo "kaskad-socat-${proto}-${in_port}"
}

bridge_apply_socat_relay() {
    local proto="${1,,}"
    local in_port="$2"
    local target_ipv6="$3"
    local out_port="$4"

    [[ "$proto" != "udp" && "$proto" != "tcp" ]] && die "Протокол должен быть udp или tcp."
    is_valid_port "$in_port"  || die "Некорректный входящий порт: $in_port"
    is_valid_port "$out_port" || die "Некорректный исходящий порт: $out_port"
    target_ipv6="${target_ipv6#[}"
    target_ipv6="${target_ipv6%]}"
    [[ -z "$target_ipv6" ]] && die "Не указан целевой IPv6-адрес."

    bridge_prepare

    local svc_name svc_file
    svc_name=$(_socat_svc_name "$proto" "$in_port")
    svc_file="/etc/systemd/system/${svc_name}.service"

    if systemctl is-active --quiet "$svc_name" 2>/dev/null; then
        log_info "Останавливаю предыдущий relay ${svc_name}..."
        systemctl stop "$svc_name" || true
        systemctl disable "$svc_name" >/dev/null 2>&1 || true
    fi

    local socat_listen socat_target
    if [[ "$proto" == "udp" ]]; then
        socat_listen="UDP4-LISTEN:${in_port},reuseaddr,fork"
        socat_target="UDP6:[${target_ipv6}]:${out_port}"
    else
        socat_listen="TCP4-LISTEN:${in_port},reuseaddr,fork"
        socat_target="TCP6:[${target_ipv6}]:${out_port}"
    fi

    cat > "$svc_file" <<EOF
[Unit]
Description=Kaskad socat relay ${proto^^} IPv4:${in_port} -> IPv6:[${target_ipv6}]:${out_port}
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=/usr/bin/socat ${socat_listen} ${socat_target}
Restart=always
RestartSec=5
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF

    fw_open_port "$in_port" "$proto"

    systemctl daemon-reload
    systemctl enable "$svc_name" >/dev/null 2>&1
    systemctl start "$svc_name"

    sleep 1
    if systemctl is-active --quiet "$svc_name"; then
        log_ok "socat relay запущен: ${proto^^} 0.0.0.0:${in_port} -> [${target_ipv6}]:${out_port} (${svc_name})"
    else
        log_error "Сервис ${svc_name} не запустился. Журнал:"
        journalctl -u "$svc_name" -n 20 --no-pager || true
        return 1
    fi
}

bridge_configure_socat_interactive() {
    echo -e "\n${CYAN}--- socat relay: IPv4 -> IPv6 ---${NC}"
    local proto="" in_port="" target_ipv6="" out_port=""

    while true; do
        prompt_input proto "Выберите протокол (udp / tcp)" "udp"
        proto="${proto,,}"
        [[ "$proto" == "udp" || "$proto" == "tcp" ]] && break
        log_error "Введите udp или tcp."
    done

    while true; do
        prompt_input in_port "Введите ВХОДЯЩИЙ порт (IPv4 на этом сервере)" "54844"
        is_valid_port "$in_port" && break
        log_error "Порт должен быть числом 1..65535."
    done

    while true; do
        prompt_input target_ipv6 "Введите IPv6-адрес целевого сервера (без скобок)"
        [[ -n "$target_ipv6" ]] && break
        log_error "Адрес не может быть пустым."
    done

    while true; do
        prompt_input out_port "Введите ИСХОДЯЩИЙ порт (IPv6 на целевом сервере)" "$in_port"
        is_valid_port "$out_port" && break
        log_error "Порт должен быть числом 1..65535."
    done

    bridge_apply_socat_relay "$proto" "$in_port" "$target_ipv6" "$out_port"
    _bridge_maybe_prompt_ufw
    pause_enter
}

bridge_print_socat_relays() {
    echo -e "${CYAN}--- Активные socat relay (IPv4 -> IPv6) ---${NC}"
    local found=0 svc_file svc_name desc status color
    for svc_file in /etc/systemd/system/kaskad-socat-*.service; do
        [[ -f "$svc_file" ]] || continue
        svc_name=$(basename "$svc_file" .service)
        desc=$(grep -oP '(?<=Description=).*' "$svc_file" | head -1 || true)
        status=$(systemctl is-active "$svc_name" 2>/dev/null || echo "inactive")
        color="${GREEN}"
        [[ "$status" != "active" ]] && color="${RED}"
        echo -e "  ${color}*${NC} ${YELLOW}${svc_name}${NC} [${color}${status}${NC}] — ${desc}"
        found=1
    done
    if [[ "$found" -eq 0 ]]; then
        echo -e "  ${YELLOW}Нет настроенных socat relay.${NC}"
    fi
}

bridge_delete_socat_interactive() {
    echo -e "\n${CYAN}--- Удаление socat relay ---${NC}"
    local svcs=() svc_file
    for svc_file in /etc/systemd/system/kaskad-socat-*.service; do
        [[ -f "$svc_file" ]] || continue
        svcs+=("$(basename "$svc_file" .service)")
    done

    if [[ ${#svcs[@]} -eq 0 ]]; then
        log_warn "Нет настроенных socat relay."
        pause_enter
        return 0
    fi

    local i=1 svc desc status
    for svc in "${svcs[@]}"; do
        desc=$(grep -oP '(?<=Description=).*' "/etc/systemd/system/${svc}.service" | head -1 || true)
        status=$(systemctl is-active "$svc" 2>/dev/null || echo "inactive")
        echo -e "  ${YELLOW}[$i]${NC} ${svc} [${status}] ${desc}"
        ((i++))
    done

    echo ""
    local choice=""
    read -rp "Номер для удаления (0 — отмена): " choice
    if [[ "$choice" == "0" || ! "$choice" =~ ^[0-9]+$ || -z "${svcs[$((choice-1))]:-}" ]]; then
        return 0
    fi

    local target_svc="${svcs[$((choice-1))]}"
    local proto in_port
    proto=$(echo "$target_svc" | grep -oP '(?<=kaskad-socat-)\w+(?=-\d+$)' || true)
    in_port=$(echo "$target_svc" | grep -oP '\d+$' || true)

    systemctl stop "$target_svc" 2>/dev/null || true
    systemctl disable "$target_svc" 2>/dev/null || true
    rm -f "/etc/systemd/system/${target_svc}.service"
    systemctl daemon-reload

    if [[ -n "$proto" && -n "$in_port" ]]; then
        fw_close_port "$in_port" "$proto"
    fi

    log_ok "Relay ${target_svc} удалён."
    pause_enter
}

bridge_delete_by_port() {
    local proto="${1,,}"
    local in_port="$2"
    [[ "$proto" != "udp" && "$proto" != "tcp" ]] && die "Укажите udp или tcp."
    is_valid_port "$in_port" || die "Некорректный порт: $in_port"

    _bridge_remove_existing_dnat_on_port "$proto" "$in_port"
    save_iptables_persistent

    local svc_name
    svc_name=$(_socat_svc_name "$proto" "$in_port")
    if [[ -f "/etc/systemd/system/${svc_name}.service" ]]; then
        systemctl stop "$svc_name" 2>/dev/null || true
        systemctl disable "$svc_name" 2>/dev/null || true
        rm -f "/etc/systemd/system/${svc_name}.service"
        systemctl daemon-reload
        fw_close_port "$in_port" "$proto"
    fi

    if fw_is_ufw_active; then
        ufw_sync_all
    fi

    log_ok "Правила переадресации на порту ${in_port}/${proto} удалены."
}

bridge_show_instructions() {
    clear
    echo -e "${MAGENTA}╔══════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${MAGENTA}║             ИНСТРУКЦИЯ: КАСКАДНЫЙ МОСТ (BRIDGE)              ║${NC}"
    echo -e "${MAGENTA}╚══════════════════════════════════════════════════════════════╝${NC}"
    echo ""
    echo -e "${CYAN}Схема работы:${NC}"
    echo -e "  Клиент -> Промежуточный VPS (Мост) -> Зарубежный VPS (VPN / Прокси)"
    echo ""
    echo -e "${CYAN}1. На зарубежном VPS:${NC}"
    echo -e "   Разверните VPN + бота через ${GREEN}kaskad vpn install${NC} и ${GREEN}kaskad bot install${NC}."
    echo -e "   В настройке бота укажите ${YELLOW}CLIENT_ENDPOINT${NC} = IP этого мостового VPS"
    echo -e "   (или ${YELLOW}IP:ВХОДНОЙ_ПОРТ${NC}, если входной порт на мосту отличается от порта VPN)."
    echo ""
    echo -e "${CYAN}2. На мостовом VPS:${NC}"
    echo -e "   Выберите пункт 1 (AmneziaWG UDP) или 4 (Кастомные порты) либо 8 (IPv4->IPv6 socat)."
    echo -e "   При повторном запуске на том же порту старый целевой IP заменяется автоматически."
    pause_enter
}

bridge_menu() {
    while true; do
        clear
        echo -e "${MAGENTA}╔══════════════════════════════════════════════════════════════╗${NC}"
        echo -e "${MAGENTA}║           Модуль 1: Каскадный мост (NAT / socat)             ║${NC}"
        echo -e "${MAGENTA}╚══════════════════════════════════════════════════════════════╝${NC}"
        echo ""
        echo -e "${CYAN}── iptables (IPv4 -> IPv4) ────────────────────────────────────${NC}"
        echo -e "  1) Настроить ${CYAN}AmneziaWG / WireGuard${NC} (UDP)"
        echo -e "  2) Настроить ${CYAN}VLESS / XRay${NC} (TCP)"
        echo -e "  3) Настроить ${CYAN}TProxy / MTProto${NC} (TCP)"
        echo -e "  4) Создать ${YELLOW}Кастомное правило${NC} (разные порты входа/выхода)"
        echo -e "  5) Показать все активные правила (iptables + socat)"
        echo -e "  6) ${RED}Удалить одно правило (iptables)${NC}"
        echo -e "  7) ${RED}Сбросить ВСЕ правила iptables${NC}"
        echo ""
        echo -e "${CYAN}── socat relay (IPv4 -> IPv6) ─────────────────────────────────${NC}"
        echo -e "  8) Добавить ${GREEN}socat relay${NC} (IPv4 вход -> IPv6 выход)"
        echo -e "  9) Список активных ${GREEN}socat relay${NC}"
        echo -e " 10) ${RED}Удалить socat relay${NC}"
        echo ""
        echo -e " 11) Инструкция по каскаду"
        echo -e " 12) Фаервол UFW для этого сервера (статус: $(ufw_short_badge))"
        echo -e "  0) Назад в главное меню"
        echo -e "──────────────────────────────────────────────────────────────"
        local choice=""
        read -rp "Ваш выбор: " choice

        case "$choice" in
            1)  bridge_configure_same_port_interactive "udp" "AmneziaWG" ;;
            2)  bridge_configure_same_port_interactive "tcp" "VLESS" ;;
            3)  bridge_configure_same_port_interactive "tcp" "MTProto/TProxy" ;;
            4)  bridge_configure_custom_interactive ;;
            5)  echo ""; bridge_print_iptables_rules; echo ""; bridge_print_socat_relays; pause_enter ;;
            6)  bridge_delete_iptables_interactive ;;
            7)  bridge_flush_all 0; pause_enter ;;
            8)  bridge_configure_socat_interactive ;;
            9)  echo ""; bridge_print_socat_relays; pause_enter ;;
            10) bridge_delete_socat_interactive ;;
            11) bridge_show_instructions ;;
            12) ufw_menu ;;
            0)  return 0 ;;
            *)  ;;
        esac
    done
}

bridge_cli() {
    local subcmd="${1:-menu}"
    shift || true

    case "$subcmd" in
        menu)
            bridge_menu
            ;;
        list|status)
            bridge_print_iptables_rules
            echo ""
            bridge_print_socat_relays
            ;;
        add)
            [[ $# -lt 3 ]] && die "Использование: kaskad bridge add <udp|tcp> <in_port> <target_ipv4> [out_port]"
            local proto="$1" in_port="$2" target_ip="$3" out_port="${4:-$2}"
            bridge_apply_iptables_rule "$proto" "$in_port" "$out_port" "$target_ip" "CLI Rule"
            ;;
        add-ipv6)
            [[ $# -lt 3 ]] && die "Использование: kaskad bridge add-ipv6 <udp|tcp> <in_port> <target_ipv6> [out_port]"
            local proto="$1" in_port="$2" target_ipv6="$3" out_port="${4:-$2}"
            bridge_apply_socat_relay "$proto" "$in_port" "$target_ipv6" "$out_port"
            ;;
        del|delete|rm)
            [[ $# -lt 2 ]] && die "Использование: kaskad bridge del <udp|tcp> <in_port>"
            bridge_delete_by_port "$1" "$2"
            ;;
        flush)
            local force=0
            [[ "${1:-}" == "--yes" || "${1:-}" == "-y" ]] && force=1
            bridge_flush_all "$force"
            ;;
        *)
            die "Неизвестная команда bridge: ${subcmd}. Доступно: menu, list, add, add-ipv6, del, flush"
            ;;
    esac
}
