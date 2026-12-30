//
//  RustVaultCryptoBridge.swift
//  PineVault ExtensionBridge
//
// Swift ↔ Rust C ABI bridge over the `pinevault_core` static library.
//
// 编译约定：
//  * `#if canImport(PineVaultCoreC)`：Rust C 头文件经 `include/module.modulemap`
//    暴露为 Clang 模块 `PineVaultCoreC`；未链接静态库的目标会走降级分支。
//  * `#if canImport(SharedCore)`：可用 SharedCore 的 `VaultCryptoBackend`
//    协议与模型；本文件在 ExtensionBridge 侧条件实现协议适配层。
//
// 安全约定：
//  * 所有 C 返回的 `char*` 都在 `defer` 中通过 `pv_free_string` 释放，不跨作用域持有；
//  * 入参统一按 UTF-8 编码，出参先做 UTF-8 校验再解析；
//  * FFI 调用在私有串行 DispatchQueue 上执行，避免阻塞主线程；
//  * FFI 包络统一为 `{"ok": true, ...}` / `{"ok": false, "error": "..."}`，
//    领域字段解析为对应的 Codable 模型。
//

import Foundation

#if canImport(PineVaultCoreC)
import PineVaultCoreC
#endif

#if canImport(SharedCore)
import SharedCore
#endif

#if canImport(CryptoKit)
import CryptoKit
#endif

// MARK: - 桥接错误

/// 桥接层错误：未接入 Rust C 模块、FFI 包络解析失败或底层返回失败。
public enum PVBridgeError: Error, Sendable, Equatable {
    /// 当前编译目标未链接 PineVaultCoreC（Rust 静态库）。
    case coreUnavailable
    /// FFI 返回的字符串不是合法 UTF-8。
    case invalidUTF8
    /// FFI 包络不是合法 JSON 或缺少领域字段。
    case invalidEnvelope(String)
    /// 底层 FFI 返回失败，附带 Rust 侧诊断信息。
    case ffiFailure(String)
}

extension PVBridgeError: LocalizedError {
    public var errorDescription: String? {
        switch self {
        case .coreUnavailable:
            return "Rust 核心静态库未链接到当前目标。"
        case .invalidUTF8:
            return "FFI 返回的字符串不是合法 UTF-8。"
        case .invalidEnvelope(let detail):
            return "FFI 响应包络解析失败：\(detail)"
        case .ffiFailure(let message):
            return "Rust 核心失败：\(message)"
        }
    }
}

// MARK: - 任意 JSON 值（Codable）

/// 轻量任意 JSON 值，用于保留 FFI 响应中尚未强类型化的字段（如完整条目 `item`）。
public enum PVJSONValue: Codable, Sendable, Equatable {
    case null
    case bool(Bool)
    case number(Double)
    case string(String)
    case array([PVJSONValue])
    case object([String: PVJSONValue])

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            self = .bool(bool)
        } else if let number = try? container.decode(Double.self) {
            self = .number(number)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([PVJSONValue].self) {
            self = .array(array)
        } else {
            self = .object(try container.decode([String: PVJSONValue].self))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null:
            try container.encodeNil()
        case .bool(let value):
            try container.encode(value)
        case .number(let value):
            try container.encode(value)
        case .string(let value):
            try container.encode(value)
        case .array(let value):
            try container.encode(value)
        case .object(let value):
            try container.encode(value)
        }
    }
}

// MARK: - 领域模型

/// 解锁结果：Rust 注册表内的不透明句柄与仓库标识。
public struct PVUnlockResult: Sendable, Equatable {
    public let handle: String
    public let vaultId: String
}

/// `pv_vault_list_entries` 返回的条目摘要（仅非机密字段）。
public struct PVEntrySummary: Codable, Sendable, Equatable {
    public let id: String
    public let title: String
    public let username: String
    public let groupId: String
    public let type: String
    public let favorite: Bool
    public let urls: [String]

    public init(
        id: String,
        title: String,
        username: String,
        groupId: String,
        type: String,
        favorite: Bool,
        urls: [String]
    ) {
        self.id = id
        self.title = title
        self.username = username
        self.groupId = groupId
        self.type = type
        self.favorite = favorite
        self.urls = urls
    }

    private enum CodingKeys: String, CodingKey {
        case id
        case title
        case username
        case groupId
        case type
        case favorite
        case urls
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(String.self, forKey: .id)) ?? ""
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        username = (try? c.decodeIfPresent(String.self, forKey: .username)) ?? ""
        groupId = (try? c.decodeIfPresent(String.self, forKey: .groupId)) ?? "default"
        type = (try? c.decodeIfPresent(String.self, forKey: .type)) ?? "login"
        favorite = (try? c.decodeIfPresent(Bool.self, forKey: .favorite)) ?? false
        urls = (try? c.decodeIfPresent([String].self, forKey: .urls)) ?? []
    }
}

/// Passkey assertion 响应（字段对齐 Rust `PasskeyAssertion`，camelCase）。
/// 各字节串均为 base64url-no-pad。
public struct PVPasskeyAssertion: Codable, Sendable, Equatable {
    public let credentialId: String
    public let authenticatorData: String
    public let signature: String
    public let userHandle: String?
    public let clientDataHash: String
    public let clientDataJson: String?

    public init(
        credentialId: String,
        authenticatorData: String,
        signature: String,
        userHandle: String?,
        clientDataHash: String,
        clientDataJson: String?
    ) {
        self.credentialId = credentialId
        self.authenticatorData = authenticatorData
        self.signature = signature
        self.userHandle = userHandle
        self.clientDataHash = clientDataHash
        self.clientDataJson = clientDataJson
    }

    private enum CodingKeys: String, CodingKey {
        case credentialId
        case authenticatorData
        case signature
        case userHandle
        case clientDataHash
        case clientDataJson
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        credentialId = (try? c.decodeIfPresent(String.self, forKey: .credentialId)) ?? ""
        authenticatorData = (try? c.decodeIfPresent(String.self, forKey: .authenticatorData)) ?? ""
        signature = (try? c.decodeIfPresent(String.self, forKey: .signature)) ?? ""
        userHandle = try? c.decodeIfPresent(String.self, forKey: .userHandle)
        clientDataHash = (try? c.decodeIfPresent(String.self, forKey: .clientDataHash)) ?? ""
        clientDataJson = try? c.decodeIfPresent(String.self, forKey: .clientDataJson)
    }
}

/// `pv_crypto_self_test` 报告。
public struct PVSelfTestReport: Codable, Sendable, Equatable {
    public let argon2Deterministic: Bool?
    public let xchachaRoundTrip: Bool?
    public let vectors: String?

    private enum CodingKeys: String, CodingKey {
        case argon2Deterministic
        case xchachaRoundTrip
        case vectors
    }
}

// MARK: - FFI 包络解码

/// 与 Rust 侧 `{"ok": true, ...}` / `{"ok": false, "error": "..."}` 对齐的包络。
private struct PVEnvelope: Decodable {
    let ok: Bool
    let error: String?
    let handle: String?
    let vaultId: String?
    let entries: [PVEntrySummary]?
    let item: PVJSONValue?
    let assertion: PVPasskeyAssertion?
    let report: PVSelfTestReport?

    private enum CodingKeys: String, CodingKey {
        case ok
        case error
        case handle
        case vaultId
        case entries
        case item
        case assertion
        case report
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        ok = (try? c.decodeIfPresent(Bool.self, forKey: .ok)) ?? false
        error = try? c.decodeIfPresent(String.self, forKey: .error)
        handle = try? c.decodeIfPresent(String.self, forKey: .handle)
        vaultId = try? c.decodeIfPresent(String.self, forKey: .vaultId)
        entries = try? c.decodeIfPresent([PVEntrySummary].self, forKey: .entries)
        item = try? c.decodeIfPresent(PVJSONValue.self, forKey: .item)
        assertion = try? c.decodeIfPresent(PVPasskeyAssertion.self, forKey: .assertion)
        report = try? c.decodeIfPresent(PVSelfTestReport.self, forKey: .report)
    }
}

private extension JSONDecoder {
    static let pv: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .useDefaultKeys
        return decoder
    }()
}

private extension JSONEncoder {
    static let pv: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()
}

// MARK: - base64url 辅助

private extension Data {
    /// 解码 base64url-no-pad（Rust 侧 assertion 字段形态），自动纠正字母表与填充。
    init?(base64URLEncoded string: String) {
        var normalized = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = normalized.count % 4
        if remainder > 0 {
            normalized.append(String(repeating: "=", count: 4 - remainder))
        }
        self.init(base64Encoded: normalized)
    }
}

// MARK: - 桥接主体

/// Rust `pinevault_core` 静态库的 Swift 桥接。
///
/// 所有公开方法线程安全：FFI 调用统一在私有串行队列上执行；同步方法会在
/// 该队列上 barrier 执行，异步方法经 `queue.async` 派发后续体返回。
public final class RustVaultCryptoBridge: Sendable {

    private let queue = DispatchQueue(
        label: "com.pinevault.rustCryptoBridge",
        qos: .userInitiated
    )

    public init() {}

    /// 当前编译目标是否链接了 PineVaultCoreC 模块。
    public static var isCoreAvailable: Bool {
        #if canImport(PineVaultCoreC)
        return true
        #else
        return false
        #endif
    }

    // MARK: 内部 FFI 执行器

    /// 在私有队列上同步执行一段 FFI 工作，结果回传调用方。
    private func perform<T>(_ work: () throws -> T) throws -> T {
        var box: Result<T, Error>?
        queue.sync {
            box = Result(catching: work)
        }
        return try box!.get()
    }

    private static func requireCoreAvailable() throws {
        #if canImport(PineVaultCoreC)
        #else
        throw PVBridgeError.coreUnavailable
        #endif
    }

    /// 执行一个返回 Rust 分配 `char*` 的 FFI 函数；转成校验过 UTF-8 的字符串后释放指针。
    private func runFFI(_ call: () -> UnsafeMutablePointer<CChar>?) throws -> String {
        guard let ptr = call() else {
            throw PVBridgeError.ffiFailure("null FFI response")
        }
        defer { pv_free_string(ptr) }
        guard let text = String(validatingUTF8: UnsafePointer(ptr)) else {
            throw PVBridgeError.invalidUTF8
        }
        return text
    }

    private func decodeEnvelope(_ text: String) throws -> PVEnvelope {
        guard let data = text.data(using: .utf8) else {
            throw PVBridgeError.invalidUTF8
        }
        do {
            return try JSONDecoder.pv.decode(PVEnvelope.self, from: data)
        } catch {
            throw PVBridgeError.invalidEnvelope("\(error)")
        }
    }

    private func unwrap(_ envelope: PVEnvelope) throws {
        guard envelope.ok else {
            throw PVBridgeError.ffiFailure(envelope.error ?? "unknown FFI error")
        }
    }

    // MARK: 字节 / C 字符串作用域

    private func withVaultBytes<T>(
        _ data: Data,
        _ body: (UnsafePointer<UInt8>?, Int) throws -> T
    ) rethrows -> T {
        try data.withUnsafeBytes { raw in
            let pointer = raw.bindMemory(to: UInt8.self).baseAddress
            return try body(pointer, raw.count)
        }
    }

    private func withCString<T>(
        _ string: String,
        _ body: (UnsafePointer<CChar>?) throws -> T
    ) rethrows -> T {
        let bytes = string.utf8CString
        return try bytes.withUnsafeBufferPointer { buffer in
            try body(buffer.baseAddress)
        }
    }

    // MARK: 解锁

    /// 用主密码解锁 `.pvlt` 信封。
    public func unlock(password: String, vaultData: Data) throws -> PVUnlockResult {
        try rawUnlock(password: password, vaultData: vaultData)
    }

    /// 底层主密码解锁（供公开方法与 SharedCore 协议适配共用，避免重载歧义）。
    private func rawUnlock(password: String, vaultData: Data) throws -> PVUnlockResult {
        try perform {
            try Self.requireCoreAvailable()
            let text = try withVaultBytes(vaultData) { bytes, len in
                try withCString(password) { passwordPtr in
                    #if canImport(PineVaultCoreC)
                    let pointer = pv_vault_unlock(bytes, len, passwordPtr)
                    return try runFFI { pointer }
                    #else
                    throw PVBridgeError.coreUnavailable
                    #endif
                }
            }
            let envelope = try decodeEnvelope(text)
            try unwrap(envelope)
            guard let handle = envelope.handle, let vaultId = envelope.vaultId else {
                throw PVBridgeError.invalidEnvelope("unlock 响应缺少 handle / vaultId")
            }
            return PVUnlockResult(handle: handle, vaultId: vaultId)
        }
    }

    /// 用 32 字节 VaultKey 直接解锁信封（不跑密码 KDF）。
    public func unlockWithKey(vaultKey: Data, vaultData: Data) throws -> PVUnlockResult {
        try rawUnlockWithKey(vaultKey: vaultKey, vaultData: vaultData)
    }

    /// 底层 VaultKey 解锁（供公开方法与协议适配共用）。
    private func rawUnlockWithKey(vaultKey: Data, vaultData: Data) throws -> PVUnlockResult {
        try perform {
            try Self.requireCoreAvailable()
            let keyB64 = vaultKey.base64EncodedString()
            let text = try withVaultBytes(vaultData) { bytes, len in
                try withCString(keyB64) { keyPtr in
                    #if canImport(PineVaultCoreC)
                    let pointer = pv_vault_unlock_with_key(bytes, len, keyPtr)
                    return try runFFI { pointer }
                    #else
                    throw PVBridgeError.coreUnavailable
                    #endif
                }
            }
            let envelope = try decodeEnvelope(text)
            try unwrap(envelope)
            guard let handle = envelope.handle, let vaultId = envelope.vaultId else {
                throw PVBridgeError.invalidEnvelope("unlock_with_key 响应缺少 handle / vaultId")
            }
            return PVUnlockResult(handle: handle, vaultId: vaultId)
        }
    }

    // MARK: 条目读取

    /// 列出句柄下的条目摘要；`query` 为空 / nil 时返回全部。
    public func listEntries(handle: String, query: String? = nil) throws -> [PVEntrySummary] {
        try perform {
            try Self.requireCoreAvailable()
            let normalized = query.flatMap { $0.isEmpty ? nil : $0 }
            let text = try withCString(handle) { handlePtr in
                #if canImport(PineVaultCoreC)
                guard let normalized else {
                    let pointer = pv_vault_list_entries(handlePtr, nil)
                    return try runFFI { pointer }
                }
                return try withCString(normalized) { queryPtr in
                    let pointer = pv_vault_list_entries(handlePtr, queryPtr)
                    return try runFFI { pointer }
                }
                #else
                throw PVBridgeError.coreUnavailable
                #endif
            }
            let envelope = try decodeEnvelope(text)
            try unwrap(envelope)
            return envelope.entries ?? []
        }
    }

    /// 按 ID 读取完整条目，返回原始条目 JSON（供上层解码为具体模型）。
    public func itemJSON(byID id: String, handle: String) throws -> Data {
        try perform {
            try Self.requireCoreAvailable()
            let text = try withCString(handle) { handlePtr in
                try withCString(id) { idPtr in
                    #if canImport(PineVaultCoreC)
                    let pointer = pv_vault_get_item(handlePtr, idPtr)
                    return try runFFI { pointer }
                    #else
                    throw PVBridgeError.coreUnavailable
                    #endif
                }
            }
            let envelope = try decodeEnvelope(text)
            try unwrap(envelope)
            guard let item = envelope.item else {
                throw PVBridgeError.invalidEnvelope("get_item 响应缺少 item")
            }
            return try JSONEncoder.pv.encode(item)
        }
    }

    // MARK: Passkey

    /// 对匹配 `credentialID` 的凭证生成 ES256 断言。
    ///
    /// - Parameters:
    ///   - clientDataHash: 32 字节 SHA-256 clientDataHash（非 clientDataJSON 原文）。
    ///   - origin: 依赖方来源，如 `https://example.com`。
    public func passkeyAssertion(
        handle: String,
        credentialID: String,
        clientDataHash: Data,
        origin: String
    ) throws -> PVPasskeyAssertion {
        try perform {
            try Self.requireCoreAvailable()
            let hashB64 = clientDataHash.base64EncodedString()
            let text = try withCString(handle) { handlePtr in
                try withCString(credentialID) { credentialPtr in
                    try withCString(hashB64) { hashPtr in
                        try withCString(origin) { originPtr in
                            #if canImport(PineVaultCoreC)
                            let pointer = pv_vault_passkey_assertion(
                                handlePtr, credentialPtr, hashPtr, originPtr
                            )
                            return try runFFI { pointer }
                            #else
                            throw PVBridgeError.coreUnavailable
                            #endif
                        }
                    }
                }
            }
            let envelope = try decodeEnvelope(text)
            try unwrap(envelope)
            guard let assertion = envelope.assertion else {
                throw PVBridgeError.invalidEnvelope("assertion 响应缺少 assertion")
            }
            return assertion
        }
    }

    // MARK: 自检 / 句柄生命周期

    /// 运行密码学核心自检；`requestJSON` 为 nil / 空串时使用内置往返向量。
    public func cryptoSelfTest(requestJSON: String? = nil) throws -> PVSelfTestReport {
        try perform {
            try Self.requireCoreAvailable()
            let text = try {
                let normalized = requestJSON.flatMap { $0.isEmpty ? nil : $0 }
                #if canImport(PineVaultCoreC)
                guard let normalized else {
                    let pointer = pv_crypto_self_test(nil)
                    return try runFFI { pointer }
                }
                return try withCString(normalized) { requestPtr in
                    let pointer = pv_crypto_self_test(requestPtr)
                    return try runFFI { pointer }
                }
                #else
                throw PVBridgeError.coreUnavailable
                #endif
            }()
            let envelope = try decodeEnvelope(text)
            try unwrap(envelope)
            guard let report = envelope.report else {
                throw PVBridgeError.invalidEnvelope("self_test 响应缺少 report")
            }
            return report
        }
    }

    /// 关闭解锁句柄，释放 Rust 注册表内的密钥与仓库 JSON；重复调用安全无副作用。
    public func close(handle: String) {
        closeHandle(handle)
    }

    /// 底层句柄关闭（供公开方法与协议适配共用）。
    private func closeHandle(_ handleID: String) {
        queue.async {
            #if canImport(PineVaultCoreC)
            let bytes = handleID.utf8CString
            bytes.withUnsafeBufferPointer { buffer in
                guard let pointer = buffer.baseAddress else { return }
                pv_close_handle(pointer)
            }
            #else
            // 无核心模块时无句柄可释放。
            #endif
        }
    }

    // MARK: 异步变体

    /// 异步版：主密码解锁。
    public func unlockAsync(password: String, vaultData: Data) async throws -> PVUnlockResult {
        try await Self.resume(on: queue) { try self.unlock(password: password, vaultData: vaultData) }
    }

    /// 异步版：VaultKey 解锁。
    public func unlockWithKeyAsync(vaultKey: Data, vaultData: Data) async throws -> PVUnlockResult {
        try await Self.resume(on: queue) { try self.unlockWithKey(vaultKey: vaultKey, vaultData: vaultData) }
    }

    /// 异步版：条目摘要列表。
    public func listEntriesAsync(handle: String, query: String? = nil) async throws -> [PVEntrySummary] {
        try await Self.resume(on: queue) { try self.listEntries(handle: handle, query: query) }
    }

    /// 异步版：完整条目 JSON。
    public func itemJSONAsync(byID id: String, handle: String) async throws -> Data {
        try await Self.resume(on: queue) { try self.itemJSON(byID: id, handle: handle) }
    }

    /// 异步版：Passkey 断言。
    public func passkeyAssertionAsync(
        handle: String,
        credentialID: String,
        clientDataHash: Data,
        origin: String
    ) async throws -> PVPasskeyAssertion {
        try await Self.resume(on: queue) {
            try self.passkeyAssertion(
                handle: handle,
                credentialID: credentialID,
                clientDataHash: clientDataHash,
                origin: origin
            )
        }
    }

    /// 异步版：密码学自检。
    public func cryptoSelfTestAsync(requestJSON: String? = nil) async throws -> PVSelfTestReport {
        try await Self.resume(on: queue) { try self.cryptoSelfTest(requestJSON: requestJSON) }
    }

    private static func resume<T>(
        on queue: DispatchQueue,
        _ work: @escaping () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result(catching: work))
            }
        }
    }
}

// MARK: - SharedCore 协议适配

#if canImport(SharedCore)
extension RustVaultCryptoBridge {

    /// 把桥接错误映射为 SharedCore 的 `VaultUnlockError`。
    private static func mapError(_ error: Error) -> VaultUnlockError {
        if let unlockError = error as? VaultUnlockError {
            return unlockError
        }
        if let bridgeError = error as? PVBridgeError {
            switch bridgeError {
            case .coreUnavailable:
                return .secureKeyUnavailable
            case .invalidUTF8:
                return .ffiFailure("core returned non-UTF8 response")
            case .invalidEnvelope(let detail):
                return .ffiFailure(detail)
            case .ffiFailure(let message):
                return mapFFIMessage(message)
            }
        }
        return .ffiFailure("\(error)")
    }

    private static func mapFFIMessage(_ message: String) -> VaultUnlockError {
        let lowercased = message.lowercased()
        if lowercased.contains("unknown handle") || lowercased.contains("locked") {
            return .locked
        }
        if lowercased.contains("password")
            || lowercased.contains("invalid key")
            || lowercased.contains("decryption failed") {
            return .invalidPassword
        }
        if lowercased.contains("format") || lowercased.contains("envelope") {
            return .invalidFormat
        }
        return .ffiFailure(message)
    }

    /// 从 authenticatorData 字节段解析 signCount（rpIdHash[32] ‖ flags[1] ‖ signCount[BE u32]）。
    private static func signCount(from authenticatorData: Data) -> Int {
        let bytes = [UInt8](authenticatorData)
        guard bytes.count >= 36 else { return 0 }
        let value = (UInt32(bytes[33]) << 24)
            | (UInt32(bytes[34]) << 16)
            | (UInt32(bytes[35]) << 8)
            | UInt32(bytes[36])
        return Int(value)
    }
}

extension RustVaultCryptoBridge: VaultCryptoBackend {

    public func unlock(
        password: String,
        vaultData: Data
    ) throws -> (handle: VaultBackendHandle, payload: VaultFilePayload) {
        do {
            let result = try rawUnlock(password: password, vaultData: vaultData)
            // 当前 FFI 仅回传 handle / vaultId，完整明文文档由 fullItem 按需取；
            // 这里以 vaultId 构造空载荷占位，条目不在解锁时整体拉回内存。
            let payload = VaultFilePayload(
                id: result.vaultId,
                schemaVersion: 1,
                createdAt: nil,
                updatedAt: nil,
                items: [],
                groups: [],
                tombstones: [],
                groupTombstones: [],
                groupOrderUpdatedAt: nil,
                webDav: nil
            )
            return (VaultBackendHandle(id: result.handle), payload)
        } catch {
            throw Self.mapError(error)
        }
    }

    public func unlockWithSecureKey(
        secureKey: Data,
        vaultData: Data
    ) throws -> (handle: VaultBackendHandle, payload: VaultFilePayload) {
        do {
            let result = try rawUnlockWithKey(vaultKey: secureKey, vaultData: vaultData)
            let payload = VaultFilePayload(
                id: result.vaultId,
                schemaVersion: 1,
                createdAt: nil,
                updatedAt: nil,
                items: [],
                groups: [],
                tombstones: [],
                groupTombstones: [],
                groupOrderUpdatedAt: nil,
                webDav: nil
            )
            return (VaultBackendHandle(id: result.handle), payload)
        } catch {
            throw Self.mapError(error)
        }
    }

    public func fullItem(byID id: String, handle: VaultBackendHandle) throws -> VaultItemModel {
        do {
            let data = try itemJSON(byID: id, handle: handle.id)
            return try JSONDecoder.pv.decode(VaultItemModel.self, from: data)
        } catch {
            throw Self.mapError(error)
        }
    }

    public func signPasskey(
        handle: VaultBackendHandle,
        request: PasskeySigningRequest
    ) throws -> PasskeySignatureResult {
        do {
            let clientDataHash: Data
            #if canImport(CryptoKit)
            if let clientDataJSON = request.clientDataJSON, !clientDataJSON.isEmpty {
                clientDataHash = Data(SHA256.hash(data: clientDataJSON))
            } else {
                clientDataHash = request.challenge
            }
            #else
            clientDataHash = request.challenge
            #endif

            // 协议层只给 rpId；FFI 要求 origin 形态，按标准 https 前缀拼接。
            let origin = request.rpId.lowercased().hasPrefix("http")
                ? request.rpId
                : "https://\(request.rpId)"

            let assertion = try passkeyAssertion(
                handle: handle.id,
                credentialID: request.credentialId,
                clientDataHash: clientDataHash,
                origin: origin
            )

            guard let authenticatorData = Data(base64URLEncoded: assertion.authenticatorData),
                  let signature = Data(base64URLEncoded: assertion.signature) else {
                throw PVBridgeError.invalidEnvelope("assertion 字节串 base64 解码失败")
            }

            let clientDataJSON = assertion.clientDataJson?
                .data(using: .utf8) ?? Data()

            return PasskeySignatureResult(
                credentialId: assertion.credentialId,
                authenticatorData: authenticatorData,
                clientDataJSON: clientDataJSON,
                signature: signature,
                signCount: Self.signCount(from: authenticatorData)
            )
        } catch {
            throw Self.mapError(error)
        }
    }

    public func close(handle: VaultBackendHandle) {
        closeHandle(handle.id)
    }
}
#endif
