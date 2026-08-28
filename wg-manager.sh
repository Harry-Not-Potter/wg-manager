#!/bin/bash

# Цвета для вывода
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
NC='\033[0m'

# Проверка root прав
if [[ $EUID -ne 0 ]]; then
   echo -e "${RED}Этот скрипт нужно запускать от root${NC}"
   exit 1
fi

# Функция для определения публичного IP
get_public_ip() {
    PUBLIC_IP=$(curl -s https://api.ipify.org)
    if [[ -z "$PUBLIC_IP" ]]; then
        PUBLIC_IP=$(curl -s https://ifconfig.me)
    fi
    echo "$PUBLIC_IP"
}

# Настройки подсети WireGuard
WG_SUBNET="12.0.0.0/24"
SERVER_IP="12.0.0.1/24"
SERVER_PORT="51820"

# Файл для отслеживания клиентов
CLIENTS_FILE="/etc/wireguard/clients.txt"

# Проверяем, установлен ли WireGuard
check_wireguard_installed() {
    if [ -f "/etc/wireguard/wg0.conf" ] && [ -f "$CLIENTS_FILE" ]; then
        return 0  # Установлен
    else
        return 1  # Не установлен
    fi
}

# Функция получения следующего доступного IP
get_next_ip() {
    local max_ip=1  # Сервер использует .1, клиенты начинаются с .2
    
    if [ -f "$CLIENTS_FILE" ] && [ -s "$CLIENTS_FILE" ]; then
        while IFS=',' read -r name ip key; do
            if [ -z "$name" ] || [ -z "$ip" ]; then
                continue
            fi
            # Извлекаем последний октет IP (число перед /32)
            current=$(echo "$ip" | grep -oP '12\.0\.0\.\K\d+')
            if [ ! -z "$current" ] && [ "$current" -gt "$max_ip" ]; then
                max_ip="$current"
            fi
        done < "$CLIENTS_FILE"
    fi
    
    # Следующий IP = максимальный + 1
    echo $((max_ip + 1))
}

# Функция очистки конфига от битых блоков
clean_wg_config() {
    echo -e "${BLUE}Запуск полной очистки конфигурации...${NC}"
    
    # Сохраняем Interface секцию
    INTERFACE_SECTION=$(sed -n '/^\[Interface\]/,/^\[Peer\]/p' /etc/wireguard/wg0.conf | head -n -1)
    
    # Если нет [Peer] в конфиге, берём всё до конца
    if [ -z "$INTERFACE_SECTION" ]; then
        INTERFACE_SECTION=$(cat /etc/wireguard/wg0.conf)
    fi
    
    # Создаём новый конфиг
    echo "$INTERFACE_SECTION" > /etc/wireguard/wg0.conf
    echo "" >> /etc/wireguard/wg0.conf
    
    # Добавляем только валидных клиентов из clients.txt
    if [ -f "$CLIENTS_FILE" ] && [ -s "$CLIENTS_FILE" ]; then
        while IFS=',' read -r name ip key; do
            if [ ! -z "$name" ] && [ ! -z "$key" ] && [ ! -z "$ip" ]; then
                cat >> /etc/wireguard/wg0.conf << EOF
[Peer]
# $name
PublicKey = $key
AllowedIPs = $ip

EOF
                echo -e "${GREEN}✓ Восстановлен клиент: $name ($ip)${NC}"
            fi
        done < "$CLIENTS_FILE"
    fi
    
    chmod 600 /etc/wireguard/wg0.conf
    
    echo -e "${GREEN}Конфигурация полностью очищена и пересоздана${NC}"
    
    # Перезапускаем WireGuard
    systemctl restart wg-quick@wg0
    
    if systemctl is-active --quiet wg-quick@wg0; then
        echo -e "${GREEN}✓ WireGuard успешно перезапущен${NC}"
    else
        echo -e "${RED}✗ Ошибка запуска WireGuard${NC}"
        journalctl -u wg-quick@wg0 --no-pager -n 5
    fi
}

# Функция показа списка клиентов
show_clients() {
    echo -e "${BLUE}╔════════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${BLUE}║                    Список клиентов WireGuard                   ║${NC}"
    echo -e "${BLUE}╚════════════════════════════════════════════════════════════════╝${NC}"
    echo ""
    
    if [ ! -s "$CLIENTS_FILE" ]; then
        echo -e "${YELLOW}Нет зарегистрированных клиентов${NC}"
        return
    fi
    
    printf "${CYAN}%-4s %-20s %-20s %-30s${NC}\n" "№" "Имя" "VPN IP" "Статус"
    echo "────────────────────────────────────────────────────────────────"
    
    num=1
    while IFS=',' read -r name ip key; do
        if [ -z "$name" ]; then
            continue
        fi
        
        # Проверяем статус клиента через wg show
        if wg show wg0 2>/dev/null | grep -q "allowed ips: $ip"; then
            handshake=$(wg show wg0 2>/dev/null | grep -A3 "allowed ips: $ip" | grep "latest handshake" | awk '{$1=$2=""; print $0}' | sed 's/^[ \t]*//')
            if [ ! -z "$handshake" ]; then
                status="${GREEN}🟢 Онлайн${NC} ($handshake)"
            else
                status="${RED}🔴 Офлайн${NC}"
            fi
        else
            status="${RED}🔴 Офлайн${NC}"
        fi
        
        printf "%-4s %-20s %-20s %b\n" "$num" "$name" "$ip" "$status"
        num=$((num + 1))
    done < "$CLIENTS_FILE"
    
    echo ""
    echo -e "${YELLOW}Всего клиентов: $((num - 1))${NC}"
}

# Функция генерации JSON конфигурации для Nekoray/Nekobox
generate_nekoray_json() {
    local name="$1"
    local ip="$2"
    local client_conf="/etc/wireguard/clients/${name}.conf"
    
    if [ ! -f "$client_conf" ]; then
        echo -e "${RED}Конфигурационный файл не найден${NC}"
        return 1
    fi
    
    # Извлекаем данные из конфигурационного файла клиента
    local private_key=$(grep "PrivateKey" "$client_conf" | awk '{print $3}')
    local address=$(grep "Address" "$client_conf" | awk '{print $3}')  # Не убираем /32
    local public_key=$(grep "PublicKey" "$client_conf" | awk '{print $3}')
    local endpoint=$(grep "Endpoint" "$client_conf" | awk '{print $3}')
    local server_ip=$(echo "$endpoint" | cut -d':' -f1)
    local server_port=$(echo "$endpoint" | cut -d':' -f2)
    
    # Создаём JSON для Nekoray/Nekobox
    cat << EOF
{
    "interface_name": "${name}",
    "local_address": [
        "${address}"
    ],
    "mtu": 1420,
    "peer_public_key": "${public_key}",
    "private_key": "${private_key}",
    "server": "${server_ip}",
    "server_port": ${server_port},
    "system_interface": false,
    "tag": "proxy",
    "type": "wireguard"
}
EOF
}

# Функция показа детальной информации о клиенте
show_client_details() {
    if [ ! -s "$CLIENTS_FILE" ]; then
        echo -e "${RED}Нет зарегистрированных клиентов${NC}"
        return
    fi
    
    echo -e "${YELLOW}Выберите клиента для просмотра детальной информации:${NC}"
    echo ""
    
    # Показываем список клиентов с номерами
    num=1
    declare -a client_names
    while IFS=',' read -r name ip key; do
        if [ -z "$name" ]; then
            continue
        fi
        echo "$num) $name ($ip)"
        client_names[$num]=$name
        num=$((num + 1))
    done < "$CLIENTS_FILE"
    
    echo ""
    echo -e "${YELLOW}Введите номер клиента:${NC}"
    read -r choice
    
    if [[ "$choice" =~ ^[0-9]+$ ]] && [ ! -z "${client_names[$choice]}" ]; then
        name="${client_names[$choice]}"
        ip=$(grep "^${name}," "$CLIENTS_FILE" | cut -d',' -f2)
        key=$(grep "^${name}," "$CLIENTS_FILE" | cut -d',' -f3)
        
        while true; do
            clear
            echo -e "${BLUE}╔════════════════════════════════════════════════════════════════╗${NC}"
            echo -e "${BLUE}║                  Детальная информация о клиенте                ║${NC}"
            echo -e "${BLUE}╚════════════════════════════════════════════════════════════════╝${NC}"
            echo ""
            echo -e "${CYAN}Основная информация:${NC}"
            echo -e "  Имя клиента:    ${GREEN}$name${NC}"
            echo -e "  VPN IP:         ${GREEN}$ip${NC}"
            echo -e "  Публичный ключ: ${GREEN}$key${NC}"
            
            echo ""
            echo -e "${CYAN}Статус подключения:${NC}"
            if wg show wg0 2>/dev/null | grep -q "allowed ips: $ip"; then
                echo -e "  ${GREEN}Клиент присутствует в конфигурации${NC}"
                
                endpoint=$(wg show wg0 2>/dev/null | grep -A2 "allowed ips: $ip" | grep "endpoint:" | awk '{print $2}')
                handshake=$(wg show wg0 2>/dev/null | grep -A3 "allowed ips: $ip" | grep "latest handshake:" | awk '{$1=$2=""; print $0}' | sed 's/^[ \t]*//')
                transfer=$(wg show wg0 2>/dev/null | grep -A4 "allowed ips: $ip" | grep "transfer:" | awk '{print $2, $3, "received,", $5, $6, "sent"}')
                
                if [ ! -z "$endpoint" ]; then
                    echo -e "  Реальный IP:    ${GREEN}$endpoint${NC}"
                fi
                if [ ! -z "$handshake" ]; then
                    echo -e "  Посл. handshake: ${GREEN}$handshake${NC}"
                fi
                if [ ! -z "$transfer" ]; then
                    echo -e "  Трафик:         ${GREEN}$transfer${NC}"
                fi
            else
                echo -e "  ${RED}Клиент отсутствует в активной конфигурации${NC}"
            fi
            
            echo ""
            echo -e "${CYAN}Конфигурационный файл:${NC}"
            echo -e "  ${GREEN}/etc/wireguard/clients/${name}.conf${NC}"
            
            echo ""
            echo -e "${BLUE}────────────────────────────────────────────────────────────────${NC}"
            echo -e "${YELLOW}Выберите действие:${NC}"
            echo "1) Показать конфигурационный файл (WireGuard)"
            echo "2) Показать конфигурацию для Nekoray/Nekobox (JSON)"
            echo "3) Показать QR-код"
            echo "4) Скопировать конфиг в буфер обмена (нужен xclip)"
            echo "5) Скопировать JSON конфигурацию в буфер обмена (нужен xclip)"
            echo "6) Сохранить JSON конфигурацию в файл"
            echo "7) Вернуться в главное меню"
            echo ""
            echo -e "${YELLOW}Ваш выбор:${NC}"
            read -r detail_choice
            
            case $detail_choice in
                1)
                    echo ""
                    echo -e "${GREEN}=== Содержимое конфигурационного файла (WireGuard) ===${NC}"
                    echo ""
                    if [ -f "/etc/wireguard/clients/${name}.conf" ]; then
                        cat "/etc/wireguard/clients/${name}.conf"
                    else
                        echo -e "${RED}Конфигурационный файл не найден${NC}"
                    fi
                    echo ""
                    echo -e "${BLUE}Нажмите Enter для продолжения...${NC}"
                    read -r
                    ;;
                2)
                    echo ""
                    echo -e "${GREEN}=== Конфигурация для Nekoray/Nekobox (JSON) ===${NC}"
                    echo ""
                    if [ -f "/etc/wireguard/clients/${name}.conf" ]; then
                        generate_nekoray_json "$name" "$ip"
                    else
                        echo -e "${RED}Конфигурационный файл не найден${NC}"
                    fi
                    echo ""
                    echo -e "${BLUE}Нажмите Enter для продолжения...${NC}"
                    read -r
                    ;;
                3)
                    echo ""
                    echo -e "${GREEN}=== QR-код для клиента: $name ===${NC}"
                    echo ""
                    if [ -f "/etc/wireguard/clients/${name}.conf" ]; then
                        qrencode -t ansiutf8 < "/etc/wireguard/clients/${name}.conf"
                    else
                        echo -e "${RED}Конфигурационный файл не найден${NC}"
                    fi
                    echo ""
                    echo -e "${BLUE}Нажмите Enter для продолжения...${NC}"
                    read -r
                    ;;
                4)
                    if command -v xclip &> /dev/null; then
                        cat "/etc/wireguard/clients/${name}.conf" | xclip -selection clipboard
                        echo -e "${GREEN}WireGuard конфигурация скопирована в буфер обмена!${NC}"
                    else
                        echo -e "${RED}xclip не установлен. Установите: apt install xclip${NC}"
                    fi
                    sleep 2
                    ;;
                5)
                    if command -v xclip &> /dev/null; then
                        generate_nekoray_json "$name" "$ip" | xclip -selection clipboard
                        echo -e "${GREEN}JSON конфигурация скопирована в буфер обмена!${NC}"
                    else
                        echo -e "${RED}xclip не установлен. Установите: apt install xclip${NC}"
                    fi
                    sleep 2
                    ;;
                6)
                    json_file="/etc/wireguard/clients/${name}_nekoray.json"
                    generate_nekoray_json "$name" "$ip" > "$json_file"
                    if [ $? -eq 0 ]; then
                        echo -e "${GREEN}JSON конфигурация сохранена в: ${json_file}${NC}"
                    else
                        echo -e "${RED}Ошибка при сохранении JSON конфигурации${NC}"
                    fi
                    sleep 2
                    ;;
                7)
                    return
                    ;;
                *)
                    echo -e "${RED}Неверный выбор${NC}"
                    sleep 1
                    ;;
            esac
        done
    else
        echo -e "${RED}Неверный номер клиента${NC}"
        sleep 2
    fi
}

# Функция добавления клиента
add_client() {
    # Проверяем, запущен ли WireGuard
    if ! systemctl is-active --quiet wg-quick@wg0; then
        echo -e "${RED}WireGuard не запущен!${NC}"
        echo -e "${YELLOW}Попытка запуска...${NC}"
        systemctl start wg-quick@wg0
        if ! systemctl is-active --quiet wg-quick@wg0; then
            echo -e "${RED}Не удалось запустить WireGuard. Выполните очистку конфига (пункт 8)${NC}"
            return
        fi
    fi
    
    # Получаем публичный IP и ключ сервера
    SERVER_PUBLIC_KEY=$(wg show wg0 public-key 2>/dev/null)
    if [ -z "$SERVER_PUBLIC_KEY" ]; then
        echo -e "${RED}Не удалось получить ключ сервера${NC}"
        return
    fi
    
    PUBLIC_IP=$(get_public_ip)
    
    local CLIENT_NUM=$(get_next_ip)
    local CLIENT_NAME="client${CLIENT_NUM}"
    local CLIENT_IP="12.0.0.${CLIENT_NUM}/32"
    
    echo -e "${YELLOW}Введите имя клиента (по умолчанию: $CLIENT_NAME):${NC}"
    read -r input_name
    if [ ! -z "$input_name" ]; then
        CLIENT_NAME="$input_name"
    fi
    
    # Проверка на существование клиента
    if grep -q "^${CLIENT_NAME}," "$CLIENTS_FILE" 2>/dev/null; then
        echo -e "${RED}Клиент с именем ${CLIENT_NAME} уже существует!${NC}"
        return
    fi
    
    # Генерация ключей клиента
    CLIENT_PRIVATE_KEY=$(wg genkey)
    CLIENT_PUBLIC_KEY=$(echo "$CLIENT_PRIVATE_KEY" | wg pubkey)
    
    echo -e "${BLUE}Создаём клиента ${CLIENT_NAME}...${NC}"
    
    # Добавляем клиента "на лету" через wg set
    wg set wg0 peer "$CLIENT_PUBLIC_KEY" allowed-ips "$CLIENT_IP" 2>/dev/null
    
    if [ $? -eq 0 ]; then
        echo -e "${GREEN}✓ Клиент добавлен в активную конфигурацию${NC}"
    else
        echo -e "${RED}✗ Ошибка добавления клиента в активную конфигурацию${NC}"
        return
    fi
    
    # Добавление клиента в конфиг сервера для сохранения
    cat >> /etc/wireguard/wg0.conf << EOF

[Peer]
# $CLIENT_NAME
PublicKey = $CLIENT_PUBLIC_KEY
AllowedIPs = $CLIENT_IP
EOF

    # Создание директории для клиентов если её нет
    mkdir -p /etc/wireguard/clients
    
    # Создание конфигурации клиента
    cat > /etc/wireguard/clients/${CLIENT_NAME}.conf << EOF
[Interface]
PrivateKey = $CLIENT_PRIVATE_KEY
Address = $CLIENT_IP
DNS = 8.8.8.8, 1.1.1.1

[Peer]
PublicKey = $SERVER_PUBLIC_KEY
Endpoint = $PUBLIC_IP:$SERVER_PORT
AllowedIPs = 0.0.0.0/0, ::/0
PersistentKeepalive = 25
EOF

    # Сохранение информации о клиенте
    echo "${CLIENT_NAME},${CLIENT_IP},${CLIENT_PUBLIC_KEY}" >> "$CLIENTS_FILE"
    
    echo ""
    echo -e "${GREEN}=== Клиент ${CLIENT_NAME} успешно создан! ===${NC}"
    echo -e "${GREEN}IP клиента: ${CLIENT_IP}${NC}"
    echo -e "${GREEN}Конфигурация сохранена: /etc/wireguard/clients/${CLIENT_NAME}.conf${NC}"
    echo ""
    echo -e "${GREEN}QR-код для подключения:${NC}"
    qrencode -t ansiutf8 < /etc/wireguard/clients/${CLIENT_NAME}.conf
}

# Функция удаления клиента
remove_client() {
    if [ ! -s "$CLIENTS_FILE" ]; then
        echo -e "${RED}Нет зарегистрированных клиентов${NC}"
        return
    fi
    
    echo -e "${YELLOW}Выберите клиента для удаления:${NC}"
    echo ""
    
    # Показываем список клиентов с номерами
    num=1
    declare -a client_names
    declare -a client_keys
    while IFS=',' read -r name ip key; do
        if [ -z "$name" ]; then
            continue
        fi
        echo "$num) $name ($ip)"
        client_names[$num]=$name
        client_keys[$num]=$key
        num=$((num + 1))
    done < "$CLIENTS_FILE"
    
    echo ""
    echo -e "${YELLOW}Введите номер клиента для удаления (или 'all' для удаления всех):${NC}"
    read -r choice
    
    if [ "$choice" = "all" ]; then
        echo -e "${RED}⚠ ВНИМАНИЕ! Вы собираетесь удалить ВСЕХ клиентов!${NC}"
        echo -e "${RED}Это действие нельзя отменить.${NC}"
        echo -e "${YELLOW}Для подтверждения введите 'DELETE ALL':${NC}"
        read -r confirm
        
        if [ "$confirm" = "DELETE ALL" ]; then
            # Удаляем всех клиентов через wg set
            while IFS=',' read -r name ip key; do
                if [ -z "$name" ] || [ -z "$key" ]; then
                    continue
                fi
                wg set wg0 peer "$key" remove 2>/dev/null
                rm -f /etc/wireguard/clients/${name}.conf
                rm -f /etc/wireguard/clients/${name}_nekoray.json
            done < "$CLIENTS_FILE"
            
            # Очищаем файл клиентов
            > "$CLIENTS_FILE"
            
            # Вызываем полную очистку конфига
            clean_wg_config
            
            echo -e "${GREEN}Все клиенты успешно удалены${NC}"
        else
            echo -e "${YELLOW}Операция отменена${NC}"
        fi
    elif [[ "$choice" =~ ^[0-9]+$ ]] && [ ! -z "${client_names[$choice]}" ]; then
        name="${client_names[$choice]}"
        key="${client_keys[$choice]}"
        ip=$(grep "^${name}," "$CLIENTS_FILE" | cut -d',' -f2)
        
        echo -e "${RED}Вы уверены, что хотите удалить клиента ${name} (${ip})?${NC}"
        echo -e "${YELLOW}Для подтверждения введите 'yes':${NC}"
        read -r confirm
        
        if [ "$confirm" = "yes" ]; then
            # Удаляем peer через wg set (без перезапуска сервиса)
            if [ ! -z "$key" ]; then
                wg set wg0 peer "$key" remove 2>/dev/null
                echo -e "${BLUE}Клиент удалён из активной конфигурации${NC}"
            fi
            
            # Удаление файлов клиента
            rm -f /etc/wireguard/clients/${name}.conf
            rm -f /etc/wireguard/clients/${name}_nekoray.json
            
            # Удаление из списка clients.txt
            sed -i "/^${name},/d" "$CLIENTS_FILE"
            
            # Очищаем конфиг от битых блоков
            clean_wg_config
            
            echo -e "${GREEN}Клиент ${name} успешно удалён${NC}"
        else
            echo -e "${YELLOW}Операция отменена${NC}"
        fi
    else
        echo -e "${RED}Неверный выбор${NC}"
    fi
}

# Функция переименования клиента
rename_client() {
    if [ ! -s "$CLIENTS_FILE" ]; then
        echo -e "${RED}Нет зарегистрированных клиентов${NC}"
        return
    fi
    
    echo -e "${YELLOW}Выберите клиента для переименования:${NC}"
    echo ""
    
    # Показываем список клиентов с номерами
    num=1
    declare -a client_names
    declare -a client_ips
    declare -a client_keys
    while IFS=',' read -r name ip key; do
        if [ -z "$name" ]; then
            continue
        fi
        echo "$num) $name ($ip)"
        client_names[$num]=$name
        client_ips[$num]=$ip
        client_keys[$num]=$key
        num=$((num + 1))
    done < "$CLIENTS_FILE"
    
    echo ""
    echo -e "${YELLOW}Введите номер клиента для переименования:${NC}"
    read -r choice
    
    if [[ "$choice" =~ ^[0-9]+$ ]] && [ ! -z "${client_names[$choice]}" ]; then
        old_name="${client_names[$choice]}"
        old_ip="${client_ips[$choice]}"
        old_key="${client_keys[$choice]}"
        
        echo -e "${YELLOW}Текущее имя: ${GREEN}$old_name${NC}"
        echo -e "${YELLOW}Введите новое имя:${NC}"
        read -r new_name
        
        if [ -z "$new_name" ]; then
            echo -e "${RED}Имя не может быть пустым${NC}"
            return
        fi
        
        # Проверка на существование нового имени
        if grep -q "^${new_name}," "$CLIENTS_FILE" 2>/dev/null; then
            echo -e "${RED}Клиент с именем ${new_name} уже существует!${NC}"
            return
        fi
        
        echo -e "${BLUE}Переименовываем клиента ${old_name} -> ${new_name}...${NC}"
        
        # 1. Обновляем комментарий в конфиге сервера
        sed -i "s/# $old_name/# $new_name/" /etc/wireguard/wg0.conf
        
        # 2. Переименовываем файл конфигурации клиента
        if [ -f "/etc/wireguard/clients/${old_name}.conf" ]; then
            mv "/etc/wireguard/clients/${old_name}.conf" "/etc/wireguard/clients/${new_name}.conf"
        fi
        
        # 3. Переименовываем JSON файл если существует
        if [ -f "/etc/wireguard/clients/${old_name}_nekoray.json" ]; then
            mv "/etc/wireguard/clients/${old_name}_nekoray.json" "/etc/wireguard/clients/${new_name}_nekoray.json"
            # Обновляем interface_name в JSON файле
            sed -i "s/\"interface_name\": \"${old_name}\"/\"interface_name\": \"${new_name}\"/" "/etc/wireguard/clients/${new_name}_nekoray.json"
        fi
        
        # 4. Обновляем запись в clients.txt
        sed -i "s/^${old_name},/${new_name},/" "$CLIENTS_FILE"
        
        echo -e "${GREEN}Клиент успешно переименован!${NC}"
        echo -e "${GREEN}Старое имя: ${RED}$old_name${NC}"
        echo -e "${GREEN}Новое имя: ${GREEN}$new_name${NC}"
        echo -e "${GREEN}IP адрес: ${GREEN}$old_ip${NC}"
        
    else
        echo -e "${RED}Неверный номер клиента${NC}"
    fi
}

# Функция проверки конфигурации
check_config() {
    echo -e "${BLUE}=== Проверка конфигурации WireGuard ===${NC}"
    echo ""
    
    # Проверяем IP форвардинг
    echo -e "${CYAN}1. IP форвардинг:${NC}"
    if [ "$(cat /proc/sys/net/ipv4/ip_forward)" = "1" ]; then
        echo -e "   ${GREEN}✓ IPv4 форвардинг включен${NC}"
    else
        echo -e "   ${RED}✗ IPv4 форвардинг выключен${NC}"
        echo -e "   ${YELLOW}Выполните: echo 1 > /proc/sys/net/ipv4/ip_forward${NC}"
    fi
    
    # Проверяем статус сервиса
    echo ""
    echo -e "${CYAN}2. Статус сервиса:${NC}"
    if systemctl is-active --quiet wg-quick@wg0; then
        echo -e "   ${GREEN}✓ Сервис активен${NC}"
    else
        echo -e "   ${RED}✗ Сервис не активен${NC}"
    fi
    
    # Проверяем порт
    echo ""
    echo -e "${CYAN}3. Прослушивание порта ${SERVER_PORT}:${NC}"
    if ss -ulpn | grep -q ":${SERVER_PORT}"; then
        echo -e "   ${GREEN}✓ Порт ${SERVER_PORT} прослушивается${NC}"
    else
        echo -e "   ${RED}✗ Порт ${SERVER_PORT} не прослушивается${NC}"
    fi
    
    # Проверяем правила iptables
    echo ""
    echo -e "${CYAN}4. Правила iptables:${NC}"
    if iptables -t nat -L POSTROUTING | grep -q "MASQUERADE"; then
        echo -e "   ${GREEN}✓ NAT/MASQUERADE настроен${NC}"
    else
        echo -e "   ${RED}✗ NAT не настроен${NC}"
    fi
    
    # Проверяем конфигурационный файл
    echo ""
    echo -e "${CYAN}5. Валидация конфигурации:${NC}"
    if wg-quick strip wg0 > /dev/null 2>&1; then
        echo -e "   ${GREEN}✓ Конфигурация валидна${NC}"
    else
        echo -e "   ${RED}✗ Ошибка в конфигурации${NC}"
        echo -e "   ${YELLOW}Рекомендуется выполнить очистку конфига (пункт 8)${NC}"
    fi
    
    # Общая информация
    echo ""
    echo -e "${CYAN}6. Текущие подключения:${NC}"
    PEER_COUNT=$(wg show wg0 2>/dev/null | grep -c "peer:")
    echo -e "   Активных пиров: ${GREEN}${PEER_COUNT}${NC}"
    
    # Проверка на битые блоки
    echo ""
    echo -e "${CYAN}7. Проверка целостности конфига:${NC}"
    EMPTY_PEERS=$(grep -c "^\[Peer\]$" /etc/wireguard/wg0.conf 2>/dev/null)
    VALID_PEERS=$(grep -c "PublicKey" /etc/wireguard/wg0.conf 2>/dev/null)
    if [ "$EMPTY_PEERS" -eq "$VALID_PEERS" ]; then
        echo -e "   ${GREEN}✓ Конфиг не содержит битых блоков${NC}"
    else
        echo -e "   ${RED}✗ Обнаружены битые блоки [Peer]!${NC}"
        echo -e "   ${YELLOW}Всего [Peer]: $EMPTY_PEERS, с ключами: $VALID_PEERS${NC}"
        echo -e "   ${YELLOW}Рекомендуется выполнить очистку конфига (пункт 8)${NC}"
    fi
}

# Главное меню
show_menu() {
    clear
    echo -e "${BLUE}╔════════════════════════════════════════════════════════════════╗${NC}"
    echo -e "${BLUE}║              Управление WireGuard VPN Сервером                 ║${NC}"
    echo -e "${BLUE}╠════════════════════════════════════════════════════════════════╣${NC}"
    echo -e "${BLUE}║${NC} Подсеть: ${GREEN}${WG_SUBNET}${NC}    Сервер: ${GREEN}${SERVER_IP}${NC}    Порт: ${GREEN}${SERVER_PORT}${NC}     ${BLUE}║${NC}"
    echo -e "${BLUE}╚════════════════════════════════════════════════════════════════╝${NC}"
    echo ""
    echo -e "${CYAN}1)${NC} 📋 Показать список клиентов"
    echo -e "${CYAN}2)${NC} ➕ Добавить нового клиента"
    echo -e "${CYAN}3)${NC} ➖ Удалить клиента"
    echo -e "${CYAN}4)${NC} ✏️  Переименовать клиента"
    echo -e "${CYAN}5)${NC} 📊 Детальная информация о клиенте"
    echo -e "${CYAN}6)${NC} 📈 Показать статус WireGuard"
    echo -e "${CYAN}7)${NC} 🔧 Проверить конфигурацию"
    echo -e "${CYAN}8)${NC} 🧹 Очистить конфигурацию (удалить битые блоки)"
    echo -e "${CYAN}9)${NC} 🚪 Выйти"
    echo ""
    echo -e "${YELLOW}Выберите действие [1-9]:${NC}"
}

# Основная логика
main() {
    # Проверяем, установлен ли уже WireGuard
    if check_wireguard_installed; then
        # WireGuard установлен, показываем меню
        while true; do
            show_menu
            read -r choice
            
            case $choice in
                1) 
                    show_clients
                    echo ""
                    echo -e "${BLUE}Нажмите Enter для продолжения...${NC}"
                    read -r
                    ;;
                2) 
                    add_client
                    echo ""
                    echo -e "${BLUE}Нажмите Enter для продолжения...${NC}"
                    read -r
                    ;;
                3) 
                    remove_client
                    echo ""
                    echo -e "${BLUE}Нажмите Enter для продолжения...${NC}"
                    read -r
                    ;;
                4) 
                    rename_client
                    echo ""
                    echo -e "${BLUE}Нажмите Enter для продолжения...${NC}"
                    read -r
                    ;;
                5) 
                    show_client_details
                    ;;
                6) 
                    clear
                    echo -e "${GREEN}=== Статус WireGuard ===${NC}"
                    echo ""
                    if systemctl is-active --quiet wg-quick@wg0; then
                        wg show
                    else
                        echo -e "${RED}WireGuard не запущен${NC}"
                    fi
                    echo ""
                    echo -e "${BLUE}Нажмите Enter для продолжения...${NC}"
                    read -r
                    ;;
                7) 
                    check_config
                    echo ""
                    echo -e "${BLUE}Нажмите Enter для продолжения...${NC}"
                    read -r
                    ;;
                8) 
                    clean_wg_config
                    echo ""
                    echo -e "${BLUE}Нажмите Enter для продолжения...${NC}"
                    read -r
                    ;;
                9) 
                    echo -e "${GREEN}До свидания!${NC}"
                    exit 0 
                    ;;
                *) 
                    echo -e "${RED}Неверный выбор. Попробуйте снова.${NC}"
                    sleep 1
                    ;;
            esac
        done
    else
        # WireGuard не установлен, выполняем установку
        clear
        echo -e "${GREEN}╔════════════════════════════════════════════════════════════════╗${NC}"
        echo -e "${GREEN}║           Установка WireGuard VPN Сервера                      ║${NC}"
        echo -e "${GREEN}╚════════════════════════════════════════════════════════════════╝${NC}"
        echo ""
        
        # Обновление системы и установка WireGuard
        echo -e "${BLUE}[1/5] Обновление системы и установка пакетов...${NC}"
        apt update && apt upgrade -y
        apt install -y wireguard wireguard-tools qrencode iptables curl

        # Включаем IP форвардинг
        echo -e "${BLUE}[2/5] Настройка IP форвардинга...${NC}"
        if ! grep -q "net.ipv4.ip_forward=1" /etc/sysctl.conf; then
            echo 'net.ipv4.ip_forward=1' >> /etc/sysctl.conf
        fi
        if ! grep -q "net.ipv6.conf.all.forwarding=1" /etc/sysctl.conf; then
            echo 'net.ipv6.conf.all.forwarding=1' >> /etc/sysctl.conf
        fi
        sysctl -p

        # Генерация ключей сервера
        echo -e "${BLUE}[3/5] Генерация ключей сервера...${NC}"
        SERVER_PRIVATE_KEY=$(wg genkey)
        SERVER_PUBLIC_KEY=$(echo "$SERVER_PRIVATE_KEY" | wg pubkey)

        # Определяем публичный IP и сетевой интерфейс
        PUBLIC_IP=$(get_public_ip)
        INTERFACE=$(ip route | grep default | awk '{print $5}')

        echo -e "${GREEN}Публичный IP сервера: $PUBLIC_IP${NC}"
        echo -e "${GREEN}Сетевой интерфейс: $INTERFACE${NC}"

        # Создание конфигурации сервера
        echo -e "${BLUE}[4/5] Создание конфигурации сервера...${NC}"
        cat > /etc/wireguard/wg0.conf << EOF
[Interface]
Address = $SERVER_IP
ListenPort = $SERVER_PORT
PrivateKey = $SERVER_PRIVATE_KEY
PostUp = iptables -A FORWARD -i wg0 -j ACCEPT; iptables -A FORWARD -o wg0 -j ACCEPT; iptables -t nat -A POSTROUTING -o $INTERFACE -j MASQUERADE
PostDown = iptables -D FORWARD -i wg0 -j ACCEPT; iptables -D FORWARD -o wg0 -j ACCEPT; iptables -t nat -D POSTROUTING -o $INTERFACE -j MASQUERADE

EOF

        # Создание директории для клиентов
        mkdir -p /etc/wireguard/clients
        
        # Инициализация файла клиентов
        touch "$CLIENTS_FILE"

        # Установка прав на конфиги
        chmod 600 /etc/wireguard/wg0.conf
        chmod 700 /etc/wireguard/clients

        # Запуск WireGuard
        echo -e "${BLUE}[5/5] Запуск WireGuard...${NC}"
        systemctl enable wg-quick@wg0
        systemctl start wg-quick@wg0

        echo ""
        echo -e "${GREEN}=== Сервер успешно установлен! ===${NC}"
        echo -e "${GREEN}Подсеть: ${WG_SUBNET}${NC}"
        echo -e "${GREEN}IP сервера: ${SERVER_IP}${NC}"
        echo ""

        # Создаём первого клиента
        echo -e "${YELLOW}Создаём первого клиента...${NC}"
        add_client

        echo ""
        echo -e "${GREEN}=== Установка завершена! ===${NC}"
        echo -e "${GREEN}Для управления клиентами запускайте: sudo $0${NC}"
        echo ""
        echo -e "${BLUE}Нажмите Enter для продолжения...${NC}"
        read -r
        
        # Показываем меню
        main
    fi
}

# Запуск основной функции
main