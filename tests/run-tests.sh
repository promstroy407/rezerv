#!/usr/bin/env bash
# Тесты резерва. Вместо Яндекс Диска — обычная папка (REZERV_LOCAL_DIR),
# вместо /opt — временная папка с выдуманными проектами.
# Запуск: tests/run-tests.sh
# Проверки — строки для eval внутри check(): переменные в одинарных кавычках
# раскрываются там, в момент проверки. Поэтому SC2016 здесь не ошибка.
# shellcheck disable=SC2016
set -uo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

export REZERV_HOME="$root"
export REZERV_CONF="$work/rezerv.env"
export REZERV_STATE="$work/state"
export REZERV_OPT="$work/opt"
export REZERV_LOCAL_DIR="$work/disk"
export REZERV_LOCAL_FREE=$((50 * 1073741824))
mkdir -p "$REZERV_STATE" "$REZERV_OPT" "$REZERV_LOCAL_DIR"

# shellcheck source=lib.sh
source "$root/lib.sh"
# shellcheck source=run.sh
source "$root/run.sh"
# shellcheck source=check.sh
source "$root/check.sh"

passed=0
failed=0
ok() { passed=$((passed + 1)); printf '  ok  %s\n' "$1"; }
fail() { failed=$((failed + 1)); printf '  ПРОВАЛ  %s\n' "$1"; }
check() { if eval "$2"; then ok "$1"; else fail "$1"; fi; }

printf 'DISK_TOKEN=test\nPAROL=очень-длинный пароль 123\n' > "$REZERV_CONF"

# Выдуманный проект: база, .env и файлы.
mkdir -p "$REZERV_OPT/sayt/deploy" "$REZERV_OPT/sayt/vendor/x" "$REZERV_OPT/bez-kopii"
cat > "$REZERV_OPT/sayt/deploy/rezerv-dump.sh" << 'HOOK'
printf 'CREATE TABLE leads;\n' | gzip > "$1/db.sql.gz"
printf 'APP_KEY=секрет\n' > "$1/env"
mkdir -p "$1/foto" && printf 'фото' > "$1/foto/1.jpg"
touch -d '2026-11-01 12:00' "$1/foto/1.jpg" "$1/foto"
tar -C "$1" -czf "$1/files.tar.gz" foto
HOOK
# Копия в vendor — чужая, её брать нельзя.
cp "$REZERV_OPT/sayt/deploy/rezerv-dump.sh" "$REZERV_OPT/sayt/vendor/x/rezerv-dump.sh"

echo "Поиск проектов"
check "находит проект по rezerv-dump.sh" '[ "$(find_hooks)" = "$REZERV_OPT/sayt/deploy/rezerv-dump.sh" ]'
check "имя проекта — папка под /opt" '[ "$(project_name "$REZERV_OPT/sayt/deploy/rezerv-dump.sh")" = sayt ]'

echo "Копия проекта"
day="$(date +%F)"
backup_project sayt "$REZERV_OPT/sayt/deploy/rezerv-dump.sh" > /dev/null 2>&1 || echo "  (копия вернула ошибку)"
d="$REZERV_LOCAL_DIR/Резерв/sayt"
check "база зашифрована и лежит в папке дня" '[ -s "$d/$day/db.sql.gz.enc" ]'
check ".env зашифрован" '[ -s "$d/$day/env.enc" ] && ! grep -q секрет "$d/$day/env.enc"'
check "база расшифровывается паролем" 'decrypt_file "$d/$day/db.sql.gz.enc" "$work/db.sql.gz" && [ "$(gzip -dc "$work/db.sql.gz")" = "CREATE TABLE leads;" ]'
check "чужой пароль не подходит" '! REZERV_CONF=/dev/null decrypt_file "$d/$day/env.enc" "$work/x" 2>/dev/null || [ "$(cat "$work/x" 2>/dev/null)" != "APP_KEY=секрет" ]'
check "файлы — одним архивом" '[ -s "$d/files.tar.gz.enc" ]'
check "отметка об успехе" '[ -s "$d/posledniy-uspeh.txt" ]'

echo "Неизменившиеся файлы не загружаются заново"
printf 'старое' > "$d/files.tar.gz.enc"
backup_project sayt "$REZERV_OPT/sayt/deploy/rezerv-dump.sh" > /dev/null 2>&1 || echo "  (копия вернула ошибку)"
check "архив файлов не перезаписан" '[ "$(cat "$d/files.tar.gz.enc")" = старое ]'

echo "Проект перестал отдавать файлы"
cp "$REZERV_OPT/sayt/deploy/rezerv-dump.sh" "$work/hook.bak"
sed -i '/foto\|files.tar.gz/d' "$REZERV_OPT/sayt/deploy/rezerv-dump.sh"
backup_project sayt "$REZERV_OPT/sayt/deploy/rezerv-dump.sh" > /dev/null 2>&1
check "старый архив файлов удалён с Диска" '[ ! -e "$d/files.tar.gz.enc" ]'
check "база по-прежнему копируется" '[ -s "$d/$day/db.sql.gz.enc" ]'
cp "$work/hook.bak" "$REZERV_OPT/sayt/deploy/rezerv-dump.sh"

echo "Сломанный проект"
printf 'exit 3\n' > "$REZERV_OPT/bez-kopii/rezerv-dump.sh"
check "ошибка проекта — ошибка копии" '! backup_project bez-kopii "$REZERV_OPT/bez-kopii/rezerv-dump.sh" 2>/dev/null'
check "без копии нет и отметки об успехе" '[ ! -e "$REZERV_LOCAL_DIR/Резерв/bez-kopii/posledniy-uspeh.txt" ]'
printf 'true\n' > "$REZERV_OPT/bez-kopii/rezerv-dump.sh"
check "пустая копия — тоже ошибка" '! backup_project bez-kopii "$REZERV_OPT/bez-kopii/rezerv-dump.sh" 2>/dev/null'

echo "Мало места на Диске"
check "не загружает, если места не хватит" '! REZERV_LOCAL_FREE=1000 backup_project sayt "$REZERV_OPT/sayt/deploy/rezerv-dump.sh" 2>/dev/null'

echo "Сколько копий хранить"
dates="$(for i in $(seq 0 400); do date -ud "2026-12-02 -$i days" +%F; done)"
deleted="$(rotation_to_delete 2026-12-02 <<< "$dates")"
# shellcheck disable=SC2034 # читается в проверках ниже через eval
kept="$(comm -23 <(sort <<< "$dates") <(sort <<< "$deleted"))"
check "последние 7 дней — все" '[ "$(grep -c "" <<< "$(grep -E "2026-(11-2[6-9]|11-30|12-0[12])" <<< "$kept")")" = 7 ]'
check "всего хранится не больше 17 копий" '[ "$(grep -c . <<< "$kept")" -le 17 ]'
check "месячная копия полугодовой давности есть (1 июля)" 'grep -qx 2026-07-01 <<< "$kept"'
check "копий старше 183 дней нет" '[ "$(sort <<< "$kept" | head -n 1)" \> 2026-06-01 ]'
check "если копии 1-го числа нет, берётся самая ранняя за месяц" '[ "$(rotation_to_delete 2026-12-02 <<< $'"'"'2026-10-03\n2026-10-05'"'"')" = 2026-10-05 ]'

echo "Удаление старых папок с Диска"
mkdir -p "$d/2025-01-01" "$d/2026-11-30"
rotate "/Резерв/sayt" "$day" > /dev/null
check "старая папка удалена" '[ ! -e "$d/2025-01-01" ]'
check "свежая осталась" '[ -d "$d/2026-11-30" ]'

echo "Сторож"
printf 'ALERT_CMD=cat > %s/pismo.txt; echo\n' "$work" >> "$REZERV_CONF"
check "всё свежее — тревоги нет" 'check_all > /dev/null 2>&1'
mkdir -p "$REZERV_LOCAL_DIR/Резерв/staryy"
date -Iseconds -d "-3 days" > "$REZERV_LOCAL_DIR/Резерв/staryy/posledniy-uspeh.txt"
check "старая копия — тревога" '! check_all > /dev/null 2>&1'
check "письмо называет проект" 'grep -q "staryy: последняя удачная копия" "$work/pismo.txt"'
mkdir -p "$REZERV_LOCAL_DIR/Резерв/pustoy"
check_all > /dev/null 2>&1
check "проект без копий — в письме" 'grep -q "pustoy: нет ни одной удачной копии" "$work/pismo.txt"'
rm -rf "$REZERV_LOCAL_DIR/Резерв/staryy" "$REZERV_LOCAL_DIR/Резерв/pustoy"
mkdir -p "$REZERV_LOCAL_DIR/Резерв/kompyuter"
date -Iseconds -d "-3 days" > "$REZERV_LOCAL_DIR/Резерв/kompyuter/posledniy-uspeh.txt"
printf '168\n' > "$REZERV_LOCAL_DIR/Резерв/kompyuter/max-chasov.txt"
check "компьютер, выключенный 3 дня, — не тревога (ему 7 дней)" 'check_all > /dev/null 2>&1'
date -Iseconds -d "-8 days" > "$REZERV_LOCAL_DIR/Резерв/kompyuter/posledniy-uspeh.txt"
check "компьютер не забирал копии 8 дней — тревога" '! check_all > /dev/null 2>&1 && grep -q "kompyuter: последняя удачная копия" "$work/pismo.txt"'
rm -rf "$REZERV_LOCAL_DIR/Резерв/kompyuter"
check "мало места — тревога" '! REZERV_LOCAL_FREE=1000 check_all > /dev/null 2>&1 && grep -q "мало места" "$work/pismo.txt"'

echo "Есть ли файл на Диске"
mkdir -p "$REZERV_LOCAL_DIR/Резерв/proba" && printf 'x' > "$REZERV_LOCAL_DIR/Резерв/proba/f.bin"
check "disk_has_file видит файл" 'disk_has_file "/Резерв/proba/f.bin" && ! disk_has_file "/Резерв/proba/net.bin"'
rm -rf "$REZERV_LOCAL_DIR/Резерв/proba"

echo "Один пароль на все серверы"
rm -f "$REZERV_LOCAL_DIR/Резерв/proverka-parolya.enc"
check "первый сервер создаёт проверочный файл" 'parol_check && [ -s "$REZERV_LOCAL_DIR/Резерв/proverka-parolya.enc" ]'
check "тот же пароль подходит" 'parol_check'
cp "$REZERV_CONF" "$work/conf.bak"
sed -i "s/^PAROL=.*/PAROL=другой пароль 456/" "$REZERV_CONF"
check "другой пароль не подходит" '! parol_check'
cp "$work/conf.bak" "$REZERV_CONF"

echo "Пути для API Диска (папка приложения)"
check "корень" '[ "$(api_path "/Резерв")" = "app:/" ] && [ "$(api_path "/Резерв/")" = "app:/" ]'
check "вложенный путь с русскими буквами и пробелом" '[ "$(api_path "/Резерв/КАК РАЗВЕРНУТЬ.txt")" = "app:/КАК РАЗВЕРНУТЬ.txt" ]'
check "папка проекта" '[ "$(api_path "/Резерв/es12/2026-12-02/")" = "app:/es12/2026-12-02" ]'

echo
echo "Прошло: $passed, провалено: $failed"
[ "$failed" = 0 ]
