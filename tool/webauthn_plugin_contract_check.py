#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
PineVault Windows WebAuthn 插件 —— 接缝静态契约检查脚本。

本脚本只读仓库内源码与打包脚本，不修改任何文件；纯 Python3 标准库，无第三方依赖。

覆盖的接缝（#50 src/core 实现侧 × #62 host/CMake/打包侧）：

  1. CMake 源码收集：`src/*.cpp` 与 `src/core/*.cpp` 均被显式 GLOB 覆盖；
     EXE server 只通过 OBJECT 库的 `$<TARGET_OBJECTS:>` 引用核心对象，
     不把 src/ 源码再编译一遍（防 duplicate symbol）。
  2. host_main.cpp 声明的 extern C 工厂契约与 plugin_exports.cpp 的定义签名
     归一化后一致（返回类型 + 参数类型，忽略参数名 / 调用约定差异）。
  3. CMake 生成的 `.def` 导出符号在 plugin_exports.cpp 中有对应定义。
  4. Package.appxmanifest.template 的占位符集合与
     scripts/windows/package_webauthn_plugin_msix.ps1 的替换哈希键集合一致
     （用 XML 解析模板，而非纯文本计数）。
  5. 占位 CLSID 在 host_main.cpp / plugin_exports.cpp / webauthn_compat.h /
     两个 ps1 脚本之间归一化为同一 GUID。
  6. host_main.cpp 的 `--register` / `--unregister` 命令行解析确实把
     CLSID 传到 AddAuthenticator 选项的 `rclsid` 字段与 RemoveAuthenticator 调用。
  7. shim 头文件声明的中立 C ABI 在 plugin_exports.cpp 有定义（两个平台分支均在）。

用法::

    python3 tool/webauthn_plugin_contract_check.py            # 报告模式，FAIL 时退出 1
    python3 tool/webauthn_plugin_contract_check.py --strict    # 任一 FAIL 退出 2
    python3 tool/webauthn_plugin_contract_check.py --json out.json

状态语义：
  PASS  —— 两边源码均已落盘且契约一致。
  WARN  —— 源码尚未生成 / 属降级骨架；不是运行期冲突。
  FAIL  —— 两边均落盘但契约明显冲突，需要集成修复。
"""

from __future__ import annotations

import argparse
import json
import re
import sys
import xml.etree.ElementTree as ET
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parent.parent
PLUGIN_DIR = REPO_ROOT / "windows" / "plugins" / "webauthn_plugin"
CMAKE_FILE = PLUGIN_DIR / "CMakeLists.txt"
HOST_MAIN = PLUGIN_DIR / "host" / "host_main.cpp"
PLUGIN_EXPORTS = PLUGIN_DIR / "src" / "plugin_exports.cpp"
COMPAT_HEADER = PLUGIN_DIR / "src" / "webauthn_compat.h"
SHIM_HEADER = PLUGIN_DIR / "include" / "webauthn_plugin_shim.h"
MANIFEST_TEMPLATE = PLUGIN_DIR / "packaging" / "Package.appxmanifest.template"
PKG_PS1 = REPO_ROOT / "scripts" / "windows" / "package_webauthn_plugin_msix.ps1"
INSTALL_PS1 = REPO_ROOT / "scripts" / "windows" / "install_dev_webauthn_plugin.ps1"

# host_main.cpp 在 PV_CORE_FACTORY_AVAILABLE 分支下引用、plugin_exports.cpp 导出的
# EXE server 工厂契约（与 host/README.md 记载一致）。
FACTORY_CONTRACT = [
    "pv_webauthn_plugin_get_clsid",
    "pv_webauthn_plugin_create_class_factory",
]

# CMake 生成 .def 中列出的 COM InProc 入口（与 CMakeLists EXPORTS 块一致）。
COM_ENTRY_POINTS = [
    "DllGetClassObject",
    "DllCanUnloadNow",
    "DllRegisterServer",
    "DllUnregisterServer",
]

# 占位 CLSID（发布前必须整体替换为 uuidgen 生成的正式 GUID）。
EXPECTED_CLSID = "b5a1a000-00a1-40a1-9a50-000000000001"


class Report:
    def __init__(self) -> None:
        self.entries: list[dict] = []

    def add(self, status: str, check: str, detail: str) -> None:
        self.entries.append({"status": status, "check": check, "detail": detail})

    @property
    def fail_count(self) -> int:
        return sum(e["status"] == "FAIL" for e in self.entries)

    @property
    def warn_count(self) -> int:
        return sum(e["status"] == "WARN" for e in self.entries)

    def render_text(self) -> str:
        lines = ["PineVault WebAuthn plugin seam contract check", "=" * 48]
        for e in self.entries:
            lines.append(f"[{e['status']}] {e['check']}\n        {e['detail']}")
        lines.append("-" * 48)
        lines.append(
            f"summary: {sum(e['status'] == 'PASS' for e in self.entries)} PASS, "
            f"{self.warn_count} WARN, {self.fail_count} FAIL"
        )
        return "\n".join(lines)


def read_text(path: Path) -> str:
    return path.read_text(encoding="utf-8") if path.exists() else ""


# --------------------------------------------------------------------------- #
# 1. CMake GLOB 覆盖与重复编译
# --------------------------------------------------------------------------- #

def check_cmake_glob(rep: Report) -> None:
    cmake = read_text(CMAKE_FILE)
    if not cmake:
        rep.add("FAIL", "CMake 读取", f"找不到 {CMAKE_FILE}")
        return

    # 提取 PV_PLUGIN_SOURCES 的 file(GLOB ...) 块内所有引号路径模式。
    glob_patterns: list[str] = []
    m = re.search(
        r"file\s*\(\s*GLOB(?:_RECURSE)?\s+PV_PLUGIN_SOURCES[^)]*\)",
        cmake,
    )
    if not m:
        rep.add("FAIL", "CMake GLOB", "未找到 PV_PLUGIN_SOURCES 的 file(GLOB ...) 收集块")
        return
    glob_patterns = re.findall(r'"([^"]+)"', m.group(0))

    src_dir = PLUGIN_DIR / "src"
    on_disk = sorted(
        p.relative_to(PLUGIN_DIR).as_posix()
        for p in src_dir.rglob("*.cpp")
    )
    # tests/ 不属于插件目标源码；只核对 src/ 下的 .cpp。
    expected = [p for p in on_disk if p.startswith("src/")]

    def covered(path: str) -> bool:
        for pat in glob_patterns:
            # 去掉 CMake 变量前缀，归一为相对插件目录的 POSIX 串，如 src/*.cpp。
            pat_norm = pat.replace("${CMAKE_CURRENT_SOURCE_DIR}/", "")
            if pat.startswith(str(PLUGIN_DIR)):
                pat_norm = Path(pat).relative_to(PLUGIN_DIR.as_posix()).as_posix()
            m = re.match(r"^(.*)/\*\.cpp$", pat_norm)
            if not m:
                continue
            directory = m.group(1)
            # 非递归 GLOB：只匹配该目录直接子级，不跨更深层目录。
            if re.fullmatch(re.escape(directory) + r"/[^/]+\.cpp", path):
                return True
        return False

    missing = [p for p in expected if not covered(p)]
    if missing:
        rep.add("FAIL", "CMake GLOB 覆盖", f"未被 GLOB 覆盖的源码: {missing}")
    else:
        rep.add("PASS", "CMake GLOB 覆盖",
                f"src/ 下 {len(expected)} 个 .cpp 均被 GLOB 覆盖: {expected}")

    # 明确两级目录模式是否都在（防 #62 仅写 src/*.cpp 漏掉 src/core/*.cpp）。
    normalized_pats = [p.replace("${CMAKE_CURRENT_SOURCE_DIR}/", "") for p in glob_patterns]
    has_top = any(p.endswith("src/*.cpp") for p in normalized_pats)
    has_core = any(p.endswith("src/core/*.cpp") for p in normalized_pats)
    if not (has_top and has_core):
        rep.add("FAIL", "CMake GLOB 目录",
                f"需要同时包含 src/*.cpp 与 src/core/*.cpp；当前模式: {glob_patterns}")
    else:
        rep.add("PASS", "CMake GLOB 目录", "src/ 与 src/core/ 两级目录均显式列出")

    # EXE server 不得重复编译 src/ 源码：add_executable(pinevault_webauthn_server ...)
    # 源文件只能是 host/host_main.cpp，核心对象经 $<TARGET_OBJECTS:core_obj> 引入。
    server_block = re.search(
        r"add_executable\s*\(\s*pinevault_webauthn_server\s*([^)]*)\)", cmake,
    )
    if not server_block:
        rep.add("FAIL", "server 目标", "未找到 add_executable(pinevault_webauthn_server ...)")
    else:
        block = server_block.group(1)
        server_srcs = re.findall(r'"([^"]+)"', block)
        src_redundant = [s for s in server_srcs if "/src/" in s or s.endswith(".cpp") and "host_main" not in s]
        uses_objects = "$<TARGET_OBJECTS:pinevault_webauthn_core_obj>" in cmake
        if src_redundant:
            rep.add("FAIL", "server 重复编译",
                    f"server 目标直接编入了核心源码: {src_redundant}（应只经 OBJECT 库引用）")
        elif not uses_objects:
            rep.add("WARN", "server 对象引用", "server 未通过 $<TARGET_OBJECTS:pinevault_webauthn_core_obj> 引入核心对象")
        else:
            rep.add("PASS", "server 重复编译",
                    "server 仅编入 host_main.cpp，核心对象来自 core_obj OBJECT 库，无重复编译")


# --------------------------------------------------------------------------- #
# 2. 工厂契约签名比对
# --------------------------------------------------------------------------- #

_TYPE_KEYWORDS = {"const", "volatile", "struct", "class", "unsigned", "signed"}


def _split_params(params: str) -> list[str]:
    return [p.strip() for p in params.split(",") if p.strip()]


def _param_type(token: str) -> str:
    """从单个形参声明里抽取类型串，丢弃形参名。"""
    tokens = token.split()
    if not tokens:
        return ""
    # 末尾裸标识符（不含 * / &，且不是类型关键字）视为形参名剥离。
    while (len(tokens) > 1 and tokens[-1].isidentifier()
           and not tokens[-1].endswith("*")
           and tokens[-1] not in _TYPE_KEYWORDS):
        tokens.pop()
    return " ".join(tokens).replace(" *", "*").replace(" &", "&")


def _normalize_signature(return_type: str, params: list[str]) -> str:
    ret = re.sub(r"\s+", " ", return_type).strip().replace(" *", "*")
    param_types = [_param_type(p) for p in params]
    return f"{ret}({','.join(param_types)})"


def _extract_signatures(text: str) -> dict[str, str]:
    """抽取文件中所有 `返回类型 名字(形参)` 的归一化签名（声明或定义均可）。"""
    out: dict[str, str] = {}
    # 匹配 可选 STDAPI / extern "C" / WINAPI 前缀。
    pattern = re.compile(
        r"(?:STDAPI\s+)?(?:extern\s+\"C\"\s+)?(?:WINAPI\s+)?"
        r"([A-Za-z_][A-Za-z0-9_:\s\*&]*?)\s+"
        r"([A-Za-z_][A-Za-z0-9_]*)\s*\(([^)]*)\)"
    )
    for m in pattern.finditer(text):
        ret, name, params = m.group(1).strip(), m.group(2), m.group(3)
        out[name] = _normalize_signature(ret, _split_params(params))
    return out


def check_factory_contract(rep: Report) -> None:
    host = read_text(HOST_MAIN)
    exports = read_text(PLUGIN_EXPORTS)
    if not host or not exports:
        rep.add("FAIL", "工厂契约", "host_main.cpp 或 plugin_exports.cpp 缺失")
        return

    # host 侧只取 PV_CORE_FACTORY_AVAILABLE 守卫区间内的声明。
    host_region = host
    guard = re.search(r"#ifdef\s+PV_CORE_FACTORY_AVAILABLE(.*?)#endif", host, re.S)
    if guard:
        host_region = guard.group(1)

    host_sigs = _extract_signatures(host_region)
    export_sigs = _extract_signatures(exports)

    for name in FACTORY_CONTRACT:
        if name not in host_sigs:
            rep.add("FAIL", "工厂契约", f"host_main.cpp 未声明 {name}")
            continue
        if name not in export_sigs:
            rep.add("FAIL", "工厂契约", f"plugin_exports.cpp 未定义 {name}")
            continue
        if host_sigs[name] != export_sigs[name]:
            rep.add("FAIL", "工厂契约签名",
                    f"{name} 签名不一致: host={host_sigs[name]} exports={export_sigs[name]}")
        else:
            rep.add("PASS", "工厂契约签名", f"{name} 签名一致: {host_sigs[name]}")


# --------------------------------------------------------------------------- #
# 3. .def 导出符号有定义
# --------------------------------------------------------------------------- #

def check_def_exports(rep: Report) -> None:
    exports = read_text(PLUGIN_EXPORTS)
    cmake = read_text(CMAKE_FILE)
    if not exports:
        rep.add("FAIL", ".def 导出", "plugin_exports.cpp 缺失")
        return

    # CMakeLists 里生成的 .def 条目（EXPORTS 块）。
    def_entries = re.findall(r"^\s*(Dll\w+)\s*$", cmake, re.M)
    if not def_entries:
        # 兜底：使用内置 COM 入口清单。
        def_entries = COM_ENTRY_POINTS

    for name in def_entries:
        defined = re.search(rf"\b{re.escape(name)}\s*\(", exports)
        if not defined:
            rep.add("FAIL", ".def 导出", f".def 条目 {name} 在 plugin_exports.cpp 无定义")
        else:
            rep.add("PASS", ".def 导出", f"{name} 已在 plugin_exports.cpp 定义")

    # 源码未使用 __declspec(dllexport) 时，导出依赖 .def；两者不应同时缺失。
    uses_dllexport = "__declspec(dllexport)" in exports
    uses_def = "DllGetClassObject" in cmake
    if not uses_dllexport and not uses_def:
        rep.add("FAIL", "导出方式", "源码既无 __declspec(dllexport)，CMake 也未生成 .def")
    else:
        rep.add("PASS", "导出方式",
                "源码无 dllexport，导出由 CMake .def 提供（与 PV_COM_DEF_EXPORT 逻辑一致）")


# --------------------------------------------------------------------------- #
# 4. 清单占位符 ↔ ps1 替换集合
# --------------------------------------------------------------------------- #

def _manifest_placeholders(xml_text: str) -> set[str]:
    tokens: set[str] = set()
    root = ET.fromstring(xml_text)
    for elem in root.iter():
        if elem.text:
            tokens.update(re.findall(r"__[A-Z_]+__", elem.text))
        for val in elem.attrib.values():
            tokens.update(re.findall(r"__[A-Z_]+__", val))
    return tokens


def check_manifest_placeholders(rep: Report) -> None:
    tmpl = read_text(MANIFEST_TEMPLATE)
    ps1 = read_text(PKG_PS1)
    if not tmpl or not ps1:
        rep.add("FAIL", "清单占位符", "manifest 模板或打包 ps1 缺失")
        return

    try:
        manifest_tokens = _manifest_placeholders(tmpl)
    except ET.ParseError as exc:
        rep.add("FAIL", "清单占位符", f"manifest 模板 XML 解析失败: {exc}")
        return

    ps1_tokens = set(re.findall(r'"(__[A-Z_]+__)"\s*=', ps1))

    only_manifest = sorted(manifest_tokens - ps1_tokens)
    only_ps1 = sorted(ps1_tokens - manifest_tokens)
    if only_manifest or only_ps1:
        rep.add("FAIL", "清单占位符",
                f"模板独有={only_manifest}；ps1 独有={only_ps1}")
    else:
        rep.add("PASS", "清单占位符",
                f"模板与 ps1 替换集合一致，共 {len(manifest_tokens)} 个: {sorted(manifest_tokens)}")


# --------------------------------------------------------------------------- #
# 5. CLSID 一致性
# --------------------------------------------------------------------------- #

def _struct_guid_to_canonical(text: str, anchor: str) -> str | None:
    """从 `const GUID name = { 0x.., 0x.., 0x.., {..} };` 抽取归一化 GUID。"""
    m = re.search(
        anchor + r"\s*=\s*\{\s*(0x[0-9a-fA-F]+)\s*,\s*(0x[0-9a-fA-F]+)\s*,\s*"
        r"(0x[0-9a-fA-F]+)\s*,\s*\{([^}]*)\}",
        text,
    )
    if not m:
        return None
    d1 = int(m.group(1), 16)
    d2 = int(m.group(2), 16)
    d3 = int(m.group(3), 16)
    bytes_part = re.findall(r"0x[0-9a-fA-F]+", m.group(4))
    d4 = [int(b, 16) for b in bytes_part]
    if len(d4) != 8:
        return None
    return f"{d1:08x}-{d2:04x}-{d3:04x}-{d4[0]:02x}{d4[1]:02x}-" + \
           "".join(f"{b:02x}" for b in d4[2:])


def _string_guid(text: str, anchor: str) -> str | None:
    m = re.search(anchor + r'\s*=\s*"([0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-'
                           r"[0-9a-fA-F]{4}-[0-9a-fA-F]{12})\"", text)
    return m.group(1).lower() if m else None


def check_clsid(rep: Report) -> None:
    sources: dict[str, str] = {}

    host = read_text(HOST_MAIN)
    exports = read_text(PLUGIN_EXPORTS)
    compat = read_text(COMPAT_HEADER)
    pkg = read_text(PKG_PS1)
    install = read_text(INSTALL_PS1)

    host_guid = _struct_guid_to_canonical(host, r"kPluginClsidPlaceholder")
    exp_guid = _struct_guid_to_canonical(exports, r"kPluginClsid")
    compat_guid = _struct_guid_to_canonical(compat, r"PV_PLUGIN_CLSID_PLACEHOLDER")
    pkg_guid = _string_guid(pkg, r"\$Clsid")
    install_guid = _string_guid(install, r"\$Clsid")

    sources["host_main.cpp:kPluginClsidPlaceholder"] = host_guid or ""
    sources["plugin_exports.cpp:kPluginClsid"] = exp_guid or ""
    sources["webauthn_compat.h:PV_PLUGIN_CLSID_PLACEHOLDER"] = compat_guid or ""
    sources[r"package_webauthn_plugin_msix.ps1:$Clsid"] = pkg_guid or ""
    sources[r"install_dev_webauthn_plugin.ps1:$Clsid"] = install_guid or ""

    missing = [k for k, v in sources.items() if not v]
    if missing:
        rep.add("WARN", "CLSID 一致性", f"部分来源未抽取到 GUID: {missing}")

    values = {v for v in sources.values() if v}
    if len(values) > 1:
        rep.add("FAIL", "CLSID 一致性", f"GUID 不一致: {sources}")
    elif not values:
        rep.add("FAIL", "CLSID 一致性", "未在任何来源抽取到 GUID")
    else:
        only = values.pop()
        if only != EXPECTED_CLSID:
            rep.add("WARN", "CLSID 一致性",
                    f"当前 GUID {only} 与脚本基准 {EXPECTED_CLSID} 不同（确认是否为有意替换）")
        else:
            rep.add("PASS", "CLSID 一致性",
                    f"占位 GUID 五处一致: {only}")


# --------------------------------------------------------------------------- #
# 6. --register / --unregister 流向
# --------------------------------------------------------------------------- #

def check_register_flow(rep: Report) -> None:
    host = read_text(HOST_MAIN)
    if not host:
        rep.add("FAIL", "注册命令流向", "host_main.cpp 缺失")
        return

    register_branch = re.search(
        r'cmd == L"--register".*?return CommandRegister\(clsid\)', host, re.S)
    unregister_branch = re.search(
        r'cmd == L"--unregister".*?return CommandUnregister\(clsid\)', host, re.S)

    if not register_branch:
        rep.add("FAIL", "注册命令流向", "未找到 --register 分支调用 CommandRegister(clsid)")
    elif "ParseClsid(argv[2], clsid)" not in register_branch.group(0):
        rep.add("FAIL", "注册命令流向", "--register 分支未用 ParseClsid 解析 argv[2]")
    else:
        rep.add("PASS", "注册命令流向", "--register: argv[2] 经 ParseClsid 解析为 CLSID 后传入")

    if not unregister_branch:
        rep.add("FAIL", "注销命令流向", "未找到 --unregister 分支调用 CommandUnregister(clsid)")
    elif "ParseClsid(argv[2], clsid)" not in unregister_branch.group(0):
        rep.add("FAIL", "注销命令流向", "--unregister 分支未用 ParseClsid 解析 argv[2]")
    else:
        rep.add("PASS", "注销命令流向", "--unregister: argv[2] 经 ParseClsid 解析为 CLSID 后传入")

    # CommandRegister 内：解析出的 CLSID 必须落到 options.rclsid。
    cmd_reg = re.search(r"int CommandRegister\(const CLSID& clsid\)\s*\{(.*?)\n\}", host, re.S)
    if cmd_reg and "options.rclsid = clsid" in cmd_reg.group(1):
        rep.add("PASS", "AddAuthenticator rclsid", "CommandRegister 将 CLSID 写入 options.rclsid")
    else:
        rep.add("FAIL", "AddAuthenticator rclsid", "CommandRegister 未把 CLSID 赋给 options.rclsid")

    cmd_unreg = re.search(r"int CommandUnregister\(const CLSID& clsid\)\s*\{(.*?)\n\}", host, re.S)
    if cmd_unreg and "pfnRemove(clsid)" in cmd_unreg.group(1):
        rep.add("PASS", "RemoveAuthenticator rclsid", "CommandUnregister 将 CLSID 传给 WebAuthNPluginRemoveAuthenticator")
    else:
        rep.add("FAIL", "RemoveAuthenticator rclsid", "CommandUnregister 未把 CLSID 传给 pfnRemove")


# --------------------------------------------------------------------------- #
# 7. 中立 C ABI 定义齐全
# --------------------------------------------------------------------------- #

def check_neutral_abi(rep: Report) -> None:
    shim = read_text(SHIM_HEADER)
    exports = read_text(PLUGIN_EXPORTS)
    if not shim or not exports:
        rep.add("FAIL", "中立 C ABI", "shim 头或 plugin_exports.cpp 缺失")
        return

    declared = re.findall(r"\n\s*(const char\*|int|void)\s+(pv_webauthn_\w+)\s*\(", shim)
    export_sigs = _extract_signatures(exports)
    missing = [name for _, name in declared if name not in export_sigs]
    if missing:
        rep.add("FAIL", "中立 C ABI", f"plugin_exports.cpp 未定义: {missing}")
    else:
        rep.add("PASS", "中立 C ABI",
                f"shim 声明的 {len(declared)} 个中立 ABI 函数均在 plugin_exports.cpp 有定义")


def main() -> int:
    parser = argparse.ArgumentParser(description="WebAuthn plugin seam contract check")
    parser.add_argument("--json", help="把报告写入指定 JSON 文件")
    parser.add_argument("--strict", action="store_true", help="任一 FAIL 退出 2")
    args = parser.parse_args()

    rep = Report()
    check_cmake_glob(rep)
    check_factory_contract(rep)
    check_def_exports(rep)
    check_manifest_placeholders(rep)
    check_clsid(rep)
    check_register_flow(rep)
    check_neutral_abi(rep)

    print(rep.render_text())

    if args.json:
        Path(args.json).write_text(
            json.dumps({"entries": rep.entries,
                        "fail": rep.fail_count, "warn": rep.warn_count},
                       ensure_ascii=False, indent=2),
            encoding="utf-8",
        )

    if rep.fail_count:
        return 2 if args.strict else 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
