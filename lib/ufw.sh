#!/bin/bash
# Модуль управления фаерволом UFW с защитой портов Docker (DOCKER-USER) и поддержкой каскадного моста

KASKAD_UFW_MARKER_BEGIN="# BEGIN KASKAD UFW DOCKER"
KASKAD_UFW_MARKER_END="# END KASKAD UFW DOCKER"

ensure_ufw_package() {
    if command -v ufw &>/dev/null; then
        return 0
    fi
    log_info "Устанавливаю пакет ufw..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >/dev/null
    apt-get install -y -qq ufw >/dev/null || die "Не удалось установить пакет ufw."
}

# Гарантирует, что при загрузке ОС ufw.service стартует ПОСЛЕ netfilter-persistent.service,
# чтобы восстановление DNAT/MASQUERADE на каскадном мосту не перезатирало цепочки фильтрации UFW
ufw_ensure_boot_order() {
    local dropin_dir="/etc/systemd/system/ufw.service.d"
    mkdir -p "$dropin_dir"
    cat > "${dropin_dir}/kaskad-order.conf" <<'EOF'
[Unit]
After=netfilter-persistent.service
EOF
    systemctl daemon-reload >/dev/null 2>&1 || true
}

# Проверяет, доступен ли IPv6 в ядре (на некоторых OpenVZ/KVM VPS IPv6 отключён и IPV6=yes ломает ufw enable)
_ufw_host_has_ipv6() {
    [[ -f /proc/net/if_inet6 ]] || return 1
    local dis
    dis=$(sysctl -n net.ipv6.conf.all.disable_ipv6 2>/dev/null || echo "0")
    [[ "$dis" != "1" ]]
}

# Автоопределение всех активных и настроенных TCP-портов SSH (защита от потери доступа)
ufw_detect_ssh_ports() {
    local candidates=() p

    # 1. Порт текущей активной SSH-сессии администратора
    if [[ -n "${SSH_CONNECTION:-}" ]]; then
        p=$(printf '%s' "$SSH_CONNECTION" | awk '{print $4}')
        is_valid_port "$p" && candidates+=("$p")
    fi

    # 2. Сохранённые в /etc/kaskad/ufw.env SSH-порты
    local saved_ssh
    saved_ssh=$(env_get "$UFW_ENV_FILE" "UFW_SSH_PORTS" "")
    if [[ -n "$saved_ssh" ]]; then
        local IFS=','
        for p in $saved_ssh; do
            is_valid_port "$p" && candidates+=("$p")
        done
    fi

    # 3. Эффективный конфиг sshd -T
    if command -v sshd &>/dev/null; then
        while IFS= read -r p; do
            is_valid_port "$p" && candidates+=("$p")
        done < <(sshd -T 2>/dev/null | awk '/^port / {print $2}' || true)
    fi

    # 4. Systemd socket activation (Ubuntu 24.04 ssh.socket)
    if command -v systemctl &>/dev/null; then
        while IFS= read -r p; do
            is_valid_port "$p" && candidates+=("$p")
        done < <(systemctl cat ssh.socket 2>/dev/null | awk -F= '/^[[:space:]]*ListenStream=/ {
            val=$2; gsub(/[[:space:]]/, "", val)
            if (val ~ /^[0-9]+$/) print val
            else if (match(val, /:[0-9]+$/)) print substr(val, RSTART+1)
        }' || true)
    fi

    # 5. Фактически слушающие сокеты sshd в ss (исключая loopback: X11 forwarding 6010+, ssh -R)
    if command -v ss &>/dev/null; then
        while IFS= read -r p; do
            is_valid_port "$p" && candidates+=("$p")
        done < <(ss -tlnp 2>/dev/null | awk '/"sshd"/ {
            addr=$4
            if (addr ~ /^127\./ || addr ~ /^\[?::1\]?[%:]/ || addr ~ /^\[?::ffff:127\./) next
            if (match(addr, /:[0-9]+$/)) print substr(addr, RSTART+1)
        }' || true)
    fi

    # 6. Прямое чтение /etc/ssh/sshd_config и sshd_config.d/*.conf
    local cfg
    for cfg in /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf; do
        [[ -f "$cfg" ]] || continue
        while IFS= read -r p; do
            is_valid_port "$p" && candidates+=("$p")
        done < <(awk '/^[[:space:]]*[Pp]ort[[:space:]]+[0-9]+/ {print $2}' "$cfg" 2>/dev/null || true)
    done

    # Фоллбэк на 22, если ни один источник ничего не вернул
    if [[ ${#candidates[@]} -eq 0 ]]; then
        candidates+=("22")
    fi

    local raw_csv=""
    for p in "${candidates[@]}"; do
        raw_csv="${raw_csv:+${raw_csv},}${p}"
    done
    normalize_port_list "$raw_csv"
}

# Настройка /etc/default/ufw и внедрение блока DOCKER-USER в /etc/ufw/after.rules и /etc/ufw/after6.rules
ufw_install_docker_hooks() {
    ensure_ufw_package
    ufw_ensure_boot_order

    local ufw_default="/etc/default/ufw"
    if [[ -f "$ufw_default" ]]; then
        sed -i 's/^DEFAULT_FORWARD_POLICY=.*/DEFAULT_FORWARD_POLICY="DROP"/' "$ufw_default" 2>/dev/null || true
        if _ufw_host_has_ipv6; then
            sed -i 's/^IPV6=.*/IPV6=yes/' "$ufw_default" 2>/dev/null || true
        else
            sed -i 's/^IPV6=.*/IPV6=no/' "$ufw_default" 2>/dev/null || true
        fi
    fi

    py3_cmd - "/etc/ufw/after.rules" "/etc/ufw/after6.rules" <<'PY'
import pathlib, re, shutil, sys

v4_path = pathlib.Path(sys.argv[1])
v6_path = pathlib.Path(sys.argv[2])

def build_block(fwd_chain: str, deny_chain: str) -> str:
    return f"""# BEGIN KASKAD UFW DOCKER
*filter
:{fwd_chain} - [0:0]
:{deny_chain} - [0:0]
:DOCKER-USER - [0:0]
-F DOCKER-USER
-F {deny_chain}

# Разрешаем установленные соединения и ответы
-A DOCKER-USER -m conntrack --ctstate RELATED,ESTABLISHED -j RETURN

# Разрешаем трафик с loopback и исходящий/межконтейнерный трафик из сетей Docker (VPN-клиенты, бот, Caddy)
-A DOCKER-USER -i lo -j RETURN
-A DOCKER-USER -i docker+ -j RETURN
-A DOCKER-USER -i br-+ -j RETURN

# Внешние входящие подключения к опубликованным портам контейнеров проверяем через правила UFW (ufw route allow)
-A DOCKER-USER -o docker+ -m conntrack --ctstate DNAT -j {fwd_chain}
-A DOCKER-USER -o br-+ -m conntrack --ctstate DNAT -j {fwd_chain}

# Любой иной внешний трафик к контейнерам блокируем
-A DOCKER-USER -o docker+ -j {deny_chain}
-A DOCKER-USER -o br-+ -j {deny_chain}

# Транзитный трафик вне Docker (например каскадный мост eth0 -> eth0) передаём дальше в цепочки UFW
-A DOCKER-USER -j RETURN

-A {deny_chain} -m limit --limit 3/min --limit-burst 10 -j LOG --log-prefix "[UFW DOCKER BLOCK] "
-A {deny_chain} -j DROP
COMMIT
# END KASKAD UFW DOCKER
"""

def patch_file(path: pathlib.Path, fwd_chain: str, deny_chain: str) -> None:
    if not path.exists():
        return
    bak = path.with_name(path.name + ".bak-kaskad")
    if not bak.exists():
        shutil.copy2(path, bak)

    text = path.read_text(encoding="utf-8", errors="replace")
    # Удаляем старый блок Kaskad и возможный конфликтующий блок стороннего ufw-docker
    text = re.sub(r"\n?# BEGIN KASKAD UFW DOCKER.*?# END KASKAD UFW DOCKER\n?", "\n", text, flags=re.S)
    text = re.sub(r"\n?# BEGIN UFW AND DOCKER.*?# END UFW AND DOCKER\n?", "\n", text, flags=re.S)
    text = text.rstrip() + "\n\n" + build_block(fwd_chain, deny_chain)
    path.write_text(text, encoding="utf-8", newline="\n")

patch_file(v4_path, "ufw-user-forward", "ufw-docker-logging-deny")
patch_file(v6_path, "ufw6-user-forward", "ufw6-docker-logging-deny")
PY
}

# Удаляет интеграцию DOCKER-USER из файлов UFW и очищает живую цепочку DOCKER-USER в ядре
ufw_remove_docker_hooks() {
    py3_cmd - "/etc/ufw/after.rules" "/etc/ufw/after6.rules" <<'PY'
import pathlib, re, sys

for raw in sys.argv[1:]:
    p = pathlib.Path(raw)
    if not p.exists():
        continue
    text = p.read_text(encoding="utf-8", errors="replace")
    cleaned = re.sub(r"\n?# BEGIN KASKAD UFW DOCKER.*?# END KASKAD UFW DOCKER\n?", "\n", text, flags=re.S)
    if cleaned != text:
        p.write_text(cleaned.rstrip() + "\n", encoding="utf-8", newline="\n")
PY

    if command -v iptables &>/dev/null && iptables -L DOCKER-USER -n &>/dev/null; then
        iptables -F DOCKER-USER 2>/dev/null || true
        iptables -A DOCKER-USER -j RETURN 2>/dev/null || true
        iptables -F ufw-docker-logging-deny 2>/dev/null || true
    fi
    if command -v ip6tables &>/dev/null && ip6tables -L DOCKER-USER -n &>/dev/null; then
        ip6tables -F DOCKER-USER 2>/dev/null || true
        ip6tables -A DOCKER-USER -j RETURN 2>/dev/null || true
        ip6tables -F ufw6-docker-logging-deny 2>/dev/null || true
    fi
}

# Добавление одиночного правила UFW с подавлением лишнего вывода
_ufw_add_host_rule() {
    local port="$1" proto="$2" tag="$3"
    ufw allow "${port}/${proto}" comment "$tag" >/dev/null 2>&1 || ufw allow "${port}/${proto}" >/dev/null 2>&1 || true
}

_ufw_add_route_rule() {
    local proto="$1" dst_ip="$2" dst_port="$3" tag="$4"
    if [[ -z "$dst_ip" || "$dst_ip" == "any" ]]; then
        ufw route allow proto "$proto" from any to any port "$dst_port" comment "$tag" >/dev/null 2>&1 \
            || ufw route allow proto "$proto" from any to any port "$dst_port" >/dev/null 2>&1 || true
    else
        ufw route allow proto "$proto" from any to "$dst_ip" port "$dst_port" comment "$tag" >/dev/null 2>&1 \
            || ufw route allow proto "$proto" from any to "$dst_ip" port "$dst_port" >/dev/null 2>&1 || true
    fi
}

# Синхронизирует все правила UFW с текущим состоянием сервера (SSH + Мост + VPN/Caddy + кастомные порты)
ufw_sync_all() {
    command -v ufw &>/dev/null || return 0
    ensure_kaskad_dirs

    # Если UFW активен, но хук Docker ещё не прописан (например, UFW включали вручную до Kaskad) — ставим хук
    if fw_is_ufw_active && ! fw_is_docker_ufw_hooked; then
        log_info "Обнаружен активный UFW без защиты Docker — добавляю правила DOCKER-USER..."
        ufw_install_docker_hooks
    fi

    local desired_tags=()
    local p tag

    # 1. Порты SSH (всегда открыты в первую очередь)
    local ssh_ports
    ssh_ports=$(ufw_detect_ssh_ports)
    env_set "$UFW_ENV_FILE" "UFW_SSH_PORTS" "$ssh_ports"
    local IFS=','
    for p in $ssh_ports; do
        [[ -z "$p" ]] && continue
        tag="kaskad:ssh:${p}/tcp"
        _ufw_add_host_rule "$p" "tcp" "$tag"
        desired_tags+=("$tag")
    done

    # 2. Конечный сервер: модуль VPN (AmneziaWG UI + опциональный Caddy)
    if [[ -f "$VPN_ENV_FILE" ]]; then
        local udp_ports web_mode web_port
        udp_ports=$(env_get "$VPN_ENV_FILE" "AWG_UDP_PORTS" "54844")
        web_mode=$(env_get "$VPN_ENV_FILE" "WEB_UI_MODE" "public")
        web_port=$(env_get "$VPN_ENV_FILE" "WEB_UI_PORT" "54845")

        local IFS=','
        for p in $udp_ports; do
            [[ -z "$p" ]] && continue
            tag="kaskad:auto:vpn-udp:${p}"
            _ufw_add_host_rule "$p" "udp" "$tag"
            _ufw_add_route_rule "udp" "any" "$p" "$tag"
            desired_tags+=("$tag")
        done

        if [[ "$web_mode" == "public" ]]; then
            tag="kaskad:auto:vpn-webui:${web_port}"
            # Хостовый порт (для IPv6 docker-proxy) + внутренний порт контейнера 54845 (после DNAT)
            _ufw_add_host_rule "$web_port" "tcp" "$tag"
            _ufw_add_route_rule "tcp" "any" "54845" "$tag"
            desired_tags+=("$tag")
        elif [[ "$web_mode" == "caddy" ]]; then
            tag="kaskad:auto:caddy:80/tcp"
            _ufw_add_host_rule "80" "tcp" "$tag"
            _ufw_add_route_rule "tcp" "any" "80" "$tag"
            desired_tags+=("$tag")

            tag="kaskad:auto:caddy:443/tcp"
            _ufw_add_host_rule "443" "tcp" "$tag"
            _ufw_add_route_rule "tcp" "any" "443" "$tag"
            desired_tags+=("$tag")

            tag="kaskad:auto:caddy:443/udp"
            _ufw_add_host_rule "443" "udp" "$tag"
            _ufw_add_route_rule "udp" "any" "443" "$tag"
            desired_tags+=("$tag")
        fi
        # При web_mode == "local" внешний доступ к 54845 не добавляется и старые правила будут удалены ниже
    fi

    # 2b. Конечный сервер: веб-панель маршрутизации S-UI (sing-box)
    if [[ -f "$ROUTING_ENV_FILE" ]]; then
        local sui_mode sui_port
        sui_mode=$(env_get "$ROUTING_ENV_FILE" "SUI_WEB_MODE" "local")
        sui_port=$(env_get "$ROUTING_ENV_FILE" "SUI_WEB_PORT" "2095")

        if [[ "$sui_mode" == "public" ]] && is_valid_port "$sui_port"; then
            tag="kaskad:auto:sui-webui:${sui_port}"
            _ufw_add_host_rule "$sui_port" "tcp" "$tag"
            _ufw_add_route_rule "tcp" "any" "2095" "$tag"
            desired_tags+=("$tag")
        elif [[ "$sui_mode" == "caddy" ]]; then
            tag="kaskad:auto:caddy:80/tcp"
            _ufw_add_host_rule "80" "tcp" "$tag"
            _ufw_add_route_rule "tcp" "any" "80" "$tag"
            desired_tags+=("$tag")

            tag="kaskad:auto:caddy:443/tcp"
            _ufw_add_host_rule "443" "tcp" "$tag"
            _ufw_add_route_rule "tcp" "any" "443" "$tag"
            desired_tags+=("$tag")

            tag="kaskad:auto:caddy:443/udp"
            _ufw_add_host_rule "443" "udp" "$tag"
            _ufw_add_route_rule "udp" "any" "443" "$tag"
            desired_tags+=("$tag")
        fi

        if [[ "$(env_get "$ROUTING_ENV_FILE" "AGH_ENABLED" "0")" == "1" ]]; then
            local agh_mode agh_port agh_doh
            agh_mode=$(env_get "$ROUTING_ENV_FILE" "AGH_WEB_MODE" "local")
            agh_port=$(env_get "$ROUTING_ENV_FILE" "AGH_WEB_PORT" "3080")
            agh_doh=$(env_get "$ROUTING_ENV_FILE" "AGH_DOH_ENABLED" "0")

            if [[ "$agh_mode" == "public" ]] && is_valid_port "$agh_port"; then
                tag="kaskad:auto:agh-webui:${agh_port}"
                _ufw_add_host_rule "$agh_port" "tcp" "$tag"
                _ufw_add_route_rule "tcp" "any" "80" "$tag"
                desired_tags+=("$tag")
            fi
            if [[ "$agh_doh" == "1" ]]; then
                tag="kaskad:auto:agh-dot:853/tcp"
                _ufw_add_host_rule "853" "tcp" "$tag"
                _ufw_add_route_rule "tcp" "any" "853" "$tag"
                desired_tags+=("$tag")
            fi
        fi
    fi

    # 3. Каскадный сервер: правила моста (iptables DNAT IPv4->IPv4 и socat IPv4->IPv6)
    if command -v iptables &>/dev/null; then
        local line b_port b_proto b_dest b_ip b_out_port
        while IFS= read -r line; do
            [[ "$line" != "-A PREROUTING"* || "$line" != *"DNAT"* ]] && continue
            # Пропускаем внутренние цепочки самого Docker (в PREROUTING у моста прямые правила -p proto --dport ... -j DNAT)
            b_port=$(echo "$line" | grep -oP '(?<=--dport )\d+' || true)
            b_proto=$(echo "$line" | grep -oP '(?<=-p )\w+' || true)
            b_dest=$(echo "$line" | grep -oP '(?<=--to-destination )[\d\.:]+' || true)
            if [[ -n "$b_port" && -n "$b_proto" && -n "$b_dest" ]]; then
                b_ip="${b_dest%:*}"
                b_out_port="${b_dest##*:}"
                if is_valid_port "$b_out_port" && [[ -n "$b_ip" ]]; then
                    tag="kaskad:auto:bridge-dnat:${b_proto}:${b_port}->${b_ip}:${b_out_port}"
                    _ufw_add_route_rule "$b_proto" "$b_ip" "$b_out_port" "$tag"
                    desired_tags+=("$tag")
                fi
            fi
        done < <(iptables -t nat -S PREROUTING 2>/dev/null || true)
    fi

    local svc_file svc_name s_proto s_port
    for svc_file in /etc/systemd/system/kaskad-socat-*.service; do
        [[ -f "$svc_file" ]] || continue
        svc_name=$(basename "$svc_file" .service)
        s_proto=$(echo "$svc_name" | grep -oP '(?<=kaskad-socat-)\w+(?=-\d+$)' || true)
        s_port=$(echo "$svc_name" | grep -oP '\d+$' || true)
        if [[ -n "$s_proto" && -n "$s_port" ]]; then
            tag="kaskad:auto:bridge-socat:${s_proto}:${s_port}"
            _ufw_add_host_rule "$s_port" "$s_proto" "$tag"
            desired_tags+=("$tag")
        fi
    done

    # 4. Пользовательские кастомные порты из /etc/kaskad/ufw.env
    # Формат записи через запятую: <port>/<proto>:<both|host|docker>[:<container_port>]
    local custom_csv entry spec mode cport hport hproto
    custom_csv=$(env_get "$UFW_ENV_FILE" "UFW_CUSTOM_RULES" "")
    if [[ -n "$custom_csv" ]]; then
        local IFS=','
        for entry in $custom_csv; do
            [[ -z "$entry" ]] && continue
            IFS=':' read -r spec mode cport <<< "$entry"
            hport="${spec%/*}"
            hproto="${spec#*/}"
            mode="${mode:-both}"
            is_valid_port "$hport" || continue
            [[ "$hproto" != "tcp" && "$hproto" != "udp" ]] && continue

            if [[ "$mode" == "host" ]]; then
                tag="kaskad:custom:${hport}/${hproto}:host"
                _ufw_add_host_rule "$hport" "$hproto" "$tag"
                desired_tags+=("$tag")
            elif [[ "$mode" == "docker" ]]; then
                cport="${cport:-$hport}"
                is_valid_port "$cport" || continue
                tag="kaskad:custom:${hport}/${hproto}:docker:${cport}"
                _ufw_add_host_rule "$hport" "$hproto" "$tag"
                _ufw_add_route_rule "$hproto" "any" "$cport" "$tag"
                desired_tags+=("$tag")
            else
                tag="kaskad:custom:${hport}/${hproto}:both"
                _ufw_add_host_rule "$hport" "$hproto" "$tag"
                _ufw_add_route_rule "$hproto" "any" "$hport" "$tag"
                desired_tags+=("$tag")
            fi
        done
    fi

    # 5. Если UFW активен — удаляем устаревшие правила kaskad:* и перезагружаем цепочки
    if fw_is_ufw_active; then
        local numbered_out stale_nums num
        numbered_out=$(LC_ALL=C ufw status numbered 2>/dev/null || true)
        stale_nums=$(STATUS_TEXT="$numbered_out" DESIRED_JOINED="$(printf '%s\n' "${desired_tags[@]:-}")" py3_cmd - <<'PY'
import os, re

status_text = os.environ.get("STATUS_TEXT", "")
desired = {line.strip() for line in os.environ.get("DESIRED_JOINED", "").splitlines() if line.strip()}

to_delete = []
for line in status_text.splitlines():
    m = re.match(r"^\[\s*(\d+)\].*?#\s*(kaskad:\S+)", line)
    if not m:
        continue
    rule_num = int(m.group(1))
    tag = m.group(2).strip()
    if tag not in desired:
        to_delete.append(rule_num)

for n in sorted(set(to_delete), reverse=True):
    print(n)
PY
)
        if [[ -n "$stale_nums" ]]; then
            while IFS= read -r num; do
                [[ -n "$num" ]] && ufw --force delete "$num" >/dev/null 2>&1 || true
            done <<< "$stale_nums"
        fi

        ufw reload >/dev/null 2>&1 || true

        # Гарантируем, что у работающего Docker в цепочке FORWARD сохранился переход в DOCKER-USER
        if command -v docker &>/dev/null && systemctl is-active --quiet docker 2>/dev/null; then
            if ! iptables -C FORWARD -j DOCKER-USER 2>/dev/null; then
                systemctl restart docker >/dev/null 2>&1 || true
                ufw reload >/dev/null 2>&1 || true
            fi
        fi

        save_iptables_persistent
    fi
}

# Включение и полная настройка UFW + защиты Docker
ufw_enable_apply() {
    local extra_ssh="${1:-}"
    ensure_base_packages
    ensure_kaskad_dirs
    ensure_ufw_package

    if [[ -n "$extra_ssh" ]]; then
        local cur_ssh merged_ssh
        cur_ssh=$(ufw_detect_ssh_ports)
        merged_ssh=$(normalize_port_list "${cur_ssh},${extra_ssh}")
        env_set "$UFW_ENV_FILE" "UFW_SSH_PORTS" "$merged_ssh"
    fi

    log_info "Настраиваю политики UFW и защиту цепочки DOCKER-USER..."
    ufw_install_docker_hooks

    ufw default deny incoming >/dev/null 2>&1 || true
    ufw default allow outgoing >/dev/null 2>&1 || true
    ufw default deny routed >/dev/null 2>&1 || true

    # Сначала прописываем все нужные правила (включая SSH), и только затем включаем UFW
    ufw_sync_all

    log_info "Активирую UFW..."
    ufw --force enable >/dev/null 2>&1 || die "Ошибка при включении UFW (проверьте вывод 'ufw --force enable')."
    ufw reload >/dev/null 2>&1 || true

    # Повторный проход для очистки возможных старых правил и фиксации persistent-состояния
    ufw_sync_all

    local ssh_ports
    ssh_ports=$(env_get "$UFW_ENV_FILE" "UFW_SSH_PORTS" "22")
    log_ok "UFW активирован! Защита портов Docker (DOCKER-USER) включена. Разрешённые SSH-порты: ${ssh_ports}"
    if declare -F fail2ban_prompt_enable_if_inactive &>/dev/null; then
        fail2ban_prompt_enable_if_inactive "этого сервера"
    elif declare -F fail2ban_sync &>/dev/null && fail2ban_is_active 2>/dev/null; then
        fail2ban_sync
    fi
}

ufw_enable_interactive() {
    echo -e "\n${CYAN}--- Включение и настройка UFW (+ защита Docker и моста) ---${NC}"
    ensure_kaskad_dirs

    local detected_ssh chosen_ssh=""
    detected_ssh=$(ufw_detect_ssh_ports)
    echo -e "  Автоматически определён(ы) порт(ы) SSH: ${GREEN}${detected_ssh}${NC}"
    echo -e "  ${WHITE}Эти порты будут гарантированно открыты до активации фаервола.${NC}"

    while true; do
        prompt_input chosen_ssh "Подтвердите порт(ы) SSH через запятую" "$detected_ssh"
        if is_valid_port_list "$chosen_ssh"; then
            chosen_ssh=$(normalize_port_list "$chosen_ssh")
            break
        fi
        log_error "Укажите корректные номера портов (1..65535 через запятую)."
    done

    env_set "$UFW_ENV_FILE" "UFW_SSH_PORTS" "$chosen_ssh"
    ufw_enable_apply "$chosen_ssh"
}

# Удобный хелпер для предложения включить UFW после настройки моста или VPN
ufw_prompt_enable_if_inactive() {
    local context_label="${1:-сервера}"
    if fw_is_ufw_active; then
        if ! fw_is_docker_ufw_hooked; then
            ufw_install_docker_hooks
        fi
        ufw_sync_all
        return 0
    fi

    if [[ "${KASKAD_SKIP_UFW_PROMPT:-0}" == "1" || "${KASKAD_NONINTERACTIVE:-0}" == "1" ]]; then
        return 0
    fi

    echo ""
    if prompt_yes_no "Включить фаервол UFW (+ защита Docker) для ${context_label}?" "y"; then
        ufw_enable_interactive
    fi
}

ufw_disable_apply() {
    local force="${1:-0}"
    if ! command -v ufw &>/dev/null; then
        log_warn "Пакет ufw не установлен."
        return 0
    fi

    if [[ "$force" != "1" ]]; then
        echo -e "\n${YELLOW}ВНИМАНИЕ: Отключение UFW снимет фильтрацию входящих портов хоста и контейнеров Docker.${NC}"
        if ! prompt_yes_no "Вы уверены, что хотите выключить UFW?" "n"; then
            return 0
        fi
    fi

    ufw_remove_docker_hooks
    ufw disable >/dev/null 2>&1 || true
    save_iptables_persistent
    log_ok "Фаервол UFW и перехват DOCKER-USER отключены."
}

# --- КАСТОМНЫЕ ПОРТЫ ПОЛЬЗОВАТЕЛЯ ---

ufw_custom_allow() {
    local raw_spec="$1"
    local mode="${2:-both}"
    local cport="${3:-}"

    local port="" proto="tcp"
    if [[ "$raw_spec" == */* ]]; then
        port="${raw_spec%/*}"
        proto="${raw_spec#*/}"
    else
        port="$raw_spec"
    fi
    proto="${proto,,}"

    is_valid_port "$port" || die "Некорректный порт: $port"
    [[ "$proto" != "tcp" && "$proto" != "udp" ]] && die "Протокол должен быть tcp или udp (получено: $proto)."
    [[ "$mode" != "both" && "$mode" != "host" && "$mode" != "docker" ]] && die "Режим должен быть both, host или docker."

    local new_item="${port}/${proto}:${mode}"
    if [[ "$mode" == "docker" ]]; then
        cport="${cport:-$port}"
        is_valid_port "$cport" || die "Некорректный внутренний порт контейнера: $cport"
        new_item="${port}/${proto}:docker:${cport}"
    fi

    ensure_kaskad_dirs
    local cur updated
    cur=$(env_get "$UFW_ENV_FILE" "UFW_CUSTOM_RULES" "")
    updated=$(CUR="$cur" NEW_ITEM="$new_item" KEY_PREFIX="${port}/${proto}:" py3_cmd - <<'PY'
import os
cur = [x.strip() for x in os.environ.get("CUR", "").split(",") if x.strip()]
prefix = os.environ["KEY_PREFIX"]
new_item = os.environ["NEW_ITEM"]
filtered = [x for x in cur if not x.startswith(prefix)]
filtered.append(new_item)
print(",".join(filtered))
PY
)
    env_set "$UFW_ENV_FILE" "UFW_CUSTOM_RULES" "$updated"

    if fw_is_ufw_active; then
        ufw_sync_all
        log_ok "Порт ${port}/${proto} (${mode}${cport:+ -> контейнер :${cport}}) открыт в UFW."
    else
        log_ok "Правило ${port}/${proto} (${mode}) сохранено в ${UFW_ENV_FILE} и применится при включении UFW."
    fi
}

ufw_custom_delete() {
    local raw_spec="$1"
    local port="" proto=""
    if [[ "$raw_spec" == */* ]]; then
        port="${raw_spec%/*}"
        proto="${raw_spec#*/}"
        proto="${proto,,}"
    else
        port="$raw_spec"
    fi

    is_valid_port "$port" || die "Некорректный порт: $port"
    ensure_kaskad_dirs

    local cur updated
    cur=$(env_get "$UFW_ENV_FILE" "UFW_CUSTOM_RULES" "")
    updated=$(CUR="$cur" PORT="$port" PROTO="$proto" py3_cmd - <<'PY'
import os
cur = [x.strip() for x in os.environ.get("CUR", "").split(",") if x.strip()]
port = os.environ["PORT"]
proto = os.environ["PROTO"]
out = []
for item in cur:
    spec = item.split(":", 1)[0]
    if proto:
        if spec == f"{port}/{proto}":
            continue
    else:
        if spec.startswith(f"{port}/"):
            continue
    out.append(item)
print(",".join(out))
PY
)
    env_set "$UFW_ENV_FILE" "UFW_CUSTOM_RULES" "$updated"

    # Если пользователь также открывал порт вручную напрямую через `ufw allow`, удалим и его при совпадении
    if fw_is_ufw_active; then
        if [[ -n "$proto" ]]; then
            ufw delete allow "${port}/${proto}" >/dev/null 2>&1 || true
            ufw route delete allow proto "$proto" from any to any port "$port" >/dev/null 2>&1 || true
        else
            ufw delete allow "${port}/tcp" >/dev/null 2>&1 || true
            ufw delete allow "${port}/udp" >/dev/null 2>&1 || true
            ufw route delete allow proto tcp from any to any port "$port" >/dev/null 2>&1 || true
            ufw route delete allow proto udp from any to any port "$port" >/dev/null 2>&1 || true
        fi
        ufw_sync_all
    fi

    log_ok "Пользовательское правило для порта ${port}${proto:+/${proto}} удалено."
}

ufw_custom_allow_interactive() {
    echo -e "\n${CYAN}--- Открытие дополнительного порта в UFW ---${NC}"
    local port="" proto="" target_choice="" mode="both" cport=""

    while true; do
        prompt_input port "Внешний номер порта (1..65535)"
        is_valid_port "$port" && break
        log_error "Порт должен быть числом 1..65535."
    done

    while true; do
        prompt_input proto "Протокол (tcp / udp)" "tcp"
        proto="${proto,,}"
        [[ "$proto" == "tcp" || "$proto" == "udp" ]] && break
        log_error "Введите tcp или udp."
    done

    echo ""
    echo -e "${CYAN}Где работает сервис на этом порту?${NC}"
    echo -e "  1) Универсально: и на хосте, и в Docker с тем же портом (-p ${port}:${port})"
    echo -e "  2) Только на самом хосте (например nginx, node_exporter, xray host-mode)"
    echo -e "  3) В Docker-контейнере с пробросом на другой внутренний порт (-p ${port}:<ВНУТР_ПОРТ>)"
    prompt_input target_choice "Ваш выбор (1/2/3)" "1"

    case "$target_choice" in
        2) mode="host" ;;
        3)
            mode="docker"
            while true; do
                prompt_input cport "Внутренний порт внутри Docker-контейнера" "$port"
                is_valid_port "$cport" && break
                log_error "Порт должен быть числом 1..65535."
            done
            ;;
        *) mode="both" ;;
    esac

    ufw_custom_allow "${port}/${proto}" "$mode" "$cport"
    pause_enter
}

ufw_custom_delete_interactive() {
    echo -e "\n${CYAN}--- Закрытие дополнительного порта / удаление правила UFW ---${NC}"
    local custom_csv
    custom_csv=$(env_get "$UFW_ENV_FILE" "UFW_CUSTOM_RULES" "")

    if [[ -n "$custom_csv" ]]; then
        echo -e "${WHITE}Сохранённые кастомные правила Kaskad:${NC}"
        local IFS=',' i=1 items=() entry
        for entry in $custom_csv; do
            [[ -z "$entry" ]] && continue
            items[$i]="$entry"
            echo -e "  ${YELLOW}[$i]${NC} ${entry}"
            ((i++))
        done
        echo ""
        local pick=""
        read -rp "Введите номер из списка для удаления (Enter — удалить по номеру правила UFW / отмена): " pick
        if [[ -n "$pick" && "$pick" =~ ^[0-9]+$ && -n "${items[$pick]:-}" ]]; then
            local spec="${items[$pick]%%:*}"
            ufw_custom_delete "$spec"
            pause_enter
            return 0
        fi
    fi

    if fw_is_ufw_active; then
        echo ""
        ufw status numbered || true
        echo ""
        local rnum=""
        read -rp "Введите номер правила [N] из 'ufw status numbered' для удаления (0 — отмена): " rnum
        if [[ -n "$rnum" && "$rnum" != "0" && "$rnum" =~ ^[0-9]+$ ]]; then
            ufw --force delete "$rnum" && log_ok "Правило #${rnum} удалено."
            save_iptables_persistent
        fi
    else
        log_warn "Нет сохранённых кастомных правил, а UFW сейчас не активен."
    fi
    pause_enter
}

# --- ВЫВОД СТАТУСА, ИНТЕРАКТИВНОЕ МЕНЮ И CLI ---

ufw_short_badge() {
    if ! command -v ufw &>/dev/null; then
        echo -e "${YELLOW}не установлен${NC}"
        return 0
    fi
    if fw_is_ufw_active; then
        if fw_is_docker_ufw_hooked; then
            echo -e "${GREEN}ON (+Docker)${NC}"
        else
            echo -e "${RED}ON (БЕЗ защиты Docker!)${NC}"
        fi
    else
        echo -e "${YELLOW}OFF${NC}"
    fi
}

ufw_print_summary() {
    echo -e "${CYAN}--- Фаервол UFW и защита Docker ---${NC}"
    if ! command -v ufw &>/dev/null; then
        echo -e "  Статус UFW        : ${YELLOW}пакет ufw не установлен${NC}"
        return 0
    fi

    local state_str docker_hook_str ssh_ports custom_csv
    if fw_is_ufw_active; then
        state_str="${GREEN}активен (active)${NC}"
    else
        state_str="${YELLOW}выключен (inactive)${NC}"
    fi

    if fw_is_docker_ufw_hooked; then
        docker_hook_str="${GREEN}включена (DOCKER-USER -> ufw-user-forward)${NC}"
    else
        docker_hook_str="${YELLOW}не установлена${NC}"
    fi

    ssh_ports=$(ufw_detect_ssh_ports)
    custom_csv=$(env_get "$UFW_ENV_FILE" "UFW_CUSTOM_RULES" "")

    echo -e "  Статус UFW        : ${state_str}"
    echo -e "  Защита Docker     : ${docker_hook_str}"
    echo -e "  Порты SSH         : ${GREEN}${ssh_ports}${NC}"
    echo -e "  Кастомные порты   : ${CYAN}${custom_csv:-нет}${NC}"
}

ufw_print_detailed_status() {
    ufw_print_summary
    if fw_is_ufw_active; then
        echo ""
        echo -e "${CYAN}--- Активные правила (ufw status numbered) ---${NC}"
        ufw status numbered || true
    fi
}

ufw_menu() {
    while true; do
        clear
        echo -e "${MAGENTA}╔══════════════════════════════════════════════════════════════╗${NC}"
        echo -e "${MAGENTA}║      Фаервол UFW + Защита Docker и Каскадного моста          ║${NC}"
        echo -e "${MAGENTA}╚══════════════════════════════════════════════════════════════╝${NC}"
        echo ""
        ufw_print_summary
        echo ""
        echo -e "  1) ${GREEN}Включить / Перенастроить UFW + защиту Docker${NC} (автосинхронизация)"
        echo -e "  2) Синхронизировать правила с модулями Kaskad (SSH / Мост / VPN / Caddy)"
        echo -e "  3) Открыть дополнительный порт (хост и/или Docker)"
        echo -e "  4) Закрыть дополнительный порт / удалить правило"
        echo -e "  5) Показать все правила UFW (нумерованный список)"
        echo -e "  6) ${RED}Выключить UFW${NC} (и снять перехват DOCKER-USER)"
        echo -e "  7) fail2ban — защита SSH (статус: $(fail2ban_short_badge))"
        echo -e "  0) Назад в главное меню"
        echo -e "──────────────────────────────────────────────────────────────"
        local choice=""
        read -rp "Ваш выбор: " choice

        case "$choice" in
            1) ufw_enable_interactive; pause_enter ;;
            2)
                if ! fw_is_ufw_active; then
                    log_warn "UFW сейчас выключен. Используйте пункт 1 для включения."
                else
                    ufw_install_docker_hooks
                    ufw_sync_all
                    log_ok "Правила UFW синхронизированы с текущей конфигурацией сервера."
                fi
                pause_enter
                ;;
            3) ufw_custom_allow_interactive ;;
            4) ufw_custom_delete_interactive ;;
            5) echo ""; ufw_print_detailed_status; pause_enter ;;
            6) ufw_disable_apply 0; pause_enter ;;
            7) fail2ban_menu ;;
            0) return 0 ;;
            *) ;;
        esac
    done
}

ufw_cli() {
    local subcmd="${1:-menu}"
    shift || true

    case "$subcmd" in
        menu)
            ufw_menu
            ;;
        enable|on|install)
            local ssh_arg="" auto_yes=0
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --ssh-port|--ssh-ports) ssh_arg="$2"; shift 2 ;;
                    --yes|-y)               auto_yes=1; shift ;;
                    *) die "Неизвестный параметр ufw enable: $1" ;;
                esac
            done
            if [[ -n "$ssh_arg" ]]; then
                is_valid_port_list "$ssh_arg" || die "Некорректный --ssh-port: $ssh_arg"
                ssh_arg=$(normalize_port_list "$ssh_arg")
            fi
            if [[ "$auto_yes" -eq 1 || "${KASKAD_NONINTERACTIVE:-0}" == "1" || -n "$ssh_arg" ]]; then
                ufw_enable_apply "$ssh_arg"
            else
                ufw_enable_interactive
            fi
            ;;
        disable|off)
            local force=0
            [[ "${1:-}" == "--yes" || "${1:-}" == "-y" ]] && force=1
            ufw_disable_apply "$force"
            ;;
        sync|reload)
            if fw_is_ufw_active; then
                ufw_install_docker_hooks
                ufw_sync_all
                log_ok "Правила UFW синхронизированы."
            else
                log_warn "UFW не активен. Для включения выполните: kaskad ufw enable"
            fi
            ;;
        status|list)
            ufw_print_detailed_status
            ;;
        allow|open)
            [[ $# -lt 1 ]] && die "Использование: kaskad ufw allow <port>[/<tcp|udp>] [--host | --docker [container_port]]"
            local spec="$1"
            shift || true
            local mode="both" cport=""
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    --host)
                        mode="host"
                        shift
                        ;;
                    --docker)
                        mode="docker"
                        if [[ -n "${2:-}" && "${2:-}" != --* ]]; then
                            cport="$2"
                            shift 2
                        else
                            shift
                        fi
                        ;;
                    *) die "Неизвестный флаг ufw allow: $1" ;;
                esac
            done
            ufw_custom_allow "$spec" "$mode" "$cport"
            ;;
        del|delete|deny|close|rm)
            [[ $# -lt 1 ]] && die "Использование: kaskad ufw del <port>[/<tcp|udp>]"
            ufw_custom_delete "$1"
            ;;
        *)
            die "Неизвестная команда ufw: ${subcmd}. Доступно: menu, enable, disable, sync, status, allow, del"
            ;;
    esac
}
