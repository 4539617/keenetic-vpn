#!/bin/sh
# Выполняется entrypoint'ом nginx при старте контейнера vpn-files.
# Делает из шаблона /opt/install.sh.tpl готовый /install.sh с адресами этого сервера.
set -e

: "${SERVER_PUBLIC_IP:?SERVER_PUBLIC_IP is not set}"
API_PORT="${API_PORT:-8443}"
GATEWAY_PORT="${GATEWAY_PORT:-56000}"
RELAY_PORT="${RELAY_PORT:-56004}"
FILES_PORT="${FILES_PORT:-8080}"

sed -e "s|@SERVER_IP@|${SERVER_PUBLIC_IP}|g" \
    -e "s|@API_PORT@|${API_PORT}|g" \
    -e "s|@GATEWAY_PORT@|${GATEWAY_PORT}|g" \
    -e "s|@RELAY_PORT@|${RELAY_PORT}|g" \
    -e "s|@FILES_PORT@|${FILES_PORT}|g" \
    /opt/install.sh.tpl > /usr/share/nginx/html/install.sh

echo "40-gen-install: /install.sh generated for ${SERVER_PUBLIC_IP}"
