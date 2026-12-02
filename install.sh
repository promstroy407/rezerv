#!/usr/bin/env bash
# Установка резерва на сервер. Запускать от root:
#   git clone https://github.com/promstroy407/rezerv /opt/rezerv
#   /opt/rezerv/install.sh
# Спрашивает доступ к Яндекс Диску и пароль шифрования, проверяет их,
# записывает в /etc/rezerv/rezerv.env (права 600) и включает ночной таймер.
# Пароли вводятся скрыто и никуда, кроме этого файла, не попадают.
# Повторный запуск безопасен: можно сменить любую настройку.
set -euo pipefail

cd "$(dirname "$0")"
# shellcheck source=lib.sh
source ./lib.sh
# shellcheck source=run.sh
source ./run.sh

[ "$(id -u)" = 0 ] || { echo "Запустите от root" >&2; exit 1; }

ask() {
    local prompt="$1" default="$2" answer
    read -rp "$prompt${default:+ [$default]}: " answer
    printf '%s' "${answer:-$default}"
}

yes_no() {
    local answer
    read -rp "$1 [Д/н]: " answer
    case "$answer" in "" | д | Д | да | Да | ДА | y | Y | yes) return 0 ;; *) return 1 ;; esac
}

# Значение из .env другого проекта (без исполнения файла).
env_from() {
    [ -r "$1" ] || return 0
    sed -n "s/^$2=//p" "$1" | tail -n 1 | sed -E 's/^"(.*)"$/\1/'
}

site_env=/opt/es12/.env

echo "==> Нужные программы"
missing=()
for cmd in git curl openssl python3 flock tar gzip; do
    command -v "$cmd" > /dev/null || missing+=("$cmd")
done
if [ "${#missing[@]}" -gt 0 ]; then
    apt-get update -qq
    apt-get install -y -qq git curl openssl python3 util-linux tar gzip
fi

mkdir -p /etc/rezerv "$REZERV_STATE"
chmod 700 /etc/rezerv "$REZERV_STATE"
touch "$REZERV_CONF"
chmod 600 "$REZERV_CONF"

echo
echo "==> Яндекс Диск"
# Раньше копии шли по WebDAV с паролем приложения — он больше не нужен.
sed -i '/^DISK_LOGIN=/d; /^DISK_APP_PASSWORD=/d' "$REZERV_CONF"
if [ -z "$(conf_value DISK_TOKEN)" ] || ! yes_no "Ключ Диска уже задан. Оставить?"; then
    echo "Нужен ключ API Яндекс Диска приложения «Резерв» (доступ только к своей папке)."
    echo "Как получить — README репозитория rezerv, раздел «Ключ Яндекс Диска»."
    read -rsp "Ключ Диска (ввод не виден): " token
    echo
    token="${token//[[:space:]]/}"  # при вставке иногда прилипает пробел
    [[ "$token" =~ ^[A-Za-z0-9_.-]{20,300}$ ]] || { echo "Ключ — латиница, цифры, «_», «-», «.», без пробелов" >&2; exit 1; }
    conf_set DISK_TOKEN "$token"
fi
echo "Проверяю доступ к Диску…"
code="$(api -o /dev/null -w '%{http_code}' --max-time 60 --retry 0 "$DISK_API/")" || code=000
case "$code" in
    200) echo "Диск доступен. Свободно: $(($(disk_free_bytes) / 1048576)) МБ. Копии — в папке «Приложения/Резерв»." ;;
    401 | 403) echo "Яндекс не принял ключ. Получите новый и запустите установку ещё раз." >&2; exit 1 ;;
    *) echo "Диск не ответил (код $code). Попробуйте позже." >&2; exit 1 ;;
esac

echo
echo "==> Пароль шифрования (один на все проекты)"
if [ -n "$(conf_value PAROL)" ]; then
    echo "Пароль уже задан — оставляю."
elif [ -n "$(env_from "$site_env" BACKUP_ARCHIVE_PASSWORD)" ] \
    && yes_no "Взять пароль копий сайта es12.ru (тот, что вы записали при настройке сайта)?"; then
    conf_set PAROL "$(env_from "$site_env" BACKUP_ARCHIVE_PASSWORD)"
else
    echo "Без этого пароля копии не открыть. Запишите его на бумаге и в надёжном месте."
    echo "Не короче 12 символов. Можно фразу из нескольких слов."
    read -rsp "Пароль (ввод не виден): " parol
    echo
    read -rsp "Ещё раз: " parol2
    echo
    [ "$parol" = "$parol2" ] || { echo "Пароли не совпали — ничего не сохранено." >&2; exit 1; }
    [ "${#parol}" -ge 12 ] || { echo "Короче 12 символов — ничего не сохранено." >&2; exit 1; }
    conf_set PAROL "$parol"
fi
if ! parol_check; then
    echo "Этот пароль не подходит к копиям других серверов (на Диске уже есть копии под другим паролем)." >&2
    echo "Запустите установку ещё раз и введите тот же пароль, что на сервере сайта." >&2
    sed -i '/^PAROL=/d' "$REZERV_CONF"
    exit 1
fi
echo "Пароль совпадает с паролем других серверов."

echo
echo "==> Код всех репозиториев GitHub (нужен на одном сервере — на сервере сайта)"
if [ -d /opt/es12 ] && yes_no "Этот сервер сохраняет код всех репозиториев?"; then
    conf_set KOD 1
    owner="$(ask "Владелец репозиториев на GitHub" "$(conf_value GITHUB_OWNER)")"
    [[ "${owner:-promstroy407}" =~ ^[A-Za-z0-9-]{1,39}$ ]] || { echo "Имя на GitHub — латиница, цифры, дефис" >&2; exit 1; }
    conf_set GITHUB_OWNER "${owner:-promstroy407}"
    if [ -z "$(conf_value GITHUB_TOKEN)" ] || ! yes_no "Ключ GitHub уже задан. Оставить?"; then
        echo "Для закрытых репозиториев нужен ключ «только чтение» (Fine-grained token,"
        echo "доступ Contents: Read-only ко всем репозиториям). Enter — без ключа, только открытые."
        read -rsp "Ключ GitHub (ввод не виден): " token
        echo
        token="${token//[[:space:]]/}"  # при вставке иногда прилипает пробел
        if [ -n "$token" ]; then
            [[ "$token" =~ ^[A-Za-z0-9_]{20,255}$ ]] || { echo "Ключ — латиница, цифры и «_»" >&2; exit 1; }
            curl -fsS -o /dev/null --config <(printf 'header = "Authorization: Bearer %s"\n' "$token") \
                https://api.github.com/user || { echo "GitHub не принял ключ — ничего не сохранено." >&2; exit 1; }
            conf_set GITHUB_TOKEN "$token"
            echo "Ключ подошёл."
        fi
    fi
else
    conf_set KOD 0
fi

echo
echo "==> Сторож: письмо, если копии перестали делаться"
if [ -f /opt/es12/deploy/compose.yaml ]; then
    default_mail="$(env_from "$site_env" BACKUP_MAIL_TO)"
    [ -n "$default_mail" ] || default_mail="$(env_from "$site_env" SITE_NOTIFY_EMAIL)"
    mail_to="$(ask "Почта для писем сторожа" "$default_mail")"
    [[ "$mail_to" =~ ^[^@[:space:]\"\'\$\`]+@[^@[:space:]\"\'\$\`]+\.[A-Za-z]+$ ]] || { echo "Это не похоже на почту" >&2; exit 1; }
    conf_set ALERT_CMD "cd /opt/es12 && docker compose --env-file .env -f deploy/compose.yaml exec -T app php artisan mail:report --to=$mail_to"
else
    echo "Сторож работает на сервере сайта, здесь он не нужен."
fi

echo
echo "==> Проекты на этом сервере (файлы rezerv-dump.sh)"
projects="$(find_hooks)"
if [ -n "$projects" ]; then
    while read -r hook; do echo "  $(project_name "$hook") — $hook"; done <<< "$projects"
else
    echo "  пока ни одного: появятся сами, когда в проекте будет rezerv-dump.sh"
fi

echo
echo "==> Ночной таймер (04:15)"
cat > /etc/systemd/system/rezerv.service << UNIT
[Unit]
Description=Резервная копия на Яндекс Диск
After=network-online.target docker.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$REZERV_HOME/run.sh
UNIT
cat > /etc/systemd/system/rezerv.timer << UNIT
[Unit]
Description=Резервная копия каждую ночь

[Timer]
OnCalendar=*-*-* 04:15
RandomizedDelaySec=10m
Persistent=true

[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
systemctl enable --now rezerv.timer > /dev/null
echo "Таймер включён: $(systemctl list-timers rezerv.timer --no-legend | awk '{print $1, $2, $3}')"

echo
if yes_no "Сделать первую копию прямо сейчас?"; then
    "$REZERV_HOME/run.sh" --obnovleno && echo "Готово: копия на Диске, папка ${REZERV_FOLDER#/}." \
        || echo "Копия прошла с ошибками — пришлите этот экран."
fi
