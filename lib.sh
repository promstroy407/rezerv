#!/usr/bin/env bash
# Общие функции резерва. Подключается из run.sh и tests/.
#
# Настройки — /etc/rezerv/rezerv.env (права 600, только root). Значения
# читаются построчно, файл не исполняется. Ключи:
#   DISK_TOKEN — ключ API Яндекс Диска (приложение «Резерв», только своя папка);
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
# Корень копий в путях программы. На Диске это папка приложения
# «Приложения/Резерв» (см. api_path).
REZERV_FOLDER="${REZERV_FOLDER:-/Резерв}"
# Сторож: тревога, если свободного места меньше (байт) или копия старше (часов).
MIN_FREE_BYTES="${MIN_FREE_BYTES:-1073741824}"
MAX_AGE_HOURS="${MAX_AGE_HOURS:-36}"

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

# ---------- Яндекс Диск (REST API) ----------
# Почему API, а не WebDAV: по WebDAV Яндекс режет загрузку (проверено
# 02.12.2026: 200 КБ — 15 секунд, архив 50 МБ не принимался больше часа).
# Ключ (OAuth-токен) выдан приложению «Резерв» с доступом только к своей
# папке: на Диске это «Приложения/Резерв». Остальной Диск ключ не видит.
# Пути в программе — от REZERV_FOLDER («/Резерв/es12/…»), в API — «app:/es12/…».

DISK_API="https://cloud-api.yandex.net/v1/disk"

local_path() { printf '%s%s' "$REZERV_LOCAL_DIR" "$1"; }

# «/Резерв/es12/x» → «app:/es12/x».
api_path() {
    local rest="${1#"$REZERV_FOLDER"}"
    rest="${rest%/}"
    printf 'app:%s' "${rest:-/}"
}

# Запрос к API. Ключ — через --config из дескриптора, чтобы не светился
# в списке процессов. Обрывы связи — повтор.
api() {
    curl -sS --retry 5 --retry-all-errors --retry-delay 10 --max-time 3600 \
        --config <(printf 'header = "Authorization: OAuth %s"\n' "$(conf_value DISK_TOKEN)") "$@"
}

# Значение поля из JSON на входе (python3 есть на всех серверах).
json_field() {
    python3 -c 'import json,sys
d=json.load(sys.stdin)
for k in sys.argv[1].split("."): d=d.get(k, "") if isinstance(d, dict) else ""
print(d)' "$1"
}

# Понятное сообщение по коду ответа API.
api_error() {
    case "$2" in
        401 | 403) err "Яндекс Диск не принял ключ (код $2) — ключ отозван или истёк: $1" ;;
        507) err "На Яндекс Диске кончилось место: $1" ;;
        *) err "Яндекс Диск: не получилось — $1 (код $2)" ;;
    esac
}

# Создаёт папку со всеми родителями. 201 — создана, 409 — уже есть.
disk_mkdir() {
    if [ -n "${REZERV_LOCAL_DIR:-}" ]; then
        mkdir -p "$(local_path "$1")"
        return
    fi
    local rest="${1#"$REZERV_FOLDER"}" path="" part code
    IFS='/' read -ra parts <<< "$rest"
    for part in "${parts[@]}"; do
        [ -n "$part" ] || continue
        path+="/$part"
        code="$(api -o /dev/null -w '%{http_code}' -X PUT -G --data-urlencode "path=app:$path" "$DISK_API/resources")" || code=000
        case "$code" in
            201 | 409) ;;
            *) api_error "создать папку $REZERV_FOLDER$path" "$code"; return 1 ;;
        esac
    done
}

# Загружает файл с заменой. Яндекс показывает файл только после полной
# загрузки, поэтому оборванная загрузка не портит прошлую копию.
disk_put() {
    local file="$1" path="$2" resp href code
    if [ -n "${REZERV_LOCAL_DIR:-}" ]; then
        cp "$file" "$(local_path "$path")"
        return
    fi
    resp="$(api -w '\n%{http_code}' -G --data-urlencode "path=$(api_path "$path")" \
        --data-urlencode "overwrite=true" "$DISK_API/resources/upload")" || resp=$'\n000'
    code="${resp##*$'\n'}"
    [ "$code" = 200 ] || { api_error "получить адрес загрузки $path" "$code"; return 1; }
    href="$(json_field href <<< "${resp%$'\n'*}")"
    [ -n "$href" ] || { err "Яндекс Диск не дал адрес загрузки: $path"; return 1; }
    # Сам адрес загрузки ключа не требует — ключ туда не отправляем.
    code="$(curl -sS --retry 5 --retry-all-errors --retry-delay 10 --max-time 3600 \
        -o /dev/null -w '%{http_code}' -T "$file" "$href")" || code=000
    case "$code" in
        201 | 202) ;;
        *) api_error "загрузить $path" "$code"; return 1 ;;
    esac
}

# Есть ли файл на Диске.
disk_has_file() {
    local dir="${1%/*}" name="${1##*/}"
    disk_list "$dir" | grep -x -e "$name" > /dev/null
}

# Скачивает файл в stdout. Нет файла — код возврата 1.
disk_get() {
    if [ -n "${REZERV_LOCAL_DIR:-}" ]; then
        cat "$(local_path "$1")" 2>/dev/null
        return
    fi
    local json href
    json="$(api -f -G --data-urlencode "path=$(api_path "$1")" "$DISK_API/resources/download" 2> /dev/null)" || return 1
    href="$(json_field href <<< "$json")"
    [ -n "$href" ] || return 1
    curl -sSfL --retry 3 --max-time 600 "$href" 2>/dev/null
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
    # Нет папки (404) — пустой список и код 1, без разбора пустого ответа.
    local json
    json="$(api -f -G --data-urlencode "path=$(api_path "$1")" --data-urlencode "limit=10000" \
        --data-urlencode "fields=_embedded.items.name,_embedded.items.type" "$DISK_API/resources" 2> /dev/null)" || return 1
    python3 -c 'import json,sys
for i in json.load(sys.stdin).get("_embedded", {}).get("items", []):
    print(i["name"] + ("/" if i["type"] == "dir" else ""))' <<< "$json"
}

# Удаляет файл или папку насовсем (не в Корзину: Корзина тоже занимает место).
disk_delete() {
    if [ -n "${REZERV_LOCAL_DIR:-}" ]; then
        rm -rf "$(local_path "$1")"
        return
    fi
    local code
    code="$(api -o /dev/null -w '%{http_code}' -X DELETE -G --data-urlencode "path=$(api_path "$1")" \
        --data-urlencode "permanently=true" "$DISK_API/resources")" || code=000
    case "$code" in
        202 | 204 | 404) ;;
        *) api_error "удалить $1" "$code"; return 1 ;;
    esac
}

# Свободное место на Диске, байт.
disk_free_bytes() {
    if [ -n "${REZERV_LOCAL_DIR:-}" ]; then
        printf '%s\n' "${REZERV_LOCAL_FREE:-$(($(df -Pk "$REZERV_LOCAL_DIR" | awk 'NR==2 {print $4}') * 1024))}"
        return
    fi
    local json
    json="$(api -f "$DISK_API/?fields=total_space,used_space" 2> /dev/null)" || return 1
    python3 -c 'import json,sys
d=json.load(sys.stdin); print(d["total_space"] - d["used_space"])' <<< "$json"
}

# ---------- Один пароль на все серверы ----------
# На Диске лежит проверочный файл, зашифрованный паролем копий. Сервер с другим
# паролем (опечатка при установке) его не откроет — и копию не делает, чтобы
# копии разных проектов не оказались под разными паролями.
PAROL_FILE="$REZERV_FOLDER/proverka-parolya.enc"
PAROL_TEXT="rezerv: parol verniy"

# 0 — пароль совпал или файла ещё не было (тогда он создаётся); 1 — не совпал.
parol_check() {
    local tmp rc=0
    tmp="$(mktemp -d)"
    if disk_get "$PAROL_FILE" > "$tmp/p.enc" && [ -s "$tmp/p.enc" ]; then
        if ! decrypt_file "$tmp/p.enc" "$tmp/p" 2> /dev/null || [ "$(cat "$tmp/p")" != "$PAROL_TEXT" ]; then
            rc=1
        fi
    else
        printf '%s' "$PAROL_TEXT" > "$tmp/p"
        if encrypt_file "$tmp/p" "$tmp/p.enc"; then
            disk_put "$tmp/p.enc" "$PAROL_FILE" || true
        fi
    fi
    rm -rf "$tmp"
    return "$rc"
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
