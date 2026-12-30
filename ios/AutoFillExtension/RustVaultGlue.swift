//
//  RustVaultGlue.swift
//  PineVault AutoFillExtension
//
//  扩展进程内的 Rust C ABI 胶水：把 `VaultBridge.resolve` 解密闭包与
//  `PasskeyBridge.sign` 签名闭包接到 `pinevault_core` 静态库。
//
//  安全与架构约定：
//  * 本文件不 import Flutter；扩展进程只链接 Rust 静态库 + 系统框架。
//  * 所有 Rust 返回的 `char*` 在 `defer` 中经 `pv_free_string` 释放，不跨作用域持有。
//  * 不在扩展内持久化明文密码 / TOTP 密钥 / Passkey 私钥；句柄在单次解析结束后关闭。
//  * Rust ABI 只提供“断言签名”，注册（生成新密钥对）尚未接入；注册分支显式抛错。
//
//  FFI 包络（与 native/pinevault_core/include/pinevault_core.h 对齐）：
//  * `pv_vault_unlock_with_key(bytes, len, keyB64)` -> {"ok":true,"handle":...,"vaultId":...}
//  * `pv_vault_get_item(handle, id)`              -> {"ok":true,"item":{...}}
//  * `pv_vault_passkey_assertion(handle, credId, hashB64, origin)` ->
//      {"ok":true,"assertion":{"credentialId":...,"authenticatorData":...,
//       "signature":...,"userHandle":...,"clientDataHash":...,"clientDataJson":...}}
//  各字节串在 Rust 侧为 base64url-no-pad。

import Foundation
import Security
import CryptoKit

#if canImport(PineVaultCoreC)
import PineVaultCoreC
#endif

// MARK: - 复用常量（与 CredentialProviderViewController 约定一致）

private enum GlueConstants {
    static let keychainService = "app.pinevault.shared.vault-key"
    static let keychainAccount = "default"
    static let vaultFileName = "vault.pvlt"
    static let minimalIndexFileName = "minimal-index.json"
    static let vaultLocationFileName = "vault-location.json"
}

// MARK: - 桥接错误

enum RustGlueError: Error, Equatable, Sendable {
    /// Rust 静态库未链接到当前目标。
    case coreUnavailable
    /// FFI 返回非 UTF-8 / 非法 JSON。
    case invalidEnvelope(String)
    /// Rust 侧返回失败，透传原因。
    case ffiFailure(String)
    /// 条目缺少解密所需字段。
    case missingField(String)
}

extension RustGlueError: LocalizedError {
    var errorDescription: String? {
        switch self {
        case .coreUnavailable:
            return "Rust 核心静态库未链接到扩展目标。"
        case .invalidEnvelope(let detail):
            return "FFI 响应包络解析失败：\(detail)"
        case .ffiFailure(let message):
            return "Rust 核心失败：\(message)"
        case .missingField(let name):
            return "条目缺少字段：\(name)"
        }
    }
}

// MARK: - base64url 解码

private extension Data {
    /// 解码 Rust 侧 base64url-no-pad 字节串（自动纠正字母表与填充）。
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

    /// 编码为 base64url-no-pad（与 Rust 侧存储的 `credentialId` 形态一致）。
    func base64URLEncodedString() -> String {
        var standard = base64EncodedString()
        standard = standard.replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
        if let equal = standard.lastIndex(of: "=") {
            standard.removeSubrange(equal...)
        }
        return standard
    }
}

// MARK: - 共享容器 / Keychain 最小读取（与控制器侧容错语义一致）

private enum GlueSharedStorage {

    private static var resolvedGroupIdentifier: String? {
        guard let raw = Bundle.main.object(
            forInfoDictionaryKey: "PineVaultAppGroupIdentifier"
        ) as? String else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !(trimmed.hasPrefix("$(") && trimmed.hasSuffix(")")) else { return nil }
        return trimmed
    }

    static func workingDirectoryURL() -> URL? {
        if let groupID = resolvedGroupIdentifier,
           let shared = FileManager.default.containerURL(
               forSecurityApplicationGroupIdentifier: groupID
           ) {
            return shared
        }
        return FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first?.appendingPathComponent("PineVaultSharedFallback", isDirectory: true)
    }

    /// 读取加密 vault 密文；失败抛 `.vaultDataUnavailable`。
    static func readVaultData() throws -> Data {
        guard let dir = workingDirectoryURL() else { throw VaultBridgeError.vaultDataUnavailable }

        let locationURL = dir.appendingPathComponent(GlueConstants.vaultLocationFileName)
        if let locationData = try? Data(contentsOf: locationURL),
           let location = try? JSONDecoder().decode(VaultLocationMeta.self, from: locationData),
           let vaultPath = location.vaultFileURL, !vaultPath.isEmpty {
            let vaultURL = URL(fileURLWithPath: vaultPath)
            if let data = try? Data(contentsOf: vaultURL) { return data }
        }

        let fallbackURL = dir.appendingPathComponent(GlueConstants.vaultFileName)
        guard let data = try? Data(contentsOf: fallbackURL) else {
            throw VaultBridgeError.vaultDataUnavailable
        }
        return data
    }

    /// 读取受设备保护的 VaultKey（标准 base64）；缺失返回 nil。
    static func loadVaultKeyB64() throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: GlueConstants.keychainService,
            kSecAttrAccount as String: GlueConstants.keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data else {
            throw VaultBridgeError.secureKeyUnavailable
        }
        struct Payload: Decodable { let key: Data }
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        return payload.key.base64EncodedString()
    }

    private struct VaultLocationMeta: Decodable {
        let vaultFileURL: String?
    }
}

// MARK: - FFI 执行器

private enum RustFFI {

    private static func run(_ call: () -> UnsafeMutablePointer<CChar>?) throws -> String {
        guard let ptr = call() else {
            throw RustGlueError.ffiFailure("null FFI response")
        }
        defer { pv_free_string(ptr) }
        guard let text = String(validatingUTF8: UnsafePointer(ptr)) else {
            throw RustGlueError.invalidEnvelope("non-UTF8 response")
        }
        return text
    }

    private static func decodeEnvelope(_ text: String) throws -> [String: Any] {
        guard let data = text.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw RustGlueError.invalidEnvelope("response is not a JSON object")
        }
        guard object["ok"] as? Bool == true else {
            let message = object["error"] as? String ?? "unknown FFI error"
            throw RustGlueError.ffiFailure(message)
        }
        return object
    }

    private static func withBytes<T>(_ data: Data, _ body: (UnsafePointer<UInt8>?, Int) throws -> T) rethrows -> T {
        try data.withUnsafeBytes { raw in
            let pointer = raw.bindMemory(to: UInt8.self).baseAddress
            return try body(pointer, raw.count)
        }
    }

    private static func withCString<T>(_ string: String, _ body: (UnsafePointer<CChar>?) throws -> T) rethrows -> T {
        let bytes = string.utf8CString
        return try bytes.withUnsafeBufferPointer { buffer in
            try body(buffer.baseAddress)
        }
    }

    /// 用 VaultKey 解锁信封，返回 Rust 注册表句柄。
    static func unlockWithKey(vaultData: Data, vaultKeyB64: String) throws -> String {
        #if canImport(PineVaultCoreC)
        let text = try withBytes(vaultData) { bytes, len in
            try withCString(vaultKeyB64) { keyPtr in
                try run { pv_vault_unlock_with_key(bytes, len, keyPtr) }
            }
        }
        let envelope = try decodeEnvelope(text)
        guard let handle = envelope["handle"] as? String, !handle.isEmpty else {
            throw RustGlueError.invalidEnvelope("unlock_with_key 缺少 handle")
        }
        return handle
        #else
        throw RustGlueError.coreUnavailable
        #endif
    }

    /// 按条目 ID 取完整条目（原始 JSON 对象）。
    static func getItem(handle: String, entryID: String) throws -> [String: Any] {
        #if canImport(PineVaultCoreC)
        let text = try withCString(handle) { handlePtr in
            try withCString(entryID) { idPtr in
                try run { pv_vault_get_item(handlePtr, idPtr) }
            }
        }
        let envelope = try decodeEnvelope(text)
        guard let item = envelope["item"] as? [String: Any] else {
            throw RustGlueError.invalidEnvelope("get_item 缺少 item")
        }
        return item
        #else
        throw RustGlueError.coreUnavailable
        #endif
    }

    /// Passkey 断言签名；返回解码后的签名 / 凭证 ID 与 authenticatorData。
    static func passkeyAssertion(
        handle: String,
        credentialID: Data,
        clientDataHash: Data,
        origin: String
    ) throws -> PasskeyAssertionDecoded {
        #if canImport(PineVaultCoreC)
        // 库内 credentialId 为 base64url-no-pad，与 Rust 侧字符串匹配需用同一形态。
        let credentialIDString = credentialID.base64URLEncodedString()
        let hashB64 = clientDataHash.base64EncodedString()
        let text = try withCString(handle) { handlePtr in
            try withCString(credentialIDString) { credPtr in
                try withCString(hashB64) { hashPtr in
                    try withCString(origin) { originPtr in
                        try run {
                            pv_vault_passkey_assertion(handlePtr, credPtr, hashPtr, originPtr)
                        }
                    }
                }
            }
        }
        let envelope = try decodeEnvelope(text)
        guard let assertion = envelope["assertion"] as? [String: Any] else {
            throw RustGlueError.invalidEnvelope("assertion 缺少 assertion")
        }
        guard let signatureB64 = assertion["signature"] as? String,
              let signature = Data(base64URLEncoded: signatureB64),
              let credentialIDB64 = assertion["credentialId"] as? String,
              let credentialIDOut = Data(base64URLEncoded: credentialIDB64) else {
            throw RustGlueError.invalidEnvelope("assertion 字节串 base64 解码失败")
        }
        let authenticatorData: Data
        if let authB64 = assertion["authenticatorData"] as? String,
           let decoded = Data(base64URLEncoded: authB64) {
            authenticatorData = decoded
        } else {
            authenticatorData = Data()
        }
        let userHandle = (assertion["userHandle"] as? String).flatMap { Data(base64URLEncoded: $0) }
        return PasskeyAssertionDecoded(
            credentialID: credentialIDOut,
            authenticatorData: authenticatorData,
            signatureDER: signature,
            userHandle: userHandle
        )
        #else
        throw RustGlueError.coreUnavailable
        #endif
    }

    static func close(handle: String) {
        #if canImport(PineVaultCoreC)
        let bytes = handle.utf8CString
        bytes.withUnsafeBufferPointer { buffer in
            guard let ptr = buffer.baseAddress else { return }
            pv_close_handle(ptr)
        }
        #endif
    }
}

/// 解码后的断言材料。
struct PasskeyAssertionDecoded: Sendable {
    let credentialID: Data
    let authenticatorData: Data
    let signatureDER: Data
    let userHandle: Data?
}

// MARK: - TOTP（RFC 6238，纯 Swift / CryptoKit）

enum TOTPGenerator {

    /// 生成当前时间戳对应的一次性验证码。
    static func code(
        secretBase32: String,
        algorithm: String,
        digits: Int,
        period: Int,
        timestamp: Date = Date()
    ) -> String? {
        guard let key = decodeBase32(secretBase32) else { return nil }
        let step = period > 0 ? period : 30
        let counter = UInt64(timestamp.timeIntervalSince1970 / Double(step))

        var counterBytes = Data()
        withUnsafeBytes(of: counter.bigEndian) { buffer in
            counterBytes.append(contentsOf: buffer)
        }

        let hmac: Data
        switch algorithm.lowercased() {
        case "sha256":
            hmac = Data(HMAC<SHA256>.authenticationCode(for: counterBytes, using: SymmetricKey(data: key)))
        case "sha512":
            hmac = Data(HMAC<SHA512>.authenticationCode(for: counterBytes, using: SymmetricKey(data: key)))
        default:
            hmac = Data(HMAC<Insecure.SHA1>.authenticationCode(for: counterBytes, using: SymmetricKey(data: key)))
        }

        // 动态截断（RFC 4226 §5.3）。
        let hmacBytes = [UInt8](hmac)
        let offset = Int(hmacBytes[hmacBytes.count - 1] & 0x0F)
        let mask = UInt32(hmacBytes[offset]) << 24
            | UInt32(hmacBytes[offset + 1]) << 16
            | UInt32(hmacBytes[offset + 2]) << 8
            | UInt32(hmacBytes[offset + 3])
        let truncated = mask & 0x7FFFFFFF
        let digitCount = (6...8).contains(digits) ? digits : 6
        let code = String(truncated % pow10(digitCount))
        return String(repeating: "0", count: max(0, digitCount - code.count)) + code
    }

    private static func pow10(_ n: Int) -> UInt32 {
        var result: UInt32 = 1
        for _ in 0..<n { result *= 10 }
        return result
    }

    /// RFC 4648 base32 解码（大写 A-Z / 2-7，容忍小写与填充、空白）。
    private static func decodeBase32(_ string: String) -> Data? {
        let alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ234567"
        var bits = 0
        var value: UInt32 = 0
        var output = Data()

        for character in string.uppercased() {
            guard let index = alphabet.firstIndex(of: character) else {
                if character == "=" { continue }
                continue
            }
            value = (value << 5) | UInt32(alphabet.distance(from: alphabet.startIndex, to: index))
            bits += 5
            if bits >= 8 {
                output.append(UInt8((value >> (bits - 8)) & 0xFF))
                bits -= 8
            }
        }
        return output.isEmpty ? nil : output
    }
}

// MARK: - 条目字段解析

private struct VaultItemFields {
    let username: String
    let password: String
    let oneTimeCode: String?
}

private func parseItem(_ item: [String: Any]) -> VaultItemFields {
    let username = (item["username"] as? String) ?? ""
    let password = (item["password"] as? String) ?? ""

    var oneTimeCode: String?
    if let totp = item["totp"] as? [String: Any] {
        if let secret = totp["secret"] as? String, !secret.isEmpty {
            let algorithm = (totp["algorithm"] as? String) ?? "sha1"
            let digits = (totp["digits"] as? Int) ?? 6
            let period = (totp["period"] as? Int) ?? 30
            oneTimeCode = TOTPGenerator.code(
                secretBase32: secret,
                algorithm: algorithm,
                digits: digits,
                period: period
            )
        }
    }

    return VaultItemFields(
        username: username,
        password: password,
        oneTimeCode: oneTimeCode
    )
}

// MARK: - 闭包装配

enum RustVaultGlue {

    /// 是否已经接线（幂等）。
    private static var wired = false

    /// 装配 `VaultBridge.resolve` 与 `PasskeyBridge.sign`。
    /// 由控制器在初始化阶段调用；重复调用安全。
    static func wire() {
        guard !wired else { return }
        wired = true

        VaultBridge.resolve = { entryID, vaultData, vaultKeyB64 in
            let handle: String
            do {
                handle = try RustFFI.unlockWithKey(vaultData: vaultData, vaultKeyB64: vaultKeyB64)
            } catch {
                throw mapToBridgeError(error)
            }
            defer { RustFFI.close(handle: handle) }

            let item: [String: Any]
            do {
                item = try RustFFI.getItem(handle: handle, entryID: entryID)
            } catch {
                throw mapToBridgeError(error)
            }

            let fields = parseItem(item)
            if fields.password.isEmpty {
                throw VaultBridgeError.credentialNotFound
            }
            return BridgeCredentialResult(
                user: fields.username,
                password: fields.password,
                oneTimeCode: fields.oneTimeCode
            )
        }

        PasskeyBridge.sign = { input in
            // Rust ABI 仅提供断言；注册密钥生成尚未接入。
            guard input.mode == .assertion else {
                throw PasskeyCoordinatorError.signerFailed(
                    "Passkey 注册（生成新密钥对）尚未接入 Rust C ABI。"
                )
            }

            // 断言流程需要重新打开 vault：读取共享密文与受设备保护的 VaultKey。
            let vaultData: Data
            let vaultKeyB64: String
            do {
                vaultData = try GlueSharedStorage.readVaultData()
                guard let keyB64 = try GlueSharedStorage.loadVaultKeyB64() else {
                    throw VaultBridgeError.secureKeyUnavailable
                }
                vaultKeyB64 = keyB64
            } catch {
                throw mapToBridgeError(error)
            }

            let handle: String
            do {
                handle = try RustFFI.unlockWithKey(vaultData: vaultData, vaultKeyB64: vaultKeyB64)
            } catch {
                throw mapToBridgeError(error)
            }
            defer { RustFFI.close(handle: handle) }

            let origin = input.relyingPartyIdentifier.lowercased().hasPrefix("http")
                ? input.relyingPartyIdentifier
                : "https://\(input.relyingPartyIdentifier)"

            // 优先用请求携带的 credentialID；缺失时回退 recordIdentifier 在 Rust 侧定位。
            let credentialID: Data
            if let explicit = input.credentialID, !explicit.isEmpty {
                credentialID = explicit
            } else if let recordID = input.recordIdentifier,
                      let item = try? RustFFI.getItem(handle: handle, entryID: recordID),
                      let credID = (item["passkeys"] as? [[String: Any]])?.first?["credentialId"] as? String,
                      let decoded = Data(base64URLEncoded: credID) {
                credentialID = decoded
            } else {
                throw PasskeyCoordinatorError.signerFailed("断言缺少可定位的凭证 ID。")
            }

            do {
                let decoded = try RustFFI.passkeyAssertion(
                    handle: handle,
                    credentialID: credentialID,
                    clientDataHash: input.clientDataHash,
                    origin: origin
                )
                return PasskeySigningOutput(
                    signatureDER: decoded.signatureDER,
                    publicKeyX: nil,
                    publicKeyY: nil,
                    credentialID: decoded.credentialID,
                    privateKeyMaterial: nil,
                    signCount: input.signCount
                )
            } catch {
                throw mapToBridgeError(error)
            }
        }
    }
}

private func mapToBridgeError(_ error: Error) -> VaultBridgeError {
    if let bridge = error as? VaultBridgeError { return bridge }
    if let glue = error as? RustGlueError {
        switch glue {
        case .coreUnavailable, .invalidEnvelope, .ffiFailure, .missingField:
            return .decryptionUnavailable
        }
    }
    return .decryptionUnavailable
}
