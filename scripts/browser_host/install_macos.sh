#!/bin/sh
# PineVault Native Messaging Host —— macOS 安装入口。
# 转发所有参数给跨平台 Python 安装器（platform=macos）。
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

exec python3 "$SCRIPT_DIR/install_native_host.py" --platform macos "$@"
