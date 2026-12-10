#!/bin/bash

# Обёртка для совместимости: если скрипт запущен через sh, перезапустить через bash
if [ -z "$BASH_VERSION" ]; then
    if command -v bash >/dev/null 2>&1; then
        exec bash "$0" "$@"
    else
        echo "Ошибка: bash не найден. Требуется bash 4.0+." >&2
        exit 1
    fi
fi

set -o pipefail

# ============================================================
# СКРИПТ АВТОМАТИЗАЦИИ НАСТРОЙКИ СЕРВЕРА
# Совместимость: Ubuntu, Debian (с sudo и без sudo)
# ============================================================

# Переменные
username=""
USE_SUDO=""
PROTECTION_VERSION="1.7.31"
PROTECTION_COMMAND_PATH="/usr/local/bin/protection"
PROTECTION_UPDATE_URL="https://raw.githubusercontent.com/svu2009-prog/Protection/main/protection.sh"
# Аргументы исходного запуска сохраняются для корректного перезапуска после обновления.
PROTECTION_START_ARGS=("$@")

# ============================================================
# КОНФИГУРАЦИЯ ПО УМОЛЧАНИЮ
# ============================================================

INFO_FILE="/root/info.txt"

F2B_BANTIME_DEFAULT=3600
F2B_FINDTIME_DEFAULT=2400
F2B_MAXRETRY_DEFAULT=3
F2B_RECIDIVE_BANTIME=604800
F2B_RECIDIVE_FINDTIME=172800
F2B_RECIDIVE_MAXRETRY=2


# Зарезервированные имена пользователей (системные)
RESERVED_USERNAMES=(root bin daemon adm lp sync shutdown halt mail news uucp operator games ftp nobody systemd-timesync systemd-network systemd-resolve systemd-bus-proxy sys log uuidd admin)

# ============================================================
# ОПРЕДЕЛЕНИЕ НАЛИЧИЯ SUDO
# ============================================================

# Проверка наличия sudo и определение префикса команд
check_sudo() {
    if command -v sudo &>/dev/null; then
        USE_SUDO="sudo"
    else
        USE_SUDO=""
        yellow "ВНИМАНИЕ: sudo не установлен, команды будут выполняться напрямую"
    fi
}

show_version() {
    echo "protection v${PROTECTION_VERSION}"
}

resolve_current_script_path() {
    local script_source="${BASH_SOURCE[0]}"

    if [[ -z "$script_source" || ! -f "$script_source" ]]; then
        return 1
    fi

    if command -v readlink &>/dev/null; then
        readlink -f "$script_source" 2>/dev/null && return 0
    fi

    local script_dir
    script_dir="$(cd "$(dirname "$script_source")" && pwd -P)" || return 1
    printf "%s/%s\n" "$script_dir" "$(basename "$script_source")"
}

compare_versions() {
    local current=$1 installed=$2
    local current_major current_minor current_patch installed_major installed_minor installed_patch

    # Валидируем формат обеих версий (MAJOR.MINOR.PATCH, только цифры)
    if [[ ! "$current" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
        echo "older"
        return 0
    fi
    if [[ ! "$installed" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
        echo "older"
        return 0
    fi

    IFS=. read -r current_major current_minor current_patch <<< "$current"
    IFS=. read -r installed_major installed_minor installed_patch <<< "$installed"

    # Пустые компоненты (напр. "1.2" без patch) приводим к 0
    : "${current_patch:=0}"
    : "${installed_patch:=0}"

    if (( installed_major == current_major && installed_minor == current_minor && installed_patch == current_patch )); then
        echo "same"
    elif (( installed_major > current_major || (installed_major == current_major && installed_minor > current_minor) || (installed_major == current_major && installed_minor == current_minor && installed_patch > current_patch) )); then
        echo "newer"
    else
        echo "older"
    fi
}

is_legacy_protection_version() {
    local version=$1
    [[ "$version" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]] &&
        [[ "$(compare_versions "1.7.8" "$version")" != "newer" ]]
}

get_script_version() {
    local script_file=$1 line ver
    line=$(grep -m1 '^PROTECTION_VERSION=' "$script_file" 2>/dev/null) || return 1
    ver="${line#*=}"
    ver="${ver//\"/}"
    ver="${ver//$'\r'/}"
    echo "$ver"
}

ensure_global_command() {
    local script_path installed_version version_status command_dir temp_path
    local legacy_version="no"

    if ! script_path="$(resolve_current_script_path)"; then
        yellow "Не удалось определить путь к текущему скрипту, команда protection не создана."
        return 0
    fi

    if [[ -f "$PROTECTION_COMMAND_PATH" ]]; then
        installed_version="$(get_script_version "$PROTECTION_COMMAND_PATH")"
        version_status="$(compare_versions "$PROTECTION_VERSION" "$installed_version")"

        if [[ "$version_status" == "same" && ! -L "$PROTECTION_COMMAND_PATH" ]]; then
            return 0
        fi

        if [[ "$script_path" == "$PROTECTION_COMMAND_PATH" ]]; then
            yellow "Глобальная команда protection запущена из установленной копии. Для обновления запустите свежий protection.sh."
            return 0
        fi

        if [[ "$version_status" == "newer" ]]; then
            yellow "Установленная команда protection новее текущего скрипта: $installed_version > $PROTECTION_VERSION."
            return 0
        fi
    elif [[ "$script_path" == "$PROTECTION_COMMAND_PATH" ]]; then
        return 0
    fi

    command_dir="$(dirname "$PROTECTION_COMMAND_PATH")"

    if ! ${USE_SUDO:+$USE_SUDO }mkdir -p "$command_dir"; then
        red "Не удалось создать каталог $command_dir для команды protection."
        return 1
    fi

    if ! temp_path=$(${USE_SUDO:+$USE_SUDO }mktemp "$command_dir/.protection.XXXXXX"); then
        red "Не удалось создать временный файл для команды protection."
        return 1
    fi

    if ! ${USE_SUDO:+$USE_SUDO }cp "$script_path" "$temp_path" ||
        ! ${USE_SUDO:+$USE_SUDO }chmod 755 "$temp_path"; then
        ${USE_SUDO:+$USE_SUDO }rm -f "$temp_path"
        red "Не удалось атомарно установить глобальную команду $PROTECTION_COMMAND_PATH."
        return 1
    fi

    if is_legacy_protection_version "$installed_version"; then
        legacy_version="yes"
    fi
    if [[ -f "$PROTECTION_COMMAND_PATH" ]] &&
        ! ${USE_SUDO:+$USE_SUDO }cp -p "$PROTECTION_COMMAND_PATH" "${PROTECTION_COMMAND_PATH}.bak"; then
        ${USE_SUDO:+$USE_SUDO }rm -f "$temp_path"
        red "Не удалось создать резервную копию $PROTECTION_COMMAND_PATH."
        return 1
    fi
    if [[ "$legacy_version" == "yes" ]] &&
        ! ${USE_SUDO:+$USE_SUDO }rm -f "$PROTECTION_COMMAND_PATH"; then
        ${USE_SUDO:+$USE_SUDO }rm -f "$temp_path"
        red "Не удалось удалить устаревшую версию $PROTECTION_COMMAND_PATH."
        return 1
    fi
    if ! ${USE_SUDO:+$USE_SUDO }mv -f "$temp_path" "$PROTECTION_COMMAND_PATH"; then
        if [[ "$legacy_version" == "yes" && -f "${PROTECTION_COMMAND_PATH}.bak" ]]; then
            ${USE_SUDO:+$USE_SUDO }cp -p "${PROTECTION_COMMAND_PATH}.bak" "$PROTECTION_COMMAND_PATH"
        fi
        ${USE_SUDO:+$USE_SUDO }rm -f "$temp_path"
        red "Не удалось установить глобальную команду $PROTECTION_COMMAND_PATH."
        return 1
    fi

    purple "Глобальная команда protection обновлена: $PROTECTION_COMMAND_PATH"
}

check_for_updates() {
    local temp_path remote_version version_status command_dir install_path
    local backup_path="${PROTECTION_COMMAND_PATH}.bak" installed_version=""

    cyan "Проверяем наличие обновлений protection..."
    temp_path="$(mktemp "${TMPDIR:-/tmp}/protection-update.XXXXXX" 2>/dev/null)" || {
        yellow "Не удалось создать временный файл для обновления."
        return 0
    }
    if command -v curl >/dev/null 2>&1; then
        if ! curl --fail --location --silent --show-error --connect-timeout 5 --max-time 30 \
            --retry 2 --retry-delay 1 -o "$temp_path" "$PROTECTION_UPDATE_URL" 2>/dev/null; then
            rm -f -- "$temp_path"
            yellow "Не удалось проверить обновления. Продолжаем работу текущей версией."
            return 0
        fi
    elif command -v wget >/dev/null 2>&1; then
        if ! wget -q --timeout=10 --tries=2 -O "$temp_path" "$PROTECTION_UPDATE_URL" 2>/dev/null; then
            rm -f -- "$temp_path"
            yellow "Не удалось проверить обновления. Продолжаем работу текущей версией."
            return 0
        fi
    else
        rm -f -- "$temp_path"
        yellow "Не найден curl или wget. Проверка обновлений пропущена."
        return 0
    fi

    if [[ ! -s "$temp_path" ]] || ! remote_version="$(get_script_version "$temp_path")" ||
        [[ ! "$remote_version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        rm -f -- "$temp_path"
        red "Обновление отклонено: файл пустой или содержит некорректную версию."
        return 0
    fi
    if ! bash -n "$temp_path"; then
        rm -f -- "$temp_path"
        red "Обновление отклонено: синтаксическая ошибка Bash."
        return 0
    fi

    version_status="$(compare_versions "$PROTECTION_VERSION" "$remote_version")"
    if [[ "$version_status" != "newer" ]]; then
        rm -f -- "$temp_path"
        green "Установлена актуальная версия protection: $PROTECTION_VERSION"
        return 0
    fi

    yellow "Доступно обновление protection: $PROTECTION_VERSION -> $remote_version"
    if [[ "$(prompt_yes_no "Обновить protection сейчас?" "no")" != "yes" ]]; then
        rm -f -- "$temp_path"
        return 0
    fi

    command_dir="$(dirname "$PROTECTION_COMMAND_PATH")"
    if ! ${USE_SUDO:+$USE_SUDO }mkdir -p "$command_dir"; then
        rm -f -- "$temp_path"
        red "Не удалось создать каталог $command_dir."
        return 0
    fi
    if ! install_path=$(${USE_SUDO:+$USE_SUDO }mktemp "$command_dir/.protection-update.XXXXXX"); then
        rm -f -- "$temp_path"
        red "Не удалось создать временный файл установки."
        return 0
    fi
    if ! ${USE_SUDO:+$USE_SUDO }install -m 0755 "$temp_path" "$install_path" ||
        ! ${USE_SUDO:+$USE_SUDO }bash -n "$install_path" ||
        [[ "$(${USE_SUDO:+$USE_SUDO }grep -m1 '^PROTECTION_VERSION=' "$install_path" 2>/dev/null | cut -d'"' -f2)" != "$remote_version" ]]; then
        ${USE_SUDO:+$USE_SUDO }rm -f -- "$install_path"
        rm -f -- "$temp_path"
        red "Обновление не прошло проверку после копирования."
        return 0
    fi

    if [[ -e "$PROTECTION_COMMAND_PATH" ]]; then
        if ! ${USE_SUDO:+$USE_SUDO }cp -p -- "$PROTECTION_COMMAND_PATH" "$backup_path"; then
            ${USE_SUDO:+$USE_SUDO }rm -f -- "$install_path"
            rm -f -- "$temp_path"
            red "Не удалось создать резервную копию текущей версии."
            return 0
        fi
        installed_version="$(get_script_version "$PROTECTION_COMMAND_PATH" 2>/dev/null || true)"
    fi

    if ! ${USE_SUDO:+$USE_SUDO }mv -f -- "$install_path" "$PROTECTION_COMMAND_PATH"; then
        ${USE_SUDO:+$USE_SUDO }rm -f -- "$install_path"
        rm -f -- "$temp_path"
        red "Не удалось атомарно установить обновление."
        return 0
    fi
    rm -f -- "$temp_path"

    # Проверяем установленный файл до передачи управления новой версии.
    if ! ${USE_SUDO:+$USE_SUDO }bash -n "$PROTECTION_COMMAND_PATH" ||
        [[ "$(get_script_version "$PROTECTION_COMMAND_PATH" 2>/dev/null || true)" != "$remote_version" ]]; then
        if [[ -f "$backup_path" ]]; then
            ${USE_SUDO:+$USE_SUDO }mv -f -- "$backup_path" "$PROTECTION_COMMAND_PATH"
        fi
        red "Установленная версия не прошла контроль. Выполнен откат."
        return 0
    fi

    purple "Protection обновлён до версии $remote_version. Перезапускаем скрипт."
    exec "$PROTECTION_COMMAND_PATH" "${PROTECTION_START_ARGS[@]}"
    local exec_status=$?
    if [[ -f "$backup_path" ]]; then
        ${USE_SUDO:+$USE_SUDO }mv -f -- "$backup_path" "$PROTECTION_COMMAND_PATH"
    fi
    red "Не удалось запустить обновлённую версию (код $exec_status). Предыдущая версия восстановлена."
    return 0
}

# ============================================================
# ФУНКЦИИ ДЛЯ ЦВЕТНОГО ВЫВОДА
# ============================================================

# Основная функция для цветного вывода
color_echo() {
    local color_code=$1 message=$2
    printf '\033[%sm %s \033[0m\n' "$color_code" "$message"
}

# Цветные обертки для различных типов сообщений
# shellcheck disable=SC2329 # Обёртки предназначены для вызова из меню и расширений.
black() { color_echo 90 "$1"; }
red() { color_echo 91 "$1"; }
green() { color_echo 92 "$1"; }
yellow() { color_echo 93 "$1"; }
# shellcheck disable=SC2329 # Обёртки предназначены для вызова из меню и расширений.
blue() { color_echo 94 "$1"; }
purple() { color_echo 95 "$1"; }
# shellcheck disable=SC2329 # Обёртки предназначены для вызова из меню и расширений.
cyan() { color_echo 96 "$1"; }
# shellcheck disable=SC2329 # Обёртки предназначены для вызова из меню и расширений.
white() { color_echo 97 "$1"; }

case "${1:-}" in
    -v|--version)
        show_version
        exit 0
        ;;
esac

# ============================================================
# ВСПОМОГАТЕЛЬНЫЕ ФУНКЦИИ

# Отрисовка интерактивного меню для select_menu.
render_menu() {
    local title=$1 selected=$2 labels_name=$3 redraw=${4:-0}
    local -n labels_ref=$labels_name
    local menu_lines=$((${#labels_ref[@]} + 4))
    
    [[ -n "$title" ]] && menu_lines=$((menu_lines + 1))
    
    if [[ "$redraw" -eq 1 ]]; then
        printf "\033[%sA" "$menu_lines"
    fi
    
    printf "\033[2K"
    echo " "
    if [[ -n "$title" ]]; then
        printf "\033[2K"
        green "$title"
    fi
    printf "\033[2K"
    echo " "
    
    for i in "${!labels_ref[@]}"; do
        if [[ "$i" -eq "$selected" ]]; then
            printf "\033[2K\033[93m> %s\033[0m\n" "${labels_ref[$i]}"
        else
            printf "\033[2K\033[92m  %s\033[0m\n" "${labels_ref[$i]}"
        fi
    done
    
    printf "\033[2K"
    echo " "
    printf "\033[2K"
    yellow "Стрелки ↑/↓ - выбор, Enter - подтвердить, цифра + Enter - выбор по номеру"
}

# Универсальный выбор пункта меню стрелками, Enter или числом.
select_menu() {
    local title=$1 labels_name=$2 values_name=$3 selected=${4:-0}
    local -n labels_ref=$labels_name
    local -n values_ref=$values_name
    local key extra typed zero_value_index=-1
    
    MENU_CHOICE=""
    
    if [[ ${#labels_ref[@]} -eq 0 || ${#labels_ref[@]} -ne ${#values_ref[@]} ]]; then
        red "Ошибка меню: некорректный список пунктов."
        return 1
    fi
    
    for i in "${!values_ref[@]}"; do
        if [[ "${values_ref[$i]}" == "0" ]]; then
            zero_value_index=$i
            break
        fi
    done
    
    if [[ ! -t 0 ]]; then
        echo " "
        [[ -n "$title" ]] && green "$title"
        echo " "
        for i in "${!labels_ref[@]}"; do
            echo "${labels_ref[$i]}"
        done
        echo " "
        while true; do
            if ! read -r -p " Выберите пункт и нажмите ENTER: " MENU_CHOICE; then
                if [[ "$zero_value_index" -ge 0 ]]; then
                    MENU_CHOICE="0"
                    return 0
                fi
                MENU_CHOICE=""
                return 1
            fi
            for i in "${!values_ref[@]}"; do
                if [[ "${values_ref[$i]}" == "$MENU_CHOICE" ]]; then
                    return 0
                fi
            done
            red "Некорректный выбор."
        done
    fi
    
    [[ "$selected" =~ ^[0-9]+$ ]] || selected=0
    if [[ "$selected" -lt 0 || "$selected" -ge ${#labels_ref[@]} ]]; then
        selected=0
    fi
    
    tput civis 2>/dev/null || true
    local menu_rendered=0
    
    while true; do
        render_menu "$title" "$selected" "$labels_name" "$menu_rendered"
        menu_rendered=1
        IFS= read -rsn1 key
        
        case "$key" in
            "")
                if [[ -n "$typed" ]]; then
                    for i in "${!values_ref[@]}"; do
                        if [[ "${values_ref[$i]}" == "$typed" ]]; then
                            MENU_CHOICE="$typed"
                            tput cnorm 2>/dev/null || true
                            echo " "
                            return 0
                        fi
                    done
                    red "Некорректный выбор."
                    typed=""
                else
                    MENU_CHOICE="${values_ref[$selected]}"
                    tput cnorm 2>/dev/null || true
                    echo " "
                    return 0
                fi
                ;;
            $'\e')
                typed=""
                extra=""
                IFS= read -rsn2 -t 0.1 extra || true
                case "$extra" in
                    "[A"|OD)
                        ((selected--))
                        [[ "$selected" -lt 0 ]] && selected=$((${#labels_ref[@]} - 1))
                        ;;
                    "[B"|OC)
                        ((selected++))
                        [[ "$selected" -ge ${#labels_ref[@]} ]] && selected=0
                        ;;
                    *)
                        if [[ "$zero_value_index" -ge 0 ]]; then
                            MENU_CHOICE="0"
                            tput cnorm 2>/dev/null || true
                            echo " "
                            return 0
                        fi
                        ;;
                esac
                ;;
            q|Q)
                typed=""
                if [[ "$zero_value_index" -ge 0 ]]; then
                    MENU_CHOICE="0"
                    tput cnorm 2>/dev/null || true
                    echo " "
                    return 0
                fi
                ;;
            [0-9])
                typed+="$key"
                echo -n "$key"
                ;;
        esac
    done
}

trap 'tput cnorm 2>/dev/null || true' EXIT

# ============================================================

# Проверка наличия интернета
check_internet() {
    # Проверка через ICMP
    if command -v ping &>/dev/null; then
        ping -c1 -W2 1.1.1.1 >/dev/null 2>&1 && return 0
        ping -c1 -W2 8.8.8.8 >/dev/null 2>&1 && return 0
    fi
    
    # Проверка через HTTP(S)
    if command -v curl &>/dev/null; then
        curl -fsS --max-time 5 https://deb.debian.org >/dev/null 2>&1 && return 0
        curl -fsS --max-time 5 https://archive.ubuntu.com >/dev/null 2>&1 && return 0
    fi
    
    if command -v wget &>/dev/null; then
        wget -q --timeout=5 --spider https://deb.debian.org >/dev/null 2>&1 && return 0
        wget -q --timeout=5 --spider https://archive.ubuntu.com >/dev/null 2>&1 && return 0
    fi
    
    return 1
}


# Проверка, занят ли порт
port_in_use() {
    local port=$1
    if command -v ss &>/dev/null; then
        ss -H -ltn 2>/dev/null | awk -v port=":$port" '$4 ~ (port "$") { found=1 } END { exit !found }'
        return $?
    fi
    if command -v netstat &>/dev/null; then
        netstat -ltn 2>/dev/null | awk -v port=":$port" '$4 ~ (port "$") { found=1 } END { exit !found }'
        return $?
    fi
    return 1
}

# Есть ли у порта IPv4-слушатель (0.0.0.0:PORT, конкретный не-loopback IPv4 или dual-stack *:PORT).
# Если проверить нечем (нет ни ss, ни netstat) — не блокируем действие (return 0).
ssh_ipv4_listening() {
    local port=$1 out
    if command -v ss &>/dev/null; then
        out=$(ss -H -ltn 2>/dev/null)
    elif command -v netstat &>/dev/null; then
        out=$(netstat -ltn 2>/dev/null)
    else
        return 0
    fi
    printf '%s\n' "$out" | awk -v port="$port" '
        $4 !~ /^127\./ && $4 ~ ("^([0-9]+\\.[0-9]+\\.[0-9]+\\.[0-9]+|\\*):" port "$") { found=1 }
        END { exit !found }'
}

# Можно ли безопасно добавлять [::] в ListenStream: IPv6-стек есть и не отключен параметром ядра.
ipv6_listen_supported() {
    ipv6_stack_available && [[ -e /proc/net/if_inet6 ]] &&
        ! grep -q 'ipv6.disable=1' /proc/cmdline 2>/dev/null
}

# Установить одну директиву в drop-in файле, СОХРАНИВ остальные строки файла.
# Аргументы: файл, ключ, значение. Запись атомарная (tmp + mv).
sshd_dropin_set() {
    local file=$1 key=$2 value=$3 tmp
    tmp=$(mktemp "${file}.XXXXXX") || return 1
    {
        if [[ -f "$file" ]]; then
            grep -viE "^[[:space:]]*${key}[[:space:]]" "$file" || true
        fi
        printf '%s %s\n' "$key" "$value"
    } > "$tmp" && chmod 644 "$tmp" && mv -f -- "$tmp" "$file" || {
        rm -f -- "$tmp"
        return 1
    }
}

# Записать socket drop-in с явными IPv4 (всегда) и IPv6 (если доступен) адресами для списка портов.
# Аргументы: файл, затем порты. Пустой ListenStream= сбрасывает адреса из unit и других drop-in.
write_ssh_socket_dropin() {
    local file=$1 port
    shift
    {
        printf '[Socket]\nListenStream=\n'
        for port in "$@"; do
            printf 'ListenStream=0.0.0.0:%s\n' "$port"
            if ipv6_listen_supported; then
                printf 'ListenStream=[::]:%s\n' "$port"
            fi
        done
    } > "$file"
}

# Проверка, что SSH слушает IPv4 на всех своих портах. В socket-режиме предлагает исправить drop-in.
verify_ssh_ipv4() {
    local mode unit port missing="" dropin backup="" existed="no" ports=()
    mode="$(detect_ssh_mode 2>/dev/null || true)"
    [[ -n "$mode" ]] || return 0

    mapfile -t ports < <(get_ssh_ports)
    for port in "${ports[@]}"; do
        [[ -n "$port" ]] || continue
        ssh_ipv4_listening "$port" || missing="$missing $port"
    done
    [[ -z "$missing" ]] && return 0

    red "ВНИМАНИЕ: SSH не слушает IPv4 на портах:$missing"
    if [[ "$mode" != socket:* ]]; then
        yellow "Проверьте в sshd_config директивы AddressFamily и ListenAddress (sshd -T | grep -Ei 'addressfamily|listenaddress')."
        return 1
    fi

    unit="${mode#socket:}"
    dropin="/etc/systemd/system/${unit}.d/zz-protection-port.conf"
    yellow "SSH работает через $unit; в ListenStream, вероятно, нет IPv4-адреса (только [::])."
    if [[ "$(prompt_yes_no "Записать явные ListenStream для IPv4 и IPv6 и перезапустить $unit?" "yes")" != "yes" ]]; then
        return 1
    fi

    mkdir -p "$(dirname "$dropin")" || { red "Не удалось создать каталог $(dirname "$dropin")."; return 1; }
    if [[ -f "$dropin" ]]; then
        existed="yes"
        backup=$(mktemp "$(dirname "$dropin")/.zz-protection-port.XXXXXX.bak") || { red "Не удалось создать резервную копию $dropin."; return 1; }
        cp -p -- "$dropin" "$backup" || { rm -f -- "$backup"; red "Не удалось создать резервную копию $dropin."; return 1; }
    fi

    if write_ssh_socket_dropin "$dropin" "${ports[@]}" && systemctl daemon-reload && systemctl restart "$unit"; then
        missing=""
        for port in "${ports[@]}"; do
            for _ in {1..20}; do
                ssh_ipv4_listening "$port" && break
                sleep 0.25
            done
            ssh_ipv4_listening "$port" || missing="$missing $port"
        done
    else
        missing="${ports[*]}"
    fi

    if [[ -n "$missing" ]]; then
        red "Не удалось восстановить IPv4-слушатель. Выполняется откат $dropin."
        if [[ "$existed" == yes ]]; then cp -p -- "$backup" "$dropin"; else rm -f -- "$dropin"; fi
        systemctl daemon-reload >/dev/null 2>&1
        systemctl restart "$unit" >/dev/null 2>&1
        [[ -n "$backup" ]] && rm -f -- "$backup"
        return 1
    fi
    [[ -n "$backup" ]] && rm -f -- "$backup"
    purple "IPv4-слушатель SSH восстановлен ($unit)."
}

# Короткий статус службы
service_short_status() {
    local svc=$1
    if systemctl is-active --quiet "$svc" 2>/dev/null; then
        green "$svc активен"
    else
        yellow "$svc не активен"
    fi
}

# Обработчик прерывания
# shellcheck disable=SC2329 # Вызывается trap on_interrupt INT.
on_interrupt() {
    red "Работа скрипта прервана пользователем."
    exit 1
}


# ============================================================
# ПРОВЕРКА ПРАВ И ИНИЦИАЛИЗАЦИЯ
# ============================================================

trap on_interrupt INT

# Проверка запуска от root
precheck() {
    if [[ $EUID -ne 0 ]]; then
        red "Этот скрипт должен быть запущен от пользователя root"
        exit 1
    fi
    
    # Определяем наличие sudo
    check_sudo
    
    # Если sudo не установлен, предлагаем установить
    if [[ -z "$USE_SUDO" ]]; then
        if [[ "$(prompt_yes_no "sudo не установлен. Установить sudo?" "no")" == "yes" ]]; then
            install_sudo_package
            check_sudo
        fi
    fi

    ensure_global_command
    check_for_updates "$@"

    # Самопроверка при запуске: SSH должен слушать IPv4 (частая проблема: в socket drop-in остаётся только [::]).
    verify_ssh_ipv4

    main
}

# Установка пакета sudo
install_sudo_package() {
    # Проверка наличия интернета
    if ! check_internet; then
        red "Нет подключения к интернету."
        if [[ "$(prompt_yes_no "Продолжить без подключения?" "no")" == "no" ]]; then
            return
        fi
    fi

    green "Устанавливаем sudo..."
    if ${USE_SUDO:+$USE_SUDO }apt update -y && ${USE_SUDO:+$USE_SUDO }apt install sudo -y; then
        if command -v sudo &>/dev/null; then
            purple "sudo успешно установлен."
        else
            red "sudo установлен, но binary недоступен в PATH."
        fi
    else
        red "Ошибка при установке sudo (apt update/install завершился с ошибкой)."
    fi
}

# ============================================================
# ВСПОМОГАТЕЛЬНЫЕ ФУНКЦИИ ВАЛИДАЦИИ
# ============================================================

# Проверка порта (по умолчанию 1024-65535)
validate_port() {
    local port=$1
    local min=${2:-1024}
    local max=${3:-65535}
    [[ "$port" =~ ^[0-9]+$ && "$port" -ge "$min" && "$port" -le "$max" ]]
}

# Проверка порта SSH (диапазон 1024-65535)
# Получение текущего порта SSH из конфигурации
get_ssh_ports() {
    local ports=""
    if command -v sshd >/dev/null 2>&1; then
        ports="$(sshd -T 2>/dev/null | awk '$1 == "port" {print $2}' | sort -nu)"
    fi
    if [[ -z "$ports" ]]; then
        ports="$(awk 'tolower($1)=="port" && $1 !~ /^#/ {print $2}' /etc/ssh/sshd_config 2>/dev/null | sort -nu)"
    fi
    if [[ -z "$ports" ]]; then ports="22"; fi
    printf '%s\n' "$ports"
}

get_ssh_port() {
    get_ssh_ports | head -n1
}

ufw_allow_port() {
    local port=$1
    local proto=$2

    if ! validate_port "$port" 1 65535; then
        red "Некорректный порт для UFW: $port"
        return 1
    fi

    case "$proto" in
        tcp|udp) ;;
        *)
            red "Некорректный протокол для UFW: $proto"
            return 1
            ;;
    esac

    echo "y" | ${USE_SUDO:+$USE_SUDO }ufw allow "$port/$proto" >/dev/null 2>&1
}

# Проверка имени пользователя
validate_username() {
    local username=$1
    
    # Проверка длины (от 4 до 32 символов)
    if [[ ${#username} -lt 4 || ${#username} -gt 32 ]]; then
        red "Имя пользователя должно быть от 4 до 32 символов."
        return 1
    fi
    
    # Проверка формата (буквы, цифры, дефисы, подчеркивания)
    if ! [[ "$username" =~ ^[A-Za-z_][A-Za-z0-9_-]*$ ]]; then
        red "Имя пользователя должно начинаться с буквы или подчеркивания и содержать только буквы, цифры, дефисы и подчеркивания."
        return 1
    fi
    
    # Проверка на зарезервированные имена
    for reserved in "${RESERVED_USERNAMES[@]}"; do
        if [[ "$username" == "$reserved" ]]; then
            red "Имя пользователя '$username' является зарезервированным."
            return 1
        fi
    done
    
    return 0
}

# Проверка пароля (минимум 12 символов, буквы верхнего/нижнего регистра, цифры)
validate_password() {
    local password=$1
    
    # Минимальная длина
    if [[ ${#password} -lt 12 ]]; then
        red "Пароль должен быть не менее 12 символов."
        return 1
    fi
    
    # Наличие строчных букв (POSIX-классы не зависят от локали, в отличие от [a-zа-яё])
    if ! [[ "$password" =~ [[:lower:]] ]]; then
        red "Пароль должен содержать хотя бы одну букву нижнего регистра."
        return 1
    fi

    # Наличие заглавных букв
    if ! [[ "$password" =~ [[:upper:]] ]]; then
        red "Пароль должен содержать хотя бы одну букву верхнего регистра."
        return 1
    fi

    # Наличие цифр
    if ! [[ "$password" =~ [[:digit:]] ]]; then
        red "Пароль должен содержать хотя бы одну цифру."
        return 1
    fi
    
    return 0
}

# ============================================================
# ФУНКЦИИ РАБОТЫ С UFW
# ============================================================

# ============================================================
# ФУНКЦИИ УПРАВЛЕНИЯ ПОЛЬЗОВАТЕЛЯМИ
# ============================================================

# Добавление пользователя в sudoers для выполнения команд без пароля
add_user_nopasswd() {
    local username=$1 sudoers_file temp_file
    
    if [[ -z "$USE_SUDO" ]]; then
        yellow "sudo не установлен, пропускаем настройку NOPASSWD"
        return
    fi
    
    if ! command -v visudo &>/dev/null; then
        red "Команда visudo не найдена; настройка sudoers отменена."
        return 1
    fi

    sudoers_file="/etc/sudoers.d/$username"
    if ! temp_file=$(mktemp "/etc/sudoers.d/.${username}.XXXXXX"); then
        red "Не удалось создать временный sudoers-файл."
        return 1
    fi
    if ! printf '%s ALL=(ALL) NOPASSWD:ALL\n' "$username" > "$temp_file" ||
        ! chmod 0440 "$temp_file" ||
        ! visudo -cf "$temp_file" >/dev/null ||
        ! mv -f -- "$temp_file" "$sudoers_file"; then
        rm -f -- "$temp_file"
        red "Не удалось проверить и атомарно установить /etc/sudoers.d/$username."
        return 1
    fi
    purple "Пользователь $username добавлен в группу для выполнения команд без пароля."
}

# Удаление пользователя из sudoers (возврат требования пароля)
remove_user_nopasswd() {
    local username=$1
    if rm -f "/etc/sudoers.d/$username"; then
        purple "Пользователь $username исключен из группы для выполнения команд без пароля."
    else
        red "Не удалось удалить настройку NOPASSWD для пользователя $username."
        return 1
    fi
}

# Изменение пароля существующего пользователя
change_user_password() {
    local username=$1
    local password password_confirm

    while true; do
        read -rs -p "Введите новый пароль для пользователя $username: " password
        echo

        if validate_password "$password"; then
            read -rs -p "Повторите новый пароль для пользователя $username: " password_confirm
            echo
            
            if [[ "$password" == "$password_confirm" ]]; then
                if printf '%s\n' "$username:$password" | chpasswd; then
                    green "Пароль для пользователя $username успешно изменен."
                    break
                else
                    red "Не удалось изменить пароль для пользователя $username."
                    break
                fi
            else
                red "Пароли не совпадают. Попробуйте снова."
            fi
        fi
    done
}

# Изменение пароля root
change_root_pass() {
    local ROOT_PASSWORD_CONFIRM=""
    if [[ "$(prompt_yes_no "Хотите изменить пароль root?" "no")" == "no" ]]; then
        return
    fi
    
    while true; do
        local root_password
        read -rs -p "Введите новый пароль для root: " root_password
        echo
        
        if validate_password "$root_password"; then
            read -rs -p "Повторите новый пароль для root: " ROOT_PASSWORD_CONFIRM
            echo
            
            if [[ "$root_password" == "$ROOT_PASSWORD_CONFIRM" ]]; then
                if printf '%s\n' "root:$root_password" | chpasswd; then
                    green "Пароль root успешно изменен."
                    unset root_password ROOT_PASSWORD_CONFIRM
                    break
                else
                    red "Не удалось изменить пароль root."
                    unset root_password ROOT_PASSWORD_CONFIRM
                    break
                fi
            else
                red "Пароли не совпадают. Попробуйте снова."
                unset root_password ROOT_PASSWORD_CONFIRM
            fi
        else
            unset root_password
        fi
    done
}

# ============================================================
# ФУНКЦИЯ ИНТЕРАКТИВНЫХ ЗАПРОСОВ
# ============================================================

# Запрос ответа yes/no с выбором по умолчанию
prompt_yes_no() {
    local prompt=$1
    local default=${2:-""}
    local default_hint=""
    
    case "$default" in
        [Yy]*) default_hint=" [YES]";;
        [Nn]*) default_hint=" [NO]";;
        *) default="";;
    esac
    
    while true; do
        if ! read -r -p "$prompt (yes/no)$default_hint: " response; then
            # EOF (stdin закрыт) — возвращаем дефолт, не зацикливаемся
            local eof_answer="$default"
            [[ -z "$eof_answer" ]] && eof_answer="no"
            red "Не удалось прочитать ответ, возвращаем '$eof_answer'." >&2
            echo "$eof_answer"
            [[ "$eof_answer" == "yes" ]] && return 0
            return 1
        fi
        [[ -z "$response" && -n "$default" ]] && response="$default"
        
        case "$response" in
            [Yy]*) echo "yes"; return 0;;
            [Nn]*) echo "no"; return 1;;
            *) red "Пожалуйста, введите 'yes' или 'no'." >&2;;
        esac
    done
}

# ============================================================
# SYSCTL ДРОП-ИН
# ============================================================

# Запись ключей в /etc/sysctl.d/99-protection.conf (с бекапом), удаление
# легаси-записей этих ключей из /etc/sysctl.conf и точечное применение.
# Аргументы: пары "ключ=значение". Возвращает 0, если все ключи применились.
apply_sysctl_keys() {
    local dropin="/etc/sysctl.d/99-protection.conf"
    local pair key esc failed=0
    local -A managed_keys=()
    local preserved_lines=() line existing_key failed_keys=""

    # Ключи, которые перезаписываются этим вызовом
    for pair in "$@"; do
        managed_keys["${pair%%=*}"]=1
    done

    # Сохраняем ключи из существующего дроп-ина, которые этот вызов не перезаписывает
    # (иначе, например, отключение ping затирало настройку IPv6 и наоборот)
    if [[ -f "$dropin" ]]; then
        cp "$dropin" "$dropin.bak" || { red "Не удалось создать резервную копию $dropin."; return 1; }
        while IFS= read -r line; do
            [[ "$line" =~ ^[[:space:]]*([A-Za-z0-9._-]+)[[:space:]]*= ]] || continue
            existing_key="${BASH_REMATCH[1]}"
            [[ -n "${managed_keys[$existing_key]:-}" ]] && continue
            preserved_lines+=("$line")
        done < "$dropin"
    fi

    {
        echo "# Файл управляется скриптом protection"
        if (( ${#preserved_lines[@]} )); then
            for line in "${preserved_lines[@]}"; do
                echo "$line"
            done
        fi
        for pair in "$@"; do
            echo "$pair"
        done
    } > "$dropin" || { red "Не удалось записать $dropin."; return 1; }
    chmod 644 "$dropin" 2>/dev/null

    # Легаси-записи в /etc/sysctl.conf применяются при загрузке после дроп-ина,
    # поэтому их нужно убрать, иначе они перебьют наш файл
    if [[ -f /etc/sysctl.conf ]]; then
        for pair in "$@"; do
            key="${pair%%=*}"
            esc=$(printf '%s' "$key" | sed 's/\./\\./g')
            if grep -qE "^[[:space:]]*${esc}[[:space:]]*=" /etc/sysctl.conf 2>/dev/null; then
                cp /etc/sysctl.conf /etc/sysctl.conf.bak || { red "Не удалось создать резервную копию sysctl.conf."; return 1; }
                break
            fi
        done
        for pair in "$@"; do
            key="${pair%%=*}"
            esc=$(printf '%s' "$key" | sed 's/\./\\./g')
            sed -i -E "/^[[:space:]]*${esc}[[:space:]]*=/d" /etc/sysctl.conf 2>/dev/null
        done
    fi

    for pair in "$@"; do
        if ! sysctl -w "$pair" >/dev/null 2>&1; then
            failed=1
            failed_keys="$failed_keys ${pair%%=*}"
        fi
    done
    if [[ -n "$failed_keys" ]]; then
        red "sysctl -w не смог применить ключи:$failed_keys"
    fi
    return "$failed"
}

# ============================================================
# НАСТРОЙКА IPv6
# ============================================================

# Фактическая проверка доступности IPv6-стека: ключи sysctl существуют и читаются.
ipv6_stack_available() {
    [[ -r /proc/sys/net/ipv6/conf/all/disable_ipv6 ]]
}

# Добавление модуля ipv6 в автозагрузку (systemd-modules-load), чтобы модуль
# загружался при старте системы до применения sysctl-дроп-инов.
ensure_ipv6_module_autoload() {
    local autoload_conf="/etc/modules-load.d/protection-ipv6.conf"

    if [[ -f "$autoload_conf" ]] && grep -qxE 'ipv6' "$autoload_conf" 2>/dev/null; then
        return 0
    fi
    if mkdir -p /etc/modules-load.d 2>/dev/null && echo "ipv6" > "$autoload_conf" 2>/dev/null; then
        purple "Модуль ipv6 добавлен в автозагрузку: $autoload_conf"
    else
        yellow "Не удалось добавить модуль ipv6 в автозагрузку ($autoload_conf)."
    fi
}

# Удаление ipv6.disable=1 из источника параметров GRUB.
repair_grub_ipv6_disable() {
    local grub_file found=0

    export PATH="$PATH:/usr/sbin:/sbin"

    for grub_file in /etc/default/grub /etc/default/grub.d/*.cfg; do
        [[ -f "$grub_file" ]] || continue
        if grep -Eq '^[[:space:]]*GRUB_CMDLINE_(LINUX|LINUX_DEFAULT)=.*ipv6\.disable=1' "$grub_file"; then
            if ! ${USE_SUDO:+$USE_SUDO }cp -p "$grub_file" "$grub_file.protection.bak"; then
                red "Не удалось создать резервную копию $grub_file."
                return 1
            fi
            if ! ${USE_SUDO:+$USE_SUDO }sed -i -E '/^[[:space:]]*GRUB_CMDLINE_(LINUX|LINUX_DEFAULT)=/ s/ipv6\.disable=1[[:space:]]*//g' "$grub_file"; then
                red "Не удалось изменить $grub_file."
                return 1
            fi
            purple "Параметр ipv6.disable=1 удалён из $grub_file."
            found=1
        fi
    done

    if (( ! found )); then
        yellow "Параметр ipv6.disable=1 не найден в /etc/default/grub и /etc/default/grub.d/*.cfg."
        yellow "Проверьте источник параметров загрузки вручную."
        return 1
    fi

    if ! command -v update-grub &>/dev/null; then
        red "Команда update-grub не найдена. Конфигурация GRUB не обновлена."
        return 1
    fi
    if ! ${USE_SUDO:+$USE_SUDO }update-grub; then
        red "Не удалось обновить конфигурацию GRUB."
        return 1
    fi
    purple "Конфигурация GRUB успешно обновлена."

    yellow "Перезагрузите сервер вручную после проверки IPv4 и SSH, чтобы изменения вступили в силу."
    return 1
}

# Проверка и загрузка модуля ядра ipv6.
# Возвращает 0, если IPv6-стек доступен (sysctl-ключи существуют), иначе 1.
ensure_ipv6_module() {
    # IPv6-стек уже активен — sysctl-ключи существуют, включение/отключение будет работать
    if ipv6_stack_available; then
        return 0
    fi

    # Ядро загружено с ipv6.disable=1 — модуль не поможет, нужны правки параметров загрузки
    if grep -q 'ipv6.disable=1' /proc/cmdline 2>/dev/null; then
        red "Ядро загружено с параметром ipv6.disable=1 (/proc/cmdline) — IPv6 отключен на уровне ядра."
        if [[ "$(prompt_yes_no "Удалить ipv6.disable=1 из параметров GRUB?" "yes")" == "yes" ]]; then
            repair_grub_ipv6_disable
            return 1
        else
            yellow "Удалите ipv6.disable=1 из параметров загрузки (GRUB) и перезагрузите сервер."
            return 1
        fi
    fi

    # modprobe может отсутствовать в PATH при нестандартном окружении — добавляем стандартные пути
    export PATH="$PATH:/usr/sbin:/sbin"

    # modprobe отсутствует — устанавливаем пакет kmod
    if ! command -v modprobe &>/dev/null; then
        if ! check_internet; then
            red "Нет подключения к интернету."
            if [[ "$(prompt_yes_no "Продолжить без подключения?" "no")" == "no" ]]; then
                return 1
            fi
        fi
        green "Устанавливаем kmod (modprobe)..."
        if ${USE_SUDO:+$USE_SUDO }apt update -y && ${USE_SUDO:+$USE_SUDO }apt install -yq kmod; then
            if command -v modprobe &>/dev/null; then
                purple "kmod успешно установлен."
            else
                red "kmod установлен, но modprobe недоступен в PATH."
                return 1
            fi
        else
            red "Ошибка при установке kmod (apt update/install завершился с ошибкой)."
            return 1
        fi
    fi

    # Пытаемся загрузить модуль ipv6 (явный modprobe работает даже при blacklist)
    green "Модуль IPv6 не загружен. Загружаем..."
    local modprobe_err
    modprobe_err=$(${USE_SUDO:+$USE_SUDO }modprobe ipv6 2>&1)
    if ipv6_stack_available; then
        purple "Модуль IPv6 успешно загружен."
        ensure_ipv6_module_autoload
        return 0
    fi

    # Не удалось — ищем блокировки в конфигурации modprobe (blacklist / alias off /
    # options disable=1 / install-заглушка), включая /usr/lib/modprobe.d и /lib/modprobe.d
    local blocked_files bf
    blocked_files=$(grep -Eils '^[[:space:]]*(blacklist[[:space:]]+ipv6([[:space:]]|$)|alias[[:space:]]+net-pf-10[[:space:]]+off([[:space:]]|$)|options[[:space:]]+ipv6[[:space:]]+disable=1|install[[:space:]]+ipv6[[:space:]]+/bin/(true|false))' /etc/modprobe.d/*.conf /usr/lib/modprobe.d/*.conf /lib/modprobe.d/*.conf 2>/dev/null | while IFS= read -r f; do readlink -f "$f" 2>/dev/null; done | sort -u)

    if [[ -n "$blocked_files" ]]; then
        yellow "Модуль IPv6 заблокирован в конфигурации modprobe:"
        echo "$blocked_files"
        if [[ "$(prompt_yes_no "Закомментировать блокирующие записи (будут созданы резервные копии) и повторить загрузку?" "no")" == "yes" ]]; then
            while IFS= read -r bf; do
                [[ -n "$bf" ]] || continue
                cp "$bf" "$bf.bak" 2>/dev/null
                sed -i -E 's@^[[:space:]]*(blacklist[[:space:]]+ipv6([[:space:]]|$)|alias[[:space:]]+net-pf-10[[:space:]]+off([[:space:]]|$)|options[[:space:]]+ipv6[[:space:]]+disable=1|install[[:space:]]+ipv6[[:space:]]+/bin/(true|false))@## protection: &@' "$bf" 2>/dev/null
            done <<< "$blocked_files"
            ${USE_SUDO:+$USE_SUDO }modprobe ipv6 2>/dev/null
            if ipv6_stack_available; then
                purple "Модуль IPv6 успешно загружен."
                ensure_ipv6_module_autoload
                return 0
            fi
        fi
    fi

    red "Не удалось загрузить модуль IPv6: ${modprobe_err:-modprobe не дал вывода}."
    red "Проверьте вручную: modprobe ipv6; lsmod | grep ipv6; конфигурацию /etc/modprobe.d; наличие модуля в /lib/modules/$(uname -r)."
    return 1
}

# Прямая запись значения disable_ipv6 в каждый существующий интерфейс через /proc.
# Нужно, потому что на части ядер запись в conf.all/default не затрагивает уже
# поднятые интерфейсы. Прямая запись работает и для имён с точкой (eth0.100).
ipv6_set_all_interfaces() {
    local value=$1 iface_dir iface actual failed=0 found=0
    for iface_dir in /proc/sys/net/ipv6/conf/*; do
        [[ -f "$iface_dir/disable_ipv6" ]] || continue
        found=1
        iface="${iface_dir##*/}"
        if printf '%s\n' "$value" > "$iface_dir/disable_ipv6" 2>/dev/null; then
            actual=$(cat "$iface_dir/disable_ipv6" 2>/dev/null)
            if [[ "$actual" == "$value" ]]; then
                green "  $iface: disable_ipv6=$value"
            else
                yellow "  $iface: ожидалось disable_ipv6=$value, фактически $actual"
                failed=1
            fi
        else
            yellow "  $iface: не удалось записать disable_ipv6=$value"
            failed=1
        fi
    done
    if (( ! found )); then
        yellow "  Не найдено ни одного IPv6-интерфейса для изменения."
        return 1
    fi
    return "$failed"
}

# Проверка фактического состояния всех IPv6-интерфейсов.
# Проверка только all/default/lo недостаточна: на некоторых VDS уже поднятые
# интерфейсы не наследуют значение all и могут сохранить IPv6 включённым.
ipv6_interfaces_have_value() {
    local expected=$1 iface_dir actual failed=0 found=0
    for iface_dir in /proc/sys/net/ipv6/conf/*; do
        [[ -f "$iface_dir/disable_ipv6" ]] || continue
        found=1
        actual=$(cat "$iface_dir/disable_ipv6" 2>/dev/null)
        [[ "$actual" == "$expected" ]] || failed=1
    done
    (( found && ! failed ))
}

# Проверка статуса отключения IPv6.
# Диагностика при неудачном применении настроек IPv6
ipv6_diagnostics() {
    yellow "Диагностика:"
    echo "  Ядро: $(uname -a 2>/dev/null)"
    echo "  Параметры загрузки: $(cat /proc/cmdline 2>/dev/null)"
    if command -v systemd-detect-virt &>/dev/null; then
        echo "  Виртуализация: $(systemd-detect-virt 2>/dev/null || echo неизвестно)"
    fi
    if command -v lsmod &>/dev/null; then
        lsmod 2>/dev/null | grep -E '^ipv6' || yellow "  модуль ipv6 не отображается в lsmod"
    fi
    echo "  Текущие значения sysctl:"
    sysctl net.ipv6.conf.all.disable_ipv6 net.ipv6.conf.default.disable_ipv6 net.ipv6.conf.lo.disable_ipv6 2>&1 | sed 's/^/    /'
    if [[ -f /etc/sysctl.d/99-protection.conf ]]; then
        echo "  Содержимое /etc/sysctl.d/99-protection.conf:"
        sed 's/^/    /' /etc/sysctl.d/99-protection.conf
    fi
    echo "  Значения disable_ipv6 по интерфейсам:"
    for iface_dir in /proc/sys/net/ipv6/conf/*; do
        [[ -f "$iface_dir/disable_ipv6" ]] || continue
        printf '    %s: ' "${iface_dir##*/}"
        cat "$iface_dir/disable_ipv6" 2>/dev/null || echo "недоступно"
    done
    if command -v ip &>/dev/null; then
        echo "  IPv6-адреса:"
        ip -6 addr 2>&1 | sed 's/^/    /'
        echo "  IPv6-маршруты:"
        ip -6 route 2>&1 | sed 's/^/    /'
    fi
}

show_server_ip() {
    green "IP-адреса сервера для доступа:"
    echo " "
    
    if command -v ip &>/dev/null; then
        yellow "IPv4:"
        # Показываем глобальные IPv4 физических интерфейсов, включая enx/bond и другие имена.
        # Виртуальные интерфейсы исключаем по имени, а не по диапазону IP:
        # приватный адрес может быть реальным адресом самого сервера.
        ip -4 -o addr show scope global 2>/dev/null |
            awk '$2 !~ /^(docker[0-9]*|br-|virbr|veth|wg[0-9]*|tun[0-9]*|tap[0-9]*|lo$|cni|flannel)/ {sub(/@.*/, "", $2); print $4}' |
            cut -d'/' -f1 | while read -r ip; do
            echo "  $ip"
        done
        
        echo " "
        yellow "IPv6:"
        if ipv6_stack_available && ! ipv6_interfaces_have_value 1; then
            # Показываем только IPv6 физических сетевых интерфейсов
            # Исключаем link-local (fe80::), ULA (fc00::, fd00::), multicast (ff00::) - все адреса начинающиеся на f
            ip -6 addr show 2>/dev/null | awk '/^[0-9]+: (eth|ens|enp|eno)/ {iface=1} /^[0-9]+: / && !/^[0-9]+: (eth|ens|enp|eno)/ {iface=0} iface && /inet6/ && !/scope link/ {print $2}' | cut -d'/' -f1 | grep -vE '^f[0-9a-f]' | while read -r ip; do
                echo "  $ip"
            done
        else
            echo "  IPv6 отключен или недоступен"
        fi
    elif command -v ifconfig &>/dev/null; then
        yellow "IPv4:"
        # Запасной вариант для систем без ip; поддерживаем физические, bond и enx-интерфейсы.
        for iface in $(ifconfig -s 2>/dev/null | awk 'NR>1 && $1 !~ /^(lo|docker[0-9]*|br-|virbr|veth|wg[0-9]*|tun[0-9]*|tap[0-9]*|cni|flannel)/ {print $1}'); do
            ifconfig "$iface" 2>/dev/null | grep -oP '(?<=inet\s)\d+(\.\d+){3}' | while read -r ip; do
                echo "  $ip"
            done
        done
        
        echo " "
        yellow "IPv6:"
        if ipv6_stack_available && ! ipv6_interfaces_have_value 1; then
            # Показываем только IPv6 физических сетевых интерфейсов
            # Исключаем все адреса начинающиеся на f (fe80, fc00, fd00, ff00 и т.д.)
            for iface in $(ifconfig -s 2>/dev/null | awk 'NR>1 && $1 ~ /^(eth|ens|enp|eno)/ {print $1}'); do
                ifconfig "$iface" 2>/dev/null | grep 'inet6' | grep -v 'Scope:Link' | grep -oP '(?<=inet6\s)[0-9a-f:]+' | grep -vE '^f[0-9a-f]' | while read -r ip; do
                    echo "  $ip"
                done
            done
        else
            echo "  IPv6 отключен или недоступен"
        fi
    else
        red "Команды ip и ifconfig недоступны."
        return 1
    fi
    
    echo " "
}

# Функция для отключения/включения IPv6
disable_ipv6() {
    # Без модуля ipv6 sysctl-ключи недоступны — включение/отключение IPv6 не работает
    if ! ensure_ipv6_module; then
        return 1
    fi

    # Показываем IP сервера
    show_server_ip
    
    # Проверяем текущий статус IPv6
    

    # Если IPv6 уже отключен
    if ipv6_interfaces_have_value 1; then
        green "IPv6 уже отключен во всех интерфейсах."

        if [[ "$(prompt_yes_no "Хотите включить IPv6?" "no")" == "yes" ]]; then
            # Записываем параметры включения IPv6 в дроп-ин
            if ! apply_sysctl_keys \
                "net.ipv6.conf.all.disable_ipv6=0" \
                "net.ipv6.conf.default.disable_ipv6=0" \
                "net.ipv6.conf.lo.disable_ipv6=0"; then
                red "Ошибка применения sysctl. Проверьте /etc/sysctl.d/99-protection.conf."
            fi

            # Повторное применение через sysctl -p/--system (как при ручной настройке)
            if ! ipv6_interfaces_have_value 0; then
                green "Повторное применение настроек через sysctl -p и sysctl --system..."
                ${USE_SUDO:+$USE_SUDO }sysctl -p /etc/sysctl.d/99-protection.conf >/dev/null 2>&1
                ${USE_SUDO:+$USE_SUDO }sysctl --system >/dev/null 2>&1
            fi

            # Прямая запись в каждый существующий интерфейс
            if ! ipv6_interfaces_have_value 0; then
                green "Прямая запись disable_ipv6=0 в интерфейсы..."
                ipv6_set_all_interfaces 0
            fi

            if ipv6_interfaces_have_value 0; then
                ensure_ipv6_module_autoload
                purple "IPv6 успешно включен."
            else
                red "Не удалось включить IPv6."
                ipv6_diagnostics
            fi
        fi
        return
    fi

    # Предлагаем отключить IPv6
    if [[ "$(prompt_yes_no "Хотите отключить IPv6?" "no")" == "no" ]]; then
        return
    fi

    # Записываем параметры отключения IPv6 в дроп-ин
    if ! apply_sysctl_keys \
        "net.ipv6.conf.all.disable_ipv6=1" \
        "net.ipv6.conf.default.disable_ipv6=1" \
        "net.ipv6.conf.lo.disable_ipv6=1"; then
        red "Ошибка применения sysctl. Проверьте /etc/sysctl.d/99-protection.conf."
    fi

    # Повторное применение через sysctl -p/--system (как при ручной настройке)
    if ! ipv6_interfaces_have_value 1; then
        green "Повторное применение настроек через sysctl -p и sysctl --system..."
        ${USE_SUDO:+$USE_SUDO }sysctl -p /etc/sysctl.d/99-protection.conf >/dev/null 2>&1
        ${USE_SUDO:+$USE_SUDO }sysctl --system >/dev/null 2>&1
    fi

    # Прямая запись в каждый существующий интерфейс (all/default не всегда
    # затрагивают уже поднятые интерфейсы)
    if ! ipv6_interfaces_have_value 1; then
        green "Прямая запись disable_ipv6=1 в интерфейсы..."
        ipv6_set_all_interfaces 1
    fi

    # Проверяем, что IPv6 отключен
    if ipv6_interfaces_have_value 1; then
        ensure_ipv6_module_autoload
        purple "IPv6 успешно отключен во всех интерфейсах."
        green "Рекомендуется перезагрузить систему для полного применения изменений."
    else
        red "Ошибка при отключении IPv6. Проверьте настройки вручную."
        ipv6_diagnostics
    fi
}



# ============================================================
# ДОПОЛНИТЕЛЬНОЕ МЕНЮ ПОЛЬЗОВАТЕЛЕЙ
# ============================================================

# Получение списка несистемных пользователей
get_non_system_users() {
    getent passwd | awk -F: '$3 >= 1000 && $3 < 65534 && $1 != "ubuntu" && $7 !~ /(nologin|false|sync|halt|shutdown)$/ {print $1}'
}

# Является ли пользователь единственным администратором (sudo/admin) среди несистемных пользователей.
is_last_admin_user() {
    local target=$1 u
    id -nG "$target" 2>/dev/null | grep -Eq '(^| )(sudo|admin)( |$)' || return 1
    while IFS= read -r u; do
        [[ -n "$u" && "$u" != "$target" ]] || continue
        if id -nG "$u" 2>/dev/null | grep -Eq '(^| )(sudo|admin)( |$)'; then
            return 1
        fi
    done < <(get_non_system_users)
    return 0
}

# Выбор несистемного пользователя. $1="manual" — добавить ручной ввод имени,
# $2="create" — добавить пункт создания нового пользователя (в группы sudo и docker).
select_non_system_user() {
    local allow_manual=${1:-""} allow_create=${2:-""}
    local users_list=()
    mapfile -t users_list < <(get_non_system_users)
    local user_labels=() user_values=()
    local manual_user="" manual_index=0 create_index=0 extra_index user_num

    SELECTED_USER=""

    if [[ ${#users_list[@]} -eq 0 ]]; then
        if [[ "$allow_create" == "create" ]]; then
            if [[ "$(prompt_yes_no "Нет подходящих пользователей. Создать нового пользователя (sudo и docker)?" "no")" == "yes" ]]; then
                new_user docker
            fi
        else
            red "Нет подходящих пользователей."
        fi
        return 1
    fi

    for i in "${!users_list[@]}"; do
        user_labels+=("$((i+1)). ${users_list[$i]}")
        user_values+=("$((i+1))")
    done

    extra_index=$(( ${#users_list[@]} + 1 ))
    if [[ "$allow_manual" == "manual" ]]; then
        manual_index=$extra_index
        user_labels+=("$extra_index. Ввести имя пользователя вручную")
        user_values+=("$extra_index")
        extra_index=$((extra_index + 1))
    fi
    if [[ "$allow_create" == "create" ]]; then
        create_index=$extra_index
        user_labels+=("$extra_index. Создать нового пользователя")
        user_values+=("$extra_index")
    fi

    while true; do
        select_menu "Список доступных пользователей:" user_labels user_values
        user_num="$MENU_CHOICE"
        if [[ "$user_num" =~ ^[0-9]+$ ]]; then
            if [[ "$user_num" -ge 1 && "$user_num" -le ${#users_list[@]} ]]; then
                SELECTED_USER="${users_list[$((user_num-1))]}"
                return 0
            elif [[ "$allow_manual" == "manual" && "$user_num" -eq "$manual_index" ]]; then
                read -r -p "Введите имя пользователя: " manual_user
                if [[ -z "$manual_user" ]]; then
                    red "Имя пользователя не указано."
                    return 1
                fi
                if ! id "$manual_user" &>/dev/null ||
                    ! getent passwd "$manual_user" | awk -F: '$3 >= 1000 && $3 < 65534 && $7 !~ /(nologin|false|sync|halt|shutdown)$/ {found=1} END {exit !found}'; then
                    red "Пользователь $manual_user не существует."
                    return 1
                fi
                SELECTED_USER="$manual_user"
                return 0
            elif [[ "$allow_create" == "create" && "$user_num" -eq "$create_index" ]]; then
                username=""
                new_user docker
                if [[ -n "$username" ]] && id "$username" &>/dev/null; then
                    SELECTED_USER="$username"
                    return 0
                fi
                return 1
            fi
        fi
        red "Некорректный выбор."
    done
}

# Подменю управления пользователями
users_menu() {
    local users_list=()
    mapfile -t users_list < <(get_non_system_users)
    
    # Если пользователей нет — выполняем стандартное создание
    if [[ ${#users_list[@]} -eq 0 ]]; then
        new_user
        return
    fi
    
    while true; do
        # shellcheck disable=SC2034 # Массивы читаются select_menu по имени через nameref.
        local user_menu_labels=(
            "1. Показать пользователей"
            "2. Поменять пароль пользователя"
            "3. Создать пользователя"
            "4. Показать в каких группах пользователь"
            "5. Добавить пользователя в группу"
            "6. Добавить пользователя в группу для выполнения команд без пароля"
            "7. Исключить пользователя из группы для выполнения команд без пароля"
            "8. Удалить пользователя"
            "0. Назад"
        )
        # shellcheck disable=SC2034 # Массивы читаются select_menu по имени через nameref.
        local user_menu_values=(1 2 3 4 5 6 7 8 0)
        local USER_MENU TARGET_GROUP
        
        select_menu "Подменю управления пользователями" user_menu_labels user_menu_values
        USER_MENU="$MENU_CHOICE"
        
        case $USER_MENU in
            1)
                mapfile -t users_list < <(get_non_system_users)
                if [[ ${#users_list[@]} -eq 0 ]]; then
                    yellow "Пользователей нет."
                else
                    echo "Список пользователей:"
                    for u in "${users_list[@]}"; do
                        echo "- $u"
                    done
                fi
                ;;
            2)
                if select_non_system_user; then
                    change_user_password "$SELECTED_USER"
                fi
                ;;
            3)
                new_user
                ;;
            4)
                if select_non_system_user; then
                    echo "Группы пользователя $SELECTED_USER:"
                    groups "$SELECTED_USER" 2>/dev/null | cut -d: -f2 | xargs
                fi
                ;;
            5)
                if select_non_system_user; then
                    read -r -p "Введите имя группы: " TARGET_GROUP
                    if [[ -z "$TARGET_GROUP" ]]; then
                        red "Имя группы не указано."
                    elif ! getent group "$TARGET_GROUP" &>/dev/null; then
                        red "Группа '$TARGET_GROUP' не существует."
                    else
                        if usermod -aG "$TARGET_GROUP" "$SELECTED_USER"; then
                            purple "Пользователь $SELECTED_USER добавлен в группу $TARGET_GROUP."
                        else
                            red "Ошибка при добавлении пользователя в группу."
                        fi
                    fi
                fi
                ;;
            6)
                if select_non_system_user; then
                    add_user_nopasswd "$SELECTED_USER"
                fi
                ;;
            7)
                if select_non_system_user; then
                    remove_user_nopasswd "$SELECTED_USER"
                fi
                ;;
            8)
                if select_non_system_user; then
                    if is_last_admin_user "$SELECTED_USER"; then
                        red "ВНИМАНИЕ: $SELECTED_USER — единственный пользователь с правами sudo/admin."
                        yellow "После удаления вы можете потерять административный доступ (особенно если вход root по SSH отключен)."
                        if [[ "$(prompt_yes_no "Всё равно продолжить удаление?" "no")" != "yes" ]]; then
                            continue
                        fi
                    fi
                    if [[ "$(prompt_yes_no "Удалить пользователя $SELECTED_USER и его домашний каталог?" "no")" == "yes" ]]; then
                        local sudoers_file="/etc/sudoers.d/$SELECTED_USER"
                        local sudoers_backup=""
                        if [[ -f "$sudoers_file" ]]; then
                            sudoers_backup=$(mktemp "/etc/sudoers.d/.${SELECTED_USER}.delete.XXXXXX") || {
                                red "Не удалось создать резервную копию sudoers-файла."
                                continue
                            }
                            cp -p -- "$sudoers_file" "$sudoers_backup" || {
                                rm -f -- "$sudoers_backup"
                                red "Не удалось создать резервную копию sudoers-файла."
                                continue
                            }
                            rm -f -- "$sudoers_file"
                        fi
                        if visudo -c >/dev/null 2>&1 && userdel -r "$SELECTED_USER" 2>/dev/null; then
                            [[ -n "$sudoers_backup" ]] && rm -f -- "$sudoers_backup"
                            purple "Пользователь $SELECTED_USER удален."
                        else
                            if [[ -n "$sudoers_backup" ]]; then
                                cp -p -- "$sudoers_backup" "$sudoers_file"
                                rm -f -- "$sudoers_backup"
                            fi
                            red "Ошибка при удалении пользователя."
                        fi
                    fi
                fi
                ;;

            0)
                break
                ;;
            *)
                yellow "Введите число от 0 до 8 и нажмите ENTER"
                ;;
        esac
    done
}



# ============================================================
# НАСТРОЙКА SSH-КЛЮЧЕЙ
# ============================================================

# Проверка sshd_config и безопасный рестарт sshd.
# Откат изменяемого drop-in выполняет вызывающая функция по своей свежей копии.
detect_ssh_mode() {
    local socket_active="no" service_active="no"
    for unit in ssh.socket sshd.socket; do
        if systemctl is-active --quiet "$unit" 2>/dev/null; then
            socket_active="yes"
            printf 'socket:%s\n' "$unit"
            return 0
        fi
    done
    for unit in ssh.service sshd.service; do
        if systemctl is-active --quiet "$unit" 2>/dev/null; then
            service_active="yes"
            printf 'service:%s\n' "$unit"
            return 0
        fi
    done
    # Сокет может быть включён, но временно неактивен. Не переключаем его молча на service.
    for unit in ssh.socket sshd.socket; do
        if systemctl is-enabled --quiet "$unit" 2>/dev/null; then
            printf 'enabled-socket:%s\n' "$unit"
            return 0
        fi
    done
    return 1
}

validate_and_restart_sshd() {
    local mode unit
    if ! sshd -t 2>/dev/null; then
        red "Ошибка: конфигурация sshd невалидна (sshd -t)."
        return 1
    fi
    mode="$(detect_ssh_mode 2>/dev/null || true)"
    case "$mode" in
        socket:*)
            unit="${mode#socket:}"
            systemctl daemon-reload && systemctl restart "$unit"
            ;;
        enabled-socket:*)
            unit="${mode#enabled-socket:}"
            red "$unit включён, но не активен. Изменение отменено во избежание переключения режима запуска SSH."
            return 1
            ;;
        service:*)
            unit="${mode#service:}"
            systemctl restart "$unit"
            ;;
        *)
            red "Не удалось определить активный SSH unit (ssh/sshd service/socket)."
            return 1
            ;;
    esac
}

# Убедиться, что sshd_config подключает drop-in каталог в самом начале.
# Не меняет PermitRootLogin и другие пользовательские директивы.
_ensure_sshd_include() {
    local cfg="/etc/ssh/sshd_config" tmp backup
    local include_line='Include /etc/ssh/sshd_config.d/*.conf'
    [[ -f "$cfg" ]] || { red "Не найден $cfg."; return 1; }
    [[ "$(head -n1 "$cfg" 2>/dev/null)" == "$include_line" ]] && return 0
    backup="${cfg}.protection.bak"
    cp -p -- "$cfg" "$backup" || { red "Не удалось создать резервную копию $cfg."; return 1; }
    tmp="$(mktemp "${cfg}.XXXXXX")" || return 1
    {
        printf '%s\n' "$include_line"
        awk '!($1 == "Include" && $2 == "/etc/ssh/sshd_config.d/*.conf") {print}' "$cfg"
    } > "$tmp" && chmod --reference="$cfg" "$tmp" && chown --reference="$cfg" "$tmp" || {
        rm -f -- "$tmp"; red "Не удалось подготовить $cfg."; return 1;
    }
    if ! mv -f -- "$tmp" "$cfg" || ! sshd -t 2>/dev/null; then
        cp -p -- "$backup" "$cfg"
        rm -f -- "$tmp"
        red "Добавление Include нарушило конфигурацию. Исходный файл восстановлен."
        return 1
    fi
    yellow "Добавлен Include в начало $cfg. Резервная копия: $backup"
}

# Восстановить именно предыдущее состояние drop-in SSH, не используя старый .bak.
restore_sshd_dropin() {
    local dropin=$1 backup=$2 existed=$3
    if [[ "$existed" == "yes" ]]; then
        cp -p -- "$backup" "$dropin" || { red "Не удалось восстановить $dropin из $backup."; return 1; }
    else
        rm -f -- "$dropin" || { red "Не удалось удалить новый файл $dropin при откате."; return 1; }
    fi
    validate_and_restart_sshd
}

# Проверка наличия другого рабочего способа входа по SSH с правами администратора.
# Пароль учитывается при разрешенной PasswordAuthentication или keyboard-interactive/PAM.
has_alternative_ssh_access() {
    local user uid shell home password_auth kbdinteractive_auth pubkey_auth status
    password_auth=$(sshd -T 2>/dev/null | awk '/^passwordauthentication/ {print $2; exit}')
    kbdinteractive_auth=$(sshd -T 2>/dev/null | awk '/^kbdinteractiveauthentication/ {print $2; exit}')
    pubkey_auth=$(sshd -T 2>/dev/null | awk '/^pubkeyauthentication/ {print $2; exit}')

    while IFS=: read -r user _ uid _ _ home shell; do
        [[ "$uid" =~ ^[0-9]+$ && "$uid" -ge 1000 && "$uid" -lt 65534 ]] || continue
        [[ "$shell" != */nologin && "$shell" != */false && -x "$shell" ]] || continue
        id -nG "$user" 2>/dev/null | grep -Eq '(^| )(sudo|admin)( |$)' || continue

        if [[ "$pubkey_auth" != "no" && -s "$home/.ssh/authorized_keys" ]]; then
            return 0
        fi
        if [[ "$password_auth" == "yes" || "$kbdinteractive_auth" == "yes" ]]; then
            status=$(passwd -S "$user" 2>/dev/null | awk '{print $2}')
            [[ "$status" == "P" ]] && return 0
        fi
    done < <(getent passwd)

    return 1
}

_prepare_ssh_dir() {
    local username="$1" user_home="$2"
    if [[ ! -d "$user_home/.ssh" ]]; then
        if ! ${USE_SUDO:+$USE_SUDO }mkdir -p "$user_home/.ssh" ||
            ! ${USE_SUDO:+$USE_SUDO }chown "$username:$username" "$user_home/.ssh" ||
            ! ${USE_SUDO:+$USE_SUDO }chmod 700 "$user_home/.ssh"; then
            red "Не удалось подготовить каталог .ssh для пользователя $username."
            return 1
        fi
    elif ! ${USE_SUDO:+$USE_SUDO }chown "$username:$username" "$user_home/.ssh" ||
        ! ${USE_SUDO:+$USE_SUDO }chmod 700 "$user_home/.ssh"; then
        red "Не удалось проверить права каталога .ssh для пользователя $username."
        return 1
    fi
}

_add_ssh_key_flow() {
    local username="$1" user_home="$2" mode="$3"

    if ! _prepare_ssh_dir "$username" "$user_home"; then
        return 1
    fi

    if ! command -v nano &>/dev/null; then
        red "nano не установлен. Установите его: apt install nano"
        return 1
    fi

    red "Прежде чем продолжить, выполните следующие действия на своём компьютере:"
    if [[ "$mode" == "new" ]]; then
        yellow "1. Откройте PowerShell."
        yellow "2. Перейдите в папку .ssh: cd ~\\.ssh  (если папки нет — создайте: mkdir ~\\.ssh)"
        yellow "3. Сгенерируйте ключ:"
        yellow "   ssh-keygen -t ed25519 -C \"Комментарий\" -f Имя_файла -N Пароль"
        yellow "4. Скопируйте содержимое публичного ключа:"
        yellow "   cat ~\\.ssh\\Имя_файла.pub"
        yellow "5. Вставьте скопированное в редактор nano, который сейчас откроется."
        yellow "   Сохраните и закройте редактор: Ctrl+X, Y, Enter."
        echo
        read -r -p "Если выполнили шаги 1–4, нажмите ENTER для открытия редактора: "
    else
        yellow "1. Откройте PowerShell."
        yellow "2. Найдите нужный .pub файл в папке .ssh:"
        yellow "   ls ~\\.ssh\\*.pub"
        yellow "3. Скопируйте содержимое нужного ключа:"
        yellow "   cat ~\\.ssh\\Имя_файла.pub"
        yellow "4. Вставьте скопированное в редактор nano, который сейчас откроется."
        yellow "   Сохраните и закройте редактор: Ctrl+X, Y, Enter."
        echo
        read -r -p "Если скопировали содержимое ключа, нажмите ENTER для открытия редактора: "
    fi

    if ! ${USE_SUDO:+$USE_SUDO }nano "$user_home/.ssh/authorized_keys"; then
        red "Редактор nano завершился с ошибкой."
        return 1
    fi

    if [[ ! -s "$user_home/.ssh/authorized_keys" ]] ||
        ! ${USE_SUDO:+$USE_SUDO }chown -R "$username:$username" "$user_home/.ssh" ||
        ! ${USE_SUDO:+$USE_SUDO }chmod 600 "$user_home/.ssh/authorized_keys"; then
        red "Не удалось проверить или установить права SSH-ключей для пользователя $username."
        return 1
    fi

    if ! validate_and_restart_sshd; then
        return 1
    fi

    green "Настройка SSH-ключей для пользователя $username завершена."
}

toggle_pubkey_auth() {
    local sshd_dropin="/etc/ssh/sshd_config.d/00-protection.conf"
    local backup="" existed="no"
    local current_val
    current_val=$(sshd -T 2>/dev/null | awk '/^pubkeyauthentication/ {print $2; exit}')
    [[ -z "$current_val" ]] && current_val="yes"

    if [[ "$current_val" == "yes" ]]; then
        local password_auth kbdinteractive_auth
        password_auth=$(sshd -T 2>/dev/null | awk '/^passwordauthentication/ {print $2; exit}')
        kbdinteractive_auth=$(sshd -T 2>/dev/null | awk '/^kbdinteractiveauthentication/ {print $2; exit}')
        if [[ "$password_auth" != "yes" && "$kbdinteractive_auth" != "yes" ]]; then
            red "Отключение ключей отменено: парольная SSH-аутентификация не разрешена, вы потеряете SSH-доступ."
            return 1
        fi
        yellow "ВНИМАНИЕ: После отключения аутентификации по ключу вход будет возможен только по паролю."
        yellow "Убедитесь, что вход по паролю разрешён и пароль задан, ПРЕЖДЕ чем отключать ключи."
        yellow "Проверьте вход по паролю в отдельном терминале, не закрывая этот сеанс."
        if [[ "$(prompt_yes_no "Аутентификация по ключу включена. Отключить?" "no")" != "yes" ]]; then
            return
        fi
        local new_val="no"
    else
        if [[ "$(prompt_yes_no "Аутентификация по ключу отключена. Включить?" "yes")" != "yes" ]]; then
            return
        fi
        local new_val="yes"
    fi

    mkdir -p "$(dirname "$sshd_dropin")" || { red "Не удалось создать каталог drop-in SSH."; return 1; }
    _ensure_sshd_include || return 1
    if [[ -f "$sshd_dropin" ]]; then
        existed="yes"
        backup=$(mktemp "$(dirname "$sshd_dropin")/.00-protection.XXXXXX") || { red "Не удалось создать резервную копию SSH drop-in."; return 1; }
        cp -p -- "$sshd_dropin" "$backup" || { rm -f -- "$backup"; red "Не удалось создать резервную копию SSH drop-in."; return 1; }
        if ! sed -i -E "/^[[:space:]]*PubkeyAuthentication[[:space:]]/d; 1iPubkeyAuthentication $new_val" "$sshd_dropin"; then
            restore_sshd_dropin "$sshd_dropin" "$backup" "$existed" || red "Требуется ручная проверка конфигурации SSH после неудачного отката."
            rm -f -- "$backup"
            red "Не удалось изменить PubkeyAuthentication."
            return 1
        fi
    elif ! printf 'PubkeyAuthentication %s\n' "$new_val" > "$sshd_dropin"; then
        rm -f -- "$sshd_dropin"
        red "Не удалось изменить PubkeyAuthentication."
        return 1
    fi

    if ! validate_and_restart_sshd; then
        restore_sshd_dropin "$sshd_dropin" "$backup" "$existed" || red "Требуется ручная проверка конфигурации SSH после неудачного отката."
        [[ -n "$backup" ]] && rm -f -- "$backup"
        return 1
    fi

    [[ -n "$backup" ]] && rm -f -- "$backup"

    if [[ "$new_val" == "yes" ]]; then
        purple "Аутентификация по ключу включена."
    else
        purple "Аутентификация по ключу отключена."
    fi
}

setup_ssh_keys() {
    local ssh_labels=() ssh_values=()
    local pubkey_status
    pubkey_status=$(sshd -T 2>/dev/null | awk '/^pubkeyauthentication/ {print $2; exit}')
    [[ -z "$pubkey_status" ]] && pubkey_status="yes"

    if [[ "$pubkey_status" == "yes" ]]; then
        local pubkey_label="5. Отключить аутентификацию по ключу"
    else
        local pubkey_label="5. Включить аутентификацию по ключу"
    fi

    ssh_labels=(
        "1. Добавить новый ключ пользователю"
        "2. Использовать существующий ключ для пользователя"
        "3. Добавить новый ключ для root"
        "4. Использовать существующий ключ для root"
        "$pubkey_label"
        "0. Назад"
    )
    ssh_values=(1 2 3 4 5 0)

    select_menu "Настройка SSH-ключей" ssh_labels ssh_values
    local choice="$MENU_CHOICE"

    if [[ "$choice" == "0" ]]; then
        return
    fi

    if [[ "$choice" == "5" ]]; then
        toggle_pubkey_auth
        return
    fi

    local username user_home mode

    if [[ "$choice" == "3" || "$choice" == "4" ]]; then
        username="root"
    else
        if ! select_non_system_user manual; then
            return
        fi
        username="$SELECTED_USER"
    fi

    user_home="$(getent passwd "$username" | cut -d: -f6)"
    if [[ -z "$user_home" ]]; then
        red "Не удалось определить домашний каталог пользователя $username."
        return 1
    fi

    if [[ "$choice" == "1" || "$choice" == "3" ]]; then
        mode="new"
    else
        mode="existing"
    fi

    _add_ssh_key_flow "$username" "$user_home" "$mode"
}

# ============================================================
# СОЗДАНИЕ ПОЛЬЗОВАТЕЛЯ
# ============================================================

# Функция для создания нового пользователя
create_user() {
    local username=$1
    local password=$2
    local nopass=$3
    local groups=$4
    
    green "Пользователь: $username"
    
    # Создаем пользователя с указанными группами
    if ! useradd -m "$username" ${groups:+-G "$groups"} -s /bin/bash; then
        red "Ошибка при создании пользователя $username."
        return 1
    fi
    
    # Устанавливаем пароль
    if ! printf '%s\n' "$username:$password" | chpasswd; then
        red "Ошибка при установке пароля для пользователя $username."
        userdel -r "$username"
        return 1
    fi
    
    # Добавляем в sudoers без пароля, если требуется и sudo установлен
    if [[ "$nopass" == "yes" && -n "$USE_SUDO" ]]; then
        if ! add_user_nopasswd "$username"; then
            yellow "Пользователь создан, но настройку NOPASSWD не удалось применить."
        fi
    fi
    
    yellow "Проверяем какие права имеет пользователь $username"
    if [[ -n "$USE_SUDO" ]]; then
        sudo -l -U "$username" 2>/dev/null
        green "Если вы видите такую надпись (ALL : ALL) ALL то все нормально"
    fi
    
    purple "Пользователь $username создан."
}

# ============================================================
# БЛОКИРОВКА PING
# ============================================================

# Функция для отключения/включения ICMP ping
disable_ping() {
    local PING_STATUS
    # Фактическое значение ядра (учитывает и sysctl.conf, и дроп-ины)
    PING_STATUS=$(sysctl -n net.ipv4.icmp_echo_ignore_all 2>/dev/null)

    if [[ "$PING_STATUS" == "1" ]]; then
        if [[ "$(prompt_yes_no "Доступ к команде ping отключен. Хотите включить?" "no")" == "yes" ]]; then
            if apply_sysctl_keys "net.ipv4.icmp_echo_ignore_all=0"; then
                purple "Доступ к команде ping включен."
            else
                red "Ошибка применения sysctl. Проверьте /etc/sysctl.d/99-protection.conf."
            fi
        fi
    else
        if [[ "$(prompt_yes_no "Хотите отключить доступ к команде ping?" "no")" == "yes" ]]; then
            if apply_sysctl_keys "net.ipv4.icmp_echo_ignore_all=1"; then
                purple "Доступ к команде ping отключен."
            else
                red "Ошибка применения sysctl. Проверьте /etc/sysctl.d/99-protection.conf."
            fi
        fi
    fi
}

# ============================================================
# НАСТРОЙКА SSH
# ============================================================

# Установка значения PermitRootLogin (с бекапом и рестартом sshd)
set_permit_root_login() {
    local value=$1
    local sshd_dropin="/etc/ssh/sshd_config.d/00-protection.conf"
    local backup="" existed="no"
    mkdir -p "$(dirname "$sshd_dropin")" || { red "Не удалось создать каталог drop-in SSH."; return 1; }
    _ensure_sshd_include || return 1
    if [[ -f "$sshd_dropin" ]]; then
        existed="yes"
        backup=$(mktemp "$(dirname "$sshd_dropin")/.00-protection.XXXXXX") || { red "Не удалось создать резервную копию SSH drop-in."; return 1; }
        cp -p -- "$sshd_dropin" "$backup" || { rm -f -- "$backup"; red "Не удалось создать резервную копию SSH drop-in."; return 1; }
    fi
    
    # Меняем только PermitRootLogin, остальные директивы (Port, PubkeyAuthentication) сохраняются
    if ! sshd_dropin_set "$sshd_dropin" PermitRootLogin "$value"; then
        restore_sshd_dropin "$sshd_dropin" "$backup" "$existed" || red "Требуется ручная проверка конфигурации SSH после неудачного отката."
        [[ -n "$backup" ]] && rm -f -- "$backup"
        red "Не удалось изменить PermitRootLogin."
        return 1
    fi
    
    if ! validate_and_restart_sshd; then
        red "Не удалось применить PermitRootLogin $value."
        restore_sshd_dropin "$sshd_dropin" "$backup" "$existed" || red "Требуется ручная проверка конфигурации SSH после неудачного отката."
        [[ -n "$backup" ]] && rm -f -- "$backup"
        return 1
    fi
    if [[ "$(sshd -T 2>/dev/null | awk '/^permitrootlogin/ {print $2; exit}')" != "$value" ]]; then
        red "Эффективное значение PermitRootLogin не совпало с ожидаемым: $value."
        restore_sshd_dropin "$sshd_dropin" "$backup" "$existed" || red "Требуется ручная проверка конфигурации SSH после неудачного отката."
        [[ -n "$backup" ]] && rm -f -- "$backup"
        return 1
    fi
    [[ -n "$backup" ]] && rm -f -- "$backup"
}

# Отключение/включение входа root по SSH
disable_root_ssh() {
    local ROOT_SSH_STATUS
    # Определяем текущее значение PermitRootLogin (учитывает Include sshd_config.d)
    ROOT_SSH_STATUS=$(sshd -T 2>/dev/null | awk '/^permitrootlogin/ {print $2; exit}')
    if [[ -z "$ROOT_SSH_STATUS" ]]; then
        ROOT_SSH_STATUS=$(grep -i '^\s*PermitRootLogin' /etc/ssh/sshd_config 2>/dev/null | tail -n 1 | awk '{print $2}')
    fi
    
    # Если параметра нет — считаем, что включен по умолчанию (prohibit-password/yes)
    if [[ -z "$ROOT_SSH_STATUS" ]]; then
        ROOT_SSH_STATUS="yes"
    fi
    
    if [[ "$ROOT_SSH_STATUS" == "no" ]]; then
        if [[ "$(prompt_yes_no "Вход root по SSH отключен. Хотите включить вход root по SSH?" "no")" == "yes" ]]; then
            if set_permit_root_login yes; then
                purple "Вход root по SSH включен."
            fi
        fi
    elif [[ "$ROOT_SSH_STATUS" == "prohibit-password" ]]; then
        yellow "Вход root по SSH разрешен только по ключам (вход по паролю отключен)."
        if [[ "$(prompt_yes_no "Полностью отключить вход root по SSH?" "no")" == "yes" ]]; then
            if ! has_alternative_ssh_access; then
                red "Отключение root по SSH отменено: не найден другой рабочий SSH-доступ с правами sudo/admin."
                return 1
            fi
            if set_permit_root_login no; then
                purple "Вход root по SSH отключен."
                yellow "Не закрывайте это окно: проверьте вход пользователем с правами sudo в отдельной SSH-сессии."
                yellow "Текущую сессию можно закрыть только после успешной проверки нового входа."
            fi
        elif [[ "$(prompt_yes_no "Полностью включить вход root по SSH (разрешить вход по паролю)?" "no")" == "yes" ]]; then
            if set_permit_root_login yes; then
                purple "Вход root по SSH включен."
            fi
        fi
    else
        if [[ "$(prompt_yes_no "Хотите отключить вход root по SSH?" "no")" == "yes" ]]; then
            if ! has_alternative_ssh_access; then
                red "Отключение root по SSH отменено: не найден другой рабочий SSH-доступ с правами sudo/admin."
                return 1
            fi
            if set_permit_root_login no; then
                purple "Вход root по SSH отключен."
                yellow "Не закрывайте это окно: проверьте вход пользователем с правами sudo в отдельной SSH-сессии."
                yellow "Текущую сессию можно закрыть только после успешной проверки нового входа."
            fi
        fi
    fi
}


# Изменение порта SSH
change_port_ssh() {
    local new_port current_port mode unit sshd_cfg dropin socket_dropin
    local cfg_backup dropin_backup socket_backup existed_dropin="no" existed_socket="no"
    local ufw_added="no" tmp effective_ports listener_ok="no" old_ports
    local ipv6_listen="no" ipv4_before="no"

    current_port="$(get_ssh_port)"
    old_ports="$(get_ssh_ports)"
    ssh_ipv4_listening "$current_port" && ipv4_before="yes"
    if [[ "$(prompt_yes_no "Порты SSH = $(printf '%s\n' "$old_ports" | paste -sd, -). Изменить порт?" "no")" != "yes" ]]; then
        return 0
    fi

    while true; do
        read -r -p 'Введите новый порт SSH (от 1024 до 65535): ' new_port
        if validate_port "$new_port" 1024 65535; then break; fi
        red "Недопустимый порт. Допустимый диапазон: 1024–65535."
    done
    if port_in_use "$new_port"; then
        red "Порт $new_port уже занят. Изменение отменено."
        return 1
    fi

    mode="$(detect_ssh_mode 2>/dev/null)" || {
        red "Не удалось определить способ запуска SSH. Изменение отменено."
        return 1
    }
    case "$mode" in
        socket:*) unit="${mode#socket:}" ;;
        service:*) unit="${mode#service:}" ;;
        enabled-socket:*)
            red "$mode обнаружен, но не активен. Сначала разберитесь с состоянием socket unit."
            return 1
            ;;
        *) red "Неизвестный режим SSH: $mode"; return 1 ;;
    esac

    sshd_cfg="/etc/ssh/sshd_config"
    dropin="/etc/ssh/sshd_config.d/00-protection.conf"
    socket_dropin="/etc/systemd/system/${unit%.socket}.socket.d/zz-protection-port.conf"
    [[ "$unit" == *.socket ]] && socket_dropin="/etc/systemd/system/${unit}.d/zz-protection-port.conf"

    # Fail closed при других активных Port в drop-in файлах: не удаляем чужие настройки.
    if [[ -d /etc/ssh/sshd_config.d ]]; then
        local f
        for f in /etc/ssh/sshd_config.d/*.conf; do
            [[ -f "$f" && "$f" != "$dropin" ]] || continue
            if grep -Eq '^[[:space:]]*Port[[:space:]]+[0-9]+' "$f"; then
                red "Найдена сторонняя директива Port в $f. Сначала устраните конфликт; файл не изменён."
                return 1
            fi
        done
    fi

    cfg_backup="${sshd_cfg}.protection-port.bak"
    dropin_backup="${dropin}.protection-port.bak"
    socket_backup="${socket_dropin}.protection-port.bak"
    cp -p -- "$sshd_cfg" "$cfg_backup" || { red "Не удалось сохранить $sshd_cfg."; return 1; }
    if [[ -e "$dropin" ]]; then
        existed_dropin="yes"
        cp -p -- "$dropin" "$dropin_backup" || { red "Не удалось сохранить $dropin."; return 1; }
    fi
    if [[ "$unit" == *.socket && -e "$socket_dropin" ]]; then
        existed_socket="yes"
        cp -p -- "$socket_dropin" "$socket_backup" || { red "Не удалось сохранить $socket_dropin."; return 1; }
    fi

    # Разрешаем новый порт до переключения, старый порт пока не закрываем.
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q 'Status: active'; then
        if ! ufw_rule_exists "$new_port/tcp"; then ufw_added="yes"; fi
        if ! ufw_allow_port "$new_port" tcp; then
            red "Не удалось открыть $new_port/tcp в UFW."
            return 1
        fi
    fi

    if ! _ensure_sshd_include; then
        [[ "$ufw_added" == yes ]] && echo y | ufw delete allow "$new_port/tcp" >/dev/null 2>&1
        return 1
    fi
    if ! mkdir -p "$(dirname "$dropin")"; then
        cp -p -- "$cfg_backup" "$sshd_cfg"
        [[ "$ufw_added" == yes ]] && echo y | ufw delete allow "$new_port/tcp" >/dev/null 2>&1
        return 1
    fi

    # Port 22 в основном файле удаляем только как активную директиву;
    # закомментированные строки и остальные параметры сохраняются.
    tmp="$(mktemp "${sshd_cfg}.XXXXXX")" || { cp -p -- "$cfg_backup" "$sshd_cfg"; return 1; }
    if ! awk '!($1 == "Port" || $1 == "port") {print}' "$sshd_cfg" > "$tmp" ||
        ! chmod --reference="$sshd_cfg" "$tmp" || ! chown --reference="$sshd_cfg" "$tmp" ||
        ! mv -f -- "$tmp" "$sshd_cfg"; then
        rm -f -- "$tmp"
        cp -p -- "$cfg_backup" "$sshd_cfg"
        [[ "$ufw_added" == yes ]] && echo y | ufw delete allow "$new_port/tcp" >/dev/null 2>&1
        red "Не удалось нормализовать Port в основном конфиге."
        return 1
    fi

    # Меняем только Port, остальные директивы drop-in (PermitRootLogin, PubkeyAuthentication) сохраняются
    if ! sshd_dropin_set "$dropin" Port "$new_port"; then
        cp -p -- "$cfg_backup" "$sshd_cfg"
        if [[ "$existed_dropin" == yes ]]; then cp -p -- "$dropin_backup" "$dropin"; else rm -f -- "$dropin"; fi
        [[ "$ufw_added" == yes ]] && echo y | ufw delete allow "$new_port/tcp" >/dev/null 2>&1
        red "Не удалось записать $dropin. Выполнен откат файлов."
        return 1
    fi

    if [[ "$unit" == *.socket ]]; then
        if ! sshd -t 2>/dev/null; then
            red "Конфигурация sshd не прошла проверку. Изменение отменяется."
            goto_ssh_port_rollback=1
        fi
        if [[ "${goto_ssh_port_rollback:-0}" != 1 ]]; then
            if ! mkdir -p "$(dirname "$socket_dropin")"; then
                cp -p -- "$cfg_backup" "$sshd_cfg"
                if [[ "$existed_dropin" == yes ]]; then cp -p -- "$dropin_backup" "$dropin"; else rm -f -- "$dropin"; fi
                [[ "$ufw_added" == yes ]] && echo y | ufw delete allow "$new_port/tcp" >/dev/null 2>&1
                return 1
            fi
            # Пустой ListenStream сбрасывает все ListenStream из unit и предыдущих drop-in.
            # IPv4-адрес (0.0.0.0) пишется ВСЕГДА; [::] — только если IPv6-стек доступен,
            # иначе socket unit может не запуститься и SSH пропадёт целиком.
            ipv6_listen_supported && ipv6_listen="yes"
            if ! write_ssh_socket_dropin "$socket_dropin" "$new_port" ||
                ! grep -Fqx "ListenStream=0.0.0.0:${new_port}" "$socket_dropin" ||
                { [[ "$ipv6_listen" == yes ]] && ! grep -Fqx "ListenStream=[::]:${new_port}" "$socket_dropin"; } ||
                ! systemctl daemon-reload || ! systemctl restart "$unit"; then
                red "Не удалось применить новый порт через $unit. Выполняется откат."
                goto_ssh_port_rollback=1
            fi
        fi
    else
        if ! sshd -t 2>/dev/null || ! systemctl restart "$unit"; then
            red "Не удалось проверить или перезапустить $unit. Выполняется откат."
            goto_ssh_port_rollback=1
        fi
    fi

    if [[ "${goto_ssh_port_rollback:-0}" != 1 ]]; then
        for _ in {1..20}; do
            effective_ports="$(sshd -T 2>/dev/null | awk '$1=="port" {print $2}' | sort -nu)"
            listener_ok="no"
            if [[ "$unit" == *.socket ]]; then
                # IPv4-слушатель обязателен; наличие IPv6 не требуем (dual-stack показывается как *:PORT).
                if ssh_ipv4_listening "$new_port"; then
                    listener_ok="yes"
                fi
            elif printf '%s\n' "$effective_ports" | grep -Fxq "$new_port" && port_in_use "$new_port"; then
                # В режиме service IPv4 обязателен, если он был до изменения.
                if [[ "$ipv4_before" != yes ]] || ssh_ipv4_listening "$new_port"; then
                    listener_ok="yes"
                fi
            fi
            [[ "$listener_ok" == yes ]] && break
            sleep 0.25
        done
        [[ "$listener_ok" != yes ]] && goto_ssh_port_rollback=1
    fi

    if [[ "${goto_ssh_port_rollback:-0}" == 1 ]]; then
        cp -p -- "$cfg_backup" "$sshd_cfg"
        if [[ "$existed_dropin" == yes ]]; then cp -p -- "$dropin_backup" "$dropin"; else rm -f -- "$dropin"; fi
        if [[ "$unit" == *.socket ]]; then
            if [[ "$existed_socket" == yes ]]; then cp -p -- "$socket_backup" "$socket_dropin"; else rm -f -- "$socket_dropin"; fi
            systemctl daemon-reload >/dev/null 2>&1
            systemctl restart "$unit" >/dev/null 2>&1
        else
            systemctl restart "$unit" >/dev/null 2>&1
        fi
        [[ "$ufw_added" == yes ]] && echo y | ufw delete allow "$new_port/tcp" >/dev/null 2>&1
        unset goto_ssh_port_rollback
        red "Откат выполнен. Старые настройки SSH восстановлены; проверьте доступ из второй сессии."
        return 1
    fi

    rm -f -- "$cfg_backup" "$dropin_backup" "$socket_backup"
    unset goto_ssh_port_rollback
    purple "Порт SSH изменён на $new_port. Старый порт удалён из конфигурации sshd."
    if [[ "$ipv6_listen" != yes && "$unit" == *.socket ]]; then
        yellow "IPv6 недоступен: в socket drop-in записан только IPv4-адрес (0.0.0.0:$new_port)."
    fi
    if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q 'Status: active'; then
        local old_port
        for old_port in $old_ports; do
            [[ "$old_port" != "$new_port" ]] || continue
            yellow "Проверьте правило UFW для старого порта $old_port/tcp."
            if [[ "$(prompt_yes_no "Удалить правило UFW для старого порта $old_port/tcp?" "no")" == "yes" ]]; then
                if echo "y" | ${USE_SUDO:+$USE_SUDO }ufw delete allow "$old_port/tcp" >/dev/null 2>&1; then
                    purple "Правило для старого порта $old_port/tcp удалено из UFW."
                else
                    yellow "Правило для старого порта $old_port/tcp в UFW не найдено или не удалено."
                fi
            fi
        done
    fi
    if [[ -f /etc/fail2ban/jail.local ]] && ! grep -qE "^[[:space:]]*port[[:space:]]*=[[:space:]]*${new_port}([,[:space:]]|$)" /etc/fail2ban/jail.local; then
        yellow "Проверьте порт Fail2ban: /etc/fail2ban/jail.local."
    fi
}

# ============================================================
# НАСТРОЙКА UFW FIREWALL
# ============================================================

# Настройка UFW файрвола
setup_ufw() {
    local CURRENT_SSH_PORT
    # Проверка наличия интернета
    if ! check_internet; then
        red "Нет подключения к интернету."
        if [[ "$(prompt_yes_no "Продолжить без подключения?" "no")" == "no" ]]; then
            return
        fi
    fi

    # Устанавливаем ufw, если не установлен
    if ! dpkg-query -W -f='${Status}' ufw 2>/dev/null | grep -q "install ok installed"; then
        if ! ${USE_SUDO:+$USE_SUDO }apt update -y || ! ${USE_SUDO:+$USE_SUDO }apt install -yq ufw; then
            red "Не удалось установить UFW."
            return 1
        fi
    fi

    if ! command -v ufw >/dev/null 2>&1; then
        red "UFW установлен, но команда ufw недоступна."
        return 1
    fi
    
    local CHECK_UFW
    CHECK_UFW=$(${USE_SUDO:+$USE_SUDO }ufw status 2>/dev/null)
    
    if [[ "$CHECK_UFW" == "Status: inactive" ]]; then
        if [[ "$(prompt_yes_no "Хотите включить и настроить ufw?" "no")" == "no" ]]; then
            red "ufw не включен."
            return
        fi
        
        yellow "Текущие правила UFW будут сохранены; необходимые правила добавятся к ним."

        # Получаем текущий порт SSH
        CURRENT_SSH_PORT=$(get_ssh_port)

        # Разрешаем стандартные порты
            if ! ufw_allow_port 443 tcp; then
                red "Не удалось открыть порт 443/tcp в UFW."
                return 1
            fi
            if validate_port "$CURRENT_SSH_PORT" 1 65535; then
                if ! ufw_allow_port "$CURRENT_SSH_PORT" tcp; then
                    red "Не удалось открыть SSH-порт $CURRENT_SSH_PORT/tcp в UFW."
                    return 1
                fi
            else
                red "SSH порт из конфигурации некорректен: $CURRENT_SSH_PORT"
                return 1
            fi



        # Включаем UFW
        if echo "y" | ${USE_SUDO:+$USE_SUDO }ufw enable >/dev/null 2>&1; then
            purple "ufw настроен и включен."
        else
            red "Ошибка при включении ufw. Проверьте статус вручную: ufw status"
            return 1
        fi
    else
        if [[ "$(prompt_yes_no "UFW включен, но не настроен, хотите выключить?" "no")" == "yes" ]]; then
            if echo "y" | ${USE_SUDO:+$USE_SUDO }ufw disable >/dev/null 2>&1; then
                purple "ufw отключен; существующие правила сохранены."
            else
                red "Не удалось отключить ufw."
                return 1
            fi
        else
            red "ВНИМАНИЕ, ufw не настроен, рекомендуется отключить его."
        fi
    fi
}



# ============================================================
# ДОПОЛНИТЕЛЬНОЕ МЕНЮ UFW
# ============================================================

# Проверка наличия правила UFW
ufw_rule_exists() {
    local rule=$1
    ${USE_SUDO:+$USE_SUDO }ufw status 2>/dev/null | grep -qwF "$rule" && return 0
    return 1
}

# Проверка и добавление портов, которые настраивает скрипт
ensure_ufw_ports() {
    local CURRENT_SSH_PORT
    # Получаем текущий порт SSH
    CURRENT_SSH_PORT=$(get_ssh_port)
    
    # 443/tcp
    if ! ufw_rule_exists "443/tcp"; then
        if ufw_allow_port 443 tcp; then
            purple "Добавлен порт 443/tcp в UFW."
        else
            red "Не удалось добавить порт 443/tcp в UFW."
        fi
    fi
    
    # SSH порт
    if validate_port "$CURRENT_SSH_PORT" 1 65535 && ! ufw_rule_exists "$CURRENT_SSH_PORT/tcp"; then
        if ufw_allow_port "$CURRENT_SSH_PORT" tcp; then
            purple "Добавлен порт $CURRENT_SSH_PORT/tcp в UFW."
        else
            red "Не удалось добавить SSH-порт $CURRENT_SSH_PORT/tcp в UFW."
        fi
    elif ! validate_port "$CURRENT_SSH_PORT" 1 65535; then
        red "SSH порт из конфигурации некорректен: $CURRENT_SSH_PORT"
    fi
    

    

}

# Подменю управления UFW
ufw_menu() {
    local CURRENT_SSH_PORT
    # Если ufw не установлен или не активен — выполняем стандартную установку/настройку
    if ! dpkg-query -W -f='${Status}' ufw 2>/dev/null | grep -q "install ok installed"; then
            setup_ufw
        return
    fi
    
    local UFW_STATUS
    UFW_STATUS=$(${USE_SUDO:+$USE_SUDO }ufw status 2>/dev/null)
    if echo "$UFW_STATUS" | grep -q "Status: inactive"; then
            setup_ufw
        return
    fi
    
    # Проверяем и добавляем нужные порты
    ensure_ufw_ports
    
    while true; do
        # shellcheck disable=SC2034 # Массивы читаются select_menu по имени через nameref.
        local ufw_menu_labels=(
            "1. Показать статус"
            "2. Добавить порты TCP"
            "3. Добавить порты UDP"
            "4. Удалить порт из списка"
            "5. Отключить ufw"
            "6. Включить ufw"
            "0. Назад"
        )
        # shellcheck disable=SC2034 # Массивы читаются select_menu по имени через nameref.
        local ufw_menu_values=(1 2 3 4 5 6 0)
        
        select_menu "Подменю управления Firewall UFW" ufw_menu_labels ufw_menu_values
        local UFW_MENU="$MENU_CHOICE"
        local UFW_TCP_PORTS UFW_UDP_PORTS
        
        case $UFW_MENU in
            1)
                service_short_status ufw
                ${USE_SUDO:+$USE_SUDO }ufw status 2>/dev/null
                ;;
            2)
                while true; do
                    read -r -p "Введите порты для добавления (TCP, через пробел): " UFW_TCP_PORTS
                    if [[ -z "${UFW_TCP_PORTS// /}" ]]; then
                        red "Ни один порт не введён."
                        continue
                    fi
                    local UFW_ADDED_COUNT=0
                    local UFW_ADDED_LIST=""
                    local UFW_TCP_PORT
                    for UFW_TCP_PORT in $UFW_TCP_PORTS; do
                        if validate_port "$UFW_TCP_PORT" 1 65535; then
                            if ufw_allow_port "$UFW_TCP_PORT" tcp; then
                                purple "Порт $UFW_TCP_PORT/tcp добавлен."
                                UFW_ADDED_COUNT=$((UFW_ADDED_COUNT + 1))
                                UFW_ADDED_LIST="$UFW_ADDED_LIST $UFW_TCP_PORT"
                            else
                                red "Не удалось добавить порт $UFW_TCP_PORT/tcp."
                            fi
                        else
                            red "Недопустимый порт: $UFW_TCP_PORT. Пропускаем."
                        fi
                    done
                    purple "Итого добавлено TCP-портов: $UFW_ADDED_COUNT:$UFW_ADDED_LIST"
                    break
                done
                ;;
            3)
                while true; do
                    read -r -p "Введите порты для добавления (UDP, через пробел): " UFW_UDP_PORTS
                    if [[ -z "${UFW_UDP_PORTS// /}" ]]; then
                        red "Ни один порт не введён."
                        continue
                    fi
                    local UFW_ADDED_COUNT=0
                    local UFW_ADDED_LIST=""
                    local UFW_UDP_PORT
                    for UFW_UDP_PORT in $UFW_UDP_PORTS; do
                        if validate_port "$UFW_UDP_PORT" 1 65535; then
                            if ufw_allow_port "$UFW_UDP_PORT" udp; then
                                purple "Порт $UFW_UDP_PORT/udp добавлен."
                                UFW_ADDED_COUNT=$((UFW_ADDED_COUNT + 1))
                                UFW_ADDED_LIST="$UFW_ADDED_LIST $UFW_UDP_PORT"
                            else
                                red "Не удалось добавить порт $UFW_UDP_PORT/udp."
                            fi
                        else
                            red "Недопустимый порт: $UFW_UDP_PORT. Пропускаем."
                        fi
                    done
                    purple "Итого добавлено UDP-портов: $UFW_ADDED_COUNT:$UFW_ADDED_LIST"
                    break
                done
                ;;
            4)
                local UFW_RULES_RAW
                UFW_RULES_RAW=$(${USE_SUDO:+$USE_SUDO }ufw status 2>/dev/null | grep -i " ALLOW " | awk '{print $1}')
                if [[ -z "$UFW_RULES_RAW" ]]; then
                    red "Нет правил для удаления."
                    continue
                fi
                local UFW_DEL_LABELS=()
                local UFW_DEL_VALUES=()
                local UFW_RULE
                for UFW_RULE in $UFW_RULES_RAW; do
                    UFW_DEL_LABELS+=("$UFW_RULE")
                    UFW_DEL_VALUES+=("$UFW_RULE")
                done
                select_menu "Выберите порт для удаления:" UFW_DEL_LABELS UFW_DEL_VALUES
                [[ -z "$MENU_CHOICE" ]] && continue
                local UFW_DEL_PORT="${MENU_CHOICE%%/*}"
                local UFW_DEL_PROTO="${MENU_CHOICE##*/}"
                if echo "y" | ${USE_SUDO:+$USE_SUDO }ufw delete allow "$UFW_DEL_PORT/$UFW_DEL_PROTO" >/dev/null 2>&1; then
                    purple "Правило $UFW_DEL_PORT/$UFW_DEL_PROTO удалено."
                else
                    red "Не удалось удалить правило $UFW_DEL_PORT/$UFW_DEL_PROTO."
                fi
                ;;
            5)
                if [[ "$(prompt_yes_no "Отключить ufw?" "no")" == "yes" ]]; then
                    if echo "y" | ${USE_SUDO:+$USE_SUDO }ufw disable >/dev/null 2>&1; then
                        purple "ufw отключен."
                    else
                        red "Не удалось отключить ufw."
                    fi
                fi
                ;;
            6)
                # Перед включением проверяем, что SSH порт разрешен
                CURRENT_SSH_PORT=$(get_ssh_port)
                if ! validate_port "$CURRENT_SSH_PORT" 1 65535; then
                    red "SSH порт из конфигурации некорректен: $CURRENT_SSH_PORT"
                    continue
                fi
                if ! ufw_rule_exists "$CURRENT_SSH_PORT/tcp"; then
                    if [[ "$(prompt_yes_no "SSH порт $CURRENT_SSH_PORT/tcp не разрешен. Добавить?" "no")" == "yes" ]]; then
                        if ufw_allow_port "$CURRENT_SSH_PORT" tcp; then
                            purple "Добавлен порт $CURRENT_SSH_PORT/tcp."
                        else
                            red "Не удалось добавить SSH-порт $CURRENT_SSH_PORT/tcp."
                            continue
                        fi
                    else
                        red "Включение ufw отменено, чтобы не потерять доступ."
                        break
                    fi
                fi
                if [[ "$(prompt_yes_no "Включить ufw?" "no")" == "yes" ]]; then
                    if echo "y" | ${USE_SUDO:+$USE_SUDO }ufw enable >/dev/null 2>&1; then
                        purple "ufw включен."
                    else
                        red "Ошибка при включении ufw. Проверьте: ufw status"
                    fi
                fi
                ;;
            0)
                break
                ;;
            *)
                yellow "Введите число от 0 до 6 и нажмите ENTER"
                ;;
        esac
    done
}

# ============================================================
# FAIL2BAN
# ============================================================

# Создание /etc/fail2ban/jail.local с настройками по умолчанию
generate_fail2ban_config() {
    local CURRENT_SSH_PORT ssh_backend ssh_logpath=""
    # Получаем текущий SSH порт для конфигурации
    CURRENT_SSH_PORT=$(get_ssh_port)

    # Выбираем источник SSH-логов. journalctl может быть установлен без работающего journald.
    if command -v journalctl >/dev/null 2>&1 &&
        [[ -S /run/systemd/journal/socket ]] &&
        journalctl --quiet --no-pager -n 0 >/dev/null 2>&1; then
        ssh_backend="systemd"
    elif [[ -f /var/log/auth.log ]]; then
        ssh_backend="polling"
        ssh_logpath="logpath = /var/log/auth.log"
    else
        red "Не найден источник журналов SSH: нет работающего journald и /var/log/auth.log."
        yellow "Установите и запустите rsyslog либо включите systemd-journald, затем повторите настройку."
        return 1
    fi

    cat > /etc/fail2ban/jail.local <<EOF
[DEFAULT]
# Время бана по умолчанию (1 час)
bantime = $F2B_BANTIME_DEFAULT
findtime = $F2B_FINDTIME_DEFAULT
maxretry = $F2B_MAXRETRY_DEFAULT

# Разрешённые IP (добавьте свои после 127.0.0.1 через пробел)
ignoreip = 127.0.0.1/8 ::1

# Действие по умолчанию — nftables
banaction = nftables-multiport
banaction_allports = nftables-allports
backend = systemd

[sshd]
enabled = true
port = $CURRENT_SSH_PORT
filter = sshd
$ssh_logpath
backend = $ssh_backend
maxretry = 3
findtime = $F2B_FINDTIME_DEFAULT
bantime = $F2B_BANTIME_DEFAULT

[recidive]
enabled = true
filter = recidive
logpath = /var/log/fail2ban.log
backend  = polling
# Жёсткий бан за рецидив: 2 бана за 2 дня -> блокировка на неделю
bantime = $F2B_RECIDIVE_BANTIME
findtime = $F2B_RECIDIVE_FINDTIME
maxretry = $F2B_RECIDIVE_MAXRETRY
action = nftables-allports[name=recidive]
EOF
}

# Установка и настройка fail2ban
install_fail2ban() {
    local jail_local="/etc/fail2ban/jail.local" jail_backup="" jail_existed="no" CURRENT_SSH_PORT

    # Проверка наличия интернета
    if ! check_internet; then
        red "Нет подключения к интернету."
        if [[ "$(prompt_yes_no "Продолжить без подключения?" "no")" == "no" ]]; then
            return
        fi
    fi

    if ! ${USE_SUDO:+$USE_SUDO }apt update -y; then
        red "Не удалось обновить индекс пакетов."
        return 1
    fi

    # Устанавливаем nftables, если не установлен
    if ! command -v nft &>/dev/null; then
        green "Устанавливаем nftables..."
        if ! ${USE_SUDO:+$USE_SUDO }apt install -yq nftables; then
            red "Не удалось установить nftables."
            return 1
        fi
        if ${USE_SUDO:+$USE_SUDO }systemctl enable nftables 2>/dev/null && ${USE_SUDO:+$USE_SUDO }systemctl start nftables 2>/dev/null; then
            purple "nftables успешно установлен и запущен."
        else
            yellow "nftables установлен, но не удалось включить/запустить службу. Проверьте вручную."
        fi
    else
        green "nftables уже установлен."
    fi
    
    # Устанавливаем fail2ban
    if ! ${USE_SUDO:+$USE_SUDO }apt install -yq fail2ban || ! command -v fail2ban-client >/dev/null 2>&1; then
        red "Не удалось установить fail2ban."
        return 1
    fi
    
    if [[ "$(prompt_yes_no "Хотите настроить fail2ban?" "no")" == "no" ]]; then
        ${USE_SUDO:+$USE_SUDO }systemctl stop fail2ban
        ${USE_SUDO:+$USE_SUDO }systemctl disable fail2ban
        red "fail2ban отключен."
        return
    fi
    
    # Получаем текущий SSH порт для конфигурации
    CURRENT_SSH_PORT=$(get_ssh_port)
    
    # Сохраняем исходное состояние во временную копию для отката этого запуска.
    if [[ -f "$jail_local" ]]; then
        jail_existed="yes"
        jail_backup=$(mktemp "/etc/fail2ban/.jail.local.XXXXXX") || { red "Не удалось создать резервную копию jail.local."; return 1; }
        if ! cp -p -- "$jail_local" "$jail_backup"; then
            rm -f -- "$jail_backup"
            red "Не удалось создать резервную копию jail.local."
            return 1
        fi
    fi

    # Создаем конфигурацию fail2ban
    if ! generate_fail2ban_config; then
        if [[ "$jail_existed" == "yes" ]]; then cp -p -- "$jail_backup" "$jail_local"; else rm -f -- "$jail_local"; fi
        [[ -n "$jail_backup" ]] && rm -f -- "$jail_backup"
        red "Не удалось создать jail.local."
        return 1
    fi

    if ! ${USE_SUDO:+$USE_SUDO }fail2ban-client -t; then
        red "Конфигурация fail2ban не прошла проверку. Восстанавливаем резервную копию."
        if [[ "$jail_existed" == "yes" ]]; then
            cp -p -- "$jail_backup" "$jail_local"
        else
            rm -f -- "$jail_local"
        fi
        [[ -n "$jail_backup" ]] && rm -f -- "$jail_backup"
        return 1
    fi
    
    if ! ${USE_SUDO:+$USE_SUDO }systemctl enable fail2ban ||
        ! ${USE_SUDO:+$USE_SUDO }systemctl start fail2ban; then
        red "Не удалось включить или запустить fail2ban."
        if [[ "$jail_existed" == "yes" ]]; then cp -p -- "$jail_backup" "$jail_local"; else rm -f -- "$jail_local"; fi
        [[ -n "$jail_backup" ]] && rm -f -- "$jail_backup"
        return 1
    fi
    if ! ${USE_SUDO:+$USE_SUDO }systemctl restart fail2ban; then
        red "Ошибка: fail2ban не запустился. Проверьте /etc/fail2ban/jail.local и журнал: journalctl -u fail2ban"
        if [[ "$jail_existed" == "yes" ]]; then cp -p -- "$jail_backup" "$jail_local"; else rm -f -- "$jail_local"; fi
        ${USE_SUDO:+$USE_SUDO }systemctl restart fail2ban >/dev/null 2>&1
        [[ -n "$jail_backup" ]] && rm -f -- "$jail_backup"
        return 1
    fi
    [[ -n "$jail_backup" ]] && rm -f -- "$jail_backup"
    if ! ${USE_SUDO:+$USE_SUDO }fail2ban-client status sshd &>/dev/null; then
        yellow "Внимание: jail sshd не активен — проверьте, что существует /var/log/auth.log (на минимальных Ubuntu 22.04+ он может отсутствовать)."
    fi
    purple "fail2ban установлен и настроен."
}



# ============================================================
# ДОПОЛНИТЕЛЬНОЕ МЕНЮ FAIL2BAN
# ============================================================



# Выбор jail для Fail2ban
select_fail2ban_jail() {
    local fb_all jail_list_line
    # Проверка прав
    if [[ $EUID -ne 0 && -z "$USE_SUDO" ]]; then
        red "Нужны права root для работы с Fail2ban."
        return 1
    fi
    
    fb_all=$(${USE_SUDO:+$USE_SUDO }fail2ban-client status 2>/dev/null)
    if [[ -z "$fb_all" ]]; then
        red "Не удалось получить статус Fail2ban."
        return 1
    fi
    if echo "$fb_all" | grep -qi "Permission denied"; then
        red "Недостаточно прав для доступа к fail2ban-client. Запустите скрипт от root." 
        return 1
    fi
    
    jail_list_line=$(echo "$fb_all" | grep -i "Jail list")
    FB_JAILS=$(echo "$jail_list_line" | awk -F':' '{print $2}' | tr -d ' ' | tr ',' ' ')
    
    if [[ -z "$FB_JAILS" ]]; then
        red "Не удалось получить список jail."
        return 1
    fi
    return 0
}



# Редактирование /etc/fail2ban/jail.local в nano
edit_fail2ban_jail_local() {
    local jail_local="/etc/fail2ban/jail.local"
    local jail_local_bak="${jail_local}.edit.bak"

    if [[ ! -f "$jail_local" ]]; then
        yellow "Файл $jail_local не найден."
        if [[ "$(prompt_yes_no "Создать $jail_local с настройками по умолчанию?" "yes")" == "yes" ]]; then
            if ! generate_fail2ban_config; then
                red "Не удалось создать $jail_local."
                return 1
            fi
            purple "Файл $jail_local создан с настройками по умолчанию."
        else
            return 1
        fi
    fi

    # Устанавливаем nano, если он не установлен
    if ! command -v nano &>/dev/null; then
        if ! check_internet; then
            red "Нет подключения к интернету."
            if [[ "$(prompt_yes_no "Продолжить без подключения?" "no")" == "no" ]]; then
                return 1
            fi
        fi
        green "Устанавливаем nano..."
        if ! ${USE_SUDO:+$USE_SUDO }apt update -y; then
            red "Не удалось обновить индекс пакетов."
            return 1
        fi
        if ! apt install -yq nano || ! command -v nano &>/dev/null; then
            red "Не удалось установить nano."
            return 1
        fi
        purple "nano успешно установлен."
    fi

    # Резервная копия перед редактированием
    if ! cp "$jail_local" "$jail_local_bak"; then
        red "Не удалось создать резервную копию jail.local."
        return 1
    fi

    green "Редактирование $jail_local в nano. Сохранить: Ctrl+O, выход: Ctrl+X."
    ${USE_SUDO:+$USE_SUDO }nano "$jail_local" </dev/tty

    # Проверка конфигурации после редактирования
    if ! ${USE_SUDO:+$USE_SUDO }fail2ban-client -t; then
        red "Конфигурация fail2ban не прошла проверку после редактирования."
        if [[ "$(prompt_yes_no "Восстановить резервную копию jail.local?" "yes")" == "yes" ]]; then
            if cp "$jail_local_bak" "$jail_local"; then
                purple "jail.local восстановлен из резервной копии $jail_local_bak."
            else
                red "Не удалось восстановить jail.local из резервной копии $jail_local_bak."
                return 1
            fi
        else
            yellow "Оставляем отредактированный jail.local. Исправьте ошибки вручную."
            return 1
        fi
    fi

    # Перезапуск fail2ban для применения настроек, если служба активна
    if systemctl is-active --quiet fail2ban 2>/dev/null; then
        if ${USE_SUDO:+$USE_SUDO }systemctl restart fail2ban 2>/dev/null; then
            purple "fail2ban перезапущен с новой конфигурацией."
        else
            red "Не удалось перезапустить fail2ban. Проверьте журнал: journalctl -u fail2ban"
            return 1
        fi
    else
        yellow "fail2ban не активен — изменения применятся при следующем запуске."
    fi
}

# Подменю управления Fail2ban
fail2ban_menu() {
    # Если fail2ban не установлен — выполняем стандартную установку/настройку
    if ! dpkg-query -W -f='${Status}' fail2ban 2>/dev/null | grep -q "install ok installed"; then
        install_fail2ban
        return
    fi
    
    while true; do
        # shellcheck disable=SC2034 # Массивы читаются select_menu по имени через nameref.
        local fb_menu_labels=(
            "1. Показать статус Fail2ban"
            "2. Показать все активные jail"
            "3. Статус jail"
            "4. Показать забаненные IP"
            "5. Разбанить IP"
            "6. Запустить Fail2ban"
            "7. Остановить Fail2ban"
            "8. Перезапустить Fail2ban"
            "9. Просмотр попыток подключения к серверу"
            "10. Редактировать jail.local (nano)"
            "0. Назад"
        )
        # shellcheck disable=SC2034 # Массивы читаются select_menu по имени через nameref.
        local fb_menu_values=(1 2 3 4 5 6 7 8 9 10 0)

        select_menu "Подменю управления Fail2ban" fb_menu_labels fb_menu_values
        local FB_MENU="$MENU_CHOICE"
        
        case $FB_MENU in
            1)
                service_short_status fail2ban
                ${USE_SUDO:+$USE_SUDO }systemctl status fail2ban --no-pager 2>/dev/null
                ;;
            2)
                ${USE_SUDO:+$USE_SUDO }fail2ban-client status 2>/dev/null
                ;;
            3)
                if select_fail2ban_jail; then
                    echo "Список jail:"
                    local j
                    for j in $FB_JAILS; do
                        echo "- $j"
                    done
                    for j in $FB_JAILS; do
                        echo "------- Jail: $j -------"
                        local fb_status
                        fb_status=$(${USE_SUDO:+$USE_SUDO }fail2ban-client status "$j" 2>/dev/null)
                        echo "$fb_status"
                    done
                fi
                ;;
            4)
                if select_fail2ban_jail; then
                    echo "Список jail:"
                    local j
                    for j in $FB_JAILS; do
                        echo "- $j"
                    done
                    for j in $FB_JAILS; do
                        echo "------- Jail: $j -------"
                        local fb_out banned_list
                        fb_out=$(${USE_SUDO:+$USE_SUDO }fail2ban-client status "$j" 2>/dev/null)
                        banned_list=$(echo "$fb_out" | grep -i "Banned IP list" | awk -F':' '{print $2}' | xargs)
                        if [[ -z "$banned_list" ]]; then
                            yellow "Забаненных IP в jail $j нет."
                        else
                            green "Забаненные IP в jail $j: $banned_list"
                        fi
                    done
                fi
                ;;
            5)
                if select_fail2ban_jail; then
                    local banned_ips_map=() banned_ips_labels=() banned_ips_values=()
                    local j
                    for j in $FB_JAILS; do
                        local fb_out banned_list
                        fb_out=$(${USE_SUDO:+$USE_SUDO }fail2ban-client status "$j" 2>/dev/null)
                        banned_list=$(echo "$fb_out" | grep -i "Banned IP list" | awk -F':' '{print $2}' | xargs)
                        local ip
                        for ip in $banned_list; do
                            [[ " ${banned_ips_map[*]} " =~ $ip ]] || banned_ips_map+=("$ip")
                        done
                    done
                    if [[ ${#banned_ips_map[@]} -eq 0 ]]; then
                        yellow "Нет забаненных IP."
                    else
                        for i in "${!banned_ips_map[@]}"; do
                            banned_ips_labels+=("$((i+1)). ${banned_ips_map[$i]}")
                            banned_ips_values+=("$((i+1))")
                        done
                        select_menu "Выберите IP для разбана:" banned_ips_labels banned_ips_values
                        if [[ "$MENU_CHOICE" =~ ^[0-9]+$ ]] && (( MENU_CHOICE >= 1 && MENU_CHOICE <= ${#banned_ips_map[@]} )); then
                            local selected_ip="${banned_ips_map[$((MENU_CHOICE - 1))]}"
                            for j in $FB_JAILS; do
                                ${USE_SUDO:+$USE_SUDO }fail2ban-client set "$j" unbanip "$selected_ip" 2>/dev/null
                            done
                            purple "IP $selected_ip разбанен во всех jail (если был в бане)."
                        fi
                    fi
                fi
                ;;

            6)
                if ${USE_SUDO:+$USE_SUDO }systemctl start fail2ban 2>/dev/null; then
                    purple "fail2ban запущен."
                else
                    red "Не удалось запустить fail2ban."
                fi
                ;;
            7)
                if ${USE_SUDO:+$USE_SUDO }systemctl stop fail2ban 2>/dev/null; then
                    purple "fail2ban остановлен."
                else
                    red "Не удалось остановить fail2ban."
                fi
                ;;
            8)
                if ${USE_SUDO:+$USE_SUDO }systemctl restart fail2ban 2>/dev/null; then
                    purple "fail2ban перезапущен."
                else
                    red "Не удалось перезапустить fail2ban."
                fi
                ;;
            9)
                if [[ -f /var/log/auth.log ]]; then
                    ${USE_SUDO:+$USE_SUDO }grep -E "ssh|sshd|ssh2" /var/log/auth.log | tail -n 200
                elif [[ -f /var/log/secure ]]; then
                    ${USE_SUDO:+$USE_SUDO }grep -E "ssh|sshd|ssh2" /var/log/secure | tail -n 200
                elif command -v journalctl >/dev/null 2>&1 &&
                    [[ -S /run/systemd/journal/socket ]] &&
                    journalctl --quiet --no-pager -n 0 >/dev/null 2>&1; then
                    journalctl --no-pager -n 200 -t sshd 2>/dev/null
                else
                    red "Не найден источник журналов SSH: нет /var/log/auth.log, /var/log/secure или работающего journald."
                fi
                ;;
            10)
                edit_fail2ban_jail_local
                ;;
            0)
                break
                ;;
            *)
                yellow "Введите число от 0 до 10 и нажмите ENTER"
                ;;
        esac
    done
}



# ============================================================
# ДОПОЛНИТЕЛЬНОЕ МЕНЮ DOCKER
# ============================================================

_require_docker() {
    command -v docker &>/dev/null && return 0
    red "Docker не установлен."
    return 1
}

docker_menu() {
    while true; do
        # shellcheck disable=SC2034 # Массивы читаются select_menu по имени через nameref.
        local docker_menu_labels=(
            "1. Установить Docker"
            "2. Обновить Docker"
            "3. Обновить контейнеры (docker compose pull)"
            "4. Остановить все контейнеры"
            "5. Запустить все контейнеры"
            "6. Перезапустить все контейнеры"
            "7. Перезапустить контейнер по имени"
            "8. Показать все контейнеры"
            "9. Показать запущенные контейнеры"
            "10. Показать образы"
            "11. Очистить неиспользуемые образы/тома"
            "12. Очистка старых контейнеров"
            "13. Удалить все контейнеры"
            "14. Полное удаление Docker"
            "0. Назад"
        )
        # shellcheck disable=SC2034 # Массивы читаются select_menu по имени через nameref.
        local docker_menu_values=(1 2 3 4 5 6 7 8 9 10 11 12 13 14 0)
        local docker_version="не установлен"
        local compose_version="не установлен"
        local docker_menu_title
        
        if command -v docker &>/dev/null; then
            docker_version="$(docker --version 2>/dev/null | awk '{print $3}' | tr -d ',')"
            if docker compose version --short >/dev/null 2>&1; then
                compose_version="$(docker compose version --short 2>/dev/null)"
            fi
        fi
        
        if [[ "$compose_version" == "не установлен" ]] && command -v docker-compose &>/dev/null; then
            compose_version="$(docker-compose --version 2>/dev/null | awk '{print $3}' | tr -d ',')"
        fi
        
        docker_menu_title="Подменю Docker | Docker: ${docker_version:-не установлен} | Compose: ${compose_version:-не установлен}"
        
        select_menu "$docker_menu_title" docker_menu_labels docker_menu_values
        local DOCKER_MENU="$MENU_CHOICE"
        
        case $DOCKER_MENU in
            1)
                install_docker
                ;;
            2)
                if _require_docker; then
                    if [[ "$(prompt_yes_no "Хотите обновить Docker?" "no")" == "yes" ]]; then
                        if ${USE_SUDO:+$USE_SUDO }apt-get update && ${USE_SUDO:+$USE_SUDO }apt-get upgrade -y docker-ce docker-ce-cli containerd.io; then
                            purple "Docker успешно обновлен."
                        else
                            red "Ошибка при обновлении Docker."
                        fi
                    fi
                fi
                ;;
            3)
                if _require_docker; then
                    if command -v docker-compose &>/dev/null || docker compose version >/dev/null 2>&1; then
                        if [[ "$(prompt_yes_no "Выполнить docker compose pull?" "no")" == "yes" ]]; then
                            if [[ -f docker-compose.yml || -f docker-compose.yaml || -f compose.yml || -f compose.yaml ]]; then
                                if command -v docker-compose &>/dev/null; then
                                    docker-compose pull
                                else
                                    docker compose pull
                                fi
                            else
                                local COMPOSE_PATH
                                read -r -p "Введите путь к файлу compose (или папке), или оставьте пустым для поиска: " COMPOSE_PATH
                                if [[ -z "$COMPOSE_PATH" ]]; then
                                    echo "Ищем compose-файлы в /opt, /srv, /root, /home (это может занять время)..."
                                    local compose_files=()
                                    mapfile -t compose_files < <(find /opt /srv /root /home -maxdepth 6 -type f \( -name 'docker-compose.yml' -o -name 'docker-compose.yaml' -o -name 'compose.yml' -o -name 'compose.yaml' \) 2>/dev/null)
                                    if [[ ${#compose_files[@]} -eq 0 ]]; then
                                        red "Файлы compose не найдены."
                                    else
                                        local compose_labels=()
                                        local compose_values=()
                                        for i in "${!compose_files[@]}"; do
                                            compose_labels+=("$((i+1)). ${compose_files[$i]}")
                                            compose_values+=("$((i+1))")
                                        done
                                        select_menu "Найденные compose-файлы:" compose_labels compose_values
                                        local COMPOSE_NUM
                                        COMPOSE_NUM="$MENU_CHOICE"
                                        if [[ "$COMPOSE_NUM" =~ ^[0-9]+$ && "$COMPOSE_NUM" -ge 1 && "$COMPOSE_NUM" -le ${#compose_files[@]} ]]; then
                                            COMPOSE_PATH="${compose_files[$((COMPOSE_NUM-1))]}"
                                        else
                                            red "Некорректный выбор."
                                        fi
                                    fi
                                fi
                                if [[ -n "$COMPOSE_PATH" ]]; then
                                    if [[ -d "$COMPOSE_PATH" ]]; then
                                        if command -v docker-compose &>/dev/null; then
                                            (cd "$COMPOSE_PATH" && docker-compose pull)
                                        else
                                            (cd "$COMPOSE_PATH" && docker compose pull)
                                        fi
                                    elif [[ -f "$COMPOSE_PATH" ]]; then
                                        if command -v docker-compose &>/dev/null; then
                                            docker-compose -f "$COMPOSE_PATH" pull
                                        else
                                            docker compose -f "$COMPOSE_PATH" pull
                                        fi
                                    else
                                        red "Файл или папка не найдены."
                                    fi
                                fi
                            fi
                        fi
                    else
                        red "docker compose не найден."
                    fi
                else
                    red "Docker не установлен."
                fi
                ;;
            4)
                if _require_docker; then
                    if [[ "$(prompt_yes_no "Остановить все контейнеры?" "no")" == "yes" ]]; then
                        local running_containers=()
                        mapfile -t running_containers < <(docker ps -q)
                        if [[ ${#running_containers[@]} -eq 0 ]]; then
                            yellow "Запущенные контейнеры не найдены."
                        elif docker stop "${running_containers[@]}" 2>/dev/null; then
                            purple "Все контейнеры остановлены."
                        else
                            red "Не удалось остановить все контейнеры."
                        fi
                    fi
                fi
                ;;
            5)
                if _require_docker; then
                    if [[ "$(prompt_yes_no "Запустить все контейнеры?" "no")" == "yes" ]]; then
                        local all_containers=()
                        mapfile -t all_containers < <(docker ps -aq)
                        if [[ ${#all_containers[@]} -eq 0 ]]; then
                            yellow "Контейнеры не найдены."
                        elif docker start "${all_containers[@]}" 2>/dev/null; then
                            purple "Все контейнеры запущены."
                        else
                            red "Не удалось запустить все контейнеры."
                        fi
                    fi
                fi
                ;;
            6)
                if _require_docker; then
                    if [[ "$(prompt_yes_no "Перезапустить все контейнеры?" "no")" == "yes" ]]; then
                        local all_containers=()
                        mapfile -t all_containers < <(docker ps -aq)
                        if [[ ${#all_containers[@]} -eq 0 ]]; then
                            yellow "Контейнеры не найдены."
                        elif docker restart "${all_containers[@]}" 2>/dev/null; then
                            purple "Все контейнеры перезапущены."
                        else
                            red "Не удалось перезапустить все контейнеры."
                        fi
                    fi
                fi
                ;;
            7)
                if _require_docker; then
                    local containers_list=()
                    mapfile -t containers_list < <(docker ps -a --format "{{.Names}}")
                    if [[ ${#containers_list[@]} -eq 0 ]]; then
                        red "Контейнеры не найдены."
                    else
                        local container_labels=()
                        local container_values=()
                        for i in "${!containers_list[@]}"; do
                            container_labels+=("$((i+1)). ${containers_list[$i]}")
                            container_values+=("$((i+1))")
                        done
                        container_labels+=("$(( ${#containers_list[@]} + 1 )). Ввести имя контейнера вручную")
                        container_values+=("$(( ${#containers_list[@]} + 1 ))")
                        
                        select_menu "Список контейнеров:" container_labels container_values
                        local cnum="$MENU_CHOICE"
                        local DOCKER_NAME=""
                        if [[ "$cnum" =~ ^[0-9]+$ ]]; then
                            if [[ "$cnum" -ge 1 && "$cnum" -le ${#containers_list[@]} ]]; then
                                DOCKER_NAME="${containers_list[$((cnum-1))]}"
                            elif [[ "$cnum" -eq $(( ${#containers_list[@]} + 1 )) ]]; then
                                read -r -p "Введите имя контейнера: " DOCKER_NAME
                            fi
                        fi
                        if [[ -z "$DOCKER_NAME" ]]; then
                            red "Имя контейнера не указано."
                        else
                            if docker restart "$DOCKER_NAME" 2>/dev/null; then
                                purple "Контейнер $DOCKER_NAME перезапущен."
                            else
                                red "Не удалось перезапустить контейнер $DOCKER_NAME."
                            fi
                        fi
                    fi
                fi
                ;;
            8)
                if _require_docker; then
                    docker ps -a
                fi
                ;;
            9)
                if _require_docker; then
                    docker ps
                fi
                ;;
            10)
                if _require_docker; then
                    docker images
                fi
                ;;
            11)
                if _require_docker; then
                    if [[ "$(prompt_yes_no "Удалить неиспользуемые образы/тома?" "no")" == "yes" ]]; then
                        if docker system prune -af --volumes; then
                            purple "Неиспользуемые образы и тома удалены."
                        else
                            red "Ошибка при очистке образов/томов."
                        fi
                    fi
                fi
                ;;
            12)
                if _require_docker; then
                    if [[ "$(prompt_yes_no "Удалить остановленные контейнеры?" "no")" == "yes" ]]; then
                        if docker container prune -f; then
                            purple "Остановленные контейнеры удалены."
                        else
                            red "Ошибка при очистке контейнеров."
                        fi
                    fi
                fi
                ;;
            13)
                if _require_docker; then
                    if [[ "$(prompt_yes_no "Удалить все контейнеры?" "no")" == "yes" ]]; then
                        local all_containers=()
                        mapfile -t all_containers < <(docker ps -aq)
                        if [[ ${#all_containers[@]} -eq 0 ]]; then
                            yellow "Контейнеры не найдены."
                        elif docker rm -f "${all_containers[@]}" 2>/dev/null; then
                            purple "Все контейнеры удалены."
                        else
                            red "Не удалось удалить все контейнеры."
                        fi
                    fi
                fi
                ;;
            14)
                if [[ "$(prompt_yes_no "Полностью удалить Docker?" "no")" == "yes" ]]; then
                    ${USE_SUDO:+$USE_SUDO }systemctl stop docker 2>/dev/null
                    ${USE_SUDO:+$USE_SUDO }systemctl stop docker.socket 2>/dev/null
                    if ${USE_SUDO:+$USE_SUDO }apt-get purge -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin docker.io docker-compose >/dev/null 2>&1; then
                        ${USE_SUDO:+$USE_SUDO }apt-get autoremove -y >/dev/null 2>&1
                        ${USE_SUDO:+$USE_SUDO }rm -rf /var/lib/docker /var/lib/containerd
                        if command -v docker &>/dev/null; then
                            yellow "Docker удален не полностью: найден бинарник $(command -v docker). Проверьте альтернативный способ установки."
                        else
                            purple "Docker полностью удален."
                        fi
                    else
                        red "Ошибка при apt-get purge Docker. Каталоги /var/lib/docker НЕ удалены во избежание потери данных при сбое. Проверьте вручную."
                    fi
                fi
                ;;
            0)
                break
                ;;
            *)
                yellow "Введите число от 0 до 14 и нажмите ENTER"
                ;;
        esac
    done
}


# ============================================================
# DOCKER
# ============================================================

# Добавление пользователя в группу docker
add_user_to_docker() {
    local username=$1
    
    if ! id "$username" &>/dev/null; then
        red "Пользователь $username не существует."
        return 1
    fi
    
    if groups "$username" | grep -q '\bdocker\b'; then
        green "Пользователь $username уже в группе docker."
        return 0
    fi
    
    if usermod -aG docker "$username"; then
        purple "Пользователь $username добавлен в группу docker."
        green "Не забудьте выйти и войти заново, чтобы изменения вступили в силу."
        return 0
    else
        red "Ошибка при добавлении пользователя $username в группу docker."
        return 1
    fi
}

# Установка Docker
install_docker() {
    local docker_os docker_codename docker_arch docker_keyring docker_repo

    # Проверка наличия интернета
    if ! check_internet; then
        red "Нет подключения к интернету."
        if [[ "$(prompt_yes_no "Продолжить без подключения?" "no")" == "no" ]]; then
            return
        fi
    fi

    if command -v docker &>/dev/null; then
        green "Docker уже установлен."
        
        # Проверяем наличие пользователей в группе docker
        if [[ -z "$(getent group docker 2>/dev/null | cut -d: -f4)" ]]; then
            yellow "Внимание: нет пользователей в группе docker."
            if [[ "$(prompt_yes_no "Добавить существующего пользователя в группу docker?" "no")" == "yes" ]]; then
                select_non_system_user "" create && [[ -n "$SELECTED_USER" ]] && add_user_to_docker "$SELECTED_USER"
            elif [[ "$(prompt_yes_no "Создать нового пользователя и добавить в группы sudo и docker?" "no")" == "yes" ]]; then
                new_user docker
            fi
        fi
        
        if [[ "$(prompt_yes_no "Хотите обновить Docker?" "no")" == "yes" ]]; then
            if ${USE_SUDO:+$USE_SUDO }apt-get update && ${USE_SUDO:+$USE_SUDO }apt-get upgrade -y docker-ce docker-ce-cli containerd.io; then
                purple "Docker успешно обновлен."
            else
                yellow "apt-get upgrade не удался (возможно, Docker установлен из distro-репозитория)."
            fi
        fi
        
        return
    fi
    
    if [[ "$(prompt_yes_no "Хотите установить Docker?" "no")" == "no" ]]; then
        return
    fi
    if [[ ! -r /etc/os-release ]]; then
        red "Не удалось определить дистрибутив: отсутствует /etc/os-release."
        return 1
    fi
    docker_os=$(awk -F= '$1 == "ID" {gsub(/"/, "", $2); print $2}' /etc/os-release)
    docker_codename=$(awk -F= '$1 == "VERSION_CODENAME" {gsub(/"/, "", $2); print $2}' /etc/os-release)
    docker_arch=$(dpkg --print-architecture 2>/dev/null)
    if [[ "$docker_os" != "ubuntu" && "$docker_os" != "debian" ]] ||
        [[ -z "$docker_codename" ]] || [[ -z "$docker_arch" ]]; then
        red "Официальный Docker-репозиторий не поддерживается для этого окружения."
        return 1
    fi
    if [[ "$(prompt_yes_no "Установить Docker из официального apt-репозитория Docker?" "no")" == "no" ]]; then
        return
    fi

    docker_keyring="/etc/apt/keyrings/docker.asc"
    docker_repo="/etc/apt/sources.list.d/docker.list"
    if ! ${USE_SUDO:+$USE_SUDO }apt-get update ||
        ! ${USE_SUDO:+$USE_SUDO }apt-get install -yq ca-certificates curl; then
        red "Не удалось установить зависимости Docker."
        return 1
    fi
    if ! ${USE_SUDO:+$USE_SUDO }install -m 0755 -d /etc/apt/keyrings ||
        ! curl -fsSL "https://download.docker.com/linux/$docker_os/gpg" | ${USE_SUDO:+$USE_SUDO }tee "$docker_keyring" >/dev/null ||
        ! ${USE_SUDO:+$USE_SUDO }chmod a+r "$docker_keyring"; then
        red "Не удалось установить ключ официального Docker-репозитория."
        return 1
    fi
    printf 'deb [arch=%s signed-by=%s] https://download.docker.com/linux/%s %s stable\n' \
        "$docker_arch" "$docker_keyring" "$docker_os" "$docker_codename" |
        ${USE_SUDO:+$USE_SUDO }tee "$docker_repo" >/dev/null || {
        red "Не удалось настроить Docker apt-репозиторий."
        return 1
    }
    if ! ${USE_SUDO:+$USE_SUDO }apt-get update ||
        ! ${USE_SUDO:+$USE_SUDO }apt-get install -yq docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin; then
        red "Не удалось установить Docker из официального репозитория."
        return 1
    fi
    ${USE_SUDO:+$USE_SUDO }systemctl enable --now docker 2>/dev/null || yellow "Docker установлен, но службу не удалось запустить."

    # Проверяем установку
    if docker --version &>/dev/null; then
        purple "Docker успешно установлен. Версия: $(docker --version | awk '{print $3}' | tr -d ',')"
        
        # После установки предлагаем добавить пользователя
        if [[ -z "$(getent group docker 2>/dev/null | cut -d: -f4)" ]]; then
            yellow "Внимание: Docker установлен, но нет пользователей в группе docker."
            if [[ "$(prompt_yes_no "Добавить существующего пользователя в группу docker?" "no")" == "yes" ]]; then
                select_non_system_user "" create && [[ -n "$SELECTED_USER" ]] && add_user_to_docker "$SELECTED_USER"
            elif [[ "$(prompt_yes_no "Создать нового пользователя и добавить в группы sudo и docker?" "no")" == "yes" ]]; then
                new_user docker
            fi
        fi
    else
        red "Ошибка при установке Docker."
    fi
}

# ============================================================
# СОЗДАНИЕ НОВОГО ПОЛЬЗОВАТЕЛЯ
# ============================================================

# Функция создания нового пользователя с интерактивным выбором параметров
new_user() {
    local target_groups=""
    local password password_confirm
    
    # Определяем группы в зависимости от наличия sudo
    if [[ -n "$USE_SUDO" ]]; then
        target_groups="sudo"
        [[ "$1" == "docker" ]] && target_groups="sudo,docker"
    else
        target_groups=""
        [[ "$1" == "docker" ]] && target_groups="docker"
    fi
    
    while true; do
        if [[ "$(prompt_yes_no "Хотите создать нового пользователя?" "no")" == "no" ]]; then
            break
        fi
        
        # Выбор имени пользователя
        while true; do
            local recommended_username
            recommended_username=$(head -c 64 /dev/urandom | tr -dc '[:lower:]' | head -c 1; head -c 64 /dev/urandom | tr -dc '[:lower:][:digit:]' | head -c 7)
            
            if [[ "$(prompt_yes_no "Рекомендуемое имя пользователя $recommended_username, оставить?" "yes")" == "yes" ]]; then
                username=$recommended_username
            else
                read -r -p "Введите имя пользователя: " username
            fi
            
            validate_username "$username" && break
        done
        
        # Проверка существования пользователя
        if id "$username" &>/dev/null; then
            echo "Пользователь $username уже существует."
            
            if [[ "$(prompt_yes_no "Хотите изменить пароль для пользователя $username?" "no")" == "yes" ]]; then
                change_user_password "$username"
            fi
            
            if [[ -n "$USE_SUDO" ]]; then
                local sudoers_found="no"
                if [[ -d /etc/sudoers.d ]] && grep -rqF "$username ALL=(ALL) NOPASSWD:ALL" /etc/sudoers.d 2>/dev/null; then
                    sudoers_found="yes"
                fi
                if [[ "$sudoers_found" == "yes" ]]; then
                    if [[ "$(prompt_yes_no "Хотите исключить пользователя $username из группы для выполнения команд без пароля?" "no")" == "yes" ]]; then
                        remove_user_nopasswd "$username"
                    fi
                else
                    if [[ "$(prompt_yes_no "Хотите добавить пользователя $username в группу для выполнения команд без пароля?" "no")" == "yes" ]]; then
                        add_user_nopasswd "$username"
                    fi
                fi
            fi
            
            # Добавляем в группу docker, если требуется
            [[ "$1" == "docker" ]] && add_user_to_docker "$username"
        else
            # Создание нового пользователя
            while true; do
                read -rs -p "Введите пароль для пользователя $username: " password
                echo

                if ! validate_password "$password"; then
                    unset password
                    continue
                fi

                read -rs -p "Повторите пароль для пользователя $username: " password_confirm
                echo

                if [[ "$password" != "$password_confirm" ]]; then
                    red "Пароли не совпадают. Попробуйте снова."
                    unset password password_confirm
                    continue
                fi
                unset password_confirm
                break
            done
            
            local nopass="no"
            if [[ -n "$USE_SUDO" ]]; then
                nopass=$(prompt_yes_no "Разрешить выполнение команд без пароля для $username?" "no")
            fi
            
            create_user "$username" "$password" "$nopass" "$target_groups"
            unset password
        fi
    done
}

# ============================================================
# ВЫВОД ИНФОРМАЦИИ В ФАЙЛ
# ============================================================

# Сохранение несекретных параметров; пароли намеренно не записываются на диск.
out_file() {
    local temp_file CURRENT_SSH_PORT
    if ! temp_file=$(mktemp "${INFO_FILE}.XXXXXX"); then
        red "Не удалось создать временный файл параметров $INFO_FILE."
        return 1
    fi
    if ! {
        printf '\n'
        CURRENT_SSH_PORT=$(get_ssh_port)
        [[ -n "$CURRENT_SSH_PORT" ]] && printf 'Порт SSH = %s\n' "$CURRENT_SSH_PORT"
        [[ -n "$username" ]] && printf 'Новый пользователь = %s\n' "$username"
        printf '\n'
    } > "$temp_file" || ! chmod 600 "$temp_file" || ! mv -f -- "$temp_file" "$INFO_FILE"; then
        rm -f -- "$temp_file"
        red "Не удалось безопасно сохранить параметры в $INFO_FILE."
        return 1
    fi
}



# ============================================================
# СПРАВКА
# ============================================================

show_help() {
    echo " "
    green "Справка (подробно):"
    echo "1. Обновить пакеты — apt-get update/upgrade. Возможные проблемы: перезапуск сервисов, сбои при обновлении."
    echo "2. Поменять пароль ROOT — изменяет пароль root. Возможные проблемы: потеря доступа при забытом пароле."
    yellow "Рекомендуется: сохранить пароль в надежном месте."
    echo "3. Поменять порт SSH — меняет порт SSH и перезапускает службу. Возможные проблемы: потеря доступа, если порт закрыт в firewall."
    yellow "Рекомендуется: заранее открыть порт в UFW и проверить доступ."
    echo "4. Пользователи — управление пользователями и группами. Возможные проблемы: удаление пользователя с home удалит данные."
    echo "5. Отключить/включить PING — меняет sysctl. Возможные проблемы: диагностика сети затруднится."
    echo "6. Отключить/включить IPv6 — меняет sysctl, автоматически проверяет и при необходимости устанавливает/загружает модуль ядра ipv6. Возможные проблемы: сервисы/туннели могут перестать работать."
    echo "7. Настроить SSH ключи — добавляет ключ в authorized_keys пользователя, включает/отключает аутентификацию по ключу (PubkeyAuthentication). Возможные проблемы: отключение ключей без активного пароля оставит сервер без SSH-доступа."
    echo "8. Fail2ban — защита от брутфорса, управление jail. Возможные проблемы: можно заблокировать себя при ошибках."
    yellow "Рекомендуется: добавить свой IP в ignoreip."
    echo "9. UFW — настройка firewall и управление правилами. Возможные проблемы: блокировка SSH при неверных правилах."
    yellow "Рекомендуется: убедиться, что SSH порт разрешен до включения."
    echo "10. Вход ROOT по SSH — включает/отключает root. Возможные проблемы: потеря доступа при отсутствии другого пользователя."
    yellow "Рекомендуется: иметь отдельного пользователя с sudo."
    echo "11. Docker — подменю управления: установка, обновление, чистка и контейнеры. Возможные проблемы: остановка сервисов, удаление данных контейнеров."
    echo "12. Справка — показывает это описание."
    echo " "
    green "Справка по Docker‑подменю:"
    echo "1. Установить Docker — устанавливает Docker. Возможные проблемы: конфликт пакетов/репозиториев."
    echo "2. Обновить Docker — обновляет docker-ce/cli/containerd. Возможные проблемы: перезапуск сервисов."
    echo "3. Обновить контейнеры (docker compose pull) — тянет новые образы. Возможные проблемы: несовместимость новых версий."
    echo "4. Остановить все контейнеры — останавливает все контейнеры. Возможные проблемы: остановка сервисов."
    echo "5. Запустить все контейнеры — запускает все контейнеры. Возможные проблемы: ошибки старта."
    echo "6. Перезапустить все контейнеры — перезапуск всех контейнеров. Возможные проблемы: кратковременный даунтайм."
    echo "7. Перезапустить контейнер по имени — перезапуск выбранного контейнера. Возможные проблемы: даунтайм контейнера."
    echo "8. Показать все контейнеры — выводит все контейнеры."
    echo "9. Показать запущенные контейнеры — выводит активные контейнеры."
    echo "10. Показать образы — выводит Docker образы."
    echo "11. Очистить неиспользуемые образы/тома — удаляет неиспользуемые ресурсы. Возможные проблемы: удаление нужных томов."
    echo "12. Очистка старых контейнеров — удаляет остановленные контейнеры. Возможные проблемы: потеря истории контейнеров."
    echo "13. Удалить все контейнеры — удаляет все контейнеры. Возможные проблемы: остановка сервисов, потеря данных."
    echo "14. Полное удаление Docker — удаляет Docker и данные /var/lib/docker. Возможные проблемы: потеря всех данных Docker."
    echo " "

}






# ============================================================
# ОСНОВНОЕ МЕНЮ
# ============================================================

# Главное меню скрипта
main() {
    while true; do
        # shellcheck disable=SC2034 # Массивы читаются select_menu по имени через nameref.
        local main_menu_labels=(
            "1. Обновить пакеты"
            "2. Поменять пароль ROOT"
            "3. Поменять порт SSH"
            "4. Управление пользователями"
            "5. Отключить\\включить доступ к команде PING"
            "6. Отключить\\включить IPv6"
            "7. Настроить SSH ключи"
            "8. Настроить, отключить\\включить Fail2ban"
            "9. Настроить, отключить\\включить Firewall UFW"
            "10. Отключить\\включить вход ROOT по SSH"
            "11. Docker"
            "12. Справка"
            "0. Выйти"
        )
        # shellcheck disable=SC2034 # Массивы читаются select_menu по имени через nameref.
        local main_menu_values=(1 2 3 4 5 6 7 8 9 10 11 12 0)
        
        select_menu "Основное меню | protection v${PROTECTION_VERSION}" main_menu_labels main_menu_values
        local NUMBER="$MENU_CHOICE"
        
        case $NUMBER in
            0)
                out_file
                break
                ;;
            1)
                ${USE_SUDO:+$USE_SUDO }apt update && ${USE_SUDO:+$USE_SUDO }apt-get upgrade -y && ${USE_SUDO:+$USE_SUDO }apt autoremove -y && ${USE_SUDO:+$USE_SUDO }apt clean
                ;;
            2)
                change_root_pass
                ;;
            3)
                change_port_ssh
                ;;
            4)
                users_menu
                ;;
            5)
                disable_ping
                ;;
            6)
                disable_ipv6
                ;;
            7)
                setup_ssh_keys
                ;;
            8)
                fail2ban_menu
                ;;
            9)
                ufw_menu
                ;;
            10)
                disable_root_ssh
                ;;
            11)
                docker_menu
                ;;
            12)
                show_help
                ;;
            *)
                yellow "Введите число от 0 до 12 и нажмите ENTER"
                ;;
        esac

        # После действий, которые могут повлиять на SSH/сеть, убеждаемся, что IPv4-доступ к SSH не потерян.
        case "$NUMBER" in
            3|6|7|9|10)
                verify_ssh_ipv4
                ;;
        esac
    done
    
    exit
}

# ============================================================
# ЗАПУСК СКРИПТА
# ============================================================

precheck "$@"
