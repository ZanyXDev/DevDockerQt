#!/usr/bin/env bash
#docker compose run --rm --entrypoint /bin/bash init-setup
#docker compose --profile build run --rm --entrypoint /bin/bash init-setup


export USER_ID=$(id -u)
export GROUP_ID=$(id -g)
export XDG_RUNTIME_DIR=$XDG_RUNTIME_DIR
export DISPLAY=${DISPLAY:-:0}
export XAUTH=${XAUTHORITY:-$HOME/.Xauthority}
#xhost +local:docker >/dev/null 2>&1 || true

echo "1. Перезапуск ADB сервера на хосте..."
adb kill-server
adb -a nodaemon server start &> /dev/null &
sleep 2

echo "2. Пересоздание и запуск контейнера..."
docker compose down
docker compose up -d

echo "4. Подключение к интерактивной сессии контейнера..."
docker compose exec -it qtcreator bash

#Очистка ADB на хосте при выходе из контейнера
adb kill-server
