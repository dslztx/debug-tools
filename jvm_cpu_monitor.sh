#!/bin/bash

# JVM进程CPU占用率统计脚本（循环采样版）
# 基于 /proc/stat 和 /proc/[pid]/stat 实现，比ps命令更准确
# 支持JDK 18+（nid为十进制）和JDK 18之前（nid为十六进制）
# 用法: $0 <JVM进程PID> <采样间隔(秒)>

# 检查参数
if [ $# -ne 2 ]; then
    echo "用法: $0 <JVM进程PID> <采样间隔(秒)>"
    echo "示例: $0 1234 5"
    exit 1
fi

PID=$1
INTERVAL=$2

# 验证PID是数字
if ! [[ "$PID" =~ ^[0-9]+$ ]]; then
    echo "错误：PID必须是数字"
    exit 1
fi

# 验证采样间隔是正整数
if ! [[ "$INTERVAL" =~ ^[0-9]+$ ]] || [ "$INTERVAL" -lt 1 ]; then
    echo "错误：采样间隔必须是正整数（秒）"
    exit 1
fi

# 检查进程是否存在
if [ ! -d "/proc/$PID" ]; then
    echo "错误：进程 $PID 不存在"
    exit 1
fi

# 检查是否是JVM进程（可选，通过检查java命令行）
if [ -f "/proc/$PID/cmdline" ]; then
    CMDLINE=$(cat /proc/$PID/cmdline | tr '\0' ' ')
    if [[ ! "$CMDLINE" =~ java ]]; then
        echo "警告：进程 $PID 可能不是JVM进程"
    fi
fi

# 检查jstack是否可用（用于区分业务线程和非业务线程）
JSTACK_CMD=""
HAS_JSTACK=false
if command -v jstack >/dev/null 2>&1; then
    JSTACK_CMD="jstack"
    HAS_JSTACK=true
elif [ -n "$JAVA_HOME" ] && [ -x "$JAVA_HOME/bin/jstack" ]; then
    JSTACK_CMD="$JAVA_HOME/bin/jstack"
    HAS_JSTACK=true
fi

# 获取JVM的Java版本
# 返回: 主版本号（如 8, 11, 17, 18, 21 等）
get_java_version() {
    local pid=$1
    local java_version=""
    
    # 尝试通过/proc/[pid]/exe找到java可执行文件
    if [ -L "/proc/$pid/exe" ]; then
        local java_exe
        java_exe=$(readlink -f "/proc/$pid/exe" 2>/dev/null)
        if [ -n "$java_exe" ] && [ -x "$java_exe" ]; then
            # 执行 java -version 获取版本
            java_version=$($java_exe -version 2>&1 | grep -i "version" | head -1)
        fi
    fi
    
    # 如果上面的方法失败，尝试通过ps找到java命令
    if [ -z "$java_version" ]; then
        local java_cmd
        java_cmd=$(ps -p "$pid" -o comm= 2>/dev/null)
        if [ -n "$java_cmd" ]; then
            # 尝试直接使用java命令
            java_version=$($java_cmd -version 2>&1 | grep -i "version" | head -1)
        fi
    fi
    
    # 解析版本号
    # 格式可能是: "1.8.0_xxx" 或 "11.0.x" 或 "17.0.x" 或 "18.0.x" 等
    if [ -n "$java_version" ]; then
        # 提取版本号
        local version_num
        version_num=$(echo "$java_version" | grep -oE '[0-9]+\.[0-9]+' | head -1)
        
        if [ -n "$version_num" ]; then
            local major minor
            major=$(echo "$version_num" | cut -d. -f1)
            minor=$(echo "$version_num" | cut -d. -f2)
            
            # 处理旧版本格式（1.8, 1.7等）
            if [ "$major" = "1" ] && [ "$minor" -lt 9 ]; then
                echo "$minor"
            else
                echo "$major"
            fi
            return
        fi
        
        # 尝试直接提取数字
        version_num=$(echo "$java_version" | grep -oE '[0-9]+' | head -1)
        if [ -n "$version_num" ]; then
            echo "$version_num"
            return
        fi
    fi
    
    # 默认返回0（未知版本，按旧版本处理）
    echo "0"
}

# 判断nid格式
# JDK 18+ nid为十进制，JDK 18之前 nid为十六进制（带0x前缀）
# 返回: hex 或 decimal
get_nid_format() {
    local java_version=$1
    
    if [ "$java_version" -ge 18 ]; then
        echo "decimal"
    else
        echo "hex"
    fi
}

# 读取系统CPU时间（从/proc/stat）
# 返回: user nice system idle iowait irq softirq steal guest guest_nice
read_system_cpu() {
    local cpu_line
    cpu_line=$(head -1 /proc/stat)
    # 提取第2列到第11列（跳过"cpu"标签）
    echo "$cpu_line" | awk '{print $2,$3,$4,$5,$6,$7,$8,$9,$10,$11}'
}

# 计算系统CPU总时间
calc_system_total() {
    local arr=($1)
    local total=0
    for t in "${arr[@]}"; do
        total=$((total + t))
    done
    echo $total
}

# 读取进程CPU时间（从/proc/[pid]/stat）
# 返回: utime stime（单位：clock ticks）
read_process_cpu() {
    local pid=$1
    if [ -f "/proc/$pid/stat" ]; then
        # 第14列是utime，第15列是stime
        awk '{print $14,$15}' /proc/$pid/stat
    else
        echo "0 0"
    fi
}

# 读取线程CPU时间（从/proc/[pid]/task/[tid]/stat）
# 返回: tid utime stime
read_thread_cpu() {
    local pid=$1
    local tid=$2
    if [ -f "/proc/$pid/task/$tid/stat" ]; then
        local utime stime
        read utime stime < <(awk '{print $14,$15}' /proc/$pid/task/$tid/stat)
        echo "$tid $utime $stime"
    fi
}

# 获取所有线程TID列表
get_thread_list() {
    local pid=$1
    if [ -d "/proc/$pid/task" ]; then
        ls /proc/$pid/task/
    fi
}

# 获取GC线程和JVM内部线程的TID列表（通过jstack）
# 参数: pid, nid_format (hex 或 decimal)
# 返回: 非业务线程的TID列表（10进制）
get_non_business_threads() {
    local pid=$1
    local nid_format=$2
    local non_business_tids=""
    
    if [ "$HAS_JSTACK" = false ] || [ -z "$JSTACK_CMD" ]; then
        echo ""
        return
    fi
    
    # 使用jstack获取线程信息
    local jstack_output
    jstack_output=$($JSTACK_CMD "$pid" 2>/dev/null) || jstack_output=""
    
    if [ -z "$jstack_output" ]; then
        echo ""
        return
    fi
    
    # 识别非业务线程（GC线程、编译线程、VM线程等）
    # 匹配模式：线程名包含GC、Compiler、VM、Reference Handler、Finalizer、Signal Dispatcher等
    if [ "$nid_format" = "decimal" ]; then
        # JDK 18+: nid是十进制，格式为 nid=12345
        non_business_tids=$(echo "$jstack_output" | grep -E '^".*(GC|gc|Compiler|VM|Reference Handler|Finalizer|Signal Dispatcher|Attach Listener|DestroyJavaVM|Common-Cleaner|Notification Thread).*"' | grep -oE 'nid=[0-9]+' | sed 's/nid=//')
    else
        # JDK 18之前: nid是十六进制，格式为 nid=0x7f8b1234
        non_business_tids=$(echo "$jstack_output" | grep -E '^".*(GC|gc|Compiler|VM|Reference Handler|Finalizer|Signal Dispatcher|Attach Listener|DestroyJavaVM|Common-Cleaner|Notification Thread).*"' | grep 'nid=' | sed -n 's/.*nid=0x\([0-9a-fA-F]*\).*/\1/p' | xargs -I{} printf "%d\n" 0x{} 2>/dev/null)
    fi
    
    echo "$non_business_tids"
}

# 计算CPU占用率百分比
# 参数: 进程CPU时间差, 系统CPU时间差, 逻辑CPU数
calc_cpu_percent() {
    local process_diff=$1
    local system_diff=$2
    local cpu_count=$3
    
    if [ "$system_diff" -eq 0 ]; then
        echo "0.00"
        return
    fi
    
    # CPU% = (进程CPU时间差 / 系统CPU时间差) * 100 * 逻辑CPU数
    # 使用awk进行浮点计算
    awk -v pd="$process_diff" -v sd="$system_diff" -v cc="$cpu_count" 'BEGIN {
        printf "%.2f", (pd / sd) * 100 * cc
    }'
}

# 获取逻辑CPU数量
get_cpu_count() {
    grep -c ^processor /proc/cpuinfo 2>/dev/null || echo 1
}

# 清屏函数（可选）
clear_screen() {
    clear 2>/dev/null || printf '\033[2J\033[H'
}

# 打印表头
print_header() {
    echo "================================================================================"
    echo "JVM进程CPU监控 - PID: $PID | 采样间隔: ${INTERVAL}秒 | 逻辑CPU: $CPU_COUNT | jstack: $HAS_JSTACK"
    if [ "$HAS_JSTACK" = true ]; then
        echo "Java版本: $JAVA_VERSION | NID格式: $NID_FORMAT"
    fi
    echo "================================================================================"
    if [ "$HAS_JSTACK" = true ]; then
        printf "%-20s | %-12s | %-12s | %-12s\n" "时间" "整体CPU%" "业务线程%" "非业务线程%"
    else
        printf "%-20s | %-12s\n" "时间" "整体CPU%"
    fi
    echo "--------------------------------------------------------------------------------"
}

# 初始化
CPU_COUNT=$(get_cpu_count)

# 获取Java版本和NID格式
JAVA_VERSION=0
NID_FORMAT="hex"
if [ "$HAS_JSTACK" = true ]; then
    JAVA_VERSION=$(get_java_version "$PID")
    NID_FORMAT=$(get_nid_format "$JAVA_VERSION")
    echo "检测到Java版本: $JAVA_VERSION, NID格式: $NID_FORMAT"
fi

# 获取非业务线程列表（只获取一次，假设线程类型不会频繁变化）
NON_BUSINESS_TIDS=""
declare -A NON_BUSINESS_MAP
if [ "$HAS_JSTACK" = true ]; then
    echo "正在获取非业务线程列表..."
    NON_BUSINESS_TIDS=$(get_non_business_threads "$PID" "$NID_FORMAT")
    if [ -n "$NON_BUSINESS_TIDS" ]; then
        echo "识别到非业务线程数: $(echo "$NON_BUSINESS_TIDS" | wc -l)"
        # 将非业务线程TID转换为关联数组
        for tid in $NON_BUSINESS_TIDS; do
            NON_BUSINESS_MAP[$tid]=1
        done
    else
        echo "警告：无法获取线程信息，将只输出整体CPU占用率"
    fi
else
    echo "警告：jstack不可用，将只输出整体CPU占用率"
fi
echo ""

# 第一次采样
SYS_CPU_1=$(read_system_cpu)
SYS_TOTAL_1=$(calc_system_total "$SYS_CPU_1")
read PROC_UTIME_1 PROC_STIME_1 < <(read_process_cpu "$PID")
PROC_TOTAL_1=$((PROC_UTIME_1 + PROC_STIME_1))

# 读取所有线程的初始CPU时间
declare -A THREAD_CPU_1
for tid in $(get_thread_list "$PID"); do
    read t ut st < <(read_thread_cpu "$PID" "$tid")
    if [ -n "$t" ]; then
        THREAD_CPU_1[$t]=$((ut + st))
    fi
done

# 清屏并打印表头
clear_screen
print_header

# 循环采样
while true; do
    # 检查进程是否存在
    if [ ! -d "/proc/$PID" ]; then
        echo ""
        echo "错误：进程 $PID 已结束"
        exit 1
    fi
    
    # 等待采样间隔
    sleep "$INTERVAL"
    
    # 检查进程是否仍然存在
    if [ ! -d "/proc/$PID" ]; then
        echo ""
        echo "错误：进程 $PID 在监控期间已结束"
        exit 1
    fi
    
    # 第二次采样
    SYS_CPU_2=$(read_system_cpu)
    SYS_TOTAL_2=$(calc_system_total "$SYS_CPU_2")
    read PROC_UTIME_2 PROC_STIME_2 < <(read_process_cpu "$PID")
    PROC_TOTAL_2=$((PROC_UTIME_2 + PROC_STIME_2))
    
    # 读取所有线程的最终CPU时间
    declare -A THREAD_CPU_2
    declare -A THREAD_DIFF
    for tid in $(get_thread_list "$PID"); do
        read t ut st < <(read_thread_cpu "$PID" "$tid")
        if [ -n "$t" ]; then
            THREAD_CPU_2[$t]=$((ut + st))
            # 计算线程CPU时间差
            if [ -n "${THREAD_CPU_1[$t]}" ]; then
                THREAD_DIFF[$t]=$((${THREAD_CPU_2[$t]} - ${THREAD_CPU_1[$t]}))
            else
                THREAD_DIFF[$t]=${THREAD_CPU_2[$t]}
            fi
        fi
    done
    
    # 计算差值
    SYS_DIFF=$((SYS_TOTAL_2 - SYS_TOTAL_1))
    PROC_DIFF=$((PROC_TOTAL_2 - PROC_TOTAL_1))
    
    # 计算整体CPU占用率
    TOTAL_CPU_PERCENT=$(calc_cpu_percent "$PROC_DIFF" "$SYS_DIFF" "$CPU_COUNT")
    
    # 获取当前时间
    NOW=$(date "+%Y-%m-%d %H:%M:%S")
    
    # 输出结果
    if [ "$HAS_JSTACK" = true ] && [ -n "$NON_BUSINESS_TIDS" ]; then
        NON_BUSINESS_CPU_TICKS=0
        BUSINESS_CPU_TICKS=0
        
        # 分类统计CPU时间
        for tid in "${!THREAD_DIFF[@]}"; do
            diff=${THREAD_DIFF[$tid]}
            if [ -n "${NON_BUSINESS_MAP[$tid]}" ]; then
                NON_BUSINESS_CPU_TICKS=$((NON_BUSINESS_CPU_TICKS + diff))
            else
                BUSINESS_CPU_TICKS=$((BUSINESS_CPU_TICKS + diff))
            fi
        done
        
        # 计算百分比
        BUSINESS_CPU_PERCENT=$(calc_cpu_percent "$BUSINESS_CPU_TICKS" "$SYS_DIFF" "$CPU_COUNT")
        NON_BUSINESS_CPU_PERCENT=$(calc_cpu_percent "$NON_BUSINESS_CPU_TICKS" "$SYS_DIFF" "$CPU_COUNT")
        
        printf "%-20s | %-12s | %-12s | %-12s\n" "$NOW" "${TOTAL_CPU_PERCENT}%" "${BUSINESS_CPU_PERCENT}%" "${NON_BUSINESS_CPU_PERCENT}%"
    else
        printf "%-20s | %-12s\n" "$NOW" "${TOTAL_CPU_PERCENT}%"
    fi
    
    # 更新上一次采样数据
    SYS_CPU_1=$SYS_CPU_2
    SYS_TOTAL_1=$SYS_TOTAL_2
    PROC_UTIME_1=$PROC_UTIME_2
    PROC_STIME_1=$PROC_STIME_2
    PROC_TOTAL_1=$PROC_TOTAL_2
    
    # 更新线程CPU时间
    for tid in "${!THREAD_CPU_2[@]}"; do
        THREAD_CPU_1[$tid]=${THREAD_CPU_2[$tid]}
    done
done
