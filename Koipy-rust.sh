#!/usr/bin/env bash
# koipy (Rust) 裸机一键安装 / 更新脚本，不依赖 Docker
# 用法:
#   bash koipy-install.sh                  # 全新安装，或更新已有安装（保留 config.yaml）
#   bash koipy-install.sh /path/config.yaml  # 用旧 Docker 版的 config.yaml 安装/迁移
# 可选环境变量:
#   KOIPY_VERSION=v3.0.0   指定版本（默认装最新 release）
#   KOIPY_HOME=/opt/koipy  安装目录
#   INSTALL_FFMPEG=1       顺带装 ffmpeg（仅 runtime.output: video 需要）
set -euo pipefail

INSTALL_DIR="${KOIPY_HOME:-/opt/koipy}"
VERSION="${KOIPY_VERSION:-}"
CONFIG_SRC="${1:-${KOIPY_CONFIG_SRC:-}}"
SKIP_SYSTEMD="${SKIP_SYSTEMD:-0}"
SKIP_PROBE="${SKIP_PROBE:-0}"
NONINTERACTIVE="${KOIPY_NONINTERACTIVE:-0}"
REPO="koipy-org/koipy"

say()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m警告:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m错误:\033[0m %s\n' "$*" >&2; exit 1; }

# 在终端里提问（curl | bash 时 stdin 不是终端，改读 /dev/tty）
ask() { # ask "问题" 默认值(y/n) [非交互时答案] -> 成功返回0
  local prompt="$1" def="${2:-n}" ans=""
  [ "$NONINTERACTIVE" = "1" ] && { [ "${3:-$def}" = "y" ]; return; }
  if [ -r /dev/tty ]; then
    printf '%s ' "$prompt" > /dev/tty
    read -r ans < /dev/tty || ans=""
  else
    [ "$def" = "y" ]; return
  fi
  ans="${ans:-$def}"
  case "$ans" in y|Y|yes|YES) return 0 ;; *) return 1 ;; esac
}

[ "$(id -u)" -eq 0 ] || [ "$SKIP_SYSTEMD" = "1" ] || die "请用 root 运行（或 sudo bash $0）"

case "$(uname -m)" in
  x86_64|amd64)  ARCH=amd64 ;;
  aarch64|arm64) ARCH=arm64 ;;
  *) die "不支持的架构: $(uname -m)（官方只提供 amd64 / arm64）" ;;
esac

# 基础依赖（koipy 本体是静态二进制，不需要 Python 等运行时）
need=""
for c in curl tar sha256sum; do command -v "$c" >/dev/null 2>&1 || need="$need $c"; done
if [ -n "$need" ] || [ "${INSTALL_FFMPEG:-0}" = "1" ]; then
  pkgs=""
  case "$need" in *curl*) pkgs="$pkgs curl ca-certificates" ;; esac
  case "$need" in *tar*) pkgs="$pkgs tar" ;; esac
  case "$need" in *sha256sum*) pkgs="$pkgs coreutils" ;; esac
  [ "${INSTALL_FFMPEG:-0}" = "1" ] && pkgs="$pkgs ffmpeg"
  say "安装依赖:$pkgs"
  if command -v apt-get >/dev/null 2>&1; then
    apt-get update -qq && DEBIAN_FRONTEND=noninteractive apt-get install -y -qq $pkgs
  elif command -v dnf >/dev/null 2>&1; then dnf install -y -q $pkgs
  elif command -v yum >/dev/null 2>&1; then yum install -y -q $pkgs
  elif command -v apk >/dev/null 2>&1; then apk add --no-cache $pkgs
  else die "缺少依赖$need，且未找到包管理器，请手动安装"; fi
fi

# 版本：默认取最新 release，取不到时回退到已知版本
if [ -z "$VERSION" ]; then
  # 先用 releases/latest 的跳转地址取 tag（不吃 GitHub API 限流），失败再试 API
  VERSION="$(curl -fsSI --max-time 15 "https://github.com/$REPO/releases/latest" 2>/dev/null \
    | sed -n 's#^[Ll]ocation:.*/releases/tag/\([^[:space:]]*\).*#\1#p' | tr -d '\r' | head -n1 || true)"
  if [ -z "$VERSION" ]; then
    VERSION="$(curl -fsSL --max-time 15 "https://api.github.com/repos/$REPO/releases/latest" 2>/dev/null \
      | sed -n 's/.*"tag_name":[[:space:]]*"\([^"]*\)".*/\1/p' | head -n1 || true)"
  fi
  if [ -z "$VERSION" ]; then
    VERSION="v3.0.0"
    warn "获取最新版本失败，回退到 $VERSION（可用 KOIPY_VERSION 指定）"
  fi
fi
ASSET="koipy-linux-${ARCH}-${VERSION}.tar.gz"
URL="https://github.com/$REPO/releases/download/$VERSION/$ASSET"
say "koipy $VERSION ($ARCH) -> $INSTALL_DIR"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT
say "下载 $ASSET"
curl -fL --retry 3 -o "$TMP/$ASSET" "$URL"
if curl -fsSL --max-time 30 -o "$TMP/$ASSET.sha256" "$URL.sha256"; then
  (cd "$TMP" && sha256sum -c "$ASSET.sha256" >/dev/null) || die "SHA256 校验失败，已中止"
  say "SHA256 校验通过"
else
  warn "未下载到 .sha256，跳过校验"
fi
tar -xzf "$TMP/$ASSET" -C "$TMP"
SRC="$TMP/koipy-linux-$ARCH"
[ -x "$SRC/koipy" ] && [ -d "$SRC/resources" ] || die "发布包结构异常，未找到 koipy / resources"

mkdir -p "$INSTALL_DIR"
install -m 0755 "$SRC/koipy" "$INSTALL_DIR/koipy.new"
mv -f "$INSTALL_DIR/koipy.new" "$INSTALL_DIR/koipy"
rm -rf "$INSTALL_DIR/resources.new" "$INSTALL_DIR/resources.old"
cp -a "$SRC/resources" "$INSTALL_DIR/resources.new"
[ -d "$INSTALL_DIR/resources" ] && mv "$INSTALL_DIR/resources" "$INSTALL_DIR/resources.old"
mv "$INSTALL_DIR/resources.new" "$INSTALL_DIR/resources"
rm -rf "$INSTALL_DIR/resources.old"
printf '%s\n' "$VERSION" > "$INSTALL_DIR/.version"

# 配置：给了旧配置就迁移；已有配置保留；都没有才生成示例
if [ -n "$CONFIG_SRC" ]; then
  [ -f "$CONFIG_SRC" ] || die "指定的配置文件不存在: $CONFIG_SRC"
  if [ -f "$INSTALL_DIR/config.yaml" ]; then
    cp -a "$INSTALL_DIR/config.yaml" "$INSTALL_DIR/config.yaml.bak.$(date +%Y%m%d%H%M%S)"
  fi
  cp "$CONFIG_SRC" "$INSTALL_DIR/config.yaml"
  say "已迁移配置: $CONFIG_SRC"
elif [ -f "$INSTALL_DIR/config.yaml" ]; then
  say "保留已有 config.yaml"
else
  cp "$INSTALL_DIR/resources/config.example.yaml" "$INSTALL_DIR/config.yaml"
  say "已生成示例配置 $INSTALL_DIR/config.yaml，需要填写后才能启动"
fi
chmod 600 "$INSTALL_DIR/config.yaml"

# 运行用户（systemd 模式）
RUN_USER=root
if [ "$SKIP_SYSTEMD" != "1" ]; then
  if ! id koipy >/dev/null 2>&1; then
    useradd --system --home-dir "$INSTALL_DIR" --shell /usr/sbin/nologin koipy 2>/dev/null \
      || useradd --system --home-dir "$INSTALL_DIR" --shell /sbin/nologin koipy \
      || warn "创建 koipy 用户失败，将以 root 运行"
  fi
  id koipy >/dev/null 2>&1 && RUN_USER=koipy
  [ "$RUN_USER" = "koipy" ] && chown -R koipy:koipy "$INSTALL_DIR"
fi

# 配置自检（注意：--check-config 配置不全时退出码仍为 0，要看输出）
check_config() {
  local out
  out="$(cd "$INSTALL_DIR" && ./koipy --check-config 2>&1)" || true
  printf '%s\n' "$out" | grep -vE 'INFO|bot_token|api_id' || true
  printf '%s\n' "$out" | grep -q '可以启动'
}
say "配置自检"
if ! check_config; then
  warn "配置还不能启动：请填写 admin、bot.bot-token、slaveConfig.slaves；直连时删掉示例代理（bot.proxy / network.httpProxy / network.socks5Proxy）；旧配置里的容器名地址（如 clash:7890、miaospeed:8765）要改成 127.0.0.1:映射端口"
  if ask "现在打开编辑器修改 $INSTALL_DIR/config.yaml ? [Y/n]" y n; then
    "${EDITOR:-nano}" "$INSTALL_DIR/config.yaml" < /dev/tty > /dev/tty 2>&1 \
      || vi "$INSTALL_DIR/config.yaml" < /dev/tty > /dev/tty 2>&1 || true
    chmod 600 "$INSTALL_DIR/config.yaml"
    [ "$RUN_USER" = "koipy" ] && chown koipy:koipy "$INSTALL_DIR/config.yaml"
    say "再次自检"
    check_config || { warn "配置仍未通过，改好后重新运行本脚本即可（不会覆盖 config.yaml）"; exit 2; }
  else
    warn "改好 $INSTALL_DIR/config.yaml 后重新运行本脚本即可（不会覆盖 config.yaml）"
    exit 2
  fi
fi

# Telegram 连通性自检（不消费消息，不会和正在运行的旧实例抢消息）
if [ "$SKIP_PROBE" != "1" ]; then
  say "Telegram 连通性自检 (--probe)"
  if (cd "$INSTALL_DIR" && timeout 60 ./koipy --probe); then
    say "Telegram 登录正常"
  else
    warn "--probe 未通过（检查 bot-token、代理、网络）"
    ask "仍然继续启动服务? [Y/n]" y || exit 3
  fi
fi

if [ "$SKIP_SYSTEMD" = "1" ]; then
  say "已安装到 $INSTALL_DIR（跳过 systemd）。手动启动: cd $INSTALL_DIR && ./koipy"
  exit 0
fi

command -v systemctl >/dev/null 2>&1 || die "未找到 systemd，请手动运行: cd $INSTALL_DIR && ./koipy"

# 同一个 Bot Token 不能两个实例同时跑：检测旧 Docker 容器
if command -v docker >/dev/null 2>&1 && docker ps --format '{{.Names}}' 2>/dev/null | grep -qx 'koipy'; then
  warn "检测到旧的 Docker 容器 koipy 正在运行，与新实例共用同一个 Bot Token 会互相抢消息"
  if ask "现在停止旧容器 koipy ? [y/N]" n; then
    docker stop koipy >/dev/null && say "旧容器已停止（未删除，可随时 docker start koipy 回退）"
  else
    die "请先停掉旧容器（docker stop koipy）再重新运行本脚本"
  fi
fi

cat > /etc/systemd/system/koipy.service <<EOF
[Unit]
Description=koipy (Rust)
After=network-online.target
Wants=network-online.target

[Service]
User=$RUN_USER
WorkingDirectory=$INSTALL_DIR
ExecStart=$INSTALL_DIR/koipy --data-dir $INSTALL_DIR
Environment=TZ=Asia/Shanghai
Restart=on-failure
RestartSec=5
LimitNOFILE=65536
NoNewPrivileges=true

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable koipy >/dev/null 2>&1 || true
systemctl restart koipy
sleep 2
if systemctl is-active --quiet koipy; then
  say "koipy $VERSION 已启动（systemd 服务: koipy，用户: $RUN_USER）"
  echo "  状态: systemctl status koipy"
  echo "  日志: journalctl -u koipy -f"
  echo "  更新: 重新运行本脚本（保留 config.yaml）"
  echo "  验证: 私聊 bot 发 /demo 和 /checkslaves"
else
  warn "服务未成功启动，最近日志:"
  journalctl -u koipy -n 30 --no-pager || true
  exit 1
fi
