#!/usr/bin/env bash
#
# macos_self_sign.sh — macOS 本机自签 / ad-hoc 打包脚本
#
# 对已构建好的 .app（含 PlugIns/*.appex 扩展、Contents/Frameworks 下的 dylib / framework）
# 按“内向外”顺序签名：Frameworks（无 entitlements）→ PlugIns/*.appex（扩展专用 entitlements）
# → 主 .app（主 entitlements）。adhoc 模式用 codesign，ldid 模式用 ldid 直签 Mach-O。
#
# 用法：
#   bash scripts/signing/macos_self_sign.sh --app <path/to/Runner.app> [选项]
#
# 选项：
#   --app <path>              待签名的 .app 包（必填）
#   --identity <hash|name>    签名身份；默认 "-"（ad-hoc 自签）。可填钥匙串中证书 SHA-1/哈希或名称
#   --app-group <id>          App Group 标识（如 group.com.example.vault）；不传则不生成 app-groups
#                             entitlement，并警告扩展共享容器不可用
#   --mode adhoc|ldid        签名方式，默认 adhoc（codesign）；ldid 用于直签 Mach-O 二进制
#   --sandbox true|false      是否开启 app-sandbox，默认 false（自签 / 本机调试稳定优先）
#   --keychain-group <id>     Keychain 访问组，可重复传入；不传则不生成 keychain-access-groups
#   --options-runtime         可选：codesign 签名时附加 --options runtime（Hardened Runtime）
#   --dry-run                 只生成 entitlements 并打印将要执行的签名命令，不实际签名
#   --selftest                在临时目录构造最小假 .app，真实跑一遍 ad-hoc codesign 签名 + 验证
#                             + dry-run，结束后清理临时产物
#   --help                    显示帮助
#
# 退出码：0 成功；1 参数 / 环境错误；2 签名或校验失败。

set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TEMPLATE="$SCRIPT_DIR/macos_entitlements.plist.template"

# ---- 默认参数 -------------------------------------------------------------
APP=""
IDENTITY="-"
APP_GROUP=""
MODE="adhoc"
SANDBOX="false"
DRY_RUN=false
SELFTEST=false
RUNTIME=false
KEYCHAIN_GROUPS_RAW=""

MAIN_ENT=""
EXT_ENT=""

# ---- 工具函数 -------------------------------------------------------------
info()  { printf '[macos_self_sign] %s\n' "$*"; }
warn()  { printf '[macos_self_sign][warn] %s\n' "$*" >&2; }
# 退出码 1：参数 / 环境 / 输入错误；退出码 2：签名或校验失败（见顶部退出码注释）
die()  { printf '[macos_self_sign][error] %s\n' "$*" >&2; exit 1; }
die2() { printf '[macos_self_sign][error] %s\n' "$*" >&2; exit 2; }

usage() {
    sed -n '2,40p' "$0"
    exit 0
}

# ---- 参数解析 -------------------------------------------------------------
while [ $# -gt 0 ]; do
    case "$1" in
        --app)                APP="$2"; shift 2 ;;
        --identity)           IDENTITY="$2"; shift 2 ;;
        --app-group)          APP_GROUP="$2"; shift 2 ;;
        --mode)               MODE="$2"; shift 2 ;;
        --sandbox)            SANDBOX="$2"; shift 2 ;;
        --keychain-group)     KEYCHAIN_GROUPS_RAW+="$2"$'\n'; shift 2 ;;
        --options-runtime)    RUNTIME=true; shift ;;
        --dry-run)            DRY_RUN=true; shift ;;
        --selftest)           SELFTEST=true; shift ;;
        --help|-h)            usage ;;
        *) die "未知参数：$1（用 --help 查看用法）" ;;
    esac
done

case "$MODE" in
    adhoc|ldid) ;;
    *) die "--mode 仅支持 adhoc|ldid，当前：$MODE" ;;
esac
case "$SANDBOX" in
    true|false) ;;
    *) die "--sandbox 仅支持 true|false，当前：$SANDBOX" ;;
esac

# ---- entitlements 生成 ----------------------------------------------------
# 读取模板 plist，用 python3(plistlib) 替换占位符并按参数裁剪 key，输出到临时 plist。
# $1 输出路径；$2 is_ext（true/false，扩展侧不写 keychain-access-groups）
make_entitlements() {
    local out="$1"
    local is_ext="$2"

    [ -f "$TEMPLATE" ] || die "entitlements 模板不存在：$TEMPLATE"

    APP_GROUP="$APP_GROUP" SANDBOX="$SANDBOX" IS_EXT="$is_ext" \
    KEYCHAIN_GROUPS="$KEYCHAIN_GROUPS_RAW" \
    TEMPLATE_PATH="$TEMPLATE" OUT_PLIST="$out" \
    /usr/bin/env python3 - <<'PYEOF'
import os, sys, plistlib

template = os.environ["TEMPLATE_PATH"]
out = os.environ["OUT_PLIST"]
app_group = os.environ.get("APP_GROUP", "")
sandbox = os.environ.get("SANDBOX", "false") == "true"
is_ext = os.environ.get("IS_EXT", "false") == "true"
keychain = [x.strip() for x in os.environ.get("KEYCHAIN_GROUPS", "").split("\n")
            if x.strip() and x.strip() != "()"]

with open(template, "rb") as f:
    pl = plistlib.load(f)

if is_ext:
    pl["com.apple.developer.authentication-services.autofill-credential-provider"] = True
else:
    # 受限 entitlement 需开发者证书描述文件；主程序在 ad-hoc 自签下携带会被内核直接杀死
    pl.pop("com.apple.developer.authentication-services.autofill-credential-provider", None)

if app_group and sandbox:
    pl["com.apple.security.application-groups"] = [app_group]
else:
    # 非沙盒自签下 App Group 共享容器不生效，不写入 application-groups 权限
    pl.pop("com.apple.security.application-groups", None)

if app_group and sandbox:
    pl["com.apple.security.app-sandbox"] = True
else:
    pl.pop("com.apple.security.app-sandbox", None)

if keychain and not is_ext:
    pl["keychain-access-groups"] = keychain
else:
    pl.pop("keychain-access-groups", None)

with open(out, "wb") as f:
    plistlib.dump(pl, f)
PYEOF

    [ -s "$out" ] || die "entitlements 生成失败：$out"
    info "entitlements 已生成：${out}（$([ "$is_ext" = true ] && echo 扩展 || echo 主程序)）"
}

# 在 .app 的 Info.plist 中取可执行文件名；失败时回退 Runner
app_executable_name() {
    local info="$1/Contents/Info.plist"
    if [ -f "$info" ]; then
        /usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$info" 2>/dev/null || echo "Runner"
    else
        echo "Runner"
    fi
}

# 判断文件是否为 Mach-O（可执行 / dylib / 框架二进制）
is_macho() {
    [ -f "$1" ] || return 1
    file "$1" 2>/dev/null | grep -q 'Mach-O'
}

# 定位 .framework 内部主可执行 Mach-O；成功打印路径并返回 0，失败返回 1。
# 优先读 Info.plist 的 CFBundleExecutable，再按标准版本化框架布局探测。
framework_macho() {
    local fw="$1"
    local base exec="" plist cand

    base="$(basename "$fw" .framework)"
    for plist in \
        "$fw/Versions/Current/Resources/Info.plist" \
        "$fw/Versions/A/Resources/Info.plist" \
        "$fw/Resources/Info.plist" \
        "$fw/Contents/Info.plist"; do
        if [ -f "$plist" ]; then
            exec="$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$plist" 2>/dev/null)"
            [ -n "$exec" ] && break
        fi
    done
    [ -z "$exec" ] && exec="$base"

    for cand in \
        "$fw/Versions/Current/$exec" \
        "$fw/Versions/A/$exec" \
        "$fw/Contents/MacOS/$exec" \
        "$fw/$exec"; do
        if is_macho "$cand"; then
            echo "$cand"; return 0
        fi
    done

    # 兜底：Versions/ 下第一个 Mach-O
    cand="$(find "$fw/Versions" -type f -maxdepth 4 -print0 2>/dev/null \
        | while IFS= read -r -d '' f; do is_macho "$f" && { echo "$f"; break; }; done)"
    if [ -n "$cand" ]; then
        echo "$cand"; return 0
    fi
    return 1
}

RUNTIME_OPT=""
[ "$RUNTIME" = true ] && RUNTIME_OPT="--options runtime"

# 1) Frameworks：dylib 与 .framework 不带 entitlements（库自身通常声明自己的能力）
sign_frameworks() {
    local app_dir="$1"
    local fw_dir="$app_dir/Contents/Frameworks"
    [ -d "$fw_dir" ] || return 0

    local dylib rel
    while IFS= read -r dylib; do
        [ -n "$dylib" ] || continue
        rel="${dylib#$app_dir/}"
        info "签名 dylib：$rel"
        if [ "$DRY_RUN" = true ]; then
            printf '[dry-run] codesign --force --sign %s %s\n' "$IDENTITY" "$dylib"
            continue
        fi
        if ! codesign --force --sign "$IDENTITY" "$dylib"; then
            die2 "dylib 签名失败：$rel"
        fi
    done < <(find "$fw_dir" -type f -name "*.dylib")

    local fw fw_macho
    while IFS= read -r fw; do
        [ -n "$fw" ] || continue
        rel="${fw#$app_dir/}"
        info "签名 framework：$rel"
        if [ "$DRY_RUN" = true ]; then
            printf '[dry-run] codesign --force --sign %s %s\n' "$IDENTITY" "$fw"
            continue
        fi
        # 先按标准 bundle 目录签名；健康 framework 这一步即可 seal 整个 bundle。
        if codesign --force --sign "$IDENTITY" "$fw"; then
            continue
        fi
        # 目录签名失败（bundle 格式 / 资源缺失等）：回退签内部 Mach-O，签完校验该二进制。
        warn "framework bundle 目录签名失败，回退内部 Mach-O：$rel"
        fw_macho="$(framework_macho "$fw")" || die2 "framework 内部二进制缺失：$rel"
        if ! codesign --force --sign "$IDENTITY" "$fw_macho"; then
            die2 "framework 内部二进制签名失败：${fw_macho#$app_dir/}"
        fi
        codesign --verify --verbose=2 "$fw_macho" \
            || die2 "framework 内部二进制校验失败：${fw_macho#$app_dir/}"
    done < <(find "$fw_dir" -type d -name "*.framework")
}

# 2) PlugIns/*.appex：使用扩展专用 entitlements（app-sandbox 按 --sandbox；无主程序 keychain 组）
sign_plugins() {
    local app_dir="$1"
    local plugins_dir="$app_dir/Contents/PlugIns"
    [ -d "$plugins_dir" ] || return 0

    local appex rel
    while IFS= read -r appex; do
        [ -n "$appex" ] || continue
        rel="${appex#$app_dir/}"
        info "签名扩展：$rel"
        if [ "$DRY_RUN" = true ]; then
            printf '[dry-run] codesign --force --sign %s --entitlements %s %s %s\n' \
                "$IDENTITY" "$EXT_ENT" "$RUNTIME_OPT" "$appex"
            continue
        fi
        if ! codesign --force --sign "$IDENTITY" \
            --entitlements "$EXT_ENT" $RUNTIME_OPT "$appex"; then
            die2 "扩展签名失败：$rel"
        fi
    done < <(find "$plugins_dir" -maxdepth 2 -type d -name "*.appex")
}

# 3) 最后签主 .app：使用主 entitlements
sign_main_app() {
    local app_dir="$1"
    info "签名主程序：$app_dir"
    if [ "$DRY_RUN" = true ]; then
        printf '[dry-run] codesign --force --sign %s --entitlements %s %s %s\n' \
            "$IDENTITY" "$MAIN_ENT" "$RUNTIME_OPT" "$app_dir"
        return 0
    fi
    if ! codesign --force --sign "$IDENTITY" \
        --entitlements "$MAIN_ENT" $RUNTIME_OPT "$app_dir"; then
        die2 "主程序签名失败：${app_dir##*/}"
    fi
}

# ---- ldid 模式 -------------------------------------------------------------
# ldid 直签 Mach-O：dylib / framework 无 entitlements；appex / 主程序分别带对应 entitlements。
sign_with_ldid() {
    if ! command -v ldid >/dev/null 2>&1; then
        die "未找到 ldid。安装：brew install ldid（源码：https://github.com/ProcursusTeam/ldid）。"
    fi

    local fw_dir="$APP/Contents/Frameworks"
    if [ -d "$fw_dir" ]; then
        local dylib
        while IFS= read -r dylib; do
            [ -n "$dylib" ] || continue
            info "ldid 签 dylib：${dylib#$APP/}"
            [ "$DRY_RUN" = true ] && { printf '[dry-run] ldid -S %s\n' "$dylib"; continue; }
            ldid -S "$dylib" || die2 "ldid 签名 dylib 失败：${dylib#$APP/}"
        done < <(find "$fw_dir" -type f -name "*.dylib")

        local fw fw_macho
        while IFS= read -r fw; do
            [ -n "$fw" ] || continue
            fw_macho="$(framework_macho "$fw")" \
                || die2 "framework 内部二进制缺失：${fw#$APP/}"
            info "ldid 签 framework：${fw_macho#$APP/}"
            [ "$DRY_RUN" = true ] && { printf '[dry-run] ldid -S %s\n' "$fw_macho"; continue; }
            ldid -S "$fw_macho" || die2 "ldid 签名 framework 失败：${fw_macho#$APP/}"
        done < <(find "$fw_dir" -type d -name "*.framework")
    fi

    local plugins_dir="$APP/Contents/PlugIns"
    if [ -d "$plugins_dir" ]; then
        local appex bin
        while IFS= read -r appex; do
            [ -n "$appex" ] || continue
            bin="$appex/Contents/MacOS/$(app_executable_name "$appex")"
            [ -f "$bin" ] || die "扩展二进制缺失：$bin"
            info "ldid 签扩展：${bin#$APP/}"
            [ "$DRY_RUN" = true ] && { printf '[dry-run] ldid -S%s %s\n' "$EXT_ENT" "$bin"; continue; }
            ldid -S"$EXT_ENT" "$bin" || die2 "ldid 签名扩展失败：${bin#$APP/}"
        done < <(find "$plugins_dir" -maxdepth 2 -type d -name "*.appex")
    fi

    local main_bin="$APP/Contents/MacOS/$(app_executable_name "$APP")"
    [ -f "$main_bin" ] || die "主程序二进制缺失：$main_bin"
    info "ldid 签主程序：${main_bin#$APP/}"
    if [ "$DRY_RUN" = true ]; then
        printf '[dry-run] ldid -S%s %s\n' "$MAIN_ENT" "$main_bin"
    else
        ldid -S"$MAIN_ENT" "$main_bin" || die2 "ldid 签名主程序失败：${main_bin#$APP/}"
    fi
}

# ---- 校验（adhoc / codesign 模式） ----------------------------------------
verify_signature() {
    info "== codesign --verify --deep --strict --verbose=2 =="
    if codesign --verify --deep --strict --verbose=2 "$APP"; then
        info "codesign 校验通过：$APP"
    else
        die2 "codesign 校验失败：$APP"
    fi

    info "== codesign -d --entitlements :- $APP =="
    codesign -d --entitlements :- "$APP" 2>&1 || warn "无法打印主程序 entitlements"
}

# ---- 主流程 ----------------------------------------------------------------
run_signing() {
    [ -n "$APP" ] || die "缺少 --app <path/to/Runner.app>"
    [ -d "$APP" ] || die "App 包不存在：$APP"

    MAIN_ENT="$(mktemp -u -t main_entitlements).plist"
    EXT_ENT="$(mktemp -u -t ext_entitlements).plist"
    make_entitlements "$MAIN_ENT" false
    make_entitlements "$EXT_ENT" true

    if [ -z "$APP_GROUP" ]; then
        warn "未传 --app-group：未生成 application-groups entitlement，扩展共享容器（App Group）不可用。"
    fi
    if [ "$SANDBOX" = "false" ]; then
        warn "app-sandbox 关闭：非沙盒自签宿主上 App Group 文件共享 / 跨进程 Keychain 共享均不生效（见 README）。"
    fi
    if [ "$RUNTIME" = true ]; then
        warn "Hardened Runtime（--options runtime）开启后，library-validation 会拒绝加载未签名 / 签名不匹配的第三方库；"
        warn "若包内存在未签插件或 dylib，请关闭 --options-runtime 或为其补齐签名。"
    fi

    # 自签打包时自动注入浏览器扩展与 Native Host（供主 App 内「一键安装浏览器插件」使用）。
    # selftest 或显式 SKIP_BUNDLE_BROWSER_RESOURCES=1 时跳过。
    if [ "${SELFTEST:-false}" != "true" ] && [ "${SKIP_BUNDLE_BROWSER_RESOURCES:-0}" != "1" ]; then
        local repo_root
        repo_root="$(cd "$SCRIPT_DIR/../.." && pwd)"
        local bundle_res_script="$repo_root/scripts/browser_host/bundle_macos_resources.sh"
        if [ -f "$bundle_res_script" ] && [ -f "$repo_root/browser-extension/manifest.json" ]; then
            info "注入内置浏览器扩展与 Native Host 资源..."
            if [ "$DRY_RUN" = false ]; then
                bash "$bundle_res_script" --app "$APP" || warn "注入浏览器扩展资源失败（不阻塞 App 本体签名）。"
            else
                printf '[dry-run] bash %s --app %s\n' "$bundle_res_script" "$APP"
            fi
            # Resources 下的 Mach-O Native Host 需先单独签名，避免 --deep --strict 校验失败。
            local bundled_host="$APP/Contents/Resources/native-host/pinevault-native-host"
            if [ -f "$bundled_host" ] && [ "$DRY_RUN" = false ]; then
                if [ "$MODE" = "adhoc" ]; then
                    codesign --force --sign "$IDENTITY" "$bundled_host" || warn "内嵌 Native Host 签名失败"
                else
                    ldid -S "$bundled_host" 2>/dev/null || warn "ldid 签内嵌 Native Host 失败"
                fi
            fi
        fi
    fi

    # 编译并内嵌后台全局热键助手（支持 App 完全退出后按快捷键唤起）
    local repo_root_dir
    repo_root_dir="$(cd "$SCRIPT_DIR/../.." && pwd)"
    local helper_src="$repo_root_dir/macos/AutoTypeHelper/main.swift"
    if [ "$DRY_RUN" = false ] && [ -f "$helper_src" ]; then
        local helper_dir="$APP/Contents/Helpers"
        mkdir -p "$helper_dir"
        info "编译内嵌 AutoType 热键助手..."
        swiftc -O -target arm64-apple-macos14.0 "$helper_src" -o "$helper_dir/PineVaultAutoTypeHelper" \
            || die2 "编译 PineVaultAutoTypeHelper 失败"
    fi
    if [ "$DRY_RUN" = false ] && [ -f "$APP/Contents/Helpers/PineVaultAutoTypeHelper" ]; then
        if [ "$MODE" = "adhoc" ]; then
            codesign --force --sign "$IDENTITY" "$APP/Contents/Helpers/PineVaultAutoTypeHelper" \
                || die2 "签名 PineVaultAutoTypeHelper 失败"
        else
            ldid -S "$APP/Contents/Helpers/PineVaultAutoTypeHelper" 2>/dev/null || warn "ldid 签助手失败"
        fi
    fi

    if [ "$MODE" = "adhoc" ]; then
        sign_frameworks "$APP"
        sign_plugins "$APP"
        sign_main_app "$APP"
        if [ "$DRY_RUN" = false ]; then
            verify_signature
        else
            info "[dry-run] 跳过实际校验。"
        fi
    else
        sign_with_ldid
        warn "ldid 模式不执行 codesign --verify；请在支持 codesign 的环境另行校验。"
    fi

    rm -f "$MAIN_ENT" "$EXT_ENT"
}

# ---- selftest：临时目录构造最小假 .app，真实 ad-hoc 签名 + 验证 + dry-run ----
selftest() {
    local tmp
    tmp="$(mktemp -d -t pinevault_selfsign)"
    SELFTEST_TMP="$tmp"
    trap 'rm -rf "$SELFTEST_TMP"' EXIT
    info "selftest 临时目录：${tmp}"

    local app="$tmp/Runner.app"
    mkdir -p "$app/Contents/MacOS" \
        "$app/Contents/PlugIns/FakeExtension.appex/Contents/MacOS" \
        "$app/Contents/Frameworks"

    # 主程序：编译一个最小 Mach-O
    clang -o "$app/Contents/MacOS/Runner" -x c - <<'EOF'
int main(void) { return 0; }
EOF
    cat > "$app/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>Runner</string>
    <key>CFBundleIdentifier</key><string>com.example.pinevault</string>
    <key>CFBundlePackageType</key><string>APPL</string>
</dict>
</plist>
EOF

    # 假扩展
    local ext="$app/Contents/PlugIns/FakeExtension.appex"
    clang -o "$ext/Contents/MacOS/FakeExtension" -x c - <<'EOF'
int main(void) { return 0; }
EOF
    cat > "$ext/Contents/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>FakeExtension</string>
    <key>CFBundleIdentifier</key><string>com.example.pinevault.fakeext</string>
    <key>CFBundlePackageType</key><string>XPC!</string>
</dict>
</plist>
EOF

    # 假 dylib
    clang -dynamiclib -o "$app/Contents/Frameworks/libfake.dylib" -x c - <<'EOF'
void fake_symbol(void) {}
EOF

    # 假标准 framework（带 Resources/Info.plist，覆盖 framework 签名路径）
    local fw="$app/Contents/Frameworks/FakeFW.framework"
    mkdir -p "$fw/Versions/A/Resources"
    clang -dynamiclib -o "$fw/Versions/A/FakeFW" -x c - <<'EOF'
void fw_symbol(void) {}
EOF
    ln -s A "$fw/Versions/Current"
    ln -s Versions/Current/FakeFW "$fw/FakeFW"
    cat > "$fw/Versions/A/Resources/Info.plist" <<'EOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>FakeFW</string>
    <key>CFBundleIdentifier</key><string>com.example.fakefw</string>
    <key>CFBundlePackageType</key><string>FMWK</string>
    <key>CFBundleShortVersionString</key><string>1.0</string>
    <key>CFBundleVersion</key><string>1</string>
</dict>
</plist>
EOF

    # 1) 真实 ad-hoc codesign 签名 + 校验
    info "----- selftest：真实 ad-hoc 签名 -----"
    APP="$app" MODE="adhoc" IDENTITY="-" APP_GROUP="group.example.pinevault" \
        SANDBOX="false" RUNTIME=false DRY_RUN=false KEYCHAIN_GROUPS_RAW="" run_signing

    # 2) dry-run 测试（对同一假包，只打印命令不改动）
    info "----- selftest：--dry-run -----"
    APP="$app" MODE="adhoc" IDENTITY="-" APP_GROUP="group.example.pinevault" \
        SANDBOX="false" RUNTIME=false DRY_RUN=true KEYCHAIN_GROUPS_RAW="" run_signing

    info "----- selftest 完成，临时目录将被清理：${tmp} -----"
}

if [ "$SELFTEST" = true ]; then
    selftest
else
    run_signing
fi
