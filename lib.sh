#!/usr/bin/env bash
# Общие функции резерва. Подключается из run.sh и tests/.
#
# Настройки — /etc/rezerv/rezerv.env (права 600, только root). Значения
# читаются построчно, файл не исполняется. Ключи:
#   DISK_LOGIN, DISK_APP_PASSWORD — Яндекс Диск (пароль приложения, WebDAV);
#   PAROL — пароль шифрования копий, один на все проекты;
#   KOD=1 — этот сервер сохраняет код всех репозиториев GitHub;
#   GITHUB_OWNER, GITHUB_TOKEN — чей код и ключ «только чтение» для закрытых;
#   ALERT_CMD — команда, которая шлёт письмо: тема — первым аргументом,
#               текст — на стандартный вход. Пусто — сервер не сторожит.
#
# Для тестов: REZERV_LOCAL_DIR=/каталог — вместо Диска обычная папка.

REZERV_HOME="${REZERV_HOME:-/opt/rezerv}"
REZERV_CONF="${REZERV_CONF:-/etc/rezerv/rezerv.env}"
REZERV_STATE="${REZERV_STATE:-/var/lib/rezerv}"
REZERV_OPT="${REZERV_OPT:-/opt}"
# Папка на Диске, куда складывается всё.
REZERV_FOLDER="${REZERV_FOLDER:-/Резерв}"
DAV_ROOT="https://webdav.yandex.ru"
# Сторож: тревога, если свободного места меньше (байт) или копия старше (часов).
MIN_FREE_BYTES="${MIN_FREE_BYTES:-1073741824}"
MAX_AGE_HOURS="${MAX_AGE_HOURS:-36}"
# Файлы больше этого (байт) загружаются частями — см. disk_put.
CHUNK_BYTES="${CHUNK_BYTES:-5242880}"

log() { printf '%s %s\n' "$(date '+%F %T')" "$*"; }
err() { printf '%s ОШИБКА: %s\n' "$(date '+%F %T')" "$*" >&2; }

# Значение из файла настроек (последнее, если ключ повторяется).
conf_value() {
    [ -r "$REZERV_CONF" ] || return 0
    sed -n "s/^$1=//p" "$REZERV_CONF" | tail -n 1
}

# Записывает ключ в файл настроек, заменяя старое значение.
conf_set() {
    local key="$1" value="$2" tmp
    tmp="$(mktemp "$REZERV_CONF.XXXXXX")"
    grep -v "^$key=" "$REZERV_CONF" > "$tmp" 2>/dev/null || true
    printf '%s=%s\n' "$key" "$value" >> "$tmp"
    chmod 600 "$tmp"
    mv "$tmp" "$REZERV_CONF"
}

# ---------- Шифрование ----------
# AES-256, ключ из пароля через PBKDF2. Расшифровка (Linux, Mac, Git Bash в Windows):
#   openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 -in файл.enc -out файл
# Пароль передаётся процессу openssl через окружение, не в аргументах.

encrypt_file() {
    REZERV_PAROL="$(conf_value PAROL)" openssl enc -aes-256-cbc -pbkdf2 -iter 200000 -salt \
        -pass env:REZERV_PAROL -in "$1" -out "$2"
}

decrypt_file() {
    REZERV_PAROL="$(conf_value PAROL)" openssl enc -d -aes-256-cbc -pbkdf2 -iter 200000 \
        -pass env:REZERV_PAROL -in "$1" -out "$2"
}

# ---------- Яндекс Диск (WebDAV) ----------

# Кодирует путь для адреса: всё, кроме латиницы, цифр и ._~/-, — в %XX.
urlencode() {
    local LC_ALL=C s="$1" out='' c i
    for ((i = 0; i < ${#s}; i++)); do
        c="${s:i:1}"
        case "$c" in
            [a-zA-Z0-9._~/-]) out+="$c" ;;
            *) printf -v c '%%%02X' "'$c"; out+="$c" ;;
        esac
    done
    printf '%s' "$out"
}

urldecode() {
    local s="${1//+/ }"
    printf '%b' "${s//%/\\x}"
}

# Запрос к Диску. Логин и пароль — через --config из дескриптора, чтобы
# не светились в списке процессов. Диск иногда рвёт соединение — повторяем.
dav() {
    curl -sS --retry 5 --retry-all-errors --retry-delay 15 --max-time 3600 \
        --config <(printf 'user = "%s:%s"\n' "$(conf_value DISK_LOGIN)" "$(conf_value DISK_APP_PASSWORD)") "$@"
}

local_path() { printf '%s%s' "$REZERV_LOCAL_DIR" "$1"; }

# Создаёт папку со всеми родителями. 201 — создана, 405 — уже есть.
disk_mkdir() {
    if [ -n "${REZERV_LOCAL_DIR:-}" ]; then
        mkdir -p "$(local_path "$1")"
        return
    fi
    local path="" part code
    IFS='/' read -ra parts <<< "$1"
    for part in "${parts[@]}"; do
        [ -n "$part" ] || continue
        path+="/$part"
        code="$(dav -o /dev/null -w '%{http_code}' -X MKCOL "$DAV_ROOT$(urlencode "$path")/")" || code=000
        case "$code" in
            201 | 405) ;;
            401) err "Яндекс Диск не принял логин или пароль приложения"; return 1 ;;
            507) err "На Яндекс Диске кончилось место"; return 1 ;;
            *) err "Яндекс Диск: не удалось создать папку $path (код $code)"; return 1 ;;
        esac
    done
}

# Переименовывает файл или папку на Диске (с заменой).
disk_move() {
    local from="$1" to="$2" code
    if [ -n "${REZERV_LOCAL_DIR:-}" ]; then
        rm -rf "$(local_path "$to")"
        mv "$(local_path "$from")" "$(local_path "$to")"
        return
    fi
    code="$(dav -o /dev/null -w '%{http_code}' -X MOVE -H 'Overwrite: T' \
        -H "Destination: $(urlencode "$to")" "$DAV_ROOT$(urlencode "$from")")" || code=000
    case "$code" in
        201 | 204) ;;
        *) err "Яндекс Диск: не переименовался $from (код $code)"; return 1 ;;
    esac
}

# Загружает один небольшой файл: под временным именем, потом переименовывает,
# чтобы оборванная загрузка не затёрла прошлую хорошую копию.
disk_put_one() {
    local file="$1" path="$2" code
    if [ -n "${REZERV_LOCAL_DIR:-}" ]; then
        cp "$file" "$(local_path "$path")"
        return
    fi
    code="$(dav -o /dev/null -w '%{http_code}' -T "$file" "$DAV_ROOT$(urlencode "$path.zagruzka")")" || code=000
    case "$code" in
        200 | 201 | 204) ;;
        507) err "На Яндекс Диске кончилось место: $path"; return 1 ;;
        *) err "Яндекс Диск: не загрузился $path (код $code)"; return 1 ;;
    esac
    disk_move "$path.zagruzka" "$path"
}

# Загружает файл. Большой (больше CHUNK_BYTES) — частями в папку <имя>.chasti/:
# по WebDAV Яндекс принимает большой файл, но не отвечает «принято» часами
# (проверено 02.12.2026 на 50 МБ), а части по 5 МБ проходят за секунды.
# Собрать обратно: cat <имя>.chasti/* > <имя>  (Windows: copy /b <имя>.chasti\* <имя>).
# Из старого вида (целиком или частями) в новый — без хвостов: лишнее удаляется.
disk_put() {
    local file="$1" path="$2" size tmp part rc=0
    size="$(stat -c %s "$file")"
    if [ "$size" -le "$CHUNK_BYTES" ]; then
        disk_put_one "$file" "$path" || return 1
        disk_delete "$path.chasti/" > /dev/null 2>&1 || true
        return 0
    fi
    tmp="$(mktemp -d)"
    split -b "$CHUNK_BYTES" -d -a 3 "$file" "$tmp/chast-"
    disk_delete "$path.chasti.zagruzka/" > /dev/null 2>&1 || true
    disk_mkdir "$path.chasti.zagruzka" || { rm -rf "$tmp"; return 1; }
    for part in "$tmp"/chast-*; do
        disk_put_one "$part" "$path.chasti.zagruzka/$(basename "$part")" || { rc=1; break; }
    done
    rm -rf "$tmp"
    [ "$rc" = 0 ] || return 1
    disk_move "$path.chasti.zagruzka/" "$path.chasti/" || return 1
    disk_delete "$path" > /dev/null 2>&1 || true
}

# Есть ли на Диске файл (целиком или частями) с таким путём.
disk_has_file() {
    local dir="${1%/*}" name="${1##*/}"
    disk_list "$dir" | grep -x -e "$name" -e "$name.chasti/" > /dev/null
}

# Скачивает файл в stdout. Нет файла — код возврата 1.
disk_get() {
    if [ -n "${REZERV_LOCAL_DIR:-}" ]; then
        cat "$(local_path "$1")" 2>/dev/null
        return
    fi
    dav -f "$DAV_ROOT$(urlencode "$1")" 2>/dev/null
}

# Имена содержимого папки, по одному в строке. Папки — с «/» на конце.
disk_list() {
    if [ -n "${REZERV_LOCAL_DIR:-}" ]; then
        local p
        for p in "$(local_path "$1")"/*; do
            [ -e "$p" ] || continue
            if [ -d "$p" ]; then printf '%s/\n' "$(basename "$p")"; else basename "$p"; fi
        done
        return
    fi
    local self xml href name
    self="$(urlencode "${1%/}")/"
    xml="$(dav -f -X PROPFIND -H 'Depth: 1' "$DAV_ROOT$self")" || return 1
    # Яндекс отвечает <d:href>/путь/</d:href>; префикс пространства имён любой.
    while read -r href; do
        [ "$href" = "$self" ] && continue
        name="$(urldecode "$href")"
        name="${name#"$(urldecode "$self")"}"
        [ -n "$name" ] && printf '%s\n' "$name"
    done < <(grep -oE '<([A-Za-z0-9]+:)?href>[^<]*</([A-Za-z0-9]+:)?href>' <<< "$xml" | sed -E 's/<[^>]*>//g')
}

disk_delete() {
    if [ -n "${REZERV_LOCAL_DIR:-}" ]; then
        rm -rf "$(local_path "$1")"
        return
    fi
    local code
    code="$(dav -o /dev/null -w '%{http_code}' -X DELETE "$DAV_ROOT$(urlencode "$1")")" || code=000
    case "$code" in
        200 | 202 | 204 | 404) ;;
        *) err "Яндекс Диск: не удалилось $1 (код $code)"; return 1 ;;
    esac
}

# Свободное место на Диске, байт.
disk_free_bytes() {
    if [ -n "${REZERV_LOCAL_DIR:-}" ]; then
        printf '%s\n' "${REZERV_LOCAL_FREE:-$(($(df -Pk "$REZERV_LOCAL_DIR" | awk 'NR==2 {print $4}') * 1024))}"
        return
    fi
    dav -f -X PROPFIND -H 'Depth: 0' -H 'Content-Type: application/xml' \
        --data '<?xml version="1.0"?><propfind xmlns="DAV:"><prop><quota-available-bytes/></prop></propfind>' \
        "$DAV_ROOT/" | grep -oE 'quota-available-bytes>[0-9]+' | grep -oE '[0-9]+$'
}

# ---------- Сколько копий хранить ----------
# Получает даты ГГГГ-ММ-ДД на входе, печатает те, что пора удалить.
# Храним: все за последние 7 дней; самую раннюю копию каждой недели — 4 недели;
# самую раннюю копию каждого месяца — 6 месяцев (183 дня).
rotation_to_delete() {
    local today="$1" d age week month now
    local -A week_kept=() month_kept=()
    now="$(date -ud "$today" +%s)"
    while read -r d; do
        [[ "$d" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || continue
        age=$(((now - $(date -ud "$d" +%s)) / 86400))
        week="$(date -ud "$d" +%G-%V)"
        month="${d:0:7}"
        local keep=0
        [ "$age" -lt 7 ] && keep=1
        if [ "$age" -lt 28 ] && [ -z "${week_kept[$week]:-}" ]; then
            keep=1
            week_kept[$week]=1
        fi
        if [ "$age" -lt 183 ] && [ -z "${month_kept[$month]:-}" ]; then
            keep=1
            month_kept[$month]=1
        fi
        [ "$keep" = 1 ] || printf '%s\n' "$d"
    done < <(sort -u)
}

# ---------- Отметка об успехе ----------
# В папке проекта на Диске — файл posledniy-uspeh.txt со временем последней
# удачной копии. По нему сторож понимает, что сервер жив.

mark_success() {
    local tmp
    tmp="$(mktemp)"
    date -Iseconds > "$tmp"
    disk_put "$tmp" "$1/posledniy-uspeh.txt"
    local rc=$?
    rm -f "$tmp"
    return "$rc"
}
