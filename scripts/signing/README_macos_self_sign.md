# macOS 本机自签 / ad-hoc 打包脚本

对已构建好的 macOS `.app`（含 `PlugIns/*.appex` 扩展与 `Contents/Frameworks` 下的 dylib / framework）
做本机自签，用于本机调试、打包归档与无开发者证书场景下的临时分发。

本目录只包含脚本与 entitlements 模板，**不修改** `macos/` 工程文件、`apple/` 下既有配置，也不触碰 `build/` 与 git。

## 文件清单

| 文件 | 说明 |
| --- | --- |
| `macos_self_sign.sh` | 签名主脚本（adhoc / ldid 两种模式，含 `--dry-run` 与 `--selftest`） |
| `macos_entitlements.plist.template` | entitlements 模板；占位符由脚本在生成时替换 / 裁剪 |
| `README_macos_self_sign.md` | 本说明 |

## 依赖

- `codesign`、`plutil`：macOS 自带。
- `python3`：用于读取模板 plist、替换占位符并裁剪 entitlements key（plistlib，无第三方依赖）。
- `ldid`（仅 `--mode ldid` 需要）：未安装时脚本明确报错并给出安装命令 `brew install ldid`
  （源码：https://github.com/ProcursusTeam/ldid ）。

## 用法

```bash
bash scripts/signing/macos_self_sign.sh --app <path/to/Runner.app> [选项]
```

### 选项

| 选项 | 默认 | 说明 |
| --- | --- | --- |
| `--app <path>` | 必填 | 待签名的 `.app` 包 |
| `--identity <hash\|name>` | `-` | 签名身份。`-` 表示 ad-hoc 自签；也可填钥匙串中证书哈希或名称，走开发者证书签名 |
| `--app-group <id>` | 空 | App Group 标识（如 `group.com.example.vault`）。不传则不生成 `application-groups`，并警告扩展共享容器不可用 |
| `--mode adhoc\|ldid` | `adhoc` | `adhoc` 用 codesign；`ldid` 直签 Mach-O 二进制 |
| `--sandbox true\|false` | `false` | 是否开启 `com.apple.security.app-sandbox`。默认关闭，自签 / 本机调试稳定优先 |
| `--keychain-group <id>` | 空 | Keychain 访问组，可重复传入；不传则不生成 `keychain-access-groups` |
| `--options-runtime` | 关 | 附加 `--options runtime`，开启 Hardened Runtime |
| `--dry-run` | 关 | 只生成 entitlements 并打印将要执行的签名命令，不实际签名 / 校验 |
| `--selftest` | 关 | 在临时目录构造最小假 `.app`，真实跑一遍 ad-hoc 签名 + 校验 + dry-run，结束后清理 |

### 退出码

| 退出码 | 含义 |
| --- | --- |
| `0` | 签名 / 校验成功 |
| `1` | 参数错误、环境缺工具（如未装 ldid）、输入包 / 二进制缺失 |
| `2` | 签名命令失败，或签名后 `codesign --verify --deep --strict` 校验未通过 |

### 示例

```bash
# ad-hoc 自签（默认），带 App Group
bash scripts/signing/macos_self_sign.sh \
  --app build/macos/Runner.app \
  --app-group group.com.example.pinevault

# 开发者证书签名（用钥匙串中的证书名称 / 哈希）
bash scripts/signing/macos_self_sign.sh \
  --app build/macos/Runner.app \
  --identity "Developer ID Application: Your Name"

# 预演，不落地签名
bash scripts/signing/macos_self_sign.sh --app build/macos/Runner.app --dry-run
```

## entitlements 生成规则

脚本读取 `macos_entitlements.plist.template`，用 python3(plistlib) 替换占位符并按参数裁剪：

- `com.apple.developer.authentication-services.autofill-credential-provider`：恒为 `true`（宿主与扩展都保留）。
- `com.apple.security.application-groups`：
  - 传了 `--app-group` → 写入 `[<app-group>]`；
  - 未传 → 删除该 key，生成**只含 AutoFill entitlement** 的 plist，并警告扩展共享容器不可用。
- `com.apple.security.app-sandbox`：仅在 `--sandbox true` 且提供了 `--app-group` 时写入；默认关闭。
- `keychain-access-groups`：仅主程序、且传入了 `--keychain-group` 时写入；扩展侧不写。

## 签名顺序（内向外，不能用 `--deep` 一把签）

`codesign --force --deep` 不能对 `.appex` 复用主程序的同一套 entitlements。脚本严格按内向外顺序：

1. **`Contents/Frameworks/*.dylib`、`*.framework`**：签名但**不带 entitlements**（库自身声明能力）。
   framework 先按标准 bundle 目录签名；若目录因结构 / 资源不完整被 codesign 判为
   `bundle format unrecognized`，回退定位并签名框架内部主可执行 Mach-O（`Versions/Current/<name>`
   或 `Contents/MacOS/<name>`），签完单独校验该二进制；仍失败则以退出码 2 明确报错，不静默吞失败。
2. **`Contents/PlugIns/*.appex`**：用**扩展专用 entitlements**（AutoFill + 按参数的 app-group / sandbox；不含主程序 keychain 组）签名。
3. **最后签主 `.app`**：用主程序 entitlements 签名。

签名后主程序执行：

```bash
codesign --verify --deep --strict --verbose=2 <Runner.app>
codesign -d --entitlements :- <Runner.app>
```

## 两种模式

### adhoc（codesign，默认）

- `--identity -` 做 ad-hoc 自签；指定证书则按证书签名。
- 可选 `--options-runtime` 开启 Hardened Runtime。
- 签完自动跑 `codesign --verify --deep --strict --verbose=2` 并打印主程序 entitlements。

### ldid

- 本机有 `ldid` 时，对 Mach-O 二进制执行 `ldid -S<entitlements>` 并保留 entitlements；
  dylib / framework 内部二进制不带 entitlements（裸 `ldid -S` 清掉 linker 签名），扩展与主程序分别带对应 entitlements。
- 未安装 `ldid` 时直接报错：`未找到 ldid。安装：brew install ldid …`。
- ldid 模式不执行 `codesign --verify`；需在支持 codesign 的环境另行校验。

## Hardened Runtime 与 library-validation 注意事项

开启 `--options runtime`（Hardened Runtime）后，默认的 library-validation 会拒绝加载
**未签名、签名身份不匹配或 entitlements 不一致**的第三方 dylib / 插件。若包内存在未签组件：

- 关闭 `--options-runtime`，或
- 为这些 dylib / 插件按同一身份补齐签名。

脚本在开启该选项时会打印相应警告。

## 限制说明（ad-hoc 自签）

- **没有有效 Team ID**：ad-hoc 自签 / 本机自签证书不绑定开发者 Team ID，因此：
  - `com.apple.security.application-groups` 对应的共享容器
    （`containerURL(forSecurityApplicationGroupIdentifier:)`）在本场景下实际不可用；
  - `keychain-access-groups` 跨进程 Keychain 共享无法匹配，通常留空。
- **沙盒与扩展协同**：App Group 文件共享要求宿主与扩展同为沙盒进程、同一 Team ID 下声明同一组；
  非沙盒宿主上，即便扩展开启沙盒也读不到共享目录。宿主保持非沙盒时，需改为主 App 内落最小索引 /
  共享 Keychain 等替代方案。
- **Gatekeeper / 隔离属性**：ad-hoc 签名未经过苹果公证，首次打开可能被 Gatekeeper 拦截；
  本地运行可右键“打开”或 `xattr -dr com.apple.quarantine <Runner.app>` 去除隔离属性。
- **不能对外分发**：未签名 / ad-hoc 包不能通过 Notarization，正式分发包应使用开发者证书 + 工程内 entitlements。
- 模板中的 App Group / Keychain 标识仅为占位，正式构建需在工程配置中注入与 Team ID 绑定的真实标识。

## 自测（selftest）

```bash
bash scripts/signing/macos_self_sign.sh --selftest
```

脚本在临时目录 `mktemp -d` 下构造最小假包：主程序 Mach-O、`FakeExtension.appex`、`libfake.dylib`、
`FakeFW.framework`（带 Resources/Info.plist 的标准框架），然后：

1. 真实执行 ad-hoc codesign 签名并跑 `codesign --verify --deep --strict --verbose=2`；
2. 对同一假包执行 `--dry-run`，只打印命令不改动；
3. 结束后删除整个临时目录（不残留测试产物）。

### 本机实测结果（2026-12-28，macOS arm64，codesign / python3 / plutil / ldid 可用）

- 真实 ad-hoc 签名后校验通过：dylib、`.appex` 均 `--validated`，主程序 `valid on disk`、
  `satisfies its Designated Requirement`。
- 生成的主程序 entitlements 含 AutoFill 凭据提供程序授权与传入的 App Group；
  未传 `--app-group` 时 plist 只保留 AutoFill entitlement。
- `--dry-run` 正常打印待执行的 codesign 命令，不落地修改。
- ldid 模式在未装 ldid 时按预期报错并提示 `brew install ldid`。
