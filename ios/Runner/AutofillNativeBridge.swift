//
//  AutofillNativeBridge.swift
//  PineVault Runner
//
//  主 App 与自动填充 / 凭据提供程序扩展之间的原生桥接。
//
//  架构与安全约定：
//  * MethodChannel 名称与 Dart 侧 `NativeAutofillBridge.channelName` 对齐：
//    `app.pinevault.client/autofill_bridge`。
//  * 本文件分两层：
//    - 纯 Swift 核心：不依赖 Flutter 模块，可在无 Flutter.framework 的独立
//      `swiftc -typecheck` 环境下编译；供 AppDelegate 在解锁 / 同步完成后直接调用
//      `publishUnlockedVault(vaultFileURL:vaultKeyData:minimalIndex:)`。
//    - Flutter 注册层：`#if canImport(Flutter)` 条件包裹，仅在工程链接 Flutter
//      时编译 `register(with:)` 与方法分发。
//  * 共享容器：group ID 绝不硬编码。优先级为 Info.plist 键
//    `PineVaultAppGroupIdentifier` → 环境变量 `PINEVAULT_APP_GROUP_IDENTIFIER`
//    → 初始化参数；占位符未替换（`$(...)`）或为空时视为未配置。App Group entitlement
//    不可用时降级到本 App 私有 Application Support 目录，并在返回结果中如实标注
//    `appGroupAvailable=false` / `fallbackNeeded=true`。
//  * 最小索引 / passkey 公开元数据只写非敏感字段；密码、TOTP 密钥、Passkey 私钥
//    绝不写入共享明文 JSON。受设备保护的 VaultKey 存 Keychain，可访问性固定为
//    `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`，不随 iCloud 同步、不迁移
//    到其它设备。
//

import Foundation
import Security

#if canImport(UIKit)
import UIKit
#endif

#if canImport(Flutter)
import Flutter
#endif

// MARK: - 常量

public enum AutofillBridgeConstants {
    /// MethodChannel 名称（与 Dart `NativeAutofillBridge.channelName` 一致）。
    public static let channelName = "app.pinevault.client/autofill_bridge"

    /// Info.plist 中 App Group 标识的键名。
    public static let appGroupInfoDictionaryKey = "PineVaultAppGroupIdentifier"

    /// 环境变量中 App Group 标识的键名。
    public static let appGroupEnvironmentKey = "PINEVAULT_APP_GROUP_IDENTIFIER"

    /// 最小索引文件名（非敏感元数据，供扩展匹配 / 展示）。
    public static let minimalIndexFileName = "minimal-index.json"

    /// 加密凭据库文件名（复制到共享容器后供扩展读取）。
    public static let vaultFileName = "vault.pvlt"

    /// vault 位置元数据文件名（非机密）。
    public static let vaultLocationFileName = "vault-location.json"

    /// passkey 公开元数据文件名（不含私钥）。
    public static let passkeyCredentialsFileName = "passkey-credentials.json"

    /// App Group 不可用时的私有降级目录名（位于 Application Support 下）。
    /// 与扩展侧降级目录同名（PineVaultSharedFallback），避免两侧心智 / 路径不一致。
    public static let fallbackDirectoryName = "PineVaultSharedFallback"

    /// 默认 Keychain 服务名（与扩展侧 `AutoFillConstants.keychainService` 对齐）。
    public static let defaultKeychainService = "app.pinevault.shared.vault-key"

    /// 默认 Keychain 账户标识。
    public static let defaultKeychainAccount = "default"

    /// 进程 entitlement 中声明 App Group 的键。
    static let appGroupsEntitlementKey = "com.apple.security.application-groups"
}

// MARK: - 容器解析结果

/// 共享 / 降级容器的解析结果。
public struct AutofillContainerResolution: Equatable, Sendable {
    /// 实际使用的目录 URL。
    public let url: URL
    /// 是否为真正的 App Group 共享容器；false 表示已降级到私有 fallback 目录。
    public let isShared: Bool
    /// 降级原因；共享成功时为 nil。
    public let reason: String?
    /// 解析出的 App Group 标识；未配置为 nil。
    public let groupIdentifier: String?
}

// MARK: - 桥接错误

public enum AutofillBridgeError: Error, Equatable, Sendable {
    /// Keychain 底层 Security.framework 返回非成功状态。
    case osStatus(OSStatus, String)
    /// 传入的 VaultKey 载荷不是合法 base64。
    case invalidKeyPayload
    /// JSON 序列化失败。
    case encodingFailed(String)
    /// 共享 / 私有目录均不可用。
    case storageUnavailable(String)
}

extension AutofillBridgeError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .osStatus(let status, let message):
            return "Keychain 操作失败（OSStatus \(status)）：\(message)"
        case .invalidKeyPayload:
            return "VaultKey 载荷不是合法的 base64 字符串。"
        case .encodingFailed(let message):
            return "JSON 编码失败：\(message)"
        case .storageUnavailable(let message):
            return "存储目录不可用：\(message)"
        }
    }
}

// MARK: - 原生桥接

/// 主 App 侧自动填充原生桥接。
///
/// 纯 Swift 核心方法不引用任何 Flutter 类型；Flutter 注册入口由
/// `#if canImport(Flutter)` 条件编译提供。
public final class AutofillNativeBridge: @unchecked Sendable {

    /// MethodChannel 名称。
    public static let channelName = AutofillBridgeConstants.channelName

    private let explicitGroupIdentifier: String?
    private let accessGroup: String?
    private let keychainService: String
    private let keychainAccount: String
    private let fileManager: FileManager

    /// - Parameters:
    ///   - groupIdentifier: App Group 标识（初始化参数，优先级最低）；nil 时依次读
    ///     Info.plist 键与环境变量。
    ///   - accessGroup: Keychain 访问组（`kSecAttrAccessGroup`）；nil / 空串时不写
    ///     该属性，本类不内置任何 Team ID。
    ///   - keychainService: Keychain 项服务名（`kSecAttrService`）。
    ///   - keychainAccount: Keychain 账户标识（`kSecAttrAccount`）。
    ///   - fileManager: 注入的 FileManager，便于测试替换。
    public init(
        groupIdentifier: String? = nil,
        accessGroup: String? = nil,
        keychainService: String = AutofillBridgeConstants.defaultKeychainService,
        keychainAccount: String = AutofillBridgeConstants.defaultKeychainAccount,
        fileManager: FileManager = .default
    ) {
        self.explicitGroupIdentifier = groupIdentifier
        self.accessGroup = accessGroup
        self.keychainService = keychainService
        self.keychainAccount = keychainAccount
        self.fileManager = fileManager
    }

    // MARK: - 容器解析

    /// 当前生效的 App Group 标识：Info.plist 键 → 环境变量 → 初始化参数；
    /// 占位符（`$(...)`）或空串均视为未配置。
    public var resolvedGroupIdentifier: String? {
        if let info = Bundle.main.object(
            forInfoDictionaryKey: AutofillBridgeConstants.appGroupInfoDictionaryKey
        ) as? String, let trimmed = Self.nonPlaceholder(info) {
            return trimmed
        }
        if let env = ProcessInfo.processInfo.environment[
            AutofillBridgeConstants.appGroupEnvironmentKey
        ], let trimmed = Self.nonPlaceholder(env) {
            return trimmed
        }
        if let explicit = explicitGroupIdentifier, let trimmed = Self.nonPlaceholder(explicit) {
            return trimmed
        }
        return nil
    }

    /// 解析共享容器：仅当进程确实持有对应 App Group entitlement、且容器目录可用时
    /// 才判定为共享；否则降级到私有 Application Support 目录并如实标注。
    public func resolveContainer() -> AutofillContainerResolution {
        guard let groupID = resolvedGroupIdentifier else {
            return degraded(
                groupID: nil,
                reason: "未配置 App Group 标识符（Info.plist 键 "
                    + "\(AutofillBridgeConstants.appGroupInfoDictionaryKey)、环境变量 "
                    + "\(AutofillBridgeConstants.appGroupEnvironmentKey) 与初始化参数均缺失），"
                    + "已降级到私有目录。"
            )
        }

        let entitled = processHasEntitlement(groupID: groupID)
        let sharedURL = fileManager.containerURL(
            forSecurityApplicationGroupIdentifier: groupID
        )

        if entitled, let sharedURL, containerUsable(sharedURL) {
            return AutofillContainerResolution(
                url: sharedURL,
                isShared: true,
                reason: nil,
                groupIdentifier: groupID
            )
        }

        let reason: String
        if !entitled {
            reason = "当前进程未持有 App Group entitlement（"
                + "\(AutofillBridgeConstants.appGroupsEntitlementKey) 未包含 \(groupID)；"
                + "常见于自签 / 无 entitlement 构建），已降级到私有目录。"
        } else {
            reason = "App Group 容器不可用（containerURL 返回 nil 或目录不可创建 / 访问），"
                + "已降级到私有目录。"
        }
        return degraded(groupID: groupID, reason: reason)
    }

    // MARK: - 纯 Swift 核心：解锁后发布

    /// AppDelegate 在解锁 / 同步完成后直接调用：把最小索引、加密 vault 密文与
    /// 受设备保护的 VaultKey 发布到共享容器，供自动填充扩展读取。
    ///
    /// - Parameters:
    ///   - vaultFileURL: 加密凭据库文件的本地 URL；nil 表示本次不发布密文文件。
    ///   - vaultKeyData: 受设备保护的 VaultKey 原始字节；nil 表示本次不落 Keychain。
    ///   - minimalIndex: 最小索引条目列表（仅非敏感元数据）。
    @discardableResult
    public func publishUnlockedVault(
        vaultFileURL: URL?,
        vaultKeyData: Data?,
        minimalIndex: [[String: Any]]
    ) -> [String: Any] {
        let resolution = resolveContainer()
        let dir = resolution.url

        if !minimalIndex.isEmpty {
            let payload: [String: Any] = [
                "schemaVersion": 1,
                "entries": minimalIndex,
            ]
            try? writeJSONAtomically(
                payload,
                fileName: AutofillBridgeConstants.minimalIndexFileName,
                directory: dir
            )
        }

        if let vaultFileURL = vaultFileURL,
           let data = try? Data(contentsOf: vaultFileURL) {
            try? writeVaultData(data, directory: dir)
        }

        if let vaultKeyData = vaultKeyData {
            try? saveKeychain(keyBase64: vaultKeyData.base64EncodedString())
        }

        writeLocationMetadata(directory: dir, resolution: resolution)

        return statusDictionary(resolution: resolution)
    }

    // MARK: - 通道方法核心：最小索引 + vault 密文同步

    /// 把最小索引数组原子写入共享容器；可选把 Dart 传来的 vault 文件路径 /
    /// base64 密文复制到共享容器供扩展读取。
    ///
    /// - Parameters:
    ///   - entries: 最小索引条目（非敏感元数据）。
    ///   - vaultFileURL: 加密 vault 文件路径（可选，Dart 侧可能不下发）。
    ///   - vaultBytesBase64: 加密 vault 密文的 base64（可选，优先于文件路径）。
    @discardableResult
    public func syncMinimalIndex(
        entries: [[String: Any]],
        vaultFileURL: String?,
        vaultBytesBase64: String?
    ) -> [String: Any] {
        let resolution = resolveContainer()
        let dir = resolution.url

        let indexPayload: [String: Any] = [
            "schemaVersion": 1,
            "entries": entries,
        ]
        try? writeJSONAtomically(
            indexPayload,
            fileName: AutofillBridgeConstants.minimalIndexFileName,
            directory: dir
        )

        var vaultData: Data?
        if let b64 = vaultBytesBase64?.trimmingCharacters(in: .whitespacesAndNewlines),
           !b64.isEmpty,
           let data = Data(base64Encoded: b64) {
            vaultData = data
            try? writeVaultData(data, directory: dir)
        } else if let path = vaultFileURL?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !path.isEmpty {
            let source = URL(fileURLWithPath: path)
            if let data = try? Data(contentsOf: source) {
                vaultData = data
                try? writeVaultData(data, directory: dir)
            }
        }

        writeLocationMetadata(directory: dir, resolution: resolution)

        // App Group 容器在自签剥离权限时不可用，同步镜像到同一 Keychain service 供扩展回退读取。
        if let indexData = try? JSONSerialization.data(withJSONObject: indexPayload) {
            saveSharedBridgeBlob(account: "minimal-index", body: indexData)
        }
        if let vaultData {
            saveSharedBridgeBlob(account: "vault-blob", body: vaultData)
        }

        return statusDictionary(resolution: resolution)
    }

    private func saveSharedBridgeBlob(account: String, body: Data) {
        var query = baseKeychainQuery()
        query[kSecAttrAccount as String] = account
        let attributes: [String: Any] = [
            kSecValueData as String: body,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            query[kSecValueData as String] = body
            query[kSecAttrAccessible as String] =
                kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(query as CFDictionary, nil)
        }
    }

    // MARK: - Keychain：受设备保护的 VaultKey

    /// 将 base64 编码的 VaultKey 存入 Keychain。
    ///
    /// - Parameter base64Key: 标准 base64 编码的 VaultKey。
    /// - Throws: `AutofillBridgeError.invalidKeyPayload` base64 非法；
    ///   `AutofillBridgeError.osStatus` Keychain 操作失败。
    public func storeDeviceProtectedVaultKey(base64Key: String) throws {
        let trimmed = base64Key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Data(base64Encoded: trimmed) != nil else {
            throw AutofillBridgeError.invalidKeyPayload
        }
        try saveKeychain(keyBase64: trimmed)
    }

    /// 清除原生侧保存的受设备保护 VaultKey；项不存在视为成功（幂等）。
    public func clearNativeVaultKey() throws {
        let status = SecItemDelete(baseKeychainQuery() as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw AutofillBridgeError.osStatus(status, Self.keychainMessage(status))
        }
    }

    // MARK: - 原生自动填充状态

    /// 查询原生自动填充能力与共享容器状态。
    ///
    /// 返回字段：
    /// - `autofillEnabled`: 配置的自动填充开关（读 Info.plist `PineVaultAutofillEnabled`）。
    /// - `credentialProviderEnabled`: 凭据提供程序是否启用（iOS 无公开 API 查询，固定 false）。
    /// - `appGroupAvailable`: App Group 共享容器是否真实可用。
    /// - `fallbackNeeded`: 是否需要回退到应用内手动填充。
    /// - `isSimulator`: 是否运行在模拟器。
    /// - `selfSignNote`: 自签 / entitlement 缺失等降级原因说明。
    public func getNativeAutofillStatus() -> [String: Any] {
        let resolution = resolveContainer()
        return statusDictionary(resolution: resolution)
    }

    // MARK: - 系统设置

    /// 打开系统设置页。
    ///
    /// 说明：iOS 没有公开 URL scheme 可直达第三方 AutoFill / 凭据提供程序的开关页，
    /// `UIApplication.openSettingsURLString` 只能打开本 App 的设置页。用户需手动进入
    /// **设置 > 通用 > 自动填充与密码**（iOS 16+ 路径为 **设置 > 密码**），在列表中
    /// 手动勾选本应用对应的凭据提供程序 / 自动填充来源。
    public func openAutoFillSystemSettings() {
        #if canImport(UIKit) && os(iOS)
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url, options: [:], completionHandler: nil)
        #endif
    }

    // MARK: - Passkey 公开元数据同步

    /// 把 passkey 公开元数据同步到共享 JSON 供扩展使用。
    ///
    /// 安全约束：只白名单写入 `credentialId` / `rpId` / `userHandle` / `username` /
    /// `publicKeyCose` / `signCount` / `transports` / `createdAt`；
    /// `privateKeyCoseOrPkcs8`（私钥）绝不写入共享明文 JSON，由解锁会话按需写入
    /// Keychain 保护的加密 vault 或扩展内安全存储。
    public func syncPasskeyCredentials(_ credentials: [[String: Any]]) throws {
        let resolution = resolveContainer()
        let dir = resolution.url

        let whitelisted: [[String: Any]] = credentials.map { raw in
            var out: [String: Any] = [:]
            Self.copyIfString(raw, out: &out, key: "credentialId")
            Self.copyIfString(raw, out: &out, key: "rpId")
            Self.copyIfString(raw, out: &out, key: "userHandle")
            Self.copyIfString(raw, out: &out, key: "username")
            Self.copyIfString(raw, out: &out, key: "publicKeyCose")
            Self.copyIfString(raw, out: &out, key: "rpName")
            if let signCount = raw["signCount"] { out["signCount"] = signCount }
            if let transports = raw["transports"] as? [String] {
                out["transports"] = transports
            }
            Self.copyIfString(raw, out: &out, key: "createdAt")
            // 显式排除私钥字段：privateKeyCoseOrPkcs8 / private_key_cose_or_pkcs8。
            return out
        }

        let payload: [String: Any] = [
            "schemaVersion": 1,
            "credentials": whitelisted,
        ]
        try writeJSONAtomically(
            payload,
            fileName: AutofillBridgeConstants.passkeyCredentialsFileName,
            directory: dir
        )
        if let passkeyData = try? JSONSerialization.data(withJSONObject: payload) {
            saveSharedBridgeBlob(account: "passkey-credentials", body: passkeyData)
        }
    }

    // MARK: - Flutter 注册（条件编译：仅在链接 Flutter 时编译）

    #if canImport(Flutter)

    /// 向给定 binary messenger 注册 MethodChannel 处理器。
    ///
    /// 通道名：`app.pinevault.client/autofill_bridge`。
    public func register(with messenger: FlutterBinaryMessenger) {
        let channel = FlutterMethodChannel(
            name: Self.channelName,
            binaryMessenger: messenger
        )
        channel.setMethodCallHandler { [weak self] call, result in
            guard let self = self else {
                result(FlutterError(
                    code: "bridge-unavailable",
                    message: "AutofillNativeBridge 实例已释放",
                    details: nil
                ))
                return
            }
            self.dispatchFlutterCall(call: call, result: result)
        }
    }

    /// 方法分发：把 Flutter 通道调用转发到纯 Swift 核心方法。
    private func dispatchFlutterCall(
        call: FlutterMethodCall,
        result: @escaping FlutterResult
    ) {
        let args = call.arguments as? [String: Any] ?? [:]

        switch call.method {
        case "syncMinimalIndexToNative":
            let entries = (args["entries"] as? [[String: Any]]) ?? []
            let status = syncMinimalIndex(
                entries: entries,
                vaultFileURL: args["vaultFileURL"] as? String,
                vaultBytesBase64: args["vaultBytesBase64"] as? String
            )
            result(status)

        case "storeDeviceProtectedVaultKey":
            do {
                try storeDeviceProtectedVaultKey(base64Key: args["key"] as? String ?? "")
                result(nil)
            } catch {
                result(FlutterError(
                    code: "keychain-error",
                    message: error.localizedDescription,
                    details: nil
                ))
            }

        case "clearNativeVaultKey":
            do {
                try clearNativeVaultKey()
                result(nil)
            } catch {
                result(FlutterError(
                    code: "keychain-error",
                    message: error.localizedDescription,
                    details: nil
                ))
            }

        case "getNativeAutofillStatus":
            result(getNativeAutofillStatus())

        case "openAutoFillSystemSettings":
            openAutoFillSystemSettings()
            result(nil)

        case "syncPasskeyCredentialsToPlatform":
            let credentials = (args["credentials"] as? [[String: Any]]) ?? []
            do {
                try syncPasskeyCredentials(credentials)
                result(nil)
            } catch {
                result(FlutterError(
                    code: "passkey-sync-error",
                    message: error.localizedDescription,
                    details: nil
                ))
            }

        default:
            result(FlutterMethodNotImplemented)
        }
    }

    #endif

    // MARK: - 私有辅助（纯 Swift）

    private func statusDictionary(resolution: AutofillContainerResolution) -> [String: Any] {
        let info = Bundle.main.object(
            forInfoDictionaryKey: "PineVaultAutofillEnabled"
        )
        let autofillEnabled: Bool
        if let number = info as? NSNumber {
            autofillEnabled = number.boolValue
        } else if let bool = info as? Bool {
            autofillEnabled = bool
        } else {
            autofillEnabled = false
        }

        let selfSignNote: String = resolution.isShared
            ? ""
            : (resolution.reason ?? "App Group 不可用，已降级到私有目录；自动填充扩展无法跨进程读取。")

        return [
            "autofillEnabled": autofillEnabled,
            // iOS 无公开 API 查询凭据提供程序是否被系统启用，固定返回 false，
            // 由 Dart 侧按 fallbackNeeded / selfSignNote 决定回退策略。
            "credentialProviderEnabled": false,
            "appGroupAvailable": resolution.isShared,
            "fallbackNeeded": !resolution.isShared,
            "isSimulator": Self.runningOnSimulator,
            "selfSignNote": selfSignNote,
            "groupIdentifier": resolution.groupIdentifier ?? NSNull(),
            "sharedContainerPath": resolution.url.path,
        ]
    }

    private func degraded(groupID: String?, reason: String) -> AutofillContainerResolution {
        let fallbackURL = fallbackDirectoryURL()
        try? fileManager.createDirectory(at: fallbackURL, withIntermediateDirectories: true)
        return AutofillContainerResolution(
            url: fallbackURL,
            isShared: false,
            reason: reason,
            groupIdentifier: groupID
        )
    }

    private func fallbackDirectoryURL() -> URL {
        let appSupport: URL
        if let url = try? fileManager.url(
            for: .applicationSupportDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        ) {
            appSupport = url
        } else {
            appSupport = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        }
        return appSupport.appendingPathComponent(
            AutofillBridgeConstants.fallbackDirectoryName,
            isDirectory: true
        )
    }

    private func containerUsable(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        if fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) {
            return isDirectory.boolValue
        }
        do {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
            return true
        } catch {
            return false
        }
    }

    /// 读取当前进程 entitlements，判断是否包含指定 App Group。
    ///
    /// 说明：`SecTask` entitlement 查询 API 仅 macOS 导出；iOS 上不可用，退化为
    /// 以 `containerURL(forSecurityApplicationGroupIdentifier:)` 是否返回可用目录
    /// 作为授权依据（未授权的 group 在 iOS 上返回 nil）。
    private func processHasEntitlement(groupID: String) -> Bool {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(kCFAllocatorDefault) else { return false }
        var error: Unmanaged<CFError>?
        let value = SecTaskCopyValueForEntitlement(
            task,
            AutofillBridgeConstants.appGroupsEntitlementKey as CFString,
            &error
        )
        guard let groups = value as? [String] else { return false }
        return groups.contains(groupID)
        #else
        return true
        #endif
    }

    private func writeVaultData(_ data: Data, directory: URL) throws {
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent(AutofillBridgeConstants.vaultFileName)
        let temporary = directory.appendingPathComponent(
            "\(AutofillBridgeConstants.vaultFileName).tmp-\(UUID().uuidString)"
        )
        try data.write(to: temporary, options: Self.vaultWritingOptions())
        if fileManager.fileExists(atPath: target.path) {
            _ = try? fileManager.replaceItemAt(target, withItemAt: temporary)
        } else {
            try fileManager.moveItem(at: temporary, to: target)
        }
    }

    private func writeLocationMetadata(
        directory: URL,
        resolution: AutofillContainerResolution
    ) {
        let location: [String: Any] = [
            "vaultFileURL": directory
                .appendingPathComponent(AutofillBridgeConstants.vaultFileName)
                .path,
            "indexFileURL": directory
                .appendingPathComponent(AutofillBridgeConstants.minimalIndexFileName)
                .path,
            "containerIdentifier": resolution.groupIdentifier ?? NSNull(),
            "updatedAt": ISO8601DateFormatter().string(from: Date()),
        ]
        try? writeJSONAtomically(
            location,
            fileName: AutofillBridgeConstants.vaultLocationFileName,
            directory: directory
        )
    }

    /// 临时文件 + 原子替换写入 JSON；iOS 上叠加完整文件保护直到首次解锁。
    private func writeJSONAtomically(
        _ plist: Any,
        fileName: String,
        directory: URL
    ) throws {
        do {
            let data = try JSONSerialization.data(
                withJSONObject: plist,
                options: [.prettyPrinted, .sortedKeys]
            )
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            let target = directory.appendingPathComponent(fileName)
            let temporary = directory.appendingPathComponent(
                "\(fileName).tmp-\(UUID().uuidString)"
            )
            try data.write(to: temporary, options: Self.vaultWritingOptions())
            if fileManager.fileExists(atPath: target.path) {
                _ = try? fileManager.replaceItemAt(target, withItemAt: temporary)
            } else {
                try fileManager.moveItem(at: temporary, to: target)
            }
        } catch {
            throw AutofillBridgeError.encodingFailed(error.localizedDescription)
        }
    }

    private func saveKeychain(keyBase64: String) throws {
        let payload: [String: Any] = ["key": keyBase64]
        let body: Data
        do {
            body = try JSONSerialization.data(withJSONObject: payload)
        } catch {
            throw AutofillBridgeError.encodingFailed(error.localizedDescription)
        }

        let query = baseKeychainQuery()
        let attributes: [String: Any] = [
            kSecValueData as String: body,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]

        var status = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if status == errSecItemNotFound {
            var addAttributes = query
            addAttributes[kSecValueData as String] = body
            addAttributes[kSecAttrAccessible as String] =
                kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            status = SecItemAdd(addAttributes as CFDictionary, nil)
        }

        guard status == errSecSuccess else {
            throw AutofillBridgeError.osStatus(status, Self.keychainMessage(status))
        }
    }

    private func baseKeychainQuery() -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
        ]
        // accessGroup 为 nil / 空串时绝不写 kSecAttrAccessGroup。
        if let accessGroup, !accessGroup.isEmpty {
            query[kSecAttrAccessGroup as String] = accessGroup
        }
        return query
    }

    private static func copyIfString(
        _ raw: [String: Any],
        out: inout [String: Any],
        key: String
    ) {
        if let value = raw[key] as? String, !value.isEmpty {
            out[key] = value
        }
    }

    private static func nonPlaceholder(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        // 未替换的构建变量占位符，例如 $(APP_GROUP_IDENTIFIER)。
        if trimmed.hasPrefix("$("), trimmed.hasSuffix(")") { return nil }
        return trimmed
    }

    private static func vaultWritingOptions() -> Data.WritingOptions {
        #if os(iOS)
        return [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
        #else
        return [.atomic]
        #endif
    }

    private static var runningOnSimulator: Bool {
        #if targetEnvironment(simulator)
        return true
        #else
        return ProcessInfo.processInfo.environment["SIMULATOR_DEVICE_NAME"] != nil
        #endif
    }

    private static func keychainMessage(_ status: OSStatus) -> String {
        SecCopyErrorMessageString(status, nil) as String? ?? "未知钥匙串错误"
    }
}
