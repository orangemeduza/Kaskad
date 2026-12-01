#!/bin/bash
# Bootstrap-установщик и обновлятор платформы Kaskad
set -euo pipefail

RED='\033[0;31m'
GREEN='\033[0;32m'
CYAN='\033[0;36m'
YELLOW='\033[1;33m'
NC='\033[0m'

KASKAD_HOME="${KASKAD_HOME:-/opt/kaskad}"
KASKAD_ETC="${KASKAD_ETC:-/etc/kaskad}"
KASKAD_REPO_URL="${KASKAD_REPO_URL:-https://github.com/orangemeduza/kascad.git}"
KASKAD_BRANCH="${KASKAD_BRANCH:-main}"

if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
    echo -e "${RED}[ERROR] Запустите установщик с правами root (sudo bash install.sh)!${NC}" >&2
    exit 1
fi

echo -e "${CYAN}[*] Подготовка окружения Kaskad...${NC}"
export DEBIAN_FRONTEND=noninteractive
PKGS=()
command -v git     &>/dev/null || PKGS+=("git")
command -v curl    &>/dev/null || PKGS+=("curl")
command -v openssl &>/dev/null || PKGS+=("openssl")
command -v python3 &>/dev/null || PKGS+=("python3")
dpkg -s ca-certificates &>/dev/null || PKGS+=("ca-certificates")

if [[ ${#PKGS[@]} -gt 0 ]]; then
    echo -e "${CYAN}[*] Устанавливаю базовые пакеты: ${PKGS[*]}...${NC}"
    apt-get update -qq
    apt-get install -y -qq "${PKGS[@]}"
fi

SCRIPT_DIR=$(cd -P "$(dirname "${BASH_SOURCE[0]}")" && pwd)

mkdir -p "$KASKAD_ETC" "${KASKAD_HOME}/runtime/vpn" "${KASKAD_HOME}/runtime/bot" "${KASKAD_HOME}/runtime/routing"
chmod 700 "$KASKAD_ETC" "${KASKAD_HOME}/runtime" 2>/dev/null || true

# Сценарий 1: запуск из локального клона репозитория (рядом лежат bin/kaskad и lib/common.sh)
if [[ -f "${SCRIPT_DIR}/bin/kaskad" && -f "${SCRIPT_DIR}/lib/common.sh" ]]; then
    if [[ "$SCRIPT_DIR" != "$KASKAD_HOME" ]]; then
        echo -e "${CYAN}[*] Копирую файлы проекта из ${SCRIPT_DIR} в ${KASKAD_HOME} (сохраняя runtime и /etc/kaskad)...${NC}"
        tar -C "$SCRIPT_DIR" --exclude='./runtime' --exclude='./.idea' -cf - . | tar -C "$KASKAD_HOME" -xf -
    fi
else
    # Сценарий 2: одиночный скачанный install.sh — клонируем или обновляем репозиторий в /opt/kaskad
    if [[ -d "${KASKAD_HOME}/.git" ]]; then
        echo -e "${CYAN}[*] Обновляю существующий репозиторий в ${KASKAD_HOME}...${NC}"
        git -C "$KASKAD_HOME" fetch --all --prune
        git -C "$KASKAD_HOME" checkout "$KASKAD_BRANCH" 2>/dev/null || true
        git -C "$KASKAD_HOME" pull --ff-only origin "$KASKAD_BRANCH" || git -C "$KASKAD_HOME" reset --hard "origin/${KASKAD_BRANCH}"
    else
        echo -e "${CYAN}[*] Клонирую ${KASKAD_REPO_URL} (${KASKAD_BRANCH}) в ${KASKAD_HOME}...${NC}"
        TMP_CLONE=$(mktemp -d /tmp/kaskad-clone-XXXXXX)
        git clone --depth 1 --branch "$KASKAD_BRANCH" "$KASKAD_REPO_URL" "$TMP_CLONE"
        tar -C "$TMP_CLONE" --exclude='./runtime' -cf - . | tar -C "$KASKAD_HOME" -xf -
        rm -rf "$TMP_CLONE"
    fi
fi

# Удаляем возможные CRLF на случай копирования файлов с Windows без git
find "$KASKAD_HOME/bin" "$KASKAD_HOME/lib" "$KASKAD_HOME/templates" "$KASKAD_HOME/install.sh" -type f -exec sed -i 's/\r$//' {} + 2>/dev/null || true

# shellcheck source=lib/common.sh
source "${KASKAD_HOME}/lib/common.sh"
kaskad_fix_executable_bits

# Удаляем устаревшую команду gokaskad и старую копию скрипта в /usr/local/bin/kaskad, ставим симлинк
rm -f /usr/local/bin/gokaskad
if [[ -f /usr/local/bin/kaskad && ! -L /usr/local/bin/kaskad ]]; then
    rm -f /usr/local/bin/kaskad
fi
ln -sf "${KASKAD_HOME}/bin/kaskad" /usr/local/bin/kaskad

echo -e "${GREEN}[OK] Kaskad установлен в ${KASKAD_HOME}. Команда 'kaskad' доступна глобально.${NC}"

if [[ "${1:-}" == "--no-menu" ]]; then
    exit 0
fi

exec /usr/local/bin/kaskad "$@"
