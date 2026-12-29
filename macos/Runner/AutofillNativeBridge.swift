//
//  AutofillNativeBridge.swift
//  Runner
//
//  macOS 自动填充原生桥接。
//
//  MethodChannel: `app.pinevault.client/autofill_bridge`（与 Dart 侧
//  `NativeAutofillBridge.channelName` 保持一致）。
//
//  结构约定：
//   * `AutofillBridgeCore` 为不依赖 Flutter 的纯 Swift 核心（Foundation / AppKit /
//     Security / ApplicationServices），可脱离 Xcode 用
//     `swiftc -typecheck` 独立验证；
//   * `AutofillNativeBridge` 仅在 `canImport(FlutterMacOS)` 时编译，负责把 Dart
//     方法调用转发到核心；触发自动类型时通过注入闭包 / 通知中心回调解耦，避免编译期
//     依赖尚未落盘的 AutoTypeService 类型。
//
//  安全约定：
//   * 最小索引只写非敏感元数据（title / username / domains / packageNames /
//     hasTotp / hasPasskey 等），密码、TOTP 密钥、私钥绝不经过本通道；
//   * App Group entitlement 不可用或容器不可写时，降级到私有目录并显式标注
//     `appGroupAvailable = false`、`fallbackNeeded = true`，绝不假装共享成功；
//   * Keychain 主密钥固定 32 字节，可访问性为
//     `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`；`kSecAttrAccessGroup`
//     仅在调用方显式传入非空 accessGroup 时写入，本文件不硬编码 Team ID / 访问组。
//

import Foundation
import AppKit
import Security
import ApplicationServices

// MARK: - 错误

/// 桥接核心错误。
enum AutofillBridgeError: Error, LocalizedError {
    /// 密钥 base64 解码失败。
    case keyDecodingFailed
    /// 解密后的密钥字节数不符合 32 字节约定。
    case invalidKeySize(Int)
    /// Keychain 底层操作返回非成功状态。
    case keychainFailure(OSStatus, String)
    /// 最小索引 JSON 序列化失败。
    case indexEncodingFailed
    /// vault 文件读取 / 解码失败。
    case vaultReadFailed(String)
    /// 容器目录不可写。
    case containerWriteFailed(String)

    var errorDescription: String? {
        switch self {
        case .keyDecodingFailed:
            return "VaultKey base64 解码失败。"
        case .invalidKeySize(let count):
            return "VaultKey 必须为 32 字节，实际 \(count) 字节。"
        case .keychainFailure(let status, let message):
            return "Keychain 操作失败（OSStatus \(status)）：\(message)"
        case .indexEncodingFailed:
            return "最小索引 JSON 序列化失败。"
        case .vaultReadFailed(let detail):
            return "vault 文件读取失败：\(detail)"
        case .containerWriteFailed(let detail):
            return "容器目录不可写：\(detail)"
        }
    }
}

// MARK: - 容器解析结果

/// 共享 / 降级容器的解析结果。
struct AutofillContainerResolution {
    /// 实际使用的目录 URL。
    let url: URL
    /// 是否为真正的 App Group 共享容器；false 表示已降级到私有 fallback 目录。
    let isShared: Bool
    /// 降级原因；共享成功时为 nil。
    let reason: String?
}

// MARK: - 同步结果

/// 最小索引 / vault 同步结果摘要。
struct AutofillSyncSummary {
    /// 共享 App Group 容器是否真实可用。
    let appGroupAvailable: Bool
    /// 是否需要回退到应用内手动填充（共享容器或辅助功能信任任一缺失即为 true）。
    let fallbackNeeded: Bool
    /// 实际写入的容器路径。
    let containerPath: String
    /// 加密 vault 文件是否已复制到容器。
    let vaultCopied: Bool
    /// 降级 / 提示原因。
    let reason: String?
}

// MARK: - 纯 Swift 核心

/// 不依赖 Flutter 的自动填充桥接核心。
final class AutofillBridgeCore {

    static let shared = AutofillBridgeCore()

    /// MethodChannel 名称（与 Dart `NativeAutofillBridge.channelName` 一致）。
    static let channelName = "app.pinevault.client/autofill_bridge"

    /// 最小索引文件名（不含机密字段，供 UI / 自动填充桥接使用）。
    static let minimalIndexFileName = "minimal-index.json"
    /// Passkey 公开元数据文件名（不含私钥；供扩展物化系统通行密钥身份）。
    static let passkeyCredentialsFileName = "passkey-credentials.json"
    /// 加密凭据库文件名。
    static let vaultFileName = "vault.pvlt"
    /// 私有降级目录名（位于 Application Support 下）。
    static let fallbackDirectoryName = "PineVaultSharedFallback"
    /// 读取 group ID 用的 Info.plist 键。
    static let appGroupInfoDictionaryKey = "PineVaultAppGroupIdentifier"

    /// Keychain 项服务名。
    static let keychainService = "app.pinevault.shared.vault-key"
    /// Keychain 账户标识（单 vault 默认账户）。
    static let keychainAccount = "default"
    /// 约定的主密钥长度（字节）。
    static let vaultKeyByteCount = 32

    /// 自动类型触发通知名（闭包未注入时由通知中心广播，供 AutoTypeService 订阅）。
    static let autoTypeNotificationName = Notification.Name("PineVaultAutoTypeTrigger")
    /// 通知 userInfo 中条目 ID 对应的键。
    static let autoTypeEntryIdUserInfoKey = "entryId"

    /// App Group 进程 entitlement 键。
    private static let appGroupsEntitlementKey = "com.apple.security.application-groups"

    /// 全局自动类型触发闭包；由 AutoTypeService 注入。返回值表示是否已处理。
    var onTriggerAutoType: ((String) -> Bool)?

    /// Auto-Type 热键开关回调（true 注册热键，false 注销热键），返回是否执行成功。

    private let fileManager: FileManager
    private let explicitGroupIdentifier: String?
    private var hotKeyRegistered: Bool

    /// - Parameters:
    ///   - groupIdentifier: App Group 标识；nil 时从 `Bundle.main` Info.plist 键读取。
    ///   - fileManager: 注入的 FileManager，便于测试替换。
    init(groupIdentifier: String? = nil, fileManager: FileManager = .default) {
        self.explicitGroupIdentifier = groupIdentifier
        self.fileManager = fileManager
        self.hotKeyRegistered = false
    }

    // MARK: - 容器解析

    /// 当前生效的 App Group 标识：初始化参数优先，其次 Info.plist 键；均缺失为 nil。
    func resolvedGroupIdentifier(override: String? = nil) -> String? {
        if let override = override?.trimmingCharacters(in: .whitespacesAndNewlines), !override.isEmpty {
            return override
        }
        if let explicit = explicitGroupIdentifier?
            .trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return explicit
        }
        if let info = Bundle.main.object(forInfoDictionaryKey: Self.appGroupInfoDictionaryKey) as? String {
            let trimmed = info.trimmingCharacters(in: .whitespacesAndNewlines)
            // 未替换的 `$(...)` 字面量按未配置处理，避免把占位符当成真实 Group ID。
            if !trimmed.isEmpty, !trimmed.hasPrefix("$(") { return trimmed }
        }
        return nil
    }

    /// 解析容器：仅当进程确实持有对应 App Group entitlement、且容器目录可创建 / 可写时，
    /// 才判定为共享；否则返回私有 fallback 目录并附带降级原因，绝不假装共享成功。
    func resolveContainer(groupIdentifier override: String? = nil) -> AutofillContainerResolution {
        guard let groupID = resolvedGroupIdentifier(override: override) else {
            return degraded(reason: "未配置 App Group 标识符（调用参数与 Info.plist 键 "
                + "\(Self.appGroupInfoDictionaryKey) 均缺失），已降级到私有目录。")
        }

        let entitled = processHasEntitlement(groupID: groupID)
        let sharedURL = fileManager.containerURL(forSecurityApplicationGroupIdentifier: groupID)

        if entitled, let sharedURL, containerUsable(sharedURL) {
            return AutofillContainerResolution(url: sharedURL, isShared: true, reason: nil)
        }

        let reason: String
        if !entitled {
            reason = "当前进程未持有 App Group entitlement（\(Self.appGroupsEntitlementKey) "
                + "未包含 \(groupID)；常见于自签 / 无 entitlement 的本机运行），已降级到私有目录。"
        } else {
            reason = "App Group 容器不可用（containerURL 返回 nil 或目录不可创建 / 不可写），已降级到私有目录。"
        }
        return degraded(reason: reason)
    }

    // MARK: - 最小索引 + vault 同步

    /// 将最小索引（及可选的加密 vault）原子写入解析出的容器。
    ///
    /// - Parameters:
    ///   - entries: 最小索引条目列表（仅非敏感元数据）。
    ///   - vaultBytesBase64: 加密 vault 的 base64 字节；与 `vaultPath` 二选一，优先字节。
    ///   - vaultPath: 本地加密 vault 文件路径；用于复制到共享容器。
    ///   - groupIdentifier: 调用方显式传入的 App Group 标识；nil 时走默认解析。
    /// - Throws: 索引序列化失败、vault 读取 / 解码失败、容器不可写等。
    @discardableResult
    func syncMinimalIndex(
        entries: [[String: Any]],
        vaultBytesBase64: String?,
        vaultPath: String?,
        groupIdentifier: String? = nil
    ) throws -> AutofillSyncSummary {
        let resolution = resolveContainer(groupIdentifier: groupIdentifier)

        let payload: [String: Any] = [
            "schemaVersion": 1,
            "entries": entries,
        ]
        guard JSONSerialization.isValidJSONObject(payload),
              let indexData = try? JSONSerialization.data(
                  withJSONObject: payload,
                  options: [.prettyPrinted, .sortedKeys]
              ) else {
            throw AutofillBridgeError.indexEncodingFailed
        }
        try atomicWrite(
            data: indexData,
            to: resolution.url.appendingPathComponent(Self.minimalIndexFileName)
        )

        var vaultCopied = false
        if let b64 = vaultBytesBase64?.trimmingCharacters(in: .whitespacesAndNewlines), !b64.isEmpty {
            guard let vaultData = Data(base64Encoded: b64, options: .ignoreUnknownCharacters) else {
                throw AutofillBridgeError.vaultReadFailed("vaultBytesBase64 解码失败")
            }
            try atomicWrite(
                data: vaultData,
                to: resolution.url.appendingPathComponent(Self.vaultFileName)
            )
            vaultCopied = true
        } else if let path = vaultPath?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
            let sourceURL = URL(fileURLWithPath: path)
            let vaultData: Data
            do {
                vaultData = try Data(contentsOf: sourceURL)
            } catch {
                throw AutofillBridgeError.vaultReadFailed(error.localizedDescription)
            }
            try atomicWrite(
                data: vaultData,
                to: resolution.url.appendingPathComponent(Self.vaultFileName)
            )
            vaultCopied = true
        }

        let accessibilityTrusted = AXIsProcessTrusted()
        return AutofillSyncSummary(
            appGroupAvailable: resolution.isShared,
            fallbackNeeded: !resolution.isShared || !accessibilityTrusted,
            containerPath: resolution.url.path,
            vaultCopied: vaultCopied,
            reason: resolution.reason
        )
    }

    /// Passkey 公开元数据白名单键（输出规范为 camelCase；读取兼容对应 snake_case 别名）。
    private static let passkeyStringKeyAliases: [String: [String]] = [
        "credentialId": ["credentialId", "credential_id"],
        "rpId": ["rpId", "rp_id"],
        "userHandle": ["userHandle", "user_handle"],
        "username": ["username", "userName"],
        "publicKeyCose": ["publicKeyCose", "public_key_cose"],
        "createdAt": ["createdAt", "created_at"],
    ]

    /// 将 Passkey 公开元数据原子写入解析出的容器（`passkey-credentials.json`）。
    ///
    /// 安全约束：只白名单写入 `credentialId` / `rpId` / `userHandle` / `username` /
    /// `publicKeyCose` / `signCount` / `transports` / `createdAt`；
    /// `privateKeyCoseOrPkcs8`（私钥）及其 snake_case 别名绝不写入共享明文 JSON，
    /// 私钥仍只存在于 Keychain 保护的加密 vault 内。
    ///
    /// - Parameters:
    ///   - credentials: 平台侧凭据描述 Map 列表（来自 Dart `PasskeyCredential.toJson()`）。
    ///   - groupIdentifier: 调用方显式传入的 App Group 标识；nil 时走默认解析。
    /// - Returns: 写入结果摘要（容器是否共享 / 路径 / 条目数）。
    @discardableResult
    func syncPasskeyCredentials(
        _ credentials: [[String: Any]],
        groupIdentifier: String? = nil
    ) throws -> [String: Any] {
        let resolution = resolveContainer(groupIdentifier: groupIdentifier)

        let whitelisted: [[String: Any]] = credentials.map { Self.whitelistedRecord($0) }

        let payload: [String: Any] = [
            "schemaVersion": 1,
            "credentials": whitelisted,
        ]
        guard JSONSerialization.isValidJSONObject(payload) else {
            throw AutofillBridgeError.indexEncodingFailed
        }
        let data: Data
        do {
            data = try JSONSerialization.data(
                withJSONObject: payload,
                options: [.prettyPrinted, .sortedKeys]
            )
        } catch {
            throw AutofillBridgeError.indexEncodingFailed
        }
        try atomicWrite(
            data: data,
            to: resolution.url.appendingPathComponent(Self.passkeyCredentialsFileName)
        )

        return [
            "appGroupAvailable": resolution.isShared,
            "fallbackNeeded": !resolution.isShared,
            "containerPath": resolution.url.path,
            "reason": resolution.reason as Any,
            "count": whitelisted.count,
        ]
    }

    private static func firstString(_ raw: [String: Any], keys: [String]) -> String? {
        for key in keys {
            if let value = raw[key] as? String, !value.isEmpty {
                return value
            }
        }
        return nil
    }

    /// 白名单过滤单条凭据：仅保留非公开元数据，显式排除私钥字段。
    ///
    /// 纯函数（不触碰文件 / 系统库），便于独立单测核对私钥不落明文 JSON。
    static func whitelistedRecord(_ raw: [String: Any]) -> [String: Any] {
        var out: [String: Any] = [:]
        for (canonical, aliases) in passkeyStringKeyAliases {
            if let value = firstString(raw, keys: aliases), !value.isEmpty {
                out[canonical] = value
            }
        }
        if let signCount = raw["signCount"] ?? raw["sign_count"] {
            out["signCount"] = signCount
        }
        if let transports = raw["transports"] as? [String] {
            out["transports"] = transports
        }
        // 显式排除：privateKeyCoseOrPkcs8 / private_key_cose_or_pkcs8 不进入 `out`。
        return out
    }

    // MARK: - Keychain 主密钥

    /// 保存（新增或更新）32 字节受设备保护的 VaultKey。
    ///
    /// 载荷格式与 iOS / SharedCore 对齐：JSON 信封 `{"key": <base64 字符串>}`，
    /// 扩展侧 `loadVaultKeyB64()` 按同一信封解码（并兼容 32B 原始字节回退）。
    ///
    /// - Parameters:
    ///   - base64Key: 标准 base64 编码的 32 字节 VaultKey。
    ///   - accessGroup: Keychain 访问组；空 / nil 时不写 `kSecAttrAccessGroup`。
    /// - Throws: 解码失败、长度不符或 Keychain 底层失败。
    func storeDeviceProtectedVaultKey(base64Key: String, accessGroup: String?) throws {
        let trimmed = base64Key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let data = Data(base64Encoded: trimmed, options: .ignoreUnknownCharacters) else {
            throw AutofillBridgeError.keyDecodingFailed
        }
        guard data.count == Self.vaultKeyByteCount else {
            throw AutofillBridgeError.invalidKeySize(data.count)
        }

        let body: Data
        do {
            body = try JSONSerialization.data(withJSONObject: ["key": trimmed])
        } catch {
            throw AutofillBridgeError.indexEncodingFailed
        }

        let query = baseQuery(accessGroup: accessGroup)
        let updateAttributes: [String: Any] = [
            kSecValueData as String: body,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]

        var status = SecItemUpdate(query as CFDictionary, updateAttributes as CFDictionary)
        if status == errSecItemNotFound {
            var addAttributes = query
            addAttributes[kSecValueData as String] = body
            addAttributes[kSecAttrAccessible as String] =
                kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(addAttributes as CFDictionary, nil)
        }

        guard status == errSecSuccess else {
            throw AutofillBridgeError.keychainFailure(status, Self.keychainMessage(for: status))
        }
    }

    /// 删除原生侧保存的 VaultKey；项不存在视为成功（幂等）。
    func clearNativeVaultKey() throws {
        let status = SecItemDelete(baseQuery(accessGroup: nil) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw AutofillBridgeError.keychainFailure(status, Self.keychainMessage(for: status))
        }
    }

    // MARK: - 状态查询

    /// 聚合原生自动填充能力与共享容器状态。
    ///
    /// 返回键同时覆盖 Dart `NativeAutofillStatus` 约定字段与 macOS 扩展字段：
    /// `credentialProviderEnabled` / `autofillEnabled` / `appGroupAvailable` /
    /// `fallbackNeeded` / `accessibilityTrusted` / `autoTypeHotKeyRegistered` /
    /// `isSelfSignedAdhoc` / `reason`。
    func currentStatus() -> [String: Any] {
        let resolution = resolveContainer()
        let trusted = AXIsProcessTrusted()
        let adhoc = detectIsSelfSignedAdhoc()

        return [
            "credentialProviderEnabled": false,
            "autofillEnabled": trusted,
            "appGroupAvailable": resolution.isShared,
            "fallbackNeeded": !resolution.isShared || !trusted,
            "accessibilityTrusted": trusted,
            "autoTypeHotKeyRegistered": hotKeyRegistered,
            "isSelfSignedAdhoc": adhoc as Any,
            "reason": resolution.reason as Any,
        ]
    }

    /// 记录全局热键是否已注册（由外部 AutoTypeService 回写）。
    func setAutoTypeHotKeyRegistered(_ registered: Bool) {
        hotKeyRegistered = registered
    }

    // MARK: - 系统设置

    /// 打开系统自动填充 / 密码设置页；依次回退到安全性偏好设置、系统设置首页。
    /// - Returns: 是否成功打开任一页面。
    @discardableResult
    func openAutoFillSystemSettings() -> Bool {
        let candidates = [
            "x-apple.systempreferences:com.apple.Passwords-Settings.extension",
            "x-apple.systempreferences:com.apple.preference.security",
            "x-apple.systempreferences:",
        ]
        for raw in candidates {
            guard let url = URL(string: raw) else { continue }
            if NSWorkspace.shared.open(url) {
                return true
            }
        }
        return false
    }

    /// 请求 macOS 辅助功能权限：触发系统授权弹窗，并打开「辅助功能」设置列表供勾选。
    func requestAccessibilityPermission() -> Bool {
        AutoTypeService.requestAccessibilityPermission()
        if AXIsProcessTrusted() {
            return true
        }
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") else {
            return false
        }
        return NSWorkspace.shared.open(url)
    }

    // MARK: - 自动类型触发

    /// 触发 macOS 全局自动类型。优先调用注入闭包；未注入时广播通知，供 AutoTypeService
    /// 订阅，避免本文件直接引用外部未落盘类型。
    ///
    /// - Parameter entryId: vault 内条目 ID。
    /// - Returns: 闭包已处理返回闭包结果；通知广播成功返回 true。
    @discardableResult
    func triggerMacAutoType(entryId: String) -> Bool {
        if let onTriggerAutoType {
            return onTriggerAutoType(entryId)
        }
        NotificationCenter.default.post(
            name: Self.autoTypeNotificationName,
            object: nil,
            userInfo: [Self.autoTypeEntryIdUserInfoKey: entryId]
        )
        return true
    }

    // MARK: - 私有辅助

    private func degraded(reason: String) -> AutofillContainerResolution {
        let fallbackURL = fallbackDirectory()
        try? fileManager.createDirectory(at: fallbackURL, withIntermediateDirectories: true)
        return AutofillContainerResolution(url: fallbackURL, isShared: false, reason: reason)
    }

    private func fallbackDirectory() -> URL {
        let appSupport: URL
        if let url = try? fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ) {
            appSupport = url
        } else {
            appSupport = fileManager.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        }
        return appSupport.appendingPathComponent(Self.fallbackDirectoryName, isDirectory: true)
    }

    /// 校验容器目录可用：已存在为目录且可写，或可新建且可写。
    private func containerUsable(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            return isDirectory.boolValue && fileManager.isWritableFile(atPath: url.path)
        }
        do {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            return fileManager.isWritableFile(atPath: url.path)
        } catch {
            return false
        }
    }

    /// 读取当前进程 entitlements，判断是否包含指定 App Group。
    ///
    /// 说明：`containerURL(forSecurityApplicationGroupIdentifier:)` 在 macOS 上对未授权
    /// group 也会返回路径（目录实际不存在 / 不可用），不能作为共享可用的依据；
    /// 必须以进程自身的 entitlement 为准。
    private func processHasEntitlement(groupID: String) -> Bool {
        guard let task = SecTaskCreateFromSelf(kCFAllocatorDefault) else { return false }
        var error: Unmanaged<CFError>?
        let value = SecTaskCopyValueForEntitlement(
            task,
            Self.appGroupsEntitlementKey as CFString,
            &error
        )
        defer { error?.release() }
        guard let groups = value as? [String] else { return false }
        return groups.contains(groupID)
    }

    /// 临时文件 + 原子替换写入；目标不存在时回退为移动临时文件。
    private func atomicWrite(data: Data, to target: URL) throws {
        let directory = target.deletingLastPathComponent()
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        let temporary = directory.appendingPathComponent(
            "\(target.lastPathComponent).tmp-\(UUID().uuidString)"
        )
        try data.write(to: temporary, options: [.atomic])

        do {
            _ = try fileManager.replaceItemAt(target, withItemAt: temporary)
        } catch {
            if fileManager.fileExists(atPath: target.path) {
                try fileManager.removeItem(at: target)
            }
            try fileManager.moveItem(at: temporary, to: target)
        }
    }

    private func baseQuery(accessGroup: String?) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: Self.keychainService,
            kSecAttrAccount as String: Self.keychainAccount,
        ]
        // accessGroup 为 nil / 空串时绝不写 kSecAttrAccessGroup。
        if let accessGroup = accessGroup?
            .trimmingCharacters(in: .whitespacesAndNewlines), !accessGroup.isEmpty {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    /// 尽力判断当前是否为自签 / ad-hoc 签名；无法判定时返回 nil（不臆测）。
    private func detectIsSelfSignedAdhoc() -> Bool? {
        guard let executableURL = Bundle.main.executableURL else { return nil }

        var staticCode: SecStaticCode?
        let flags = SecCSFlags(rawValue: 0)
        guard SecStaticCodeCreateWithPath(
            executableURL as CFURL,
            flags,
            &staticCode
        ) == errSecSuccess, let code = staticCode else { return nil }

        var information: CFDictionary?
        guard SecCodeCopySigningInformation(code, flags, &information) == errSecSuccess,
              let dict = information as? [String: Any] else { return nil }

        let certificates = dict[kSecCodeInfoCertificates as String] as? [Any]
        return certificates?.isEmpty ?? true
    }

    private static func keychainMessage(for status: OSStatus) -> String {
        SecCopyErrorMessageString(status, nil) as String? ?? "未知钥匙串错误"
    }
}

// MARK: - Flutter MethodChannel 桥接（仅 FlutterMacOS 可用时编译）

#if canImport(FlutterMacOS)
import FlutterMacOS

/// Dart ↔ 原生 MethodChannel 桥接；实际逻辑全部委托给 `AutofillBridgeCore`。
final class AutofillNativeBridge: NSObject {

    static var onSetAutoTypeEnabled: ((Bool) -> Bool)?

    private let core: AutofillBridgeCore
    private var channel: FlutterMethodChannel?

    init(core: AutofillBridgeCore = .shared) {
        self.core = core
        super.init()
    }

    var bridgeCore: AutofillBridgeCore { core }

    var bridgeChannel: FlutterMethodChannel? { channel }

    /// 绑定 MethodChannel 到指定 binary messenger。
    func register(with messenger: FlutterBinaryMessenger) {
        let channel = FlutterMethodChannel(
            name: AutofillBridgeCore.channelName,
            binaryMessenger: messenger
        )
        self.channel = channel
        channel.setMethodCallHandler { [weak self] call, result in
            self?.handle(call: call, result: result)
        }
    }

    // MARK: - 方法分发

    private func handle(call: FlutterMethodCall, result: @escaping FlutterResult) {
        let arguments = call.arguments as? [String: Any]

        switch call.method {
        case "syncMinimalIndexToNative":
            let entries = (arguments?["entries"] as? [[String: Any]]) ?? []
            let groupIdentifier = (arguments?["groupIdentifier"] as? String)
                ?? (arguments?["appGroupIdentifier"] as? String)
                ?? (arguments?["groupId"] as? String)
            do {
                let summary = try core.syncMinimalIndex(
                    entries: entries,
                    vaultBytesBase64: arguments?["vaultBytesBase64"] as? String,
                    vaultPath: arguments?["vaultPath"] as? String,
                    groupIdentifier: groupIdentifier
                )
                result([
                    "appGroupAvailable": summary.appGroupAvailable,
                    "fallbackNeeded": summary.fallbackNeeded,
                    "containerPath": summary.containerPath,
                    "vaultCopied": summary.vaultCopied,
                    "reason": summary.reason ?? NSNull(),
                ])
            } catch {
                handleError(error, result: result)
            }

        case "storeDeviceProtectedVaultKey":
            guard let key = arguments?["key"] as? String else {
                result(FlutterError(
                    code: "invalid_arguments",
                    message: "缺少 `key`（base64 编码的 32 字节 VaultKey）。",
                    details: nil
                ))
                return
            }
            do {
                try core.storeDeviceProtectedVaultKey(
                    base64Key: key,
                    accessGroup: arguments?["accessGroup"] as? String
                )
                result(true)
            } catch {
                handleError(error, result: result)
            }

        case "clearNativeVaultKey":
            do {
                try core.clearNativeVaultKey()
                result(true)
            } catch {
                handleError(error, result: result)
            }

        case "getNativeAutofillStatus":
            result(core.currentStatus())

        case "openAutoFillSystemSettings":
            result(core.openAutoFillSystemSettings())

        case "requestAccessibilityPermission":
            core.requestAccessibilityPermission()
            result(nil)

        case "registerHotkey":
            UserDefaults.standard.set(true, forKey: "pinevault.autoTypeHotkeyEnabled")
            notifyAutoTypeHotKeyConfigChanged()
            result(["ok": true])

        case "unregisterHotkey":
            UserDefaults.standard.set(false, forKey: "pinevault.autoTypeHotkeyEnabled")
            notifyAutoTypeHotKeyConfigChanged()
            result(["ok": true])

        case "getAutoTypeHotkeyEnabled":
            result(["enabled": UserDefaults.standard.bool(forKey: "pinevault.autoTypeHotkeyEnabled")])

        case "getAutoTypeHotKeySettings":
            result(autoTypeCurrentHotKeySettings())

        case "pickAutoTypeHotKey":
            let target = (arguments?["target"] as? String) ?? "main"
            presentHotKeyRecorder(target: target) { response in
                DispatchQueue.main.async { result(response) }
            }

        case "registerTotpHotkey":
            result(["ok": setTotpHotKeyEnabled(true)])

        case "unregisterTotpHotkey":
            result(["ok": setTotpHotKeyEnabled(false)])

        case "triggerMacAutoType":
            let entryId = (arguments?["entryId"] as? String) ?? ""
            result(core.triggerMacAutoType(entryId: entryId))

        case "syncPasskeyCredentialsToPlatform":
            let credentials = (arguments?["credentials"] as? [[String: Any]]) ?? []
            do {
                let summary = try core.syncPasskeyCredentials(credentials)
                result(summary)
            } catch {
                handleError(error, result: result)
            }

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func handleError(_ error: Error, result: FlutterResult) {
        let code: String
        if let bridgeError = error as? AutofillBridgeError {
            switch bridgeError {
            case .keyDecodingFailed:
                code = "key_decoding_failed"
            case .invalidKeySize:
                code = "invalid_key_size"
            case .keychainFailure:
                code = "keychain_failure"
            case .indexEncodingFailed:
                code = "index_encoding_failed"
            case .vaultReadFailed:
                code = "vault_read_failed"
            case .containerWriteFailed:
                code = "container_write_failed"
            }
        } else {
            code = "autofill_bridge_failure"
        }
        result(FlutterError(
            code: code,
            message: error.localizedDescription,
            details: nil
        ))
    }
}

#endif
