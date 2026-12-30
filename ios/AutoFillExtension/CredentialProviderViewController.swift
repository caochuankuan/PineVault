//
//  CredentialProviderViewController.swift
//  PineVault AutoFill 凭据提供程序扩展
//
//  安全与架构约定：
//  * 本文件自包含：独立 `swiftc -typecheck` 阶段不依赖 SharedCore / Flutter 产物；
//    解密通过可注入闭包（C ABI / 协议桥接适配器）完成，真实 FFI 由宿主侧装配时接线。
//  * 不在扩展内持久化明文密码 / TOTP 密钥 / Passkey 私钥；最小索引仅携带非敏感元数据。
//  * UI 复用 `Views/AutoFillRootView.swift`（并行代理落盘的纯 SwiftUI 根视图）。
//
//  SDK 核实（iPhoneOS 27.3 SDK，AuthenticationServices）：
//  * iOS 17+ 委托方法：
//    - provideCredentialWithoutUserInteraction(for: any ASCredentialRequest)
//    - prepareInterfaceToProvideCredential(for: any ASCredentialRequest)
//    - prepareCredentialList(for: [ASCredentialServiceIdentifier])
//    - prepareCredentialList(for:requestParameters:)
//    - prepareOneTimeCodeCredentialList(for:)            (iOS 18+)
//    - prepareInterface(forPasskeyRegistration:)
//  * 回调：
//    - completeRequest(withSelectedCredential:completionHandler:)  -> ASPasswordCredential
//    - completeAssertionRequest(using:completionHandler:)          -> ASPasskeyAssertionCredential
//    - completeRegistrationRequest(using:completionHandler:)       -> ASPasskeyRegistrationCredential
//    - completeOneTimeCodeRequest(using:completionHandler:)        -> ASOneTimeCodeCredential (iOS 18+)
//  * 错误：NSError(domain: ASExtensionErrorDomain, code: ASExtensionError.Code.userInteractionRequired.rawValue)
//  * 注意：本 SDK 不存在独立的 `performAssertion(with:)` / `prepareInterface(forPasskeyAssertion:)`；
//    Passkey 断言走通用 `prepareInterfaceToProvideCredential(for:)` /
//    `provideCredentialWithoutUserInteraction(for:)`，请求类型为 ASPasskeyCredentialRequest。
//

import AuthenticationServices
import Foundation
import Security
import SwiftUI
import UIKit

// MARK: - 常量

enum AutoFillConstants {
    /// Keychain 中受设备保护的 VaultKey 项（与主 App / SharedCore 约定一致）。
    static let keychainService = "app.pinevault.shared.vault-key"
    static let keychainAccount = "default"

    static let minimalIndexFileName = "minimal-index.json"
    static let vaultFileName = "vault.pvlt"
    static let vaultLocationFileName = "vault-location.json"
    static let passkeyCredentialsFileName = "passkey-credentials.json"

    /// 读取 App Group 标识用的 Info.plist 键（与 SharedCore 约定一致）。
    static let appGroupInfoDictionaryKey = "PineVaultAppGroupIdentifier"
}

// MARK: - 最小索引模型（仅非敏感元数据，禁止携带机密字段）

/// 对应 Dart `MinimalIndexEntryPayload` / SharedCore `MinimalIndexEntry`。
struct MinimalIndexEntry: Codable, Equatable, Sendable {
    let id: String
    let title: String
    let username: String
    let domains: [String]
    let urls: [String]
    let packageNames: [String]
    let hasTotp: Bool
    let hasPasskey: Bool

    enum CodingKeys: String, CodingKey {
        case id, title, username, domains, urls, packageNames, hasTotp, hasPasskey
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = (try? c.decodeIfPresent(String.self, forKey: .id)) ?? ""
        title = (try? c.decodeIfPresent(String.self, forKey: .title)) ?? ""
        username = (try? c.decodeIfPresent(String.self, forKey: .username)) ?? ""
        domains = (try? c.decodeIfPresent([String].self, forKey: .domains)) ?? []
        urls = (try? c.decodeIfPresent([String].self, forKey: .urls)) ?? []
        packageNames = (try? c.decodeIfPresent([String].self, forKey: .packageNames)) ?? []
        hasTotp = (try? c.decodeIfPresent(Bool.self, forKey: .hasTotp)) ?? false
        hasPasskey = (try? c.decodeIfPresent(Bool.self, forKey: .hasPasskey)) ?? false
    }
}

/// 最小索引文件顶层结构：兼容 `{ "entries": [...] }` 与顶层数组两种写法。
private struct MinimalIndexIndex: Decodable {
    let entries: [MinimalIndexEntry]
}

// MARK: - 桥接错误

enum VaultBridgeError: Error, Equatable, Sendable {
    /// 共享容器 / 密文文件不可读。
    case vaultDataUnavailable
    /// 受设备保护的 VaultKey 缺失或读取失败。
    case secureKeyUnavailable
    /// 解密桥接尚未接线（FFI / 后端未注入）。
    case decryptionUnavailable
    /// 索引中找不到匹配条目。
    case credentialNotFound
    /// Passkey 签名尚未接线。
    case passkeyUnavailable
}

/// 解密桥接返回的凭据结果。
struct BridgeCredentialResult: Equatable, Sendable {
    let user: String
    let password: String
    /// 可选一次性验证码（TOTP）；OTP 请求流程下通过该值回填。
    let oneTimeCode: String?
}

/// 解密闭包：参数为 (条目 ID, vault 密文字节, VaultKey 标准 base64)，返回凭据结果。
/// 宿主侧（SharedCore 装配）在此闭包内完成 VaultKey 解锁与 C ABI 解密；
/// 独立类型检查阶段保持为 nil，默认适配器抛出 `.decryptionUnavailable`。
enum VaultBridge {
    static var resolve:
        (@Sendable (_ entryID: String, _ vaultData: Data, _ vaultKeyB64: String) throws -> BridgeCredentialResult)?
}

// MARK: - 共享容器与 Keychain 读取

enum SharedContainer {

    /// 解析 App Group 标识：优先 Info.plist 键；占位符未替换（`$(...)`）或空串时返回 nil。
    static func resolvedGroupIdentifier() -> String? {
        guard let info = Bundle.main.object(
            forInfoDictionaryKey: AutoFillConstants.appGroupInfoDictionaryKey
        ) as? String else { return nil }
        let trimmed = info.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !(trimmed.hasPrefix("$(") && trimmed.hasSuffix(")")) else { return nil }
        return trimmed
    }

    /// 共享容器 URL；App Group 不可用时返回 nil（由调用方决定降级目录）。
    static func sharedContainerURL() -> URL? {
        guard let groupID = resolvedGroupIdentifier(),
              let url = FileManager.default
                  .containerURL(forSecurityApplicationGroupIdentifier: groupID) else {
            return nil
        }
        return url
    }

    /// 降级到私有 Application Support 目录（仅用于容器不可用的兜底，不含跨进程共享语义）。
    static func fallbackDirectoryURL() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first?.appendingPathComponent("PineVaultSharedFallback", isDirectory: true)
    }

    static func resolveWorkingDirectory() -> URL? {
        if let shared = sharedContainerURL() { return shared }
        return fallbackDirectoryURL()
    }

    /// 读取最小索引条目列表；容器文件不可读时回退共享 Keychain 镜像。
    static func readMinimalEntries() -> [MinimalIndexEntry] {
        var data: Data?
        if let dir = resolveWorkingDirectory() {
            data = try? Data(contentsOf: dir.appendingPathComponent(AutoFillConstants.minimalIndexFileName))
        }
        if data == nil {
            data = readSharedBridgeBlob(account: "minimal-index")
        }
        guard let data else { return [] }

        if let index = try? JSONDecoder().decode(MinimalIndexIndex.self, from: data) {
            return index.entries
        }
        if let array = try? JSONDecoder().decode([MinimalIndexEntry].self, from: data) {
            return array
        }
        return []
    }

    /// 定位 vault 密文字节；优先 `vault-location.json` 记录的路径，回退容器根目录 `vault.pvlt` 与共享 Keychain。
    static func readVaultData() throws -> Data {
        if let dir = resolveWorkingDirectory() {
            let locationURL = dir.appendingPathComponent(AutoFillConstants.vaultLocationFileName)
            if let locationData = try? Data(contentsOf: locationURL),
               let location = try? JSONDecoder().decode(VaultLocationMetadata.self, from: locationData),
               let vaultPath = location.vaultFileURL, !vaultPath.isEmpty,
               let data = try? Data(contentsOf: URL(fileURLWithPath: vaultPath)) {
                return data
            }
            let fallbackURL = dir.appendingPathComponent(AutoFillConstants.vaultFileName)
            if let data = try? Data(contentsOf: fallbackURL) {
                return data
            }
        }
        if let mirrored = readSharedBridgeBlob(account: "vault-blob") {
            return mirrored
        }
        throw VaultBridgeError.vaultDataUnavailable
    }

    static func readPasskeyJSONData() -> Data? {
        if let dir = resolveWorkingDirectory(),
           let data = try? Data(contentsOf: dir.appendingPathComponent(AutoFillConstants.passkeyCredentialsFileName)) {
            return data
        }
        return readSharedBridgeBlob(account: "passkey-credentials")
    }

    private static func readSharedBridgeBlob(account: String) -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: AutoFillConstants.keychainService,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess else { return nil }
        return result as? Data
    }
}

/// `vault-location.json` 元数据（非机密）。
private struct VaultLocationMetadata: Decodable {
    let vaultFileURL: String?
    let indexFileURL: String?
    let containerIdentifier: String?
}

enum VaultKeyStore {

    /// 从 Keychain 读取受设备保护的 VaultKey（标准 base64）；项不存在返回 nil。
    /// 载荷 JSON：`{ "key": <base64 Data>, "location": {...} }`。
    static func loadVaultKeyB64() throws -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: AutoFillConstants.keychainService,
            kSecAttrAccount as String: AutoFillConstants.keychainAccount,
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
        do {
            let payload = try JSONDecoder().decode(Payload.self, from: data)
            return payload.key.base64EncodedString()
        } catch {
            throw VaultBridgeError.secureKeyUnavailable
        }
    }
}

// MARK: - 凭据提供程序视图控制器

class CredentialProviderViewController: ASCredentialProviderViewController {

    override init(nibName nibNameOrNil: String?, bundle nibBundleOrNil: Bundle?) {
        RustVaultGlue.wire()
        super.init(nibName: nibNameOrNil, bundle: nibBundleOrNil)
    }

    required init?(coder: NSCoder) {
        RustVaultGlue.wire()
        super.init(coder: coder)
    }

    // 进程内最近一次身份索引同步时间（5 秒节流，避免弹窗 / 列表重复写系统身份库）。
    private static var lastIdentitySyncDate: Date?
    private static let identitySyncThrottle: TimeInterval = 5

    private let identitySynchronizer = IdentityStoreSynchronizer()
    private var hostingController: UIHostingController<AutoFillRootView>?

    override func viewDidLoad() {
        super.viewDidLoad()
        triggerIdentityStoreSyncIfNeeded()
    }

    // MARK: - 身份索引同步（扩展激活时异步刷新系统身份库）

    /// 节流触发一次全量身份索引同步；5 秒内重复调用直接跳过。
    private func triggerIdentityStoreSyncIfNeeded() {
        if let last = Self.lastIdentitySyncDate,
           Date().timeIntervalSince(last) < Self.identitySyncThrottle {
            return
        }
        Self.lastIdentitySyncDate = Date()
        Task { [weak self] in
            await self?.syncIdentityStoreFromContainer()
        }
    }

    /// 读取容器内最小索引 + Passkey 公开元数据，全量替换到 `ASCredentialIdentityStore`。
    ///
    /// 容错：库未启用 / 容器不存在 / 读取或解析失败仅 NSLog 诊断，不抛未捕获异常、
    /// 不阻塞列表展示。
    private func syncIdentityStoreFromContainer() async {
        let records = Self.buildIdentitySyncRecords()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            identitySynchronizer.replaceAll(records: records) { outcome in
                switch outcome {
                case .success(let added, _, let total):
                    NSLog("[PineVault AutoFill] 身份索引同步完成：新增/覆盖 \(added)，总计 \(total)")
                case .failure(let failure):
                    NSLog("[PineVault AutoFill] 身份索引同步失败（已忽略，不阻塞填充）：\(failure)")
                }
                continuation.resume()
            }
        }
    }

    /// 由最小索引条目 + `passkey-credentials.json` 构造待同步身份记录（非机密元数据）。
    private static func buildIdentitySyncRecords() -> [IdentitySyncRecord] {
        let entries = SharedContainer.readMinimalEntries()
        var records: [IdentitySyncRecord] = []

        for entry in entries {
            let domains = OneTimeCodeIdentityPlanner.extractDomains(
                domains: entry.domains + entry.urls
            )
            for domain in domains {
                // 密码身份：用户名非空才物化。
                if !entry.username.isEmpty {
                    records.append(IdentitySyncRecord(
                        id: entry.id,
                        serviceIdentifier: domain,
                        isPasskey: false,
                        user: entry.username
                    ))
                }
                // OTC 身份：仅 hasTotp；label 优先标题，回退用户名。
                if entry.hasTotp {
                    let label = entry.title.isEmpty ? entry.username : entry.title
                    records.append(IdentitySyncRecord(
                        id: entry.id,
                        serviceIdentifier: domain,
                        isPasskey: false,
                        user: entry.username,
                        isOneTimeCode: true,
                        label: label
                    ))
                }
            }
        }

        records.append(contentsOf: readPasskeyIdentityRecords())
        return records
    }

    /// 读取并解析 `passkey-credentials.json` 为 Passkey 身份记录（不含私钥字段）。
    private static func readPasskeyIdentityRecords() -> [IdentitySyncRecord] {
        guard let data = SharedContainer.readPasskeyJSONData() else {
            return []
        }
        let entries: [[String: Any]]
        if let wrapped = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let credentials = wrapped["credentials"] as? [[String: Any]] {
            entries = credentials
        } else if let array = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
            entries = array
        } else {
            return []
        }
        return entries.compactMap(passkeyRecord(from:))
    }

    /// 解析单条 Passkey 字典；材料不足时返回 nil（容错跳过）。
    private static func passkeyRecord(from raw: [String: Any]) -> IdentitySyncRecord? {
        let credentialIDString = raw["credentialId"] as? String ?? ""
        let rpId = (raw["rpId"] as? String ?? "").lowercased()
        let username = raw["username"] as? String ?? ""
        guard let credentialID = Self.decodeBase64URL(credentialIDString),
              !credentialID.isEmpty, !rpId.isEmpty else { return nil }
        let userHandleString = raw["userHandle"] as? String
        let userHandle: Data?
        if let userHandleString, !userHandleString.isEmpty,
           let decoded = Self.decodeBase64URL(userHandleString) {
            userHandle = decoded
        } else {
            userHandle = username.isEmpty ? nil : Data(username.utf8)
        }
        return IdentitySyncRecord(
            id: credentialIDString,
            serviceIdentifier: rpId,
            isPasskey: true,
            user: username,
            credentialID: credentialID,
            userHandle: userHandle
        )
    }

    /// 解码 base64url-no-pad（兼容标准 base64 与缺失 / 多余填充）。
    private static func decodeBase64URL(_ string: String) -> Data? {
        var normalized = string
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let remainder = normalized.count % 4
        if remainder > 0 {
            normalized.append(String(repeating: "=", count: 4 - remainder))
        }
        return Data(base64Encoded: normalized, options: .ignoreUnknownCharacters)
    }

    // MARK: 错误构造

    private func cancelRequest(code: ASExtensionError.Code, message: String) {
        let error = NSError(
            domain: ASExtensionErrorDomain,
            code: code.rawValue,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
        extensionContext.cancelRequest(withError: error)
    }

    private func cancelUserInteractionRequired() {
        cancelRequest(
            code: .userInteractionRequired,
            message: "松匣密码库当前处于锁定状态，需要解锁后才能自动填充。"
        )
    }

    // MARK: 凭据解析（共享最小索引 + 桥接解密）

    /// 按身份匹配条目并通过桥接闭包解密；失败时抛出对应错误。
    private func resolveCredential(recordID: String?, host: String?, user: String?) throws -> BridgeCredentialResult {
        let entries = SharedContainer.readMinimalEntries()
        guard let entry = Self.matchedEntry(entries: entries, recordID: recordID, host: host, user: user) else {
            throw VaultBridgeError.credentialNotFound
        }

        let vaultData = try SharedContainer.readVaultData()
        guard let vaultKeyB64 = try VaultKeyStore.loadVaultKeyB64() else {
            throw VaultBridgeError.secureKeyUnavailable
        }
        guard let resolver = VaultBridge.resolve else {
            throw VaultBridgeError.decryptionUnavailable
        }
        return try resolver(entry.id, vaultData, vaultKeyB64)
    }

    private static func matchedEntry(
        entries: [MinimalIndexEntry],
        recordID: String?,
        host: String?,
        user: String?
    ) -> MinimalIndexEntry? {
        // 优先按记录标识（条目 ID）精确匹配；先剥离 planner 命名空间前缀与 `::domain` 后缀。
        let strippedID = recordID.flatMap { Self.entryID(fromRecordIdentifier: $0) }
        if let strippedID, !strippedID.isEmpty,
           let hit = entries.first(where: { $0.id == strippedID }) {
            return hit
        }
        // 其次按用户名 + 域名 / 主机匹配。
        let normalizedHost = host?.lowercased()
        return entries.first { entry in
            let userMatch = user == nil || user!.isEmpty || entry.username == user
            let hostMatch: Bool
            if let normalizedHost, !normalizedHost.isEmpty {
                hostMatch = (entry.domains + entry.urls).contains { $0.lowercased() == normalizedHost }
            } else {
                hostMatch = true
            }
            return userMatch && hostMatch
        }
    }

    /// 剥离 planner 复合 recordIdentifier 的命名空间前缀（`pw:` / `otc:`）与 `::domain` 后缀，
    /// 恢复本地条目 ID；无命名空间时原样返回。
    private static func entryID(fromRecordIdentifier recordIdentifier: String) -> String {
        var s = recordIdentifier
        for prefix in ["pw:", "otc:"] {
            if s.hasPrefix(prefix) {
                s = String(s.dropFirst(prefix.count))
                break
            }
        }
        if let range = s.range(of: "::") {
            s = String(s[..<range.lowerBound])
        }
        return s
    }

    /// 完成密码 / OTP 请求；按请求类型选择回填接口。
    @available(iOS 17.0, *)
    private func completePasswordOrOTP(
        result: BridgeCredentialResult,
        request: any ASCredentialRequest
    ) {
        // OTP 请求：桥接返回了一次性验证码时走 OTP 回填接口（iOS 18+）。
        if #available(iOS 18.0, *), request is ASOneTimeCodeCredentialRequest,
           let code = result.oneTimeCode {
            extensionContext.completeOneTimeCodeRequest(
                using: ASOneTimeCodeCredential(code: code),
                completionHandler: nil
            )
            return
        }

        extensionContext.completeRequest(
            withSelectedCredential: ASPasswordCredential(user: result.user, password: result.password),
            completionHandler: nil
        )
    }

    // MARK: 视图装配

    private func host(rootView: AutoFillRootView) {
        if let existing = hostingController {
            existing.rootView = rootView
            return
        }
        let hosting = UIHostingController(rootView: rootView)
        addChild(hosting)
        view.addSubview(hosting.view)
        hosting.view.frame = view.bounds
        hosting.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        hosting.didMove(toParent: self)
        hostingController = hosting
    }

    /// 最小索引条目 → 扩展候选条目（非敏感字段映射）。
    private static func candidate(from entry: MinimalIndexEntry) -> ExtensionCandidateItem {
        let kind: ExtensionCandidateKind
        if entry.hasPasskey {
            kind = .passkey
        } else if entry.hasTotp {
            kind = .totp
        } else {
            kind = .password
        }
        let subtitle = (entry.domains + entry.urls).joined(separator: ", ")
        return ExtensionCandidateItem(
            id: entry.id,
            title: entry.title,
            username: entry.username,
            subtitle: subtitle,
            kind: kind,
            hasPasskey: entry.hasPasskey,
            hasTOTP: entry.hasTotp
        )
    }

    // MARK: - 列表准备

    override func prepareCredentialList(for serviceIdentifiers: [ASCredentialServiceIdentifier]) {
        let entries = SharedContainer.readMinimalEntries()
        let domainHint = serviceIdentifiers.first?.identifier
        host(rootView: makeListRoot(entries: entries, domainHint: domainHint))

        Task { [weak self] in
            guard let self else { return }
            await self.syncIdentityStoreFromContainer()
            await MainActor.run {
                let freshEntries = SharedContainer.readMinimalEntries()
                self.host(rootView: self.makeListRoot(entries: freshEntries, domainHint: domainHint))
            }
        }
    }

    /// 组装列表根视图（通用密码 / Passkey 候选）。
    /// 当前域名匹配项稳定置顶，未匹配项全部保留排在后面，绝不按域名过滤为空。
    private func makeListRoot(entries: [MinimalIndexEntry], domainHint: String?) -> AutoFillRootView {
        let sorted: [MinimalIndexEntry]
        if let rawHint = domainHint,
           let hint = OneTimeCodeIdentityPlanner.normalizeDomain(rawHint) {
            sorted = entries.enumerated().sorted { lhs, rhs in
                let lm = Self.matchesDomain(lhs.element, hint: hint)
                let rm = Self.matchesDomain(rhs.element, hint: hint)
                if lm != rm { return lm }
                return lhs.offset < rhs.offset
            }.map { $0.element }
        } else {
            sorted = entries
        }
        let candidates = sorted.map { Self.candidate(from: $0) }
        return AutoFillRootView(
            mode: .list,
            candidates: candidates,
            domainHint: domainHint,
            onSelectEntry: { [weak self] item in
                self?.provideCredential(entryID: item.id)
            },
            onCancel: { [weak self] in
                self?.cancelRequest(code: .userCanceled, message: "用户取消了自动填充。")
            }
        )
    }

    private static func matchesDomain(_ entry: MinimalIndexEntry, hint: String) -> Bool {
        let domains = OneTimeCodeIdentityPlanner.extractDomains(domains: entry.domains + entry.urls)
        return domains.contains { d in
            d == hint || hint.hasSuffix("." + d) || d.hasSuffix("." + hint)
        }
    }

    @available(iOS 17.0, *)
    override func prepareCredentialList(
        for serviceIdentifiers: [ASCredentialServiceIdentifier],
        requestParameters: ASPasskeyCredentialRequestParameters
    ) {
        prepareCredentialList(for: serviceIdentifiers)
    }

    @available(iOS 18.0, *)
    override func prepareOneTimeCodeCredentialList(for serviceIdentifiers: [ASCredentialServiceIdentifier]) {
        triggerIdentityStoreSyncIfNeeded()
        // OTC 列表仅展示绑定 TOTP 的条目；回填走 ASOneTimeCodeCredential。
        let entries = SharedContainer.readMinimalEntries().filter { $0.hasTotp }
        let domainHint = serviceIdentifiers.first?.identifier
        host(rootView: makeListRoot(entries: entries, domainHint: domainHint))
    }

    // MARK: - 无交互提供凭据

    /// iOS 17+：请求驱动的无交互提供。
    @available(iOS 17.0, *)
    override func provideCredentialWithoutUserInteraction(for credentialRequest: any ASCredentialRequest) {
        let identity = credentialRequest.credentialIdentity

        // Passkey 断言：签名桥接尚未接线，需要用户交互 / 暂不可用。
        if credentialRequest is ASPasskeyCredentialRequest {
            cancelUserInteractionRequired()
            return
        }

        do {
            let result = try resolveCredential(
                recordID: identity.recordIdentifier,
                host: identity.serviceIdentifier.identifier,
                user: identity.user
            )
            completePasswordOrOTP(result: result, request: credentialRequest)
        } catch VaultBridgeError.credentialNotFound {
            cancelRequest(code: .credentialIdentityNotFound, message: "未在松匣中找到匹配的凭据。")
        } catch {
            // 拿不到 VaultKey / 解密桥接未接线 / 密文不可读：均需回到交互流程。
            cancelUserInteractionRequired()
        }
    }

    /// iOS 12–16：身份标识驱动的无交互提供（已弃用，保留以兼容旧系统调用路径）。
    override func provideCredentialWithoutUserInteraction(for credentialIdentity: ASPasswordCredentialIdentity) {
        do {
            let result = try resolveCredential(
                recordID: credentialIdentity.recordIdentifier,
                host: credentialIdentity.serviceIdentifier.identifier,
                user: credentialIdentity.user
            )
            extensionContext.completeRequest(
                withSelectedCredential: ASPasswordCredential(user: result.user, password: result.password),
                completionHandler: nil
            )
        } catch VaultBridgeError.credentialNotFound {
            cancelRequest(code: .credentialIdentityNotFound, message: "未在松匣中找到匹配的凭据。")
        } catch {
            cancelUserInteractionRequired()
        }
    }

    // MARK: - 交互界面准备

    /// iOS 17+：请求驱动的交互准备（解锁 / 选择凭据）。
    @available(iOS 17.0, *)
    override func prepareInterfaceToProvideCredential(for credentialRequest: any ASCredentialRequest) {
        triggerIdentityStoreSyncIfNeeded()
        presentUnlockMessage()
    }

    /// iOS 12–16：身份标识驱动的交互准备（已弃用，保留以兼容旧系统调用路径）。
    override func prepareInterfaceToProvideCredential(for credentialIdentity: ASPasswordCredentialIdentity) {
        presentUnlockMessage()
    }

    /// Passkey 注册界面准备。
    @available(iOS 17.0, *)
    override func prepareInterface(forPasskeyRegistration registrationRequest: any ASCredentialRequest) {
        // 注册流程尚未接线：展示提示后要求交互，待宿主桥接装配后再走
        // completeRegistrationRequest(using:completionHandler:) 回填 ASPasskeyRegistrationCredential。
        presentUnlockMessage()
    }

    /// 扩展在系统设置中被启用后的配置界面准备。
    override func prepareInterfaceForExtensionConfiguration() {
        let root = AutoFillRootView(
            mode: .unlock,
            errorMessage: "松匣已启用。返回自动填充设置即可选择松匣作为凭据提供程序。",
            showsCancelButton: false,
            onUnlockPassword: { _ in },
            onCancel: {}
        )
        host(rootView: root)
        extensionContext.completeExtensionConfigurationRequest()
    }

    // MARK: - 内部辅助

    /// 列表选择后的内部提供入口：先尝试后台解析，失败则要求交互。
    private func provideCredential(entryID: String) {
        guard let resolver = VaultBridge.resolve else {
            cancelUserInteractionRequired()
            return
        }
        do {
            let vaultData = try SharedContainer.readVaultData()
            guard let vaultKeyB64 = try VaultKeyStore.loadVaultKeyB64() else {
                throw VaultBridgeError.secureKeyUnavailable
            }
            let result = try resolver(entryID, vaultData, vaultKeyB64)
            extensionContext.completeRequest(
                withSelectedCredential: ASPasswordCredential(user: result.user, password: result.password),
                completionHandler: nil
            )
        } catch {
            cancelUserInteractionRequired()
        }
    }

    private func presentUnlockMessage() {
        let root = AutoFillRootView(
            mode: .unlock,
            errorMessage: "请在松匣主应用中解锁密码库后再自动填充。",
            onUnlockPassword: { [weak self] _ in
                self?.cancelUserInteractionRequired()
            },
            onCancel: { [weak self] in
                self?.cancelRequest(code: .userCanceled, message: "用户取消了自动填充。")
            }
        )
        host(rootView: root)
    }
}
