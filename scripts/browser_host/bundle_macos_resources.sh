#!/usr/bin/env bash
#
# bundle_macos_resources.sh — 把浏览器扩展源与 Native Host 二进制注入 macOS .app
# 的 Contents/Resources/，使自签包脱离源码目录也能通过主 App 一键安装浏览器插件。
#
# 注入路径（与 Dart BrowserExtensionInstaller 读取路径严格对齐）：
#   <App>.app/Contents/Resources/browser-extension/            （剔除 tests/node_modules）
#   <App>.app/Contents/Resources/native-host/pinevault-native-host
#
# 必须在 codesign 签名 .app 之前执行。
#
# 用法：
#   bash scripts/browser_host/bundle_macos_resources.sh --app <path/to/松匣.app>
#     [--extension-src <dir>] [--native-host-bin <file>] [--no-build-host]
#
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

APP=""
EXT_SRC="$REPO_ROOT/browser-extension"
HOST_BIN="$REPO_ROOT/native/browser_host/target/release/pinevault-native-host"
NO_BUILD_HOST=0

log() { printf '[bundle_macos_resources] %s\n' "$*"; }
warn() { printf '[bundle_macos_resources][warn] %s\n' "$*" >&2; }
die() { printf '[bundle_macos_resources][error] %s\n' "$*" >&2; exit 1; }

while [ $# -gt 0 ]; do
    case "$1" in
        --app)             APP="$2"; shift 2 ;;
        --extension-src)   EXT_SRC="$2"; shift 2 ;;
        --native-host-bin) HOST_BIN="$2"; shift 2 ;;
        --no-build-host)   NO_BUILD_HOST=1; shift ;;
        --help|-h)         sed -n '2,20p' "$0"; exit 0 ;;
        *) die "未知参数：$1" ;;
    esac
done

[ -n "$APP" ] || die "必须指定 --app <path/to/xxx.app>"
[ -d "$APP/Contents/Resources" ] || die "不是有效的 macOS .app（缺少 Contents/Resources）：$APP"
[ -f "$EXT_SRC/manifest.json" ] || die "扩展源目录缺少 manifest.json：$EXT_SRC"

# 注入扩展源（剔除测试和依赖目录，保留固定公钥 key）。
EXT_DST="$APP/Contents/Resources/browser-extension"
rm -rf "$EXT_DST"
mkdir -p "$EXT_DST"
/usr/bin/env python3 - "$EXT_SRC" "$EXT_DST" <<'PY'
import os, shutil, sys
src, dst = sys.argv[1], sys.argv[2]
for name in os.listdir(src):
    if name.startswith('.') or name in ('node_modules', 'tests'):
        continue
    s = os.path.join(src, name)
    d = os.path.join(dst, name)
    if os.path.isdir(s) and not os.path.islink(s):
        shutil.copytree(s, d, ignore=shutil.ignore_patterns('__pycache__', '.DS_Store'))
    elif os.path.isfile(s) or os.path.islink(s):
        shutil.copy2(s, d, follow_symlinks=False)
PY
chmod -R u=rwX,go=rX "$EXT_DST"
log "已注入扩展资源：$EXT_DST"

HOST_DST_DIR="$APP/Contents/Resources/native-host"
HOST_DST="$HOST_DST_DIR/pinevault-native-host"
if [ "$NO_BUILD_HOST" -eq 0 ] && command -v cargo >/dev/null 2>&1; then
    log "执行 cargo build --release 构建最新 Native Host ..."
    cargo build --release --manifest-path "$REPO_ROOT/native/browser_host/Cargo.toml"
fi

if [ -f "$HOST_BIN" ]; then
    mkdir -p "$HOST_DST_DIR"
    cp -f "$HOST_BIN" "$HOST_DST"
    chmod 0755 "$HOST_DST"
    log "已注入 Native Host：$HOST_DST"
else
    warn "未找到 Native Host 二进制（$HOST_BIN），本次仅注入扩展源；一键安装前需先编译 Native Host。"
fi
