#!/usr/bin/env bash
# Копия кода всех репозиториев владельца на GitHub (подключается из run.sh
# на сервере с KOD=1). Новые репозитории попадают в копию сами: список
# каждый раз берётся с GitHub.
#
# Каждый репозиторий — один файл Резерв/kod/<имя>.bundle со всей историей
# и всеми ветками. Файл каждую ночь заменяется новым: история уже внутри.
# Развернуть без GitHub: git clone <имя>.bundle <папка>
#
# Закрытые репозитории видны только с ключом GITHUB_TOKEN (только чтение).
# Ключ передаётся curl и git через дескриптор и окружение, не в аргументах.

KOD_FOLDER="$REZERV_FOLDER/kod"

# Строки «имя<TAB>адрес для клонирования».
github_repos() {
    local owner token url page=1 json
    owner="$(conf_value GITHUB_OWNER)"
    owner="${owner:-promstroy407}"
    token="$(conf_value GITHUB_TOKEN)"
    while :; do
        if [ -n "$token" ]; then
            url="https://api.github.com/user/repos?affiliation=owner&per_page=100&page=$page"
            json="$(curl -fsS --retry 3 --config <(printf 'header = "Authorization: Bearer %s"\n' "$token") "$url")" || return 1
        else
            url="https://api.github.com/users/$owner/repos?per_page=100&page=$page"
            json="$(curl -fsS --retry 3 "$url")" || return 1
        fi
        local lines
        lines="$(python3 -c 'import json,sys
for r in json.load(sys.stdin):
    print(r["name"] + "\t" + r["clone_url"])' <<< "$json")" || return 1
        [ -n "$lines" ] || break
        printf '%s\n' "$lines"
        page=$((page + 1))
    done
}

# git с ключом: помощник отдаёт пароль из переменной окружения.
# Одинарные кавычки нарочно: $REZERV_GH_TOKEN раскрывает оболочка git при вызове помощника.
# shellcheck disable=SC2016
git_auth() {
    GIT_TERMINAL_PROMPT=0 REZERV_GH_TOKEN="$(conf_value GITHUB_TOKEN)" git \
        -c credential.helper= \
        -c 'credential.helper=!f() { [ -n "$REZERV_GH_TOKEN" ] || exit 0; echo username=x-access-token; echo "password=$REZERV_GH_TOKEN"; }; f' \
        "$@"
}

backup_code() {
    local repos name url mirror tmp rc=0 count=0
    repos="$(github_repos)" || { err "GitHub не отдал список репозиториев"; return 1; }
    [ -n "$repos" ] || { err "GitHub вернул пустой список репозиториев"; return 1; }
    mkdir -p "$REZERV_STATE/kod"
    disk_mkdir "$KOD_FOLDER" || return 1
    tmp="$(mktemp -d)"

    while IFS=$'\t' read -r name url; do
        [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || { err "Странное имя репозитория: $name"; rc=1; continue; }
        mirror="$REZERV_STATE/kod/$name.git"
        if [ -d "$mirror" ]; then
            git_auth -C "$mirror" remote update --prune > /dev/null || { err "$name: не скачался с GitHub"; rc=1; continue; }
        else
            git_auth clone --quiet --mirror "$url" "$mirror" || { err "$name: не скачался с GitHub"; rc=1; continue; }
        fi
        # Пустой репозиторий (без коммитов) — сохранять нечего.
        [ -n "$(git -C "$mirror" for-each-ref --count=1)" ] || continue
        # Код не менялся и копия на Диске есть — заново не загружаем.
        local refs="$REZERV_STATE/kod/$name.refs" sum
        sum="$(git -C "$mirror" for-each-ref | sha256sum | cut -d' ' -f1)"
        if [ -f "$refs" ] && [ "$(cat "$refs")" = "$sum" ] && disk_has_file "$KOD_FOLDER/$name.bundle"; then
            count=$((count + 1))
            continue
        fi
        if git -C "$mirror" bundle create "$tmp/$name.bundle" --all 2> /dev/null \
            && disk_put "$tmp/$name.bundle" "$KOD_FOLDER/$name.bundle"; then
            printf '%s\n' "$sum" > "$refs"
            count=$((count + 1))
        else
            err "$name: копия кода не загрузилась"
            rc=1
        fi
        rm -f "$tmp/$name.bundle"
    done <<< "$repos"

    # Инструкция для программиста — в корень папки Резерв.
    disk_put "$REZERV_HOME/docs/kak-razvernut.txt" "$REZERV_FOLDER/КАК РАЗВЕРНУТЬ.txt" || rc=1

    rm -rf "$tmp"
    log "Код: сохранено репозиториев — $count"
    if [ "$rc" = 0 ]; then
        mark_success "$KOD_FOLDER" || rc=1
    fi
    return "$rc"
}
