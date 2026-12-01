#!/bin/bash
# Общие утилиты, работа с /etc/kaskad/*.env, валидация и Docker-хелперы

KASKAD_HOME="${KASKAD_HOME:-/opt/kaskad}"
KASKAD_ETC="${KASKAD_ETC:-/etc/kaskad}"
KASKAD_RUNTIME="${KASKAD_RUNTIME:-/opt/kaskad/runtime}"

VPN_ENV_FILE="${KASKAD_ETC}/vpn.env"
BOT_ENV_FILE="${KASKAD_ETC}/bot.env"
UFW_ENV_FILE="${KASKAD_ETC}/ufw.env"
FAIL2BAN_ENV_FILE="${KASKAD_ETC}/fail2ban.env"
ROUTING_ENV_FILE="${KASKAD_ETC}/routing.env"
WARP_GOOGLE_ENV_FILE="${KASKAD_ETC}/warp-google.env"

VPN_RUNTIME_DIR="${KASKAD_RUNTIME}/vpn"
BOT_RUNTIME_DIR="${KASKAD_RUNTIME}/bot"
ROUTING_RUNTIME_DIR="${KASKAD_RUNTIME}/routing"
ADGUARD_RUNTIME_DIR="${KASKAD_RUNTIME}/adguard"

KASKAD_DOCKER_NET="kaskad_awgnet"
KASKAD_AWG_VOLUME="amneziawg-ui_data"
KASKAD_AWG_CONTAINER="amneziawg-ui"
KASKAD_CADDY_CONTAINER="kaskad-caddy"
KASKAD_BOT_CONTAINER="amnezia-tg-bot"
KASKAD_SUI_CONTAINER="kaskad-sui"
KASKAD_SUI_DB_VOLUME="kaskad_sui_db"
KASKAD_SUI_CERT_VOLUME="kaskad_sui_cert"
KASKAD_ADGUARD_CONTAINER="kaskad-adguard"
KASKAD_ADGUARD_WORK_VOLUME="kaskad_adguard_work"
KASKAD_ADGUARD_CONF_VOLUME="kaskad_adguard_conf"
KASKAD_AGH_IP_OFFSET="30"

# --- ЦВЕТА ---
RED='\033[0;31m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
MAGENTA='\033[0;35m'
WHITE='\033[1;37m'
NC='\033[0m'

log_info()  { echo -e "${CYAN}[INFO]${NC} $*"; }
log_ok()    { echo -e "${GREEN}[OK]${NC} $*"; }
log_warn()  { echo -e "${YELLOW}[WARN]${NC} $*"; }
log_error() { echo -e "${RED}[ERROR]${NC} $*" >&2; }
die()       { log_error "$*"; exit 1; }

check_root() {
    if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
        die "Запустите команду с правами root (sudo kaskad)."
    fi
}

py3_cmd() {
    if command -v python3 &>/dev/null; then
        python3 "$@"
    elif command -v python &>/dev/null; then
        python "$@"
    else
        die "Python 3 не найден."
    fi
}

check_os() {
    if [[ -f /etc/os-release ]]; then
        # shellcheck disable=SC1091
        . /etc/os-release
        case "${ID:-}" in
            ubuntu|debian) return 0 ;;
            *)
                if [[ "${ID_LIKE:-}" == *"debian"* || "${ID_LIKE:-}" == *"ubuntu"* ]]; then
                    return 0
                fi
                log_warn "Обнаружена ОС '${PRETTY_NAME:-unknown}'. Скрипт рассчитан на Ubuntu / Debian."
                ;;
        esac
    fi
}

ensure_kaskad_dirs() {
    mkdir -p "$KASKAD_ETC" "$VPN_RUNTIME_DIR" "$BOT_RUNTIME_DIR" "$ROUTING_RUNTIME_DIR" "$ADGUARD_RUNTIME_DIR"
    chmod 700 "$KASKAD_ETC" "$KASKAD_RUNTIME" "$VPN_RUNTIME_DIR" "$BOT_RUNTIME_DIR" "$ROUTING_RUNTIME_DIR" "$ADGUARD_RUNTIME_DIR" 2>/dev/null || true
}

# git reset/pull может снять +x у bin/kaskad (режим 100644 в индексе).
kaskad_fix_executable_bits() {
    [[ -f "${KASKAD_HOME}/bin/kaskad" ]] && chmod +x "${KASKAD_HOME}/bin/kaskad"
    [[ -f "${KASKAD_HOME}/install.sh" ]] && chmod +x "${KASKAD_HOME}/install.sh"
}

# --- БЕЗОПАСНОЕ ЧТЕНИЕ И ЗАПИСЬ KEY=VALUE БЕЗ EVAL/SOURCE ---

env_get() {
    local file="$1"
    local key="$2"
    local default_val="${3:-}"

    if [[ ! -f "$file" ]]; then
        printf '%s' "$default_val"
        return 0
    fi

    local val
    val=$(TARGET_KEY="$key" awk '
        BEGIN { k = ENVIRON["TARGET_KEY"] "="; klen = length(k); found = 0 }
        substr($0, 1, klen) == k {
            v = substr($0, klen + 1)
            sub(/\r$/, "", v)
            val = v
            found = 1
        }
        END {
            if (found) printf "%s", val
        }
    ' "$file")

    if [[ -n "$val" ]]; then
        printf '%s' "$val"
    else
        printf '%s' "$default_val"
    fi
}

env_set() {
    local file="$1"
    local key="$2"
    local val="$3"

    mkdir -p "$(dirname "$file")"
    if [[ ! -f "$file" ]]; then
        : > "$file"
    fi
    chmod 600 "$file"

    local tmp_file="${file}.tmp.$$"
    TARGET_KEY="$key" TARGET_VAL="$val" awk '
        BEGIN {
            k = ENVIRON["TARGET_KEY"]
            v = ENVIRON["TARGET_VAL"]
            prefix = k "="
            plen = length(prefix)
            updated = 0
        }
        substr($0, 1, plen) == prefix {
            if (!updated) {
                print prefix v
                updated = 1
            }
            next
        }
        { print $0 }
        END {
            if (!updated) {
                print prefix v
            }
        }
    ' "$file" > "$tmp_file"
    chmod 600 "$tmp_file"
    mv -f "$tmp_file" "$file"
}

# --- ИНТЕРАКТИВНЫЙ ВВОД ---

pause_enter() {
    if [[ "${KASKAD_NONINTERACTIVE:-0}" == "1" ]]; then
        return 0
    fi
    echo ""
    read -rp "Нажмите Enter для продолжения..." _
}

prompt_input() {
    local __outvar="$1"
    local prompt_text="$2"
    local default_val="${3:-}"
    local input=""

    if [[ -n "$default_val" ]]; then
        read -rp "${prompt_text} [${default_val}]: " input
        input="${input:-$default_val}"
    else
        read -rp "${prompt_text}: " input
    fi

    printf -v "$__outvar" '%s' "$input"
}

prompt_yes_no() {
    local prompt_text="$1"
    local default_ans="${2:-y}"
    local hint="[Y/n]"
    [[ "${default_ans,,}" == "n" ]] && hint="[y/N]"

    local ans=""
    read -rp "${prompt_text} ${hint}: " ans
    ans="${ans:-$default_ans}"
    [[ "${ans,,}" == "y" || "${ans,,}" == "yes" || "${ans,,}" == "д" || "${ans,,}" == "да" ]]
}

generate_password() {
    local length="${1:-20}"
    local pwd=""
    pwd=$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom 2>/dev/null | head -c "$length" || true)
    if [[ ${#pwd} -lt "$length" ]]; then
        pwd=$(openssl rand -base64 32 | tr -dc 'A-Za-z0-9' | head -c "$length")
    fi
    printf '%s' "$pwd"
}

sha256_base64() {
    local plain="$1"
    printf '%s' "$plain" | openssl dgst -sha256 -binary | base64 | tr -d '\r\n'
}

prompt_secret() {
    local __outvar="$1"
    local label="$2"
    local current_val="${3:-}"
    local input=""

    if [[ -n "$current_val" ]]; then
        read -rsp "${label} [Enter — оставить текущий, 'gen' — сгенерировать новый]: " input
        echo ""
        if [[ -z "$input" ]]; then
            input="$current_val"
        elif [[ "$input" == "gen" ]]; then
            input=$(generate_password 20)
            log_info "Сгенерирован новый пароль: ${YELLOW}${input}${NC}"
        fi
    else
        read -rsp "${label} [Enter — сгенерировать автоматически]: " input
        echo ""
        if [[ -z "$input" ]]; then
            input=$(generate_password 20)
            log_info "Сгенерирован пароль: ${YELLOW}${input}${NC}"
        fi
    fi

    printf -v "$__outvar" '%s' "$input"
}

# --- ВАЛИДАЦИЯ И СЕТЬ ---

is_valid_port() {
    local p="$1"
    [[ "$p" =~ ^[0-9]+$ ]] && (( p >= 1 && p <= 65535 ))
}

is_valid_port_list() {
    local raw="${1// /}"
    [[ -z "$raw" ]] && return 1
    local IFS=','
    local ports=()
    read -ra ports <<< "$raw"
    [[ ${#ports[@]} -eq 0 ]] && return 1
    local p
    for p in "${ports[@]}"; do
        is_valid_port "$p" || return 1
    done
    return 0
}

normalize_port_list() {
    local raw="${1// /}"
    local IFS=','
    local ports=()
    local seen=()
    read -ra ports <<< "$raw"
    local p dup out=()
    for p in "${ports[@]}"; do
        [[ -z "$p" ]] && continue
        dup=0
        for s in "${seen[@]:-}"; do
            [[ "$s" == "$p" ]] && dup=1 && break
        done
        if [[ "$dup" -eq 0 ]]; then
            seen+=("$p")
            out+=("$p")
        fi
    done
    local joined=""
    for p in "${out[@]:-}"; do
        joined="${joined:+${joined},}${p}"
    done
    printf '%s' "$joined"
}

detect_public_ipv4() {
    local ip=""
    ip=$(curl -4fsSL --max-time 3 https://icanhazip.com 2>/dev/null | tr -d '[:space:]' || true)
    if [[ ! "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        ip=$(curl -4fsSL --max-time 3 https://ifconfig.me 2>/dev/null | tr -d '[:space:]' || true)
    fi
    if [[ ! "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        ip=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") print $(i+1)}' | head -1)
    fi
    printf '%s' "$ip"
}

detect_default_iface() {
    local iface=""
    iface=$(ip route get 8.8.8.8 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev") print $(i+1)}' | head -1)
    if [[ -z "$iface" ]]; then
        iface=$(ip route show default 2>/dev/null | awk '/default/ {print $5}' | head -1)
    fi
    printf '%s' "$iface"
}

# --- DOCKER И COMPOSE ---

docker_compose_cmd() {
    if docker compose version &>/dev/null; then
        docker compose "$@"
    elif command -v docker-compose &>/dev/null; then
        docker-compose "$@"
    else
        die "Не найден ни 'docker compose', ни 'docker-compose'."
    fi
}

ensure_docker() {
    if ! command -v docker &>/dev/null; then
        log_info "Docker не найден. Устанавливаю Docker..."
        curl -fsSL https://get.docker.com | sh || die "Не удалось установить Docker."
        systemctl enable --now docker >/dev/null 2>&1 || true
    else
        systemctl start docker >/dev/null 2>&1 || true
    fi

    if ! docker compose version &>/dev/null && ! command -v docker-compose &>/dev/null; then
        log_info "Устанавливаю Docker Compose..."
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq >/dev/null 2>&1 || true
        apt-get install -y -qq docker-compose-plugin >/dev/null 2>&1 \
            || apt-get install -y -qq docker-compose-v2 >/dev/null 2>&1 \
            || apt-get install -y -qq docker-compose >/dev/null 2>&1 || true
    fi

    ensure_docker_address_pools
}

ensure_docker_address_pools() {
    mkdir -p /etc/docker
    local daemon_file="/etc/docker/daemon.json"
    local changed=0

    if [[ ! -f "$daemon_file" ]]; then
        cat > "$daemon_file" <<'EOF'
{
  "default-address-pools": [
    { "base": "172.80.0.0/16", "size": 24 },
    { "base": "172.90.0.0/16", "size": 24 }
  ]
}
EOF
        changed=1
    elif ! grep -q '"default-address-pools"' "$daemon_file" 2>/dev/null; then
        if command -v python3 &>/dev/null; then
            if python3 - "$daemon_file" <<'PY'
import json, sys
path = sys.argv[1]
try:
    with open(path, "r", encoding="utf-8") as f:
        data = json.load(f)
except Exception:
    sys.exit(1)
if not isinstance(data, dict):
    sys.exit(1)
if "default-address-pools" not in data:
    data["default-address-pools"] = [
        {"base": "172.80.0.0/16", "size": 24},
        {"base": "172.90.0.0/16", "size": 24},
    ]
    with open(path, "w", encoding="utf-8") as f:
        json.dump(data, f, indent=2)
        f.write("\n")
    sys.exit(0)
sys.exit(2)
PY
            then
                changed=1
            fi
        fi
    fi

    if [[ "$changed" -eq 1 ]]; then
        log_info "Обновлён /etc/docker/daemon.json (default-address-pools). Перезапускаю Docker..."
        systemctl restart docker || true
        sleep 2
    fi
}

ensure_shared_docker_resources() {
    local subnet="${1:-172.28.200.0/24}"

    if ! docker volume inspect "$KASKAD_AWG_VOLUME" &>/dev/null; then
        log_info "Создаю Docker-том ${KASKAD_AWG_VOLUME}..."
        docker volume create "$KASKAD_AWG_VOLUME" >/dev/null
    fi

    if ! docker network inspect "$KASKAD_DOCKER_NET" &>/dev/null; then
        log_info "Создаю Docker-сеть ${KASKAD_DOCKER_NET} (${subnet})..."
        if ! docker network create --driver bridge --subnet="$subnet" "$KASKAD_DOCKER_NET" >/dev/null 2>&1; then
            local fallback_subnets=("172.28.201.0/24" "172.28.202.0/24" "172.29.200.0/24" "10.248.200.0/24")
            local created=0 fb
            for fb in "${fallback_subnets[@]}"; do
                if docker network create --driver bridge --subnet="$fb" "$KASKAD_DOCKER_NET" >/dev/null 2>&1; then
                    log_warn "Подсеть ${subnet} занята, создана сеть ${KASKAD_DOCKER_NET} с подсетью ${fb}."
                    [[ -f "$VPN_ENV_FILE" ]] && env_set "$VPN_ENV_FILE" "AWG_DOCKER_SUBNET" "$fb"
                    created=1
                    break
                fi
            done
            if [[ "$created" -eq 0 ]]; then
                log_warn "Резервные подсети заняты, создаю сеть ${KASKAD_DOCKER_NET} с автоподсетью..."
                docker network create --driver bridge "$KASKAD_DOCKER_NET" >/dev/null
            fi
        fi
    fi
}

ensure_sui_docker_volumes() {
    local vol
    for vol in "$KASKAD_SUI_DB_VOLUME" "$KASKAD_SUI_CERT_VOLUME"; do
        if ! docker volume inspect "$vol" &>/dev/null; then
            log_info "Создаю Docker-том ${vol}..."
            docker volume create "$vol" >/dev/null
        fi
    done
}

ensure_adguard_docker_volumes() {
    local vol
    for vol in "$KASKAD_ADGUARD_WORK_VOLUME" "$KASKAD_ADGUARD_CONF_VOLUME"; do
        if ! docker volume inspect "$vol" &>/dev/null; then
            log_info "Создаю Docker-том ${vol}..."
            docker volume create "$vol" >/dev/null
        fi
    done
}

# Возвращает актуальный IPv4 CIDR сети kaskad_awgnet (например 172.28.200.0/24)
kaskad_get_awgnet_subnet() {
    local fallback
    fallback=$(env_get "$VPN_ENV_FILE" "AWG_DOCKER_SUBNET" "172.28.200.0/24")
    if command -v docker &>/dev/null && docker network inspect "$KASKAD_DOCKER_NET" &>/dev/null; then
        local inspected=""
        inspected=$(docker network inspect "$KASKAD_DOCKER_NET" 2>/dev/null | py3_cmd -c '
import json, sys
try:
    data = json.load(sys.stdin)
    cfgs = (data[0].get("IPAM") or {}).get("Config") or []
    for c in cfgs:
        sub = (c.get("Subnet") or "").strip()
        if "." in sub and "/" in sub:
            print(sub)
            break
except Exception:
    pass
' 2>/dev/null || true)
        if [[ -n "$inspected" ]]; then
            printf '%s' "$inspected"
            return 0
        fi
    fi
    printf '%s' "$fallback"
}

# Вычисляет статический IPv4 по смещению внутри kaskad_awgnet (10 -> .10 для AWG, 20 -> .20 для S-UI)
kaskad_get_awgnet_ip() {
    local offset="${1:-10}"
    local subnet
    subnet=$(kaskad_get_awgnet_subnet)
    py3_cmd - "$subnet" "$offset" <<'PY'
import ipaddress, sys
net = ipaddress.ip_network(sys.argv[1], strict=False)
idx = int(sys.argv[2])
print(str(net.network_address + idx))
PY
}

# Проверяет, поддерживает ли существующая Docker-сеть kaskad_awgnet статические ipv4_address
kaskad_awgnet_supports_static_ip() {
    command -v docker &>/dev/null || return 0
    docker network inspect "$KASKAD_DOCKER_NET" &>/dev/null || return 0
    docker network inspect "$KASKAD_DOCKER_NET" 2>/dev/null | py3_cmd -c '
import json, sys
try:
    data = json.load(sys.stdin)
    cfgs = (data[0].get("IPAM") or {}).get("Config") or []
    # В Docker пользовательский --subnet задаёт Config без вспомогательного пула по умолчанию,
    # но проще проверить наличие валидного IPv4 Subnet в IPAM.Config
    for c in cfgs:
        if "." in (c.get("Subnet") or ""):
            sys.exit(0)
except Exception:
    pass
sys.exit(1)
' 2>/dev/null
}
