#!/usr/bin/env bash
# Вход владельца на сервер по его ключу (с компьютера: ssh root@<IP>).
# Пароли по-прежнему запрещены — только ключ. Нужен там, где root по SSH был
# закрыт целиком (сервер Тендер-Радара): в веб-консоли FirstVDS не работает
# вставка, и каждую команду приходилось набирать руками.
# Запуск от root:
#   curl -fsSL https://raw.githubusercontent.com/promstroy407/rezerv/main/vhod-po-klyuchu.sh | bash
# Отключить: rm /etc/ssh/sshd_config.d/98-vladelec.conf && systemctl reload ssh
set -euo pipefail

[ "$(id -u)" = 0 ] || { echo "Запустите от root" >&2; exit 1; }

key_url=https://raw.githubusercontent.com/promstroy407/rezerv/main/klyuchi/vladelec.pub
tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
curl -fsSL "$key_url" -o "$tmp"
ssh-keygen -l -f "$tmp" > /dev/null || { echo "Ключ скачался повреждённым" >&2; exit 1; }

mkdir -p /root/.ssh
chmod 700 /root/.ssh
touch /root/.ssh/authorized_keys
chmod 600 /root/.ssh/authorized_keys
grep -qxF "$(cat "$tmp")" /root/.ssh/authorized_keys || cat "$tmp" >> /root/.ssh/authorized_keys

# Файлы sshd_config.d читаются по алфавиту, побеждает первое значение:
# 98-… раньше 99-tender-radar.conf, где стоит PermitRootLogin no.
cat > /etc/ssh/sshd_config.d/98-vladelec.conf << 'CONF'
PermitRootLogin prohibit-password
PasswordAuthentication no
KbdInteractiveAuthentication no
CONF
sshd -t
systemctl reload ssh
echo "Готово: вход по ключу владельца включён, пароли запрещены."
echo "С компьютера: ssh root@$(hostname -I | awk '{print $1}')"
