
#!/usr/bin/env bash
# Armbian 镜像定制钩子：在目标 rootfs 的 chroot 环境中执行。
# 当前版本仅安装 AList，不集成 Dashboard，不安装其他开发环境。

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

#-----------------------------------------------------------------
# ==========================================
# 首次 SSH 登录后设置 AList 管理员密码
# ==========================================

log "配置首次启动 AList 密码初始化脚本"

cat > /root/provisioning.sh <<'EOF'
#!/usr/bin/env bash
set -Eeuo pipefail

echo
echo "======================================"
echo "       OneCloud AList 初始化"
echo "======================================"
echo

# 确保有交互终端
if [[ ! -r /dev/tty ]]; then
    echo "没有检测到交互终端，跳过 AList 密码设置"
    exit 0
fi

# 将交互输入输出绑定到 SSH 终端
exec </dev/tty >/dev/tty 2>&1

echo "正在启动 AList..."
systemctl start alist

# 等待服务启动
for i in $(seq 1 30); do
    if systemctl is-active --quiet alist; then
        break
    fi
    sleep 1
done

if ! systemctl is-active --quiet alist; then
    echo "错误：AList 启动失败"
    echo "请执行 systemctl status alist 检查"
    exit 1
fi

# 给 AList 数据库初始化留一点时间
sleep 2

echo
echo "请设置 AList Web 管理员密码"
echo "用户名：admin"
echo

while true; do
    read -rsp "请输入新密码: " PASS1
    echo

    read -rsp "请再次输入密码: " PASS2
    echo

    if [[ -z "$PASS1" ]]; then
        echo "密码不能为空，请重新输入"
        continue
    fi

    if [[ "$PASS1" != "$PASS2" ]]; then
        echo "两次密码不一致，请重新输入"
        continue
    fi

    break
done

echo
echo "正在设置 AList 管理员密码..."

if runuser -u alist -- /bin/sh -c \
    'cd /var/lib/alist && exec /usr/local/bin/alist admin set "$1"' \
    sh "$PASS1"; then

    echo
    echo "AList 管理员密码设置成功！"
    echo "访问地址：http://设备IP:5244"
    echo "登录账号：admin"
else
    echo
    echo "密码设置失败，请检查 AList 数据库和服务状态"
    unset PASS1 PASS2
    exit 1
fi

unset PASS1 PASS2

echo
echo "OneCloud 首次初始化完成！"
rm -f /root/provisioning.sh
EOF

chmod 700 /root/provisioning.sh

log "首次启动 AList 密码初始化脚本配置完成"

apt-get clean
rm -rf /var/lib/apt/lists/*

log "AList 安装完成"
# --------------------------------------------------
# OneCloud Dashboard
# --------------------------------------------------

log "安装 OneCloud Dashboard"

DASHBOARD_SRC="/tmp/overlay/opt/onecloud-dashboard"

if [[ ! -d "$DASHBOARD_SRC" ]]; then
    log "错误：缺少 Dashboard 文件"
    exit 1
fi

install -d -m 0755 /opt/onecloud-dashboard

cp -a "$DASHBOARD_SRC/." /opt/onecloud-dashboard/

# 创建 Dashboard 专用用户

if ! id dashboard >/dev/null 2>&1; then
    useradd --system \
        --home-dir /opt/onecloud-dashboard \
        --shell /usr/sbin/nologin \
        dashboard
fi

chown -R root:root /opt/onecloud-dashboard

find /opt/onecloud-dashboard \
    -type d -exec chmod 755 {} \;

find /opt/onecloud-dashboard \
    -type f -exec chmod 644 {} \;

# 安装 Dashboard 服务

DASHBOARD_SERVICE="/tmp/overlay/etc/systemd/system/onecloud-dashboard.service"

if [[ ! -f "$DASHBOARD_SERVICE" ]]; then
    log "错误：缺少 onecloud-dashboard.service"
    exit 1
fi

install -D -m 0644 \
    "$DASHBOARD_SERVICE" \
    /etc/systemd/system/onecloud-dashboard.service

systemctl enable onecloud-dashboard.service

# Python 检查

if ! python3 -c "import http.server, json, os, subprocess"; then
    log "错误：Python3 环境异常"
    exit 1
fi

log "Dashboard 安装完成"
