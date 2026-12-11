#!/usr/bin/env bash
clear
# deploy-to-windows.sh - копирует проект из WSL в папку Windows и печатает команды запуска.
# Зачем: агент работает в Windows с правами администратора, и пути вида \\wsl.localhost\... ему могут быть недоступны.
# Запуск (в WSL): bash scripts/deploy-to-windows.sh [/mnt/c/Users/ИмяПользователя]

set -euo pipefail

# Корень проекта считается от расположения скрипта
SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
[ -d /mnt/c/Users ] || { echo "Диск C не примонтирован (/mnt/c/Users не найден): скрипт работает только в WSL."; exit 1; }

# Домашняя папка Windows-пользователя: из аргумента, через cmd.exe или из /mnt/c/Users
WINHOME="${1:-}"
if [ -z "$WINHOME" ]; then
  # cmd.exe может отсутствовать в PATH (отключён appendWindowsPath), поэтому пробуем и полный путь
  CMD="$(command -v cmd.exe 2>/dev/null || true)"
  [ -z "$CMD" ] && [ -x /mnt/c/Windows/System32/cmd.exe ] && CMD=/mnt/c/Windows/System32/cmd.exe
  if [ -n "$CMD" ]; then
    P="$(cd /mnt/c && "$CMD" /c 'echo %USERPROFILE%' 2>/dev/null | tr -d '\r' || true)"
    [ -n "$P" ] && WINHOME="$(wslpath "$P" 2>/dev/null || true)"
  fi
fi
if [ -z "$WINHOME" ]; then
  # Запасной вариант: единственная обычная папка пользователя
  mapfile -t U < <(find /mnt/c/Users -mindepth 1 -maxdepth 1 -type d ! -name Public ! -name 'Default*' ! -name 'All Users' 2>/dev/null)
  if [ "${#U[@]}" -eq 1 ]; then
    WINHOME="${U[0]}"
  else
    echo "Не удалось определить пользователя Windows. Найдены папки:"; printf '  %s\n' "${U[@]}"
    echo "Запустите с путём: bash scripts/deploy-to-windows.sh /mnt/c/Users/ИмяПользователя"; exit 1
  fi
fi
DEST="$WINHOME/CleanS"
echo "Папка пользователя Windows: $WINHOME"
[ -w "$WINHOME" ] || { echo "Нет права записи в $WINHOME. Укажите свою папку: bash scripts/deploy-to-windows.sh /mnt/c/Users/ИмяПользователя"; exit 1; }

# Копируем только то, что нужно для запуска; .git и .env остаются в WSL
mkdir -p "$DEST"
for p in agent ui scripts Start-CleanS.cmd docker-compose.yml nginx.conf.template .env.example; do
  cp -r "$SRC/$p" "$DEST/"
done

WINDEST="$(wslpath -w "$DEST")"
echo "Скопировано в: $WINDEST"
echo
echo "1) Откройте обычный PowerShell в Windows (не в WSL) и выполните (появится запрос UAC, окно агента не закрывайте):"
echo "   powershell -NoProfile -ExecutionPolicy Bypass -File \"$WINDEST\\agent\\CleanS-Agent.ps1\""
echo
echo "2) Интерфейс: http://localhost:8787"
echo
echo "3) По желанию - контейнер с интерфейсом (после того как агент создал .env):"
echo "   cd \"$WINDEST\"; docker compose up -d   # затем http://localhost:8080"
