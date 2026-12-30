#!/usr/bin/env bash
#
# build_rust_staticlib.sh — 把 native/pinevault_core Rust crate 构建为 Apple 静态库，
# 并把头文件 / modulemap 整理到产物目录，供 Swift（Xcode / SPM）链接。
#
# 用法：
#   bash apple/ExtensionBridge/build_rust_staticlib.sh --platform macos --out build/rust-apple/macos
#   bash apple/ExtensionBridge/build_rust_staticlib.sh --platform ios      --out build/rust-apple/ios
#   bash apple/ExtensionBridge/build_rust_staticlib.sh --platform ios-sim --out build/rust-apple/ios-sim
#
# 参数：
#   --platform macos|ios|ios-sim   目标平台（必填）
#   --out <dir>                    产物输出目录（必填）
#   --debug                        构建 debug  profile（默认 release）
#   --x86_64                       macOS 额外构建 x86_64 slice 并 lipo（默认仅 arm64）
#
# 产物：
#   <out>/libpinevault_core.a
#   <out>/Headers/pinevault_core.h
#   <out>/Headers/module.modulemap
#   <out>/module.modulemap          （archive 旁的便利副本）
#
# 说明：
#   * 只构建 / 拷贝产物，不修改 crate 源码、Xcode project 或 pbxproj；
#   * ios（iphoneos 真机）与 ios-sim（模拟器）分目录输出，避免 lipo 同名 slice 冲突；
#   * 若 Rust 侧兄弟模块尚未落地导致编译失败，错误信息原样透传，本脚本不改动他人模块。

set -euo pipefail

# ---------------------------------------------------------------------------
# 参数解析
# ---------------------------------------------------------------------------

PLATFORM=""
OUT_DIR=""
PROFILE_FLAG="--release"
BUILD_X86_64=0

while [[ $# -gt 0 ]]; do
    case "$1" in
        --platform)
            PLATFORM="${2:-}"
            shift 2
            ;;
        --out)
            OUT_DIR="${2:-}"
            shift 2
            ;;
        --debug)
            PROFILE_FLAG=""
            shift
            ;;
        --x86_64)
            BUILD_X86_64=1
            shift
            ;;
        -h|--help)
            sed -n '2,30p' "$0"
            exit 0
            ;;
        *)
            echo "[error] 未知参数：$1" >&2
            exit 2
            ;;
    esac
done

if [[ -z "$PLATFORM" || -z "$OUT_DIR" ]]; then
    echo "[error] 必须提供 --platform 与 --out" >&2
    exit 2
fi

# ---------------------------------------------------------------------------
# 路径与工具链
# ---------------------------------------------------------------------------

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CRATE_DIR="$(cd "$SCRIPT_DIR/../../native/pinevault_core" && pwd)"
BRIDGE_INCLUDE_DIR="$SCRIPT_DIR/include"

# 确保 cargo / rustc 进入 PATH。
export PATH="$HOME/.cargo/bin:$PATH"

if [[ ! -d "$CRATE_DIR" ]]; then
    echo "[error] 未找到 Rust crate：$CRATE_DIR" >&2
    exit 1
fi
if [[ ! -f "$CRATE_DIR/Cargo.toml" ]]; then
    echo "[error] $CRATE_DIR/Cargo.toml 不存在" >&2
    exit 1
fi

PROFILE_DIR="release"
if [[ "$PROFILE_FLAG" == "" ]]; then
    PROFILE_DIR="debug"
fi

# 选择目标三元组。
ARCHS=()
case "$PLATFORM" in
    macos)
        ARCHS=("aarch64-apple-darwin")
        if [[ "$BUILD_X86_64" -eq 1 ]]; then
            ARCHS+=("x86_64-apple-darwin")
        fi
        ;;
    ios)
        # iphoneos 真机（arm64）。
        ARCHS=("aarch64-apple-ios")
        ;;
    ios-sim)
        # iOS 模拟器（arm64）。与真机分目录，避免 lipo slice 冲突。
        ARCHS=("aarch64-apple-ios-sim")
        ;;
    *)
        echo "[error] 不支持的平台：$PLATFORM（可选 macos|ios|ios-sim）" >&2
        exit 2
        ;;
esac

# ---------------------------------------------------------------------------
# 逐 target 构建
# ---------------------------------------------------------------------------

STAGE_DIR="$(mktemp -d -t pinevault-rust-staticlib)"
trap 'rm -rf "$STAGE_DIR"' EXIT

ARCHIVES=()

for TRIPLE in "${ARCHS[@]}"; do
    echo "==> 构建 target=$TRIPLE profile=$PROFILE_DIR"

    # 目标未安装时尝试自动补齐；失败则保留原始 rustup/cargo 报错。
    if ! rustup target list --installed 2>/dev/null | grep -q "$TRIPLE"; then
        echo "==> 目标 $TRIPLE 未安装，尝试 rustup target add"
        rustup target add "$TRIPLE" || {
            echo "[error] 无法安装 Rust 目标 $TRIPLE（可能离线或工具链缺失）" >&2
            exit 1
        }
    fi

    (
        cd "$CRATE_DIR"
        cargo build $PROFILE_FLAG --target "$TRIPLE" --manifest-path "$CRATE_DIR/Cargo.toml"
    )

    SRC_ARCHIVE="$CRATE_DIR/target/$TRIPLE/$PROFILE_DIR/libpinevault_core.a"
    if [[ ! -f "$SRC_ARCHIVE" ]]; then
        echo "[error] 构建产物缺失：$SRC_ARCHIVE" >&2
        exit 1
    fi

    STAGE_ARCHIVE="$STAGE_DIR/libpinevault_core-$TRIPLE.a"
    cp "$SRC_ARCHIVE" "$STAGE_ARCHIVE"
    ARCHIVES+=("$STAGE_ARCHIVE")
    echo "==> 已归档：$STAGE_ARCHIVE"
done

# ---------------------------------------------------------------------------
# 合并 slice（如需）
# ---------------------------------------------------------------------------

mkdir -p "$OUT_DIR/Headers"
FINAL_ARCHIVE="$OUT_DIR/libpinevault_core.a"

if [[ "${#ARCHIVES[@]}" -eq 1 ]]; then
    cp "${ARCHIVES[0]}" "$FINAL_ARCHIVE"
else
    echo "==> lipo 合并 ${#ARCHIVES[@]} 个 slice"
    lipo -create "${ARCHIVES[@]}" -output "$FINAL_ARCHIVE"
    lipo -info "$FINAL_ARCHIVE"
fi

# ---------------------------------------------------------------------------
# 整理头文件与 modulemap
# ---------------------------------------------------------------------------

# 头文件以 crate 内真实头文件为准；modulemap 取自桥接目录。
CRATE_HEADER="$CRATE_DIR/include/pinevault_core.h"
if [[ -f "$CRATE_HEADER" ]]; then
    cp "$CRATE_HEADER" "$OUT_DIR/Headers/pinevault_core.h"
else
    echo "[warn] crate 头文件缺失，回退桥接副本" >&2
    cp "$BRIDGE_INCLUDE_DIR/pinevault_core.h" "$OUT_DIR/Headers/pinevault_core.h"
fi
cp "$BRIDGE_INCLUDE_DIR/module.modulemap" "$OUT_DIR/Headers/module.modulemap"
cp "$BRIDGE_INCLUDE_DIR/module.modulemap" "$OUT_DIR/module.modulemap"

# ---------------------------------------------------------------------------
# 符号校验：确认 FFI 导出符号存在于归档中。
# ---------------------------------------------------------------------------

echo "==> 校验归档导出符号"
NM_BIN="$(command -v nm || true)"
if [[ -n "$NM_BIN" ]]; then
    # nm 读取新版 Rust 目标文件元数据时可能打印告警并以非零退出；
    # 落盘后再 grep，避免 pipefail 把 nm 的退出码误判成符号缺失。
    SYMBOL_DUMP="$(mktemp -t pinevault-nm)"
    "$NM_BIN" -g "$FINAL_ARCHIVE" >"$SYMBOL_DUMP" 2>/dev/null || true
    for SYMBOL in pv_crypto_self_test pv_free_string pv_close_handle pv_vault_unlock; do
        # Rust / Mach-O 导出符号带前导下划线（_pv_*），按子串匹配。
        if ! grep -q "_$SYMBOL" "$SYMBOL_DUMP"; then
            echo "[warn] 归档中未找到符号 $SYMBOL" >&2
        fi
    done
    rm -f "$SYMBOL_DUMP"
fi

echo
echo "==> 产物目录：$OUT_DIR"
ls -la "$OUT_DIR"
ls -la "$OUT_DIR/Headers"
echo
echo "完成：$FINAL_ARCHIVE"
