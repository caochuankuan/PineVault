#!/bin/bash
#
# PineVault 松匣 —— 浏览器扩展打包脚本（bash 3.2 兼容，macOS 自带 python3）。
#
# 用法:
#   ./scripts/package_browser_extension.sh [--out <dir>]
#
# 默认输出目录: <repo>/build/browser-extension/
# 产物:
#   pinevault-chrome-mv3.zip   含 manifest.json（Chrome / Edge MV3）
#   pinevault-firefox-mv3.zip  manifest.firefox.json 重命名为 zip 根目录 manifest.json
#
# 打包前校验:
#   - background.service_worker / background.scripts 引用文件存在
#   - 所有 content_scripts[].js 引用文件存在
#   - action.default_popup（若声明）引用文件存在
#   - icons/ 下 PNG 图标非空且文件头为 \x89PNG\r\n\x1a\n
# 排除: tests/、README.md、package.json、manifest.firefox.json（Chrome 包内）、.DS_Store、__pycache__
set -eu

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
EXT_DIR="$REPO_ROOT/browser-extension"
OUT_DIR="$REPO_ROOT/build/browser-extension"

while [ $# -gt 0 ]; do
  case "$1" in
    --out)
      OUT_DIR="$2"
      shift 2
      ;;
    --out=*)
      OUT_DIR="${1#--out=}"
      shift
      ;;
    -h|--help)
      sed -n '2,18p' "$0"
      exit 0
      ;;
    *)
      echo "未知参数: $1" >&2
      exit 2
      ;;
  esac
done

export PV_EXT_DIR="$EXT_DIR"
export PV_OUT_DIR="$OUT_DIR"

python3 - <<'PY'
import os
import json
import sys
import hashlib
import zipfile

ext_dir = os.environ["PV_EXT_DIR"]
out_dir = os.environ["PV_OUT_DIR"]

CHROME_MANIFEST = "manifest.json"
FF_MANIFEST = "manifest.firefox.json"
CHROME_ZIP = "pinevault-chrome-mv3.zip"
FF_ZIP = "pinevault-firefox-mv3.zip"

EXCLUDE_DIRS = {"tests", "__pycache__", ".git", "node_modules"}
EXCLUDE_FILES = {"README.md", "package.json"}

def fail(msg):
    print("[validate] FAIL: " + msg, file=sys.stderr)
    sys.exit(1)

def load_manifest(name):
    path = os.path.join(ext_dir, name)
    if not os.path.isfile(path):
        fail("manifest 缺失: " + name)
    with open(path, "rb") as f:
        try:
            return json.loads(f.read().decode("utf-8"))
        except ValueError as e:
            fail("%s 不是合法 JSON: %s" % (name, e))

def referenced_files(manifest):
    refs = []
    bg = manifest.get("background") or {}
    if isinstance(bg.get("service_worker"), str):
        refs.append(bg["service_worker"])
    if isinstance(bg.get("scripts"), list):
        refs.extend(bg["scripts"])
    for cs in manifest.get("content_scripts") or []:
        refs.extend(cs.get("js") or [])
    action = manifest.get("action") or {}
    if action.get("default_popup"):
        refs.append(action["default_popup"])
    for _size, icon in (manifest.get("icons") or {}).items():
        refs.append(icon)
    return refs

def validate_manifest(name, manifest):
    refs = referenced_files(manifest)
    for rel in refs:
        path = os.path.join(ext_dir, rel)
        if not os.path.isfile(path):
            fail("%s 引用的文件不存在: %s" % (name, rel))
    print("[validate] %s 引用的 %d 个文件均存在" % (name, len(refs)))

chrome = load_manifest(CHROME_MANIFEST)
ff = load_manifest(FF_MANIFEST)
validate_manifest(CHROME_MANIFEST, chrome)
validate_manifest(FF_MANIFEST, ff)

# icons 目录扫描：非空 + PNG 文件头
icons_dir = os.path.join(ext_dir, "icons")
if os.path.isdir(icons_dir):
    icon_count = 0
    for root, _dirs, files in os.walk(icons_dir):
        for fn in files:
            full = os.path.join(root, fn)
            rel = os.path.relpath(full, ext_dir).replace(os.sep, "/")
            if os.path.getsize(full) == 0:
                fail("图标为空: " + rel)
            with open(full, "rb") as f:
                head = f.read(8)
            if head != b"\x89PNG\r\n\x1a\n":
                fail("图标不是合法 PNG: " + rel)
            icon_count += 1
    print("[validate] icons/ 下 %d 个 PNG 图标非空且文件头合法" % icon_count)

# 收集待打包文件（排除开发/测试文件）
entries = []
for root, dirs, files in os.walk(ext_dir):
    dirs[:] = [d for d in dirs if d not in EXCLUDE_DIRS]
    for fn in files:
        full = os.path.join(root, fn)
        rel = os.path.relpath(full, ext_dir).replace(os.sep, "/")
        if rel in EXCLUDE_FILES:
            continue
        if fn.endswith(".DS_Store"):
            continue
        entries.append((full, rel))

os.makedirs(out_dir, exist_ok=True)

def write_zip(zip_name, manifest_src, manifest_dst, file_entries):
    zpath = os.path.join(out_dir, zip_name)
    with zipfile.ZipFile(zpath, "w", zipfile.ZIP_DEFLATED) as z:
        for full, rel in file_entries:
            arc = manifest_dst if rel == manifest_src else rel
            z.write(full, arc)
    with zipfile.ZipFile(zpath) as z:
        if z.testzip() is not None:
            fail("zip 校验失败: " + zip_name)
        names = z.namelist()
    digest = hashlib.sha256(open(zpath, "rb").read()).hexdigest()
    print("[package] %s -> %s (%d entries)" % (zip_name, zpath, len(names)))
    print("[package] sha256: %s" % digest)
    return zpath

# Chrome 包：保留 manifest.json，排除 Firefox manifest
chrome_entries = [(f, r) for f, r in entries if r != FF_MANIFEST]
# Firefox 包：排除 Chrome manifest，把 Firefox manifest 重命名为 manifest.json
ff_entries = [(f, r) for f, r in entries if r != CHROME_MANIFEST]

write_zip(CHROME_ZIP, CHROME_MANIFEST, "manifest.json", chrome_entries)
write_zip(FF_ZIP, FF_MANIFEST, "manifest.json", ff_entries)
PY

echo "== 校验 zip 内容清单 =="
python3 -m zipfile -l "$OUT_DIR/pinevault-chrome-mv3.zip"
python3 -m zipfile -l "$OUT_DIR/pinevault-firefox-mv3.zip"
echo "== 打包完成: $OUT_DIR =="
