#!/bin/bash
export LC_ALL=C

# 1. Проверка прав суперпользователя
if [ "$EUID" -ne 0 ]; then
    echo "Ошибка: скрипт требует прав суперпользователя для управления кэшем и cgroups."
    echo "Запустите так: sudo $0 $*"
    exit 1
fi

# 2. Проверка аргумента с именем или ID контейнера
if [ -z "$1" ]; then
    echo "Ошибка: не указан ID или имя контейнера!"
    echo "Использование: sudo $0 <имя_или_ID_контейнера>"
    exit 1
fi

CONTAINER="$1"
LOG_TAG="docker-temp-guard"

log_event() {
    local level="$1"
    local msg="$2"
    echo -e "\n[$(date +%H:%M:%S)] $msg"
    logger -t "$LOG_TAG" -p "user.$level" "$msg"
}

# Получаем полный ID контейнера (единожды при старте)
FULL_ID=$(docker inspect --format '{{.Id}}' "$CONTAINER" 2>/dev/null)
if [ -z "$FULL_ID" ]; then
    echo "Ошибка: контейнер '$CONTAINER' не найден!"
    exit 1
fi

# Находим директорию cgroup v2 контейнера
CGROUP_DIR=$(find /sys/fs/cgroup -name "*${FULL_ID}*" -type d 2>/dev/null | head -n 1)
if [ -z "$CGROUP_DIR" ] || [ ! -d "$CGROUP_DIR" ]; then
    echo "Ошибка: контейнер '$CONTAINER' не запущен или директория cgroup v2 не найдена."
    exit 1
fi

# Функция чтения и логирования лимитов cgroups при старте
log_cgroup_limits() {
    local mem_max_raw=$(cat "$CGROUP_DIR/memory.max" 2>/dev/null || echo "unknown")
    local mem_max_str="$mem_max_raw"
    [[ "$mem_max_raw" =~ ^[0-9]+$ ]] && mem_max_str="$(( mem_max_raw / 1024 / 1024 )) MB"

    local swap_max_raw=$(cat "$CGROUP_DIR/memory.swap.max" 2>/dev/null || echo "unknown")
    local swap_max_str="$swap_max_raw"
    [[ "$swap_max_raw" =~ ^[0-9]+$ ]] && swap_max_str="$(( swap_max_raw / 1024 / 1024 )) MB"

    local cpu_max_raw=$(cat "$CGROUP_DIR/cpu.max" 2>/dev/null || echo "unknown")
    local cpu_max_str="$cpu_max_raw"
    if [[ "$cpu_max_raw" =~ ^([0-9]+)[[:space:]]+([0-9]+)$ ]]; then
        cpu_max_str=$(awk -v q="${BASH_REMATCH[1]}" -v p="${BASH_REMATCH[2]}" 'BEGIN {printf "%.2f CPU", q/p}')
    fi

    log_event "info" "Лимиты cgroups для '$CONTAINER': CPU=${cpu_max_str} | Memory=${mem_max_str} | Swap=${swap_max_str}"
}

# Создаем CSV-файл и отдаем права пользователю, вызвавшему sudo
CSV_FILE="telemetry_${CONTAINER}_$(date +%Y-%m-%d_%H-%M-%S).csv"
echo "Timestamp,Status,Pause_Reason,CPU_Load_Pct,IO_Wait_Pct,Temp_C,Host_Free_RAM_MB,Host_Used_ZRAM_MB,PSI_Mem_Some_Pct,PSI_IO_Some_Pct,Container_RAM_MB,Container_Swap_MB" > "$CSV_FILE"
if [ -n "$SUDO_USER" ]; then
    chown "$SUDO_USER":"$SUDO_USER" "$CSV_FILE"
fi

# Отключаем Turbo Boost на время мониторинга
TURBO_FILE="/sys/devices/system/cpu/intel_pstate/no_turbo"
if [ -f "$TURBO_FILE" ]; then   
    echo 1 > "$TURBO_FILE"
    log_event "info" "Intel Turbo Boost отключен на время работы скрипта."
fi

echo "Телеметрия записывается в файл: $CSV_FILE"
echo "Просмотр системного журнала: journalctl -t docker-temp-guard -f"

# Пороги срабатывания паузы (согласованы с earlyoom -m 10 -> ~1440 MB)
HIGH_TEMP=88          # Температура постановки на паузу (°C)
LOW_TEMP=70           # Температура возобновления работы (°C)
MIN_FREE_RAM_MB=2000  # Порог свободной ОЗУ для паузы (МБ) — срабатывает раньше earlyoom
SAFE_FREE_RAM_MB=3000 # Порог свободной ОЗУ для возобновления (МБ)
MAX_MEM_PSI=25        # Порог "задыхания" памяти/zram (PSI avg10, %)
MAX_IO_PSI=70         # Порог "задыхания" диска (PSI avg10, %)

INTERVAL=2            # Интервал опроса (сек)
PAUSED=0
PAUSE_REASON=""

# Переменные для быстрого расчета CPU без вызова top
PREV_TOTAL=0
PREV_IDLE=0
PREV_IOWAIT=0

get_cpu_stats() {
    read -r _ user nice system idle iowait irq softirq steal _ < /proc/stat
    local idle_all=$((idle + iowait))
    local non_idle=$((user + nice + system + irq + softirq + steal))
    local total=$((idle_all + non_idle))

    if [ "$PREV_TOTAL" -eq 0 ]; then
        PREV_TOTAL=$total
        PREV_IDLE=$idle_all
        PREV_IOWAIT=$iowait
        echo "0.0 0.0"
        return
    fi

    local total_diff=$((total - PREV_TOTAL))
    local idle_diff=$((idle_all - PREV_IDLE))
    local iowait_diff=$((iowait - PREV_IOWAIT))

    PREV_TOTAL=$total
    PREV_IDLE=$idle_all
    PREV_IOWAIT=$iowait

    if [ "$total_diff" -gt 0 ]; then
        awk -v td="$total_diff" -v id="$idle_diff" -v iw="$iowait_diff" \
            'BEGIN {printf "%.1f %.1f", (td - id) * 100 / td, iw * 100 / td}'
    else
        echo "0.0 0.0"
    fi
}

# Поиск файла датчика температуры напрямую в sysfs (быстрее вызова sensors)
TEMP_SYSFS=""
for hwmon in /sys/class/hwmon/hwmon*; do
    if [ "$(cat "$hwmon/name" 2>/dev/null)" = "coretemp" ]; then
        TEMP_SYSFS="$hwmon/temp1_input"
        break
    fi
done

get_temp() {
    if [ -n "$TEMP_SYSFS" ] && [ -r "$TEMP_SYSFS" ]; then
        echo $(( $(cat "$TEMP_SYSFS") / 1000 ))
    else
        sensors 2>/dev/null | awk '/Package id 0:/ {gsub(/\+|\..*/, "", $4); print $4}'
    fi
}

# Единая функция корректного завершения работы
cleanup() {
    # Возвращаем Turbo Boost в исходное состояние
    if [ -f "$TURBO_FILE" ]; then
        echo 0 > "$TURBO_FILE"
        log_event "info" "Intel Turbo Boost включен обратно."
    fi
    # Если контейнер оставался на паузе и еще существует — снимаем с паузы
    if [ "$PAUSED" -eq 1 ] && [ -d "$CGROUP_DIR" ]; then
        log_event "info" "Завершение скрипта: снимаем $CONTAINER с паузы..."
        docker unpause "$CONTAINER" >/dev/null 2>&1
    fi

    log_event "info" "Мониторинг завершен. CSV-лог сохранен: $CSV_FILE"
    exit 0
}
trap cleanup SIGINT SIGTERM

log_cgroup_limits
log_event "info" "Запущен мониторинг '$CONTAINER'. CSV-лог: $CSV_FILE"

# Инициализируем базовые счетчики CPU
get_cpu_stats >/dev/null
sleep 0.5

while true; do
    # 1. Мгновенная проверка существования контейнера без вызова docker inspect
    if [ ! -d "$CGROUP_DIR" ]; then
        EXIT_CODE=$(docker inspect --format '{{.State.ExitCode}}' "$CONTAINER" 2>/dev/null || echo "unknown")
        log_event "info" "Контейнер '$CONTAINER' остановился (ExitCode: ${EXIT_CODE})."
        PAUSED=0
        cleanup
    fi

    # 2. Мгновенная проверка статуса паузы через cgroup.freeze
    FREEZE_STATE=$(cat "$CGROUP_DIR/cgroup.freeze" 2>/dev/null || echo "0")
    if [ "$FREEZE_STATE" = "1" ] && [ "$PAUSED" -eq 0 ]; then
        PAUSED=1
        PAUSE_REASON="external"
    elif [ "$FREEZE_STATE" = "0" ] && [ "$PAUSED" -eq 1 ]; then
        log_event "info" "Контейнер '$CONTAINER' снят с паузы извне. Продолжаем мониторинг..."
        PAUSED=0
        PAUSE_REASON=""
    fi

    NOW_ISO=$(date +"%Y-%m-%d %H:%M:%S")
    NOW_TIME=$(date +"%H:%M:%S")

    # 3. Температура CPU (через sysfs за 0 мс)
    TEMP=$(get_temp)
    if [ -z "$TEMP" ]; then
        log_event "err" "Ошибка: не удалось прочитать датчик температуры CPU"
        sleep "$INTERVAL"
        continue
    fi

    # 4. Загрузка CPU и IOwait (из /proc/stat за 0 мс)
    read -r LOAD IOWAIT <<< "$(get_cpu_stats)"

    # 5. Свободная RAM и занятый Swap (zram) хоста в МБ
    read -r FREE_RAM_MB USED_SWAP_MB <<< "$(awk '
        /MemAvailable:/ {avail=$2}
        /SwapTotal:/ {stotal=$2}
        /SwapFree:/ {sfree=$2}
        END {printf "%d %d", avail/1024, (stotal-sfree)/1024}
    ' /proc/meminfo)"

    # 6. Показатели PSI (Memory и IO)
    MEM_PSI=$(awk -F'[= .]' '/^some/ {print $3}' /proc/pressure/memory 2>/dev/null)
    IO_PSI=$(awk -F'[= .]' '/^some/ {print $3}' /proc/pressure/io 2>/dev/null)
    MEM_PSI=${MEM_PSI:-0}
    IO_PSI=${IO_PSI:-0}

    # 7. Потребление RAM и Swap контейнером из cgroups
    CONT_RAM_MB=0
    CONT_SWAP_MB=0
    if [ -r "$CGROUP_DIR/memory.current" ]; then
        CONT_RAM_MB=$(( $(cat "$CGROUP_DIR/memory.current" 2>/dev/null || echo 0) / 1024 / 1024 ))
    fi
    if [ -r "$CGROUP_DIR/memory.swap.current" ]; then
        CONT_SWAP_MB=$(( $(cat "$CGROUP_DIR/memory.swap.current" 2>/dev/null || echo 0) / 1024 / 1024 ))
    fi

    STATUS="ACTIVE"
    [ "$PAUSED" -eq 1 ] && STATUS="PAUSED"

    # Запись в CSV
    printf "%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s,%s\n" \
        "$NOW_ISO" "$STATUS" "${PAUSE_REASON:-none}" "$LOAD" "$IOWAIT" "$TEMP" \
        "$FREE_RAM_MB" "$USED_SWAP_MB" "$MEM_PSI" "$IO_PSI" "$CONT_RAM_MB" "$CONT_SWAP_MB" >> "$CSV_FILE"

    DISPLAY_STATUS="$STATUS"
    [ "$PAUSED" -eq 1 ] && DISPLAY_STATUS="PAUSED($PAUSE_REASON)"

    printf "\r[%s] CPU:%5s%% (IOw:%4s%%) | T:%s°C | RAM:%sMB (Cont:%s+%sMB) | PSI(m/io):%s%%/%s%% | %s   " \
        "$NOW_TIME" "$LOAD" "$IOWAIT" "$TEMP" "$FREE_RAM_MB" "$CONT_RAM_MB" "$CONT_SWAP_MB" "$MEM_PSI" "$IO_PSI" "$DISPLAY_STATUS"

    # Логика паузы / возобновления
    if [ "$PAUSED" -eq 0 ]; then
        REASON=""
        ALERT_MSG=""

        if [ "$TEMP" -ge "$HIGH_TEMP" ]; then
            REASON="temp"
            ALERT_MSG="Перегрев ${TEMP}°C >= ${HIGH_TEMP}°C"
        elif [ "$FREE_RAM_MB" -le "$MIN_FREE_RAM_MB" ]; then
            REASON="ram"
            ALERT_MSG="Мало свободной RAM: ${FREE_RAM_MB}MB <= ${MIN_FREE_RAM_MB}MB"
        elif [ "$MEM_PSI" -ge "$MAX_MEM_PSI" ]; then
            REASON="psi_mem"
            ALERT_MSG="Задыхается память/zram (Memory PSI: ${MEM_PSI}% >= ${MAX_MEM_PSI}%)"
        elif [ "$IO_PSI" -ge "$MAX_IO_PSI" ]; then
            REASON="psi_io"
            ALERT_MSG="Задыхается диск (IO PSI: ${IO_PSI}% >= ${MAX_IO_PSI}%)"
        fi

        if [ -n "$REASON" ]; then
            log_event "warning" "$ALERT_MSG | CPU:${LOAD}% IOw:${IOWAIT}% HostRAM:${FREE_RAM_MB}MB Cont:${CONT_RAM_MB}MB+${CONT_SWAP_MB}MB(swap). Пауза..."
            if docker pause "$CONTAINER" >/dev/null 2>&1; then
                PAUSED=1
                PAUSE_REASON="$REASON"
                if [ "$REASON" = "ram" ] || [ "$REASON" = "psi_mem" ]; then
                    sync && echo 1 > /proc/sys/vm/drop_caches
                fi
            else
                log_event "err" "Не удалось поставить контейнер $CONTAINER на паузу!"
            fi
        fi
    else
        UNPAUSE=0
        UNPAUSE_MSG=""

        if [ "$PAUSE_REASON" = "temp" ] && [ "$TEMP" -le "$LOW_TEMP" ]; then
            UNPAUSE=1
            UNPAUSE_MSG="Температура снизилась до ${TEMP}°C"
        elif [ "$PAUSE_REASON" = "ram" ] && [ "$FREE_RAM_MB" -ge "$SAFE_FREE_RAM_MB" ]; then
            UNPAUSE=1
            UNPAUSE_MSG="Свободная RAM восстановилась до ${FREE_RAM_MB}MB"
        elif [ "$PAUSE_REASON" = "psi_mem" ] && [ "$MEM_PSI" -lt 5 ] && [ "$FREE_RAM_MB" -ge "$MIN_FREE_RAM_MB" ]; then
            UNPAUSE=1
            UNPAUSE_MSG="Нагрузка на память/zram спала (PSI: ${MEM_PSI}%, RAM: ${FREE_RAM_MB}MB)"
        elif [ "$PAUSE_REASON" = "psi_io" ] && [ "$IO_PSI" -lt 10 ]; then
            UNPAUSE=1
            UNPAUSE_MSG="Очередь диска разгрузилась (IO PSI: ${IO_PSI}%)"
        fi

        if [ "$UNPAUSE" -eq 1 ]; then
            log_event "info" "$UNPAUSE_MSG. Возобновляем $CONTAINER..."
            if docker unpause "$CONTAINER" >/dev/null 2>&1; then
                PAUSED=0
                PAUSE_REASON=""
            else
                log_event "err" "Не удалось возобновить работу контейнера $CONTAINER!"
            fi
        fi
    fi

    sleep "$INTERVAL"
done
