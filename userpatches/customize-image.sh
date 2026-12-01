#!/usr/bin/env bash
# Armbian 镜像定制钩子：在目标 rootfs 的 chroot 环境中执行。
# 仅在目标镜像内安装软件、部署 Alist 和启用 systemd 服务。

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

log "更新目标 rootfs 的 APT 软件包索引"
apt-get update

# 所有包均安装在目标 rootfs 中，架构由 Armbian rootfs 决定（OneCloud 为 ARMv7/armhf）。
PACKAGES=(
    curl wget git vim nano htop
    jq unzip zip sudo
    iperf3 ethtool net-tools iproute2
    ca-certificates tar
    nodejs npm
    adb
    python3 python3-pip python3-venv
)

log "安装基础工具、Node.js/npm、ADB、Python3/pip/venv"
apt-get install -y --no-install-recommends "${PACKAGES[@]}"

# 安装官方 AList Linux ARMv7 发布包；不可使用 amd64/arm64 构建。
ALIST_API="https://api.github.com/repos/AlistGo/alist/releases/latest"
ALIST_ASSET="alist-linux-arm-7.tar.gz"
ALIST_TMP="$(mktemp -d)"
cleanup() {
    rm -rf "$ALIST_TMP"
}
trap cleanup EXIT

log "查询 AList 最新稳定版及 ARMv7 下载地址"
ALIST_RELEASE_JSON="${ALIST_TMP}/release.json"
curl -fsSL --retry 3 --retry-delay 2 "$ALIST_API" -o "$ALIST_RELEASE_JSON"
ALIST_TAG="$(jq -er '.tag_name' "$ALIST_RELEASE_JSON")"
ALIST_URL="$(jq -r --arg asset "$ALIST_ASSET" '[.assets[] | select(.name == $asset) | .browser_download_url][0] // empty' "$ALIST_RELEASE_JSON")"
if [[ -z "$ALIST_URL" ]]; then
    log "错误：AList Release ${ALIST_TAG} 中未找到 ${ALIST_ASSET}"
    exit 1
fi

log "下载 AList ${ALIST_TAG} (${ALIST_ASSET})"
curl -fL --retry 3 --retry-delay 2 "$ALIST_URL" -o "${ALIST_TMP}/${ALIST_ASSET}"

# 若 GitHub Release API 提供 SHA256 digest，则执行校验。
ALIST_DIGEST="$(jq -r --arg asset "$ALIST_ASSET" '[.assets[] | select(.name == $asset) | (.digest // empty)][0] // empty' "$ALIST_RELEASE_JSON")"
if [[ "$ALIST_DIGEST" == sha256:* ]]; then
    EXPECTED_SHA256="${ALIST_DIGEST#sha256:}"
    echo "${EXPECTED_SHA256}  ${ALIST_TMP}/${ALIST_ASSET}" | sha256sum --check --status
    log "AList SHA256 校验通过"
else
    log "该 Release 未提供 API digest，跳过 SHA256 校验"
fi

mkdir -p "${ALIST_TMP}/unpack"
tar -xzf "${ALIST_TMP}/${ALIST_ASSET}" -C "${ALIST_TMP}/unpack"
ALIST_BIN="$(find "${ALIST_TMP}/unpack" -type f -name alist -perm /111 -print -quit)"
if [[ -z "$ALIST_BIN" ]]; then
    ALIST_BIN="$(find "${ALIST_TMP}/unpack" -type f -name alist -print -quit)"
fi
if [[ -z "$ALIST_BIN" ]]; then
    log "错误：AList 压缩包中没有找到 alist 可执行文件"
    exit 1
fi
install -D -m 0755 "$ALIST_BIN" /usr/local/bin/alist

# 创建专用低权限运行账户。
if ! id alist >/dev/null 2>&1; then
    useradd --system --home-dir /var/lib/alist --create-home \
        --shell /usr/sbin/nologin alist
fi
install -d -o alist -g alist -m 0750 /var/lib/alist

# overlay 在 customize-image.sh 中映射为 /tmp/overlay。
SERVICE_SRC="/tmp/overlay/etc/systemd/system/alist.service"
if [[ ! -f "$SERVICE_SRC" ]]; then
    log "错误：缺少 overlay 中的 alist.service"
    exit 1
fi
install -D -m 0644 "$SERVICE_SRC" /etc/systemd/system/alist.service

# 记录安装版本，便于设备启动后核验。
install -d -m 0755 /etc/onecloud
{
    echo "BOARD=${BOARD_NAME:-onecloud}"
    echo "ALIST_VERSION=${ALIST_TAG}"
    echo "ALIST_ASSET=${ALIST_ASSET}"
    echo "NODEJS_VERSION=$(node --version)"
    echo "NPM_VERSION=$(npm --version)"
    echo "ADB_VERSION=$(adb version | head -n 1)"
    echo "PYTHON_VERSION=$(python3 --version 2>&1)"
    echo "PIP_VERSION=$(python3 -m pip --version)"
} > /etc/onecloud/preinstalled-software
chmod 0644 /etc/onecloud/preinstalled-software

# 只设置开机启动，不在构建 chroot 中启动服务。
systemctl enable alist.service

log "安装检查："
for cmd in curl wget git vim nano htop jq unzip zip sudo iperf3 ethtool \
           ifconfig ip node npm adb python3; do
    if command -v "$cmd" >/dev/null 2>&1; then
        log "OK: ${cmd} -> $(command -v "$cmd")"
    else
        log "错误：安装后仍找不到命令 ${cmd}"
        exit 1
    fi
done
python3 -m pip --version >/dev/null
python3 -m venv --help >/dev/null
log "Python pip/venv 检查通过"

apt-get clean
rm -rf /var/lib/apt/lists/*
