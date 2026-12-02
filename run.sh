#!/usr/bin/env bash
# Ночная копия (rezerv.timer). Что делает:
#   1) находит на сервере проекты — файлы rezerv-dump.sh в /opt/<проект>/…;
#      каждый проект сам кладёт свою копию в папку, которую ему дали;
#   2) шифрует базу и .env, кладёт на Яндекс Диск в Резерв/<проект>/<дата>/,
#      файлы (фото, вложения) — одним архивом, только если изменились;
#   3) удаляет лишние старые копии (см. rotation_to_delete в lib.sh);
#   4) на сервере с KOD=1 — копия кода всех репозиториев GitHub (kod.sh);
#   5) на сервере с ALERT_CMD — сторож: проверяет всё и пишет письмо (check.sh).
# Ручной запуск: /opt/rezerv/run.sh   Журнал: journalctl -u rezerv -n 100
set -uo pipefail

# Тело в функции: git pull ниже может заменить этот файл на ходу.
main() {
    # shellcheck source=lib.sh
    source "$(dirname "$0")/lib.sh"

    if [ "${1:-}" != "--obnovleno" ] && [ -d "$REZERV_HOME/.git" ]; then
        exec 9> /var/lock/rezerv.lock
        flock -n 9 || { log "Копия уже идёт"; exit 0; }
        git -C "$REZERV_HOME" pull --quiet --ff-only || err "Не удалось обновить программу резерва — работаю старой версией"
        exec "$REZERV_HOME/run.sh" --obnovleno
    fi

    if [ -z "$(conf_value DISK_TOKEN)" ] || [ -z "$(conf_value PAROL)" ]; then
        err "Резерв не настроен: запустите $REZERV_HOME/install.sh"
        exit 1
    fi
    mkdir -p "$REZERV_STATE"
    chmod 700 "$REZERV_STATE"
    if ! parol_check; then
        err "Пароль копий на этом сервере не совпадает с паролем других серверов. Запустите $REZERV_HOME/install.sh и введите тот же пароль."
        exit 1
    fi

    local failed=0 hook name
    while IFS= read -r hook; do
        name="$(project_name "$hook")"
        if backup_project "$name" "$hook"; then
            log "$name: копия готова"
        else
            err "$name: копия НЕ сделана"
            failed=1
        fi
    done < <(find_hooks)

    if [ "$(conf_value KOD)" = 1 ]; then
        # shellcheck source=kod.sh
        source "$(dirname "$0")/kod.sh"
        backup_code || { err "Код репозиториев сохранён НЕ весь"; failed=1; }
    fi

    if [ -n "$(conf_value ALERT_CMD)" ]; then
        # shellcheck source=check.sh
        source "$(dirname "$0")/check.sh"
        check_all || failed=1
    fi

    exit "$failed"
}

# Файлы rezerv-dump.sh в проектах: /opt/<проект>/…/rezerv-dump.sh.
find_hooks() {
    find "$REZERV_OPT" -mindepth 2 -maxdepth 5 -type f -name rezerv-dump.sh \
        -not -path '*/vendor/*' -not -path '*/node_modules/*' -not -path "$REZERV_HOME/*" | sort
}

# Имя проекта — папка сразу под /opt: /opt/es12/deploy/rezerv-dump.sh → es12.
project_name() {
    local rest="${1#"$REZERV_OPT"/}"
    printf '%s' "${rest%%/*}"
}

# Копия одного проекта. Проект кладёт в выданную папку что есть из:
#   db.sql.gz — выгрузка базы; env — его .env; files.tar.gz — загруженные файлы.
backup_project() {
    local name="$1" hook="$2" out day base rc=0
    out="$(mktemp -d)"
    day="$(date +%F)"
    base="$REZERV_FOLDER/$name"

    if ! bash "$hook" "$out"; then
        err "$name: $hook завершился с ошибкой"
        rm -rf "$out"
        return 1
    fi
    if [ ! -s "$out/db.sql.gz" ] && [ ! -s "$out/env" ] && [ ! -s "$out/files.tar.gz" ]; then
        err "$name: $hook ничего не положил"
        rm -rf "$out"
        return 1
    fi

    check_space "$out" || { rm -rf "$out"; return 1; }
    disk_mkdir "$base/$day" || { rm -rf "$out"; return 1; }

    local part
    for part in db.sql.gz env; do
        [ -s "$out/$part" ] || continue
        if ! { encrypt_file "$out/$part" "$out/$part.enc" && disk_put "$out/$part.enc" "$base/$day/$part.enc"; }; then
            rc=1
        fi
    done

    if [ -s "$out/files.tar.gz" ]; then
        send_files "$name" "$out" || rc=1
    elif disk_has_file "$base/files.tar.gz.enc"; then
        # Проект перестал отдавать файлы — старый архив только занимал бы место.
        if disk_delete "$base/files.tar.gz.enc"; then
            rm -f "$REZERV_STATE/$name.files.sum"
            log "$name: файлов в копии больше нет — старый архив удалён с Диска"
        else
            rc=1
        fi
    fi

    rotate "$base" "$day" || rc=1
    if [ "$rc" = 0 ]; then
        mark_success "$base" || rc=1
    fi
    rm -rf "$out"
    return "$rc"
}

# Архив файлов загружаем, только если список файлов (имена, размеры, время)
# изменился: фото много, гонять их каждую ночь незачем. Хранится одна,
# последняя версия: Резерв/<проект>/files.tar.gz.enc.
send_files() {
    local name="$1" out="$2" sum state
    state="$REZERV_STATE/$name.files.sum"
    sum="$(tar -tvzf "$out/files.tar.gz" | sha256sum | cut -d' ' -f1)" || return 1
    if [ -f "$state" ] && [ "$(cat "$state")" = "$sum" ] \
        && disk_has_file "$REZERV_FOLDER/$name/files.tar.gz.enc"; then
        return 0
    fi
    encrypt_file "$out/files.tar.gz" "$out/files.tar.gz.enc" \
        && disk_put "$out/files.tar.gz.enc" "$REZERV_FOLDER/$name/files.tar.gz.enc" \
        && printf '%s\n' "$sum" > "$state"
}

# Хватит ли места на Диске под эту копию (с запасом в MIN_FREE_BYTES).
check_space() {
    local need free
    need="$(du -sb "$1" | cut -f1)"
    free="$(disk_free_bytes)" || { err "Не удалось узнать свободное место на Диске"; return 1; }
    if [ -z "$free" ] || [ "$free" -lt $((need + MIN_FREE_BYTES)) ]; then
        err "На Яндекс Диске мало места: свободно $((${free:-0} / 1048576)) МБ, нужно $((need / 1048576)) МБ и запас"
        return 1
    fi
}

# Удаляет лишние дневные папки проекта.
rotate() {
    local base="$1" today="$2" d rc=0
    while read -r d; do
        if disk_delete "$base/$d/"; then
            log "Удалена старая копия $base/$d"
        else
            rc=1
        fi
    done < <(disk_list "$base" | sed -n 's|^\([0-9-]*\)/$|\1|p' | rotation_to_delete "$today")
    return "$rc"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
    main "$@"
fi
