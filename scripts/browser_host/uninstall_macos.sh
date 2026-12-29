#!/bin/sh
# PineVault Native Messaging Host —— macOS 卸载入口。
# 仅删除本 Host（app.pinevault.bridge）对应的 manifest、wrapper 与二进制。
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

exec python3 "$SCRIPT_DIR/install_native_host.py" --platform macos --uninstall "$@"
