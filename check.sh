#!/usr/bin/env bash
# Сторож (подключается из run.sh на сервере с ALERT_CMD). Проверяет:
#   - у каждой папки в Резерв/ (кроме файлов) свежая отметка posledniy-uspeh.txt —
#     значит, сервер этого проекта жив и делает копии (папке kompyuter —
#     компьютеру владельца — положено 7 дней, это записано в max-chasov.txt);
#   - на Диске достаточно свободного места.
# Беда — письмо сразу. Всё в порядке — по понедельникам короткий отчёт,
# чтобы было видно, что сам сторож работает.

check_all() {
    local now free entry name stamp age limit problems=() report=()
    now="$(date +%s)"

    free="$(disk_free_bytes)"
    if [ -z "$free" ]; then
        problems+=("Не удалось узнать свободное место на Яндекс Диске.")
    elif [ "$free" -lt "$MIN_FREE_BYTES" ]; then
        problems+=("На Яндекс Диске мало места: свободно $((free / 1048576)) МБ. Освободите место или увеличьте тариф.")
    fi
    [ -n "$free" ] && report+=("Свободно на Диске: $((free / 1048576)) МБ.")

    local entries
    entries="$(disk_list "$REZERV_FOLDER")" || problems+=("Не удалось прочитать папку $REZERV_FOLDER на Диске.")
    while read -r entry; do
        [[ "$entry" == */ ]] || continue
        name="${entry%/}"
        stamp="$(disk_get "$REZERV_FOLDER/$name/posledniy-uspeh.txt" | head -n 1)"
        if [ -z "$stamp" ] || ! age=$(((now - $(date -d "$stamp" +%s)) / 3600)) 2> /dev/null; then
            problems+=("$name: нет ни одной удачной копии.")
            continue
        fi
        # Папка может сама сказать, сколько ждать: компьютер владельца бывает
        # выключен по несколько дней, ему положено 168 часов (max-chasov.txt).
        limit="$(disk_get "$REZERV_FOLDER/$name/max-chasov.txt" | head -n 1 | tr -dc '0-9')"
        limit="${limit:-$MAX_AGE_HOURS}"
        if [ "$age" -ge "$limit" ]; then
            problems+=("$name: последняя удачная копия $(date -d "$stamp" '+%d.%m.%Y %H:%M') — $age ч назад. Проверьте сервер: journalctl -u rezerv -n 100")
        else
            report+=("$name: копия $(date -d "$stamp" '+%d.%m.%Y %H:%M').")
        fi
    done <<< "$entries"

    if [ "${#problems[@]}" -gt 0 ]; then
        err "Сторож: ${problems[*]}"
        {
            echo "С резервными копиями проблема:"
            echo
            printf -- '- %s\n' "${problems[@]}"
            echo
            echo "Что в порядке:"
            printf -- '- %s\n' "${report[@]}"
        } | send_alert "Резервные копии: проблема"
        return 1
    fi

    log "Сторож: всё в порядке"
    if [ "$(date +%u)" = 1 ]; then
        {
            echo "Резервные копии в порядке."
            echo
            printf -- '- %s\n' "${report[@]}"
        } | send_alert "Резервные копии: всё в порядке"
    fi
    return 0
}

send_alert() {
    local cmd
    cmd="$(conf_value ALERT_CMD)"
    [ -n "$cmd" ] || return 0
    bash -c "$cmd \"\$1\"" _ "$1" || err "Письмо сторожа не отправилось"
}
