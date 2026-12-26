#!/bin/bash

# -e: 出错即退出；-o pipefail: 管道中任一命令失败即视为失败，避免 curl 下载失败却被当作成功
# 注意：未启用 -u，脚本大量变量由 read/菜单赋值，贸然启用可能在交互流程中误触未定义变量而中断
set -eo pipefail

# 脚本元信息
SCRIPT_URL="https://url.wuyang.skin/Docker"
SCRIPT_VERSION="1.5.0"
SCRIPT_AUTHOR="万物皆可盘"

# -------------------------
# 配置目录
# -------------------------
CONF_DIR="/etc/docker-toolkit"
mkdir -p "$CONF_DIR" 2>/dev/null || true

# -------------------------
# 权限检查
# -------------------------
[ "${EUID:-0}" -ne 0 ] && echo "错误：请以 root 权限运行" && exit 1

# -------------------------
# 依赖清单与命令-包名映射
# -------------------------
declare -A CMD_PKG_MAP=(
    [jq]=jq
    [nano]=nano
    [lsof]=lsof
    [watch]=procps
    [unzip]=unzip
    [zip]=zip
    [tar]=tar
    [gzip]=gzip
    [curl]=curl
    [ss]=iproute2
    [netstat]=net-tools
    [gpg]=gnupg
    [lsb_release]=lsb-release
)

# -------------------------
# runlike 相关
# -------------------------
RUNLIKE_IMAGE="wuyangdaily/runlike:latest"
RUNLIKE_PROTECT_CONTAINER="tmp-runlike-protector"

# -------------------------
# 路径与文件名常量
# -------------------------
BACKUP_DIR="/root"
RESTORE_TEMP_PREFIX="${BACKUP_DIR}/restore_temp-"
COMPOSE_FILE_NAMES=("docker-compose.yml" "docker-compose.yaml")
TEMP_DOCKER_RUN_SCRIPT="docker_run.sh"
TEMP_DOCKER_DATA_TAR="docker_data.tar.gz"
TEMP_FILTERED_SCRIPT="docker_run_filtered.sh"
LEGACY_BACKUP_TEMP_MARKERS=(
    "${BACKUP_DIR}/backup_temp"
)

# -------------------------
# Docker 镜像加速器预设
# -------------------------
DOCKER_REGISTRY_MIRROR_NAMES=(
    "毫秒"
    "1Panel"
    "耗子"
    "DaoCloud"
    "厚浪云"
)
DOCKER_REGISTRY_MIRRORS=(
    "https://docker.1ms.run"
    "https://docker.1panel.live"
    "https://hub.rat.dev"
    "https://docker.m.daocloud.io"
    "https://docker.hlmirror.com"
)

# -------------------------
# 系统优化数值
# -------------------------
INOTIFY_MAX_WATCHES=524288
INOTIFY_MAX_USER_INSTANCES=512
NOFILE_LIMIT=524288
SYSCTL_DOCKER_CONF="/etc/sysctl.d/99-docker.conf"

# -------------------------
# 默认端口与等待时间
# -------------------------
DEFAULT_SSH_PORT=22
WAIT_PROTECT_CONTAINER=1
REBOOT_COUNTDOWN_SECONDS=5
WAIT_DOCKER_SERVICE=2
WAIT_CONTAINER_REBUILD=1
WAIT_PROCESS_TERMINATE=1

# -------------------------
# Docker 日志轮转参数
# -------------------------
DOCKER_LOG_MAX_SIZE="5m"
DOCKER_LOG_MAX_FILE="3"

# -------------------------
# 系统目录保护白名单
# -------------------------
# 前缀保护：目录本身及其所有子目录都不能删（真正的系统目录）
SYSTEM_PROTECTED_DIRS=(
    "/"
    "/bin"
    "/sbin"
    "/lib"
    "/lib32"
    "/lib64"
    "/libx32"
    "/boot"
    "/dev"
    "/etc"
    "/proc"
    "/run"
    "/sys"
    "/usr"
    "/snap"
    "/var/lib/docker"
    "/var/lib/containerd"
)

# 精确保护：只保护目录本身，子目录可删（服务数据常放在这些目录下，卸载要能清干净）
SYSTEM_PROTECTED_EXACT_DIRS=(
    "/home"
    "/opt"
    "/root"
    "/srv"
    "/mnt"
    "/tmp"
    "/var"
    "/var/lib"
    "/var/log"
)

is_system_protected_dir() {
    local dir="$1"
    # 去掉末尾斜杠（根目录除外），避免 "/etc/"、"/root//" 漏判
    while [ "$dir" != "/" ] && [ "${dir%/}" != "$dir" ]; do
        dir="${dir%/}"
    done
    [ -z "$dir" ] && return 1
    local p
    for p in "${SYSTEM_PROTECTED_EXACT_DIRS[@]}"; do
        [ "$dir" = "$p" ] && return 0
    done
    for p in "${SYSTEM_PROTECTED_DIRS[@]}"; do
        # 根目录只精确匹配，否则 "/" 的前缀会误伤所有绝对路径
        if [ "$p" = "/" ]; then
            [ "$dir" = "/" ] && return 0
        elif [ "$dir" = "$p" ] || [[ "$dir" == "$p"/* ]]; then
            return 0
        fi
    done
    return 1
}

# -------------------------
# Caddy 兜底版本
# -------------------------
CADDY_DEFAULT_VERSION="v2.11.4"

# -------------------------
# Compose 标签
# -------------------------
COMPOSE_PROJECT_LABEL="com.docker.compose.project"

# -------------------------
# 操作系统检测
# -------------------------
detect_os() {
    if [ -f /etc/os-release ]; then
        . /etc/os-release
        OS="$ID"
        case "$OS" in
            archlinux) OS="arch" ;;
            opensuse-leap|opensuse-tumbleweed) OS="suse" ;;
            alpine) OS="alpine" ;;
            centos|rocky|rhel|fedora|ubuntu|debian|armbian) ;;
            *) OS=$(uname -s | tr '[:upper:]' '[:lower:]') ;;
        esac
    else
        OS=$(uname -s | tr '[:upper:]' '[:lower:]')
    fi
    export OS
}
detect_os

pause_return() {
    echo
    read -r -p "↩️ 按回车返回菜单..."
}

# 确保备份目录存在（BACKUP_DIR 默认为 /root）
ensure_root_dir() {
    if [ ! -d "$BACKUP_DIR" ]; then
        echo "📁 $BACKUP_DIR 目录不存在，正在创建..."
        mkdir -p "$BACKUP_DIR"
        echo "✅ $BACKUP_DIR 目录已创建"
    fi
}

get_beijing_time() {
    TZ='Asia/Shanghai' date +"%Y%m%d_%H%M%S"
}

get_server_ips() {
    local ips=()
    if command -v ip &>/dev/null; then
        mapfile -t ips < <(ip -4 -o addr show 2>/dev/null | awk '$2!="lo"{split($4,a,"/"); print a[1]}')
    elif command -v hostname &>/dev/null; then
        mapfile -t ips < <(hostname -I 2>/dev/null | tr ' ' '\n' | grep -v '^$')
    fi

    local public_ip=""
    if command -v curl &>/dev/null; then
        public_ip=$(curl -s -m 2 ifconfig.me 2>/dev/null || curl -s -m 2 ip.sb 2>/dev/null || true)
    fi

    local result=()
    if [ ${#ips[@]} -gt 0 ]; then
        result+=("${ips[@]}")
    fi
    if [ -n "$public_ip" ]; then
        result+=("$public_ip")
    fi

    if [ ${#result[@]} -eq 0 ]; then
        echo "（无法自动获取IP，请手动输入）"
    else
        printf '%s' "${result[*]}"
    fi
}

# -------------------------
# 包安装函数
# -------------------------
install_packages() {
    local pkgs=("$@")
    case "$OS" in
        ubuntu|debian|armbian)
            apt update || true
            apt install -y "${pkgs[@]}" || true
            ;;
        centos|rocky|fedora|rhel)
            if command -v dnf >/dev/null 2>&1; then
                dnf install -y "${pkgs[@]}" || true
            else
                yum install -y "${pkgs[@]}" || true
            fi
            ;;
        arch)
            pacman -Sy --noconfirm "${pkgs[@]}" || true
            ;;
        suse)
            zypper install -y "${pkgs[@]}" || true
            ;;
        alpine)
            apk add "${pkgs[@]}" || true
            ;;
        *)
            echo "⚠️ 无法自动安装 ${pkgs[*]}，请手动安装后重试"
            return 1
            ;;
    esac
}

# -------------------------
# 依赖检查
# -------------------------
ensure_cmd() {
    local cmd="$1"
    local pkg="${CMD_PKG_MAP[$cmd]:-$cmd}"

    command -v "$cmd" >/dev/null 2>&1 && return 0

    echo "📦 缺少 $cmd，正在安装 $pkg ..."
    install_packages "$pkg" || return 1

    hash -r 2>/dev/null || true
    command -v "$cmd" >/dev/null 2>&1
}

ensure_cmds() {
    local cmd pkg
    local -a missing_cmds=()
    local -a missing_pkgs=()

    for cmd in "$@"; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            missing_cmds+=("$cmd")
            pkg="${CMD_PKG_MAP[$cmd]:-$cmd}"
            missing_pkgs+=("$pkg")
        fi
    done

    [ ${#missing_cmds[@]} -eq 0 ] && return 0

    echo "📦 检测到缺少依赖: ${missing_cmds[*]}，正在自动安装..."
    install_packages "${missing_pkgs[@]}" || return 1

    hash -r 2>/dev/null || true
    for cmd in "${missing_cmds[@]}"; do
        command -v "$cmd" >/dev/null 2>&1 || {
            echo "⚠️ $cmd 安装失败"
            return 1
        }
    done

    return 0
}

require_docker() {
    command -v docker >/dev/null 2>&1 || {
        echo "⚠️ Docker 未安装，请先安装。"
        return 1
    }
    docker info >/dev/null 2>&1 || {
        echo "⚠️ Docker 服务未运行，请先启动 Docker。"
        return 1
    }
    return 0
}

ensure_docker_and_cmds() {
    require_docker || return 1
    ensure_cmds "$@"
}

ensure_nano_installed() {
    ensure_cmd nano
}

# -------------------------
# 格式化容器状态
# -------------------------
format_container_status() {
    local status="$1"
    if [[ "$status" == Up* ]]; then
        echo "🟢 运行中"
    elif [[ "$status" == Exited* ]]; then
        echo "🔴 已停止"
    elif [[ "$status" == Created* ]]; then
        status=$(localize_time_ago "${status/Created/已创建}")
        echo "🟡 $status"
    elif [[ "$status" == Restarting* ]]; then
        status=$(localize_time_ago "${status/Restarting/重启中}")
        echo "🟡 $status"
    elif [[ "$status" == Paused* ]]; then
        echo "🟡 已暂停"
    elif [[ "$status" == Dead* ]]; then
        echo "🟡 已死亡"
    else
        echo "🟡 $status"
    fi
}

get_compose_cmd() {
    if docker compose version >/dev/null 2>&1; then
        echo "docker compose"
    elif command -v docker-compose >/dev/null 2>&1; then
        echo "docker-compose"
    else
        return 1
    fi
}

container_exists() {
    local name=$1
    docker ps -a --format "{{.Names}}" | grep -qx "$name"
}

get_container_image() {
    local name=$1
    docker inspect -f '{{.Config.Image}}' "$name" 2>/dev/null
}

get_container_bind_source_by_dest() {
    local inspect_file=$1
    local dest=$2
    jq -r --arg dest "$dest" '
        .[0].Mounts[]?
        | select(.Type=="bind" and .Destination==$dest)
        | .Source
    ' "$inspect_file" | head -n1
}

infer_data_dir_from_container() {
    local service=$1
    local container=$2
    local inspect_file
    inspect_file=$(mktemp)

    docker inspect "$container" > "$inspect_file"

    local result="/root"
    case "$service" in
        npm)
            local data_src
            data_src=$(get_container_bind_source_by_dest "$inspect_file" "/data")
            if [ -n "$data_src" ] && [ "$data_src" != "null" ]; then
                result=$(dirname "$data_src")
            fi
            ;;
        portainer)
            local data_src
            data_src=$(get_container_bind_source_by_dest "$inspect_file" "/data")
            if [ -n "$data_src" ] && [ "$data_src" != "null" ]; then
                result="$data_src"
            fi
            ;;
        lucky)
            local conf_src
            conf_src=$(get_container_bind_source_by_dest "$inspect_file" "/app/conf")
            if [ -n "$conf_src" ] && [ "$conf_src" != "null" ]; then
                result="$conf_src"
            fi
            ;;
        *)
            local first_bind
            first_bind=$(jq -r '.[0].Mounts[]? | select(.Type=="bind") | .Source' "$inspect_file" | head -n1 || true)
            if [ -n "$first_bind" ] && [ "$first_bind" != "null" ]; then
                result="$first_bind"
            fi
            ;;
    esac

    rm -f "$inspect_file"
    echo "$result"
}

save_service_config() {
    local service=$1
    local image=$2
    local data_dir=$3
    local extra_params=${4:-}
    cat > "$CONF_DIR/${service}.conf" <<EOF
IMAGE=$(printf '%q' "$image")
DATA_DIR=$(printf '%q' "$data_dir")
EXTRA_PARAMS=$(printf '%q' "$extra_params")
EOF
}

load_service_config() {
    local service=$1
    if [ -f "$CONF_DIR/${service}.conf" ]; then
        # shellcheck disable=SC1090
        source "$CONF_DIR/${service}.conf"
        return 0
    fi
    return 1
}

remove_service_config() {
    local service=$1
    rm -f "$CONF_DIR/${service}.conf"
}

# 构造 docker run 命令到全局数组 SERVICE_RUN_CMD，调用方用 "${SERVICE_RUN_CMD[@]}" 执行，避免 eval 拼接执行
build_service_run_cmd() {
    local service=$1
    local image=$2
    local container_name=$3
    local data_dir=$4

    case "$service" in
        npm)
            SERVICE_RUN_CMD=(docker run -d --name "$container_name" --restart=always -p 80:80 -p 81:81 -p 443:443 -v "${data_dir}/data:/data" -v "${data_dir}/letsencrypt:/etc/letsencrypt" "$image")
            ;;
        portainer)
            SERVICE_RUN_CMD=(docker run -d --name "$container_name" --restart=always -p 9000:9000 -v "$data_dir:/data" -v /var/run/docker.sock:/var/run/docker.sock "$image")
            ;;
        lucky)
            SERVICE_RUN_CMD=(docker run -d --name "$container_name" --network host --restart=always -v "$data_dir:/app/conf" -v /var/run/docker.sock:/var/run/docker.sock "$image")
            ;;
        *)
            return 1
            ;;
    esac
}

# -------------------------
# 通用服务安装函数
# -------------------------
install_service() {
    require_docker || return

    local service=$1
    local display_name=$2
    local default_name=$3
    local image=$4
    shift 4

    echo "📂 配置 $display_name 数据目录"
    local data_dir_prompt="请输入宿主机数据目录（回车退出安装）: "
    local data_dir
    read -r -p "$data_dir_prompt" data_dir
    [ -z "$data_dir" ] && echo "⚠️ 退出安装" && return

    mkdir -p "$data_dir" || true
    if [ "$service" = "npm" ]; then
        mkdir -p "${data_dir}/data" "${data_dir}/letsencrypt" || true
    fi

    local container_name="$default_name"
    if container_exists "$container_name"; then
        echo "⚠️ 检测到已存在容器: $container_name"
        read -r -p "是否删除旧容器并重新安装？(Y/N): " confirm
        [[ ! "$confirm" =~ ^[Yy]$ ]] && echo "已取消安装" && return
        docker stop "$container_name" >/dev/null 2>&1 || true
        docker rm "$container_name" >/dev/null 2>&1 || true
        echo "✅ 已删除旧容器"
    fi

    if ! build_service_run_cmd "$service" "$image" "$container_name" "$data_dir"; then
        echo "⚠️ 未知的服务类型: $service"
        return 1
    fi
    "${SERVICE_RUN_CMD[@]}" || echo "⚠️ $display_name 启动失败，请检查端口或镜像"

    local extra_params
    case "$service" in
        npm) extra_params="-p 80:80 -p 81:81 -p 443:443 -v ${data_dir}/data:/data -v ${data_dir}/letsencrypt:/etc/letsencrypt" ;;
        portainer) extra_params="-p 9000:9000 -v ${data_dir}:/data -v /var/run/docker.sock:/var/run/docker.sock" ;;
        lucky) extra_params="--network host -v ${data_dir}:/app/conf -v /var/run/docker.sock:/var/run/docker.sock" ;;
    esac
    save_service_config "$service" "$image" "$data_dir" "$extra_params" || true

    local server_ips
    server_ips=$(get_server_ips)
    local ip_list=()
    if [ -n "$server_ips" ]; then
        read -ra ip_list <<< "$server_ips"
    fi

    echo "✅ $display_name 安装完成"
    case "$service" in
        npm)
            if [ ${#ip_list[@]} -gt 0 ]; then
                echo -e "\033[1;32m🔗 访问地址（使用任一 IP 均可）：\033[0m"
                echo "─────────────────────────────────"
                for ip in "${ip_list[@]}"; do
                    echo -e "  \033[1;36m➜ http://${ip}:81\033[0m"
                done
                echo "─────────────────────────────────"
            else
                echo "🔗 访问 http://<您的服务器IP>:81"
            fi
            # echo -e "\033[1;33m🔑 默认登录信息\033[0m"
            # echo "  👤 账号：admin@example.com"
            # echo "  🔑 密码：changeme"
            # echo -e "\033[1;31m⚠️ 首次登录后请立即修改账号密码！\033[0m"
            ;;
        portainer)
            if [ ${#ip_list[@]} -gt 0 ]; then
                echo -e "\033[1;32m🔗 访问地址（使用任一 IP 均可）：\033[0m"
                echo "─────────────────────────────────"
                for ip in "${ip_list[@]}"; do
                    echo -e "  \033[1;36m➜ http://${ip}:9000\033[0m"
                done
                echo "─────────────────────────────────"
            else
                echo "🔗 访问 http://<您的服务器IP>:9000"
            fi
            ;;
        lucky)
            if [ ${#ip_list[@]} -gt 0 ]; then
                echo -e "\033[1;32m🔗 访问地址（使用任一 IP 均可）：\033[0m"
                echo "─────────────────────────────────"
                for ip in "${ip_list[@]}"; do
                    echo -e "  \033[1;36m➜ http://${ip}:16601\033[0m"
                done
                echo "─────────────────────────────────"
            else
                echo "🔗 访问 http://<您的服务器IP>:16601"
            fi
            echo -e "\033[1;33m🔑 默认登录信息\033[0m"
            echo "  👤 账号：666"
            echo "  🔑 密码：666"
            echo -e "\033[1;31m⚠️ 首次登录后请立即修改账号密码！\033[0m"
            ;;
    esac
}

# -------------------------
# 通用服务更新函数
# -------------------------
update_docker_service() {
    require_docker || return

    local service=$1
    local display_name=$2
    local default_name=$3

    local image_keyword=""
    case "$service" in
        npm)       image_keyword="nginx-proxy-manager" ;;
        portainer) image_keyword="portainer" ;;
        lucky)     image_keyword="lucky" ;;
        *)         image_keyword="" ;;
    esac

    local actual_container=""
    if [ -n "$image_keyword" ]; then
        actual_container=$(docker ps -a --format "{{.Names}} {{.Image}}" | grep -i "$image_keyword" | head -n1 | awk '{print $1}' || true)
    fi

    if [ -z "$actual_container" ]; then
        if load_service_config "$service" && container_exists "$default_name"; then
            actual_container="$default_name"
        fi
    fi

    if [ -z "$actual_container" ]; then
        echo "⚠️ 未找到 $display_name 的安装配置，且没有检测到运行中的容器。请先安装。"
        return
    fi

    echo "🔄 正在更新 $display_name ..."
    echo "📦 检测到容器: $actual_container"

    local IMAGE DATA_DIR
    IMAGE=$(get_container_image "$actual_container")
    DATA_DIR=$(infer_data_dir_from_container "$service" "$actual_container")

    if [ "$service" = "npm" ] && [ "$DATA_DIR" = "/root" ]; then
        local inspect_file
        inspect_file=$(mktemp)
        docker inspect "$actual_container" > "$inspect_file"
        local lets_src
        lets_src=$(get_container_bind_source_by_dest "$inspect_file" "/etc/letsencrypt")
        rm -f "$inspect_file"
        if [ -n "$lets_src" ] && [ "$lets_src" != "null" ]; then
            DATA_DIR=$(dirname "$lets_src")
        fi
    fi

    if [ -z "$IMAGE" ] || [ -z "$DATA_DIR" ]; then
        echo "⚠️ 无法获取镜像或数据目录，更新失败"
        return 1
    fi

    save_service_config "$service" "$IMAGE" "$DATA_DIR" "" || true

    if container_exists "$actual_container"; then
        echo "📌 停止并删除旧容器: $actual_container"
        docker stop "$actual_container" >/dev/null 2>&1 || true
        docker rm "$actual_container" >/dev/null 2>&1 || true
    fi

    echo "📥 拉取最新镜像: $IMAGE"
    docker pull "$IMAGE" || {
        echo "⚠️ 镜像拉取失败"
        return 1
    }

    echo "🚀 重新创建容器（名称: $default_name）..."
    if ! build_service_run_cmd "$service" "$IMAGE" "$default_name" "$DATA_DIR"; then
        echo "⚠️ 未知的服务类型: $service"
        return 1
    fi
    "${SERVICE_RUN_CMD[@]}" || {
        echo "⚠️ 重建容器失败"
        return 1
    }

    echo "✅ $display_name 更新完成"
}

# -------------------------
# 通用服务卸载函数
# -------------------------
uninstall_docker_service() {
    require_docker || return

    local service=$1
    local display_name=$2
    local default_name=$3
    local default_image=$4

    local image_keyword=""
    case "$service" in
        npm)       image_keyword="nginx-proxy-manager" ;;
        portainer) image_keyword="portainer" ;;
        lucky)     image_keyword="lucky" ;;
        *)         image_keyword="" ;;
    esac

    local actual_container=""
    if [ -n "$image_keyword" ]; then
        actual_container=$(docker ps -a --format "{{.Names}} {{.Image}}" | grep -i "$image_keyword" | head -n1 | awk '{print $1}' || true)
    fi
    if [ -z "$actual_container" ] && container_exists "$default_name"; then
        actual_container="$default_name"
    fi

    local config_exists_flag=false
    if [ -f "$CONF_DIR/${service}.conf" ]; then
        config_exists_flag=true
        load_service_config "$service" || true
    fi

    local image_to_remove="$default_image"
    local data_dir_to_remove=""
    if [ "$config_exists_flag" = true ]; then
        [ -n "${IMAGE:-}" ] && image_to_remove="$IMAGE"
        [ -n "${DATA_DIR:-}" ] && data_dir_to_remove="$DATA_DIR"
    fi

    if [ -z "$actual_container" ] && [ "$config_exists_flag" = false ]; then
        echo "⚠️ $display_name 未安装，无需卸载。"
        return
    fi

    echo "⚠️ 即将卸载 $display_name (容器: ${actual_container:-未找到}, 镜像: $image_to_remove)"
    if [ -n "$data_dir_to_remove" ] && [ -d "$data_dir_to_remove" ]; then
        echo "📂 数据目录: $data_dir_to_remove"
    fi
    read -r -p "确认彻底卸载并删除所有相关数据？(Y/N): " confirm
    [[ ! "$confirm" =~ ^[Yy]$ ]] && echo "已取消" && return 0

    if [ -n "$actual_container" ]; then
        echo "🗑 删除容器: $actual_container"
        docker stop "$actual_container" >/dev/null 2>&1 || true
        docker rm "$actual_container" >/dev/null 2>&1 || true
    fi

    if docker image inspect "$image_to_remove" &>/dev/null; then
        echo "🗑 删除镜像: $image_to_remove"
        docker rmi "$image_to_remove" 2>/dev/null || echo "⚠️ 镜像被其他容器引用，跳过删除"
    fi

    if [ "$config_exists_flag" = true ]; then
        remove_service_config "$service"
        if [ -n "$data_dir_to_remove" ] && [ -d "$data_dir_to_remove" ]; then
            if is_system_protected_dir "$data_dir_to_remove"; then
                echo "⚠️ 跳过系统目录 $data_dir_to_remove（安全保护）"
            else
                rm -rf "$data_dir_to_remove"
                echo "✅ 已删除数据目录 $data_dir_to_remove"
            fi
        fi
    fi

    echo "✅ $display_name 卸载完成"
}

# -------------------------
# 智能 Docker 源
# -------------------------
get_docker_sources() {
    SOURCES=()

    local base_urls=(
        "https://download.docker.com"
        "https://mirrors.aliyun.com/docker-ce"
        "https://mirrors.ustc.edu.cn/docker-ce"
        "https://mirrors.tuna.tsinghua.edu.cn/docker-ce"
        "https://repo.huaweicloud.com/docker-ce"
        "https://download.daocloud.io/docker-ce"
        "https://mirrors.163.com/docker-ce"
        "https://mirrors.cloud.tencent.com/docker-ce"
        "https://mirror.sjtu.edu.cn/docker-ce"
        "https://mirrors.zju.edu.cn/docker-ce"
        "https://mirrors.nju.edu.cn/docker-ce"
        "https://mirrors.sustech.edu.cn/docker-ce"
        "https://mirrors.nwafu.edu.cn/docker-ce"
        "https://mirror.nyist.edu.cn/docker-ce"
        "https://mirrors.hit.edu.cn/docker-ce"
    )

    case "$OS" in
        ubuntu|debian)
            for url in "${base_urls[@]}"; do
                SOURCES+=("$url/linux/$OS")
            done
            ;;
        armbian)
            for url in "${base_urls[@]}"; do
                SOURCES+=("$url/linux/debian")
            done
            ;;
        centos|rocky|rhel)
            for url in "${base_urls[@]}"; do
                SOURCES+=("$url/linux/centos")
            done
            ;;
        fedora)
            for url in "${base_urls[@]}"; do
                SOURCES+=("$url/linux/fedora")
            done
            ;;
        arch)
            SOURCES=("https://archlinux.org/packages/community/x86_64/docker")
            ;;
        suse)
            SOURCES=("https://download.opensuse.org/repositories/Virtualization:containers/openSUSE_Leap_15.5/")
            ;;
        alpine)
            SOURCES=("official")
            ;;
        *)
            SOURCES=("official")
            ;;
    esac
    export SOURCES
}

show_versions() {
    if command -v docker >/dev/null 2>&1; then
        DOCKER_VER=$(docker --version 2>/dev/null | awk '{print $3}' | sed 's/,//' || true)
        if docker compose version >/dev/null 2>&1; then
            COMPOSE_VER=$(docker compose version --short 2>/dev/null || true)
        elif command -v docker-compose >/dev/null 2>&1; then
            COMPOSE_VER=$(docker-compose version --short 2>/dev/null)
        else
            COMPOSE_VER="未安装"
        fi
        echo "🐳 Docker 版本: $DOCKER_VER"
        echo "🔧 Compose 版本: $COMPOSE_VER"
    else
        echo "⚠️ Docker 未安装"
    fi
}

# -------------------------
# 备份相关依赖检查
# -------------------------
check_backup_deps() {
    ensure_docker_and_cmds jq tar gzip unzip zip
}

# -------------------------
# runlike 辅助
# -------------------------
check_runlike() {
    if ! docker image inspect "$RUNLIKE_IMAGE" &>/dev/null; then
        echo "📥 正在拉取 runlike 镜像（用于生成容器启动命令）..."
        docker pull "$RUNLIKE_IMAGE" || { echo "⚠️ 拉取 runlike 镜像失败"; return 1; }
    fi
    return 0
}

# -------------------------
# Compose 文件查找与临时目录判断
# -------------------------
find_compose_files() {
    local dir="${1:-$BACKUP_DIR}"
    local args=()
    local first=true
    local name
    for name in "${COMPOSE_FILE_NAMES[@]}"; do
        if [ "$first" = true ]; then
            args+=(-name "$name")
            first=false
        else
            args+=(-o -name "$name")
        fi
    done
    find "$dir" -type f \( "${args[@]}" \) 2>/dev/null
}

is_legacy_backup_temp() {
    local path="$1"
    local marker
    [[ "$path" == *"${RESTORE_TEMP_PREFIX}"* ]] && return 0
    for marker in "${LEGACY_BACKUP_TEMP_MARKERS[@]}"; do
        [[ "$path" == *"$marker"* ]] && return 0
    done
    return 1
}

# -------------------------
# 容器选择（单选 / 多选）
# -------------------------
select_containers() {
    local mode="${1:-single}"
    local prompt="$2"
    local containers
    containers=$(docker ps -a --format "{{.Names}}\t{{.Status}}\t{{.Image}}" 2>/dev/null | sort || true)

    if [ -z "$containers" ]; then
        echo "⚠️ 没有找到任何容器" >&2
        return 1
    fi

    local names=()
    local i=1

    echo "$prompt" >&2
    echo "--------------------------------------------------------------------------------------------" >&2
    printf "%-4s %-25s %-20s %s\n" "序号" "容器名" "状态" "镜像" >&2
    echo "--------------------------------------------------------------------------------------------" >&2

    while IFS=$'\t' read -r name status image; do
        [ -z "$name" ] && continue
        status=$(format_container_status "$status")
        names+=("$name")
        printf "%-4s %-25s %-20s %s\n" "$i" "$name" "$status" "$image" >&2
        ((i++))
    done <<< "$containers"

    echo "--------------------------------------------------------------------------------------------" >&2

    if [ "$mode" = "multi" ]; then
        echo "📦 支持单选或多选（用空格分隔，如: 1 或 1 3 5）" >&2
    fi
    echo "0) 取消" >&2

    read -r -p "请输入序号: " sel

    if [ "$mode" = "multi" ]; then
        if [[ "$sel" == "0" ]]; then
            echo "已取消" >&2
            return 1
        fi

        if [[ -z "$sel" ]] || ! [[ "$sel" =~ ^[0-9\ ]+$ ]]; then
            echo "⚠️ 无效选择" >&2
            return 1
        fi

        local selected=()
        local n
        for n in $sel; do
            if [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le ${#names[@]} ]; then
                selected+=("${names[$((n-1))]}")
            fi
        done

        if [ ${#selected[@]} -eq 0 ]; then
            echo "⚠️ 无效选择" >&2
            return 1
        fi

        echo "${selected[@]}"
        return 0
    fi

    if [[ -z "$sel" ]]; then
        echo "⚠️ 无效选择" >&2
        return 1
    fi
    if [[ ! "$sel" =~ ^[0-9]+$ ]] || [ "$sel" -eq 0 ] || [ "$sel" -gt ${#names[@]} ]; then
        echo "已取消" >&2
        return 1
    fi

    echo "${names[$((sel-1))]}"
    return 0
}

# ==================== 通用辅助函数 ====================
# 保护 runlike 镜像
protect_runlike_container() {
    local protect_container="$RUNLIKE_PROTECT_CONTAINER"
    docker rm -f "$protect_container" 2>/dev/null || true
    local need_protect=false
    if docker image inspect "$RUNLIKE_IMAGE" &>/dev/null; then
        need_protect=true
        echo "🛡️ 正在创建保护容器，防止 runlike 镜像被误删..." >&2
        docker run -d --restart=always --name "$protect_container" "$RUNLIKE_IMAGE" tail -f /dev/null >/dev/null 2>&1 || true
        sleep "$WAIT_PROTECT_CONTAINER"
        if ! docker ps --format "{{.Names}}" | grep -q "^$protect_container$"; then
            docker rm -f "$protect_container" 2>/dev/null
            docker run -d --restart=always --name "$protect_container" "$RUNLIKE_IMAGE" /bin/sh -c "while true; do sleep 1000; done" >/dev/null 2>&1 || true
        fi
        echo "✅ 保护容器已运行" >&2
    fi
    echo "$need_protect"
}

remove_protect_container() {
    local protect_container="$RUNLIKE_PROTECT_CONTAINER"
    docker rm -f "$protect_container" >/dev/null 2>&1 && echo "🛡️ 已移除保护容器"
}

# 将当前非 root 用户加入 docker 组
add_user_to_docker_group() {
    local REAL_USER
    REAL_USER=$(logname 2>/dev/null || echo "${SUDO_USER:-}")
    if [ -n "$REAL_USER" ] && [ "$REAL_USER" != "root" ] && id "$REAL_USER" &>/dev/null; then
        if [ "$OS" = "alpine" ]; then
            addgroup "$REAL_USER" docker 2>/dev/null || true
        else
            usermod -aG docker "$REAL_USER" || true
        fi
        echo "✅ 已将用户 $REAL_USER 加入 docker 组"
    fi
}

# 启用并启动 docker 服务（各发行版安装流程共用）
enable_docker_service() {
    systemctl enable --now docker >/dev/null 2>&1 || true
}

# 删除 Docker 数据目录（卸载流程各发行版分支共用）
remove_docker_data_dirs() {
    rm -rf /var/lib/docker /var/lib/containerd
}

# 下载文件，带重试与超时（各下载点共用）
# 用法：download <url> <输出文件>，失败返回非零
download() {
    local url=$1
    local output=$2
    curl -fsSL --retry 3 --retry-delay 2 --connect-timeout 10 --max-time 120 "$url" -o "$output"
}

# 检查目标目录所在分区可用空间是否足够
# 用法：require_disk_space <目录> <需要 KB> <用途说明>；不足返回 1 并打印提示
require_disk_space() {
    local dir="$1"
    local need_kb="$2"
    local purpose="$3"
    local avail_kb
    avail_kb=$(df -k --output=avail "$dir" 2>/dev/null | tail -n1 | tr -d ' ' || true)
    if [ -z "$avail_kb" ]; then
        echo "⚠️ 无法获取 $dir 的磁盘空间信息，跳过检查" >&2
        return 0
    fi
    if [ "$avail_kb" -lt "$need_kb" ]; then
        echo "⚠️ 磁盘空间不足：$purpose 需要约 $((need_kb / 1024))MB，可用仅 $((avail_kb / 1024))MB" >&2
        return 1
    fi
    return 0
}

# 内核更新后提示重启（更新流程各发行版分支共用）
reboot_if_kernel_updated() {
    if [ -f /var/run/reboot-required ]; then
        echo "⚠️ 检测到内核更新，${REBOOT_COUNTDOWN_SECONDS} 秒后自动重启，按 Ctrl+C 取消..."
        sleep "$REBOOT_COUNTDOWN_SECONDS"
        sync
        reboot
    fi
}

# 把一条 shell 命令字符串按词法切分成数组（尊重单双引号与反斜杠，不执行命令替换）
# 用法：shell_split "命令字符串" 数组名
# 注意：只做词法切分，$()、反引号等不会被执行；双引号内的反斜杠换行按字面保留（runlike 不输出这种形式）
shell_split() {
    local input="$1"
    local -n out_arr="$2"
    out_arr=()
    local i=0 len=${#input} c word n
    local in_single=false in_double=false has_word=false
    word=""
    while [ $i -lt $len ]; do
        c="${input:$i:1}"
        if [ "$in_single" = true ]; then
            if [ "$c" = "'" ]; then
                in_single=false
            else
                word+="$c"
            fi
        elif [ "$in_double" = true ]; then
            if [ "$c" = '"' ]; then
                in_double=false
            elif [ "$c" = '\' ]; then
                n="${input:$((i+1)):1}"
                case "$n" in
                    '$'|'`'|'"'|'\')
                        word+="$n"
                        i=$((i+1))
                        ;;
                    *) word+="$c" ;;
                esac
            else
                word+="$c"
            fi
        else
            case "$c" in
                "'") in_single=true; has_word=true ;;
                '"') in_double=true; has_word=true ;;
                '\')
                    n="${input:$((i+1)):1}"
                    if [ -n "$n" ]; then
                        word+="$n"
                        i=$((i+1))
                    fi
                    has_word=true
                    ;;
                ' '|$'\t'|$'\n')
                    if [ "$has_word" = true ]; then
                        out_arr+=("$word")
                        word=""
                        has_word=false
                    fi
                    ;;
                *) word+="$c"; has_word=true ;;
            esac
        fi
        i=$((i+1))
    done
    if [ "$has_word" = true ]; then
        out_arr+=("$word")
    fi
}

# 把英文相对时间翻译为中文（容器状态格式化共用）
localize_time_ago() {
    local s="$1"
    s="${s//seconds ago/秒前}"
    s="${s//minutes ago/分钟前}"
    s="${s//hours ago/小时前}"
    s="${s//days ago/天前}"
    s="${s//weeks ago/周前}"
    s="${s//months ago/月前}"
    s="${s//years ago/年前}"
    echo "$s"
}

# APT 安装 Docker 组件（docker_apt_operation 正常路径与公钥修复重试路径共用）
apt_install_docker() {
    DEBIAN_FRONTEND=noninteractive apt-get install -y \
        -o Dpkg::Options::="--force-confdef" \
        -o Dpkg::Options::="--force-confold" \
        docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin >/dev/null 2>&1
}

# 打印 APT/dpkg 手动修复提示（多处共用）
# 用法：print_apt_fix_hint [提示语]；默认提示语为 "💡 请手动修复："
print_apt_fix_hint() {
    local intro="${1:-💡 请手动修复：}"
    echo "$intro"
    echo "   sudo dpkg --configure -a"
    echo "   sudo apt --fix-broken install"
    echo "   sudo apt upgrade -y"
}

# APT 升级全部软件包并清理依赖（正常路径与公钥修复重试路径共用）
# 参数：$1=升级日志文件；成功返回 0，失败返回 1（调用方自行打印失败详情）
apt_upgrade_all() {
    local log="$1"
    set +e
    DEBIAN_FRONTEND=noninteractive apt-get upgrade -y \
        -o Dpkg::Options::="--force-confdef" \
        -o Dpkg::Options::="--force-confold" 2>&1 | tee "$log"
    local upgrade_status=${PIPESTATUS[0]}
    set -e
    if [ "$upgrade_status" -eq 0 ]; then
        echo -e "\n🧹 自动清理不需要的依赖包..."
        apt-get autoremove -y -qq 2>/dev/null || true
        dpkg -l 2>/dev/null | awk '/^rc/ {print $2}' | xargs -r apt purge -y >/dev/null 2>&1 || true
        return 0
    fi
    return 1
}

# Docker 安装/更新（APT 系列）
docker_apt_operation() {
    local op="$1"
    local src
    local apt_update_log="/tmp/apt_update.log"
    local apt_upgrade_log="/tmp/apt_upgrade.log"

    local dpkg_audit
    dpkg_audit=$(dpkg --audit 2>&1)
    if [ -n "$dpkg_audit" ]; then
        echo "⚠️ 检测到 dpkg 状态异常，正在尝试修复..."
        dpkg --configure -a || true
        apt --fix-broken install -y || true
        dpkg_audit=$(dpkg --audit 2>&1)
        if [ -n "$dpkg_audit" ]; then
            echo "⚠️ dpkg 修复失败，请手动运行：sudo dpkg --configure -a"
            return 1
        fi
        echo "✅ dpkg 状态已修复"
    fi

    for src in "${SOURCES[@]}"; do
        echo "🔍 尝试使用源: $src"
        rm -f /etc/apt/keyrings/docker.gpg /etc/apt/keyrings/docker.asc
        rm -f /etc/apt/sources.list.d/docker.list
        local KEYRING
        local codename
        codename=$(lsb_release -cs)

        if [[ "$src" == "https://download.docker.com/linux/ubuntu" ]] || [[ "$src" == "https://download.docker.com/linux/debian" ]]; then
            KEYRING="/etc/apt/keyrings/docker.asc"
            if download "$src/gpg" "$KEYRING" 2>/dev/null; then
                chmod a+r "$KEYRING" || true
                echo "deb [arch=$(dpkg --print-architecture) signed-by=$KEYRING] $src $codename stable" > /etc/apt/sources.list.d/docker.list
            else
                echo "⚠️ 官方源 GPG 密钥下载失败，尝试下一个源"
                continue
            fi
        else
            KEYRING="/etc/apt/keyrings/docker.gpg"
            if download "$src/gpg" /tmp/docker.gpg 2>/dev/null; then
                gpg --dearmor -o "$KEYRING" < /tmp/docker.gpg 2>/dev/null || true
                rm -f /tmp/docker.gpg
                chmod a+r "$KEYRING" || true
                echo "deb [arch=$(dpkg --print-architecture) signed-by=$KEYRING] $src $codename stable" > /etc/apt/sources.list.d/docker.list
            else
                echo "⚠️ 镜像源 GPG 密钥下载失败，尝试下一个"
                continue
            fi
        fi

        apt update 2>&1 | tee "$apt_update_log"
        local apt_update_status=${PIPESTATUS[0]}

        if [ "$apt_update_status" -eq 0 ]; then
            if [ "$op" = "install" ]; then
                echo "📦 正在安装 Docker 组件..."
                if apt_install_docker; then
                    echo "✅ 成功从源 $src 安装 Docker"
                    rm -f "$apt_update_log" "$apt_upgrade_log"
                    return 0
                else
                    echo "⚠️ 源 $src 安装失败，尝试下一个"
                    continue
                fi
            else
                if apt-cache madison docker-ce 2>/dev/null | grep -qF "$src"; then
                    echo -e "\n📦 正在升级系统所有软件包..."
                    if apt_upgrade_all "$apt_upgrade_log"; then
                        echo -e "\n✅ 成功从源 $src 更新系统及 Docker"
                        rm -f "$apt_update_log" "$apt_upgrade_log"
                        return 0
                    else
                        echo "⚠️ 系统升级失败（不是源的问题）。错误详情："
                        tail -n 20 "$apt_upgrade_log"
                        print_apt_fix_hint "💡 请尝试手动修复："
                        rm -f "$apt_update_log" "$apt_upgrade_log"
                        return 1
                    fi
                else
                    echo "⚠️ 源 $src 未提供 docker-ce 包信息，尝试下一个"
                    continue
                fi
            fi
        else
            if grep -q "NO_PUBKEY" "$apt_update_log"; then
                missing_key=$(grep -oP 'NO_PUBKEY\s+\K[0-9A-F]+' "$apt_update_log" 2>/dev/null | head -1 || true)
                echo "🔑 缺少公钥 $missing_key，尝试自动导入..."
                curl -fsSL --retry 3 --connect-timeout 10 --max-time 60 https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor > /etc/apt/keyrings/docker.gpg 2>/dev/null
                if [ -s /etc/apt/keyrings/docker.gpg ]; then
                    echo "✅ 重新导入公钥成功"
                    apt update 2>&1 | tee "$apt_update_log"
                    local retry_status=${PIPESTATUS[0]}
                    if [ "$retry_status" -eq 0 ]; then
                        if [ "$op" = "install" ]; then
                            if apt_install_docker; then
                                echo "✅ 成功从源 $src 安装 Docker"
                                rm -f "$apt_update_log" "$apt_upgrade_log"
                                return 0
                            else
                                echo "⚠️ 公钥修复后安装仍然失败，尝试下一个源"
                            fi
                        else
                            if apt_upgrade_all "$apt_upgrade_log"; then
                                echo "✅ 成功从源 $src 更新系统及 Docker"
                                rm -f "$apt_update_log" "$apt_upgrade_log"
                                return 0
                            else
                                echo "⚠️ 公钥修复后系统升级仍然失败"
                                tail -n 20 "$apt_upgrade_log"
                                rm -f "$apt_update_log" "$apt_upgrade_log"
                                return 1
                            fi
                        fi
                    else
                        echo "⚠️ 公钥修复后 apt update 仍然失败，尝试下一个源"
                    fi
                else
                    echo "⚠️ 公钥修复失败，尝试下一个源"
                fi
            else
                echo "⚠️ apt update 失败，尝试下一个源"
            fi
        fi
    done

    rm -f "$apt_update_log" "$apt_upgrade_log"
    return 1
}

# Docker 安装/更新（YUM/DNF 系列）
docker_yum_operation() {
    local op="$1"
    local src
    local pkg_upgrade_log="/tmp/pkg_upgrade.log"
    # dnf 与 yum 的命令基本一致（dnf 用 upgrade，yum 用 update），用变量统一，避免两套重复分支
    local pkg_mgr upgrade_cmd
    if command -v dnf >/dev/null 2>&1; then
        pkg_mgr=dnf
        upgrade_cmd=upgrade
    else
        pkg_mgr=yum
        upgrade_cmd=update
    fi

    for src in "${SOURCES[@]}"; do
        echo "🔍 尝试使用源: $src"
        rm -f /etc/yum.repos.d/docker-ce.repo
        if download "$src/docker-ce.repo" /etc/yum.repos.d/docker-ce.repo 2>/dev/null; then
            if [ "$op" = "install" ]; then
                if "$pkg_mgr" -y install docker-ce docker-ce-cli containerd.io docker-compose-plugin >/dev/null 2>&1; then
                    echo "✅ 成功从源 $src 安装 Docker"
                    return 0
                else
                    echo "⚠️ 源 $src 安装失败，尝试下一个"
                fi
            else
                if "$pkg_mgr" makecache -y 2>/dev/null && "$pkg_mgr" list docker-ce &>/dev/null; then
                    echo -e "\n📦 正在升级系统所有软件包..."
                    set +e
                    "$pkg_mgr" "$upgrade_cmd" -y 2>&1 | tee "$pkg_upgrade_log"
                    local pkg_status=${PIPESTATUS[0]}
                    set -e
                    if [ "$pkg_status" -eq 0 ]; then
                        echo -e "\n🧹 自动清理不需要的依赖包..."
                        "$pkg_mgr" autoremove -y 2>/dev/null || true
                        echo -e "\n✅ 成功从源 $src 更新系统及 Docker"
                        rm -f "$pkg_upgrade_log"
                        return 0
                    else
                        echo "⚠️ 系统升级失败（不是源的问题）。错误详情："
                        tail -n 20 "$pkg_upgrade_log"
                        echo "💡 请手动修复后重试"
                        rm -f "$pkg_upgrade_log"
                        return 1
                    fi
                else
                    echo "⚠️ 源 $src 未提供 docker-ce 包或 makecache 失败"
                fi
            fi
        else
            echo "⚠️ 源 $src repo 文件下载失败，尝试下一个"
        fi
    done
    return 1
}

# 清理 Arch 孤立依赖包（docker_other_operation 的 arch 分支用）
cleanup_arch_orphans() {
    local orphan_pkgs
    orphan_pkgs=$(pacman -Qdtq 2>/dev/null || true)
    if [ -n "$orphan_pkgs" ]; then
        local -a pkgs
        read -ra pkgs <<< "$orphan_pkgs"
        pacman -Rns "${pkgs[@]}" --noconfirm 2>/dev/null || true
    fi
}

# Arch/SUSE/Alpine
docker_other_operation() {
    local op="$1"
    case "$OS" in
        arch)
            if [ "$op" = "install" ]; then
                pacman -Sy --noconfirm docker docker-compose
            else
                pacman -Syu --noconfirm
            fi
            enable_docker_service
            echo "🧹 自动清理不需要的依赖包..."
            cleanup_arch_orphans
            echo "✅ 操作完成"
            return 0
            ;;
        suse)
            zypper refresh
            if [ "$op" = "install" ]; then
                zypper install -y docker docker-compose
            else
                zypper update -y
            fi
            enable_docker_service
            echo "🧹 自动清理不需要的依赖包..."
            zypper -n rm -u 2>/dev/null || true
            echo "✅ 操作完成"
            return 0
            ;;
        alpine)
            apk update || true
            if [ "$op" = "install" ]; then
                apk add --no-cache docker docker-compose
            else
                apk upgrade || true
            fi
            echo "🧹 自动清理不需要的依赖包..."
            apk autoremove 2>/dev/null || true
            echo "✅ 操作完成"
            return 0
            ;;
        *)
            echo "⚠️ 不支持的系统类型"
            return 1
            ;;
    esac
}

# ===================== 主菜单选项 1：安装 Docker & Compose =====================
install_docker() {
    echo "🚀 安装 Docker & Compose..."

# -------------------------
# 自动优化 inotify 上限
# -------------------------
if command -v sysctl >/dev/null 2>&1; then
    CURRENT_WATCHES=$(sysctl -n fs.inotify.max_user_watches 2>/dev/null || echo 0)
    if [ "$CURRENT_WATCHES" -lt "$INOTIFY_MAX_WATCHES" ]; then
        echo "⚠️ inotify 上限较低（当前 $CURRENT_WATCHES），自动调整到 $INOTIFY_MAX_WATCHES"
        [ -f "$SYSCTL_DOCKER_CONF" ] && echo "ℹ️ 将覆盖已有 sysctl 优化配置"
        cat > "$SYSCTL_DOCKER_CONF" <<EOF
fs.inotify.max_user_watches=${INOTIFY_MAX_WATCHES}
fs.inotify.max_user_instances=${INOTIFY_MAX_USER_INSTANCES}
EOF
        sysctl --system >/dev/null 2>&1 || true
        echo "✅ inotify 已优化"
    else
        echo "ℹ️ inotify 已达推荐值（$CURRENT_WATCHES）"
    fi
fi

# -------------------------
# 自动优化文件描述符
# -------------------------
CURRENT_NOFILE=$(ulimit -n)
if [ "$CURRENT_NOFILE" -lt "$NOFILE_LIMIT" ]; then
    echo "⚠️ 文件描述符过低（当前 $CURRENT_NOFILE），自动调整到 $NOFILE_LIMIT"
    sed -i '/^\*\s\+soft\s\+nofile/d' /etc/security/limits.conf || true
    sed -i '/^\*\s\+hard\s\+nofile/d' /etc/security/limits.conf || true
    echo "* soft nofile ${NOFILE_LIMIT}" >> /etc/security/limits.conf || true
    echo "* hard nofile ${NOFILE_LIMIT}" >> /etc/security/limits.conf || true
    sed -i '/DefaultLimitNOFILE/d' /etc/systemd/system.conf || true
    sed -i '/DefaultLimitNOFILE/d' /etc/systemd/user.conf || true
    echo "DefaultLimitNOFILE=${NOFILE_LIMIT}" >> /etc/systemd/system.conf || true
    echo "DefaultLimitNOFILE=${NOFILE_LIMIT}" >> /etc/systemd/user.conf || true
    systemctl daemon-reexec 2>/dev/null || true
    ulimit -n "$NOFILE_LIMIT" 2>/dev/null || true
    echo "✅ 文件描述符已优化"
    echo "ℹ️ 当前会话已生效，永久生效需重新登录"
else
    echo "ℹ️ 文件描述符已达推荐值（$CURRENT_NOFILE）"
fi

echo "=============================="
echo "ℹ️ inotify 当前值: $(sysctl -n fs.inotify.max_user_watches)"
echo "ℹ️ 文件描述符当前值: $(ulimit -n)"
echo "=============================="

    get_docker_sources

    # ---------- arch / suse / alpine ----------
    case "$OS" in
        arch|suse|alpine)
            docker_other_operation "install"
            add_user_to_docker_group
            echo "✅ 安装完成"
            return 0
            ;;
    esac

    # ---------- Ubuntu / Debian / Armbian ----------
    if [[ "$OS" =~ ^(ubuntu|debian|armbian)$ ]]; then
        if [ -n "$(dpkg --audit 2>&1)" ]; then
            echo "⚠️ 检测到 dpkg 状态异常，正在尝试修复..."
            dpkg --configure -a || true
            apt --fix-broken install -y || true
        fi

        apt update 2>&1 | tee /tmp/apt_update.log
        echo -e "\n📦 正在升级系统所有软件包..."
        # 复用 apt_upgrade_all（成功时内部已做 autoremove 清理；日志仍为 /tmp/apt_upgrade.log）
        if ! apt_upgrade_all /tmp/apt_upgrade.log; then
            echo "⚠️ 系统升级失败（不是源的问题），错误详情："
            tail -n 20 /tmp/apt_upgrade.log
            print_apt_fix_hint
        fi

        apt install -y ca-certificates curl gnupg lsb-release || true
        mkdir -p /etc/apt/keyrings

        if docker_apt_operation "install"; then
            enable_docker_service
            add_user_to_docker_group
            echo "✅ 安装完成"
            return 0
        else
            echo "⚠️ 所有 Docker 源均不可用，请检查网络"
            return 1
        fi
    fi

    # ---------- CentOS / Rocky / RHEL / Fedora ----------
    if [[ "$OS" =~ ^(centos|rocky|rhel|fedora)$ ]]; then
        echo -e "\n📦 正在升级系统所有软件包..."
        # 复用 docker_yum_operation "update"（成功时内部已做 autoremove 清理；
        # 升级日志改用其内部的 /tmp/pkg_upgrade.log，失败详情由它自行打印）
        # 注意：升级失败不中断安装，继续走下面的 Docker 安装流程
        if ! docker_yum_operation "update"; then
            echo "⚠️ 系统升级失败，继续安装 Docker（可稍后手动升级）"
        fi
        if command -v dnf >/dev/null 2>&1; then
            dnf -y install dnf-plugins-core || true
        else
            yum -y install yum-utils || true
        fi

        if docker_yum_operation "install"; then
            enable_docker_service
            add_user_to_docker_group
            echo "✅ 安装完成"
            return 0
        else
            echo "⚠️ 所有 Docker 源均不可用，请检查网络"
            return 1
        fi
    fi

    echo "⚠️ 不支持的操作系统: $OS"
    return 1
}

# ===================== 主菜单选项 2：更新 Docker & Compose =====================
update_docker() {
    require_docker || return 1

    echo "🔄 更新 Docker & Compose..."
    get_docker_sources

    # ---------- arch / suse / alpine ----------
    case "$OS" in
        arch|suse|alpine)
            docker_other_operation "update"
            systemctl restart docker 2>/dev/null || true
            show_versions
            reboot_if_kernel_updated
            echo "✅ 系统及 Docker 更新完成"
            return 0
            ;;
    esac

    # ---------- Ubuntu/Debian/Armbian ----------
    if [[ "$OS" =~ ^(ubuntu|debian|armbian)$ ]]; then
        if docker_apt_operation "update"; then
            systemctl restart docker 2>/dev/null || true
            echo "✅ 系统及 Docker 更新完成"
            show_versions
            reboot_if_kernel_updated
            return 0
        else
            echo "⚠️ 更新失败，请查看上方错误详情"
            return 1
        fi
    fi

    # ---------- CentOS/Rocky/RHEL/Fedora ----------
    if [[ "$OS" =~ ^(centos|rocky|rhel|fedora)$ ]]; then
        if docker_yum_operation "update"; then
            systemctl restart docker 2>/dev/null || true
            echo "✅ 系统及 Docker 更新完成"
            show_versions
            reboot_if_kernel_updated
            return 0
        else
            echo "⚠️ 更新失败，请查看上方错误详情"
            return 1
        fi
    fi

    echo "⚠️ 不支持的操作系统: $OS"
    return 1
}

# ===================== 主菜单选项 3：管理 Docker & Compose =====================
# 创建 Docker Compose
new_compose() {
    local compose_cmd
    compose_cmd=$(get_compose_cmd) || { echo "⚠️ 未找到 docker compose / docker-compose"; return; }

    echo "请输入 Compose 项目路径，将在此目录下创建 docker-compose.yml 文件"
    read -r -p "项目路径: " project_dir
    if [ -z "$project_dir" ]; then
        echo "⚠️ 未输入路径"
        return
    fi

    local dir_created_by_us=false
    if [ ! -d "$project_dir" ]; then
        mkdir -p "$project_dir" || { echo "⚠️ 无法创建路径 $project_dir"; return; }
        dir_created_by_us=true
        echo "📁 已创建目录: $project_dir"
    else
        echo "📁 使用已有目录: $project_dir"
    fi

    local original_dir="$PWD"
    cd "$project_dir" || return

    local compose_file="$project_dir/${COMPOSE_FILE_NAMES[0]}"

    echo "📝 正在编辑配置文件: $compose_file"
    ensure_nano_installed || { cd "$original_dir" >/dev/null || true; return; }

    nano "$compose_file" || true

    if [ ! -f "$compose_file" ] || [ ! -s "$compose_file" ]; then
        echo "⚠️ 配置文件不存在或为空，未保存有效内容"
        if [ "$dir_created_by_us" = true ]; then
            cd "$original_dir" >/dev/null || true
            rm -rf "$project_dir"
            echo "🗑 已删除新建的目录: $project_dir"
        else
            echo "ℹ️ 目录 '$project_dir' 已保留（未创建有效 compose 文件）"
            cd "$original_dir" >/dev/null || true
        fi
        return
    fi

    echo "🔍 正在验证配置文件语法..."
    if ! $compose_cmd -f "$compose_file" config >/dev/null 2>&1; then
        echo "⚠️ 配置文件语法错误："
        $compose_cmd -f "$compose_file" config 2>&1 | head -10
        echo "💡 请修正上述错误后重新运行本选项"
        cd "$original_dir" >/dev/null || true
        return
    fi

    echo "🚀 正在启动 Compose 服务..."
    if $compose_cmd -f "$compose_file" up -d --remove-orphans; then
        echo "✅ Compose 服务已启动"
    else
        echo "⚠️ 启动 Compose 服务失败，请检查配置文件语法"
    fi
    cd "$original_dir" >/dev/null || true
}

# -------------------------
# 备份核心函数：打包数据卷 + 生成启动脚本
# 参数：容器名称数组，输出zip文件名（不含路径），返回zip文件完整路径
# -------------------------
backup_containers_core() {
    local -n containers_ref=$1
    local zip_filename="$2"
    local temp_dir
    temp_dir=$(mktemp -d)
    # 异常退出（set -e / Ctrl-C）时兜底清理；正常返回前先解除
    trap 'rm -rf "$temp_dir"' EXIT
    local success=0

    if ! check_runlike; then
        trap - EXIT
        rm -rf "$temp_dir"
        return 1
    fi

    local data_tar="$TEMP_DOCKER_DATA_TAR"
    local start_script="$TEMP_DOCKER_RUN_SCRIPT"

    local volume_paths_file="${temp_dir}/volume_paths.txt"
    > "$volume_paths_file"

    cat > "${temp_dir}/${start_script}" << 'EOF'
#!/bin/bash
set -e
# Auto-generated by Docker Toolkit Backup

EOF

    for container in "${containers_ref[@]}"; do
        if ! docker ps -a --format "{{.Names}}" | grep -qx "$container"; then
            echo "⚠️ 容器 $container 不存在，跳过" >&2
            continue
        fi

        echo "🐳 处理容器: $container"

        docker inspect "$container" --format '{{range .Mounts}}{{.Source}}{{"\n"}}{{end}}' >> "$volume_paths_file" || true

        local run_cmd
        run_cmd=$(docker run --rm -v /var/run/docker.sock:/var/run/docker.sock "$RUNLIKE_IMAGE" "$container" 2>/dev/null || true)
        if [ -z "$run_cmd" ]; then
            echo "⚠️ 无法为容器 $container 生成启动命令，跳过" >&2
            continue
        fi
        local clean_cmd
        clean_cmd=$(echo "$run_cmd" | sed -E 's/--hostname=[^ ]+ //g; s/--mac-address=[^ ]+ //g' || true)

        echo "" >> "${temp_dir}/${start_script}"
        echo "echo \"🚀 正在启动容器: $container\"" >> "${temp_dir}/${start_script}"
        echo "$clean_cmd" >> "${temp_dir}/${start_script}"
    done

    sort -u "$volume_paths_file" -o "$volume_paths_file" || true
    sed -i '/^[[:space:]]*$/d' "$volume_paths_file" || true
    # 命名卷在 inspect 里是裸名（如 webdata），du/tar 按当前目录解析会失败；解析成 Docker 实际路径
    local resolved_paths_file="${temp_dir}/volume_paths_resolved.txt"
    while IFS= read -r vol_path; do
        if [[ "$vol_path" = /* ]]; then
            echo "$vol_path"
        else
            echo "/var/lib/docker/volumes/$vol_path/_data"
        fi
    done < "$volume_paths_file" > "$resolved_paths_file" || true
    mv "$resolved_paths_file" "$volume_paths_file" || true

    if [ -s "$volume_paths_file" ]; then
        echo "📦 打包数据卷（绝对路径）..."
        local data_size_kb
        data_size_kb=$(xargs -d '\n' -a "$volume_paths_file" du -sb 2>/dev/null | awk '{s+=$1} END {print int(s/1024)+1}' || true)
        [ -z "$data_size_kb" ] && data_size_kb=0
        if ! require_disk_space "$temp_dir" "$data_size_kb" "打包数据卷" || ! require_disk_space "$BACKUP_DIR" "$data_size_kb" "创建备份文件"; then
            echo "⚠️ 磁盘空间不足，取消备份" >&2
            success=1
        elif ! tar -czpf "${temp_dir}/${data_tar}" -P -C / -T "$volume_paths_file" 2>/dev/null; then
            echo "⚠️ 打包数据卷失败" >&2
            success=1
        fi
    else
        echo "⚠️ 没有发现任何数据卷，将创建空数据包" >&2
        touch "${temp_dir}/${data_tar}"
    fi

    if [ $success -eq 0 ]; then
        cd "$temp_dir" || { success=1; cd - >/dev/null || true; }
        if [ $success -eq 0 ]; then
            if zip -r -9 "${BACKUP_DIR}/${zip_filename}" . >/dev/null; then
                echo "✅ 备份文件已创建: ${BACKUP_DIR}/${zip_filename}"
            else
                echo "⚠️ 创建 zip 文件失败" >&2
                success=1
            fi
        fi
        cd - >/dev/null || true
    fi

    trap - EXIT
    rm -rf "$temp_dir"
    return $success
}

# 备份 Docker 容器
backup_containers_menu() {
    ensure_root_dir
    check_backup_deps || return 1

    local containers
    containers=$(docker ps -a --format "{{.Names}}\t{{.Status}}\t{{.Image}}" 2>/dev/null | sort || true)
    if [ -z "$containers" ]; then
        echo "⚠️ 没有找到任何容器"
        return 1
    fi

    local names=()
    local i=1
    echo "📦 请选择要备份的容器："
    echo "--------------------------------------------------------------------------------------------"
    printf "%-4s %-25s %-20s %s\n" "序号" "容器名" "状态" "镜像"
    echo "--------------------------------------------------------------------------------------------"
    while IFS=$'\t' read -r name status image; do
        [ -z "$name" ] && continue
        status=$(format_container_status "$status")
        names+=("$name")
        printf "%-4s %-25s %-20s %s\n" "$i" "$name" "$status" "$image"
        ((i++))
    done <<< "$containers"
    echo "--------------------------------------------------------------------------------------------"
    echo "📦 输入序号（多选空格分隔，A 备份全部，0 取消）"
    read -r -p "请选择: " sel

    if [[ -z "$sel" ]]; then
        echo "⚠️ 无效选择"
        return 1
    fi

    if [[ "$sel" =~ ^[Aa]$ ]]; then
        local time_str
        time_str=$(get_beijing_time)
        local zip_name="Docker-${time_str}.zip"
        local all_names=()
        while IFS= read -r name; do
            all_names+=("$name")
        done < <(docker ps -a --format "{{.Names}}" | sort)
        if [ ${#all_names[@]} -eq 0 ]; then
            echo "⚠️ 没有容器可备份"
            return 1
        fi
        echo "📦 开始备份所有容器..."
        if backup_containers_core all_names "$zip_name"; then
            echo "💡 恢复方法：将文件传输到目标服务器 ${BACKUP_DIR} 目录，在本工具中选择「恢复 Docker 容器」即可"
        else
            echo "⚠️ 备份过程中出现错误"
        fi
        return 0
    fi

    if [[ "$sel" == "0" ]]; then
        echo "已取消"
        return 0
    fi

    local selected_indices=()
    for token in $sel; do
        if [[ "$token" =~ ^[0-9]+$ ]] && [ "$token" -ge 1 ] && [ "$token" -le ${#names[@]} ]; then
            selected_indices+=("$token")
        fi
    done

    if [ ${#selected_indices[@]} -eq 0 ]; then
        echo "⚠️ 无效选择"
        return 1
    fi

    local selected_names=()
    for idx in "${selected_indices[@]}"; do
        selected_names+=("${names[$((idx-1))]}")
    done

    local time_str
    time_str=$(get_beijing_time)
    local zip_name
    if [ ${#selected_names[@]} -eq 1 ]; then
        zip_name="${selected_names[0]}-${time_str}.zip"
    else
        local names_joined
        names_joined=$(printf "%s_" "${selected_names[@]}")
        names_joined=${names_joined%_}
        zip_name="${names_joined}-${time_str}.zip"
    fi

    echo "📦 开始备份选中的容器: ${selected_names[*]}"
    if backup_containers_core selected_names "$zip_name"; then
        echo "💡 恢复方法：将文件传输到目标服务器 ${BACKUP_DIR} 目录，在本工具中选择「恢复 Docker 容器」即可"
    else
        echo "⚠️ 备份过程中出现错误"
    fi
}

# 校验恢复用数据包：拒绝路径穿越与指向系统关键目录的条目
# 参数：$1=tar.gz 路径；失败返回 1 并打印原因
# 注意：合法条目是备份时记录的容器数据卷绝对路径（如 /data/xxx、/root/xxx），
# 系统目录（/etc、/usr、/bin 等）不可能合法地作为数据卷出现，因此直接拒绝
validate_restore_tar() {
    local tar_file="$1"
    local entries
    entries=$(tar -tzf "$tar_file" 2>/dev/null) || {
        echo "⚠️ 无法读取数据包内容，备份可能已损坏"
        return 1
    }
    local entry norm
    while IFS= read -r entry; do
        [ -z "$entry" ] && continue
        norm="${entry#./}"
        norm="${norm#/}"
        # 拒绝 .. 成分
        if [[ "$norm" == ".." || "$norm" == ../* || "$norm" == */../* || "$norm" == */.. ]]; then
            echo "⚠️ 数据包包含非法路径: $entry"
            return 1
        fi
        # 拒绝系统关键目录；/root 下只拦敏感的隐藏目录，/root 本身的数据卷是合法的
        case "$norm" in
            etc|etc/*|usr|usr/*|bin|bin/*|sbin|sbin/*|lib|lib/*|lib64|lib64/*|lib32|lib32/*|boot|boot/*|dev|dev/*|proc|proc/*|sys|sys/*|run|run/*)
                echo "⚠️ 数据包包含系统关键路径: $entry"
                return 1
                ;;
            root/.ssh*|root/.gnupg*|root/.aws*|root/.docker*)
                echo "⚠️ 数据包包含敏感路径: $entry"
                return 1
                ;;
        esac
    done <<< "$entries"
    # 拒绝指向系统目录的绝对符号链接与硬链接（相对链接且不含 .. 的放行）
    local line target
    while IFS= read -r line; do
        target=""
        case "$line" in
            l*) target="${line##* -> }" ;;
            h*) target="${line##* link to }" ;;
            *) continue ;;
        esac
        if [[ "$target" == /* || "$target" == *..* ]]; then
            echo "⚠️ 数据包包含危险链接: $line"
            return 1
        fi
    done < <(tar -tvzf "$tar_file" 2>/dev/null)
    return 0
}

# 恢复备份
restore_backup() {
    ensure_root_dir
    check_backup_deps || return 1

    shopt -s nullglob
    local backups=("${BACKUP_DIR}"/*.zip)
    shopt -u nullglob

    if [ ${#backups[@]} -eq 0 ]; then
        echo "⚠️ ${BACKUP_DIR} 目录没有找到任何备份文件，请先备份。"
        pause_return
        return
    fi

    echo "📦 请选择要恢复的备份文件："
    local i=1
    local f
    for f in "${backups[@]}"; do
        echo "$i) $(basename "$f") ($(du -h "$f" | cut -f1))"
        ((i++))
    done
    echo "0) 取消"

    read -r -p "请输入序号: " sel
    if [[ -z "$sel" ]]; then
        echo "⚠️ 无效选择"
        pause_return
        return
    fi
    if [[ ! "$sel" =~ ^[0-9]+$ ]] || [ "$sel" -eq 0 ] || [ "$sel" -gt ${#backups[@]} ]; then
        echo "已取消"
        pause_return
        return
    fi

    local backup_path="${backups[$((sel-1))]}"
    echo "已选择: $(basename "$backup_path")"

    local restore_root="${RESTORE_TEMP_PREFIX}$(get_beijing_time)"
    mkdir -p "$restore_root"
    echo "📂 临时解压目录: $restore_root"
    trap 'cd / >/dev/null; rm -rf "$restore_root" 2>/dev/null' EXIT
    cd "$restore_root" || { trap - EXIT; rm -rf "$restore_root"; return; }

    echo "📂 解压备份文件..."
    # zip-slip 检查：拒绝包含 .. 或绝对路径的条目
    if zipinfo -1 "$backup_path" 2>/dev/null | grep -qE '(^|/)\.\.(/|$)|^/'; then
        echo "⚠️ 备份文件包含非法路径，已拒绝恢复"
        cd - >/dev/null
        rm -rf "$restore_root"
        trap - EXIT
        return 1
    fi
    unzip -q "$backup_path" || { echo "⚠️ 解压失败"; cd - >/dev/null; rm -rf "$restore_root"; trap - EXIT; return 1; }

    local data_tar="$TEMP_DOCKER_DATA_TAR"
    local start_script="$TEMP_DOCKER_RUN_SCRIPT"

    if [ ! -f "$data_tar" ] || [ ! -f "$start_script" ]; then
        echo "⚠️ 备份文件缺少必要组件 (data.tar.gz 或 run.sh)"
        cd - >/dev/null
        rm -rf "$restore_root"
        trap - EXIT
        return 1
    fi

    local all_containers=()
    while IFS= read -r line; do
        if [[ "$line" =~ ^echo\ \"?🚀\ 正在启动容器:\ ([^\"]+)\"?$ ]]; then
            all_containers+=("${BASH_REMATCH[1]}")
        fi
    done < "$start_script"

    if [ ${#all_containers[@]} -eq 0 ]; then
        echo "⚠️ 备份脚本中未找到任何容器定义"
        cd - >/dev/null
        rm -rf "$restore_root"
        trap - EXIT
        return 1
    fi

    local existing_containers=()
    local non_existing_containers=()
    # 一次性取容器名列表，用关联数组做成员判断，避免每个容器都全量 docker ps
    declare -A existing_map=()
    local _ename
    while IFS= read -r _ename; do
        [ -n "$_ename" ] && existing_map["$_ename"]=1
    done < <(docker ps -a --format "{{.Names}}" 2>/dev/null || true)
    for cn in "${all_containers[@]}"; do
        if [[ -n "${existing_map[$cn]}" ]]; then
            existing_containers+=("$cn")
        else
            non_existing_containers+=("$cn")
        fi
    done

    local delete_existing=false
    local containers_to_restore=()

    echo "📦 备份文件中的容器列表："
    echo "--------------------------------"
    if [ ${#existing_containers[@]} -gt 0 ]; then
        echo "⚠️ 当前系统中存在的容器："
        for cn in "${existing_containers[@]}"; do
            echo "   - $cn"
        done
        echo ""
    else
        echo "✅ 没有已存在容器冲突"
        echo ""
    fi

    if [ ${#non_existing_containers[@]} -gt 0 ]; then
        echo "🆕 当前系统中不存在容器："
        for cn in "${non_existing_containers[@]}"; do
            echo "   - $cn"
        done
    else
        echo "🆕 没有需要新建的容器"
        echo ""
    fi
    echo "--------------------------------"

    if [ ${#existing_containers[@]} -eq 0 ]; then
        containers_to_restore=("${all_containers[@]}")
        delete_existing=false
        echo "⚠️ 所有容器均可直接恢复，无需删除已有容器。"
        read -r -p "是否继续恢复数据卷和所有容器？(Y/N): " confirm
        if [[ -z "$confirm" ]] || [[ ! "$confirm" =~ ^[Yy]$ ]]; then
            echo "已取消"
            cd - >/dev/null
            rm -rf "$restore_root"
            trap - EXIT
            pause_return
            return
        fi
    else
        echo "请选择操作："
        echo "  Y) 删除容器，完整恢复所有容器"
        echo "  N) 保留容器，仅恢复不存在容器"
        echo "回车) 取消恢复"
        read -r -p "请选择 [Y/N] :" confirm

        if [[ -z "$confirm" ]]; then
            echo "已取消恢复"
            cd - >/dev/null
            rm -rf "$restore_root"
            trap - EXIT
            pause_return
            return
        fi

        case "$confirm" in
            [Yy])
                delete_existing=true
                for cn in "${existing_containers[@]}"; do
                    docker rm -f "$cn" >/dev/null 2>&1 && echo "✅ 已删除容器 $cn"
                done
                containers_to_restore=("${all_containers[@]}")
                ;;
            [Nn])
                delete_existing=false
                if [ ${#non_existing_containers[@]} -eq 0 ]; then
                    echo "⚠️ 没有需要恢复的新容器，操作结束。"
                    cd - >/dev/null
                    rm -rf "$restore_root"
                    trap - EXIT
                    pause_return
                    return
                fi
                containers_to_restore=("${non_existing_containers[@]}")
                echo "ℹ️ 将恢复以下容器："
                for cn in "${containers_to_restore[@]}"; do
                    echo "  - $cn"
                done
                echo "⚠️ 警告：数据卷恢复会覆盖所有备份中的目录（包括可能被保留容器使用的目录），请确认数据无冲突或已提前备份。"
                read -r -p "是否继续恢复数据卷和新增容器？(Y/N):" continue_restore
                if [[ -z "$continue_restore" ]] || [[ ! "$continue_restore" =~ ^[Yy]$ ]]; then
                    echo "已取消"
                    cd - >/dev/null
                    rm -rf "$restore_root"
                    trap - EXIT
                    pause_return
                    return
                fi
                ;;
            *)
                echo "⚠️ 无效选择"
                cd - >/dev/null
                rm -rf "$restore_root"
                trap - EXIT
                pause_return
                return
                ;;
        esac
    fi

    echo "📦 恢复数据卷（解压到原始目录）..."
    if ! validate_restore_tar "$data_tar"; then
        cd - >/dev/null
        rm -rf "$restore_root"
        trap - EXIT
        return 1
    fi
    if ! tar -xzpf "$data_tar" -P -C /; then
        echo "⚠️ 恢复数据卷失败"
        cd - >/dev/null
        rm -rf "$restore_root"
        trap - EXIT
        return 1
    fi

    local final_script="$TEMP_FILTERED_SCRIPT"
    if [ "$delete_existing" = true ] || [ ${#existing_containers[@]} -eq 0 ]; then
        cp "$start_script" "$final_script"
    else
        cp "$start_script" "$final_script"
        local temp_script="${final_script}.tmp"
        > "$temp_script"
        local in_block=false
        local current_container=""
        local should_keep=false
        while IFS= read -r line; do
            if [[ "$line" =~ ^echo\ \"?🚀\ 正在启动容器:\ ([^\"]+)\"?$ ]]; then
                current_container="${BASH_REMATCH[1]}"
                if printf '%s\n' "${containers_to_restore[@]}" | grep -qx "$current_container"; then
                    should_keep=true
                    in_block=true
                    echo "$line" >> "$temp_script"
                else
                    should_keep=false
                    in_block=false
                fi
            elif [ "$in_block" = true ] && [ "$should_keep" = true ]; then
                echo "$line" >> "$temp_script"
            fi
        done < "$start_script"
        mv "$temp_script" "$final_script"
    fi

    if grep -q '^set -e' "$final_script"; then
        sed -i 's/^set -e/#set -e/g' "$final_script"
    fi

    chmod +x "$final_script"

    if [ ! -s "$final_script" ]; then
        echo "⚠️ 生成的启动脚本为空，没有容器需要启动？"
        cd - >/dev/null
        rm -rf "$restore_root"
        trap - EXIT
        pause_return
        return
    fi

    sed -i '/^[[:space:]]*docker[[:space:]]\+run/{/[[:space:]]\+\(-d\|--detach\)\([=[:space:]]\|$\)/! s/docker[[:space:]]\+run/docker run -d/}' "$final_script"
    sed -i "s/--label='com\.docker\.compose\.[^']*'[[:space:]]*//g" "$final_script"
    sed -i 's/^ *//;s/ *$//' "$final_script"

    echo "🔧 检查并创建所需网络..."
    sed -n -e 's/.*--network=\([^ ]*\).*/\1/p' -e 's/.*--network[[:space:]]\{1,\}\([^ ]*\).*/\1/p' "$final_script" | sort -u | while read -r net; do
        if [ -n "$net" ]; then
            if ! docker network inspect "$net" >/dev/null 2>&1; then
                echo "🌐 创建网络: $net"
                docker network create "$net" >/dev/null 2>&1 || echo "⚠️ $net 创建失败，请手动检查"
            else
                echo "✅ 网络 $net 已存在"
            fi
        fi
    done

    echo "🚀 执行启动脚本..."
    bash "$final_script" || echo "⚠️ 部分容器启动失败，请手动检查"

    cd - >/dev/null
    rm -rf "$restore_root"
    trap - EXIT
    echo "✅ 恢复操作完成"
    pause_return
}

# 查看备份文件并允许删除
list_backups() {
    ensure_root_dir
    echo "📁 位于 ${BACKUP_DIR} 目录下的备份文件："
    shopt -s nullglob
    local backups=("${BACKUP_DIR}"/*.zip)
    shopt -u nullglob

    if [ ${#backups[@]} -eq 0 ]; then
        echo "没有找到任何备份文件"
        pause_return
        return
    fi

    local i=1
    local f
    for f in "${backups[@]}"; do
        echo "$i) $(basename "$f") ($(du -h "$f" | cut -f1))"
        ((i++))
    done
    echo "0) 取消"

    read -r -p "请选择要删除的备份文件序号: " sel

    if [[ "$sel" == "0" ]]; then
        echo "已取消"
    elif [[ "$sel" =~ ^[0-9]+$ ]] && [ "$sel" -gt 0 ] && [ "$sel" -le ${#backups[@]} ]; then
        local to_delete="${backups[$((sel-1))]}"
        read -r -p "确认删除 $(basename "$to_delete") ？(Y/N): " confirm
        if [[ "$confirm" =~ ^[Yy]$ ]]; then
            rm -f "$to_delete"
            echo "✅ 已删除"
        else
            echo "已取消"
        fi
    else
        echo "⚠️ 无效选择"
    fi
    pause_return
}

# -------------------------
# 容器操作函数
# -------------------------
batch_containers_operation() {
    require_docker || return

    local op_name=$1
    local docker_cmd=$2
    local selected
    selected=$(select_containers multi "📦 请选择要${op_name}的容器：") || return
    for container in $selected; do
        echo -n "${op_name}容器 $container ... "
        if $docker_cmd "$container" >/dev/null 2>&1; then
            echo "✅ 成功"
        else
            echo "⚠️ 失败"
        fi
    done
}

# 拉取镜像并显示一行进度条：走 Docker API 拿每层下载字节数汇总，原地刷新
# 成功返回 0；失败返回 1，错误信息放在全局变量 PULL_ERROR
# API 不可用（无 curl/jq、socket 不通、私有仓库需认证、digest 引用、非终端输出）时
# 自动退回普通 docker pull，行为与原来一致（只是没有进度条）
pull_image_with_progress() {
    local image="$1"
    PULL_ERROR=""

    # 解析镜像名与标签（冒号在最后一个斜杠之后才是标签，否则是仓库端口）
    local name="$image" tag="latest"
    if [[ "$image" == *@* ]]; then
        name=""  # digest 引用直接走普通 pull
    elif [[ "${image##*/}" == *:* ]]; then
        name="${image%:*}"
        tag="${image##*:}"
    fi

    local sock=""
    case "${DOCKER_HOST:-}" in
        unix://*) sock="${DOCKER_HOST#unix://}" ;;
        "") sock="/var/run/docker.sock" ;;
    esac

    if [ -z "$name" ] || [ ! -t 1 ] || [ -z "$sock" ] || [ ! -S "$sock" ] \
        || ! command -v curl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
        local out
        if out=$(docker pull "$image" 2>&1); then
            return 0
        fi
        PULL_ERROR="$out"
        return 1
    fi

    local -A layer_cur=() layer_tot=()
    local shown=0 last_pct=-1 got_data=0 api_error=""
    local status id cur tot err
    while IFS=$'\x1f' read -r status id cur tot err; do
        got_data=1
        if [ -n "$err" ]; then
            api_error="$err"
            break
        fi
        if [ "$status" = "Downloading" ] && [ -n "$id" ] && [ -n "$tot" ] && [ "$tot" -gt 0 ] 2>/dev/null; then
            layer_cur["$id"]="$cur"
            layer_tot["$id"]="$tot"
            local sum_cur=0 sum_tot=0 k
            for k in "${!layer_tot[@]}"; do
                sum_cur=$((sum_cur + layer_cur[$k]))
                sum_tot=$((sum_tot + layer_tot[$k]))
            done
            if [ "$sum_tot" -gt 0 ]; then
                local pct=$((sum_cur * 100 / sum_tot))
                [ "$pct" -gt 100 ] && pct=100
                if [ "$pct" != "$last_pct" ]; then
                    last_pct="$pct"
                    shown=1
                    local filled=$((pct / 10)) bar="" i
                    for ((i = 0; i < 10; i++)); do
                        if [ "$i" -lt "$filled" ]; then bar+="▓"; else bar+="░"; fi
                    done
                    printf '\r   拉取：%s %d%%（%sMB / %sMB）' "$bar" "$pct" \
                        "$(awk -v b="$sum_cur" 'BEGIN{printf "%.1f", b/1048576}')" \
                        "$(awk -v b="$sum_tot" 'BEGIN{printf "%.1f", b/1048576}')"
                fi
            fi
        fi
    done < <(curl -s --connect-timeout 5 --unix-socket "$sock" -G -X POST \
        --data-urlencode "fromImage=$name" --data-urlencode "tag=$tag" \
        "http://localhost/images/create" 2>/dev/null \
        | jq -r --unbuffered '[.status // "", .id // "", .progressDetail.current // "", .progressDetail.total // "", .error // ""] | join("\u001f")' 2>/dev/null)

    if [ -n "$api_error" ] || [ "$got_data" -eq 0 ]; then
        # API 拉取失败（可能是私有仓库认证等原因），退回普通 pull 再试一次
        local out
        if out=$(docker pull "$image" 2>&1); then
            [ "$shown" -eq 1 ] && echo
            return 0
        fi
        [ "$shown" -eq 1 ] && echo
        PULL_ERROR="$out"
        return 1
    fi

    if [ "$shown" -eq 1 ]; then
        # 下载完成，进度行定格在 100%
        local sum_tot=0 k
        for k in "${!layer_tot[@]}"; do
            sum_tot=$((sum_tot + layer_tot[$k]))
        done
        local tot_mb
        tot_mb=$(awk -v b="$sum_tot" 'BEGIN{printf "%.1f", b/1048576}')
        printf '\r   拉取：▓▓▓▓▓▓▓▓▓▓ 100%%（%sMB / %sMB）\n' "$tot_mb" "$tot_mb"
    fi
    return 0
}

# 更新 Docker 容器
update_selected_containers() {
    require_docker || {
        pause_return
        return
    }

    local selected
    selected=$(select_containers multi "📦 请选择要更新的容器：") || return
    [ -z "$selected" ] && return

    ensure_cmd jq || { echo "⚠️ jq 未安装，无法解析容器信息"; pause_return; return; }
    check_runlike || { echo "⚠️ runlike 镜像拉取失败，无法重建容器"; pause_return; return; }

    for name in $selected; do
        echo "🔄 处理容器: $name"

        # 一次 inspect 取出 compose 标签、镜像名和镜像 ID，避免每个容器调 3 次 docker inspect
        local inspect_json
        inspect_json=$(docker inspect "$name" 2>/dev/null) || {
            echo "   ⚠️ 无法获取容器信息，跳过"
            continue
        }
        if [ -n "$(echo "$inspect_json" | jq -r --arg k "$COMPOSE_PROJECT_LABEL" '.[0].Config.Labels[$k] // empty')" ]; then
            echo "   ⚠️ 容器 $name 是由 Docker Compose 管理的，请使用菜单 「更新 Compose 服务」 进行更新。"
            continue
        fi

        local image
        image=$(echo "$inspect_json" | jq -r '.[0].Config.Image // empty')
        if [ -z "$image" ]; then
            echo "   ⚠️ 无法获取容器镜像，跳过"
            continue
        fi
        echo "   拉取最新镜像: $image"
        if ! pull_image_with_progress "$image"; then
            echo "   ⚠️ 拉取失败: $PULL_ERROR"
            continue
        fi

        local old_id
        local new_id
        old_id=$(echo "$inspect_json" | jq -r '.[0].Image // empty')
        new_id=$(docker inspect -f '{{.Id}}' "$image" 2>/dev/null) || { echo "   ⚠️ 无法获取新镜像 ID，跳过"; continue; }
        if [ "$old_id" != "$new_id" ]; then
            echo "   镜像已更新，准备重建容器..."

            local run_cmd
            if ! run_cmd=$(docker run --rm -v /var/run/docker.sock:/var/run/docker.sock "$RUNLIKE_IMAGE" "$name" 2>/dev/null); then
                echo "   ⚠️ 无法获取启动命令，跳过重建"
                continue
            fi

            docker rm -f "$name" >/dev/null 2>&1
            # run_cmd 由 runlike 根据容器自身配置生成；用词法解析成数组执行，不经 shell 解析，命令中的 $(...) 不会被展开
            local run_args=()
            shell_split "$run_cmd" run_args
            if [ "${run_args[0]:-}" = "docker" ] && [ "${run_args[1]:-}" = "run" ] && "${run_args[@]}" >/dev/null 2>&1; then
                echo "   ✅ 已重建 $name"

                if [ -n "$old_id" ]; then
                    local ref_count
                    ref_count=$(docker ps -a --filter "ancestor=$old_id" -q 2>/dev/null | wc -l || true)
                    if [ "$ref_count" -eq 0 ]; then
                        if docker rmi "$old_id" >/dev/null 2>&1; then
                            echo "   🗑 已删除旧镜像 $old_id"
                        else
                            echo "   ℹ️ 旧镜像 $old_id 无法删除（可能仍有依赖）"
                        fi
                    else
                        local using_names
                        using_names=$(docker ps -a --filter "ancestor=$old_id" --format "{{.Names}}" 2>/dev/null | tr '\n' ' ' || true)
                        echo "   ℹ️ 旧镜像 $old_id 被容器: $using_names使用，跳过删除"
                    fi
                fi
            else
                echo "   ⚠️ 重建失败，请手动检查"
            fi
        else
            echo "   ✅ 镜像已是最新"
        fi
    done
    echo "✅ 容器更新完成"
}

# 卸载 Docker 容器
uninstall_selected_containers() {
    require_docker || {
        pause_return
        return
    }

    local selected
    selected=$(select_containers multi "📦 请选择要卸载的容器:") || return
    [ -z "$selected" ] && return

    local containers=($selected)
    local all_images=()
    local all_volumes=()
    local all_networks=()
    declare -A container_binds

    ensure_cmd jq || { echo "⚠️ jq 未安装，无法解析容器信息"; pause_return; return; }
    echo "🔍 正在分析容器关联资源..."
    # 一次性取容器名列表，避免循环里每次都全量 docker ps
    declare -A existing_map=()
    local _ename
    while IFS= read -r _ename; do
        [ -n "$_ename" ] && existing_map["$_ename"]=1
    done < <(docker ps -a --format "{{.Names}}" 2>/dev/null || true)
    for cn in "${containers[@]}"; do
        if [[ -z "${existing_map[$cn]}" ]]; then
            echo "⚠️ 容器 $cn 不存在，跳过"
            continue
        fi

        # 一次 inspect 取出镜像、卷、绑定目录和网络，避免每个容器调 4 次 docker inspect
        local inspect_json
        inspect_json=$(docker inspect "$cn" 2>/dev/null) || continue

        local img
        img=$(echo "$inspect_json" | jq -r '.[0].Config.Image // empty')
        [ -n "$img" ] && all_images+=("$img")

        local vols
        vols=$(echo "$inspect_json" | jq -r '.[0].Mounts // [] | .[] | select(.Type == "volume") | .Name')
        for v in $vols; do
            all_volumes+=("$v")
        done

        local binds
        binds=$(echo "$inspect_json" | jq -r '.[0].Mounts // [] | .[] | select(.Type == "bind") | .Source')
        if [ -n "$binds" ]; then
            local bind_list=""
            for b in $binds; do
                [ -z "$bind_list" ] && bind_list="$b" || bind_list="$bind_list,$b"
            done
            container_binds["$cn"]="$bind_list"
        fi

        local nets
        nets=$(echo "$inspect_json" | jq -r '.[0].NetworkSettings.Networks // {} | keys[]')
        for n in $nets; do
            case "$n" in
                bridge|host|none) continue ;;
                *) all_networks+=("$n") ;;
            esac
        done
    done

    all_images=($(printf '%s\n' "${all_images[@]}" | sort -u))
    all_volumes=($(printf '%s\n' "${all_volumes[@]}" | sort -u))
    all_networks=($(printf '%s\n' "${all_networks[@]}" | sort -u))

    local used_images=()
    local used_volumes=()
    local used_networks=()

    for img in "${all_images[@]}"; do
        if docker ps -a --filter "ancestor=$img" --format "{{.Names}}" | grep -v -F -f <(printf '%s\n' "${containers[@]}") | grep -q .; then
            used_images+=("$img")
        fi
    done

    for vol in "${all_volumes[@]}"; do
        if docker ps -a --filter "volume=$vol" --format "{{.Names}}" | grep -v -F -f <(printf '%s\n' "${containers[@]}") | grep -q .; then
            used_volumes+=("$vol")
        fi
    done

    for net in "${all_networks[@]}"; do
        if docker network inspect "$net" --format '{{range .Containers}}{{.Name}}{{"\n"}}{{end}}' 2>/dev/null | grep -v -F -f <(printf '%s\n' "${containers[@]}") | grep -q .; then
            used_networks+=("$net")
        fi
    done

    local delete_images=()
    for img in "${all_images[@]}"; do
        if [[ ! " ${used_images[@]} " =~ " ${img} " ]]; then
            delete_images+=("$img")
        fi
    done

    local delete_volumes=()
    for vol in "${all_volumes[@]}"; do
        if [[ ! " ${used_volumes[@]} " =~ " ${vol} " ]]; then
            delete_volumes+=("$vol")
        fi
    done

    local delete_networks=()
    for net in "${all_networks[@]}"; do
        if [[ ! " ${used_networks[@]} " =~ " ${net} " ]]; then
            delete_networks+=("$net")
        fi
    done

    # 一次性收集待删容器之外的所有容器的挂载源，避免每条绑定都全量 docker ps + inspect
    declare -A other_binds_map=()
    declare -A selected_map=()
    local _scn
    for _scn in "${containers[@]}"; do selected_map["$_scn"]=1; done
    local _ocn _osrc
    while IFS= read -r _ocn; do
        [ -z "$_ocn" ] && continue
        [[ -n "${selected_map[$_ocn]}" ]] && continue
        while IFS= read -r _osrc; do
            [ -n "$_osrc" ] && other_binds_map["$_osrc"]=1
        done < <(docker inspect "$_ocn" --format '{{range .Mounts}}{{.Source}}{{"\n"}}{{end}}' 2>/dev/null || true)
    done < <(docker ps -a --format "{{.Names}}" 2>/dev/null || true)

    local delete_binds=()
    for cn in "${containers[@]}"; do
        if [[ -n "${container_binds[$cn]}" ]]; then
            IFS=',' read -ra bind_arr <<< "${container_binds[$cn]}"
            for b in "${bind_arr[@]}"; do
                if is_system_protected_dir "$b"; then
                    echo "⚠️ 跳过系统目录 $b（安全保护）"
                    continue
                fi
                # 精确匹配（关联数组），原 grep "^$b$" 会把 $b 当正则，路径含 . 等字符时会误匹配
                if [[ -z "${other_binds_map[$b]}" ]]; then
                    delete_binds+=("$b")
                fi
            done
        fi
    done
    if [ ${#delete_binds[@]} -gt 0 ]; then
        mapfile -t delete_binds < <(printf '%s\n' "${delete_binds[@]}" | sort -u)
    fi

    echo ""
    echo "📦 即将卸载以下 ${#containers[@]} 个容器："
    for cn in "${containers[@]}"; do
        echo "  - $cn"
    done

    echo ""
    read -r -p "⚠️ 确认彻底卸载上述容器及可清理的资源？(Y/N): " confirm
    [[ ! "$confirm" =~ ^[Yy]$ ]] && echo "已取消" && pause_return && return

    for cn in "${containers[@]}"; do
        echo ""
        echo "🗑 正在卸载: $cn"
    done

    if [ ${#delete_images[@]} -gt 0 ]; then
        echo ""
        echo "🐳 将删除以下镜像："
        for i in "${delete_images[@]}"; do
            echo "  - $i"
        done
    fi

    if [ ${#delete_binds[@]} -gt 0 ]; then
        echo ""
        echo "📂 将删除以下宿主机挂载目录："
        for d in "${delete_binds[@]}"; do
            echo "  - $d"
        done
    fi

    if [ ${#delete_volumes[@]} -gt 0 ]; then
        echo ""
        echo "💾 将删除以下数据卷："
        for v in "${delete_volumes[@]}"; do
            echo "  - $v"
        done
    fi

    if [ ${#delete_networks[@]} -gt 0 ]; then
    echo ""
    echo "🌐 将删除以下网络："
    for n in "${delete_networks[@]}"; do
        echo "  - $n"
    done
    fi

    for cn in "${containers[@]}"; do
        docker rm -f "$cn" >/dev/null 2>&1 || true
    done

    for v in "${delete_volumes[@]}"; do
        docker volume rm "$v" >/dev/null 2>&1 || true
    done

    for i in "${delete_images[@]}"; do
        docker rmi "$i" >/dev/null 2>&1 || true
    done

    for n in "${delete_networks[@]}"; do
        docker network rm "$n" >/dev/null 2>&1 || true
    done

    local deleted_dirs=()
    local current_dir parent_dir
    for d in "${delete_binds[@]}"; do
        if [ -d "$d" ]; then
            if is_system_protected_dir "$d"; then
                echo "⚠️ 跳过系统目录 $d（安全保护）"
                continue
            fi
            rm -rf "$d" 2>/dev/null || true
            current_dir="$d"
            while true; do
                parent_dir=$(dirname "$current_dir")
                if is_system_protected_dir "$parent_dir"; then
                    break
                fi
                if [ -d "$parent_dir" ] && [ -z "$(ls -A "$parent_dir" 2>/dev/null)" ]; then
                    rmdir "$parent_dir" 2>/dev/null || break
                    deleted_dirs+=("$parent_dir")
                    current_dir="$parent_dir"
                else
                    break
                fi
            done
        fi
    done

    if [ ${#deleted_dirs[@]} -gt 0 ]; then
        local unique_dirs=()
        mapfile -t unique_dirs < <(printf '%s\n' "${deleted_dirs[@]}" | sort -u)
        for dir in "${unique_dirs[@]}"; do
            echo ""
            echo "✅ 已删除空父目录 $dir"
        done
    else
        for d in "${delete_binds[@]}"; do
            if [ ! -d "$d" ]; then
                echo ""
                echo "✅ 已删除挂载目录 $d"
            fi
        done
    fi

    for cn in "${containers[@]}"; do
        echo "✅ 选中的 $cn 容器已完全卸载"
    done

    echo ""
}

# 更新 Compose 服务
update_compose_all() {
    local compose_cmd
    compose_cmd=$(get_compose_cmd) || { echo "⚠️ 未找到 docker compose / docker-compose"; pause_return; return; }

    local files=()
    local dirs=()
    while IFS= read -r file; do
        if ! is_legacy_backup_temp "$file"; then
            files+=("$file")
            dirs+=("$(dirname "$file")")
        fi
    done < <(find_compose_files "$BACKUP_DIR" | sort)

    if [ ${#files[@]} -eq 0 ]; then
        echo "⚠️ 未在 ${BACKUP_DIR} 下找到任何 docker-compose 文件"
        pause_return
        return
    fi

    echo "📦 找到以下 Compose 项目："
    echo "------------------------------------------------"
    local i=1
    for d in "${dirs[@]}"; do
        printf "%-4s %s\n" "$i" "$d"
        ((i++))
    done
    echo "------------------------------------------------"
    echo "📦 支持单选或多选（用空格分隔，如: 1 或 1 3 5）"
    echo "0) 取消"
    read -r -p "请输入序号: " sel

    if [ -z "$sel" ]; then
        echo "⚠️ 无效选择"
        pause_return
        return
    fi
    if [[ "$sel" == "0" ]]; then
        echo "已取消"
        pause_return
        return
    fi

    local selected_indices=()
    local n
    for n in $sel; do
        if [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le ${#files[@]} ]; then
            selected_indices+=("$n")
        fi
    done
    if [ ${#selected_indices[@]} -eq 0 ]; then
        if echo "$sel" | grep -qw '0'; then
            echo "已取消"
        else
            echo "⚠️ 无效选择"
        fi
        pause_return
        return
    fi

    echo "准备更新以下项目:"
    for idx in "${selected_indices[@]}"; do
        echo "  - ${dirs[$((idx-1))]}"
    done
    read -r -p "确认继续？(Y/N): " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        echo "已取消"
        pause_return
        return
    fi

    local original_dir
    original_dir=$(pwd)
    for idx in "${selected_indices[@]}"; do
        local file="${files[$((idx-1))]}"
        local dir="${dirs[$((idx-1))]}"
        echo "🔄 正在更新: $dir"
        cd "$dir" || { echo "⚠️ 无法进入目录 $dir，跳过"; continue; }
        $compose_cmd -f "$file" pull || { echo "⚠️ 拉取镜像失败: $dir"; cd "$original_dir"; continue; }
        $compose_cmd -f "$file" up -d || { echo "⚠️ 启动服务失败: $dir"; cd "$original_dir"; continue; }
        echo "✅ 已更新: $dir"
        cd "$original_dir"
    done
    echo "✅ 选中的 Compose 项目更新完成"
    pause_return
}

# 卸载 Compose 服务
uninstall_compose_all() {
    local compose_cmd
    compose_cmd=$(get_compose_cmd) || { echo "⚠️ 未找到 docker compose / docker-compose"; pause_return; return; }
    ensure_cmds jq || { echo "⚠️ jq 未安装，无法解析资源列表，请先安装 jq"; pause_return; return; }

    local files=()
    local dirs=()
    while IFS= read -r file; do
        if ! is_legacy_backup_temp "$file"; then
            files+=("$file")
            dirs+=("$(dirname "$file")")
        fi
    done < <(find_compose_files "$BACKUP_DIR" | sort)

    if [ ${#files[@]} -eq 0 ]; then
        echo "⚠️ 未在 ${BACKUP_DIR} 下找到任何 docker-compose 文件"
        pause_return
        return
    fi

    echo "📦 找到以下 Compose 项目："
    echo "------------------------------------------------"
    local i=1
    for d in "${dirs[@]}"; do
        printf "%-4s %s\n" "$i" "$d"
        ((i++))
    done
    echo "------------------------------------------------"
    echo "📦 支持单选或多选（用空格分隔，如: 1 或 1 3 5）"
    echo "0) 取消"
    read -r -p "请输入序号: " sel

    if [ -z "$sel" ]; then
        echo "⚠️ 无效选择"
        pause_return
        return
    fi
    if [[ "$sel" == "0" ]]; then
        echo "已取消"
        pause_return
        return
    fi

    local selected_indices=()
    local n
    for n in $sel; do
        if [[ "$n" =~ ^[0-9]+$ ]] && [ "$n" -ge 1 ] && [ "$n" -le ${#files[@]} ]; then
            selected_indices+=("$n")
        fi
    done
    if [ ${#selected_indices[@]} -eq 0 ]; then
        if echo "$sel" | grep -qw '0'; then
            echo "已取消"
        else
            echo "⚠️ 无效选择"
        fi
        pause_return
        return
    fi

    echo "准备卸载以下 Compose 项目:"
    for idx in "${selected_indices[@]}"; do
        echo "  - ${dirs[$((idx-1))]}"
    done
    read -r -p "⚠️ 确认彻底卸载上述容器及可清理的资源？(Y/N): " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        echo "已取消"
        pause_return
        return
    fi

    local original_dir
    original_dir=$(pwd)
    for idx in "${selected_indices[@]}"; do
        local file="${files[$((idx-1))]}"
        local dir="${dirs[$((idx-1))]}"
        echo "🗑 正在卸载: $dir"
        cd "$dir" || { echo "⚠️ 无法进入目录 $dir，跳过"; continue; }

        local containers=() networks=() volumes=() images=()
        local compose_json
        if compose_json=$($compose_cmd -f "$file" config --format json 2>/dev/null); then
            mapfile -t containers < <(echo "$compose_json" | jq -r '.services | keys[]' | sort -u)
            mapfile -t networks < <(echo "$compose_json" | jq -r '.networks // {} | .[]?.name // empty' | sort -u)
            mapfile -t volumes < <(echo "$compose_json" | jq -r '.volumes // {} | keys[]' | sort -u)
            mapfile -t images < <(echo "$compose_json" | jq -r '.services[]?.image // empty' | sort -u)
        else
            echo "⚠️ 无法解析 compose 配置，将继续执行 down -v"
        fi

        if [ ${#containers[@]} -gt 0 ]; then
            echo "📦 将删除以下容器:"
            for c in "${containers[@]}"; do
                echo "    - $c"
            done
        fi
        if [ ${#networks[@]} -gt 0 ]; then
            echo "🌐 将删除以下网络:"
            for n in "${networks[@]}"; do
                echo "    - $n"
            done
        fi
        if [ ${#volumes[@]} -gt 0 ]; then
            echo "💾 将删除以下卷:"
            for v in "${volumes[@]}"; do
                echo "    - $v"
            done
        fi
        if [ ${#images[@]} -gt 0 ]; then
            echo "🐳 将删除以下镜像:"
            for img in "${images[@]}"; do
                echo "    - $img"
            done
        fi
        echo ""

        $compose_cmd -f "$file" down -v --remove-orphans >/dev/null 2>&1
        if [ $? -ne 0 ]; then
            $compose_cmd -f "$file" down >/dev/null 2>&1
        fi

        if [ ${#images[@]} -gt 0 ]; then
            for img in "${images[@]}"; do
                docker rmi "$img" &>/dev/null || true
            done
        fi

        rm -f "$file"
        echo "✅ 已删除 docker-compose.yml"
        cd "$original_dir"
        if is_system_protected_dir "$dir" || [ "$dir" = "$BACKUP_DIR" ]; then
            echo "⚠️ 跳过系统目录 $dir（安全保护）"
        else
            rm -rf "$dir"
            echo "✅ 已删除目录 $dir"
        fi
    done
    echo "✅ 选中的 Compose 项目已完全卸载"
    pause_return
}

manage_compose() {
    while true; do
        clear
        echo "===== Docker Compose 服务管理 ====="
        echo "1) 创建 Docker Compose"
        echo "2) 备份 Docker 容器"
        echo "3) 恢复 Docker 容器"
        echo "4) 查看 Docker 备份"
        echo "5) 停止 Docker 容器"
        echo "6) 重启 Docker 容器"
        echo "7) 更新 Docker 容器"
        echo "8) 卸载 Docker 容器"
        echo "9) 更新 Compose 服务"
        echo "10) 卸载 Compose 服务"
        echo "0) 返回主菜单"
        read -r -p "请选择: " opt

        case $opt in
            1)
                ensure_nano_installed || { pause_return; continue; }
                new_compose || true
                pause_return
                ;;
            2)
                backup_containers_menu
                pause_return
                ;;
            3)
                restore_backup || true
                ;;
            4)
                list_backups || true
                ;;
            5)
                batch_containers_operation "停止" "docker stop"
                pause_return
                ;;
            6)
                batch_containers_operation "重启" "docker restart"
                pause_return
                ;;
            7)
                update_selected_containers || true
                pause_return
                ;;
            8)
                uninstall_selected_containers
                pause_return
                ;;
            9)
                update_compose_all || true
                ;;
            10)
                uninstall_compose_all || true
                ;;
            0)
                break
                ;;
            *)
                echo "⚠️ 无效选择"
                pause_return
                ;;
        esac
    done
}

# ===================== 主菜单选项 4：卸载 Docker & Compose =====================
uninstall_docker() {
    echo "⚠️ 警告：卸载 Docker & Compose 将删除所有容器、镜像、数据卷及配置文件！此操作不可逆！"
    read -r -p "确认要卸载 Docker & Compose 吗？(Y/N): " confirm
    [[ ! "$confirm" =~ ^[Yy]$ ]] && echo "已取消" && return

    echo "⚠️ 卸载 Docker & Compose..."
    systemctl stop docker 2>/dev/null || true

    case "$OS" in
        ubuntu|debian|armbian)
            apt purge -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin || true
            rm -f /etc/apt/sources.list.d/docker.list
            rm -f /etc/apt/keyrings/docker.gpg
            rm -f /etc/apt/keyrings/docker.asc
            remove_docker_data_dirs
            apt autoremove -y || true
            ;;
        centos|rocky|fedora|rhel)
            if command -v dnf >/dev/null 2>&1; then
                dnf remove -y docker-ce docker-ce-cli containerd.io docker-compose-plugin || true
            else
                yum remove -y docker-ce docker-ce-cli containerd.io docker-compose-plugin || true
            fi
            rm -f /etc/yum.repos.d/docker-ce.repo
            rm -f /etc/pki/rpm-gpg/RPM-GPG-KEY-docker-ce-*
            remove_docker_data_dirs
            ;;
        arch)
            pacman -Rns --noconfirm docker docker-compose || true
            sed -i '/docker/d' /etc/pacman.conf 2>/dev/null || true
            remove_docker_data_dirs
            ;;
        suse)
            zypper remove -y docker docker-compose || true
            zypper removerepo docker 2>/dev/null || true
            rm -f /etc/zypp/repos.d/docker-ce.repo
            remove_docker_data_dirs
            ;;
        alpine)
            apk del docker docker-compose || true
            sed -i '/docker/d' /etc/apk/repositories 2>/dev/null || true
            remove_docker_data_dirs
            ;;
        *)
            echo "⚠️ 不支持的系统，无法自动清理全部残留"
            return 1
            ;;
    esac

    echo "🗑️ Docker & Compose 已卸载"
}

# ===================== 主菜单选项 5-8：服务管理 =====================
service_menu() {
    local service=$1
    local name=$2

    while true; do
        clear
        echo "===== $name 管理 ====="
        echo "1) 安装 $name"
        echo "2) 更新 $name"
        echo "3) 卸载 $name"
        echo "0) 返回主菜单"
        read -r -p "请选择: " opt

        case $opt in
            1)
                case $service in
                    npm)       install_service "npm" "Nginx Proxy Manager" "NPM" "wuyangdaily/nginx-proxy-manager:latest" ;;
                    portainer) install_service "portainer" "Portainer" "Portainer" "6053537/portainer-ce:latest" ;;
                    lucky)     install_service "lucky" "Lucky" "Lucky" "gdy666/lucky:v3" ;;
                    panel)     install_1panel ;;
                esac
                pause_return
                ;;
            2)
                case $service in
                    npm)       update_docker_service "npm" "Nginx Proxy Manager" "NPM" ;;
                    portainer) update_docker_service "portainer" "Portainer" "Portainer" ;;
                    lucky)     update_docker_service "lucky" "Lucky" "Lucky" ;;
                    panel)     update_1panel ;;
                esac
                pause_return
                ;;
            3)
                case $service in
                    npm)       uninstall_docker_service "npm" "Nginx Proxy Manager" "NPM" "wuyangdaily/nginx-proxy-manager:latest" ;;
                    portainer) uninstall_docker_service "portainer" "Portainer" "Portainer" "6053537/portainer-ce:latest" ;;
                    lucky)     uninstall_docker_service "lucky" "Lucky" "Lucky" "gdy666/lucky:v3" ;;
                    panel)     uninstall_1panel ;;
                esac
                pause_return
                ;;
            0)
                break
                ;;
            *)
                echo "⚠️ 无效选择"
                pause_return
                ;;
        esac
    done
}

# 1Panel 相关函数
install_1panel() {
    echo "🚀 开始部署 1Panel..."
    echo "📌 将使用官方一键安装脚本"
    echo "⚠️ 请确保系统已联网，且未安装过 1Panel（如有数据请提前备份）"
    read -r -p "是否继续安装？(Y/N): " confirm
    [[ ! "$confirm" =~ ^[Yy]$ ]] && echo "已取消" && return

    local tmp_script
    tmp_script=$(mktemp)
    if ! download https://resource.fit2cloud.com/1panel/package/v2/quick_start.sh "$tmp_script"; then
        echo "⚠️ 下载 1Panel 安装脚本失败，请检查网络"
        rm -f "$tmp_script"
        return 1
    fi

    if bash "$tmp_script"; then
        echo "✅ 1Panel 安装完成"
        touch "$CONF_DIR/1panel.installed"
    else
        echo "⚠️ 安装失败"
    fi

    rm -f "$tmp_script"
}

update_1panel() {
    if ! command -v 1panel &>/dev/null && ! command -v 1pctl &>/dev/null; then
        echo "⚠️ 1Panel 未安装，请先安装"
        return
    fi

    echo "🔄 正在更新 1Panel ..."

    local upgrade_script="https://resource.fit2cloud.com/1panel/package/v2/quick_start.sh"
    echo "正在下载并执行最新安装脚本..."

    local tmp_output
    tmp_output=$(mktemp)
    local tmp_script
    tmp_script=$(mktemp)
    local exit_code=0

    # 先下载到本地再执行，避免管道直通执行远端脚本，也避免下载失败时执行空内容
    if ! download "$upgrade_script" "$tmp_script"; then
        echo "⚠️ 更新脚本下载失败，请检查网络后重试"
        rm -f "$tmp_script" "$tmp_output"
        return 1
    fi
    if bash "$tmp_script" > "$tmp_output" 2>&1; then
        exit_code=0
    else
        exit_code=$?
    fi

    if grep -qi "already installed" "$tmp_output"; then
        echo "ℹ️ 1Panel 已是最新版本，无需更新。"

        local full_version_info=""
        if command -v 1panel &>/dev/null; then
            full_version_info=$(1panel version 2>/dev/null | grep -E '^(version:|mode:)')
        elif command -v 1pctl &>/dev/null; then
            full_version_info=$(1pctl version 2>/dev/null | grep -E '^(version:|mode:)')
        fi

        if [ -n "$full_version_info" ]; then
            local ver=$(echo "$full_version_info" | grep -i '^version:' | awk '{print $2}')
            local mode=$(echo "$full_version_info" | grep -i '^mode:' | awk '{print $2}')
            if [ -n "$mode" ]; then
                echo "当前版本：$ver ($mode)"
            else
                echo "当前版本：$ver"
            fi
        else
            echo "当前版本：未知（无法获取版本信息）"
        fi
    elif [ $exit_code -eq 0 ]; then
        echo "✅ 1Panel 更新完成"
    else
        echo "⚠️ 升级失败，请手动执行以下命令："
        echo "  curl -fsSL $upgrade_script -o /tmp/1panel_upgrade.sh && bash /tmp/1panel_upgrade.sh"
        echo "或参考官方文档：https://1panel.cn/docs/installation/upgrade/"
        echo "错误详情："
        tail -10 "$tmp_output"
    fi

    rm -f "$tmp_script" "$tmp_output"
}

uninstall_1panel() {
    if ! command -v 1panel &>/dev/null && ! command -v 1pctl &>/dev/null && ! [ -f "$CONF_DIR/1panel.installed" ]; then
        echo "⚠️ 1Panel 未安装，请先安装"
        return
    fi

    echo "⚠️ 卸载 1Panel 将删除所有数据！"
    read -r -p "确认卸载？(Y/N): " confirm
    [[ ! "$confirm" =~ ^[Yy]$ ]] && echo "已取消" && return

    local install_dir=""

    if systemctl cat 1panel-core &>/dev/null 2>&1; then
        local workdir
        workdir=$(systemctl cat 1panel-core 2>/dev/null | grep -E '^WorkingDirectory=' | head -n1 | cut -d= -f2 || true)
        if [ -n "$workdir" ] && [ -d "$workdir" ]; then
            install_dir="$workdir"
        fi
    fi

    if [ -z "$install_dir" ] && systemctl cat 1panel-core &>/dev/null 2>&1; then
        local exec_line exec_path real_exec
        exec_line=$(systemctl cat 1panel-core 2>/dev/null | grep -E '^ExecStart=' | head -n1 || true)
        if [ -n "$exec_line" ]; then
            exec_path=$(echo "$exec_line" | sed -E 's/^ExecStart=//; s/^[-@]//' | awk '{print $1}')
            if [ -n "$exec_path" ]; then
                real_exec=$(readlink -f "$exec_path" 2>/dev/null || echo "$exec_path")
                install_dir=$(dirname "$real_exec")
            fi
        fi
    fi

    if [ -z "$install_dir" ] && command -v 1pctl &>/dev/null; then
        local pctl_path parsed
        pctl_path=$(readlink -f "$(command -v 1pctl)" 2>/dev/null || true)
        if [ -n "$pctl_path" ] && [ -f "$pctl_path" ]; then
            parsed=$(grep -oE '(INSTALL_DIR|BASE_DIR)=[^[:space:]]+' "$pctl_path" 2>/dev/null | head -n1 | cut -d= -f2 | tr -d '"'"'"'')
            if [ -n "$parsed" ] && [ -d "$parsed" ]; then
                install_dir="$parsed"
            fi
        fi
    fi

    if [ -n "$install_dir" ]; then
        case "$install_dir" in
            */1panel|*/1panel-*|*/1Panel|*/1Panel-*)
                ;;
            *)
                echo "🛡️ 为防止误删，已跳过非 1Panel 专用路径：$install_dir"
                install_dir=""
                ;;
        esac
    fi

    local need_manual_help=false

    if command -v 1pctl &>/dev/null; then
        echo "正在使用 1pctl uninstall 卸载..."
        if 1pctl uninstall; then
            rm -f "$CONF_DIR/1panel.installed"
            echo "✅ 1Panel 已卸载"
        else
            echo "⚠️ 1pctl uninstall 执行失败"
            need_manual_help=true
        fi
    else
        echo "⚠️ 未找到 1pctl 命令"
        need_manual_help=true
    fi

    if [ "$need_manual_help" = true ]; then
        echo "💡 如需手动卸载，请参考以下命令："
        echo "  systemctl stop 1panel-core 1panel-agent"
        echo "  rm -rf /usr/local/1panel /etc/1panel /var/lib/1panel /opt/1panel"
        echo "  rm -f /etc/systemd/system/1panel-core.service /etc/systemd/system/1panel-agent.service"
        echo "  systemctl daemon-reload"
        echo "  userdel 1panel 2>/dev/null"
    fi

    local leftover_paths=()

    if [ -n "$install_dir" ] && [ -d "$install_dir" ]; then
        leftover_paths+=("$install_dir")
        echo "🔍 已记录安装目录: $install_dir"
    fi

    local common_dir
    for common_dir in /root/1panel /opt/1panel /usr/local/1panel /data/1panel; do
        if [ -d "$common_dir" ] && [ "$common_dir" != "$install_dir" ]; then
            leftover_paths+=("$common_dir")
        fi
    done

    local search_dirs=()
    [ -n "$HOME" ] && [ -d "$HOME" ] && search_dirs+=("$HOME")
    [ -d /root ] && [ "$HOME" != "/root" ] && search_dirs+=("/root")
    [ -d /tmp ] && search_dirs+=("/tmp")

    local search_dir
    for search_dir in "${search_dirs[@]}"; do
        while IFS= read -r d; do
            [ -n "$d" ] && leftover_paths+=("$d")
        done < <(find "$search_dir" -maxdepth 1 -type d -name '1panel-v*-linux-*' 2>/dev/null)

        while IFS= read -r f; do
            [ -n "$f" ] && leftover_paths+=("$f")
        done < <(find "$search_dir" -maxdepth 1 -type f -name '1panel-v*-linux-*.tar.gz' 2>/dev/null)
    done

    if [ ${#leftover_paths[@]} -gt 0 ]; then
        local -a unique_paths=()
        local -a seen=()
        local p existed seen_p
        for p in "${leftover_paths[@]}"; do
            existed=false
            for seen_p in "${seen[@]}"; do
                if [ "$seen_p" = "$p" ]; then
                    existed=true
                    break
                fi
            done
            if [ "$existed" = false ]; then
                unique_paths+=("$p")
                seen+=("$p")
            fi
        done
        leftover_paths=("${unique_paths[@]}")
    fi

    if [ ${#leftover_paths[@]} -gt 0 ]; then
        local -a safe_paths=()
        local -a blocked_paths=()
        for p in "${leftover_paths[@]}"; do
            if is_system_protected_dir "$p"; then
                blocked_paths+=("$p")
            else
                safe_paths+=("$p")
            fi
        done

        if [ ${#blocked_paths[@]} -gt 0 ]; then
            echo ""
            echo "⚠️ 以下路径是系统关键目录，已自动跳过："
            for p in "${blocked_paths[@]}"; do
                echo "  - $p"
            done
        fi

        leftover_paths=("${safe_paths[@]}")
    fi

    if [ ${#leftover_paths[@]} -gt 0 ]; then
        echo ""
        echo "📂 检测到以下 1Panel 残留文件/目录："
        local p
        for p in "${leftover_paths[@]}"; do
            echo "  - $p"
        done
        read -r -p "是否一并删除以上残留？(Y/N): " del_leftover
        if [[ "$del_leftover" =~ ^[Yy]$ ]]; then
            for p in "${leftover_paths[@]}"; do
                if rm -rf "$p" 2>/dev/null; then
                    echo "✅ 已删除 $p"
                else
                    echo "⚠️ 删除失败 $p"
                fi
            done
        else
            echo "ℹ️ 已保留残留文件"
        fi
    fi
}

# ===================== 主菜单选项 9：Caddy 管理 =====================
# 解析当前系统架构为 Caddy 发布包的架构名（安装与更新共用）
# 成功时输出架构名，失败时打印提示并返回 1
get_caddy_arch() {
    local arch
    arch=$(uname -m)
    case "$arch" in
        x86_64) echo "amd64" ;;
        aarch64|arm64) echo "arm64" ;;
        armv7l) echo "armv7" ;;
        *) echo "⚠️ 不支持的架构: $arch" >&2; return 1 ;;
    esac
}

# 获取 Caddy 最新版本号（安装与更新共用）
# 成功时输出如 v2.8.0，失败返回 1
get_caddy_latest_version() {
    local ver
    ver=$(curl -fsSL --retry 3 --connect-timeout 10 --max-time 30 https://api.github.com/repos/caddyserver/caddy/releases/latest | jq -r '.tag_name')
    if [ -z "$ver" ] || [ "$ver" = "null" ]; then
        return 1
    fi
    echo "$ver"
}

# 下载并解压 Caddy 到 /usr/local/bin/caddy（install_caddy / update_caddy 共用：下载→解压→备份旧二进制→安装→清理）
# 参数：$1=下载地址；$2=旧版本备份后缀（如 backup 或 <当前版本>.backup）；成功返回 0，失败返回 1
# 注意：失败提示统一用 install_caddy 的文案（"❌ Caddy 下载失败"/"❌ Caddy 解压失败"），update_caddy 原先的 "⚠️ 下载失败" 文案随之改变
download_and_extract_caddy() {
    local download_url="$1"
    local backup_suffix="$2"
    local tmp_dir original_dir
    tmp_dir=$(mktemp -d)
    original_dir="$PWD"
    cd "$tmp_dir" || { rm -rf "$tmp_dir"; return 1; }
    if ! download "$download_url" caddy.tar.gz; then
        echo "❌ Caddy 下载失败"
        cd "$original_dir" >/dev/null || true
        rm -rf "$tmp_dir"
        return 1
    fi
    if ! tar -xzf caddy.tar.gz caddy || [ ! -f caddy ]; then
        echo "❌ Caddy 解压失败"
        cd "$original_dir" >/dev/null || true
        rm -rf "$tmp_dir"
        return 1
    fi
    chmod +x caddy
    if [ -f /usr/local/bin/caddy ]; then
        cp /usr/local/bin/caddy "/usr/local/bin/caddy.${backup_suffix}"
    fi
    install -m 755 caddy /usr/local/bin/caddy
    cd "$original_dir" >/dev/null || true
    rm -rf "$tmp_dir"
}

install_caddy() {
echo "🚀 正在安装 Caddy Web 服务器..."

local ARCH LATEST_VERSION VERSION DOWNLOAD_URL
ARCH=$(get_caddy_arch) || return 1

LATEST_VERSION=$(get_caddy_latest_version || true)

if [ -z "$LATEST_VERSION" ]; then
    echo "⚠️ 获取最新版本失败，使用默认版本 ${CADDY_DEFAULT_VERSION}"
    LATEST_VERSION="${CADDY_DEFAULT_VERSION}"
fi

VERSION=${LATEST_VERSION#v}

DOWNLOAD_URL="https://github.com/caddyserver/caddy/releases/download/${LATEST_VERSION}/caddy_${VERSION}_linux_${ARCH}.tar.gz"

echo "📥 下载 Caddy ${LATEST_VERSION} for ${ARCH} ..."

[ -f /usr/local/bin/caddy ] && echo "📦 备份旧 Caddy..."
download_and_extract_caddy "$DOWNLOAD_URL" "backup" || return 1

mkdir -p /etc/caddy /var/lib/caddy /var/log/caddy

if ! id caddy &>/dev/null; then

    useradd -r \
    -d /var/lib/caddy \
    -s /usr/sbin/nologin \
    caddy || true

fi

chown -R caddy:caddy \
/etc/caddy \
/var/lib/caddy \
/var/log/caddy || true

if [ -f /etc/systemd/system/caddy.service ]; then

    cp /etc/systemd/system/caddy.service \
    /etc/systemd/system/caddy.service.backup

fi

cat > /etc/systemd/system/caddy.service << 'EOF'
[Unit]
Description=Caddy Web Server
Documentation=https://caddyserver.com/docs/
After=network.target

[Service]
User=caddy
Group=caddy
ExecStart=/usr/local/bin/caddy run --config /etc/caddy/Caddyfile
ExecReload=/usr/local/bin/caddy reload --config /etc/caddy/Caddyfile
TimeoutStopSec=5s
LimitNOFILE=1048576
LimitNPROC=512
PrivateTmp=true
ProtectSystem=full
AmbientCapabilities=CAP_NET_BIND_SERVICE

[Install]
WantedBy=multi-user.target
EOF

if [ ! -f /etc/caddy/Caddyfile ]; then

cat > /etc/caddy/Caddyfile << 'EOF'
# 默认 Caddyfile 示例

:80 {

    respond "Caddy 已正常运行！"

}
EOF

else

    cp /etc/caddy/Caddyfile \
    /etc/caddy/Caddyfile.backup

fi

if ! /usr/local/bin/caddy validate \
--config /etc/caddy/Caddyfile; then

    echo "❌ Caddy 配置错误"

    return 1

fi

systemctl daemon-reload

if systemctl enable caddy; then

    echo "✅ Caddy 已设置开机启动"

else

    echo "⚠️ 设置开机启动失败"

fi

if systemctl start caddy; then

    echo
    echo "✅ Caddy 安装完成并已启动"

else

    echo
    echo "❌ Caddy 启动失败"

    echo
    echo "错误日志:"
    journalctl -u caddy -n 20 --no-pager

fi

echo
echo "📁 配置文件位置: /etc/caddy/Caddyfile"
echo "📂 数据目录: /var/lib/caddy"
echo "📄 日志目录: /var/log/caddy"

}

update_caddy() {
    if ! command -v caddy &>/dev/null; then
        echo "⚠️ Caddy 未安装，请先安装"
        return
    fi

    echo "🔄 正在更新 Caddy..."
    local CURRENT_VERSION
    CURRENT_VERSION=$(caddy version 2>/dev/null | head -n1 | awk '{print $1}') || { echo "⚠️ 无法获取当前 Caddy 版本"; return 1; }
    echo "当前版本: $CURRENT_VERSION"

    local LATEST_VERSION
    # 注意：直接赋值失败会在 set -e 下退出脚本，所以用 || 保护
    LATEST_VERSION=$(get_caddy_latest_version) || { echo "⚠️ 获取最新版本失败"; return 1; }
    echo "最新版本: $LATEST_VERSION"

    if [ "$CURRENT_VERSION" = "$LATEST_VERSION" ]; then
        echo "✅ 已是最新版本，无需更新"
        return 0
    fi

    local ARCH
    ARCH=$(get_caddy_arch) || return 1

    local BACKUP_PATH="/usr/local/bin/caddy.${CURRENT_VERSION}.backup"
    echo "📥 下载 Caddy ${LATEST_VERSION}..."
    download_and_extract_caddy "https://github.com/caddyserver/caddy/releases/download/${LATEST_VERSION}/caddy_${LATEST_VERSION#v}_linux_${ARCH}.tar.gz" "${CURRENT_VERSION}.backup" || return 1
    echo "📦 已备份旧版本到 $BACKUP_PATH"

    echo "🔄 正在重载 Caddy 配置（热重载）..."
    if systemctl reload caddy 2>/dev/null; then
        echo "✅ 更新完成，配置已重载"
        find /usr/local/bin -maxdepth 1 -name 'caddy.*.backup' -type f -delete 2>/dev/null || true
    else
        echo "⚠️ 热重载失败，尝试完全重启..."
        if systemctl restart caddy; then
            echo "✅ 更新完成，Caddy 已重启"
            find /usr/local/bin -maxdepth 1 -name 'caddy.*.backup' -type f -delete 2>/dev/null || true
        else
            echo "⚠️ 重启失败，请手动检查"
            echo "💡 旧版本备份保留在: $BACKUP_PATH"
        fi
    fi
}

uninstall_caddy() {
    if ! command -v caddy &>/dev/null; then
        echo "⚠️ Caddy 未安装，请先安装"
        return
    fi

    echo "⚠️ 即将卸载 Caddy 并删除所有配置、数据及日志文件"
    read -r -p "确认执行？(Y/N): " confirm
    [[ ! "$confirm" =~ ^[Yy]$ ]] && echo "已取消" && return

    systemctl stop caddy 2>/dev/null || true
    systemctl disable caddy 2>/dev/null || true
    rm -f /etc/systemd/system/caddy.service
    systemctl daemon-reload || true

    rm -f /usr/local/bin/caddy

    rm -rf /etc/caddy /var/lib/caddy /var/log/caddy
    echo "✅ 已删除数据目录"

    if id "caddy" &>/dev/null; then
        userdel caddy 2>/dev/null || true
    fi

    echo "✅ Caddy 已卸载"
}

configure_caddy() {
    if ! command -v caddy &>/dev/null; then
        echo "⚠️ Caddy 未安装，请先安装"
        return
    fi

    echo "📝 编辑 Caddy 配置文件..."

    if ! ensure_nano_installed; then
        echo "⚠️ nano 不可用，使用 vi"
        ${EDITOR:-vi} /etc/caddy/Caddyfile
    else
        ${EDITOR:-nano} /etc/caddy/Caddyfile
    fi

    echo "✅ 配置已保存"

    echo "🔍 正在验证配置语法..."
    if caddy validate --config /etc/caddy/Caddyfile >/dev/null 2>&1; then
        echo "✅ 配置语法正确"
        echo "🔄 正在重新加载 Caddy（热重载，不中断服务）..."
        if systemctl reload caddy; then
            echo "✅ 配置已生效"
        else
            echo "⚠️ 重载失败，请检查服务状态：systemctl status caddy"
            echo "💡 您也可以手动重启：systemctl restart caddy"
        fi
    else
        echo "❌ 配置语法错误："
        caddy validate --config /etc/caddy/Caddyfile
        echo "💡 请重新编辑修正配置，旧配置仍然有效，服务未受影响。"
    fi
}

start_caddy() {
    if ! command -v caddy &>/dev/null; then
        echo "⚠️ Caddy 未安装，请先安装"
        return
    fi
    if systemctl start caddy 2>/dev/null; then
        echo "✅ Caddy 已启动"
    else
        echo "⚠️ 启动失败，请检查配置和日志"
    fi
}

stop_caddy() {
    if ! command -v caddy &>/dev/null; then
        echo "⚠️ Caddy 未安装，请先安装"
        return
    fi
    if systemctl stop caddy 2>/dev/null; then
        echo "✅ Caddy 已停止"
    else
        echo "⚠️ 停止失败（服务可能未运行）"
    fi
}

restart_caddy() {
    if ! command -v caddy &>/dev/null; then
        echo "⚠️ Caddy 未安装，请先安装"
        return
    fi
    if systemctl restart caddy 2>/dev/null; then
        echo "✅ Caddy 已重启"
    else
        echo "⚠️ 重启失败，请检查配置和日志"
    fi
}

status_caddy() {
    if ! command -v caddy &>/dev/null; then
        echo "⚠️ Caddy 未安装，请先安装"
        return
    fi

    if systemctl is-active --quiet caddy; then
        echo "🟢 Caddy 正在运行"
    else
        echo "🔴 Caddy 未运行"
    fi

    echo
    systemctl status caddy --no-pager
}

caddy_menu() {
    while true; do
        clear
        echo "===== Caddy Web 服务器管理 ====="
        echo "1) 安装 Caddy"
        echo "2) 更新 Caddy"
        echo "3) 卸载 Caddy"
        echo "4) 配置 Caddy"
        echo "5) 启动 Caddy"
        echo "6) 停止 Caddy"
        echo "7) 重启 Caddy"
        echo "8) 查看 Caddy 状态"
        echo "0) 返回主菜单"
        read -r -p "请选择: " opt

        case $opt in
            1) install_caddy || true ;;
            2) update_caddy || true ;;
            3) uninstall_caddy || true ;;
            4) configure_caddy || true ;;
            5) start_caddy || true ;;
            6) stop_caddy || true ;;
            7) restart_caddy || true ;;
            8) status_caddy || true ;;
            0) break ;;
            *) echo "⚠️ 无效选择" ;;
        esac
        pause_return
    done
}

# ===================== 主菜单选项 10：停止所有 Docker 容器 =====================
stop_all_containers() {
    require_docker || {
        pause_return
        return
    }

    echo "⚠️ 即将停止所有正在运行的容器"
    read -r -p "确认继续？(Y/N): " confirm
    [[ ! "$confirm" =~ ^[Yy]$ ]] && echo "已取消" && pause_return && return

    local containers
    containers=$(docker ps --format "{{.Names}}" 2>/dev/null || true)
    if [ -n "$containers" ]; then
        for container_name in $containers; do
            if docker stop "$container_name" >/dev/null 2>&1; then
                echo "✅ 容器 $container_name 已停止"
            else
                echo "⚠️ 容器 $container_name 停止失败"
            fi
        done
        echo "✅ 所有容器已停止"
    else
        echo "⚠️ 没有正在运行的容器"
    fi
    pause_return
}

# ===================== 主菜单选项 11：重启所有 Docker 容器 =====================
restart_all_containers() {
    require_docker || {
        pause_return
        return
    }

    echo "⚠️ 即将重启所有容器"
    read -r -p "确认继续？(Y/N): " confirm
    [[ ! "$confirm" =~ ^[Yy]$ ]] && echo "已取消" && pause_return && return

    local containers
    containers=$(docker ps -aq 2>/dev/null || true)
    if [ -z "$containers" ]; then
        echo "⚠️ 没有找到任何容器"
    else
        for container_id in $containers; do
            local container_name
            container_name=$(docker inspect --format '{{.Name}}' "$container_id" 2>/dev/null | sed 's/^\///' || true)
            if docker restart "$container_id" >/dev/null 2>&1; then
                echo "✅ 容器 $container_name 已重启"
            elif docker start "$container_id" >/dev/null 2>&1; then
                echo "✅ 容器 $container_name 已启动"
            else
                echo "⚠️ 容器 $container_name 操作失败"
            fi
        done
        echo "✅ 所有容器操作完成"
    fi
    pause_return
}

# ===================== 主菜单选项 12：清理 Docker 系统垃圾 =====================
cleanup_system() {
    require_docker || {
        pause_return
        return
    }

    echo "⚠️ 即将清理所有未使用的 Docker 资源（容器、镜像、网络、缓存）"
    read -r -p "确认继续？(Y/N): " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        echo "已取消"
        pause_return
        return
    fi

    local need_protect
    need_protect=$(protect_runlike_container)
    docker system prune -af || true
    [ "$need_protect" = true ] && remove_protect_container

    echo "✅ 清理完成"
    pause_return
}

# ===================== 主菜单选项 13：修复 Docker 网络 =====================
fix_network() {
    require_docker || {
        pause_return
        return
    }

    echo "🔧 即将修复 Docker 网络，包括："
    echo "   • 重启 Docker 服务"
    echo "   • 清理未使用的网络"
    echo "   • 重置 Docker 防火墙规则（先备份原规则，仅清理 Docker 相关条目）"
    echo "   • 重启运行中的容器"
    read -r -p "确认继续？(Y/N): " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        echo "已取消"
        pause_return
        return
    fi

    echo "→ 重启 Docker 服务..."
    systemctl restart docker || true
    sleep "$WAIT_DOCKER_SERVICE"

    if ! ip link show docker0 &>/dev/null; then
        echo "→ docker0 网桥缺失，尝试重新创建..."
        docker network prune -f || true
        systemctl restart docker || true
    fi

    echo "→ 清理未使用的 Docker 网络..."
    docker network prune -f || true

    if systemctl is-active --quiet NetworkManager; then
        echo "→ 重启 NetworkManager..."
        systemctl restart NetworkManager || true
    elif systemctl is-active --quiet networking; then
        echo "→ 重启 networking..."
        systemctl restart networking || true
    fi

    echo "→ 重置 Docker 防火墙规则（仅清理 Docker 相关条目，用户自己的 NAT 规则不受影响）..."
    if command -v iptables &>/dev/null; then
        local ipt_backup="/tmp/iptables-backup-$(date +%Y%m%d_%H%M%S).rules"
        if iptables-save > "$ipt_backup" 2>/dev/null; then
            echo "📦 已备份当前 iptables 规则到: $ipt_backup"
            # 只删除 POSTROUTING 链中与 Docker 相关的规则，不动整条链
            local rule rule_args
            while IFS= read -r rule; do
                case "$rule" in
                    *docker*|*DOCKER*)
                        read -ra rule_args <<< "${rule#-A POSTROUTING }"
                        iptables -t nat -D POSTROUTING "${rule_args[@]}" 2>/dev/null || true
                        ;;
                esac
            done < <(iptables -t nat -S POSTROUTING 2>/dev/null)
            # DOCKER 链本身由 Docker 管理，直接清空
            iptables -t nat -F DOCKER 2>/dev/null || true
        else
            echo "⚠️ 规则备份失败，已跳过清空以防误删"
        fi
    fi

    echo "→ 重启容器..."
    running_containers=$(docker ps --format "{{.Names}}" 2>/dev/null || true)
    if [ -n "$running_containers" ]; then
        while IFS= read -r name; do
            if docker restart "$name" >/dev/null 2>&1; then
                echo "✅ 容器 $name 已重启"
            else
                echo "⚠️ 容器 $name 重启失败"
            fi
        done <<< "$running_containers"
    else
        echo "⚠️ 没有运行中的容器"
    fi

    echo "✅ Docker 网络修复完成（已重启服务、清理网络、重置防火墙）"
    pause_return
}

# ===================== 主菜单选项 14：自愈 Docker =====================
self_heal() {
    require_docker || {
        pause_return
        return
    }

    echo "🔍 即将执行 Docker 自愈程序，包括："
    echo "   • 检查并启动策略允许的异常退出容器"
    echo "   • 清理无用的容器、镜像和构建缓存"
    echo "   • 显示当前容器状态摘要"
    read -r -p "确认继续？(Y/N): " confirm
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        echo "已取消"
        pause_return
        return
    fi

    if ! systemctl is-active --quiet docker; then
        echo "⚠️ Docker 服务未运行，正在启动..."
        systemctl start docker || true
        sleep "$WAIT_DOCKER_SERVICE"
        if ! systemctl is-active --quiet docker; then
            echo "⚠️ Docker 服务启动失败，请检查日志: journalctl -u docker"
            pause_return
            return
        fi
    fi

    echo "→ 检查异常退出的容器..."
    exited_containers=$(docker ps -a --filter "status=exited" --filter "status=created" --format "{{.Names}}" 2>/dev/null || true)
    if [ -n "$exited_containers" ]; then
        for name in $exited_containers; do
            restart_policy=$(docker inspect -f '{{.HostConfig.RestartPolicy.Name}}' "$name" 2>/dev/null || true)
            case "$restart_policy" in
                always|unless-stopped|on-failure)
                    echo "→ 自动重启容器: $name (策略: $restart_policy)"
                    docker start "$name" 2>/dev/null && echo "✅ 已重启 $name" || echo "⚠️ 重启 $name 失败"
                    ;;
                *)
                    echo "ℹ️ 容器 $name 已退出但重启策略为 $restart_policy，跳过自动重启"
                    ;;
            esac
        done
    else
        echo "✅ 无异常退出的容器"
    fi

    echo "→ 清理无用的容器、镜像和构建缓存..."
    docker system prune -f || true

    echo -e "\n📋 当前容器状态摘要："
    echo "---------------------------------------------------------------------------"
    docker ps -a --format "table {{.Names}}\t{{.Status}}\t{{.Image}}"
    echo "---------------------------------------------------------------------------"

    echo "✅ Docker 自愈完成"
    pause_return
}

# ===================== 主菜单选项 15：端口管理 =====================
show_ufw_ports() {
if ! command -v ufw >/dev/null 2>&1; then
    echo "⚠️ 系统未安装 ufw"
    read -r -p "是否自动安装 ufw？(Y/N): " install_ufw
    if [[ ! "$install_ufw" =~ ^[Yy]$ ]]; then
        echo "↩️ 已跳过安装，请手动安装 ufw 后重试"
        pause_return
        return
    fi

    echo "🔧 正在自动安装 ufw..."
    ensure_cmd ufw || true
    if ! command -v ufw >/dev/null 2>&1; then
        echo "⚠️ ufw 安装失败，请手动检查"
        pause_return
        return
    fi
    echo "✅ ufw 安装完成"
fi

UFW_STATUS=$(ufw status 2>/dev/null || true)
if echo "$UFW_STATUS" | grep -qiE 'inactive|不活动'; then
    echo "⚠️ 防火墙未启用"
    echo "💡 当前所有端口默认开放"
    read -r -p "是否启用防火墙? (Y/N): " yn
    if [[ "$yn" =~ ^[Yy]$ ]]; then
        # 检测 SSH 实际端口：只放行 22 会把改过 SSH 端口的用户锁在外面
        local ssh_port
        ssh_port=$(grep -E '^[[:space:]]*Port[[:space:]]+[0-9]+' /etc/ssh/sshd_config 2>/dev/null | awk '{print $2}' | head -n1 || true)
        if [ -z "$ssh_port" ] && command -v ss &>/dev/null; then
            ssh_port=$(ss -tlnp 2>/dev/null | grep -i sshd | head -n1 | grep -oE ':[0-9]+ ' | tr -d ': ' | head -n1 || true)
        fi
        [ -z "$ssh_port" ] && ssh_port=$DEFAULT_SSH_PORT
        if ufw allow "$ssh_port"/tcp >/dev/null 2>&1; then
            echo "✅ 已放行 SSH 端口 $ssh_port/tcp"
        else
            echo "⚠️ 放行 SSH 端口 $ssh_port/tcp 失败，请手动执行: ufw allow $ssh_port/tcp"
        fi
        ufw --force enable >/dev/null 2>&1 || true
        if ! ufw status 2>/dev/null | grep -qE "${ssh_port}/tcp.*ALLOW"; then
            echo "⚠️ 自动放行 SSH 失败，请手动执行: ufw allow $ssh_port/tcp"
        else
            echo "💡 请另开一个终端确认 SSH 还能正常登录，再关闭当前会话"
        fi
    else
        echo "已取消"
    fi
    pause_return
    return
fi

echo "✅ 防火墙状态：已启用"
echo "📌 当前已放行端口规则:"
RULES=$(ufw status 2>/dev/null | sed -e '/^Status:/d' -e '/^状态：/d' -e '/^$/d' \
    -e 's#ALLOW IN#允许进入#g' \
    -e 's#ALLOW OUT#允许流出#g' \
    -e 's#DENY IN#拒绝进入#g' \
    -e 's#DENY OUT#拒绝流出#g' \
    -e 's#LIMIT IN#限制进入#g' \
    -e 's#ALLOW#允许进入#g' \
    -e 's#Anywhere (v6)#任意位置 (v6)#g' \
    -e 's#Anywhere#任意位置#g') || true

if [ -z "$RULES" ]; then
    echo "⚠️ 当前无任何放行规则"
else
    echo "$RULES"
fi

read -r -p "🔹 是否关闭防火墙并清空规则? (Y/N): " close_fw
if [[ "$close_fw" =~ ^[Yy]$ ]]; then
    echo "⚠️ 正在清空所有规则并关闭防火墙..."
    ufw --force reset >/dev/null 2>&1
    systemctl stop ufw >/dev/null 2>&1 || true
    systemctl disable ufw >/dev/null 2>&1 || true
    echo "⚠️ 防火墙已关闭，所有端口默认开放"
fi
pause_return
}

show_container_ports() {
echo "🐳 Docker 容器端口:"
if require_docker; then
    echo "--------------------------------------------------------------------------------------------------------------------------------"
    printf "%-20s %-20s %s\n" "容器名称" "状态" "PORTS"
    echo "--------------------------------------------------------------------------------------------------------------------------------"
    docker ps --format "{{.Names}}\t{{.Status}}\t{{.Ports}}" 2>/dev/null | while IFS=$'\t' read -r name status ports; do
        status_cn=$(format_container_status "$status")
        printf "%-20s %-20s %s\n" "$name" "$status_cn" "$ports"
    done
    echo "--------------------------------------------------------------------------------------------------------------------------------"
fi
pause_return
}

change_container_port() {
if ! require_docker; then
    pause_return
    return
fi
if ! check_runlike; then
    echo "⚠️ runlike 镜像不可用，无法重建容器"
    pause_return
    return
fi

local container raw_mappings mappings new_mappings
local i sel token idx new_hport in_use owner cont changed confirm
local image_name run_cmd new_p_args first m new_cmd exec_confirm
local cport hip hport cport2 hip2 hport2 dup m2
local bind_ip container_port proto display_ip
local backup_name safe_name net

container=$(select_containers single "📦 请选择要修改端口映射的容器：") || { pause_return; return; }
if [ -z "$container" ]; then
    echo "⚠️ 未选择容器"
    pause_return
    return
fi

raw_mappings=()
while IFS= read -r line; do
    [ -n "$line" ] && raw_mappings+=("$line")
done < <(docker inspect "$container" --format '{{range $cp, $hps := .NetworkSettings.Ports}}{{if $hps}}{{range $hps}}{{$cp}}|{{.HostIp}}|{{.HostPort}}{{"\n"}}{{end}}{{end}}{{end}}' 2>/dev/null)

mappings=()
for m in "${raw_mappings[@]}"; do
    IFS='|' read -r cport hip hport <<< "$m"
    if [ "$hip" = "::" ]; then
        dup=false
        for m2 in "${raw_mappings[@]}"; do
            IFS='|' read -r cport2 hip2 hport2 <<< "$m2"
            if [ "$cport" = "$cport2" ] && [ "$hport" = "$hport2" ] && [ "$hip2" != "::" ]; then
                dup=true
                break
            fi
        done
        [ "$dup" = true ] && continue
    fi
    mappings+=("$m")
done

if [ ${#mappings[@]} -eq 0 ]; then
    echo "⚠️ 容器 $container 没有端口映射，无法修改"
    echo "💡 提示：如果容器使用 host 网络模式，请直接修改容器内服务端口"
    pause_return
    return
fi

echo "📋 容器 $container 当前端口映射："
echo "---------------------------------------------------"
i=1
for m in "${mappings[@]}"; do
    IFS='|' read -r cport hip hport <<< "$m"
    display_ip="${hip:-0.0.0.0}"
    [ "$display_ip" = "0.0.0.0" ] && display_ip="*"
    [ "$display_ip" = "::" ] && display_ip="[::]"
    echo "$i) 主机 ${display_ip}:${hport} → 容器 ${cport}"
    ((i++))
done
echo "---------------------------------------------------"
echo "📦 支持单选或多选（用空格分隔，如: 1 或 1 3 5）"
echo "0) 取消"
read -r -p "请输入要修改的映射序号: " sel

if [ -z "$sel" ] || [ "$sel" = "0" ]; then
    echo "已取消"
    pause_return
    return
fi

new_mappings=("${mappings[@]}")
changed=false

for token in $sel; do
    if ! [[ "$token" =~ ^[0-9]+$ ]] || [ "$token" -lt 1 ] || [ "$token" -gt ${#mappings[@]} ]; then
        continue
    fi
    idx=$((token - 1))
    IFS='|' read -r cport hip hport <<< "${mappings[$idx]}"

    echo "---------------------------------------------------"
    echo "📋 当前映射: 主机 ${hip:-0.0.0.0}:${hport} → 容器 ${cport}"
    read -r -p "请输入新的主机端口（回车保持不变）: " new_hport

    if [ -z "$new_hport" ] || [ "$new_hport" = "$hport" ]; then
        continue
    fi

    if ! [[ "$new_hport" =~ ^[0-9]+$ ]] || [ "$new_hport" -lt 1 ] || [ "$new_hport" -gt 65535 ]; then
        echo "⚠️ 无效端口，跳过"
        continue
    fi

    in_use=false
    if command -v lsof >/dev/null 2>&1; then
        if lsof -nP -iTCP:"$new_hport" -sTCP:LISTEN -t >/dev/null 2>&1 || \
           lsof -nP -iUDP:"$new_hport" -t >/dev/null 2>&1; then
            in_use=true
        fi
    elif command -v ss >/dev/null 2>&1; then
        if ss -tlnH 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${new_hport}\$" || \
           ss -ulnH 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${new_hport}\$"; then
            in_use=true
        fi
    elif command -v netstat >/dev/null 2>&1; then
        if netstat -tuln 2>/dev/null | awk '{print $4}' | grep -qE "[:.]${new_hport}\$"; then
            in_use=true
        fi
    fi

    if [ "$in_use" = true ]; then
        owner=$(docker ps --format "{{.Names}}\t{{.Ports}}" 2>/dev/null | grep -E ":${new_hport}->" | awk '{print $1}' | head -n1 || true)
        if [ "$owner" = "$container" ]; then
            echo "ℹ️ 端口 $new_hport 已被当前容器本身占用，跳过检查"
        else
            echo "⚠️ 端口 $new_hport 已被占用${owner:+（容器: $owner）}"
            read -r -p "是否仍要继续？(Y/N): " cont
            [[ ! "$cont" =~ ^[Yy]$ ]] && continue
        fi
    fi

    new_mappings[$idx]="${cport}|${hip}|${new_hport}"
    changed=true
done

if [ "$changed" = false ]; then
    echo "ℹ️ 未做任何修改"
    pause_return
    return
fi

echo ""
echo "💡 修改后的端口映射："
for m in "${new_mappings[@]}"; do
    IFS='|' read -r cport hip hport <<< "$m"
    display_ip="${hip:-0.0.0.0}"
    [ "$display_ip" = "0.0.0.0" ] && display_ip="*"
    [ "$display_ip" = "::" ] && display_ip="[::]"
    echo "   主机 ${display_ip}:${hport} → 容器 ${cport}"
done
echo "---------------------------------------------------"
echo "⚠️ Docker 不支持热修改端口，需重建容器才能生效"
read -r -p "确认重建容器以应用新端口？(Y/N): " confirm
if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
    echo "已取消"
    pause_return
    return
fi

image_name=$(docker inspect "$container" --format '{{.Config.Image}}' 2>/dev/null || true)
if [ -z "$image_name" ]; then
    echo "⚠️ 无法获取容器镜像名称"
    pause_return
    return
fi

echo "🔍 正在生成容器启动命令..."
if ! run_cmd=$(docker run --rm -v /var/run/docker.sock:/var/run/docker.sock "$RUNLIKE_IMAGE" "$container" 2>/dev/null); then
    echo "⚠️ 无法获取容器启动命令（runlike 执行失败）"
    pause_return
    return
fi
if [ -z "$run_cmd" ]; then
    echo "⚠️ 获取的启动命令为空"
    pause_return
    return
fi

new_p_args=""
first=true
for m in "${new_mappings[@]}"; do
    IFS='|' read -r cport hip hport <<< "$m"
    container_port="${cport%/*}"
    proto="tcp"
    [[ "$cport" == *"/"* ]] && proto="${cport##*/}"

    if [ "$first" = true ]; then
        first=false
    else
        new_p_args+=" "
    fi

    bind_ip=""
    if [ -n "$hip" ] && [ "$hip" != "0.0.0.0" ] && [ "$hip" != "::" ] && [ "$hip" != "0.0.0.0/0" ]; then
        bind_ip="${hip}:"
    fi

    if [ "$proto" = "udp" ]; then
        new_p_args+="-p ${bind_ip}${hport}:${container_port}/udp"
    else
        new_p_args+="-p ${bind_ip}${hport}:${container_port}"
    fi
done

# 用词法解析替代 awk 文本切分：awk 按空白分字段会拆散引号内的空格
local cmd_args=()
shell_split "$run_cmd" cmd_args
local img_idx=-1
local arg_idx
for arg_idx in "${!cmd_args[@]}"; do
    if [ "${cmd_args[$arg_idx]}" = "$image_name" ]; then
        img_idx=$arg_idx
        break
    fi
done
if [ "$img_idx" -eq -1 ]; then
    echo "⚠️ 未在启动命令中找到镜像名，操作中止"
    pause_return
    return
fi
local new_args=()
for ((arg_idx=0; arg_idx<img_idx; arg_idx++)); do
    case "${cmd_args[$arg_idx]}" in
        -p|--publish)
            arg_idx=$((arg_idx+1))
            continue
            ;;
        --publish=*)
            continue
            ;;
        *)
            new_args+=("${cmd_args[$arg_idx]}")
            ;;
    esac
done
# 插入新的端口映射（new_p_args 只含 -p 与端口数字/冒号/协议，无引号内容，可按空白切分）
local p_arg
for p_arg in $new_p_args; do
    new_args+=("$p_arg")
done
for ((arg_idx=img_idx; arg_idx<${#cmd_args[@]}; arg_idx++)); do
    new_args+=("${cmd_args[$arg_idx]}")
done
# 展示用的命令字符串（仅用于打印与提取网络名）；实际执行用 new_args 数组，不经 eval
new_cmd=$(printf '%q ' "${new_args[@]}")
new_cmd="${new_cmd% }"

# 没有 -d/--detach 时，在数组的 docker run 后插入 -d，并同步更新展示字符串
local has_detach=false
local a
for a in "${new_args[@]}"; do
    if [ "$a" = "-d" ] || [ "$a" = "--detach" ]; then
        has_detach=true
        break
    fi
done
if [ "$has_detach" = false ] && [ "${new_args[0]:-}" = "docker" ] && [ "${new_args[1]:-}" = "run" ]; then
    new_args=(docker run -d "${new_args[@]:2}")
    new_cmd=$(printf '%q ' "${new_args[@]}")
    new_cmd="${new_cmd% }"
fi

echo ""
echo "📝 即将执行的启动命令："
echo "---------------------------------------------------"
echo "$new_cmd"
echo "---------------------------------------------------"
read -r -p "确认执行？(Y/N): " exec_confirm
if [[ ! "$exec_confirm" =~ ^[Yy]$ ]]; then
    echo "已取消"
    pause_return
    return
fi

echo "🔧 检查并创建所需网络..."
sed -n -e 's/.*--network=\([^ ]*\).*/\1/p' -e 's/.*--network[[:space:]]\{1,\}\([^ ]*\).*/\1/p' <<< "$new_cmd" | sort -u | while read -r net; do
    if [ -n "$net" ]; then
        if ! docker network inspect "$net" >/dev/null 2>&1; then
            echo "🌐 创建网络: $net"
            docker network create "$net" >/dev/null 2>&1 || echo "⚠️ $net 创建失败，请手动检查"
        else
            echo "✅ 网络 $net 已存在"
        fi
    fi
done

backup_name="${container}-portbak-$(date +%s)"
echo "🛡️ 正在备份旧容器（重命名为 $backup_name）..."
if ! docker rename "$container" "$backup_name" >/dev/null 2>&1; then
    echo "⚠️ 旧容器重命名失败，操作中止（未做任何修改）"
    pause_return
    return
fi
docker stop "$backup_name" >/dev/null 2>&1 || true

echo "🚀 使用新端口启动容器..."
# 执行用 new_args 数组（new_cmd 仅用于展示与提取网络名），不经 shell 解析，命令中的 $(...) 不会被展开；此处执行前已向用户展示完整命令并经确认
if [ "${new_args[0]:-}" = "docker" ] && [ "${new_args[1]:-}" = "run" ] && "${new_args[@]}" && docker inspect -f '{{.State.Running}}' "$container" 2>/dev/null | grep -q '^true$'; then
    sleep "$WAIT_CONTAINER_REBUILD"
    echo "✅ 容器已重建，端口映射修改完成"
    echo ""
    safe_name="${container//./\\.}"
    docker ps --filter "name=^${safe_name}$" --format "table {{.Names}}\t{{.Status}}\t{{.Ports}}"
    echo ""
    echo "🗑 自动删除备份容器: $backup_name"
    docker rm -f "$backup_name" >/dev/null 2>&1 && echo "✅ 备份容器已删除"
else
    echo "⚠️ 容器启动失败，正在自动回滚..."
    docker rm -f "$container" >/dev/null 2>&1 || true
    if docker rename "$backup_name" "$container" >/dev/null 2>&1 && docker start "$container" >/dev/null 2>&1; then
        echo "✅ 已自动回滚到旧容器 $container"
    else
        echo "⚠️ 回滚失败，备份容器名为 $backup_name，请手动处理"
        echo "💡 可手动执行：docker rename $backup_name $container && docker start $container"
    fi
    echo "💡 失败的命令（可手动调试）："
    echo "$new_cmd"
fi
pause_return
}

manage_ssh_port() {
if [ "$EUID" -ne 0 ]; then
    echo "错误：请以 root 权限运行"
    pause_return
    return
fi

local SSH_CONFIG="/etc/ssh/sshd_config"
local BACKUP_SUFFIX=".bak.$(date +%Y%m%d_%H%M%S)"
local BACKUP_FILE="${SSH_CONFIG}${BACKUP_SUFFIX}"

if [ ! -f "$SSH_CONFIG" ]; then
    echo "⚠️ 未找到 SSH 配置文件: $SSH_CONFIG"
    pause_return
    return
fi

local current_port
local is_default_port=false
current_port=$(grep -E '^[[:space:]]*Port[[:space:]]+[0-9]+' "$SSH_CONFIG" | awk '{print $2}' | head -n1 || true)
if [ -z "$current_port" ]; then
    current_port="$DEFAULT_SSH_PORT"
    is_default_port=true
fi

echo "📌 当前 SSH 端口: $current_port$([ "$is_default_port" = true ] && echo " (默认)")"
read -r -p "请输入新的 SSH 端口 (1~65535 回车取消): " new_port
if [ -z "$new_port" ]; then
    echo "已取消"
    pause_return
    return
fi

if ! [[ "$new_port" =~ ^[0-9]+$ ]] || [ "$new_port" -lt 1 ] || [ "$new_port" -gt 65535 ]; then
    echo "⚠️ 端口必须为数字且在 1~65535 之间"
    pause_return
    return
fi

if [ "$new_port" -eq "$current_port" ]; then
    echo "ℹ️ 新端口与当前端口相同，无需修改"
    pause_return
    return
fi

if command -v ss &>/dev/null; then
    if ss -tln | grep -q ":${new_port} " || ss -uln | grep -q ":${new_port} "; then
        echo "⚠️ 端口 $new_port 已被占用，请选择其他端口"
        pause_return
        return
    fi
elif command -v netstat &>/dev/null; then
    if netstat -tuln | grep -q ":${new_port} "; then
        echo "⚠️ 端口 $new_port 已被占用，请选择其他端口"
        pause_return
        return
    fi
else
    echo "⚠️ 无法检测端口占用（缺少 ss/netstat），请手动确认"
fi

cp "$SSH_CONFIG" "$BACKUP_FILE"
echo "✅ 已备份配置文件到: $BACKUP_FILE"

if grep -qE '^[[:space:]]*Port[[:space:]]+[0-9]+' "$SSH_CONFIG"; then
    sed -i "s/^[[:space:]]*Port[[:space:]]\+[0-9]\+/Port $new_port/" "$SSH_CONFIG"
else
    echo "Port $new_port" >> "$SSH_CONFIG"
fi

local fw_updated=false
if command -v ufw &>/dev/null && ufw status | grep -qiE 'active|启用'; then
    echo "🔓 检测到 ufw 防火墙，正在放行新端口 $new_port ..."
    if ufw allow "$new_port"/tcp >/dev/null 2>&1; then
        echo "✅ ufw 已放行端口 $new_port/tcp"
        fw_updated=true
        if [ "$is_default_port" = false ]; then
            echo "💡 旧端口 $current_port 仍在防火墙规则中，您可手动移除: ufw delete allow $current_port/tcp"
        fi
    else
        echo "⚠️ ufw 放行失败，请手动处理"
    fi
elif command -v firewall-cmd &>/dev/null && systemctl is-active --quiet firewalld; then
    echo "🔓 检测到 firewalld，正在放行新端口 $new_port ..."
    if firewall-cmd --permanent --add-port="$new_port"/tcp >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1; then
        echo "✅ firewalld 已放行端口 $new_port/tcp"
        fw_updated=true
        if [ "$is_default_port" = false ]; then
            echo "💡 旧端口 $current_port 仍在规则中，可手动移除: firewall-cmd --permanent --remove-port=$current_port/tcp && firewall-cmd --reload"
        fi
    else
        echo "⚠️ firewalld 放行失败，请手动处理"
    fi
else
    echo -e "\033[1;33m⚠️ 未检测到 ufw/firewalld，请手动放行端口 $new_port（如需要）\033[0m"
fi

printf "🔄 正在重启 SSH 服务..."
local restart_cmd=""
if systemctl list-units --type=service --all | grep -q 'sshd\.service'; then
    restart_cmd="systemctl restart sshd"
elif systemctl list-units --type=service --all | grep -q 'ssh\.service'; then
    restart_cmd="systemctl restart ssh"
elif [ -f /etc/init.d/ssh ]; then
    restart_cmd="/etc/init.d/ssh restart"
else
    echo " ⚠️ 无法自动重启，请手动重启"
fi

if [ -n "$restart_cmd" ]; then
    if $restart_cmd >/dev/null 2>&1; then
        echo " ✅"
    else
        echo " ❌"
        echo "⚠️ SSH 服务重启失败，正在回滚配置..."
        cp "$BACKUP_FILE" "$SSH_CONFIG"
        if [ "$fw_updated" = true ] && command -v ufw &>/dev/null; then
            ufw delete allow "$new_port"/tcp >/dev/null 2>&1
        elif [ "$fw_updated" = true ] && command -v firewall-cmd &>/dev/null; then
            firewall-cmd --permanent --remove-port="$new_port"/tcp >/dev/null 2>&1 && firewall-cmd --reload >/dev/null 2>&1
        fi
        $restart_cmd >/dev/null 2>&1
        echo "❌ 回滚完成，已恢复原配置"
        pause_return
        return
    fi
fi

echo -e "\033[1;32m✅ SSH 端口已修改为: $new_port\033[0m"
echo -e "\033[1;33m🔔 重要：请保持当前 SSH 连接不要关闭，另开一个终端测试新端口连接，确认可用后再退出。\033[0m"
echo "   若连接失败，请使用备份文件 $BACKUP_FILE 手动恢复。"
echo
read -r -p "新端口测试成功？是否删除本次备份？(Y/N): " del_bak
if [[ "$del_bak" =~ ^[Yy]$ ]]; then
    rm -f "$BACKUP_FILE"
    echo -e "\033[1;32m✅ 已删除备份文件\033[0m"
else
    echo -e "\033[1;36mℹ️ 备份已保留，如需手动删除请执行: rm -f $BACKUP_FILE\033[0m"
fi
pause_return
}

detect_release_port() {
set +e

if ! ensure_cmd lsof; then
    echo "⚠️ lsof 安装失败，无法检测端口"
    pause_return
    set -e
    return
fi

echo "🔍 检测/释放端口"
read -r -p "输入要检测的端口(多个空格分隔, 0 取消, A 释放所有): " ports
if [ -z "$ports" ] || [ "$ports" = "0" ]; then
    echo "已取消"
    pause_return
    set -e
    return
fi

if [[ "$ports" =~ ^[aA]$ ]]; then
    echo "⚠️ 警告：一键释放会结束所有占用端口的容器和系统进程"
    read -r -p "确认执行? (Y/N): " yn
    if [[ ! "$yn" =~ ^[Yy]$ ]]; then
        echo "↩️ 已取消操作"
        pause_return
        set -e
        return
    fi

    if command -v docker >/dev/null 2>&1; then
        docker ps --format "{{.Names}}\t{{.Ports}}" 2>/dev/null | while IFS=$'\t' read -r name ports; do
            [[ -z "$ports" ]] && continue
            echo "🐳 停止容器 $name 释放端口..."
            docker stop "$name" >/dev/null 2>&1 && echo "✅ 容器 $name 已停止（端口释放）"
        done
    fi

    for pid in $(lsof -t -iTCP -sTCP:LISTEN 2>/dev/null); do
        [ -z "$pid" ] && continue
        PROC_NAME=$(ps -p $pid -o comm= 2>/dev/null)
        PORTS=$(lsof -Pan -p $pid -iTCP -sTCP:LISTEN 2>/dev/null | awk -F'[:()]' '{print $2}' | xargs)
        echo "🖥️ 进程: $PROC_NAME | PID: $pid | 端口: $PORTS | 状态: 监听中"
        kill -9 $pid >/dev/null 2>&1 && echo "✅ 已结束 $PROC_NAME (PID=$pid)" || echo "⚠️ 结束失败 PID=$pid"
    done

    echo "🔥 已一键释放所有占用端口"
    pause_return
    set -e
    return
fi

for port in $ports; do
    echo "📌 端口: $port"

    if command -v docker >/dev/null 2>&1; then
        DOCKER=$(docker ps --format "{{.Names}}\t{{.Ports}}" 2>/dev/null | grep -F ":$port->" || true)
        if [ -n "$DOCKER" ]; then
            CONTAINER=$(echo "$DOCKER" | awk '{print $1}')
            read -r -p "🐳 Docker 占用, 是否停止容器 $CONTAINER ? (Y/N): " yn
            if [[ "$yn" =~ ^[Yy]$ ]]; then
                if docker stop "$CONTAINER" >/dev/null 2>&1; then
                    echo "✅ 已停止容器 $CONTAINER（端口释放）"
                else
                    echo "⚠️ 停止容器 $CONTAINER 失败"
                fi
            else
                echo "↩️ 已取消释放（容器 $CONTAINER 继续运行）"
            fi
            continue
        fi
    fi

    PIDS=$(lsof -t -i ":$port" -sTCP:LISTEN 2>/dev/null | tr '\n' ' ' || true)
    if [ -n "$PIDS" ]; then
        echo "📋 以下进程占用端口 $port："
        echo "------------------------------------------------------------"
        printf "%-10s %-12s %s\n" "PID" "用户" "命令"
        for pid in $PIDS; do
            PROC_INFO=$(ps -p "$pid" -o pid,user,cmd --no-headers 2>/dev/null || true)
            if [ -n "$PROC_INFO" ]; then
                echo "$PROC_INFO"
            else
                printf "%-10s %-12s %s\n" "$pid" "未知" "（进程信息获取失败）"
            fi
        done
        echo "------------------------------------------------------------"
        echo "请选择操作："
        echo "  Y) 释放所有进程"
        echo "  A) 逐个确认释放"
        echo "  N) 取消"
        read -r -p "请选择 [Y/A/N]: " choice
        case "$choice" in
            [Yy])
                for pid in $PIDS; do
                    echo "终止进程 PID=$pid ..."
                    kill "$pid" 2>/dev/null || true
                    sleep "$WAIT_PROCESS_TERMINATE"
                    if ! kill -0 "$pid" 2>/dev/null; then
                        echo "✅ 已终止 PID=$pid"
                    else
                        kill -9 "$pid" 2>/dev/null || true
                        echo "🔥 已强制终止 PID=$pid"
                    fi
                done
                echo "✅ 端口 $port 已释放"
                ;;
            [Aa])
                for pid in $PIDS; do
                    PROC_INFO=$(ps -p "$pid" -o pid,user,cmd --no-headers 2>/dev/null || true)
                    read -r -p "是否终止进程 $PROC_INFO ? (Y/N): " yn
                    if [[ "$yn" =~ ^[Yy]$ ]]; then
                        kill "$pid" 2>/dev/null || true
                        sleep "$WAIT_PROCESS_TERMINATE"
                        if ! kill -0 "$pid" 2>/dev/null; then
                            echo "✅ 已终止 PID=$pid"
                        else
                            kill -9 "$pid" 2>/dev/null || true
                            echo "🔥 已强制终止 PID=$pid"
                        fi
                    else
                        echo "↩️ 已跳过 PID=$pid"
                    fi
                done
                echo "✅ 操作完成"
                ;;
            *)
                echo "↩️ 已取消释放"
                ;;
        esac
    else
        echo "✅ 端口 $port 未被占用"
    fi
done

pause_return
set -e
}

open_ufw_ports() {
echo "🔓 开放端口"
if ! command -v ufw >/dev/null 2>&1; then
    echo "⚠️ 系统未安装 ufw"
    pause_return
    return
fi

read -r -p "输入要开放的端口(多个空格分隔,0 取消): " ports
if [ -z "$ports" ] || [ "$ports" = "0" ]; then
    echo "已取消"
else
    for port in $ports; do
        if ! [[ "$port" =~ ^[0-9]+$ ]] || [ "$port" -le 0 ] || [ "$port" -gt 65535 ]; then
            echo "⚠️ 非法端口: $port"
            continue
        fi
        ufw allow "$port" >/dev/null 2>&1 && echo "✅ 端口 $port 已开放" || echo "⚠️ 端口 $port 开放失败"
    done
fi
pause_return
}

open_ports() {
    echo "🐳 端口管理工具"
    echo "1) 查看防火墙已开放端口 (ufw)"
    echo "2) 查看 Docker 容器映射端口"
    echo "3) 修改 Docker 容器映射端口"
    echo "4) SSH 端口管理"
    echo "5) 检测/释放端口"
    echo "6) 开放端口"
    echo "0) 返回主菜单"
    read -r -p "请选择: " action

    case $action in
        1) show_ufw_ports ;;
        2) show_container_ports ;;
        3) change_container_port ;;
        4) manage_ssh_port ;;
        5) detect_release_port ;;
        6) open_ufw_ports ;;
        0) return ;;
        *)
            echo "⚠️ 无效选择"
            pause_return
            ;;
    esac
}
# ===================== 主菜单选项 16：容器管理 =====================
# 容器实时监控
show_container_stats() {
    require_docker || {
        pause_return
        return
    }
    if [ -z "$(docker ps -q)" ]; then
        echo "⚠️ 没有正在运行的容器。"
        pause_return
        return
    fi

    if ! command -v watch &>/dev/null; then
        echo "📦 未检测到 watch 命令，正在自动安装..."
        ensure_cmd watch || true
        if ! command -v watch &>/dev/null; then
            echo "⚠️ watch 安装失败，将使用原生 docker stats"
            echo "📊 容器实时资源监控"
            docker stats --no-stream | sed -e '1s/CONTAINER ID/容器ID      /' \
                                          -e '1s/NAME/容器名/' \
                                          -e '1s/CPU %/CPU  /' \
                                          -e '1s/MEM USAGE \/ LIMIT/内存使用\/限制  /' \
                                          -e '1s/MEM %/内存  /' \
                                          -e '1s/NET I\/O/网络I\/O/' \
                                          -e '1s/BLOCK I\/O/磁盘I\/O    /' \
                                          -e '1s/PIDS/进程数   /'
            echo "✅ 监控已结束"
            pause_return
            return
        fi
        echo "✅ watch 安装完成"
    fi

    watch -t -n 1 '
clear
echo "📊 容器实时资源监控（按 Ctrl+C 退出监控）"
echo "====================================================================================================================="
docker stats --no-stream | sed -e "1s/CONTAINER ID/容器ID      /" \
                               -e "1s/NAME/容器名/" \
                               -e "1s/CPU %/CPU  /" \
                               -e "1s/MEM USAGE \/ LIMIT/内存使用\/限制  /" \
                               -e "1s/MEM %/内存  /" \
                               -e "1s/NET I\/O/网络I\/O/" \
                               -e "1s/BLOCK I\/O/磁盘I\/O    /" \
                               -e "1s/PIDS/进程数   /"
' || true
    echo "✅ 监控已结束"
    pause_return
}

# 查看容器日志
view_container_logs() {
    require_docker || {
        pause_return
        return
    }

    if ! docker ps -a --format "{{.Names}}" | grep -q .; then
        echo "⚠️ 没有找到任何容器，请先安装或运行容器。"
        pause_return
        return
    fi

    local container
    local lines
    container=$(select_containers single "📦 请选择要查看日志的容器") || { pause_return; return; }
    [ -z "$container" ] && return
    echo "请选择日志查看方式："
    echo "1) 最后 50 行"
    echo "2) 最后 100 行"
    echo "3) 最后 200 行"
    echo "4) 实时跟踪（Ctrl+C 退出）"
    echo "5) 实时跟踪 + 关键字过滤"
    read -r -p "请选择: " opt

    case $opt in
        1) 
            clear
            lines=50 ;;
        2) 
            clear
            lines=100 ;;
        3) 
            clear
            lines=200 ;;
        4)
            clear
            echo "📡 实时跟踪容器 $container 的日志（按 Ctrl+C 退出）..."
            docker logs -f "$container" || true
            echo ""
            pause_return
            return
            ;;
        5)
            clear
            read -r -p "请输入过滤关键字: " keyword
            if [ -z "$keyword" ]; then
                echo "关键字不能为空"
                return
            fi
            echo "📡 实时跟踪并过滤关键字: $keyword （按 Ctrl+C 退出）..."
            docker logs -f "$container" | grep --color=always "$keyword" || true
            echo ""
            pause_return
            return
            ;;
        *)
            echo "⚠️ 无效选择"
            pause_return
            return
            ;;
    esac

    echo "📜 容器 $container 最后 ${lines} 行日志："
    echo "------------------------------------------------------------"
    docker logs --tail "$lines" "$container"
    echo "------------------------------------------------------------"
    pause_return
}

# 进入容器 Shell
enter_container_shell() {
    require_docker || {
        pause_return
        return
    }

    local running_containers
    running_containers=$(docker ps --format "{{.Names}}" 2>/dev/null || true)
    if [ -z "$running_containers" ]; then
        echo "⚠️ 没有正在运行的容器"
        pause_return
        return
    fi

    echo "📦 请选择要进入的容器："
    local i=1
    local name_array=()
    while IFS= read -r name; do
        echo "$i) $name"
        name_array+=("$name")
        ((i++))
    done <<< "$running_containers"
    echo "0) 取消"
    read -r -p "请输入序号: " sel

    if ! [[ "$sel" =~ ^[0-9]+$ ]]; then
        echo "⚠️ 无效选择：请输入数字序号"
        pause_return
        return
    fi

    if [[ "$sel" == "0" ]] || [ "$sel" -lt 1 ] || [ "$sel" -gt ${#name_array[@]} ]; then
        echo "已取消"
        pause_return
        return
    fi

    local container="${name_array[$((sel-1))]}"
    local shell_cmd="sh"
    if docker exec "$container" which bash >/dev/null 2>&1; then
        shell_cmd="bash"
    fi
    echo "🚀 进入容器 $container （使用 $shell_cmd，输入 exit 退出）"
    docker exec -it "$container" "$shell_cmd" || true
    echo "✅ 已退出容器"
    pause_return
}

# Docker 磁盘分析
show_disk_usage() {
    require_docker || {
        pause_return
        return
    }
    clear
    echo "📊 Docker 磁盘使用详情"
    echo "========================================================================"
    docker system df -v
    echo "========================================================================"
    echo "💡 提示：可使用 'docker system prune -a' 清理未使用的资源"
    pause_return
}

# Docker 健康报告
docker_health_report() {
    require_docker || {
        pause_return
        return 1
    }
    ensure_cmd jq || { echo "⚠️ jq 未安装，无法解析容器信息"; pause_return; return 1; }

    clear
    echo "📊 Docker 健康报告"
    echo "=================="

    local running stopped total
    running=$(docker ps -q 2>/dev/null | wc -l | awk '{print $1}' || true)
    stopped=$(docker ps -aq --filter status=exited --filter status=created 2>/dev/null | wc -l | awk '{print $1}' || true)
    total=$(docker ps -aq 2>/dev/null | wc -l | awk '{print $1}' || true)
    echo "容器总数: $total"
    echo "运行中: $running"
    echo "已停止: $stopped"
    echo "------------------"

    if [ "$total" -eq 0 ]; then
        echo "没有检测到任何容器。"
        pause_return
        return 0
    fi

    echo "容器状态概览："
    declare -a table_lines=()
    table_lines+=("$(printf "%-20s %-22s %-30s %-12s %-12s %-10s" "NAME" "STATUS" "IMAGE" "UPTIME" "RESTARTS" "HEALTH")")
    table_lines+=("--------------------------------------------------------------------------------------------------------------")

    while IFS=$'\t' read -r name status_raw; do
        status_display=$(format_container_status "$status_raw")

        # 一次 inspect + 一次 jq 取出全部字段，避免每个容器起 5 次 jq 进程（字段用 \x1f 分隔，空字段也能正确分列）
        local inspect_json
        inspect_json=$(docker inspect "$name" 2>/dev/null) || continue
        local state started restart_count image health
        IFS=$'\x1f' read -r state started restart_count image health <<< "$(echo "$inspect_json" | jq -r '[.[0].State.Status // "", .[0].State.StartedAt // "", .[0].RestartCount // 0, .[0].Config.Image // "", .[0].State.Health.Status // ""] | join("\u001f")')"
        if [ "$state" = "running" ]; then
            started=$(date -d "$started" +%s 2>/dev/null || echo 0)
            now=$(date +%s)
            uptime_seconds=$((now - started))
            if [ $uptime_seconds -lt 60 ]; then
                uptime="${uptime_seconds}s"
            elif [ $uptime_seconds -lt 3600 ]; then
                uptime="$((uptime_seconds / 60))m"
            elif [ $uptime_seconds -lt 86400 ]; then
                uptime="$((uptime_seconds / 3600))h"
            else
                uptime="$((uptime_seconds / 86400))d"
            fi
        else
            uptime="stopped"
        fi

        [ -z "$health" ] && health="none"

        line=$(printf "%-20s %-22s %-30s %-12s %-12s %-10s" "$name" "$status_display" "$image" "$uptime" "$restart_count" "$health")
        table_lines+=("$line")
    done < <(docker ps -a --format "{{.Names}}\t{{.Status}}")

    printf '%s\n' "${table_lines[@]}"
    echo "--------------------------------------------------------------------------------------------------------------"

    echo "资源占用（按 CPU 从高到低）："
    echo "--------------------------------------------------------------------------------------------------------------"
    if [ -n "$(docker ps -q)" ]; then
        docker stats --no-stream --format "{{.Name}}\t{{.CPUPerc}}\t{{.MemUsage}}\t{{.MemPerc}}\t{{.NetIO}}\t{{.BlockIO}}" \
            | sort -k2 -hr \
            | awk -F'\t' 'BEGIN {
                printf "%-20s %-8s %-20s %-6s %-16s %-16s\n", "NAME", "CPU", "MEMORY", "MEM%", "NET I/O", "BLOCK I/O"
            }
            {
                split($3, mem_arr, "/")
                mem_used = mem_arr[1]
                gsub(/^[ \t]+|[ \t]+$/, "", mem_used)
                printf "%-20s %-8s %-20s %-6s %-16s %-16s\n", $1, $2, mem_used, $4, $5, $6
            }'
    else
        echo "当前没有运行中的容器。"
    fi
    echo "=============================================================================================================="
    pause_return
}

# Docker 安全审计
docker_security_audit() {
    require_docker || {
        pause_return
        return 1
    }
    if ! ensure_cmd jq; then
        echo "⚠️ jq 安装失败，请手动安装后重试"
        pause_return
        return 1
    fi

    clear
    echo "🛡️ Docker 安全审计"
    echo "=================="

    echo ""
    echo "📌 宿主机 TCP 端口监听"
    echo "--------------------------------------------------------------------------------------------------------------------------------------------------------------------------"
    if command -v ss &>/dev/null; then
        ss -tlnp 2>/dev/null || echo "⚠️ ss 命令执行失败"
    elif command -v netstat &>/dev/null; then
        netstat -tlnp 2>/dev/null || echo "⚠️ netstat 命令执行失败"
    else
        echo "⚠️ 无法检测端口占用（缺少 ss 或 netstat）"
    fi

    echo ""
    echo "📌 宿主机 UDP 端口监听"
    echo "--------------------------------------------------------------------------------------------------------------------------------------------------------------------------"
    if command -v ss &>/dev/null; then
        ss -ulnp 2>/dev/null || echo "⚠️ 未发现 UDP 监听"
    elif command -v netstat &>/dev/null; then
        netstat -ulnp 2>/dev/null || echo "⚠️ 未发现 UDP 监听"
    else
        echo "⚠️ 无法检测 UDP 端口（缺少 ss 或 netstat）"
    fi

    echo "--------------------------------------------------------------------------------------------------------------------------------------------------------------------------"

    echo "📌 高风险容器概览"
    echo ""
    local found=0

    while IFS= read -r container_name; do
        [ -z "$container_name" ] && continue
        inspect_json=$(docker inspect "$container_name" 2>/dev/null || true)
        [ -z "$inspect_json" ] && continue

        privileged=$(printf '%s' "$inspect_json" | jq -r '.[0].HostConfig.Privileged // false')
        sock_mount=$(printf '%s' "$inspect_json" | jq -r '.[0].Mounts[]? | select(.Source=="/var/run/docker.sock" or .Source=="/run/docker.sock") | .Source' | head -n1)
        port_bindings=$(printf '%s' "$inspect_json" | jq -r '.[0].NetworkSettings.Ports // {} | to_entries[]? | "\(.key) => \(.value[0].HostIp // "0.0.0.0"):\(.value[0].HostPort // "")"' )

        if [ "$privileged" = "true" ] || [ -n "$sock_mount" ] || [ -n "$port_bindings" ]; then
            found=1
            echo "容器: $container_name"
            [ "$privileged" = "true" ] && echo "  ⚠️ privileged=true"
            [ -n "$sock_mount" ] && echo "  ⚠️ 挂载 docker.sock"
            if [ -n "$port_bindings" ]; then
                echo "  端口映射:"
                printf '%s\n' "$port_bindings" | sed 's/^/    - /'
            fi
            echo
        fi
    done < <(docker ps -a --format "{{.Names}}")

    if [ "$found" -eq 0 ]; then
        echo "未发现明显高风险容器配置。"
    else
        echo "💡 建议：对暴露端口、docker.sock、privileged 容器进行最小化收敛。"
    fi
    pause_return
}

# Docker 日志轮转
config_log_rotation() {
    require_docker || {
        pause_return
        return
    }

    echo "📑 配置 Docker 日志轮转（防止磁盘爆满）"
    echo "当前配置将限制单个容器日志文件最大 ${DOCKER_LOG_MAX_SIZE}，最多保留 ${DOCKER_LOG_MAX_FILE} 个文件。"
    read -r -p "是否应用此配置？(Y/N): " confirm
    [[ ! "$confirm" =~ ^[Yy]$ ]] && echo "已取消" && return

    mkdir -p /etc/docker

    tmp_json=$(mktemp)
    if command -v jq &>/dev/null; then
        local jq_ok=true
        if [ -f /etc/docker/daemon.json ]; then
            jq --arg size "$DOCKER_LOG_MAX_SIZE" --arg file "$DOCKER_LOG_MAX_FILE" \
               '. + {"log-driver": "json-file", "log-opts": {"max-size": $size, "max-file": $file}}' \
               /etc/docker/daemon.json > "$tmp_json" || jq_ok=false
        else
            jq -n --arg size "$DOCKER_LOG_MAX_SIZE" --arg file "$DOCKER_LOG_MAX_FILE" \
               '{"log-driver": "json-file", "log-opts": {"max-size": $size, "max-file": $file}}' > "$tmp_json" || jq_ok=false
        fi
        if [ "$jq_ok" = true ]; then
            [ -f /etc/docker/daemon.json ] && cp /etc/docker/daemon.json /etc/docker/daemon.json.bak
            mv "$tmp_json" /etc/docker/daemon.json
        else
            echo "⚠️ 配置写入失败，daemon.json 未做修改"
            rm -f "$tmp_json"
            return 1
        fi
    else
        cat >> /etc/docker/daemon.json <<EOF
{
  "log-driver": "json-file",
  "log-opts": {
    "max-size": "${DOCKER_LOG_MAX_SIZE}",
    "max-file": "${DOCKER_LOG_MAX_FILE}"
  }
}
EOF
        echo "⚠️ 未安装 jq，配置可能覆盖原有内容，请手动检查 /etc/docker/daemon.json"
    fi

    echo "🔄 重启 Docker 服务..."
    systemctl restart docker || true
    echo "✅ 日志轮转配置已生效"
    echo "💡 现有容器需要重启才会应用新日志配置"
    pause_return
}

# 批量清理（停止容器/悬空镜像/深度清理）
clean_stopped_and_unused() {
    require_docker || {
        pause_return
        return
    }

    local stopped_ids stop_names dangling_images name confirm cid img
    local need_protect all_images used_images to_delete_images
    local deep_networks net build_cache_items has_build_cache
    local cache_dry_run line id size cache_count cache_size
    local volume_names vol

    stopped_ids=$(docker ps -aq --filter "status=exited" --filter "status=created" 2>/dev/null || true)
    stop_names=()
    for cid in $stopped_ids; do
        name=$(docker inspect -f '{{.Name}}' "$cid" | sed 's/^\///')
        stop_names+=("$name")
    done

    dangling_images=$(docker images --filter "dangling=true" --format "{{.Repository}}:{{.Tag}}" 2>/dev/null)

    if [ ${#stop_names[@]} -gt 0 ] || [ -n "$dangling_images" ]; then
        echo "📋 以下资源将被清理"
        if [ ${#stop_names[@]} -gt 0 ]; then
            echo ""
            echo "停止的容器："
            for name in "${stop_names[@]}"; do
                echo "  - $name"
            done
        fi
        if [ -n "$dangling_images" ]; then
            echo ""
            echo "悬空镜像（dangling）："
            echo "$dangling_images" | while read -r img; do
                echo "  - $img"
            done
        fi
        echo ""
        read -r -p "确认删除上述停止的容器和悬空镜像？(Y/N): " confirm
        if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
            echo "已取消"
            pause_return
            return
        fi

        if [ ${#stop_names[@]} -gt 0 ]; then
            echo ""
            echo "🧹 清理停止的容器..."
            for cid in $stopped_ids; do
                docker rm "$cid" >/dev/null 2>&1 || true
            done
            echo "✅ 已删除 ${#stop_names[@]} 个停止的容器"
        fi

        echo ""
        echo "🧹 清理悬空镜像..."
        docker image prune -f || true
        echo "✅ 悬空镜像清理完成"
    else
        echo "✅ 没有停止的容器或悬空镜像需要清理。"
    fi

    need_protect=$(protect_runlike_container)

    all_images=$(docker images --format "{{.Repository}}:{{.Tag}}" 2>/dev/null | grep -v "<none>" || true)
    used_images=$(docker ps --format "{{.Image}}" 2>/dev/null | sort -u || true)
    to_delete_images=()
    while read -r img; do
        if ! echo "$used_images" | grep -qx "$img"; then
            to_delete_images+=("$img")
        fi
    done <<< "$all_images"

    deep_networks=()
    while IFS= read -r net; do
        deep_networks+=("$net")
    done < <(docker network ls --format "{{.Name}}" --filter "dangling=true" 2>/dev/null)

    build_cache_items=()
    has_build_cache=false
    if command -v docker &>/dev/null && docker builder prune --dry-run &>/dev/null; then
        cache_dry_run=$(docker builder prune --dry-run 2>/dev/null)
        if [[ "$cache_dry_run" =~ "would be removed" ]] && ! [[ "$cache_dry_run" =~ "0 would be removed" ]]; then
            while IFS= read -r line; do
                if [[ "$line" =~ ^([0-9a-f]{12})\s+([0-9.]+[KMGT]?B) ]]; then
                    id="${BASH_REMATCH[1]}"; size="${BASH_REMATCH[2]}"
                    build_cache_items+=("$id ($size)")
                elif [[ "$line" =~ ^([0-9a-f]{12}) ]]; then
                    build_cache_items+=("$line")
                fi
            done <<< "$cache_dry_run"
            if [ ${#build_cache_items[@]} -gt 0 ]; then
                has_build_cache=true
            else
                cache_count=$(echo "$cache_dry_run" | grep -oP 'Would remove \K[0-9]+' | head -1 || true)
                cache_size=$(echo "$cache_dry_run" | grep -oP 'reclaimable space: \K[0-9.]+[KMGT]?B' | head -1 || true)
                if [ -n "$cache_count" ] && [ "$cache_count" -gt 0 ]; then
                    has_build_cache=true
                    if [ -n "$cache_size" ]; then
                        build_cache_items=("共 $cache_count 个缓存条目，将释放 $cache_size")
                    else
                        build_cache_items=("共 $cache_count 个缓存条目")
                    fi
                fi
            fi
        fi
    fi

    volume_names=()
    for vol in $(docker volume ls -qf dangling=true 2>/dev/null); do
        volume_names+=("$vol")
    done

    if [ ${#to_delete_images[@]} -eq 0 ] && [ ${#deep_networks[@]} -eq 0 ] && [ "$has_build_cache" = false ] && [ ${#volume_names[@]} -eq 0 ]; then
        echo ""
        echo "✅ 没有需要深度清理的资源（无未使用镜像、网络、缓存、卷）。"
    else
        echo ""
        echo "⚡ 是否需要深度清理以下资源？"
        if [ ${#to_delete_images[@]} -gt 0 ]; then
            echo "  - 未被任何容器引用的镜像（带标签）："
            for img in "${to_delete_images[@]}"; do
                echo "      $img"
            done
        fi
        if [ ${#deep_networks[@]} -gt 0 ]; then
            echo "  - 未使用的 Docker 网络："
            for net in "${deep_networks[@]}"; do
                echo "      $net"
            done
        fi
        if [ "$has_build_cache" = true ]; then
            if [ ${#build_cache_items[@]} -gt 0 ] && [[ ! "${build_cache_items[0]}" =~ ^共 ]]; then
                echo "  - Docker 构建缓存条目："
                for item in "${build_cache_items[@]}"; do
                    echo "      $item"
                done
            else
                echo "  - Docker 构建缓存：${build_cache_items[0]}"
            fi
        fi
        if [ ${#volume_names[@]} -gt 0 ]; then
            echo "  - 未使用的卷（删除后将永久丢失数据）："
            for vol in "${volume_names[@]}"; do
                echo "      $vol"
            done
        fi
        echo ""
        read -r -p "确认执行深度清理？(Y/N): " confirm_deep
        if [[ "$confirm_deep" =~ ^[Yy]$ ]]; then
            echo "正在执行 docker system prune -a ..."
            docker system prune -a -f || true
            echo "正在清理未使用的卷..."
            docker volume prune -f || true
            echo "✅ 深度清理完成"
        else
            echo "跳过深度清理"
        fi
    fi

    [ "$need_protect" = true ] && remove_protect_container

    echo ""
    echo "💡 提示：所有清理操作已完成。"
    pause_return
}

# 命令导出
export_container_start_cmd() {
    require_docker || {
        pause_return
        return
    }

    local container
    container=$(select_containers single "📦 请选择要导出命令的容器：") || { pause_return; return; }
    [ -z "$container" ] && { pause_return; return; }

    check_runlike || { pause_return; return; }

    local filename="${BACKUP_DIR}/${container}_run_cmd.sh"
    echo "# 容器 $container 的启动命令" > "$filename"
    echo "# 生成时间: $(date)" >> "$filename"
    echo "" >> "$filename"
    if docker run --rm -v /var/run/docker.sock:/var/run/docker.sock "$RUNLIKE_IMAGE" "$container" > "$filename" 2>/dev/null; then
        echo "✅ 启动命令已保存到: $filename"
        echo "💡 使用方法: bash $filename"
    else
        echo "⚠️ 导出失败"
        rm -f "$filename"
    fi
    pause_return
}

# 文件浏览
browse_container_files() {
    require_docker || {
        pause_return
        return
    }

    local container
    container=$(select_containers single "📦 请选择要浏览文件的容器：") || { pause_return; return; }
    [ -z "$container" ] && return

    echo "当前容器: $container"
    printf "请输入要浏览的容器内绝对路径（回车则默认为 /）: "
    read -r path < /dev/tty || true
    if [ -z "$path" ]; then
        path="/"
    fi

    if ! docker exec "$container" test -e "$path" 2>/dev/null; then
        echo "⚠️ 路径 $path 在容器内不存在"
        pause_return
        return
    fi

    if docker exec "$container" test -f "$path" 2>/dev/null; then
        echo "📄 文件内容（前20行）:"
        echo "---------------------------------------------------"
        docker exec "$container" head -n 20 "$path" 2>/dev/null || echo "无法读取文件"
        echo "---------------------------------------------------"
        read -r -p "是否查看完整内容？(Y/N): " full
        if [[ "$full" =~ ^[Yy]$ ]]; then
            docker exec "$container" cat "$path" 2>/dev/null || echo "读取失败"
        fi
    elif docker exec "$container" test -d "$path" 2>/dev/null; then
        echo "📁 目录内容:"
        echo "---------------------------------------------------"
        docker exec "$container" ls -lah --color=never "$path" 2>/dev/null || echo "无法列出目录"
        echo "---------------------------------------------------"
    else
        echo "⚠️ 路径存在但不是普通文件或目录"
    fi
    pause_return
}

# 网络管理
container_network_menu() {
    require_docker || {
        pause_return
        return
    }
    while true; do
        clear
        echo "===== 容器网络管理 ====="
        echo "1) 查看容器 IP 地址"
        echo "2) 查看 Docker 网络"
        echo "3) 创建自定义网络"
        echo "4) 删除自定义网络"
        echo "5) 将容器连接到网络"
        echo "6) 将容器从网络断开"
        echo "7) 修改容器重启策略"
        echo "0) 返回主菜单"
        read -r -p "请选择: " net_opt

        case $net_opt in
            1)
                if ensure_cmd jq; then
                    echo "📋 容器 IP 地址列表:"
                    echo "---------------------------------------------------"
                    docker ps -q | while IFS= read -r cid; do
                        # 一次 inspect 同时取容器名和 IP，避免每个容器调 2 次 docker inspect
                        inspect_json=$(docker inspect "$cid" 2>/dev/null) || continue
                        name=$(echo "$inspect_json" | jq -r '.[0].Name // empty' | sed 's/^\///')
                        ip=$(echo "$inspect_json" | jq -r '[(.[0].NetworkSettings.Networks // {})[].IPAddress] | join("")')
                        echo "$name : ${ip:-未连接}"
                    done
                    echo "---------------------------------------------------"
                else
                    echo "⚠️ jq 未安装，无法查看 IP"
                fi
                pause_return
                ;;
            2)
                docker network ls
                pause_return
                ;;
            3)
                read -r -p "请输入网络名称: " net_name
                if [ -z "$net_name" ]; then
                    echo "⚠️ 错误：网络名称不能为空！"
                    pause_return
                    continue
                fi
                read -r -p "请输入子网（如 172.20.0.0/24，回车则为默认）: " subnet
                if [ -n "$subnet" ]; then
                    if docker network create --subnet="$subnet" "$net_name" 2>/dev/null; then
                        echo "✅ 网络 $net_name 已创建"
                    else
                        echo "⚠️ 创建失败：名称可能已存在或子网格式无效"
                    fi
                else
                    if docker network create "$net_name" 2>/dev/null; then
                        echo "✅ 网络 $net_name 已创建"
                    else
                        echo "⚠️ 创建失败：名称可能已存在"
                    fi
                fi
                pause_return
                ;;
            4)
                echo "可删除的网络列表："
                local networks=()
                local i=1
                while IFS= read -r net; do
                    echo "$i) $net"
                    networks+=("$net")
                    ((i++))
                done < <(docker network ls --format "{{.Name}}")
                if [ ${#networks[@]} -eq 0 ]; then
                    echo "⚠️ 没有找到任何网络"
                    pause_return
                    continue
                fi
                echo "0) 取消"
                read -r -p "请选择要删除的网络序号: " sel
                if ! [[ "$sel" =~ ^[0-9]+$ ]]; then
                    echo "⚠️ 无效选择：请输入数字序号"
                    pause_return
                    continue
                fi
                if [[ "$sel" == "0" ]] || [ -z "${networks[$((sel-1))]}" ]; then
                    echo "已取消"
                    pause_return
                    continue
                fi
                local net_name="${networks[$((sel-1))]}"
                read -r -p "确认删除网络 $net_name？(Y/N): " del_confirm
                [[ ! "$del_confirm" =~ ^[Yy]$ ]] && echo "已取消" && pause_return && continue
                docker network rm "$net_name" 2>/dev/null
                if [ $? -eq 0 ]; then
                    echo "✅ 网络 $net_name 已删除"
                else
                    echo "⚠️ 删除失败（网络可能正在被使用或是系统默认网络）"
                fi
                pause_return
                ;;
            5)
                local container
                container=$(select_containers single "📦 请选择要连接网络的容器：") || { pause_return; continue; }
                [ -z "$container" ] && continue

                echo "可用的网络："
                local networks=()
                local i=1
                while IFS= read -r net; do
                    echo "$i) $net"
                    networks+=("$net")
                    ((i++))
                done < <(docker network ls --format "{{.Name}}")
                if [ ${#networks[@]} -eq 0 ]; then
                    echo "⚠️ 没有可用的网络"
                    pause_return
                    continue
                fi
                echo "0) 取消"
                read -r -p "请选择网络序号: " sel
                if ! [[ "$sel" =~ ^[0-9]+$ ]]; then
                    echo "⚠️ 无效选择：请输入数字序号"
                    pause_return
                    continue
                fi
                if [[ "$sel" == "0" ]] || [ -z "${networks[$((sel-1))]}" ]; then
                    echo "已取消"
                    pause_return
                    continue
                fi
                local net_name="${networks[$((sel-1))]}"
                docker network connect "$net_name" "$container" 2>/dev/null
                if [ $? -eq 0 ]; then
                    echo "✅ 容器 $container 已连接到网络 $net_name"
                else
                    echo "⚠️ 连接失败（可能已连接或不支持的操作）"
                fi
                pause_return
                ;;
            6)
                local container
                container=$(select_containers single "📦 请选择要断开网络的容器：") || { pause_return; continue; }
                [ -z "$container" ] && continue

                echo "容器 $container 已连接的网络："
                local networks=()
                local i=1
                while IFS= read -r net; do
                    [ -z "$net" ] && continue
                    echo "$i) $net"
                    networks+=("$net")
                    ((i++))
                done < <(docker inspect -f '{{range $net, $conf := .NetworkSettings.Networks}}{{$net}}{{"\n"}}{{end}}' "$container" 2>/dev/null)
                if [ ${#networks[@]} -eq 0 ]; then
                    echo "⚠️ 容器 $container 没有连接任何网络"
                    pause_return
                    continue
                fi
                echo "0) 取消"
                read -r -p "请选择要断开的网络序号: " sel
                if ! [[ "$sel" =~ ^[0-9]+$ ]]; then
                    echo "⚠️ 无效选择：请输入数字序号"
                    pause_return
                    continue
                fi
                if [[ "$sel" == "0" ]] || [ -z "${networks[$((sel-1))]}" ]; then
                    echo "已取消"
                    pause_return
                    continue
                fi
                local net_name="${networks[$((sel-1))]}"
                docker network disconnect "$net_name" "$container" 2>/dev/null
                if [ $? -eq 0 ]; then
                    echo "✅ 容器 $container 已从网络 $net_name 断开"
                else
                    echo "⚠️ 断开失败（可能为默认网络或当前唯一网络）"
                fi
                pause_return
                ;;
            7)
                local selected_names
                selected_names=$(select_containers multi "📦 请选择修改重启策略的容器：")
                if [ -z "$selected_names" ]; then
                    pause_return
                    continue
                fi

                local containers=($selected_names)
                echo ""
                echo "📋 将修改以下 ${#containers[@]} 个容器的重启策略："
                for cn in "${containers[@]}"; do
                    local cur_policy
                    cur_policy=$(docker inspect "$cn" -f '{{.HostConfig.RestartPolicy.Name}}' 2>/dev/null)
                    echo "   • $cn (当前: ${cur_policy:-未设置})"
                done

                echo ""
                echo "💡 可选重启策略:"
                echo "1) no             - 容器退出时不自动重启"
                echo "2) on-failure     - 仅在非正常退出时重启"
                echo "3) always         - 总是重启"
                echo "4) unless-stopped - 除非手动停止，否则总是重启"
                echo "0) 取消"
                read -r -p "请选择新的策略 (1-4): " policy_choice

                local new_policy=""
                case $policy_choice in
                    1) new_policy="no" ;;
                    2)
                        new_policy="on-failure"
                        read -r -p "设置最大重试次数（回车默认无限）: " max_retries
                        if [[ -n "$max_retries" ]]; then
                            if [[ "$max_retries" =~ ^[0-9]+$ ]]; then
                                new_policy="on-failure:$max_retries"
                            else
                                echo "⚠️ 无效输入，将使用无限次重试"
                            fi
                        fi
                        ;;
                    3) new_policy="always" ;;
                    4) new_policy="unless-stopped" ;;
                    0) echo "已取消"; pause_return; continue ;;
                    *) echo "⚠️ 无效选择"; pause_return; continue ;;
                esac

                echo ""
                echo "即将对以下 ${#containers[@]} 个容器应用新策略: $new_policy"
                for cn in "${containers[@]}"; do
                    echo "   • $cn"
                done

                read -r -p "确认继续？(Y/N): " confirm
                if [[ -z "$confirm" ]]; then
                    echo "⚠️ 无效选择"
                    pause_return
                    continue
                fi
                if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
                    echo "已取消"
                    pause_return
                    continue
                fi

                local success_count=0
                local fail_count=0
                for cn in "${containers[@]}"; do
                    if docker update --restart="$new_policy" "$cn" >/dev/null 2>&1; then
                        echo "✅ $cn 重启策略已更新为 $new_policy"
                        success_count=$((success_count + 1))
                    else
                        echo "⚠️ $cn 更新失败"
                        fail_count=$((fail_count + 1))
                    fi
                done
                echo ""
                echo "✅ 操作完成：成功 $success_count 个，失败 $fail_count 个"
                pause_return
                ;;
            0)
                break
                ;;
            *)
                echo "⚠️ 无效选择"
                pause_return
                ;;
        esac
    done
    return
}

# 导出镜像
export_image() {
    require_docker || {
        pause_return
        return
    }
    local images_list
    images_list=$(docker images --format "{{.Repository}}:{{.Tag}}" 2>/dev/null | grep -v "<none>" | sort || true)
    if [ -z "$images_list" ]; then
        echo "⚠️ 没有可导出的镜像"
        pause_return
        return
    fi

    clear
    echo "📦 请选择要导出的镜像："
    echo "---------------------------------------------------"
    local i=1
    local img_array=()
    while IFS= read -r img; do
        echo "$i) $img"
        img_array+=("$img")
        ((i++))
    done <<< "$images_list"
    echo "---------------------------------------------------"
    echo "📦 支持单选或多选（用空格分隔，如: 1 或 1 3 5）"
    echo "0) 取消"
    read -r -p "请输入序号: " sel

    if [[ " $sel " == *" 0 "* ]] || [[ "$sel" == "0" ]]; then
        echo "已取消"
        pause_return
        return
    fi

    local selected_indices=()
    for token in $sel; do
        if [[ "$token" =~ ^[0-9]+$ ]] && [ "$token" -ge 1 ] && [ "$token" -le ${#img_array[@]} ]; then
            selected_indices+=("$token")
        fi
    done

    if [ ${#selected_indices[@]} -eq 0 ]; then
        echo "⚠️ 无效选择"
        pause_return
        return
    fi

    local success_count=0
    local fail_count=0
    for idx in "${selected_indices[@]}"; do
        local selected_img="${img_array[$((idx-1))]}"
        local safe_name
        safe_name=$(echo "$selected_img" | tr '/' '_' | tr ':' '_')
        local output_file="${BACKUP_DIR}/${safe_name}.tar"
        echo "📦 正在导出镜像 $selected_img 到 $output_file"
        local img_size_kb
        img_size_kb=$(docker image inspect -f '{{.Size}}' "$selected_img" 2>/dev/null || echo 0)
        img_size_kb=$((img_size_kb / 1024))
        if ! require_disk_space "$BACKUP_DIR" "$img_size_kb" "导出镜像 $selected_img"; then
            echo "⚠️ 跳过导出: $selected_img"
            fail_count=$((fail_count + 1))
            continue
        fi
        if docker save -o "$output_file" "$selected_img" 2>/dev/null; then
            echo "✅ 导出完成，文件大小: $(du -h "$output_file" | cut -f1)"
            success_count=$((success_count + 1))
        else
            echo "⚠️ 导出失败: $selected_img"
            fail_count=$((fail_count + 1))
        fi
    done
    pause_return
}

# 导入镜像
import_image() {
    require_docker || {
        pause_return
        return
    }
    shopt -s nullglob
    local tar_files=("${BACKUP_DIR}"/*.tar)
    shopt -u nullglob
    if [ ${#tar_files[@]} -eq 0 ]; then
        echo "⚠️ 在 ${BACKUP_DIR} 下没有找到 .tar 镜像文件"
        pause_return
        return
    fi

    clear
    echo "📦 请选择要导入的镜像："
    echo "---------------------------------------------------"
    local i=1
    for f in "${tar_files[@]}"; do
        echo "$i) $(basename "$f") ($(du -h "$f" | cut -f1))"
        ((i++))
    done
    echo "---------------------------------------------------"
    echo "📦 支持单选或多选（用空格分隔，如: 1 或 1 3 5）"
    echo "0) 取消"
    read -r -p "请输入序号: " sel

    if [[ -z "$sel" ]]; then
        echo "⚠️ 无效选择"
        pause_return
        return
    fi

    if [[ " $sel " == *" 0 "* ]] || [[ "$sel" == "0" ]]; then
        echo "已取消"
        pause_return
        return
    fi

    local selected_indices=()
    for token in $sel; do
        if [[ "$token" =~ ^[0-9]+$ ]] && [ "$token" -ge 1 ] && [ "$token" -le ${#tar_files[@]} ]; then
            selected_indices+=("$token")
        fi
    done

    if [ ${#selected_indices[@]} -eq 0 ]; then
        echo "⚠️ 无效选择"
        pause_return
        return
    fi

    for idx in "${selected_indices[@]}"; do
        local file="${tar_files[$((idx-1))]}"
        echo "📥 正在导入镜像: $(basename "$file")"
        if docker load -i "$file"; then
            echo "✅ 导入完成"
        else
            echo "⚠️ 导入失败: $(basename "$file")"
        fi
    done
    pause_return
}

container_tools_menu() {
    while true; do
        clear
        echo "===== 容器管理工具 ====="
        echo "1) 容器实时监控"
        echo "2) 查看容器日志"
        echo "3) 进入容器 Shell"
        echo "4) Docker 磁盘分析"
        echo "5) Docker 健康报告"
        echo "6) Docker 安全审计"
        echo "7) Docker 日志轮转"
        echo "8) 深度清理（容器/镜像）"
        echo "9) 命令导出"
        echo "10) 文件浏览"
        echo "11) 网络管理"
        echo "12) 导出镜像"
        echo "13) 导入镜像"
        echo "0) 返回主菜单"
        read -r -p "请选择: " tool_opt

        case $tool_opt in
            1) show_container_stats || true ;;
            2) view_container_logs || true ;;
            3) enter_container_shell || true ;;
            4) show_disk_usage || true ;;
            5) docker_health_report || true ;;
            6) docker_security_audit || true ;;
            7) config_log_rotation || true ;;
            8) clean_stopped_and_unused || true ;;
            9) export_container_start_cmd || true ;;
            10) browse_container_files || true ;;
            11) container_network_menu || true ;;
            12) export_image || true ;;
            13) import_image || true ;;
            0) return ;;
            *) echo "⚠️ 无效选择"; pause_return ;;
        esac
    done
    return
}

# ===================== 主菜单选项 17：镜像加速 =====================
set_docker_mirror() {
    require_docker || {
        pause_return
        return
    }

    local url

    if [ ${#DOCKER_REGISTRY_MIRROR_NAMES[@]} -ne ${#DOCKER_REGISTRY_MIRRORS[@]} ]; then
        echo "⚠️ 镜像预设名称与地址数量不一致，请检查 DOCKER_REGISTRY_MIRROR_NAMES / DOCKER_REGISTRY_MIRRORS"
        pause_return
        return 1
    fi

    if ! ensure_cmd jq; then
        echo "⚠️ jq 安装失败，无法安全合并配置"
        pause_return
        return 1
    fi

    echo "🐳 配置 Docker 镜像加速器(支持单选/多选，空格分隔)"
    echo "---------------------------------------------------"
    echo "📌 当前配置:"

    local existing_mirrors=()
    if [ -f /etc/docker/daemon.json ]; then
        if command -v jq &>/dev/null; then
            mirrors=$(jq -r '.["registry-mirrors"]? // [] | .[]' /etc/docker/daemon.json 2>/dev/null || true)
            if [ -n "$mirrors" ]; then
                echo "$mirrors" | sed 's/^/  - /'
                mapfile -t existing_mirrors <<< "$mirrors"
            else
                echo "  无"
            fi
        else
            mirrors=$(grep -oP '"registry-mirrors":\s*\[\s*"\K[^"]+' /etc/docker/daemon.json 2>/dev/null || true)
            if [ -n "$mirrors" ]; then
                echo "$mirrors" | sed 's/^/  - /'
                mapfile -t existing_mirrors <<< "$mirrors"
            else
                echo "  无"
            fi
        fi
    else
        echo "  未配置"
    fi

    echo "---------------------------------------------------"

    local preset_count=${#DOCKER_REGISTRY_MIRRORS[@]}
    local idx=1
    local pi=0
    while [ $pi -lt $preset_count ]; do
        echo "${idx}) ${DOCKER_REGISTRY_MIRROR_NAMES[$pi]} (${DOCKER_REGISTRY_MIRRORS[$pi]})"
        idx=$((idx+1))
        pi=$((pi+1))
    done

    local DEL_INDEX=$((1 + preset_count))
    local CUSTOM_INDEX=$((DEL_INDEX + 1))
    echo "${DEL_INDEX}) 删除无效地址"
    echo "${CUSTOM_INDEX}) 自定义地址"
    echo "0) 取消"

    read -r -p "请选择: " sel

    if [[ -z "$sel" ]]; then
        echo "⚠️ 无效选择"
        pause_return
        return
    fi

    if [[ " $sel " == *" 0 "* ]] || [[ "$sel" == "0" ]]; then
        echo "已取消"
        pause_return
        return
    fi

    local final_mirrors=()
    local has_custom=false
    local has_other=false

    for token in $sel; do
        if [[ "$token" =~ ^[0-9]+$ ]] && [ "$token" -ge 1 ] && [ "$token" -lt "$DEL_INDEX" ]; then
            has_other=true
            url="${DOCKER_REGISTRY_MIRRORS[$((token-1))]}"
            if [ -n "$url" ]; then
                final_mirrors+=("$url")
            fi
            continue
        fi

        if [ "$token" = "$DEL_INDEX" ]; then
            if [ ${#existing_mirrors[@]} -eq 0 ]; then
                echo "⚠️ 当前没有配置镜像地址"
                pause_return
                return
            fi

            echo "📋 当前已配置的镜像地址："
            local di=1
            for em in "${existing_mirrors[@]}"; do
                echo "  $di) $em"
                di=$((di+1))
            done
            read -r -p "🗑️ 请选择要删除的地址（多选空格分隔，0 取消）: " del_sel

            if [ -z "$del_sel" ] || [ "$del_sel" == "0" ]; then
                echo "已取消"
                pause_return
                return
            fi

            local to_delete=()
            for dnum in $del_sel; do
                if [[ "$dnum" =~ ^[0-9]+$ ]] && [ "$dnum" -ge 1 ] && [ "$dnum" -le ${#existing_mirrors[@]} ]; then
                    to_delete+=("${existing_mirrors[$((dnum-1))]}")
                fi
            done

            if [ ${#to_delete[@]} -eq 0 ]; then
                echo "⚠️ 无效选择"
                pause_return
                return
            fi

            echo "📦 即将删除以下镜像地址："
            for d in "${to_delete[@]}"; do
                echo "  - $d"
            done
            read -r -p "确认删除并重启 Docker ？(Y/N): " confirm_del
            if [[ ! "$confirm_del" =~ ^[Yy]$ ]]; then
                echo "已取消"
                pause_return
                return
            fi

            local new_list=()
            local em d skip
            for em in "${existing_mirrors[@]}"; do
                skip=false
                for d in "${to_delete[@]}"; do
                    if [ "$em" == "$d" ]; then
                        skip=true
                        break
                    fi
                done
                if [ "$skip" = false ]; then
                    new_list+=("$em")
                fi
            done

            local tmp_file_del
            tmp_file_del=$(mktemp)
            local jq_ok=true
            if [ ${#new_list[@]} -eq 0 ]; then
                echo "ℹ️ 已删除全部镜像地址，将移除 registry-mirrors 配置"
                jq 'del(.["registry-mirrors"])' /etc/docker/daemon.json > "$tmp_file_del" || jq_ok=false
            else
                local json_arr_del
                json_arr_del=$(printf '%s\n' "${new_list[@]}" | jq -R . | jq -s . || true)
                jq --argjson nm "$json_arr_del" '.["registry-mirrors"] = $nm' /etc/docker/daemon.json > "$tmp_file_del" || jq_ok=false
            fi
            if [ "$jq_ok" = true ]; then
                cp /etc/docker/daemon.json /etc/docker/daemon.json.bak
                mv "$tmp_file_del" /etc/docker/daemon.json
            else
                echo "⚠️ 配置写入失败，daemon.json 未做修改"
                rm -f "$tmp_file_del"
                pause_return
                return
            fi
            echo "📝 配置文件已更新"

            echo "🔄 重启 Docker 服务..."
            if systemctl restart docker; then
                echo "✅ Docker 重启成功"
            else
                echo "⚠️ Docker 重启失败，请检查: systemctl status docker"
            fi

            pause_return
            return
        fi

        if [ "$token" = "$CUSTOM_INDEX" ]; then
            if [ "$has_custom" = false ]; then
                read -r -p "📝 请输入自定义加速器地址（多个用空格分隔）: " custom_input
                if [[ -z "$custom_input" ]]; then
                    echo "⚠️ 未输入任何地址，操作取消"
                    pause_return
                    return
                fi

                local custom_added=0
                for url in $custom_input; do
                    if [[ ! "$url" =~ ^https?:// ]]; then
                        continue
                    fi

                    local duplicate=false
                    for existing_url in "${existing_mirrors[@]}"; do
                        if [ "$existing_url" = "$url" ]; then
                            echo "⚠️ 地址已存在于当前配置中，跳过: $url"
                            duplicate=true
                            break
                        fi
                    done

                    if [ "$duplicate" = false ]; then
                        for added_url in "${final_mirrors[@]}"; do
                            if [ "$added_url" = "$url" ]; then
                                echo "⚠️ 地址已在本次选择中，跳过: $url"
                                duplicate=true
                                break
                            fi
                        done
                    fi

                    if [ "$duplicate" = false ]; then
                        final_mirrors+=("$url")
                        custom_added=$((custom_added+1))
                    fi
                done

                if [ "$custom_added" -eq 0 ]; then
                    echo "⚠️ 没有添加任何有效地址，操作取消"
                    pause_return
                    return
                fi

                has_custom=true
            fi
            continue
        fi

        echo "⚠️ 无效选择"
        pause_return
        return
    done

    if [ "$has_other" = false ] && [ "$has_custom" = true ]; then
        local existing=()
        if [ -f /etc/docker/daemon.json ] && command -v jq &>/dev/null; then
            mapfile -t existing < <(jq -r '.["registry-mirrors"]? // [] | .[]' /etc/docker/daemon.json 2>/dev/null)
        fi
        final_mirrors=("${existing[@]}" "${final_mirrors[@]}")
        if [ ${#final_mirrors[@]} -gt 1 ]; then
            local temp_mirrors=()
            local seen=""
            for m in "${final_mirrors[@]}"; do
                if [[ ! " $seen " =~ " $m " ]]; then
                    temp_mirrors+=("$m")
                    seen="$seen $m"
                fi
            done
            final_mirrors=("${temp_mirrors[@]}")
        fi
    fi

    if [ ${#final_mirrors[@]} -eq 0 ]; then
        echo "⚠️ 没有可写入的镜像地址，操作取消"
        pause_return
        return
    fi

    mkdir -p /etc/docker
    tmp_file=$(mktemp)
    json_array=$(printf '%s\n' "${final_mirrors[@]}" | jq -R . | jq -s . || true)

    local jq_ok=true
    if [ -f /etc/docker/daemon.json ]; then
        jq --argjson new_mirrors "$json_array" \
           '.["registry-mirrors"] = $new_mirrors' \
           /etc/docker/daemon.json > "$tmp_file" || jq_ok=false
    else
        jq -n --argjson new_mirrors "$json_array" \
           '{ "registry-mirrors": $new_mirrors }' > "$tmp_file" || jq_ok=false
    fi
    if [ "$jq_ok" = false ]; then
        echo "⚠️ 配置写入失败，daemon.json 未做修改"
        rm -f "$tmp_file"
        pause_return
        return 1
    fi

    if [ -f /etc/docker/daemon.json ] && cmp -s "$tmp_file" /etc/docker/daemon.json; then
        rm -f "$tmp_file"
        echo "ℹ️ 配置未发生变化，无需重启 Docker"
        pause_return
        return
    fi

    echo "📦 将配置以下镜像源（共 ${#final_mirrors[@]} 个）："
    for url in "${final_mirrors[@]}"; do
        echo "  - $url"
    done

    [ -f /etc/docker/daemon.json ] && cp /etc/docker/daemon.json /etc/docker/daemon.json.bak
    mv "$tmp_file" /etc/docker/daemon.json
    echo "📝 写入配置完成"
    echo "🔄 重启 Docker 服务..."

    if systemctl restart docker; then
        echo "✅ Docker 重启成功"
    else
        echo "⚠️ Docker 重启失败"
        echo "👉 请检查: systemctl status docker"
    fi

    pause_return
}

# ===================== 主菜单选项 18：切换系统语言 =====================
switch_lang() {
    [ "$EUID" -ne 0 ] && echo "错误：请以 root 权限运行" && return 1
    echo "正在快速切换系统语言为 zh_CN.UTF-8..."

    if [[ "$OS" == "debian" || "$OS" == "ubuntu" || "$OS" == "armbian" ]]; then
        local NEED_INSTALL=false
        ! command -v locale-gen &> /dev/null && NEED_INSTALL=true
        [[ "$OS" == "ubuntu" ]] && ! dpkg -l | grep -q "language-pack-zh-hans" && NEED_INSTALL=true

        if [ "$NEED_INSTALL" = true ]; then
            echo "正在补全语言环境 (仅首次运行需等待)..."
            apt-get update -qq > /dev/null 2>&1 || true
            if [[ "$OS" == "ubuntu" ]]; then
                apt-get install -y locales language-pack-zh-hans -qq > /dev/null 2>&1 || true
            else
                apt-get install -y locales -qq > /dev/null 2>&1 || true
            fi
        fi

        # 只增补目标行，不覆盖整个文件（先备份原文件）
        if [ -f /etc/locale.gen ]; then
            cp /etc/locale.gen "/etc/locale.gen.bak.$(date +%Y%m%d_%H%M%S)"
            if grep -qE '^[[:space:]]*#[[:space:]]*zh_CN\.UTF-8[[:space:]]+UTF-8' /etc/locale.gen; then
                sed -i -E 's/^[[:space:]]*#[[:space:]]*(zh_CN\.UTF-8[[:space:]]+UTF-8)/\1/' /etc/locale.gen
            elif ! grep -qE '^[[:space:]]*zh_CN\.UTF-8[[:space:]]+UTF-8' /etc/locale.gen; then
                echo "zh_CN.UTF-8 UTF-8" >> /etc/locale.gen
            fi
        else
            echo "zh_CN.UTF-8 UTF-8" > /etc/locale.gen
        fi

        if [[ "$(locale -a 2>/dev/null || true)" != *"zh_CN.utf8"* ]]; then
            echo "正在编译语言环境..."
            /usr/sbin/locale-gen zh_CN.UTF-8 > /dev/null 2>&1 || true
        fi

        cat << 'EOF' > /etc/default/locale
LANG=zh_CN.UTF-8
LANGUAGE=zh_CN:zh
LC_ALL=zh_CN.UTF-8
EOF

        if [ -f /etc/dpkg/dpkg.cfg.d/excludes ]; then
            echo "ℹ️ 该文件会阻止安装语言包附带的文档，现将其备份后删除以便完整安装中文语言包"
            cp /etc/dpkg/dpkg.cfg.d/excludes "/etc/dpkg/dpkg.cfg.d/excludes.bak.$(date +%Y%m%d_%H%M%S)"
            rm -f /etc/dpkg/dpkg.cfg.d/excludes > /dev/null 2>&1
        fi

    elif [[ "$OS" == "alpine" ]]; then
        apk add --no-cache musl-locales musl-locales-lang > /dev/null 2>&1
        echo "export LANG=zh_CN.UTF-8" > /etc/profile.d/lang.sh
    fi

    export LANG=zh_CN.UTF-8
    export LC_ALL=zh_CN.UTF-8
    echo "✅ 系统语言切换完成，请重新连接 SSH 生效"
    pause_return
}

# ===================== 主菜单选项 19：安装 SSH 登录面板 (MOTD) =====================
install_motd() {
if [ "$EUID" -ne 0 ]; then 
  echo "错误：请以 root 权限运行此脚本"
  return 1
fi

local SSHD_CONFIG TARGET_PATH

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
        if ! command -v bash >/dev/null 2>&1; then apk add bash 2>/dev/null || true; fi
        ;;
    *)
        true > /etc/motd
        ;;
esac

SSHD_CONFIG="/etc/ssh/sshd_config"
if [ -f "$SSHD_CONFIG" ]; then
    if grep -q '^[#]*\s*PrintMotd' "$SSHD_CONFIG"; then
        sed -i 's/^[#]*\s*PrintMotd.*/PrintMotd no/' "$SSHD_CONFIG" || true
    else
        echo 'PrintMotd no' >> "$SSHD_CONFIG"
    fi
    if grep -q '^[#]*\s*PrintLastLog' "$SSHD_CONFIG"; then
        sed -i 's/^[#]*\s*PrintLastLog.*/PrintLastLog no/' "$SSHD_CONFIG" || true
    else
        echo 'PrintLastLog no' >> "$SSHD_CONFIG"
    fi
    sed -i '/^Banner /d' "$SSHD_CONFIG" || true
fi

for pamfile in /etc/pam.d/sshd /etc/pam.d/login; do
    if [ -f "$pamfile" ]; then
        sed -i 's/^\([^#]*pam_motd\.so\)/#\1/' "$pamfile" || true
    fi
done

for dynamic_motd in /run/motd.dynamic /etc/motd.dynamic /var/run/motd.dynamic; do
    [ -f "$dynamic_motd" ] && true > "$dynamic_motd"
done

[ -d /etc/update-motd.d ] && chmod -x /etc/update-motd.d/* 2>/dev/null

if command -v systemctl >/dev/null 2>&1; then
    systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || true
elif [ -f /etc/init.d/ssh ]; then
    /etc/init.d/ssh restart || true
else
    echo "⚠️ 警告：无法自动重启 SSH 服务，请手动重启"
fi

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

# CPU 内存与磁盘
MEM_INFO=$(awk '/^MemTotal:/{mtotal=$2} /^MemFree:/{mfree=$2} /^Buffers:/{buffers=$2} /^Cached:/{cached=$2} /^SReclaimable:/{sreclaimable=$2} /^Shmem:/{shmem=$2} END{if (mtotal>0) {diff=mfree+cached+sreclaimable+buffers; if (mtotal>=diff) used=mtotal-diff; else used=mtotal-mfree; used+=shmem; printf "%dM / %.2fG (%.2f%%)", used/1024+0.5, mtotal/1048576, used*100/mtotal}}' /proc/meminfo)
[ -z "$MEM_INFO" ] && MEM_INFO=$(free -m | awk '/^Mem:|^内存：/{total=$2; used=$2-$4-$6+$5; printf "%dM / %.2fG (%.2f%%)", used, total/1024, used*100/total}')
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
chmod +x "$TARGET_PATH"
echo "✅ 安装成功！请重新连接 SSH 终端查看效果。"
pause_return
}

# ===================== 主菜单 =====================
while true; do
    clear
    echo "---------------------------------------------------" >&2
    echo "🐳 Docker 工具箱 v${SCRIPT_VERSION}  by：${SCRIPT_AUTHOR}"
    echo "bash <(curl -sL ${SCRIPT_URL})"
    echo "---------------------------------------------------" >&2
    echo "1) 安装 Docker & Compose"
    echo "2) 更新 Docker & Compose"
    echo "3) 管理 Docker & Compose"
    echo "4) 卸载 Docker & Compose"
    echo "5) 管理 Nginx Proxy Manager"
    echo "6) 管理 Portainer"
    echo "7) 管理 Lucky"
    echo "8) 管理 1Panel"
    echo "9) 管理 Caddy"
    echo "10) 停止所有 Docker 容器"
    echo "11) 重启所有 Docker 容器"
    echo "12) 清理 Docker 系统垃圾"
    echo "13) 修复 Docker 网络"
    echo "14) 自愈 Docker"
    echo "15) 端口管理"
    echo "16) 容器管理"
    echo "17) 镜像加速"
    echo "18) 切换系统语言 (zh_CN.UTF-8)"
    echo "19) 安装 SSH 登录面板 (MOTD)"
    echo "0) 退出"
    read -r -p "请选择: " choice
    case $choice in
        1) install_docker || true; show_versions; pause_return ;;
        2) update_docker || true; pause_return ;;
        3) manage_compose || true ;;
        4) uninstall_docker || true; pause_return ;;
        5) service_menu npm "Nginx Proxy Manager" || true ;;
        6) service_menu portainer "Portainer" || true ;;
        7) service_menu lucky "Lucky" || true ;;
        8) service_menu panel "1Panel" || true ;;
        9) caddy_menu || true ;;
        10) stop_all_containers || true ;;
        11) restart_all_containers || true ;;
        12) cleanup_system || true ;;
        13) fix_network || true ;;
        14) self_heal || true ;;
        15) open_ports || true ;;
        16) container_tools_menu || true ;;
        17) set_docker_mirror || true ;;
        18) switch_lang || true ;;
        19) install_motd || true ;;
        0) exit 0 ;;
        *) echo "⚠️ 无效选择"; pause_return ;;
    esac
done
