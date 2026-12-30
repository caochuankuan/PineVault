//
//  OneTimeCodeIdentityPlanner.swift
//  PineVault AutoFillExtension
//
//  纯规划 / 差量计算模块：把最小索引条目换算成系统身份库期望持有的
//  密码身份与 OneTimeCode（TOTP）身份集合，并计算相对上一次同步的增删差量。
//
//  设计约束：
//  * 仅依赖 Foundation；AuthenticationServices 相关代码用 `#if canImport(AuthenticationServices)`
//    包裹，在未导入 AS 的目标（纯 Swift 单测 / typecheck）下仍可编译。
//  * 不引用本 target 内其它自定义类型（AppGroupContainer / 控制器 / Synchronizer 等），
//    输入以普通字典 / 简单 struct 表达，便于独立编译与单测。
//  * 本模块只产出“计划”与身份对象构造辅助；不直接读写 ASCredentialIdentityStore，
//    落库动作由 IdentityStoreSynchronizer / 控制器在集成时接线。
//
//  SDK 依据（iPhoneOS 27.3 SDK，AuthenticationServices.framework 头文件，已逐条核对）：
//  * ASOneTimeCodeCredentialIdentity  —— API_AVAILABLE(ios(18.0), macos(15.0), visionos(2.0))
//      - 初始化器: -initWithServiceIdentifier:label:recordIdentifier:
//        Swift: init(serviceIdentifier:label:recordIdentifier:)
//      - 属性: label（只读）；遵循 ASCredentialIdentity 协议，继承 serviceIdentifier /
//        user / recordIdentifier / rank。注意：OTC 身份没有独立的 `user` 入参，
//        展示文案走 `label`。
//  * ASOneTimeCodeCredentialRequest   —— iOS 18.0+，-initWithCredentialIdentity:
//  * ASOneTimeCodeCredential           —— iOS 18.0+，+credentialWithCode: / -initWithCode:，属性 code
//  * 身份库保存 OTC 身份没有专用方法：与密码 / Passkey 共用通用接口
//      saveCredentialIdentities(_:completion:) / replaceCredentialIdentities(_:completion:) /
//      removeCredentialIdentities(_:completion:)（iOS 17.0+，入参 [any ASCredentialIdentity]）。
//  * 控制器 OTC 回调：prepareOneTimeCodeCredentialList(for:)（iOS 18.0+）；
//    无交互 / 交互准备仍走通用 provideCredentialWithoutUserInteraction(for:) /
//    prepareInterfaceToProvideCredential(for:)，请求类型为 ASOneTimeCodeCredentialRequest；
//    回填：extensionContext.completeOneTimeCodeRequest(using:completionHandler:)。
//

import Foundation

#if canImport(AuthenticationServices)
import AuthenticationServices
#endif

// MARK: - 错误类型

/// 规划阶段的可恢复错误（当前主要用于解析 / 构造辅助方法的诊断）。
public enum OTCPlannerError: Error, Equatable, Sendable {
    /// 条目缺少稳定标识。
    case missingID
    /// 条目没有任何可用域名 / URL。
    case noValidDomain
    /// OTC 条目缺少 TOTP 标识（hasTotp 标记但无 otpauth / secret 线索）。
    case missingOTPMaterial
}

// MARK: - 索引条目（最小非敏感元数据）

/// 与 Dart 侧最小索引条目对齐的轻量模型；只承载展示 / 匹配所需字段，不携带机密。
///
/// 字段对应最小索引 JSON dict：
///   id / title / username / domains / hasTotp
/// 可选：urls、otpauthUrlOrSecret（仅作标识线索，不进身份库）。
public struct PlannerEntry: Equatable, Sendable, Identifiable {

    /// 本地数据库唯一标识。
    public let id: String

    /// 条目标题（用于 OTC 身份 label 展示）。
    public let title: String

    /// 用户名 / 登录名 / 邮箱。
    public let username: String

    /// 原始域名列表（可能含裸域名或 URL，交给规划层归一化）。
    public let domains: [String]

    /// 是否绑定 TOTP / OneTimeCode。
    public let hasTotp: Bool

    /// 可选 otpauth:// 链接或共享密钥线索；仅用于记录，不写入系统身份库。
    public let otpauthUrlOrSecret: String?

    public init(
        id: String,
        title: String,
        username: String,
        domains: [String],
        hasTotp: Bool,
        otpauthUrlOrSecret: String? = nil
    ) {
        self.id = id
        self.title = title
        self.username = username
        self.domains = domains
        self.hasTotp = hasTotp
        self.otpauthUrlOrSecret = otpauthUrlOrSecret
    }

    // MARK: 字典解析

    /// 从单个 JSON 字典解析；字段缺失 / 类型不符时返回 nil（调用方跳过）。
    public static func parse(dict: [String: Any]) -> PlannerEntry? {
        guard let id = dict["id"] as? String, !id.isEmpty else { return nil }
        let title = (dict["title"] as? String) ?? ""
        let username = (dict["username"] as? String) ?? ""

        var rawDomains: [String] = []
        if let domains = dict["domains"] as? [String] {
            rawDomains.append(contentsOf: domains)
        }
        // 兼容携带完整 URL 的条目（最小索引里的 urls 字段）。
        if let urls = dict["urls"] as? [String] {
            rawDomains.append(contentsOf: urls)
        }

        let hasTotp: Bool
        if let flag = dict["hasTotp"] as? Bool {
            hasTotp = flag
        } else if let number = dict["hasTotp"] as? NSNumber {
            hasTotp = number.boolValue
        } else {
            hasTotp = false
        }

        let otpauthUrlOrSecret =
            (dict["otpauthUrlOrSecret"] as? String)
            ?? (dict["otpauthUrl"] as? String)
            ?? (dict["totpSecret"] as? String)

        return PlannerEntry(
            id: id,
            title: title,
            username: username,
            domains: rawDomains,
            hasTotp: hasTotp,
            otpauthUrlOrSecret: otpauthUrlOrSecret
        )
    }

    /// 解析顶层数组；兼容 `{ "entries": [...] }` 与顶层数组两种结构。
    public static func parseArray(_ any: Any?) -> [PlannerEntry] {
        guard let any else { return [] }
        let dicts: [[String: Any]]
        if let arr = any as? [[String: Any]] {
            dicts = arr
        } else if let wrapped = any as? [String: Any],
                  let entries = wrapped["entries"] as? [[String: Any]] {
            dicts = entries
        } else {
            return []
        }
        return dicts.compactMap { parse(dict: $0) }
    }
}

// MARK: - 规划出的身份

/// 身份种类（本模块只规划密码与 OneTimeCode；Passkey 由现有 Synchronizer 处理）。
public enum PlannedIdentityKind: String, Equatable, Sendable {
    case password
    case oneTimeCode
}

/// 一条待同步到系统身份库的身份计划记录（与具体 AS 类解耦）。
public struct PlannedIdentity: Equatable, Sendable, Identifiable {

    /// 所属索引条目原始 ID。
    public let entryID: String

    /// 写入身份库的 recordIdentifier（稳定、命名空间化，用于回查与差量）。
    public let recordIdentifier: String

    /// 归一化后的站点域名。
    public let domain: String

    /// 用户名（密码身份的展示 / 匹配字段；OTC 身份不使用）。
    public let user: String

    /// OTC 身份展示 label；密码身份下与 user 一致。
    public let label: String

    /// 身份种类。
    public let kind: PlannedIdentityKind

    public var id: String { recordIdentifier }

    public init(
        entryID: String,
        recordIdentifier: String,
        domain: String,
        user: String,
        label: String,
        kind: PlannedIdentityKind
    ) {
        self.entryID = entryID
        self.recordIdentifier = recordIdentifier
        self.domain = domain
        self.user = user
        self.label = label
        self.kind = kind
    }
}

/// 一次规划的完整期望集合。
public struct IdentityPlan: Equatable, Sendable {
    public let password: [PlannedIdentity]
    public let oneTimeCodes: [PlannedIdentity]

    public init(password: [PlannedIdentity], oneTimeCodes: [PlannedIdentity]) {
        self.password = password
        self.oneTimeCodes = oneTimeCodes
    }

    /// 全部计划身份（密码 + OTC）。
    public var all: [PlannedIdentity] { password + oneTimeCodes }
}

/// 相对上一次同步的增删差量。
public struct PlanDiff: Equatable, Sendable {
    public let added: [PlannedIdentity]
    public let removed: [PlannedIdentity]

    public init(added: [PlannedIdentity], removed: [PlannedIdentity]) {
        self.added = added
        self.removed = removed
    }
}

// MARK: - 规划器（纯函数）

public enum OneTimeCodeIdentityPlanner {

    /// recordIdentifier 命名空间前缀，避免密码身份与 OTC 身份在差量集合中互相串改。
    public static let passwordRecordPrefix = "pw:"
    public static let otcRecordPrefix = "otc:"

    // MARK: 域名归一化

    /// 把裸域名 / URL 归一化为小写主机名；非法输入返回 nil（容错跳过）。
    public static func normalizeDomain(_ raw: String) -> String? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !s.isEmpty else { return nil }

        if s.contains("://") {
            guard let url = URL(string: s), let host = url.host() else { return nil }
            s = host
        } else {
            // 去掉路径、userinfo、端口。
            if let slash = s.firstIndex(of: "/") { s = String(s[..<slash]) }
            if let at = s.lastIndex(of: "@") { s = String(s[s.index(after: at)]) }
            if let colon = s.lastIndex(of: ":") { s = String(s[..<colon]) }
        }

        s = s.trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard !s.isEmpty,
              !s.contains(" "),
              !s.contains("/"),
              !s.hasPrefix("-"),
              !s.hasSuffix("-")
        else { return nil }
        // 字符集校验：主机名只允许小写字母、数字、点、连字符。
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789.-")
        guard s.allSatisfy({ allowed.contains($0) }) else { return nil }
        return s
    }

    /// 从条目原始域名 / URL 列表提取去重后的合法域名（保持顺序）。
    public static func extractDomains(domains: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in domains {
            guard let domain = normalizeDomain(raw), !seen.contains(domain) else { continue }
            seen.insert(domain)
            result.append(domain)
        }
        return result
    }

    // MARK: 身份构造计划

    /// 由条目生成密码身份计划（每个合法域名一条）。
    public static func passwordIdentities(for entry: PlannerEntry) -> [PlannedIdentity] {
        let domains = extractDomains(domains: entry.domains)
        guard !entry.username.isEmpty else { return [] }
        return domains.map { domain in
            PlannedIdentity(
                entryID: entry.id,
                recordIdentifier: recordIdentifier(kind: .password, entryID: entry.id, domain: domain),
                domain: domain,
                user: entry.username,
                label: entry.username,
                kind: .password
            )
        }
    }

    /// 由条目生成 OneTimeCode 身份计划（每个合法域名一条）；`hasTotp=false` 时为空。
    public static func oneTimeCodeIdentities(for entry: PlannerEntry) -> [PlannedIdentity] {
        guard entry.hasTotp else { return [] }
        let domains = extractDomains(domains: entry.domains)
        let label = entry.title.isEmpty ? entry.username : entry.title
        return domains.map { domain in
            PlannedIdentity(
                entryID: entry.id,
                recordIdentifier: recordIdentifier(kind: .oneTimeCode, entryID: entry.id, domain: domain),
                domain: domain,
                user: entry.username,
                label: label,
                kind: .oneTimeCode
            )
        }
    }

    /// 计算一组条目的完整期望集合。
    public static func plan(entries: [PlannerEntry]) -> IdentityPlan {
        var password: [PlannedIdentity] = []
        var otc: [PlannedIdentity] = []
        for entry in entries {
            password.append(contentsOf: passwordIdentities(for: entry))
            otc.append(contentsOf: oneTimeCodeIdentities(for: entry))
        }
        return IdentityPlan(password: password, oneTimeCodes: otc)
    }

    // MARK: 差量

    /// 按 recordIdentifier 计算当前集合相对上一次集合的新增 / 删除差量。
    public static func diff(current: [PlannedIdentity], previous: [PlannedIdentity]) -> PlanDiff {
        let previousIDs = Set(previous.map(\.recordIdentifier))
        let currentIDs = Set(current.map(\.recordIdentifier))

        let added = current.filter { !previousIDs.contains($0.recordIdentifier) }
        let removed = previous.filter { !currentIDs.contains($0.recordIdentifier) }
        return PlanDiff(added: added, removed: removed)
    }

    /// 规划当前条目并与上一次条目集合求差量。
    public static func planDiff(
        entries: [PlannerEntry],
        previous: [PlannerEntry]
    ) -> (plan: IdentityPlan, diff: PlanDiff) {
        let currentPlan = plan(entries: entries)
        let previousPlan = plan(entries: previous)
        let diff = OneTimeCodeIdentityPlanner.diff(current: currentPlan.all, previous: previousPlan.all)
        return (currentPlan, diff)
    }

    // MARK: 稳定 recordIdentifier

    /// 生成命名空间化的稳定 recordIdentifier。
    public static func recordIdentifier(
        kind: PlannedIdentityKind,
        entryID: String,
        domain: String
    ) -> String {
        let prefix = kind == .oneTimeCode ? otcRecordPrefix : passwordRecordPrefix
        return "\(prefix)\(entryID)::\(domain)"
    }
}

// MARK: - AS 身份对象构造辅助（条件编译 + 可用性判断）

#if canImport(AuthenticationServices)

@available(iOS 12.0, *)
public extension OneTimeCodeIdentityPlanner {

    /// 构造 ASCredentialServiceIdentifier（域名类型）；非法域名返回 nil。
    static func makeServiceIdentifier(_ domain: String) -> ASCredentialServiceIdentifier? {
        guard !domain.isEmpty else { return nil }
        return ASCredentialServiceIdentifier(identifier: domain, type: .domain)
    }

    /// 由密码身份计划构造 ASPasswordCredentialIdentity。
    static func makePasswordIdentities(_ records: [PlannedIdentity]) -> [ASPasswordCredentialIdentity] {
        records.compactMap { record in
            guard record.kind == .password,
                  !record.user.isEmpty,
                  let serviceIdentifier = makeServiceIdentifier(record.domain) else { return nil }
            let identity = ASPasswordCredentialIdentity(
                serviceIdentifier: serviceIdentifier,
                user: record.user,
                recordIdentifier: record.recordIdentifier
            )
            return identity
        }
    }
}

@available(iOS 18.0, macOS 15.0, *)
public extension OneTimeCodeIdentityPlanner {

    /// 由 OTC 身份计划构造 ASOneTimeCodeCredentialIdentity。
    ///
    /// SDK 初始化器（Obj-C `-initWithServiceIdentifier:label:recordIdentifier:`）：
    /// Swift 标签顺序为 `serviceIdentifier:label:recordIdentifier:`，没有 `user` 入参。
    static func makeOneTimeCodeIdentities(_ records: [PlannedIdentity]) -> [ASOneTimeCodeCredentialIdentity] {
        records.compactMap { record in
            guard record.kind == .oneTimeCode,
                  !record.label.isEmpty,
                  let serviceIdentifier = makeServiceIdentifier(record.domain) else { return nil }
            let identity = ASOneTimeCodeCredentialIdentity(
                serviceIdentifier: serviceIdentifier,
                label: record.label,
                recordIdentifier: record.recordIdentifier
            )
            return identity
        }
    }
}

#endif
