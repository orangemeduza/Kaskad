#!/bin/bash
# Модуль 4: Локальный AES-256 бэкап, восстановление из .zip архива бота и SSH-миграция узла

ensure_7zip() {
    if command -v 7z &>/dev/null; then
        return 0
    fi
    log_info "Устанавливаю 7-Zip для работы с AES-256 архивами..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >/dev/null
    apt-get install -y -qq 7zip >/dev/null 2>&1 || apt-get install -y -qq p7zip-full >/dev/null
    command -v 7z &>/dev/null || die "Не удалось установить 7z (7zip / p7zip-full)."
}

ensure_sshpass() {
    if command -v sshpass &>/dev/null; then
        return 0
    fi
    log_info "Устанавливаю sshpass..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update -qq >/dev/null
    apt-get install -y -qq sshpass >/dev/null || die "Не удалось установить sshpass."
}

# Поиск контейнера AmneziaWG UI (как нового kaskad, так и старого ручного деплоя)
_find_awg_container() {
    local include_stopped="${1:-0}"
    local ps_flags="-qf"
    [[ "$include_stopped" == "1" ]] && ps_flags="-aqf"

    local cid=""
    cid=$(docker ps $ps_flags "name=^${KASKAD_AWG_CONTAINER}$" 2>/dev/null | head -1 || true)
    if [[ -z "$cid" ]]; then
        cid=$(docker ps $ps_flags "ancestor=myceliummesh/amneziawg-ui" 2>/dev/null | head -1 || true)
    fi
    if [[ -z "$cid" ]]; then
        cid=$(docker ps $ps_flags "name=amneziawg" 2>/dev/null | head -1 || true)
    fi
    printf '%s' "$cid"
}

# Копирует /etc/amnezia в указанный каталог
_export_amnezia_data_to_dir() {
    local dest_dir="$1"
    mkdir -p "$dest_dir"

    ensure_docker
    local cid
    cid=$(_find_awg_container 1)

    if [[ -n "$cid" ]]; then
        docker cp "${cid}:/etc/amnezia/." "$dest_dir/" || die "Ошибка копирования /etc/amnezia из контейнера ${cid}."
    elif docker volume inspect "$KASKAD_AWG_VOLUME" &>/dev/null; then
        docker run --rm -v "${KASKAD_AWG_VOLUME}:/src:ro" -v "${dest_dir}:/dst" alpine:3.20 sh -c 'cp -a /src/. /dst/' \
            || die "Ошибка чтения тома ${KASKAD_AWG_VOLUME}."
    else
        die "Контейнер AmneziaWG UI и том ${KASKAD_AWG_VOLUME} не найдены на этом сервере."
    fi
}

# Импортирует каталог с файлами /etc/amnezia в том/контейнер локального VPN-узла
_import_amnezia_data_from_dir() {
    local src_dir="$1"

    if [[ ! -f "${src_dir}/web_config.json" ]]; then
        # Проверим, не лежат ли файлы на один уровень глубже
        local sub_cfg=""
        sub_cfg=$(find "$src_dir" -maxdepth 2 -name "web_config.json" | head -1 || true)
        if [[ -n "$sub_cfg" ]]; then
            src_dir=$(dirname "$sub_cfg")
        else
            log_warn "Файл web_config.json не найден в архиве — проверьте структуру бэкапа."
        fi
    fi

    # Удаляем служебные папки метаданных kaskad перед копированием в /etc/amnezia
    rm -rf "${src_dir}/_kaskad_meta" "${src_dir}/_kaskad_sui_db" "${src_dir}/_kaskad_adguard_conf" "${src_dir}/_kaskad_adguard_work" 2>/dev/null || true

    log_info "Останавливаю AmneziaWG UI перед восстановлением данных..."
    (
        cd "$VPN_RUNTIME_DIR"
        docker_compose_cmd up --no-start
        docker_compose_cmd stop >/dev/null 2>&1 || true
    )

    local cid
    cid=$(_find_awg_container 1)
    [[ -z "$cid" ]] && die "Не удалось найти контейнер ${KASKAD_AWG_CONTAINER} для копирования данных."

    docker cp "${src_dir}/." "${cid}:/etc/amnezia/" || die "Не удалось скопировать данные в контейнер ${cid}."

    log_info "Запускаю AmneziaWG UI с восстановленными данными..."
    (
        cd "$VPN_RUNTIME_DIR"
        docker_compose_cmd up -d
    )

    # Выставляем безопасные права внутри запущенного контейнера
    docker exec "$KASKAD_AWG_CONTAINER" sh -c 'chown -R root:root /etc/amnezia && find /etc/amnezia -name "*.conf" -exec chmod 600 {} + 2>/dev/null || true' 2>/dev/null || true
}

# Экспортирует БД S-UI (/app/db) в подкаталог _kaskad_sui_db, если модуль маршрутизации установлен
_export_sui_db_to_dir() {
    local dest_root="$1"
    local sui_dst="${dest_root}/_kaskad_sui_db"
    command -v docker &>/dev/null || return 0

    local sui_cid=""
    sui_cid=$(docker ps -aqf "name=^${KASKAD_SUI_CONTAINER}$" 2>/dev/null | head -1 || true)
    if [[ -n "$sui_cid" ]]; then
        mkdir -p "$sui_dst"
        docker cp "${sui_cid}:/app/db/." "$sui_dst/" 2>/dev/null || true
    elif docker volume inspect "$KASKAD_SUI_DB_VOLUME" &>/dev/null; then
        mkdir -p "$sui_dst"
        docker run --rm -v "${KASKAD_SUI_DB_VOLUME}:/src:ro" -v "${sui_dst}:/dst" alpine:3.20 sh -c 'cp -a /src/. /dst/' 2>/dev/null || true
    fi
}

# Восстанавливает БД S-UI (/app/db) из _kaskad_sui_db в том kaskad_sui_db
_export_adguard_volumes_to_dir() {
    local dest_root="$1"
    command -v docker &>/dev/null || return 0
    [[ "$(env_get "$ROUTING_ENV_FILE" "AGH_ENABLED" "0")" == "1" ]] || return 0

    local conf_dst="${dest_root}/_kaskad_adguard_conf"
    local work_dst="${dest_root}/_kaskad_adguard_work"
    if docker volume inspect "$KASKAD_ADGUARD_CONF_VOLUME" &>/dev/null; then
        mkdir -p "$conf_dst"
        docker run --rm -v "${KASKAD_ADGUARD_CONF_VOLUME}:/src:ro" -v "${conf_dst}:/dst" alpine:3.20 \
            sh -c 'cp -a /src/. /dst/' 2>/dev/null || true
    fi
    if docker volume inspect "$KASKAD_ADGUARD_WORK_VOLUME" &>/dev/null; then
        mkdir -p "$work_dst"
        docker run --rm -v "${KASKAD_ADGUARD_WORK_VOLUME}:/src:ro" -v "${work_dst}:/dst" alpine:3.20 \
            sh -c 'cp -a /src/. /dst/' 2>/dev/null || true
    fi
}

_import_adguard_volumes_from_dir() {
    local src_root="$1"
    local conf_src="${src_root}/_kaskad_adguard_conf"
    local work_src="${src_root}/_kaskad_adguard_work"
    [[ -f "${conf_src}/AdGuardHome.yaml" ]] || return 0

    ensure_adguard_docker_volumes
    if adguard_is_running; then
        (cd "$ADGUARD_RUNTIME_DIR" && docker_compose_cmd stop) >/dev/null 2>&1 || docker stop "$KASKAD_ADGUARD_CONTAINER" >/dev/null 2>&1 || true
    fi

    docker run --rm -v "${conf_src}:/src:ro" -v "${KASKAD_ADGUARD_CONF_VOLUME}:/dst" alpine:3.20 \
        sh -c 'rm -rf /dst/* && cp -a /src/. /dst/' 2>/dev/null || log_warn "Не удалось восстановить том ${KASKAD_ADGUARD_CONF_VOLUME}."
    if [[ -d "$work_src" ]]; then
        docker run --rm -v "${work_src}:/src:ro" -v "${KASKAD_ADGUARD_WORK_VOLUME}:/dst" alpine:3.20 \
            sh -c 'rm -rf /dst/* && cp -a /src/. /dst/' 2>/dev/null || true
    fi
}

_import_sui_db_from_dir() {
    local src_root="$1"
    local sui_src="${src_root}/_kaskad_sui_db"
    [[ -f "${sui_src}/s-ui.db" ]] || return 0

    ensure_docker
    ensure_sui_docker_volumes

    if docker ps -qf "name=^${KASKAD_SUI_CONTAINER}$" 2>/dev/null | grep -q .; then
        (cd "$ROUTING_RUNTIME_DIR" && docker_compose_cmd stop) >/dev/null 2>&1 || docker stop "$KASKAD_SUI_CONTAINER" >/dev/null 2>&1 || true
    fi

    docker run --rm -v "${sui_src}:/src:ro" -v "${KASKAD_SUI_DB_VOLUME}:/dst" alpine:3.20 sh -c 'rm -rf /dst/* && cp -a /src/. /dst/' \
        || log_warn "Не удалось скопировать s-ui.db в том ${KASKAD_SUI_DB_VOLUME}."
}

# ===========================================================================
# --- ЛОКАЛЬНЫЙ БЭКАП (AES-256 ZIP) ---
# ===========================================================================

migrate_create_local_backup() {
    local out_dir="${1:-/root}"
    local password="${2:-}"

    ensure_7zip
    mkdir -p "$out_dir"

    if [[ -z "$password" ]]; then
        password=$(env_get "$BOT_ENV_FILE" "BACKUP_PASSWORD" "")
    fi
    if [[ -z "$password" ]]; then
        password=$(env_get "$VPN_ENV_FILE" "WEB_UI_PLAIN_PASSWORD" "")
    fi
    if [[ -z "$password" ]]; then
        password=$(generate_password 20)
        log_info "Сгенерирован пароль архива: ${YELLOW}${password}${NC}"
    fi

    local ts out_file stage_dir
    ts=$(date -u +"%Y-%m-%dT%H-%M")
    out_file="${out_dir%/}/amnezia-backup-${ts}.zip"
    stage_dir=$(mktemp -d /tmp/kaskad-bkp-XXXXXX)
    chmod 700 "$stage_dir"

    log_info "Экспортирую данные /etc/amnezia..."
    _export_amnezia_data_to_dir "$stage_dir"
    _export_sui_db_to_dir "$stage_dir"
    _export_adguard_volumes_to_dir "$stage_dir"

    # Сохраняем копию конфигов /etc/kaskad в _kaskad_meta внутри архива
    if [[ -d "$KASKAD_ETC" ]]; then
        mkdir -p "${stage_dir}/_kaskad_meta"
        cp -f "${KASKAD_ETC}/"*.env "${stage_dir}/_kaskad_meta/" 2>/dev/null || true
    fi

    log_info "Упаковываю в зашифрованный AES-256 архив: ${out_file}..."
    (
        cd "$stage_dir"
        7z a -tzip -mem=AES256 -p"${password}" "$out_file" . >/dev/null
    )
    chmod 600 "$out_file"
    rm -rf "$stage_dir"

    local size_kb
    size_kb=$(( ($(wc -c < "$out_file") + 1023) / 1024 ))
    log_ok "Бэкап создан: ${GREEN}${out_file}${NC} (${size_kb} КБ)"
    log_info "Пароль AES-256: ${YELLOW}${password}${NC}"
}

migrate_local_backup_interactive() {
    echo -e "\n${CYAN}--- Создание локального AES-256 бэкапа ---${NC}"
    local out_dir="" pass="" default_pass=""
    default_pass=$(env_get "$BOT_ENV_FILE" "BACKUP_PASSWORD" "$(env_get "$VPN_ENV_FILE" "WEB_UI_PLAIN_PASSWORD" "")")

    prompt_input out_dir "Папка для сохранения архива" "/root"
    prompt_secret pass "Пароль для шифрования AES-256 архива" "$default_pass"

    migrate_create_local_backup "$out_dir" "$pass"
    pause_enter
}

migrate_local_backup_cli() {
    local out_dir="/root"
    local pass=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --out-dir|-o)  out_dir="$2"; shift 2 ;;
            --password|-p) pass="$2"; shift 2 ;;
            *) die "Неизвестный параметр backup: $1" ;;
        esac
    done
    migrate_create_local_backup "$out_dir" "$pass"
}

# ===========================================================================
# --- ВОССТАНОВЛЕНИЕ ИЗ АРХИВА (.zip от бота / .tar.gz) ---
# ===========================================================================

migrate_restore_archive() {
    local archive_path="$1"
    local password="${2:-}"

    [[ ! -f "$archive_path" ]] && die "Файл архива не найден: $archive_path"

    local extract_dir
    extract_dir=$(mktemp -d /tmp/kaskad-restore-XXXXXX)
    chmod 700 "$extract_dir"

    if [[ "$archive_path" == *.tar.gz || "$archive_path" == *.tgz ]]; then
        log_info "Распаковываю tar.gz архив..."
        tar -xzf "$archive_path" -C "$extract_dir" || { rm -rf "$extract_dir"; die "Ошибка распаковки tar.gz."; }
    else
        ensure_7zip
        if [[ -z "$password" ]]; then
            password=$(env_get "$BOT_ENV_FILE" "BACKUP_PASSWORD" "")
        fi
        if [[ -z "$password" && "${KASKAD_NONINTERACTIVE:-0}" != "1" ]]; then
            read -rsp "Введите пароль архива (BACKUP_PASSWORD, либо Enter если без пароля): " password
            echo ""
        fi

        log_info "Распаковываю архив ${archive_path}..."
        if ! 7z x -y -p"${password}" -o"${extract_dir}" "$archive_path" >/dev/null 2>&1; then
            rm -rf "$extract_dir"
            die "Не удалось распаковать архив. Проверьте пароль BACKUP_PASSWORD и целостность файла."
        fi
    fi

    # Если в архиве есть _kaskad_meta/vpn.env и локально VPN ещё не настроен — предложим подтянуть конфиг
    if [[ -f "${extract_dir}/_kaskad_meta/vpn.env" && ! -f "$VPN_ENV_FILE" ]]; then
        ensure_kaskad_dirs
        cp -f "${extract_dir}/_kaskad_meta/vpn.env" "$VPN_ENV_FILE"
        chmod 600 "$VPN_ENV_FILE"
        log_info "Восстановлен конфиг параметров VPN (/etc/kaskad/vpn.env) из метаданных архива."
    fi
    if [[ -f "${extract_dir}/_kaskad_meta/ufw.env" && ! -f "$UFW_ENV_FILE" ]]; then
        ensure_kaskad_dirs
        local bkp_custom
        bkp_custom=$(env_get "${extract_dir}/_kaskad_meta/ufw.env" "UFW_CUSTOM_RULES" "")
        [[ -n "$bkp_custom" ]] && env_set "$UFW_ENV_FILE" "UFW_CUSTOM_RULES" "$bkp_custom"
    fi
    if [[ -f "${extract_dir}/_kaskad_meta/routing.env" && ! -f "$ROUTING_ENV_FILE" ]]; then
        ensure_kaskad_dirs
        cp -f "${extract_dir}/_kaskad_meta/routing.env" "$ROUTING_ENV_FILE"
        chmod 600 "$ROUTING_ENV_FILE"
        log_info "Восстановлен конфиг маршрутизации (/etc/kaskad/routing.env) из метаданных архива."
    fi

    local has_sui_bkp=0
    if [[ -f "${extract_dir}/_kaskad_sui_db/s-ui.db" ]]; then
        has_sui_bkp=1
        log_info "Восстанавливаю базу данных правил S-UI (s-ui.db)..."
        _import_sui_db_from_dir "$extract_dir"
    fi
    if [[ -f "${extract_dir}/_kaskad_adguard_conf/AdGuardHome.yaml" ]]; then
        log_info "Восстанавливаю конфигурацию AdGuard Home..."
        _import_adguard_volumes_from_dir "$extract_dir"
    fi

    # Если VPN-стек ещё не настроен на этом сервере — запускаем базовую настройку
    if [[ -f "$VPN_ENV_FILE" ]]; then
        vpn_sync_firewall "" "" ""
        vpn_apply
    elif [[ "${KASKAD_NONINTERACTIVE:-0}" == "1" ]]; then
        vpn_configure_flags
    else
        log_info "VPN-стек ещё не инициализирован на этом сервере. Запускаю мастер настройки..."
        KASKAD_NONINTERACTIVE=1 vpn_configure_interactive
    fi

    _import_amnezia_data_from_dir "$extract_dir"
    rm -rf "$extract_dir"

    if [[ -f "$ROUTING_ENV_FILE" ]] && declare -F routing_apply &>/dev/null; then
        if [[ "$has_sui_bkp" -eq 1 ]] || routing_is_installed || [[ "${KASKAD_NONINTERACTIVE:-0}" == "1" ]]; then
            log_info "Восстанавливаю и запускаю стек маршрутизации S-UI + WARP..."
            routing_sync_firewall "" ""
            routing_apply 0
        fi
    fi

    log_ok "Данные AmneziaWG успешно восстановлены из ${archive_path}!"
    vpn_print_summary
    if [[ -f "$ROUTING_ENV_FILE" ]] && declare -F routing_print_summary &>/dev/null; then
        echo ""
        routing_print_summary
    fi
}

migrate_restore_zip_interactive() {
    echo -e "\n${CYAN}--- Восстановление VPN из бэкапа (.zip от Telegram-бота или .tar.gz) ---${NC}"
    local archive_path="" pass=""
    prompt_input archive_path "Полный путь к файлу архива (например /root/amnezia-backup-2026-11-24.zip)"
    [[ -z "$archive_path" ]] && return 0
    if [[ ! -f "$archive_path" ]]; then
        log_error "Файл не найден: $archive_path"
        pause_enter
        return 1
    fi

    read -rsp "Пароль архива BACKUP_PASSWORD [Enter — взять из bot.env / без пароля]: " pass
    echo ""

    migrate_restore_archive "$archive_path" "$pass"
    pause_enter
}

migrate_restore_zip_cli() {
    local archive_path="$1"
    shift || true
    local pass=""
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --password|-p) pass="$2"; shift 2 ;;
            *) die "Неизвестный параметр restore: $1" ;;
        esac
    done
    KASKAD_NONINTERACTIVE=1 migrate_restore_archive "$archive_path" "$pass"
}

# ===========================================================================
# --- ПРЯМАЯ SSH-МИГРАЦИЯ НА НОВЫЙ СЕРВЕР (VPN + TELEGRAM-БОТ) ---
# ===========================================================================

migrate_ssh_interactive() {
    clear
    echo -e "${MAGENTA}╔══════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${MAGENTA}║      Мастер SSH-миграции узла на новый сервер (VPS)          ║${NC}"
    echo -e "${MAGENTA}╚══════════════════════════════════════════════════════════════╝${NC}"
    echo ""

    ensure_base_packages
    ensure_docker

    # 1. Проверяем наличие данных VPN на текущем сервере
    local src_cid
    src_cid=$(_find_awg_container 1)
    if [[ -z "$src_cid" ]] && ! docker volume inspect "$KASKAD_AWG_VOLUME" &>/dev/null; then
        log_error "На текущем сервере не найден контейнер AmneziaWG UI или том данных."
        pause_enter
        return 1
    fi

    # 2. Параметры подключения к новому серверу
    local new_host="" new_user="" new_port="" auth_mode="" ssh_key="" new_pass=""
    while true; do
        prompt_input new_host "IPv4 или хост НОВОГО сервера"
        [[ -n "$new_host" ]] && break
    done
    prompt_input new_user "SSH-пользователь нового сервера" "root"
    prompt_input new_port "SSH-порт нового сервера" "22"

    echo ""
    echo -e "${CYAN}Способ авторизации по SSH:${NC}"
    echo -e "  1) По паролю (sshpass)"
    echo -e "  2) По SSH-ключу"
    prompt_input auth_mode "Выберите способ (1/2)" "1"

    local ssh_opts=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=12 -p "$new_port")
    local scp_opts=(-o StrictHostKeyChecking=accept-new -o ConnectTimeout=12 -P "$new_port")
    local use_sshpass=0

    if [[ "$auth_mode" == "2" ]]; then
        local default_key="/root/.ssh/id_ed25519"
        [[ ! -f "$default_key" && -f "/root/.ssh/id_rsa" ]] && default_key="/root/.ssh/id_rsa"
        prompt_input ssh_key "Путь к приватному SSH-ключу" "$default_key"
        [[ -n "$ssh_key" && -f "$ssh_key" ]] && {
            ssh_opts+=(-i "$ssh_key")
            scp_opts+=(-i "$ssh_key")
        }
    else
        ensure_sshpass
        read -rsp "SSH-пароль нового сервера: " new_pass
        echo ""
        [[ -z "$new_pass" ]] && { log_error "Пароль не может быть пустым."; pause_enter; return 1; }
        export SSHPASS="$new_pass"
        use_sshpass=1
    fi

    local remote="${new_user}@${new_host}"
    run_remote_ssh() {
        if [[ "$use_sshpass" -eq 1 ]]; then
            sshpass -e ssh "${ssh_opts[@]}" "$remote" "$@"
        else
            ssh "${ssh_opts[@]}" "$remote" "$@"
        fi
    }
    run_remote_scp() {
        if [[ "$use_sshpass" -eq 1 ]]; then
            sshpass -e scp "${scp_opts[@]}" "$@"
        else
            scp "${scp_opts[@]}" "$@"
        fi
    }

    log_info "Проверяю SSH-соединение с ${remote}..."
    if ! run_remote_ssh "echo OK" >/dev/null; then
        unset SSHPASS
        log_error "Не удалось подключиться к ${remote}. Проверьте IP, порт и учётные данные."
        pause_enter
        return 1
    fi
    log_ok "SSH-доступ к ${remote} подтверждён."

    # 3. Определяем объём миграции (только VPN или VPN + Бот)
    local src_bot_env="" migrate_bot=0
    if [[ -f "$BOT_ENV_FILE" ]]; then
        src_bot_env="$BOT_ENV_FILE"
    fi

    echo ""
    if [[ -n "$src_bot_env" ]]; then
        if prompt_yes_no "Найден настроенный Telegram-бот (${src_bot_env}). Перенести его вместе с панелью?" "y"; then
            migrate_bot=1
        fi
    else
        if prompt_yes_no "Хотите также сразу перенести существующий .env Telegram-бота (если он стоит в другой папке)?" "n"; then
            prompt_input src_bot_env "Путь к существующему .env файла бота (например /root/amneziawg-tg-bot/.env)"
            if [[ -f "$src_bot_env" ]]; then
                migrate_bot=1
            else
                log_warn "Файл ${src_bot_env} не найден — будет перенесена только панель VPN."
            fi
        fi
    fi

    local migrate_routing=0
    if [[ -f "$ROUTING_ENV_FILE" ]]; then
        echo ""
        if prompt_yes_no "Найдена маршрутизация S-UI + WARP (${ROUTING_ENV_FILE}). Перенести её со всеми правилами и выходами?" "y"; then
            migrate_routing=1
        fi
    fi

    # 4. Параметры панели на новом сервере (подставляем текущие как дефолт)
    echo ""
    echo -e "${CYAN}--- Параметры VPN на новом сервере (${new_host}) ---${NC}"
    local def_udp def_mode def_web_port def_domain def_user def_pass
    def_udp=$(env_get "$VPN_ENV_FILE" "AWG_UDP_PORTS" "54844")
    def_mode=$(env_get "$VPN_ENV_FILE" "WEB_UI_MODE" "public")
    def_web_port=$(env_get "$VPN_ENV_FILE" "WEB_UI_PORT" "54845")
    def_domain=$(env_get "$VPN_ENV_FILE" "WEB_UI_DOMAIN" "")
    def_user=$(env_get "$VPN_ENV_FILE" "WEB_UI_USER" "admin")
    def_pass=$(env_get "$VPN_ENV_FILE" "WEB_UI_PLAIN_PASSWORD" "")

    local udp_ports="" web_mode="" web_port="$def_web_port" domain="$def_domain" web_user="" web_pass=""
    while true; do
        prompt_input udp_ports "UDP-порт(ы) AmneziaWG на новом сервере" "$def_udp"
        is_valid_port_list "$udp_ports" && { udp_ports=$(normalize_port_list "$udp_ports"); break; }
        log_error "Укажите корректные порты."
    done

    prompt_input web_mode "Режим Web UI на новом сервере (public / local / caddy)" "$def_mode"
    [[ "$web_mode" != "public" && "$web_mode" != "local" && "$web_mode" != "caddy" ]] && web_mode="public"
    if [[ "$web_mode" == "caddy" ]]; then
        prompt_input domain "Домен для Caddy HTTPS на новом сервере" "$def_domain"
    else
        prompt_input web_port "TCP-порт Web UI на новом сервере" "$def_web_port"
    fi
    prompt_input web_user "Логин Web UI на новом сервере" "$def_user"
    prompt_secret web_pass "Пароль Web UI на новом сервере" "$def_pass"

    local new_endpoint=""
    if [[ "$migrate_bot" -eq 1 ]]; then
        local cur_ep
        cur_ep=$(env_get "$src_bot_env" "CLIENT_ENDPOINT" "")
        echo ""
        echo -e "${WHITE}Если клиенты ходят через каскадный мост Kaskad — оставьте IP моста.${NC}"
        echo -e "${WHITE}Если клиенты подключаются напрямую к VPN-серверу — укажите ${new_host}.${NC}"
        prompt_input new_endpoint "CLIENT_ENDPOINT для бота на новом сервере" "${cur_ep:-$new_host}"
    fi

    local enable_ufw_remote=0
    echo ""
    if prompt_yes_no "Включить и настроить фаервол UFW (+ защита Docker) на новом сервере (${new_host})?" "y"; then
        enable_ufw_remote=1
    fi

    # 5. Снимаем слепок данных и готовим бандл проекта
    local stage_dir
    stage_dir=$(mktemp -d /tmp/kaskad-mig-XXXXXX)
    chmod 700 "$stage_dir"
    mkdir -p "${stage_dir}/amnezia_data" "${stage_dir}/etc_kaskad"

    log_info "1/5 Снимаю бэкап /etc/amnezia с текущего сервера..."
    _export_amnezia_data_to_dir "${stage_dir}/amnezia_data"
    if [[ "$migrate_routing" -eq 1 ]]; then
        _export_sui_db_to_dir "${stage_dir}/amnezia_data"
        _export_adguard_volumes_to_dir "${stage_dir}/amnezia_data"
        cp -f "$ROUTING_ENV_FILE" "${stage_dir}/etc_kaskad/routing.env"
        chmod 600 "${stage_dir}/etc_kaskad/routing.env"
    fi
    local cfg_bytes
    cfg_bytes=$(wc -c < "${stage_dir}/amnezia_data/web_config.json" 2>/dev/null || echo "0")
    log_ok "Бэкап снят (размер web_config.json: ${cfg_bytes} байт)."

    # Подготавливаем vpn.env для нового сервера
    local new_vpn_env="${stage_dir}/etc_kaskad/vpn.env"
    env_set "$new_vpn_env" "AWG_IMAGE" "$(env_get "$VPN_ENV_FILE" "AWG_IMAGE" "myceliummesh/amneziawg-ui:latest")"
    env_set "$new_vpn_env" "AWG_UDP_PORTS" "$udp_ports"
    env_set "$new_vpn_env" "WEB_UI_MODE" "$web_mode"
    env_set "$new_vpn_env" "WEB_UI_PORT" "$web_port"
    env_set "$new_vpn_env" "WEB_UI_DOMAIN" "$domain"
    env_set "$new_vpn_env" "WEB_UI_USER" "$web_user"
    env_set "$new_vpn_env" "WEB_UI_PLAIN_PASSWORD" "$web_pass"
    env_set "$new_vpn_env" "WEB_UI_PASSWORD_HASH" "$(sha256_base64 "$web_pass")"
    env_set "$new_vpn_env" "AWG_DOCKER_SUBNET" "$(env_get "$VPN_ENV_FILE" "AWG_DOCKER_SUBNET" "172.28.200.0/24")"

    if [[ "$migrate_bot" -eq 1 ]]; then
        local new_bot_env="${stage_dir}/etc_kaskad/bot.env"
        cp -f "$src_bot_env" "$new_bot_env"
        chmod 600 "$new_bot_env"
        # Переводим бота на прямое подключение к локальной панели внутри общей Docker-сети
        env_set "$new_bot_env" "BOT_PANEL_LOCAL" "1"
        env_set "$new_bot_env" "BOT_EXTRA_HOST" ""
        env_set "$new_bot_env" "PANEL_URL" "http://amneziawg-ui:54845"
        env_set "$new_bot_env" "PANEL_USER" "$web_user"
        env_set "$new_bot_env" "PANEL_PASSWORD" "$web_pass"
        env_set "$new_bot_env" "PANEL_SSL_VERIFY" "false"
        env_set "$new_bot_env" "CLIENT_ENDPOINT" "$new_endpoint"
    fi

    if [[ -f "$UFW_ENV_FILE" ]]; then
        local old_custom_rules
        old_custom_rules=$(env_get "$UFW_ENV_FILE" "UFW_CUSTOM_RULES" "")
        if [[ -n "$old_custom_rules" ]]; then
            env_set "${stage_dir}/etc_kaskad/ufw.env" "UFW_CUSTOM_RULES" "$old_custom_rules"
        fi
    fi

    # 6. Переносим код kaskad на новый сервер в /opt/kaskad
    log_info "2/5 Устанавливаю платформу Kaskad (/opt/kaskad) на новый сервер..."
    tar -C "$KASKAD_HOME" --exclude='./runtime' --exclude='./.git' --exclude='./.idea' -czf "${stage_dir}/kaskad-bundle.tar.gz" .
    tar -C "${stage_dir}/amnezia_data" -czf "${stage_dir}/amnezia-data.tar.gz" .

    run_remote_ssh "mkdir -p /opt/kaskad /etc/kaskad /tmp/kaskad-remote-mig && chmod 700 /etc/kaskad /tmp/kaskad-remote-mig"
    run_remote_scp "${stage_dir}/kaskad-bundle.tar.gz" "${stage_dir}/amnezia-data.tar.gz" "${remote}:/tmp/kaskad-remote-mig/"
    run_remote_scp "${stage_dir}/etc_kaskad/"*.env "${remote}:/etc/kaskad/"

    run_remote_ssh '
        set -e
        tar -xzf /tmp/kaskad-remote-mig/kaskad-bundle.tar.gz -C /opt/kaskad
        chmod +x /opt/kaskad/bin/kaskad /opt/kaskad/install.sh
        ln -sf /opt/kaskad/bin/kaskad /usr/local/bin/kaskad
        chmod 600 /etc/kaskad/*.env
    '

    # 7. Поднимаем VPN и восстанавливаем том /etc/amnezia на новом сервере
    log_info "3/5 Разворачиваю Docker и AmneziaWG UI на ${new_host} и переношу данные..."
    run_remote_ssh '
        set -e
        KASKAD_NONINTERACTIVE=1 /usr/local/bin/kaskad vpn restore /tmp/kaskad-remote-mig/amnezia-data.tar.gz
    '

    # 8. Если переносим бота — сначала гасим бота на старом сервере, чтобы не было конфликта getUpdates!
    if [[ "$migrate_bot" -eq 1 ]]; then
        log_info "4/5 Останавливаю старый контейнер бота на текущем сервере (защита от конфликта polling)..."
        if bot_is_installed; then
            (cd "$BOT_RUNTIME_DIR" && docker_compose_cmd stop) >/dev/null 2>&1 || true
        else
            docker ps -qf "name=amnezia-tg-bot" | xargs -r docker stop >/dev/null 2>&1 || true
            docker ps -qf "name=tg-bot" | xargs -r docker stop >/dev/null 2>&1 || true
        fi

        log_info "5/5 Собираю и запускаю Telegram-бота на новом сервере..."
        run_remote_ssh "KASKAD_NONINTERACTIVE=1 /usr/local/bin/kaskad bot apply 1"
    else
        log_info "4/5 Перенос Telegram-бота пропущен по выбору пользователя."
    fi

    if [[ "$enable_ufw_remote" -eq 1 ]]; then
        log_info "Активирую UFW и защиту Docker на новом сервере (SSH-порт: ${new_port})..."
        run_remote_ssh "KASKAD_NONINTERACTIVE=1 /usr/local/bin/kaskad ufw enable --ssh-port '${new_port}' --yes"
    fi

    # Очистка временных файлов
    run_remote_ssh "rm -rf /tmp/kaskad-remote-mig" || true
    rm -rf "$stage_dir"
    unset SSHPASS

    echo ""
    log_ok "=== МИГРАЦИЯ УСПЕШНО ЗАВЕРШЕНА ==="
    if [[ "$web_mode" == "caddy" ]]; then
        echo -e "  Новая панель : ${GREEN}https://${domain}${NC}"
    elif [[ "$web_mode" == "local" ]]; then
        echo -e "  Новая панель : ${GREEN}http://127.0.0.1:${web_port}${NC} (через SSH-туннель к ${new_host})"
    else
        echo -e "  Новая панель : ${GREEN}http://${new_host}:${web_port}${NC}"
    fi
    echo -e "  Логин / Пароль : ${YELLOW}${web_user}${NC} / ${YELLOW}${web_pass}${NC}"
    echo -e "  UDP-порт(ы)    : ${CYAN}${udp_ports}${NC}"
    echo ""
    local first_udp="${udp_ports%%,*}"
    echo -e "${YELLOW}Если вы используете промежуточный каскадный мост Kaskad (RU VPS):${NC}"
    echo -e "  Выполните на мостовом сервере команду для переключения трафика на новый VPS:"
    echo -e "  ${GREEN}kaskad bridge add udp ${first_udp} ${new_host} ${first_udp}${NC}"
    pause_enter
}

migrate_menu() {
    while true; do
        clear
        echo -e "${MAGENTA}╔══════════════════════════════════════════════════════════════╗${NC}"
        echo -e "${MAGENTA}║        Модуль 4: Бэкап, Восстановление и SSH-миграция        ║${NC}"
        echo -e "${MAGENTA}╚══════════════════════════════════════════════════════════════╝${NC}"
        echo ""
        echo -e "  1) ${GREEN}Мигрировать этот сервер на новый VPS по SSH${NC} (VPN + опционально Бот)"
        echo -e "  2) Создать локальный AES-256 .zip бэкап (/etc/amnezia + настройки)"
        echo -e "  3) Восстановить VPN из .zip бэкапа (присланного Telegram-ботом)"
        echo -e "  0) Назад в главное меню"
        echo -e "──────────────────────────────────────────────────────────────"
        local choice=""
        read -rp "Ваш выбор: " choice

        case "$choice" in
            1) migrate_ssh_interactive ;;
            2) migrate_local_backup_interactive ;;
            3) migrate_restore_zip_interactive ;;
            0) return 0 ;;
            *) ;;
        esac
    done
}

migrate_cli() {
    local subcmd="${1:-ssh}"
    shift || true

    case "$subcmd" in
        menu)
            migrate_menu
            ;;
        ssh)
            migrate_ssh_interactive
            ;;
        backup)
            migrate_local_backup_cli "$@"
            ;;
        restore)
            [[ $# -lt 1 ]] && die "Использование: kaskad migrate restore <путь_к_архиву.zip> [--password <пароль>]"
            migrate_restore_zip_cli "$@"
            ;;
        *)
            die "Неизвестная команда migrate: ${subcmd}. Доступно: menu, ssh, backup, restore"
            ;;
    esac
}
