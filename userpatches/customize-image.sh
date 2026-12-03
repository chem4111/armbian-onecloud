#!/usr/bin/env bash
# Armbian 镜像定制钩子：在目标 rootfs 的 chroot 环境中执行。
# 当前版本仅安装 AList，不集成 Dashboard，不安装其他开发环境。

echo "[ONECLOUD] customize-image.sh STARTED"
set -Eeuo pipefail

log() {
    echo "[onecloud-customize] $*"
}

# Armbian 参数顺序：RELEASE LINUXFAMILY BOARD BUILD_DESKTOP
BOARD_NAME="${3:-}"

if [[ -n "$BOARD_NAME" && "$BOARD_NAME" != "onecloud" ]]; then
    log "检测到 BOARD=${BOARD_NAME}，不是 onecloud，跳过定制。"
    exit 0
fi

export DEBIAN_FRONTEND=noninteractive

# 只安装 AList 下载和解压所需的工具。
PACKAGES=(
    curl
    jq
    ca-certificates
    tar
    python3
    file
)

log "更新目标 rootfs 的 APT 软件包索引"
apt-get update

log "安装 AList 必要依赖"
apt-get install -y --no-install-recommends "${PACKAGES[@]}"

# --------------------------------------------------
# 下载并安装 AList ARMv7
# --------------------------------------------------

ALIST_API="https://api.github.com/repos/AlistGo/alist/releases/latest"
ALIST_ASSET="alist-linux-arm-7.tar.gz"

ALIST_TMP="$(mktemp -d)"

cleanup() {
    rm -rf "$ALIST_TMP"
}
trap cleanup EXIT

log "查询 AList 最新 Release"

ALIST_RELEASE_JSON="${ALIST_TMP}/release.json"

curl -fsSL --retry 3 --retry-delay 2 \
    "$ALIST_API" \
    -o "$ALIST_RELEASE_JSON"

ALIST_TAG="$(jq -er '.tag_name' "$ALIST_RELEASE_JSON")"

ALIST_URL="$(
    jq -r --arg asset "$ALIST_ASSET" \
    '[.assets[] | select(.name == $asset) | .browser_download_url][0] // empty' \
    "$ALIST_RELEASE_JSON"
)"

if [[ -z "$ALIST_URL" ]]; then
    log "错误：AList Release ${ALIST_TAG} 中未找到 ${ALIST_ASSET}"
    exit 1
fi

log "下载 AList ${ALIST_TAG}"

curl -fL --retry 3 --retry-delay 2 \
    "$ALIST_URL" \
    -o "${ALIST_TMP}/${ALIST_ASSET}"

# --------------------------------------------------
# SHA256 校验
# --------------------------------------------------

ALIST_DIGEST="$(
    jq -r --arg asset "$ALIST_ASSET" \
    '[.assets[] | select(.name == $asset) | (.digest // empty)][0] // empty' \
    "$ALIST_RELEASE_JSON"
)"

if [[ "$ALIST_DIGEST" == sha256:* ]]; then
    EXPECTED_SHA256="${ALIST_DIGEST#sha256:}"

    echo "${EXPECTED_SHA256}  ${ALIST_TMP}/${ALIST_ASSET}" \
        | sha256sum --check --status

    log "AList SHA256 校验通过"
else
    log "该 Release 未提供 SHA256 digest，跳过校验"
fi

# --------------------------------------------------
# 解压安装
# --------------------------------------------------

mkdir -p "${ALIST_TMP}/unpack"

tar -xzf "${ALIST_TMP}/${ALIST_ASSET}" \
    -C "${ALIST_TMP}/unpack"

ALIST_BIN="$(
    find "${ALIST_TMP}/unpack" \
    -type f -name alist -perm /111 -print -quit
)"

if [[ -z "$ALIST_BIN" ]]; then
    ALIST_BIN="$(
        find "${ALIST_TMP}/unpack" \
        -type f -name alist -print -quit
    )"
fi

if [[ -z "$ALIST_BIN" ]]; then
    log "错误：AList 压缩包中没有找到 alist 可执行文件"
    exit 1
fi

install -D -m 0755 "$ALIST_BIN" /usr/local/bin/alist

# --------------------------------------------------
# 创建专用运行账户
# --------------------------------------------------

if ! id alist >/dev/null 2>&1; then
    useradd --system \
        --home-dir /var/lib/alist \
        --create-home \
        --shell /usr/sbin/nologin \
        alist
fi

install -d \
    -o alist \
    -g alist \
    -m 0750 \
    /var/lib/alist

# --------------------------------------------------
# 安装 systemd 服务
# --------------------------------------------------

# overlay 在 customize-image.sh 中映射为 /tmp/overlay。
SERVICE_SRC="/tmp/overlay/etc/systemd/system/alist.service"

if [[ ! -f "$SERVICE_SRC" ]]; then
    log "错误：缺少 overlay 中的 alist.service"
    exit 1
fi

install -D -m 0644 \
    "$SERVICE_SRC" \
    /etc/systemd/system/alist.service

# --------------------------------------------------
# 记录安装信息
# --------------------------------------------------

install -d -m 0755 /etc/onecloud

{
    echo "BOARD=${BOARD_NAME:-onecloud}"
    echo "ALIST_VERSION=${ALIST_TAG}"
    echo "ALIST_ASSET=${ALIST_ASSET}"
} > /etc/onecloud/preinstalled-software

chmod 0644 /etc/onecloud/preinstalled-software


# 只设置开机启动，不在构建 chroot 中启动服务。
systemctl enable alist.service

# --------------------------------------------------
# 安装检查
# --------------------------------------------------

log "检查安装结果"

for cmd in curl jq tar alist; do
    if command -v "$cmd" >/dev/null 2>&1; then
        log "OK: ${cmd} -> $(command -v "$cmd")"
    else
        log "错误：找不到命令 ${cmd}"
        exit 1
    fi
done

log "AList 版本：${ALIST_TAG}"
log "AList 安装路径：$(command -v alist)"
log "AList systemd 服务：$(systemctl is-enabled alist.service)"

# ==========================================================
# OneCloud 首次启动初始化
# 当前初始化项目：AList、File Browser
# 后续可扩展其他服务
# ==========================================================

log "配置 OneCloud 首次启动初始化脚本"

cat > /root/onecloud-firstboot-setup.sh <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_NAME="OneCloud 首次初始化"

ALIST_BIN="/usr/local/bin/alist"
ALIST_DATA="/var/lib/alist"

FILEBROWSER_BIN="/usr/local/bin/filebrowser"
FILEBROWSER_DB="/var/lib/filebrowser/filebrowser.db"

# 退出时清理密码变量
cleanup() {
    unset ALIST_PASS1 ALIST_PASS2
    unset FB_PASS1 FB_PASS2
}
trap cleanup EXIT

echo
echo "=========================================="
echo "          OneCloud 首次初始化"
echo "=========================================="
echo
echo "本次将初始化以下服务："
echo "  1. AList"
echo "  2. File Browser"
echo

# 确保有交互终端
if [[ ! -r /dev/tty ]]; then
    echo "没有检测到交互终端，跳过初始化"
    exit 0
fi

# 将输入输出绑定到 SSH 终端
exec </dev/tty >/dev/tty 2>&1

# ==========================================================
# 密码输入函数
# ==========================================================

read_password() {
    local service_name="$1"
    local password1=""
    local password2=""

    while true; do
        echo
        echo "设置 ${service_name} 管理员密码"

        read -rsp "请输入新密码: " password1
        echo

        read -rsp "请再次输入密码: " password2
        echo

        if [[ -z "$password1" ]]; then
            echo "密码不能为空，请重新输入"
            continue
        fi

        if [[ "$password1" != "$password2" ]]; then
            echo "两次密码不一致，请重新输入"
            continue
        fi

        REPLY_PASSWORD="$password1"
        unset password1 password2
        return 0
    done
}

# ==========================================================
# 等待 systemd 服务启动
# ==========================================================

wait_service() {
    local service="$1"
    local timeout="${2:-30}"

    for ((i=0; i<timeout; i++)); do
        if systemctl is-active --quiet "$service"; then
            return 0
        fi
        sleep 1
    done

    echo "错误：${service} 启动失败"
    systemctl status "$service" --no-pager || true
    return 1
}

# ==========================================================
# 1. 初始化 AList
# ==========================================================

init_alist() {
    echo
    echo "=========================================="
    echo "              初始化 AList"
    echo "=========================================="

    if [[ ! -x "$ALIST_BIN" ]]; then
        echo "错误：找不到 AList 程序"
        return 1
    fi

    echo "正在启动 AList..."
    systemctl start alist

    wait_service alist 30

    read_password "AList"
    ALIST_PASS1="$REPLY_PASSWORD"
    unset REPLY_PASSWORD

    echo
    echo "正在设置 AList 管理员密码..."

    if runuser -u alist -- /bin/sh -c \
        'cd /var/lib/alist && exec /usr/local/bin/alist admin set "$1"' \
        sh "$ALIST_PASS1"; then

        echo "AList 管理员密码设置成功"
        echo "访问地址：http://设备IP:5244"
        echo "登录账号：admin"
    else
        echo "错误：AList 密码设置失败"
        return 1
    fi

    unset ALIST_PASS1
}

# ==========================================================
# 2. 初始化 File Browser
# ==========================================================

init_filebrowser() {
    echo
    echo "=========================================="
    echo "           初始化 File Browser"
    echo "=========================================="

    if [[ ! -x "$FILEBROWSER_BIN" ]]; then
        echo "错误：找不到 File Browser 程序"
        return 1
    fi

    echo "正在启动 File Browser..."
    systemctl start filebrowser

    # 等待 File Browser 创建数据库
    for ((i=0; i<30; i++)); do
        if [[ -s "$FILEBROWSER_DB" ]]; then
            break
        fi
        sleep 1
    done

    if [[ ! -s "$FILEBROWSER_DB" ]]; then
        echo "错误：File Browser 数据库初始化失败"
        systemctl status filebrowser --no-pager || true
        return 1
    fi

    # 停止服务，避免服务进程与 CLI 同时操作数据库
    systemctl stop filebrowser

    read_password "File Browser"
    FB_PASS1="$REPLY_PASSWORD"
    unset REPLY_PASSWORD

    echo
    echo "正在设置 File Browser 管理员密码..."

    if runuser -u filebrowser -- "$FILEBROWSER_BIN" users update admin \
        --password "$FB_PASS1" \
        --database "$FILEBROWSER_DB"; then

        echo "File Browser 管理员密码设置成功"
        echo "访问地址：http://设备IP:8081"
        echo "登录账号：admin"
    else
        echo "错误：File Browser 密码设置失败"
        systemctl start filebrowser || true
        return 1
    fi

    unset FB_PASS1

    # 恢复服务
    systemctl start filebrowser
    wait_service filebrowser 30
}

# ==========================================================
# 初始化主流程
# ==========================================================

init_alist
init_filebrowser

echo
echo "=========================================="
echo "       OneCloud 首次初始化完成"
echo "=========================================="
echo
echo "AList:"
echo "  http://设备IP:5244"
echo
echo "File Browser:"
echo "  http://设备IP:8081"
echo

# 初始化成功后删除脚本和登录触发器
rm -f /root/onecloud-firstboot-setup.sh
rm -f /etc/profile.d/onecloud-firstboot.sh

echo "首次初始化脚本及触发器已清理"

EOF

chmod 700 /root/onecloud-firstboot-setup.sh

# 首次 root 交互式 SSH 登录自动执行初始化
cat > /etc/profile.d/onecloud-firstboot.sh <<'EOF'
#!/bin/bash

if [[ $EUID -eq 0 ]] &&
   [[ $- == *i* ]] &&
   [[ -t 0 && -t 1 ]] &&
   [[ -x /root/onecloud-firstboot-setup.sh ]]; then

    /root/onecloud-firstboot-setup.sh || {
        echo
        echo "OneCloud 首次初始化未完成，请检查错误后重新登录重试。"
    }
fi
EOF

chmod 644 /etc/profile.d/onecloud-firstboot.sh

log "OneCloud 首次登录初始化触发配置完成"



# --------------------------------------------------
# OneCloud Dashboard
# --------------------------------------------------

log "安装 OneCloud Dashboard"

DASHBOARD_SRC="/tmp/overlay/opt/onecloud-dashboard"
DASHBOARD_DST="/opt/onecloud-dashboard"
DASHBOARD_SERVICE="/tmp/overlay/etc/systemd/system/onecloud-dashboard.service"

# 检查源目录
if [[ ! -d "$DASHBOARD_SRC" ]]; then
    log "错误：缺少 Dashboard 文件目录"
    exit 1
fi

# 检查服务文件
if [[ ! -f "$DASHBOARD_SERVICE" ]]; then
    log "错误：缺少 onecloud-dashboard.service"
    exit 1
fi

# 安装 Dashboard 文件
install -d -m 0755 "$DASHBOARD_DST"
cp -a "$DASHBOARD_SRC/." "$DASHBOARD_DST/"

# 检查必要文件
for file in \
    server.py \
    monitor.py \
    config.json \
    www/index.html \
    www/css/style.css \
    www/js/app.js \
    www/icons/logo.svg
do
    if [[ ! -f "$DASHBOARD_DST/$file" ]]; then
        log "错误：Dashboard 缺少文件 $file"
        exit 1
    fi
done

# 创建 Dashboard 专用用户
if ! id dashboard >/dev/null 2>&1; then
    useradd --system \
        --home-dir "$DASHBOARD_DST" \
        --no-create-home \
        --shell /usr/sbin/nologin \
        dashboard
fi

# 设置只读程序文件权限
chown -R root:root "$DASHBOARD_DST"

find "$DASHBOARD_DST" \
    -type d -exec chmod 0755 {} \;

find "$DASHBOARD_DST" \
    -type f -exec chmod 0644 {} \;

# 检查 Python3
if ! command -v python3 >/dev/null 2>&1; then
    log "错误：未找到 Python3"
    exit 1
fi

if ! python3 -c "import http.server, json, os, subprocess, threading"; then
    log "错误：Python3 标准库环境异常"
    exit 1
fi

# 安装 systemd 服务
install -D -m 0644 \
    "$DASHBOARD_SERVICE" \
    /etc/systemd/system/onecloud-dashboard.service

# 检查 systemd 服务文件
systemd-analyze verify \
    /etc/systemd/system/onecloud-dashboard.service

# 设置开机启动
systemctl enable onecloud-dashboard.service

# 记录 Dashboard 安装信息
{
    echo "DASHBOARD_VERSION=1.0.0"
    echo "DASHBOARD_PORT=80"
    echo "DASHBOARD_PATH=/opt/onecloud-dashboard"
} >> /etc/onecloud/preinstalled-software

log "Dashboard Python3：$(python3 --version)"
log "Dashboard 安装路径：$DASHBOARD_DST"
log "Dashboard 服务：$(systemctl is-enabled onecloud-dashboard.service)"
log "Dashboard 安装完成"

# ==========================================================
# File Browser：轻量级网页文件管理器（ARMv7）
# 端口：8081
# ==========================================================

log "Installing File Browser..."

FILEBROWSER_VERSION="v2.63.23"
FILEBROWSER_ARCHIVE="linux-armv7-filebrowser.tar.gz"
FILEBROWSER_URL="https://github.com/filebrowser/filebrowser/releases/download/${FILEBROWSER_VERSION}/${FILEBROWSER_ARCHIVE}"
FILEBROWSER_TMP="/tmp/filebrowser-install"

mkdir -p "$FILEBROWSER_TMP"
cd "$FILEBROWSER_TMP"

# 下载 ARMv7 二进制及官方校验文件
curl -fL --retry 3 --retry-delay 2 \
    "$FILEBROWSER_URL" \
    -o "$FILEBROWSER_ARCHIVE"

curl -fL --retry 3 --retry-delay 2 \
    "https://github.com/filebrowser/filebrowser/releases/download/${FILEBROWSER_VERSION}/filebrowser_${FILEBROWSER_VERSION#v}_checksums.txt" \
    -o checksums.txt

# 校验下载文件
grep " ${FILEBROWSER_ARCHIVE}\$" checksums.txt | sha256sum -c -

# 解压并检查架构
tar -xzf "$FILEBROWSER_ARCHIVE"

if ! file ./filebrowser | grep -q "ARM"; then
    log "ERROR: File Browser binary is not ARM architecture"
    exit 1
fi

install -m 0755 ./filebrowser /usr/local/bin/filebrowser

# 创建独立运行账户
if ! id filebrowser >/dev/null 2>&1; then
    useradd --system \
        --home-dir /var/lib/filebrowser \
        --shell /usr/sbin/nologin \
        filebrowser
fi

# 数据库和文件目录
mkdir -p /var/lib/filebrowser
mkdir -p /mnt/onecloud-share

chown -R filebrowser:filebrowser /var/lib/filebrowser
chown -R filebrowser:filebrowser /mnt/onecloud-share

chmod 750 /var/lib/filebrowser
chmod 755 /mnt/onecloud-share

# 安装 systemd 服务
if [ -f /tmp/overlay/etc/systemd/system/filebrowser.service ]; then
    install -m 0644 \
        /tmp/overlay/etc/systemd/system/filebrowser.service \
        /etc/systemd/system/filebrowser.service
else
    log "ERROR: filebrowser.service not found in overlay"
    exit 1
fi

systemctl enable filebrowser.service

rm -rf "$FILEBROWSER_TMP"

log "File Browser installation completed."

#清理安装
apt-get clean
rm -rf /var/lib/apt/lists/*

log "AList、Dashboard、File Browser 安装完成"
echo "[ONECLOUD] customize-image.sh FINISHED"
