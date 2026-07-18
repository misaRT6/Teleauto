#!/usr/bin/env bash

# ==============================================================================
# TeleMT Auto Installer v1.0
# Скрипт для автоматической установки и конфигурации TeleMT в Docker
# ==============================================================================

# Строгий режим обработки ошибок
set -eo pipefail

# Цветовая палитра для красивого вывода
NC='\033:0m'
RED='\033:0;31m'
GREEN='\033:0;32m'
YELLOW='\033:0;33m'
BLUE='\033:0;34m'
CYAN='\033:0;36m'
BOLD='\033:1m'

# Иконки для статусов
INFO="[${BLUE}i${NC}]"
SUCCESS="[${GREEN}✓${NC}]"
WARNING="[${YELLOW}!${NC}]"
ERROR="[${RED}✗${NC}]"
PROGRESS="[${CYAN}•${NC}]"

GITHUB_REPO="telemt/telemt"
CONFIG_DIR="/etc/telemt"
CONTAINER_NAME="telemt-proxy"

# --- Проверки окружения ---

# Проверка на root
if [[ $EUID -ne 0 ]]; then
   echo -e "${ERROR} Этот скрипт должен быть запущен от имени root (через sudo)."
   exit 1
fi

# Функция логирования ошибок
error_exit() {
    echo -e "\n${ERROR} ${RED}Ошибка на шаге: $1${NC}"
    exit 1
}

trap 'error_exit "Непредвиденное прерывание выполнения"' INT TERM

clear
echo -e "${CYAN}${BOLD}======================================================================"
echo -e "                       TeleMT Auto Installer                          "
echo -e "======================================================================${NC}"
echo ""

# --- Интерактивный опрос пользователя ---

# 1. Порт
read -rp "$(echo -e "${BOLD}Порт [8448]: ${NC}")" INPUT_PORT
PORT=${INPUT_PORT:-8448}

# 2. MTProto Secret
while true; do
    read -rp "$(echo -e "${BOLD}MTProto Secret (32 символа): ${NC}")" SECRET
    if [[ -z "$SECRET" ]]; then
        echo -e "${WARNING} Секрет не может быть пустым."
    elif [[ ! "$SECRET" =~ ^[a-fA-F0-9]{32}$ && ! "$SECRET" =~ ^ee[a-fA-F0-9]{32}$ ]]; then
        echo -e "${WARNING} Секрет должен быть валидной hex-строкой (32 символа, возможно с префиксом ee)."
    else
        break
    fi
done

# 3. TLS Домен
while true; do
    read -rp "$(echo -e "${BOLD}TLS домен (например, yandex.ru): ${NC}")" TLS_DOMAIN
    if [[ -z "$TLS_DOMAIN" ]]; then
        echo -e "${WARNING} TLS домен обязателен для работы маскировки."
    else
        break
    fi
done

# 4. Ad Tag
read -rp "$(echo -e "${BOLD}ad_tag (оставьте пустым, если нет): ${NC}")" AD_TAG

# 5. Secure режим
read -rp "$(echo -e "${BOLD}Включить secure режим? [y/N]: ${NC}")" INPUT_SECURE
case "$INPUT_SECURE" in
    [yY][eE][sS]|[yY]) SECURE="true" ;;
    *) SECURE="false" ;;
esac

# 6. Версия TeleMT
echo -e "${PROGRESS} Получение списка версий с GitHub..."
LATEST_TAG=$(curl -fsSL "https://api.github.com/repos/${GITHUB_REPO}/releases/latest" | grep '"tag_name":' | sed -E 's/.*"([^"]+)".*/\1/')

if [[ -z "$LATEST_TAG" ]]; then
    echo -e "${WARNING} Не удалось получить последний релиз через API. Попробуем ветку master."
    LATEST_TAG="master"
fi

read -rp "$(echo -e "${BOLD}Версия TeleMT (оставьте пустым для последней [${LATEST_TAG}]): ${NC}")" VERSION
VERSION=${VERSION:-$LATEST_TAG}

echo -e "\n${SUCCESS} Данные собраны. Начинаем установку...\n"

# --- Шаг 1: Установка Docker ---
if ! command -v docker &> /dev/null; then
    echo -e "${PROGRESS} Docker не найден. Устанавливаем..."
    apt-get update -qq || yum update -y -q
    curl -fsSL https://get.docker.com | sh > /dev/null 2>&1 || error_exit "Установка Docker через get.docker.com"
    echo -e "${SUCCESS} Docker успешно установлен."
else
    echo -e "${SUCCESS} Docker уже установлен в системе."
fi

# --- Шаг 2 & 3: Скачивание репозитория и сборка Docker-образа ---
BUILD_DIR=$(mktemp -d)
echo -e "${PROGRESS} Скачивание исходного кода TeleMT (${VERSION})..."

if [[ "$VERSION" == "master" ]]; then
    curl -fsSL "https://github.com/${GITHUB_REPO}/archive/refs/heads/master.tar.gz" | tar -xzf - -C "$BUILD_DIR" --strip-components=1 || error_exit "Скачивание ветки master"
else
    curl -fsSL "https://github.com/${GITHUB_REPO}/archive/refs/tags/${VERSION}.tar.gz" | tar -xzf - -C "$BUILD_DIR" --strip-components=1 || error_exit "Скачивание тега ${VERSION}"
fi

echo -e "${PROGRESS} Сборка Docker-образа (может занять несколько минут, так как проект на Rust)..."
cd "$BUILD_DIR"
docker build -t telemt:local . > /dev/null 2>&1 || error_exit "Сборка Docker-образа"
echo -e "${SUCCESS} Образ успешно собран."

# --- Шаг 4 & 5 & 6: Создание конфигурации ---
echo -e "${PROGRESS} Создание каталога конфигурации и файлов..."
mkdir -p "$CONFIG_DIR"

cat <<EOF > "${CONFIG_DIR}/config.toml"
# Автоматически сгенерировано TeleMT Installer
user = "${SECRET}"
tls = true
classic = false
secure = ${SECURE}
mask = true
mask_port = 443
tls_domain = "${TLS_DOMAIN}"
EOF

# Добавляем ad_tag только если он был указан
if [[ -n "$AD_TAG" ]]; then
    echo "ad_tag = \"${AD_TAG}\"" >> "${CONFIG_DIR}/config.toml"
fi

# --- Шаг 7: Удаление старого контейнера ---
if docker ps -a --format '{{.Names}}' | grep -Eq "^${CONTAINER_NAME}$"; then
    echo -e "${PROGRESS} Найдена старая версия контейнера. Перезапуск..."
    docker rm -f "$CONTAINER_NAME" > /dev/null 2>&1 || error_exit "Удаление старого контейнера"
fi

# --- Шаг 8: Запуск нового контейнера ---
echo -e "${PROGRESS} Запуск нового контейнера TeleMT..."
docker run -d \
    --name "$CONTAINER_NAME" \
    --restart always \
    --net host \
    -v "${CONFIG_DIR}/config.toml:/app/config.toml" \
    telemt:local > /dev/null || error_exit "Запуск контейнера"

# Очистка временных файлов сборки
rm -rf "$BUILD_DIR"

# --- Шаг 9: Итоговый вывод ---
clear
echo -e "${GREEN}${BOLD}======================================================================"
echo -e "                   УСТАНОВКА TeleMT ЗАВЕРШЕНА!                        "
echo -e "======================================================================${NC}"
echo ""
echo -e "${BOLD}Параметры подключения:${NC}"
echo -e "  ${CYAN}Порт:${NC}         $PORT"
echo -e "  ${CYAN}Секрет:${NC}       $SECRET"
echo -e "  ${CYAN}TLS Домен:${NC}    $TLS_DOMAIN"
if [[ -n "$AD_TAG" ]]; then
echo -e "  ${CYAN}Ad Tag:${NC}       $AD_TAG"
fi
echo -e "  ${CYAN}Secure режим:${NC} $SECURE"
echo ""
echo -e "${BOLD}Полезные команды для управления:${NC}"
echo -e "  Просмотр логов:       ${YELLOW}docker logs -f $CONTAINER_NAME${NC}"
echo -e "  Остановка прокси:     ${YELLOW}docker stop $CONTAINER_NAME${NC}"
echo -e "  Старт прокси:         ${YELLOW}docker start $CONTAINER_NAME${NC}"
echo -e "  Файл конфигурации:    ${YELLOW}${CONFIG_DIR}/config.toml${NC}"
echo ""
echo -e "${GREEN}Прокси-сервер успешно запущен на порту конфигурации хоста.${NC}"
echo -e "${BOLD}======================================================================${NC}"
