//
//  IdentityStoreSynchronizer.swift
//  PineVault AutoFillExtension
//
//  系统身份库（ASCredentialIdentityStore）同步器：全量替换 / 增量差分更新。
//  仅把站点标识、用户名等身份展示信息写入身份库，绝不保存密码明文。
//  自包含，不依赖控制器类或其它代理文件里的类型，不 import Flutter。
//
//  SDK 接口依据（iPhoneOS27.3.sdk swiftinterface / 头文件核对）：
//  - ASCredentialIdentityStore.shared
//  - getState(_:) 完成回调；异步版本 state()
//  - iOS 17.0+：replaceCredentialIdentities(_:completion:) /
//    saveCredentialIdentities(_:completion:) / removeCredentialIdentities(_:completion:)
//    （入参为 [any ASCredentialIdentity]）
//  - iOS 16 及更早：已废弃的密码身份重载
//    replaceCredentialIdentities(with:completion:) / saveCredentialIdentities(_:completion:) /
//    removeCredentialIdentities(_:completion:)（入参为 [ASPasswordCredentialIdentity]）
//  - ASPasswordCredentialIdentity(serviceIdentifier:user:recordIdentifier:)（iOS 12.0+）
//  - ASPasskeyCredentialIdentity(relyingPartyIdentifier:userName:credentialID:userHandle:recordIdentifier:)
//    （iOS 17.0+，条件编译）
//

import AuthenticationServices
import Foundation

// MARK: - 记录模型

/// 同步到系统身份库的服务标识类型。
public enum IdentityServiceIdentifierType: String, Equatable, Sendable {
    /// RFC 1035 域名。
    case domain
    /// RFC 1738 URL。
    case url
}

/// 待同步到系统身份库的轻量记录。
///
/// 只包含用于 AutoFill 展示与匹配的身份信息，**不包含密码明文**；
/// 密码记录的 `credentialID` / `userHandle` 保持为 `nil`。
public struct IdentitySyncRecord: Identifiable, Equatable, Sendable {

    /// 本地数据库唯一标识（写入身份库的 `recordIdentifier`，用于回查与差分）。
    public let id: String

    /// 站点标识（域名或 URL，按 `serviceType` 解释）。
    public let serviceIdentifier: String

    /// 是否为通行密钥（Passkey）身份；`false` 表示密码身份。
    public let isPasskey: Bool

    /// 是否为 OneTimeCode（TOTP）身份；`true` 时密码 / Passkey 物化路径跳过。
    public let isOneTimeCode: Bool

    /// OTC 身份展示文案；仅 `isOneTimeCode` 记录使用，缺省回退 `user`。
    public let label: String?

    /// 用户名（展示用登录名/邮箱/手机号）。
    public let user: String

    /// Passkey 专用：凭证 ID。密码记录忽略。
    public let credentialID: Data?

    /// Passkey 专用：用户句柄。密码记录忽略。
    public let userHandle: Data?

    /// 服务标识类型，默认 `.domain`。
    public let serviceType: IdentityServiceIdentifierType

    /// 排序权重，默认 0。
    public let rank: Int

    /// - Parameters:
    ///   - id: 本地记录唯一标识。
    ///   - serviceIdentifier: 站点域名或 URL。
    ///   - isPasskey: 是否为 Passkey 身份。
    ///   - user: 用户名。
    ///   - credentialID: Passkey 凭证 ID，仅 Passkey 记录提供。
    ///   - userHandle: Passkey 用户句柄，仅 Passkey 记录提供。
    ///   - serviceType: 服务标识类型，默认 `.domain`。
    ///   - rank: 排序权重，默认 `0`。
    ///   - isOneTimeCode: 是否为 OneTimeCode（TOTP）身份。
    ///   - label: OTC 身份展示文案，缺省回退 `user`。
    public init(
        id: String,
        serviceIdentifier: String,
        isPasskey: Bool,
        user: String,
        credentialID: Data? = nil,
        userHandle: Data? = nil,
        serviceType: IdentityServiceIdentifierType = .domain,
        rank: Int = 0,
        isOneTimeCode: Bool = false,
        label: String? = nil
    ) {
        self.id = id
        self.serviceIdentifier = serviceIdentifier
        self.isPasskey = isPasskey
        self.user = user
        self.credentialID = credentialID
        self.userHandle = userHandle
        self.serviceType = serviceType
        self.rank = rank
        self.isOneTimeCode = isOneTimeCode
        self.label = label
    }
}

// MARK: - 差分（纯函数，便于单元测试）

/// 一次增量同步的增删差分结果。
public struct IdentitySyncDiff: Equatable, Sendable {

    /// 需要新增（或覆盖）的记录。
    public let added: [IdentitySyncRecord]

    /// 需要删除的记录。
    public let removed: [IdentitySyncRecord]

    public init(added: [IdentitySyncRecord], removed: [IdentitySyncRecord]) {
        self.added = added
        self.removed = removed
    }
}

// MARK: - 同步结果

/// 同步失败原因。
public enum IdentitySyncFailure: Equatable, Sendable {

    /// 用户尚未在系统设置中为本扩展开启“密码与自动填充”，需引导用户前往设置。
    case notEnabled

    /// 身份库被禁用（`ASCredentialIdentityStoreErrorDomain` / code 1）。
    case storeDisabled

    /// 身份库繁忙（code 2），可稍后重试。
    case storeBusy

    /// 身份库内部错误（code 0）。
    case internalError

    /// 扩展请求被系统拒绝（`ASExtensionErrorDomain`）。
    case extensionRequestFailed

    /// Passkey 记录缺少凭证 ID / 用户句柄，无法构造系统身份。
    case missingPasskeyMaterial(recordID: String)

    /// 其它未知错误。
    case unknown(domain: String, code: Int, message: String?)
}

/// 同步结果。
public enum IdentitySyncOutcome: Equatable, Sendable {

    /// 同步成功。
    /// - Parameters:
    ///   - added: 本次新增/覆盖的身份数量。
    ///   - removed: 本次删除的身份数量。
    ///   - total: 同步后身份库中应保留的记录总数。
    case success(added: Int, removed: Int, total: Int)

    /// 同步失败。
    case failure(IdentitySyncFailure)
}

// MARK: - 同步器

/// 与系统 `ASCredentialIdentityStore` 交互的身份同步器。
///
/// 线程安全：内部不持有可变状态，身份库接口本身为线程安全；
/// 完成回调统一派发到主线程。
public final class IdentityStoreSynchronizer: @unchecked Sendable {

    /// 目标身份库（默认 `.shared`）。
    public let store: ASCredentialIdentityStore

    /// - Parameter store: 身份库，默认 `ASCredentialIdentityStore.shared`。
    public init(store: ASCredentialIdentityStore = .shared) {
        self.store = store
    }
}

// MARK: 公开接口

public extension IdentityStoreSynchronizer {

    /// 全量替换身份库：先查询当前状态，未启用则回调 `.notEnabled`；
    /// 已启用则用给定记录整体替换库内现有身份。
    ///
    /// - Parameters:
    ///   - records: 待同步的完整记录列表。
    ///   - completion: 结果回调（主线程）。
    func replaceAll(
        records: [IdentitySyncRecord],
        completion: @escaping (IdentitySyncOutcome) -> Void
    ) {
        store.getState { [weak self] state in
            guard let self else { return }
            guard state.isEnabled else {
                self.finish(.failure(.notEnabled), completion: completion)
                return
            }

            let passwordIdentities = Self.makePasswordIdentities(records: records)

            if #available(iOS 17.0, *) {
                let passkeyIdentities = Self.makePasskeyIdentities(records: records)
                var all: [any ASCredentialIdentity] = passwordIdentities
                all.append(contentsOf: passkeyIdentities)
                if #available(iOS 18.0, *) {
                    let otcIdentities = Self.makeOneTimeCodeIdentities(records: records)
                    all.append(contentsOf: otcIdentities)
                }
                if all.isEmpty {
                    self.removeAll { outcome in
                        self.finish(outcome, completion: completion)
                    }
                    return
                }
                self.replaceAll(identities: all, total: records.count, completion: completion)
            } else {
                // iOS 16 无法表示 Passkey 身份，密码身份之外的记录被忽略。
                if passwordIdentities.isEmpty {
                    self.removeAll { outcome in
                        self.finish(outcome, completion: completion)
                    }
                    return
                }
                self.replaceAllLegacy(identities: passwordIdentities, total: records.count, completion: completion)
            }
        }
    }

    /// 增量更新：基于 `previous` 计算增删差分，再按身份库是否支持增量更新选择
    /// 增量保存/删除；不支持增量时自动降级为全量替换。
    ///
    /// - Parameters:
    ///   - records: 当前完整记录列表。
    ///   - previous: 上一次同步时的记录列表（首次同步传空数组）。
    ///   - completion: 结果回调（主线程）。
    func incrementalUpdate(
        records: [IdentitySyncRecord],
        previous: [IdentitySyncRecord],
        completion: @escaping (IdentitySyncOutcome) -> Void
    ) {
        let diff = Self.computeDiff(current: records, previous: previous)

        store.getState { [weak self] state in
            guard let self else { return }
            guard state.isEnabled else {
                self.finish(.failure(.notEnabled), completion: completion)
                return
            }
            guard state.supportsIncrementalUpdates else {
                // 系统不支持增量更新：整体替换。
                self.replaceAll(records: records, completion: completion)
                return
            }
            self.applyIncremental(diff: diff, total: records.count, completion: completion)
        }
    }

    /// 纯函数：按记录 `id` 计算当前列表相对上一次列表的增删差分。
    ///
    /// - Parameters:
    ///   - current: 当前完整记录列表。
    ///   - previous: 上一次同步的记录列表。
    /// - Returns: 新增/覆盖与删除的差分结果。
    static func computeDiff(
        current: [IdentitySyncRecord],
        previous: [IdentitySyncRecord]
    ) -> IdentitySyncDiff {
        let previousIDs = Set(previous.map(\.id))
        let currentIDs = Set(current.map(\.id))

        let added = current.filter { !previousIDs.contains($0.id) }
        let removed = previous.filter { !currentIDs.contains($0.id) }
        return IdentitySyncDiff(added: added, removed: removed)
    }
}

// MARK: - 内部实现

private extension IdentityStoreSynchronizer {

    // MARK: 全量替换

    @available(iOS 17.0, *)
    func replaceAll(
        identities: [any ASCredentialIdentity],
        total: Int,
        completion: @escaping (IdentitySyncOutcome) -> Void
    ) {
        store.replaceCredentialIdentities(identities) { [weak self] success, error in
            guard let self else { return }
            if success {
                self.finish(.success(added: total, removed: 0, total: total), completion: completion)
            } else {
                self.finish(.failure(Self.mapError(error)), completion: completion)
            }
        }
    }

    func replaceAllLegacy(
        identities: [ASPasswordCredentialIdentity],
        total: Int,
        completion: @escaping (IdentitySyncOutcome) -> Void
    ) {
        store.replaceCredentialIdentities(with: identities) { [weak self] success, error in
            guard let self else { return }
            if success {
                self.finish(.success(added: total, removed: 0, total: total), completion: completion)
            } else {
                self.finish(.failure(Self.mapError(error)), completion: completion)
            }
        }
    }

    func removeAll(completion: @escaping (IdentitySyncOutcome) -> Void) {
        store.removeAllCredentialIdentities { [weak self] success, error in
            guard let self else { return }
            if success {
                self.finish(.success(added: 0, removed: 0, total: 0), completion: completion)
            } else {
                self.finish(.failure(Self.mapError(error)), completion: completion)
            }
        }
    }

    // MARK: 增量应用

    func applyIncremental(
        diff: IdentitySyncDiff,
        total: Int,
        completion: @escaping (IdentitySyncOutcome) -> Void
    ) {
        let addedPassword = Self.makePasswordIdentities(records: diff.added)
        let removedPassword = Self.makePasswordIdentities(records: diff.removed)

        let missingIDs = Self.missingPasskeyMaterialIDs(in: diff.added)
        guard missingIDs.isEmpty else {
            finish(.failure(.missingPasskeyMaterial(recordID: missingIDs[0])), completion: completion)
            return
        }

        if #available(iOS 17.0, *) {
            let addedPasskey = Self.makePasskeyIdentities(records: diff.added)
            let removedPasskey = Self.makePasskeyIdentities(records: diff.removed)

            var addedAll: [any ASCredentialIdentity] = addedPassword
            addedAll.append(contentsOf: addedPasskey)
            var removedAll: [any ASCredentialIdentity] = removedPassword
            removedAll.append(contentsOf: removedPasskey)

            if #available(iOS 18.0, *) {
                let addedOTC = Self.makeOneTimeCodeIdentities(records: diff.added)
                let removedOTC = Self.makeOneTimeCodeIdentities(records: diff.removed)
                addedAll.append(contentsOf: addedOTC)
                removedAll.append(contentsOf: removedOTC)
            }

            self.applyIncremental(added: addedAll, removed: removedAll, total: total,
                                  addedCount: diff.added.count, removedCount: diff.removed.count,
                                  completion: completion)
        } else {
            self.applyIncrementalLegacy(added: addedPassword, removed: removedPassword, total: total,
                                         addedCount: diff.added.count, removedCount: diff.removed.count,
                                         completion: completion)
        }
    }

    @available(iOS 17.0, *)
    func applyIncremental(
        added: [any ASCredentialIdentity],
        removed: [any ASCredentialIdentity],
        total: Int,
        addedCount: Int,
        removedCount: Int,
        completion: @escaping (IdentitySyncOutcome) -> Void
    ) {
        let work: () -> Void = { [weak self] in
            guard let self else { return }
            if !removed.isEmpty {
                self.store.removeCredentialIdentities(removed) { [weak self] success, error in
                    guard let self else { return }
                    guard success else {
                        self.finish(.failure(Self.mapError(error)), completion: completion)
                        return
                    }
                    self.saveAdded(added, total: total, addedCount: addedCount,
                                   removedCount: removedCount, completion: completion)
                }
            } else {
                self.saveAdded(added, total: total, addedCount: addedCount,
                               removedCount: removedCount, completion: completion)
            }
        }
        work()
    }

    func applyIncrementalLegacy(
        added: [ASPasswordCredentialIdentity],
        removed: [ASPasswordCredentialIdentity],
        total: Int,
        addedCount: Int,
        removedCount: Int,
        completion: @escaping (IdentitySyncOutcome) -> Void
    ) {
        if !removed.isEmpty {
            store.removeCredentialIdentities(removed) { [weak self] success, error in
                guard let self else { return }
                guard success else {
                    self.finish(.failure(Self.mapError(error)), completion: completion)
                    return
                }
                self.saveAddedLegacy(added, total: total, addedCount: addedCount,
                                      removedCount: removedCount, completion: completion)
            }
        } else {
            saveAddedLegacy(added, total: total, addedCount: addedCount,
                            removedCount: removedCount, completion: completion)
        }
    }

    @available(iOS 17.0, *)
    func saveAdded(
        _ added: [any ASCredentialIdentity],
        total: Int,
        addedCount: Int,
        removedCount: Int,
        completion: @escaping (IdentitySyncOutcome) -> Void
    ) {
        guard !added.isEmpty else {
            finish(.success(added: addedCount, removed: removedCount, total: total), completion: completion)
            return
        }
        store.saveCredentialIdentities(added) { [weak self] success, error in
            guard let self else { return }
            if success {
                self.finish(.success(added: addedCount, removed: removedCount, total: total), completion: completion)
            } else {
                self.finish(.failure(Self.mapError(error)), completion: completion)
            }
        }
    }

    func saveAddedLegacy(
        _ added: [ASPasswordCredentialIdentity],
        total: Int,
        addedCount: Int,
        removedCount: Int,
        completion: @escaping (IdentitySyncOutcome) -> Void
    ) {
        guard !added.isEmpty else {
            finish(.success(added: addedCount, removed: removedCount, total: total), completion: completion)
            return
        }
        store.saveCredentialIdentities(added) { [weak self] success, error in
            guard let self else { return }
            if success {
                self.finish(.success(added: addedCount, removed: removedCount, total: total), completion: completion)
            } else {
                self.finish(.failure(Self.mapError(error)), completion: completion)
            }
        }
    }

    // MARK: 身份构造

    /// 构造密码身份；空标识/空用户名的记录被跳过。
    static func makePasswordIdentities(records: [IdentitySyncRecord]) -> [ASPasswordCredentialIdentity] {
        records.compactMap { record in
            guard !record.isOneTimeCode else { return nil }
            guard !record.serviceIdentifier.isEmpty, !record.user.isEmpty else { return nil }
            guard let serviceIdentifier = makeServiceIdentifier(record) else { return nil }
            let identity = ASPasswordCredentialIdentity(
                serviceIdentifier: serviceIdentifier,
                user: record.user,
                recordIdentifier: "pw:\(record.id)::\(record.serviceIdentifier)"
            )
            identity.rank = record.rank
            return identity
        }
    }

    /// 构造 Passkey 身份（iOS 17.0+）；缺少凭证材料的记录被跳过。
    @available(iOS 17.0, *)
    static func makePasskeyIdentities(records: [IdentitySyncRecord]) -> [ASPasskeyCredentialIdentity] {
        records.compactMap { record in
            guard record.isPasskey else { return nil }
            guard !record.isOneTimeCode else { return nil }
            guard let credentialID = record.credentialID,
                  let userHandle = record.userHandle,
                  !record.serviceIdentifier.isEmpty,
                  !record.user.isEmpty else { return nil }
            let identity = ASPasskeyCredentialIdentity(
                relyingPartyIdentifier: record.serviceIdentifier,
                userName: record.user,
                credentialID: credentialID,
                userHandle: userHandle,
                recordIdentifier: record.id
            )
            identity.rank = record.rank
            return identity
        }
    }

    /// 构造 OneTimeCode（TOTP）身份（iOS 18.0+）；缺少展示文案或服务标识的记录被跳过。
    ///
    /// `recordIdentifier` 使用与控制器剥离逻辑一致的复合命名空间
    /// `otc:<entryID>::<domain>`，避免与密码 / Passkey 标识冲突。
    @available(iOS 18.0, *)
    static func makeOneTimeCodeIdentities(records: [IdentitySyncRecord]) -> [ASOneTimeCodeCredentialIdentity] {
        records.compactMap { record in
            guard record.isOneTimeCode else { return nil }
            let service = record.serviceIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !service.isEmpty else { return nil }
            guard let serviceIdentifier = makeServiceIdentifier(record) else { return nil }
            let label = (record.label ?? record.user).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty else { return nil }
            let recordIdentifier = "otc:\(record.id)::\(service)"
            return ASOneTimeCodeCredentialIdentity(
                serviceIdentifier: serviceIdentifier,
                label: label,
                recordIdentifier: recordIdentifier
            )
        }
    }

    /// 缺少 Passkey 材料（凭证 ID / 用户句柄）的记录 ID 列表。
    static func missingPasskeyMaterialIDs(in records: [IdentitySyncRecord]) -> [String] {
        records.compactMap { record in
            guard record.isPasskey else { return nil }
            guard record.credentialID != nil, record.userHandle != nil else { return record.id }
            return nil
        }
    }

    static func makeServiceIdentifier(_ record: IdentitySyncRecord) -> ASCredentialServiceIdentifier? {
        let type: ASCredentialServiceIdentifier.IdentifierType
        switch record.serviceType {
        case .domain: type = .domain
        case .url: type = .URL
        }
        return ASCredentialServiceIdentifier(identifier: record.serviceIdentifier, type: type)
    }

    // MARK: 错误映射

    static func mapError(_ error: Error?) -> IdentitySyncFailure {
        guard let error else { return .internalError }
        let nsError = error as NSError

        if nsError.domain == ASCredentialIdentityStoreErrorDomain {
            switch nsError.code {
            case 1: return .storeDisabled
            case 2: return .storeBusy
            default: return .internalError
            }
        }
        if nsError.domain == ASExtensionErrorDomain {
            return .extensionRequestFailed
        }
        let message = nsError.localizedFailureReason ?? nsError.localizedDescription
        return .unknown(domain: nsError.domain, code: nsError.code, message: message)
    }

    // MARK: 完成回调（主线程）

    func finish(
        _ outcome: IdentitySyncOutcome,
        completion: @escaping (IdentitySyncOutcome) -> Void
    ) {
        if Thread.isMainThread {
            completion(outcome)
        } else {
            DispatchQueue.main.async { completion(outcome) }
        }
    }
}
