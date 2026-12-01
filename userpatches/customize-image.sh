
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

# --------------------------------------------------
# 预设 AList 管理员密码
# --------------------------------------------------

log "设置 AList 管理员密码"

(
    cd /var/lib/alist
    /usr/local/bin/alist admin set 'admin'
)

log "AList 管理员密码设置完成"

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

apt-get clean
rm -rf /var/lib/apt/lists/*

log "AList 安装完成"
