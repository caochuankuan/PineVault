#!/usr/bin/env python3
"""
PineVault 松匣 —— Native Messaging Host 安装 / 卸载脚本。

注册固定名 `app.pinevault.bridge` 的 stdio Native Host，覆盖：
  * Chromium 家族：Google Chrome、Microsoft Edge、Chromium、Brave；
  * Firefox（使用 `allowed_extensions` 字段，对齐 gecko id）。

仅使用 Python 3.9+ 标准库；Windows 注册表分支使用标准库 `winreg`。

典型用法（macOS，真实安装）：
    python3 install_native_host.py \
        --extension-id aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa

临时根目录测试（不污染真实浏览器目录）：
    python3 install_native_host.py --user-base /tmp/pv-host-test \
        --binary /usr/bin/true --extension-id aaaa...(32)

卸载：
    python3 install_native_host.py --uninstall
    python3 install_native_host.py --uninstall --user-base /tmp/pv-host-test
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import json
import os
import re
import shutil
import stat
import sys
from pathlib import Path
from typing import Dict, List, Optional

# ---------------------------------------------------------------------------
# 常量
# ---------------------------------------------------------------------------

HOST_NAME = "app.pinevault.bridge"
DESCRIPTION = "PineVault 松匣本地密码库浏览器桥接 Host（stdio Native Messaging）。"

# Chromium 扩展 ID：32 个字符，字母 a-p 或数字 0-9。
CHROMIUM_ID_RE = re.compile(r"^[a-p0-9]{32}$")
# `--dev-default` 使用的开发占位 ID（32 个 a）。
DEV_DEFAULT_ID = "a" * 32

DEFAULT_FIREFOX_ID = "pinevault@extension.local"

REPO_ROOT = Path(__file__).resolve().parents[2]
DEFAULT_EXT_MANIFEST_DIR = REPO_ROOT / "browser-extension"

# 浏览器注册表。
#   family:      chromium / firefox，决定 manifest 白名单字段。
#   macos_dir:   相对安装根目录（macOS）的 NativeMessagingHosts 目录。
#   linux_dir:   相对 XDG 配置根目录的 NativeMessagingHosts 目录。
#   win_reg:     HKCU 下注册表路径（仅 Windows）。
BROWSERS: Dict[str, Dict[str, str]] = {
    "chrome": {
        "family": "chromium",
        "macos_dir": "Google/Chrome/NativeMessagingHosts",
        "linux_dir": "google-chrome/NativeMessagingHosts",
        "win_reg": r"Software\Google\Chrome\NativeMessagingHosts",
    },
    "chrome_beta": {
        "family": "chromium",
        "macos_dir": "Google/Chrome Beta/NativeMessagingHosts",
        "linux_dir": "google-chrome-beta/NativeMessagingHosts",
        "win_reg": r"Software\Google\Chrome Beta\NativeMessagingHosts",
    },
    "chrome_canary": {
        "family": "chromium",
        "macos_dir": "Google/Chrome Canary/NativeMessagingHosts",
        "linux_dir": "google-chrome-canary/NativeMessagingHosts",
        "win_reg": r"Software\Google\Chrome Canary\NativeMessagingHosts",
    },
    "edge": {
        "family": "chromium",
        "macos_dir": "Microsoft Edge/NativeMessagingHosts",
        "linux_dir": "microsoft-edge/NativeMessagingHosts",
        "win_reg": r"Software\Microsoft\Edge\NativeMessagingHosts",
    },
    "chromium": {
        "family": "chromium",
        "macos_dir": "Chromium/NativeMessagingHosts",
        "linux_dir": "chromium/NativeMessagingHosts",
        "win_reg": r"Software\Chromium\NativeMessagingHosts",
    },
    "brave": {
        "family": "chromium",
        "macos_dir": "BraveSoftware/Brave-Browser/NativeMessagingHosts",
        "linux_dir": "BraveSoftware/Brave-Browser/NativeMessagingHosts",
        "win_reg": r"Software\BraveSoftware\Brave-Browser\NativeMessagingHosts",
    },
    "firefox": {
        "family": "firefox",
        "macos_dir": "Mozilla/NativeMessagingHosts",
        "linux_dir": "../.mozilla/native-messaging-hosts",
        "win_reg": r"Software\Mozilla\NativeMessagingHosts",
    },
}

# 默认安装的浏览器（Chrome Beta / Canary 可选，默认不写）。
DEFAULT_BROWSERS = ["chrome", "edge", "chromium", "brave", "firefox"]


# ---------------------------------------------------------------------------
# 小工具
# ---------------------------------------------------------------------------


def log(msg: str) -> None:
    print(msg)


def read_json(path: Path) -> Optional[dict]:
    if not path.exists():
        return None
    with path.open("r", encoding="utf-8") as fh:
        return json.load(fh)


def derive_chromium_id_from_public_key(public_key_b64: str) -> str:
    """从 manifest `key`（base64 DER SubjectPublicKeyInfo）推导扩展 ID。

    Chrome 规则：取公钥 DER 字节 SHA-256，前 16 字节按 nibble 映射到
    字母表 `0123456789abcdef`（与 Chrome 商店 / 加载解包扩展的算法一致）。
    """
    spki = base64.b64decode(public_key_b64)
    digest = hashlib.sha256(spki).digest()
    alphabet = "0123456789abcdef"
    chars: List[str] = []
    for byte in digest[:16]:
        chars.append(alphabet[byte >> 4])
        chars.append(alphabet[byte & 0x0F])
    return "".join(chars)


def die(msg: str) -> None:
    sys.stderr.write("错误：" + msg + "\n")
    sys.exit(1)


# ---------------------------------------------------------------------------
# 参数解析
# ---------------------------------------------------------------------------


def parse_args(argv: Optional[List[str]] = None) -> argparse.Namespace:
    parser = argparse.ArgumentParser(
        description="注册 / 卸载 PineVault Native Messaging Host（app.pinevault.bridge）。"
    )
    parser.add_argument("--uninstall", action="store_true", help="卸载：仅删除本 Host 对应的文件与注册表值。")
    parser.add_argument("--platform", choices=["macos", "windows", "linux", "auto"], default="auto")
    parser.add_argument(
        "--user-base",
        help="安装根目录重定向（测试用，避免污染真实浏览器目录）。"
        "macOS 默认为 ~/Library/Application Support；Windows 默认为 %%LOCALAPPDATA%%；Linux 默认为 ~/.local/share。",
    )
    parser.add_argument("--dry-run", action="store_true", help="只打印将要执行的动作，不写任何文件 / 注册表。")
    parser.add_argument("--binary", help="真实二进制路径；默认取 native/browser_host/target/release/pinevault-native-host[.exe]。")
    parser.add_argument(
        "--extension-id",
        action="append",
        default=[],
        metavar="ID",
        help="Chromium 扩展 ID（32 字符 a-p/0-9），可重复传入多个。",
    )
    parser.add_argument(
        "--dev-default",
        action="store_true",
        help="未提供扩展 ID 时，使用 32 个 a 的开发占位 ID（仅开发调试用）。",
    )
    parser.add_argument(
        "--browser",
        action="append",
        choices=list(BROWSERS.keys()),
        help="只写入指定浏览器，可重复；默认：chrome edge chromium brave firefox。",
    )
    parser.add_argument(
        "--extension-manifest-dir",
        default=str(DEFAULT_EXT_MANIFEST_DIR),
        help="浏览器扩展 manifest 所在目录（默认 repo 内 browser-extension/）。",
    )
    # 保留参数：当前安装不写 LaunchAgent；预留以便后续接入自启动。
    parser.add_argument("--no-launchd", action="store_true", help="（预留）不安装 launchd 自启动项。")
    return parser.parse_args(argv)


# ---------------------------------------------------------------------------
# 路径解析
# ---------------------------------------------------------------------------


def detect_platform(override: str) -> str:
    if override != "auto":
        return override
    if sys.platform == "darwin":
        return "macos"
    if sys.platform.startswith("win"):
        return "windows"
    return "linux"


def default_root(platform: str) -> Path:
    if platform == "macos":
        return Path.home() / "Library/Application Support"
    if platform == "windows":
        return Path(os.environ.get("LOCALAPPDATA", str(Path.home() / "AppData/Local")))
    return Path.home() / ".local/share"


def resolve_paths(platform: str, user_base: Optional[str]) -> Dict[str, Path]:
    root = Path(user_base).expanduser().resolve() if user_base else default_root(platform)
    if platform == "windows":
        data_dir = root / "PineVault"
        bin_dir = data_dir / "bin"
        manifest_dir = data_dir / "NativeMessagingHosts"
    elif platform == "macos":
        data_dir = root / "PineVault"
        bin_dir = data_dir / "bin"
        manifest_dir = root  # 浏览器 manifest 目录挂在 root 下
    else:
        data_dir = Path.home() / ".local/share/PineVault"
        bin_dir = data_dir / "bin"
        manifest_dir = root  # Linux 浏览器 manifest 目录挂在 XDG 配置根下
    return {
        "root": root,
        "data_dir": data_dir,
        "bin_dir": bin_dir,
        "manifest_root": manifest_dir,
    }


def browser_manifest_path(platform: str, browser: str, paths: Dict[str, Path]) -> Path:
    spec = BROWSERS[browser]
    if platform == "windows":
        # Windows：manifest 集中放在 %LOCALAPPDATA%\PineVault\NativeMessagingHosts\，
        # 注册表 Default 值指向该文件。
        return paths["manifest_root"] / "NativeMessagingHosts" / f"{HOST_NAME}.json"
    rel = spec["macos_dir"] if platform == "macos" else spec["linux_dir"]
    return paths["manifest_root"] / rel / f"{HOST_NAME}.json"


def default_binary(platform: str) -> Path:
    exe = ".exe" if platform == "windows" else ""
    return REPO_ROOT / "native/browser_host/target/release" / f"pinevault-native-host{exe}"


# ---------------------------------------------------------------------------
# 扩展 ID / Firefox id 解析
# ---------------------------------------------------------------------------


def resolve_chromium_ids(args: argparse.Namespace) -> List[str]:
    ids: List[str] = list(args.extension_id or [])
    for candidate in ids:
        if not CHROMIUM_ID_RE.match(candidate):
            die(f"扩展 ID `{candidate}` 非法：必须为 32 个字符（a-p 或 0-9）。")

    if not ids:
        manifest_dir = Path(args.extension_manifest_dir)
        m = read_json(manifest_dir / "manifest.json")
        if m:
            top_id = m.get("id")
            if isinstance(top_id, str) and CHROMIUM_ID_RE.match(top_id):
                ids = [top_id]
            elif m.get("key"):
                try:
                    derived = derive_chromium_id_from_public_key(m["key"])
                    ids = [derived]
                except Exception:
                    ids = []

    if not ids and args.dev_default:
        ids = [DEV_DEFAULT_ID]

    if not ids:
        die(
            "未能从 browser-extension/manifest.json 解析出合法的 32 字符扩展 ID。\n"
            "请通过 --extension-id <ID> 显式指定（可重复传多个）；开发调试可加 --dev-default。"
        )

    # 去重保序。
    seen = set()
    unique: List[str] = []
    for i in ids:
        if i not in seen:
            seen.add(i)
            unique.append(i)
    return unique


def resolve_firefox_id(args: argparse.Namespace) -> str:
    manifest_dir = Path(args.extension_manifest_dir)
    m = read_json(manifest_dir / "manifest.firefox.json")
    if m:
        gecko = (m.get("browser_specific_settings") or {}).get("gecko") or {}
        gecko_id = gecko.get("id")
        if isinstance(gecko_id, str) and gecko_id:
            return gecko_id
    return DEFAULT_FIREFOX_ID


# ---------------------------------------------------------------------------
# Manifest 生成
# ---------------------------------------------------------------------------


def build_manifest(family: str, host_path: str, chromium_ids: List[str], firefox_id: str) -> dict:
    base = {
        "name": HOST_NAME,
        "description": DESCRIPTION,
        "type": "stdio",
        "path": host_path,
    }
    if family == "firefox":
        base["allowed_extensions"] = [firefox_id]
    else:
        base["allowed_origins"] = [f"chrome-extension://{cid}/" for cid in chromium_ids]
    return base


# ---------------------------------------------------------------------------
# Wrapper 生成
# ---------------------------------------------------------------------------


def shell_wrapper_text(real_name: str, data_dir: Path) -> str:
    return f"""#!/bin/sh
# AUTO-GENERATED by PineVault install_native_host.py. 请勿手工编辑。
set -eu
_HERE="$(cd "$(dirname "$0")" && pwd)"
_REAL="$_HERE/{real_name}"
_DATA="$(cd "$_HERE/.." && pwd)"
# token 文件路径（与二进制默认解析位置一致：<data>/bridge_token）。
# 端点不在这里覆盖，使用二进制内置 default_endpoint()：
#   unix  $XDG_RUNTIME_DIR/pinevault_bridge.sock（回退 /tmp/pinevault_bridge.sock）；
#   win   pipe://\\\\.\\pipe\\pinevault_bridge。
exec "$_REAL" --token-file="$_DATA/bridge_token" "$@"
"""


def cmd_wrapper_text(real_name: str, data_dir: Path) -> str:
    return f"""@echo off
rem AUTO-GENERATED by PineVault install_native_host.py. 请勿手工编辑。
setlocal
set "_HERE=%~dp0"
set "_REAL=%_HERE%{real_name}"
rem token 文件路径（与二进制默认解析位置一致：<data>\\bridge_token）。
rem 端点使用二进制内置默认：pipe://\\\\.\\pipe\\pinevault_bridge。
set "PINEVAULT_BRIDGE_TOKEN_FILE={data_dir}\\bridge_token"
"%_REAL%" %*
"""


def install_wrapper(platform: str, paths: Dict[str, Path], binary: Path, dry_run: bool) -> Path:
    """复制真实二进制并生成 wrapper，返回 wrapper 路径。"""
    bin_dir = paths["bin_dir"]
    real_name = "pinevault-native-host.real.exe" if platform == "windows" else "pinevault-native-host.real"
    wrapper_name = "pinevault-native-host.cmd" if platform == "windows" else "pinevault-native-host"
    real_path = bin_dir / real_name
    wrapper_path = bin_dir / wrapper_name

    if platform == "windows":
        wrapper_text = cmd_wrapper_text(real_name, paths["data_dir"])
    else:
        wrapper_text = shell_wrapper_text(real_name, paths["data_dir"])

    if not dry_run:
        bin_dir.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(binary, real_path)
        os.chmod(real_path, 0o755)
        wrapper_path.write_text(wrapper_text, encoding="utf-8")
        os.chmod(wrapper_path, 0o755)
    log(f"  wrapper: {wrapper_path}")
    log(f"  binary : {real_path} <- {binary}")
    return wrapper_path


# ---------------------------------------------------------------------------
# 注册表（仅 Windows）
# ---------------------------------------------------------------------------


def win_set_registry(browser: str, manifest_path: Path, dry_run: bool) -> None:
    import winreg

    spec = BROWSERS[browser]
    reg_subkey = spec["win_reg"] + "\\" + HOST_NAME
    log(f"  registry: HKCU\\{reg_subkey} = {manifest_path}")
    if dry_run:
        return
    key = winreg.CreateKey(winreg.HKEY_CURRENT_USER, reg_subkey)
    try:
        winreg.SetValueEx(key, "", winreg.REG_SZ, str(manifest_path))
    finally:
        winreg.CloseKey(key)


def win_clear_registry(browser: str, dry_run: bool) -> None:
    import winreg

    spec = BROWSERS[browser]
    reg_parent = spec["win_reg"]
    log(f"  registry: remove HKCU\\{reg_parent}\\{HOST_NAME}")
    if dry_run:
        return
    try:
        parent = winreg.OpenKey(winreg.HKEY_CURRENT_USER, reg_parent, 0, winreg.KEY_SET_VALUE)
        try:
            winreg.DeleteKey(parent, HOST_NAME)
        finally:
            winreg.CloseKey(parent)
    except FileNotFoundError:
        pass


# ---------------------------------------------------------------------------
# 安装 / 卸载主流程
# ---------------------------------------------------------------------------


def cmd_install(args: argparse.Namespace) -> None:
    platform = detect_platform(args.platform)
    paths = resolve_paths(platform, args.user_base)

    browsers = args.browser or DEFAULT_BROWSERS
    unknown = [b for b in browsers if b not in BROWSERS]
    if unknown:
        die(f"未知浏览器: {unknown}")

    chromium_ids = resolve_chromium_ids(args)
    firefox_id = resolve_firefox_id(args)

    binary = Path(args.binary) if args.binary else default_binary(platform)
    if not binary.exists():
        if args.binary:
            die(f"--binary 指定的二进制不存在：{binary}")
        if not args.dry_run:
            log(f"警告：默认二进制尚未编译（{binary}），可先用 --binary 指定。")

    log(f"== 安装 Native Host `{HOST_NAME}`（platform={platform}，dry_run={args.dry_run}）")
    log(f"   数据目录：{paths['data_dir']}")

    wrapper_path = install_wrapper(platform, paths, binary, args.dry_run)
    host_path = str(wrapper_path)

    for browser in browsers:
        spec = BROWSERS[browser]
        manifest = build_manifest(spec["family"], host_path, chromium_ids, firefox_id)
        manifest_path = browser_manifest_path(platform, browser, paths)
        log(f"   [{browser}] {manifest_path}")
        if not args.dry_run:
            manifest_path.parent.mkdir(parents=True, exist_ok=True)
            manifest_path.write_text(
                json.dumps(manifest, ensure_ascii=False, indent=2) + "\n",
                encoding="utf-8",
            )
            os.chmod(manifest_path, 0o644)
        if platform == "windows":
            win_set_registry(browser, manifest_path, args.dry_run)

    log("完成。")


def cmd_uninstall(args: argparse.Namespace) -> None:
    platform = detect_platform(args.platform)
    paths = resolve_paths(platform, args.user_base)
    browsers = args.browser or list(BROWSERS.keys())

    log(f"== 卸载 Native Host `{HOST_NAME}`（platform={platform}，dry_run={args.dry_run}）")

    for browser in browsers:
        manifest_path = browser_manifest_path(platform, browser, paths)
        if manifest_path.exists():
            log(f"  删除 manifest: {manifest_path}")
            if not args.dry_run:
                manifest_path.unlink()
        else:
            log(f"  不存在: {manifest_path}")
        if platform == "windows":
            win_clear_registry(browser, args.dry_run)

    # 删除 wrapper 与真实二进制；bin 目录清空后一并移除。
    bin_dir = paths["bin_dir"]
    for name in ("pinevault-native-host.cmd", "pinevault-native-host",
                 "pinevault-native-host.real.exe", "pinevault-native-host.real"):
        f = bin_dir / name
        if f.exists():
            log(f"  删除文件: {f}")
            if not args.dry_run:
                f.unlink()
    if not args.dry_run and bin_dir.exists() and not any(bin_dir.iterdir()):
        bin_dir.rmdir()
        log(f"  移除空目录: {bin_dir}")

    log("完成。")


def main(argv: Optional[List[str]] = None) -> None:
    args = parse_args(argv)
    if args.uninstall:
        cmd_uninstall(args)
    else:
        cmd_install(args)


if __name__ == "__main__":
    main()
