#!/bin/bash
#bash <(curl -sL https://url.wuyang.skin/MOTD)

# 1. 权限检查
if [ "$EUID" -ne 0 ]; then 
  echo "错误：请以 root 权限运行此脚本"
  exit 1
fi

# 2. 自动识别系统并清理默认信息
if [ -f /etc/os-release ]; then
    . /etc/os-release
    OS=$ID
else
    OS="unknown"
fi

case "$OS" in
    ubuntu|debian)
        true > /etc/motd
        true > /etc/issue
        true > /etc/issue.net
        [ -d /etc/update-motd.d ] && chmod -x /etc/update-motd.d/* 2>/dev/null || true
        ;;
    armbian)
        chmod -x /etc/update-motd.d/* 2>/dev/null || true
        [ -f /etc/default/armbian-motd ] && sed -i 's/ENABLED=true/ENABLED=false/' /etc/default/armbian-motd 2>/dev/null
        ;;
    alpine)
        true > /etc/motd
        true > /etc/issue
        if ! command -v bash >/dev/null 2>&1; then apk add bash 2>/dev/null; fi
        ;;
    *)
        true > /etc/motd
        ;;
esac

# 3. 彻底禁止 SSH 和 PAM 产生的任何登录提示（实现“全部禁止”）
# --------------------------------------------
# 3.1 SSH 配置：PrintMotd, PrintLastLog, Banner
SSHD_CONFIG="/etc/ssh/sshd_config"
if [ -f "$SSHD_CONFIG" ]; then
    # 强制关闭 PrintMotd
    if grep -q '^[#]*\s*PrintMotd' "$SSHD_CONFIG"; then
        sed -i 's/^[#]*\s*PrintMotd.*/PrintMotd no/' "$SSHD_CONFIG"
    else
        echo 'PrintMotd no' >> "$SSHD_CONFIG"
    fi
    # 强制关闭 PrintLastLog
    if grep -q '^[#]*\s*PrintLastLog' "$SSHD_CONFIG"; then
        sed -i 's/^[#]*\s*PrintLastLog.*/PrintLastLog no/' "$SSHD_CONFIG"
    else
        echo 'PrintLastLog no' >> "$SSHD_CONFIG"
    fi
    # 删除任何 Banner 行
    sed -i '/^Banner /d' "$SSHD_CONFIG"
fi

# 3.2 PAM 禁用 pam_motd.so（避免 PAM 层再次输出）
for pamfile in /etc/pam.d/sshd /etc/pam.d/login; do
    if [ -f "$pamfile" ]; then
        # 注释掉所有包含 pam_motd.so 且未被注释的行
        sed -i 's/^\([^#]*pam_motd\.so\)/#\1/' "$pamfile"
    fi
done

# 3.3 清空可能残留的动态 MOTD 文件
for dynamic_motd in /run/motd.dynamic /etc/motd.dynamic /var/run/motd.dynamic; do
    [ -f "$dynamic_motd" ] && true > "$dynamic_motd"
done

# 3.4 确保 /etc/update-motd.d 内所有脚本不可执行（再次确认）
[ -d /etc/update-motd.d ] && chmod -x /etc/update-motd.d/* 2>/dev/null

# 3.5 重启 SSH 服务（使上述修改生效）
if command -v systemctl >/dev/null 2>&1; then
    systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null
elif [ -f /etc/init.d/ssh ]; then
    /etc/init.d/ssh restart
else
    echo "⚠️ 警告：无法自动重启 SSH 服务，请手动重启"
fi

# 4. 写入你的自定义 MOTD 脚本（完全保留原始内容）
TARGET_PATH="/etc/profile.d/custom-motd.sh"

cat << 'EOF' > $TARGET_PATH
#!/bin/bash

# 颜色定义
GREEN='\033[1;32m'; CYAN='\033[1;96m'; YELLOW='\033[1;33m'; RED='\033[1;31m'; RESET='\033[0m'

# 容器状态
fmt_docker_status() {
    local status="$1"
    status=$(echo "$status" | sed -E 's/\s*\([^)]*\)//g')
    status=$(echo "$status" | sed -E 's/Up ([0-9]+) seconds?/已运行 \1 秒/')
    status=$(echo "$status" | sed -E 's/Up About a minute/已运行 1 分钟/')
    status=$(echo "$status" | sed -E 's/Up ([0-9]+) minutes?/已运行 \1 分钟/')
    status=$(echo "$status" | sed -E 's/Up About an hour/已运行 1 小时/')
    status=$(echo "$status" | sed -E 's/Up ([0-9]+) hours?/已运行 \1 小时/')
    status=$(echo "$status" | sed -E 's/Up ([0-9]+) days?/已运行 \1 天/')
    status=$(echo "$status" | sed -E 's/Up ([0-9]+) weeks?/已运行 \1 周/')
    status=$(echo "$status" | sed -E 's/Up ([0-9]+) months?/已运行 \1 月/')
    status=$(echo "$status" | sed -E 's/Up ([0-9]+) years?/已运行 \1 年/')
    status=$(echo "$status" | sed -E 's/Exited \(0\)/已停止/')
    status=$(echo "$status" | sed -E 's/Exited \(([0-9]+)\)/已退出(代码 \1)/')
    status=$(echo "$status" | sed -E 's/Exited ([0-9]+) seconds? ago/已停止 \1 秒/')
    status=$(echo "$status" | sed -E 's/Exited About a minute ago/已停止 1 分钟/')
    status=$(echo "$status" | sed -E 's/Exited ([0-9]+) minutes? ago/已停止 \1 分钟/')
    status=$(echo "$status" | sed -E 's/Exited About an hour ago/已停止 1 小时/')
    status=$(echo "$status" | sed -E 's/Exited ([0-9]+) hours? ago/已停止 \1 小时/')
    status=$(echo "$status" | sed -E 's/Exited ([0-9]+) days? ago/已停止 \1 天/')
    status=$(echo "$status" | sed -E 's/Exited ([0-9]+) weeks? ago/已停止 \1 周/')
    status=$(echo "$status" | sed -E 's/Exited ([0-9]+) months? ago/已停止 \1 月/')
    status=$(echo "$status" | sed -E 's/Exited ([0-9]+) years? ago/已停止 \1 年/')
    status=$(echo "$status" | sed -E 's/Created/已创建/')
    if [[ "$status" =~ ^Restarting ]]; then
        status=$(echo "$status" | sed -E 's/Restarting/重启中/')
        status=$(echo "$status" | sed -E 's/ seconds? ago/秒前/')
        status=$(echo "$status" | sed -E 's/ minutes? ago/分钟前/')
        status=$(echo "$status" | sed -E 's/ hours? ago/小时前/')
        status=$(echo "$status" | sed -E 's/ days? ago/天前/')
        status=$(echo "$status" | sed -E 's/ weeks? ago/周前/')
        status=$(echo "$status" | sed -E 's/ months? ago/月前/')
        status=$(echo "$status" | sed -E 's/ years? ago/年前/')
    fi
    echo "$status"
}

# 基础信息采集
USER_NAME=$(whoami)
HOSTNAME=$(hostname)
OS_VER=$(grep "PRETTY_NAME" /etc/os-release | cut -d '"' -f2)
KERNEL_VER=$(uname -r)
ISP_INFO=$(curl -s -m 2 ipinfo.io/org)
TCP_TOTAL=$(ss -ant --no-header | wc -l)
UDP_SOCKETS=$(ss -uan | tail -n +2 | wc -l)
TOTAL_PROCESSES=$(ps -e --no-headers | wc -l)
USER_PROCESSES=$(ps -u "$USER" --no-headers | wc -l)
LOAD_AVG=$(awk '{printf "1m:%s 5m:%s 15m:%s", $1, $2, $3}' /proc/loadavg)

# 获取公网 IPv4 和 IPv6
IPV4_ADDRESS=$(curl -s -m 2 ipv4.ip.sb)
IPV6_ADDRESS=$(curl -s -m 2 ipv6.ip.sb)

# 获取默认路由对应的网卡
iface=$(ip route show default 2>/dev/null | awk '{print $5}' | head -n1)
if [ -z "$iface" ]; then
    iface=$(ip -br link 2>/dev/null | grep -v LOOPBACK | awk '{print $1}' | head -n1)
fi

if [ -n "$iface" ]; then
    output=$(awk -v iface="$iface" '$1 == iface":" {rx=$2; tx=$10} END {
        units[0]="B"; units[1]="KB"; units[2]="MB"; units[3]="GB";
        txi=0; txv=tx; while(txv>=1024 && txi<3){txv/=1024; txi++}
        rxi=0; rxv=rx; while(rxv>=1024 && rxi<3){rxv/=1024; rxi++}
        printf("⬆ 总上传: %.2f %s\n⬇ 总下载: %.2f %s\n", txv, units[txi], rxv, units[rxi])
    }' /proc/net/dev)
else
    output="⚠️ 未检测到网络接口"
fi

# 时间与星期
CURRENT_DATE=$(date '+%Y-%m-%d %H:%M:%S')
WEEKDAY_NUM=$(date '+%u')
case "$WEEKDAY_NUM" in
  1) WEEKDAY="星期一" ;; 2) WEEKDAY="星期二" ;; 3) WEEKDAY="星期三" ;;
  4) WEEKDAY="星期四" ;; 5) WEEKDAY="星期五" ;; 6) WEEKDAY="星期六" ;;
  7) WEEKDAY="星期日" ;; *) WEEKDAY="未知" ;;
esac

# CPU 内存与磁盘（与 Lite-agent 一致的口径）
# 内存：htop 口径 used = MemTotal-MemFree-Cached-SReclaimable-Buffers+Shmem
MEM_INFO=$(awk '/^MemTotal:/{mtotal=$2} /^MemFree:/{mfree=$2} /^Buffers:/{buffers=$2} /^Cached:/{cached=$2} /^SReclaimable:/{sreclaimable=$2} /^Shmem:/{shmem=$2} END{if (mtotal>0) {diff=mfree+cached+sreclaimable+buffers; if (mtotal>=diff) used=mtotal-diff; else used=mtotal-mfree; used+=shmem; printf "%dM / %.2fG (%.2f%%)", used/1024+0.5, mtotal/1048576, used*100/mtotal}}' /proc/meminfo)
[ -z "$MEM_INFO" ] && MEM_INFO=$(free -m | awk '/^Mem:|^内存：/{total=$2; used=$2-$4-$6+$5; printf "%dM / %.2fG (%.2f%%)", used, total/1024, used*100/total}')
# 磁盘：所有物理分区按设备去重后相加，百分比为 used/total
DISK_RAW=$(
    if command -v findmnt >/dev/null 2>&1; then
        findmnt -rn -o SOURCE,TARGET,FSTYPE,OPTIONS | while read -r src target fstype opts; do
            if [ "$target" != "/" ]; then
                case "$target" in
                    /tmp*|/var/tmp*|/dev*|/run*|/var/lib/containers*|/var/lib/docker*|/proc*|/sys*|/etc/resolv.conf*|/etc/host*|/nix/store*) continue ;;
                esac
                if [ "$fstype" = "autofs" ]; then
                    case "$src" in /dev/*) ;; *) continue ;; esac
                fi
                if [ "$fstype" != "fuseblk" ]; then
                    case "$fstype" in
                        tmpfs*|devtmpfs*|udev*|nfs*|cifs*|smb*|vboxsf*|9p*|fuse*|overlay*|proc*|devpts*|sysfs*|cgroup*|mqueue*|hugetlbfs*|debugfs*|binfmt_misc*|securityfs*) continue ;;
                    esac
                fi
                case "$opts" in *remote*|*network*) continue ;; esac
                case "$src" in /dev/loop*) continue ;; esac
            fi
            dev=${src%%\[*}
            if [ "$fstype" = "zfs" ]; then dev=${dev%%/*}; fi
            df -B1 -P "$target" 2>/dev/null | awk -v dev="$dev" 'NR==2{print dev, $2, $3}'
        done
    else
        df -B1 -P / | awk 'NR==2{print $1, $2, $3}'
    fi | awk '{if (!($1 in total) || $2 > total[$1]) {total[$1]=$2; used[$1]=$3}} END{for (d in total) {t+=total[d]; u+=used[d]} print u+0, t+0}'
)
DISK_INFO=$(echo "$DISK_RAW" | awk '{if ($2>0) printf "%.2fG / %.2fG (%.1f%%)", $1/1073741824, $2/1073741824, $1*100/$2; else printf "未知"}')
DISK_PERCENT=$(echo "$DISK_RAW" | awk '{if ($2>0) printf "%d", $1*100/$2; else print 0}')
UPTIME=$(cat /proc/uptime | awk -F. '{run_days=int($1 / 86400);run_hours=int(($1 % 86400) / 3600);run_minutes=int(($1 % 3600) / 60); if (run_days > 0) printf("%d天 ", run_days); if (run_hours > 0) printf("%d时 ", run_hours); printf("%d分\n", run_minutes)}')
LAST_UPDATE=$(stat -c %y /var/log/apt/history.log 2>/dev/null | cut -d '.' -f1 || echo "Unknown")
CPU_USAGE=$(LANG=C top -bn2 -d 0.5 | awk -F',' '/Cpu\(s\)/ {for(i=1;i<=NF;i++){if($i ~ /id/){gsub(/[^0-9.]/,"",$i); idle=$i}}} END{if (idle=="") idle=100; printf "%.2f%%", 100 - idle}')

# Docker 详细状态与容器分类
if command -v docker &> /dev/null; then
    D_TOTAL_COUNT=$(docker ps -a -q | wc -l)
    D_IMAGES=$(docker images -q | wc -l)
    DOCKER_VER=$(docker --version | awk '{print $3}' | sed 's/,//')
    if docker compose version >/dev/null 2>&1; then
        COMPOSE_VER=$(docker compose version --short)
    elif command -v docker-compose &> /dev/null; then
        COMPOSE_VER=$(docker-compose version --short)
    else
        COMPOSE_VER="未安装"
    fi

    D_RUNNING_COUNT=$(docker ps -q | wc -l)
    HEALTHY=$(docker ps --filter "health=healthy" -q | wc -l)
    UNHEALTHY=$(docker ps --filter "health=unhealthy" -q | wc -l)

    if [ -d "/var/lib/docker" ] || [ -d "/var/lib/containerd" ]; then
        D_DISK_BYTES=$(du -sx -B1 /var/lib/docker /var/lib/containerd 2>/dev/null | awk '{s+=$1} END{print s}')
        if [ -n "$D_DISK_BYTES" ] && [ "$D_DISK_BYTES" -gt 0 ]; then
            D_DISK_GB=$(echo "$D_DISK_BYTES" | awk '{printf "%.2f", $1/1024^3}')
            D_DISK_USAGE="$D_DISK_GB"
            D_DISK_UNIT="GB"
        else
            D_DISK_USAGE="未知"
            D_DISK_UNIT=""
        fi
    else
        D_DISK_USAGE="未知"
        D_DISK_UNIT=""
    fi

    if [ $HEALTHY -gt 0 ] || [ $UNHEALTHY -gt 0 ]; then
        D_STATUS="运行中 ${D_RUNNING_COUNT}/${D_TOTAL_COUNT} 健康 ${HEALTHY}/${D_RUNNING_COUNT} 镜像 ${D_IMAGES} 占用 ${D_DISK_USAGE}${D_DISK_UNIT}"
    else
        D_STATUS="运行中 ${D_RUNNING_COUNT}/${D_TOTAL_COUNT} 镜像 ${D_IMAGES} 占用 ${D_DISK_USAGE}${D_DISK_UNIT}"
    fi
else
    D_STATUS="⚠️ Docker 未安装"
    DOCKER_VER="未安装"
    COMPOSE_VER="未安装"
fi

# 输出界面
echo -e "${GREEN}👋 欢迎回来, ${USER_NAME}!${RESET}"
echo -e "${CYAN}------------------------------------------------------------${RESET}"
echo -e "⏰ 当前时间:${RESET}    ${CYAN}${CURRENT_DATE} (${WEEKDAY})${RESET}"
echo -e "⌛ 运行时间:${RESET}    ${CYAN}${UPTIME}${RESET}"
echo -e "🧠 CPU 使用:${RESET}    ${CYAN}${CPU_USAGE} ($(nproc)核)${RESET}"
echo -e "📊 系统负载:${RESET}    ${CYAN}${LOAD_AVG}${RESET}"
echo -e "💾 内存使用:${RESET}    ${CYAN}${MEM_INFO}${RESET}"
echo -e "🗂 磁盘使用:${RESET}    ${CYAN}${DISK_INFO}${RESET}"
echo -e "🔄 系统更新:${RESET}    ${CYAN}${LAST_UPDATE}${RESET}"
echo -e "🖥 系统版本:${RESET}    ${CYAN}${OS_VER}${RESET}"
echo -e "🐧 内核版本:${RESET}    ${CYAN}${KERNEL_VER}${RESET}"
echo -e "🐳 Docker 版本:${RESET}    ${CYAN}${DOCKER_VER}${RESET}"
echo -e "🔧 Compose 版本:${RESET}   ${CYAN}${COMPOSE_VER}${RESET}"
echo -e "🌍 IPv4地址:${RESET}   ${CYAN}${IPV4_ADDRESS:-无}${RESET}"
echo -e "🌐 IPv6地址:${RESET}   ${CYAN}${IPV6_ADDRESS:-无}${RESET}"
echo -e "🏷️ 主机名:${RESET}   ${CYAN}${HOSTNAME}${RESET}"
echo -e "📡 运营商:${RESET}   ${CYAN}${ISP_INFO}${RESET}"
echo -e "🔌 TCP连接数:${RESET}   ${CYAN}${TCP_TOTAL}${RESET}"
echo -e "📬 UDP套接字:${RESET}   ${CYAN}${UDP_SOCKETS}${RESET}"
echo -e "⚙️ 总进程数:${RESET}    ${CYAN}${TOTAL_PROCESSES}${RESET}"
echo -e "👤 用户进程:${RESET}    ${CYAN}${USER_PROCESSES}${RESET}"
echo -e "$output${RESET}"
echo -e "${CYAN}------------------------------------------------------------${RESET}"

# Docker 统计
echo -e "${YELLOW}🐳 Docker 状态:${RESET} ${D_STATUS}"
if command -v docker &> /dev/null; then
running_list=$(docker ps --format "{{.Names}}\t{{.Status}}" | sort)
if [ -n "$running_list" ]; then
    echo "$running_list" | while IFS=$'\t' read -r name uptime; do
        chinese_status=$(fmt_docker_status "$uptime")
        printf "  ${GREEN}●${RESET} %-20s ${CYAN}%s${RESET}\n" "$name" "$chinese_status"
    done
fi
exited_list=$(docker ps -a --filter "status=exited" --filter "status=created" --format "{{.Names}}\t{{.Status}}" | sort)
if [ -n "$exited_list" ]; then
    echo "$exited_list" | while IFS=$'\t' read -r name status; do
        chinese_status=$(fmt_docker_status "$status")
        printf "  ${RED}●${RESET} %-20s ${RED}%s${RESET}\n" "$name" "$chinese_status"
    done
fi
fi

# 最近登录记录
echo -e "\n${YELLOW}🛡 最近登录记录:${RESET}"
declare -A MONTH_MAP=(
    [Jan]="1月 1"   [Feb]="2月 2"   [Mar]="3月 3"
    [Apr]="4月 4"   [May]="5月 5"   [Jun]="6月 6"
    [Jul]="7月 7"   [Aug]="8月 8"   [Sep]="9月 9"
    [Oct]="10月 10" [Nov]="11月 11" [Dec]="12月 12"
    [1月]="1月 1"   [2月]="2月 2"   [3月]="3月 3"
    [4月]="4月 4"   [5月]="5月 5"   [6月]="6月 6"
    [7月]="7月 7"   [8月]="8月 8"   [9月]="9月 9"
    [10月]="10月 10" [11月]="11月 11" [12月]="12月 12"
)
to_chinese_month() {
    local month="${MONTH_MAP[$1]}"
    echo "${month% *}"
}
to_month_num() {
    local month="${MONTH_MAP[$1]}"
    echo "${month#* }"
}
to_chinese_weekday() {
    case "$1" in
        Mon) echo "星期一" ;; Tue) echo "星期二" ;; Wed) echo "星期三" ;;
        Thu) echo "星期四" ;; Fri) echo "星期五" ;; Sat) echo "星期六" ;;
        Sun) echo "星期日" ;; *) echo "$1" ;;
    esac
}
if command -v last &>/dev/null; then
    logs=$(last -n 5 -i -F 2>/dev/null | grep -vE '^$|reboot|wtmp' | head -n 3)
    if [ -n "$logs" ]; then
        echo "$logs" | while IFS= read -r line; do
            user=$(echo "$line" | awk '{print $1}')
            ip=$(echo "$line" | awk '{print $3}')
            if ! [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && ! [[ "$ip" =~ : ]]; then
                ip=""
            fi
            weekday_en=$(echo "$line" | awk '{print $4}')
            month_en=$(echo "$line" | awk '{print $5}')
            day=$(echo "$line" | awk '{print $6}')
            time=$(echo "$line" | awk '{print $7}')
            weekday_cn=$(to_chinese_weekday "$weekday_en")
            month_cn=$(to_chinese_month "$month_en")
            printf "  %-8s %-15s  %s %s %s %s\n" "$user" "$ip" "$weekday_cn" "$month_cn" "$day" "$time"
        done
    else
        echo "  未找到 SSH 登录记录"
    fi
elif command -v journalctl &>/dev/null; then
    logs=$(journalctl -u ssh --no-pager -n 50 2>/dev/null | grep "Accepted" | tail -n 3 | tac)
    if [ -n "$logs" ]; then
        echo "$logs" | while read line; do
            month_raw=$(echo "$line" | awk '{print $1}')
            day=$(echo "$line" | awk '{print $2}')
            time=$(echo "$line" | awk '{print $3}')
            user=$(echo "$line" | sed -n 's/.*for \([^ ]*\) from .*/\1/p')
            ip=$(echo "$line" | sed -n 's/.*from \([0-9.]*\).*/\1/p')
            [ -z "$ip" ] && ip=$(echo "$line" | sed -n 's/.*from \([a-f0-9:]*\).*/\1/p')
            
            month_num=$(to_month_num "$month_raw")
            if [ -z "$month_num" ]; then
                month_num=1
            fi
            year=$(date +%Y)
            wd=$(date -d "$year-$month_num-$day" +%A 2>/dev/null)
            if [ -n "$wd" ]; then
                printf "  %-8s %-15s  %s %s %s %s\n" "$user" "$ip" "$wd" "$month_raw" "$day" "$time"
            fi
        done
    else
        echo "  未找到 SSH 登录记录"
    fi
else
    echo "  无法获取登录记录（last 和 journalctl 均不可用）"
fi

# 磁盘告警
if [ "$DISK_PERCENT" -ge 70 ]; then
    echo -e "\n${RED}💔 警告：磁盘使用率已达到 ${DISK_PERCENT} % ，请及时清理！${RESET}"
fi
echo ""
EOF

# 设置权限
chmod +x $TARGET_PATH
echo "✅ 安装成功！请重新连接 SSH 终端查看效果。"
