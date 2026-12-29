# PineVault 松匣 —— 浏览器扩展

本地密码库的松匣浏览器辅助：搜索、填充与保存凭据。**加解密、凭据存储均在本地 Native Host 完成**；
扩展本身不保存密码、不独立解密，content 侧不直接发起 Native Messaging，所有凭据请求由后台
Service Worker 转发。

- Native Host 名称：`app.pinevault.bridge`
- 固定 Chromium 扩展 ID：`ccebdldgdladcjiiieeccbchnodlknai`（由 `manifest.json` 内固定公钥 `key` 推导，加载未打包扩展时 ID 保持不变，`install_native_host.py` 不带 `--extension-id` 时可自动从 `key` 解析）
- 支持浏览器：Google Chrome / Microsoft Edge / Chromium / Brave（MV3）、Firefox 128+（MV3）
- 通信方式：`chrome.runtime.sendMessage`（扩展内部）+ `nativeMessaging`（SW ↔ Native Host，stdio JSON）
- **macOS 推荐安装方式**：直接在松匣 macOS 主 App「自动填充与通行密钥 → 浏览器扩展」里点「一键安装并配置浏览器插件」，无需手动执行下方脚本或复制扩展 ID。

## 目录结构

```
browser-extension/
├── manifest.json              # Chrome / Edge MV3 manifest
├── manifest.firefox.json      # Firefox MV3 manifest（含 gecko id）
├── package.json               # 仅用于 Node 单测（type=module + test script），不影响浏览器加载
├── popup/                     # 弹窗页面（popup.html / popup.js / popup.css）
├── icons/                     # 16/32/48/128 PNG 图标
├── src/
│   ├── background/            # Service Worker：protocol / origin-policy / native-client /
│   │                          #   service-worker / context-menus / save-prompt
│   └── content/              # content-script.js（经典脚本注入）+ 可单测模块
└── tests/                    # Node node:test 单测（不打包进 zip）
```

> 说明：`src/content/form-detector.js`、`filler.js`、`inline-menu.js` 是纯函数的“事实来源”
> （ES module，供 Node 单测）；`content-script.js` 以经典脚本（非 module）注入页面，内联了同源精简实现，
> 两侧规则需同步维护。

## 前置条件：安装 Native Messaging Host

扩展本身不能独立工作，需先在本机安装并注册 Native Host（包含 `app.pinevault.bridge` 的
manifest 与可执行文件）。安装脚本位于仓库 `scripts/browser_host/`：

```bash
# macOS（示例）
./scripts/browser_host/install_macos.sh --platform macos --extension-id <Chromium 扩展 ID>
```

- 真实二进制默认取 `native/browser_host/target/release/pinevault-native-host[.exe]`，
  可用 `--binary <path>` 指定。
- 参数细节以 `./scripts/browser_host/install_macos.sh --help`（转发给
  `install_native_host.py`）为准。

## Chrome / Edge 加载已解压扩展

1. 打开 `chrome://extensions`（Edge 为 `edge://extensions`）。
2. 打开右上角 **开发者模式 / Developer mode**。
3. 点击 **加载已解压的扩展程序 / Load unpacked**，选择本目录 `browser-extension/`。
4. 扩展出现在列表后，记录其 **扩展 ID**（形如 `abcdefghijklmnopabcdefghijklmnop`，32 个字符）。

### 扩展 ID 与 Native Host `allowed_origins`（重要）

`manifest.json` 未内置固定 `key`，因此**已解压加载时的扩展 ID 由加载路径 / 浏览器随机生成**，
不同浏览器、不同 profile、不同目录下加载都可能不同。Native Host 清单的 `allowed_origins`
必须填入实际 ID，否则 SW 调 `connectNative` 会被浏览器拒绝：

```json
"allowed_origins": ["chrome-extension://<实际扩展ID>/"]
```

- 安装脚本支持重复传入多个 Chromium ID：
  `./scripts/browser_host/install_macos.sh --extension-id <ID1> --extension-id <ID2>`
- 开发调试可加 `--dev-default` 使用 32 个 `a` 的占位 ID（仅调试用）。
- 修改代码后在 `chrome://extensions` 点刷新按钮；若更换了加载目录，需重新确认 ID 并重装 Host 清单。

## Firefox 临时加载

1. 打开 `about:debugging`，左侧选择 **This Firefox**。
2. 点击 **Load Temporary Add-on...**，选择 `browser-extension/manifest.firefox.json`
   （临时加载在浏览器重启后失效）。
3. Firefox 侧按 `allowed_extensions` 校验，使用 manifest 中的 gecko id：
   `pinevault@extension.local`（见 `manifest.firefox.json` →
   `browser_specific_settings.gecko.id`）。该 id 为占位值，正式上架前需替换为 AMO 分配的稳定 ID。

> Firefox MV3 后台为 Event Page，使用 `background.scripts` 数组声明入口；ES module 背景脚本
> 需要 Firefox 128+（`strict_min_version: 128.0`）。

## 运行测试

纯 Node 标准库，**不需要 `npm install`**。要求 Node 18+（实测 `v22.23.2`）。

```bash
cd browser-extension

# 全部用例
node --test tests/*.test.mjs

# 或使用 npm script（等价）
npm test
```

覆盖范围：

| 测试文件 | 覆盖内容 |
| --- | --- |
| `tests/protocol.test.mjs` | 报文封装、id 配对、LOCKED 识别、成功 / 错误响应构造 |
| `tests/origin-policy.test.mjs` | HTTPS 放行、HTTP 拒绝、localhost 例外、iframe 白名单、sender 身份、Origin 同源、滑动窗口限流 |
| `tests/native-client.test.mjs` | id 配对、超时、断线批量 reject、close 清理、无悬挂定时器 |
| `tests/service-worker.test.mjs` | mock `chrome` 下的消息路由：LOCKED、合法 HTTPS 搜索、身份 / Origin 拒绝、取密回推、状态查询 |
| `tests/context-menus.test.mjs` | 菜单导出契约、注册、点击处理（匹配 / 锁定 / 不安全站点 / 请求失败） |
| `tests/save-prompt.test.mjs` | `shouldPromptSave` 纯函数、保存校验、防抖、开关、锁定路径 |
| `tests/content-pure.test.mjs` | 字段分类、可见性判定、填充闸门、条目过滤、键盘选择等纯函数 |

测试结束进程应自然退出（无未清理的 `setTimeout` / interval 或 open handle）；如个别环境出现
悬挂句柄，可临时加 `--test-force-exit`，但需在交付说明中注明。

## 打包扩展

脚本位于仓库 `scripts/package_browser_extension.sh`（bash 3.2 兼容，使用系统自带 python3）：

```bash
# 默认输出到 build/browser-extension/
./scripts/package_browser_extension.sh

# 自定义输出目录
./scripts/package_browser_extension.sh --out <dir>
```

产物：

| 产物 | 说明 |
| --- | --- |
| `pinevault-chrome-mv3.zip` | 含 `manifest.json`（`background.service_worker`） |
| `pinevault-firefox-mv3.zip` | `manifest.firefox.json` 重命名为 zip 根目录 `manifest.json`（`background.scripts`） |

打包前脚本会：

- 解析两份 manifest，断言 `background.service_worker` / `background.scripts`、
  所有 `content_scripts[].js`、`action.default_popup`（若声明）引用的文件真实存在；
- 校验 `icons/` 下 PNG 图标非空且文件头为 `\x89PNG\r\n\x1a\n`；
- 输出每个 zip 的 SHA256 与内容清单，并用 `python3 -m zipfile -l` 复核。

包内排除：`tests/`、`README.md`、`package.json`、`manifest.firefox.json`（Chrome 包）、
`.DS_Store`、`__pycache__`。

## 安全边界备忘

- 凭据请求必须经 SW 校验 Origin 策略（同源、安全上下文、iframe 策略、限流）后再转发 Native Host。
- 密码 / TOTP 只存内存临时变量，填充后立即擦除引用，不写入 DOM、不写入 `chrome.storage.local`。
- `chrome.storage.local` 仅保存非敏感开关（如 `inlineMenuEnabled`、`savePromptEnabled`、`autoSubmit`）。
- HTTP 公网页面禁用自动填充；跨域 iframe 默认不放行。
