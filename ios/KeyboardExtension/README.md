# 松匣 辅助键盘扩展（KeyboardExtension）

## 定位

自签名 / 无法启用系统 AutoFill（凭据提供程序）环境下的**可选**辅助键盘，仅作为主 App
AutoFill 能力的补充。它只用于在**非密码框**中插入非敏感文本：邮箱、用户名、自定义常用文本等。

本扩展不是系统自动填充（Autofill / Credential Provider）的替代品，也不提供密码填充能力。

## ⚠️ 系统硬性限制（不可突破，不做虚假承诺）

1. **密码框无法填充**：密码字段（iOS `secureTextEntry`）由系统安全策略强制接管——第三方键盘
   一旦聚焦密码框，会被系统自动切回系统键盘。第三方键盘无法读取、监听或向 `secureTextEntry`
   框插入内容；本扩展**绝对无法**自动填充密码框。键盘顶部常驻提示：
   > 仅辅助文本输入；密码框由系统自动切回系统键盘
2. **机密隔离**：本扩展不读取、不展示、不缓存密码、TOTP 密钥、Passkey 私钥等机密；常用文本
   配置只允许非敏感内容。
3. **键盘沙盒限制**：未开启完全访问时，键盘扩展无网络访问、无共享剪贴板读取、无 iCloud 同步；
   配置只能通过 App Group 由主 App 写入共享容器。

## 隐私取舍

- `RequestsOpenAccess = false`：默认**不请求完全访问**（Open Access）。
- 取舍：无网络访问、无 iCloud、不能读取其它 App 复制到共享剪贴板的内容；代价是键盘不能联网
  校验、不能跨 App 读取剪贴板。
- 仅通过 App Group 共享容器读取主 App 写入的非敏感常用文本。

## 文件清单

| 文件 | 说明 |
| --- | --- |
| `KeyboardViewController.swift` | `UIInputViewController` 子类，纯 UIKit 代码搭建界面，不使用 XIB / Storyboard |
| `Info.plist` | 扩展点 `com.apple.keyboard-service`；`NSExtensionPrincipalClass = $(PRODUCT_MODULE_NAME).KeyboardViewController`；`PrimaryLanguage = en-US`；`RequestsOpenAccess = false` |
| `KeyboardExtension.entitlements` | 仅 App Groups，占位符 `$(APP_GROUP_IDENTIFIER)`，不硬编码 Team ID |

## 配置契约（主 App 写入共享 UserDefaults）

- **Group ID**：从 Info.plist 键 `PineVaultAppGroupIdentifier` 读取，值来自构建变量
  `$(APP_GROUP_IDENTIFIER)`；代码中不硬编码 App Group 标识。占位符未替换时视为不可用，
  键盘降级显示“未配置常用文本”。
- **常用文本键**：`PineVaultQuickTexts`，支持两种非敏感写法：
  - `[String]`：纯字符串数组，按钮文案与插入内容相同；
  - `[[String: String]]`：字典数组，`title` 为按钮文案，`text` 为点击后插入的内容。
- 空字符串条目会被过滤；App Group 不可用或配置缺失时，按钮区显示未配置提示。

## 界面与行为

- 顶部常驻安全提示横幅（见上文限制说明）。
- 常用文本按钮：点击调用 `textDocumentProxy.insertText(...)`。
- 地球键 / “切换到下一键盘”按钮：调用 `advanceToNextInputMode()`。
- 退格键：调用 `textDocumentProxy.deleteBackward()`，单次删除光标前一个字符。

## 接入说明（本目录未修改 `project.pbxproj` 或其它工程文件）

在 Xcode 中手动完成接入后本扩展才会参与编译：

1. 新建一个 Keyboard Extension target，把本目录四个文件加入该 target。
2. 签名能力中开启与主 App 相同的 App Group；构建变量 `APP_GROUP_IDENTIFIER` 与主 App 保持一致。
3. 设备上：iOS 设置 → 通用 → 键盘 → 键盘 → 添加新键盘；启用本键盘时**不要**开启“允许完全访问”。
4. 主 App 将非敏感常用文本写入共享 UserDefaults，供本扩展读取。

## 类型检查验证

命令（在本目录执行）：

```bash
xcrun --sdk iphoneos swiftc -typecheck -target arm64-apple-ios16.0 KeyboardViewController.swift
```

结果：**EXIT=0**，无错误、无警告（Xcode 27.3 / iPhoneOS27.3.sdk / Swift 6.4.4）。
`Info.plist` 与 `KeyboardExtension.entitlements` 均通过 `plutil -lint` 校验。
