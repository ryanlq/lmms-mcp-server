#!/usr/bin/env bash
# LMMS 无头运行时自举脚本
# 用途: 为 lmms-mcp-server 提供可用的 lmms 可执行文件（无需编译源码）
# 探测顺序: $LMMS_PATH → PATH 中的 lmms → <repo>/lmms-install/bin/lmms → 下载官方 AppImage
#
# 已处理的实战坑:
#   - AppImageLauncher 会劫持/移动 AppImage → 全程 APPIMAGELAUNCHER_DISABLE=1
#   - 1.3.0-alpha.2 的 squashfs 为 zstd 压缩，旧 runtime 的 --appimage-extract 会误报
#     "This doesn't look like a squashfs image" → 自动回退到 unsquashfs 按偏移解包
#   - 大文件下载易断 → curl 断点续传 + sha256 校验
#
# 环境变量:
#   LMMS_VERSION   覆盖版本 (默认 1.3.0-alpha.2, 与本项目格式兼容目标一致)
#   FORCE_SETUP=1  跳过探测强制重装
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INSTALL_DIR="$REPO_ROOT/lmms-install"
BIN_DIR="$INSTALL_DIR/bin"
VERSION="${LMMS_VERSION:-1.3.0-alpha.2}"

log() { echo "[setup-lmms] $*"; }

# 全程禁用 AppImageLauncher 干预 (防止执行时被移动到 ~/Applications)
export APPIMAGELAUNCHER_DISABLE=1

# ---- 1. 探测已有安装 ----
probe() {
    if [ -n "${LMMS_PATH:-}" ] && [ -x "$LMMS_PATH" ]; then
        log "使用 LMMS_PATH: $LMMS_PATH"; exit 0
    fi
    if command -v lmms >/dev/null 2>&1; then
        log "使用系统 lmms: $(command -v lmms)"; exit 0
    fi
    if [ -x "$BIN_DIR/lmms" ]; then
        log "使用已安装: $BIN_DIR/lmms"; exit 0
    fi
}
[ "${FORCE_SETUP:-0}" = "1" ] || probe

# ---- 2. 下载官方 AppImage (断点续传 + sha256 校验) ----
case "$(uname -m)" in
    x86_64)  ARCH="x86_64" ;;
    aarch64|arm64) ARCH="arm64" ;;
    *) log "不支持的架构: $(uname -m) (仅支持 linux x86_64/arm64 自动安装)"; exit 1 ;;
esac
URL="https://github.com/LMMS/lmms/releases/download/v${VERSION}/lmms-${VERSION}-linux-${ARCH}.AppImage"
APPIMAGE="$INSTALL_DIR/lmms-${VERSION}.AppImage"

mkdir -p "$INSTALL_DIR"
EXPECTED_SHA=$(curl -fsSL "https://api.github.com/repos/LMMS/lmms/releases/tags/v${VERSION}" \
    | grep -B3 "\"name\": \"$(basename "$URL")\"" \
    | grep '"digest"' | grep -o '[a-f0-9]\{64\}' | head -1 || true)

log "下载 $URL"
curl -fSL -C - --retry 3 --retry-delay 5 -o "$APPIMAGE" "$URL"

if [ -n "$EXPECTED_SHA" ]; then
    ACTUAL_SHA=$(sha256sum "$APPIMAGE" | cut -d' ' -f1)
    if [ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]; then
        log "❌ sha256 不匹配 (可能断点续传损坏)，删除重下"
        rm -f "$APPIMAGE"
        curl -fSL --retry 3 -o "$APPIMAGE" "$URL"
        ACTUAL_SHA=$(sha256sum "$APPIMAGE" | cut -d' ' -f1)
        [ "$ACTUAL_SHA" = "$EXPECTED_SHA" ] || { log "❌ 重下后仍不匹配，退出"; exit 1; }
    fi
    log "sha256 校验通过"
fi
chmod +x "$APPIMAGE"

# ---- 3. 解包 (双路径: runtime 自解包 → unsquashfs 偏移解包) ----
log "解包 AppImage..."
rm -rf "$INSTALL_DIR/squashfs-root"
EXTRACTED=0
if (cd "$INSTALL_DIR" && ./"$(basename "$APPIMAGE")" --appimage-extract >/dev/null 2>&1) \
   && [ -x "$INSTALL_DIR/squashfs-root/usr/bin/lmms" ]; then
    EXTRACTED=1
else
    # zstd 压缩的 squashfs 在旧 runtime 下自解包会失败，用系统 unsquashfs 按偏移解
    if command -v unsquashfs >/dev/null 2>&1; then
        log "runtime 自解包失败 (疑似 zstd squashfs)，回退 unsquashfs..."
        OFFSETS=$(python3 - "$APPIMAGE" <<'PY'
import sys, mmap
with open(sys.argv[1], "rb") as f:
    mm = mmap.mmap(f.fileno(), 0, access=mmap.ACCESS_READ)
    pos, hits = 0, []
    while True:
        i = mm.find(b"hsqs", pos)
        if i == -1: break
        hits.append(i); pos = i + 1
print("\n".join(map(str, hits)))
PY
)
        for off in $OFFSETS; do
            if unsquashfs -q -o "$off" -d "$INSTALL_DIR/squashfs-root" "$APPIMAGE" >/dev/null 2>&1 \
               && [ -x "$INSTALL_DIR/squashfs-root/usr/bin/lmms" ]; then
                EXTRACTED=1; log "unsquashfs 在偏移 $off 解包成功"; break
            fi
            rm -rf "$INSTALL_DIR/squashfs-root"
        done
    fi
fi
[ "$EXTRACTED" = "1" ] || { log "❌ 所有解包方式均失败"; exit 1; }

# ---- 4. 生成无头启动包装器 ----
mkdir -p "$BIN_DIR"
cat > "$BIN_DIR/lmms" <<EOF
#!/bin/sh
# 由 setup-lmms.sh 生成: 运行解包后的 LMMS (绕过 FUSE / zstd / AppImageLauncher)
DIR="\$(cd "\$(dirname "\$0")" && pwd)"
export LD_LIBRARY_PATH="\$DIR/../squashfs-root/usr/lib:\${LD_LIBRARY_PATH:-}"
# 无显示器环境(SSH/CI/容器)强制离屏渲染
: "\${QT_QPA_PLATFORM:=\${DISPLAY:+xcb}}"
export QT_QPA_PLATFORM="\${QT_QPA_PLATFORM:-offscreen}"
export APPIMAGELAUNCHER_DISABLE=1
exec "\$DIR/../squashfs-root/usr/bin/lmms" "\$@"
EOF
chmod +x "$BIN_DIR/lmms"

# ---- 5. 验证 ----
log "验证安装..."
if "$BIN_DIR/lmms" --version | head -1 | grep -q "LMMS"; then
    log "✅ LMMS 就绪: $BIN_DIR/lmms"
    log "   lmms-mcp-server 会自动发现它；或显式 export LMMS_PATH=$BIN_DIR/lmms"
else
    log "❌ 安装后验证失败，请检查 $INSTALL_DIR"
    exit 1
fi
