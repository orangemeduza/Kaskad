#!/bin/bash
# Согласование системного Caddy (systemd, /etc/caddy) со стеком Docker Kaskad (kaskad-caddy).

# 1 — хотя бы один модуль Kaskad в режиме caddy (HTTPS через контейнер).
vpn_compute_need_caddy() {
    local mode domain sui_mode sui_domain agh_mode agh_domain agh_doh agh_enabled need=0

    mode=$(env_get "$VPN_ENV_FILE" "WEB_UI_MODE" "public")
    [[ "$mode" == "caddy" ]] && need=1

    if [[ -f "$ROUTING_ENV_FILE" ]]; then
        sui_mode=$(env_get "$ROUTING_ENV_FILE" "SUI_WEB_MODE" "local")
        sui_domain=$(env_get "$ROUTING_ENV_FILE" "SUI_WEB_DOMAIN" "")
        [[ "$sui_mode" == "caddy" && -n "$sui_domain" ]] && need=1

        agh_enabled=$(env_get "$ROUTING_ENV_FILE" "AGH_ENABLED" "0")
        agh_mode=$(env_get "$ROUTING_ENV_FILE" "AGH_WEB_MODE" "local")
        agh_domain=$(env_get "$ROUTING_ENV_FILE" "AGH_WEB_DOMAIN" "")
        agh_doh=$(env_get "$ROUTING_ENV_FILE" "AGH_DOH_ENABLED" "0")
        [[ "$agh_enabled" == "1" && "$agh_mode" == "caddy" && -n "$agh_domain" ]] && need=1
        [[ "$agh_doh" == "1" && -n "$agh_domain" ]] && need=1
    fi

    echo "$need"
}

kaskad_system_caddy_unit_exists() {
    systemctl cat caddy.service &>/dev/null
}

kaskad_system_caddy_is_managed() {
    local f="${1:-/etc/caddy/Caddyfile}"
    [[ -f "$f" ]] || return 1
    grep -qE 'reverse_proxy[[:space:]]+(127\.0\.0\.1:54845|127\.0\.0\.1:2095|amneziawg-ui:54845|kaskad-sui:2095|kaskad-adguard:80)' "$f"
}

# Останавливает/отключает systemd Caddy, если он публикует сервисы Kaskad вне Docker-стека.
kaskad_reconcile_system_caddy() {
    local need_caddy="${1:-0}"

    kaskad_system_caddy_unit_exists || return 0

    if [[ "$need_caddy" -eq 1 ]]; then
        if systemctl is-active --quiet caddy.service 2>/dev/null; then
            log_info "Системный Caddy занимает 80/443 — останавливаю в пользу контейнера kaskad-caddy..."
            systemctl stop caddy.service 2>/dev/null || true
            systemctl disable caddy.service 2>/dev/null || true
            log_ok "Системный Caddy отключён (HTTPS обслуживает kaskad-caddy)."
        fi
        return 0
    fi

    if ! kaskad_system_caddy_is_managed; then
        return 0
    fi

    if systemctl is-active --quiet caddy.service 2>/dev/null || systemctl is-enabled --quiet caddy.service 2>/dev/null; then
        local ts bak="/etc/caddy/Caddyfile.bak.kaskad.$(date +%Y%m%d%H%M%S)"
        cp -a /etc/caddy/Caddyfile "$bak" 2>/dev/null || true
        log_info "Отключаю устаревший системный Caddy (режимы Web UI без caddy); бэкап: ${bak}"
        cat > /etc/caddy/Caddyfile <<'EOF'
# HTTPS reverse proxy для модулей Kaskad отключён (ни один модуль не в режиме caddy).
# Восстановите из Caddyfile.bak.kaskad.* или включите режим caddy в kaskad vpn / routing / adguard.
EOF
        systemctl stop caddy.service 2>/dev/null || true
        systemctl disable caddy.service 2>/dev/null || true
        log_ok "Панели Kaskad больше не публикуются на 80/443 через системный Caddy."
    fi
}