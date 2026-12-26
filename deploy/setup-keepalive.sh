#!/usr/bin/env bash
# Щоденний запит до Supabase: безкоштовний проєкт зупиняється після тижня без активності.
# Запуск на VM: sudo bash /tmp/setup-shelter-keepalive.sh <SUPABASE_URL> <SUPABASE_ANON_KEY>
# Перевірка: systemctl list-timers shelter-keepalive.timer; journalctl -u shelter-keepalive
set -euo pipefail
[ "$(id -u)" -eq 0 ] || { echo "Запустіть через sudo"; exit 1; }
URL=${1:?SUPABASE_URL}; KEY=${2:?SUPABASE_ANON_KEY}

cat > /etc/systemd/system/shelter-keepalive.service <<UNIT
[Unit]
Description=Shelter: daily query to Supabase
Wants=network-online.target
After=network-online.target

[Service]
Type=oneshot
DynamicUser=yes
ExecStart=/usr/bin/curl -sS --fail --max-time 30 --retry 5 --retry-delay 60 --retry-all-errors -w "\\\\nHTTP %%{http_code}\\\\n" -H "apikey: $KEY" "$URL/rest/v1/catastrophes?select=id&limit=1"
UNIT

cat > /etc/systemd/system/shelter-keepalive.timer <<UNIT
[Unit]
Description=Shelter: daily query to Supabase

[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true

[Install]
WantedBy=timers.target
UNIT

systemctl daemon-reload
systemctl enable --now shelter-keepalive.timer
systemctl start shelter-keepalive.service
journalctl -u shelter-keepalive.service -n 6 --no-pager -o cat
systemctl list-timers shelter-keepalive.timer --no-pager | head -2
