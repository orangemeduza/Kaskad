#!/bin/bash
# Системные настройки ядра (BBR, IP Forwarding), пакеты и фаервол (UFW / iptables)

ensure_base_packages() {
    local pkgs_needed=()
    command -v curl    &>/dev/null || pkgs_needed+=("curl")
    command -v openssl &>/dev/null || pkgs_needed+=("openssl")
    command -v python3 &>/dev/null || pkgs_needed+=("python3")
    dpkg -s ca-certificates &>/dev/null || pkgs_needed+=("ca-certificates")

    if [[ ${#pkgs_needed[@]} -gt 0 ]]; then
        log_info "Установка базовых пакетов: ${pkgs_needed[*]}..."
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq >/dev/null
        apt-get install -y -qq "${pkgs_needed[@]}" >/dev/null
    fi
}

ensure_bridge_packages() {
    local pkgs_needed=()
    dpkg -s iptables-persistent &>/dev/null || pkgs_needed+=("iptables-persistent" "netfilter-persistent")
    dpkg -s socat               &>/dev/null || pkgs_needed+=("socat")

    if [[ ${#pkgs_needed[@]} -gt 0 ]]; then
        log_info "Установка пакетов моста: ${pkgs_needed[*]}..."
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq >/dev/null
        apt-get install -y -qq "${pkgs_needed[@]}" >/dev/null
    fi
}

enable_forwarding_and_bbr() {
    local sysctl_file="/etc/sysctl.d/99-kaskad.conf"
    mkdir -p /etc/sysctl.d

    cat > "$sysctl_file" <<'EOF'
# Managed by Kaskad
net.ipv4.ip_forward=1
net.ipv4.conf.all.src_valid_mark=1
net.ipv6.conf.all.disable_ipv6=0
net.ipv6.conf.all.forwarding=1
net.ipv6.conf.default.forwarding=1
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
kernel.panic=10
EOF

    sysctl -p "$sysctl_file" >/dev/null 2>&1 || true
}

ensure_kernel_panic_timeout() {
    local timeout_sec="${1:-10}"
    local sysctl_file="/etc/sysctl.d/99-kaskad.conf"
    mkdir -p /etc/sysctl.d

    if [[ ! -f "$sysctl_file" ]]; then
        enable_forwarding_and_bbr
    elif grep -q '^kernel\.panic=' "$sysctl_file" 2>/dev/null; then
        sed -i "s/^kernel\.panic=.*/kernel.panic=${timeout_sec}/" "$sysctl_file"
    else
        printf '\nkernel.panic=%s\n' "$timeout_sec" >> "$sysctl_file"
    fi

    sysctl -qw "kernel.panic=${timeout_sec}" >/dev/null 2>&1 || true
}

save_iptables_persistent() {
    if command -v netfilter-persistent &>/dev/null; then
        netfilter-persistent save >/dev/null 2>&1 || true
    fi
}

fw_is_ufw_active() {
    command -v ufw &>/dev/null && LC_ALL=C ufw status 2>/dev/null | grep -q "Status: active"
}

fw_is_docker_ufw_hooked() {
    [[ -f /etc/ufw/after.rules ]] || return 1
    grep -q "^# BEGIN KASKAD UFW DOCKER" /etc/ufw/after.rules 2>/dev/null || return 1
    if fw_is_ufw_active && command -v iptables &>/dev/null; then
        iptables -S DOCKER-USER 2>/dev/null | grep -q "ufw-user-forward" || return 1
    fi
    return 0
}

fw_open_port() {
    local port="$1"
    local proto="$2"
    [[ -z "$port" || -z "$proto" ]] && return 0

    if fw_is_ufw_active; then
        if declare -F ufw_sync_all &>/dev/null; then
            ufw_sync_all
        else
            ufw allow "${port}/${proto}" >/dev/null 2>&1 || true
            ufw route allow proto "$proto" from any to any port "$port" >/dev/null 2>&1 || true
        fi
    else
        if command -v iptables &>/dev/null; then
            iptables -C INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null \
                || iptables -A INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null || true
            save_iptables_persistent
        fi
    fi
}

fw_close_port() {
    local port="$1"
    local proto="$2"
    [[ -z "$port" || -z "$proto" ]] && return 0

    if fw_is_ufw_active; then
        ufw delete allow "${port}/${proto}" >/dev/null 2>&1 || true
        ufw route delete allow proto "$proto" from any to any port "$port" >/dev/null 2>&1 || true
        if declare -F ufw_sync_all &>/dev/null; then
            ufw_sync_all
        fi
    fi
    if command -v iptables &>/dev/null; then
        while iptables -D INPUT -p "$proto" --dport "$port" -j ACCEPT 2>/dev/null; do :; done
        save_iptables_persistent
    fi
}

show_system_tuning_menu() {
    clear
    echo -e "${MAGENTA}╔══════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${MAGENTA}║            Системные параметры и ускорение (BBR)             ║${NC}"
    echo -e "${MAGENTA}╚══════════════════════════════════════════════════════════════╝${NC}"
    echo ""
    local cc ipf ip6f kpanic pub_ip ufw_state docker_state
    cc=$(sysctl -n net.ipv4.tcp_congestion_control 2>/dev/null || echo "unknown")
    ipf=$(sysctl -n net.ipv4.ip_forward 2>/dev/null || echo "0")
    ip6f=$(sysctl -n net.ipv6.conf.all.forwarding 2>/dev/null || echo "0")
    kpanic=$(sysctl -n kernel.panic 2>/dev/null || echo "0")
    pub_ip=$(detect_public_ipv4)
    if fw_is_ufw_active; then
        if fw_is_docker_ufw_hooked; then
            ufw_state="active (+ защита Docker)"
        else
            ufw_state="active (БЕЗ защиты Docker!)"
        fi
    else
        ufw_state="inactive"
    fi
    if command -v docker &>/dev/null && systemctl is-active --quiet docker 2>/dev/null; then
        docker_state="running ($(docker --version 2>/dev/null | awk '{print $3}' | tr -d ','))"
    else
        docker_state="not installed / stopped"
    fi

    echo -e "  Публичный IPv4 : ${CYAN}${pub_ip:-не определён}${NC}"
    echo -e "  Ядро Linux     : ${WHITE}$(uname -r)${NC}"
    echo -e "  TCP Congestion : ${GREEN}${cc}${NC}"
    echo -e "  IPv4 Forward   : ${GREEN}${ipf}${NC}"
    echo -e "  IPv6 Forward   : ${GREEN}${ip6f}${NC}"
    echo -e "  Kernel Panic   : ${GREEN}${kpanic}s${NC}"
    echo -e "  UFW Firewall   : ${YELLOW}${ufw_state}${NC}"
    echo -e "  Docker         : ${CYAN}${docker_state}${NC}"
    echo ""

    if prompt_yes_no "Применить/обновить оптимизацию сети (BBR + IPv4/IPv6 Forwarding)?" "y"; then
        enable_forwarding_and_bbr
        log_ok "Параметры ядра (BBR + Forwarding) активированы и сохранены в /etc/sysctl.d/99-kaskad.conf."
    fi
    pause_enter
}
