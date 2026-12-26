#!/usr/bin/env bash
# nginx + HTTPS для shelter.basecorp.net на VM у Google Cloud.
# Запуск на VM: sudo bash /tmp/setup-shelter.sh   (сайт уже в /var/www/shelter)
# DNS-запис shelter має вести на цю VM. Скрипт можна запускати повторно.
set -euo pipefail

DOMAIN=shelter.basecorp.net
ROOT=/var/www/shelter
SITE=/etc/nginx/sites-available/$DOMAIN
CERT=/etc/letsencrypt/live/$DOMAIN/fullchain.pem

[ "$(id -u)" -eq 0 ] || { echo "Запустіть через sudo"; exit 1; }
[ -f "$ROOT/index.html" ] || { echo "Немає $ROOT/index.html"; exit 1; }

http_block() { cat <<NGINX
server {
    listen 80;
    listen [::]:80;
    server_name $DOMAIN;
    root $ROOT;
    location /.well-known/acme-challenge/ { try_files \$uri =404; }
    location / { return 301 https://\$host\$request_uri; }
}
NGINX
}

if [ ! -f "$CERT" ]; then
  echo "== HTTP-конфіг і перевірка, що домен веде сюди"
  http_block > "$SITE"
  ln -sf "$SITE" /etc/nginx/sites-enabled/$DOMAIN
  nginx -t && systemctl reload nginx

  T=probe-$RANDOM$RANDOM
  mkdir -p "$ROOT/.well-known/acme-challenge"
  echo "$T" > "$ROOT/.well-known/acme-challenge/$T"
  GOT=$(curl -s --max-time 15 "http://$DOMAIN/.well-known/acme-challenge/$T" || true)
  rm -f "$ROOT/.well-known/acme-challenge/$T"
  if [ "$GOT" != "$T" ]; then
    echo "!! $DOMAIN ще не веде на цю VM. Змініть A-запис у Cloudflare і запустіть ще раз."
    exit 2
  fi

  echo "== Сертифікат Let's Encrypt"
  certbot certonly --webroot -w "$ROOT" -d "$DOMAIN" --non-interactive --agree-tos \
    --register-unsafely-without-email --keep-until-expiring \
    --deploy-hook "systemctl reload nginx"
fi

echo "== Повний конфіг"
{ http_block; cat <<NGINX

server {
    listen 443 ssl http2;
    listen [::]:443 ssl http2;
    server_name $DOMAIN;

    ssl_certificate     /etc/letsencrypt/live/$DOMAIN/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$DOMAIN/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;

    root $ROOT;
    index index.html;
    charset utf-8;

    gzip on;
    gzip_types text/css text/javascript application/javascript application/json image/svg+xml;

    # HTML не кешуємо: новий білд — нові хеші JS
    add_header Cache-Control "public, max-age=0, must-revalidate";
    add_header X-Content-Type-Options nosniff always;
    add_header Referrer-Policy strict-origin-when-cross-origin always;

    # файли з хешем у назві — назавжди; якщо файлу немає — 404, а не index.html
    location ~ ^/(_expo/static|assets|admin/_next/static)/ {
        try_files \$uri =404;
        add_header Cache-Control "public, max-age=31536000, immutable";
        add_header X-Content-Type-Options nosniff always;
    }

    location = /admin { return 301 /admin/; }
    location /admin/ { try_files \$uri \$uri/ /admin/index.html; }

    location ~ /\.(?!well-known) { deny all; }

    # SPA: /lobby/CODE, /game/CODE
    location / { try_files \$uri /index.html; }
}
NGINX
} > "$SITE"
ln -sf "$SITE" /etc/nginx/sites-enabled/$DOMAIN
nginx -t && systemctl reload nginx
echo "Готово: https://$DOMAIN"
