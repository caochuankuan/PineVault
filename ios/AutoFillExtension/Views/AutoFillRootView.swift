//
//  AutoFillRootView.swift
//  PineVault AutoFillExtension
//
//  纯 SwiftUI（iOS 16+）自包含根视图，不依赖控制器类或其它代理文件里的类型。
//  所有状态由控制器通过初始化参数注入，所有动作通过闭包回调回控制器。
//  不 import Flutter，不引用工程内其它业务类型。
//

import SwiftUI

// MARK: - 候选条目类型

/// 候选凭据类型。
public enum ExtensionCandidateKind: String, Codable, CaseIterable, Equatable, Sendable {
    /// 账号密码。
    case password
    /// 通行密钥（Passkey / WebAuthn）。
    case passkey
    /// TOTP 动态验证码。
    case totp
}

/// 自动填充扩展展示给系统的候选条目。
public struct ExtensionCandidateItem: Identifiable, Equatable, Sendable {
    /// 稳定唯一标识（通常为密码库条目 id）。
    public let id: String
    /// 条目标题（分组名 / 站点名）。
    public let title: String
    /// 用户名 / 登录账号。
    public let username: String
    /// 补充说明（分组、站点、备注等）。
    public let subtitle: String
    /// 主条目类型。
    public let kind: ExtensionCandidateKind
    /// 是否同时附带通行密钥。
    public let hasPasskey: Bool
    /// 是否同时附带 TOTP 动态验证码。
    public let hasTOTP: Bool

    public init(
        id: String,
        title: String,
        username: String,
        subtitle: String,
        kind: ExtensionCandidateKind,
        hasPasskey: Bool = false,
        hasTOTP: Bool = false
    ) {
        self.id = id
        self.title = title
        self.username = username
        self.subtitle = subtitle
        self.kind = kind
        self.hasPasskey = hasPasskey
        self.hasTOTP = hasTOTP
    }
}

// MARK: - 根视图状态

/// 根视图所处的展示状态。
public enum AutoFillRootMode: Equatable, Sendable {
    /// 解锁界面（主密码 / 生物识别）。
    case unlock
    /// 正在解密 / 加载。
    case loading
    /// 凭据选择列表。
    case list
    /// 通行密钥选择确认。
    case passkeyConfirm
    /// 错误界面。
    case error
}

// MARK: - 根视图

/// 自动填充扩展根视图。
///
/// 控制器可直接使用默认初始化：
/// ```swift
/// let view = AutoFillRootView()
/// ```
/// 也可传入状态与回调闭包：
/// ```swift
/// AutoFillRootView(
///     mode: .list,
///     candidates: items,
///     domainHint: "example.com",
///     onSelectEntry: { item in ... },
///     onCancel: { ... }
/// )
/// ```
public struct AutoFillRootView: View {

    // MARK: 注入状态

    /// 当前展示状态。
    public let mode: AutoFillRootMode
    /// 待选择的候选条目。
    public let candidates: [ExtensionCandidateItem]
    /// 当前请求来源域名（用于“匹配当前域名”提示）。
    public let domainHint: String?
    /// 错误信息展示文案。
    public let errorMessage: String?
    /// 通行密钥确认界面对应的条目（仅 `.passkeyConfirm` 使用）。
    public let pendingConfirmation: ExtensionCandidateItem?
    /// 是否展示生物识别解锁按钮。
    public let biometricEnabled: Bool
    /// 生物识别按钮文案（面容 ID / 触控 ID 由控制器按设备传入）。
    public let biometricTitle: String
    /// 是否展示自签降级提示入口。
    public let showsDowngradeNotice: Bool
    /// 自签降级提示文案。
    public let downgradeNoticeText: String
    /// 是否展示右上角“取消”按钮。
    public let showsCancelButton: Bool

    // MARK: 注入回调

    private let onUnlockPassword: (String) -> Void
    private let onBiometricUnlock: (() -> Void)?
    private let onSelectEntry: (ExtensionCandidateItem) -> Void
    private let onCancel: () -> Void
    private let onRetry: (() -> Void)?

    // MARK: 初始化

    /// - Parameters:
    ///   - mode: 当前展示状态，默认 `.unlock`。
    ///   - candidates: 候选条目列表，默认空数组。
    ///   - domainHint: 当前来源域名提示，默认 `nil`。
    ///   - errorMessage: 错误信息，默认 `nil`。
    ///   - pendingConfirmation: 通行密钥确认条目，默认 `nil`。
    ///   - biometricEnabled: 是否启用生物识别按钮，默认 `false`。
    ///   - biometricTitle: 生物识别按钮文案，默认“通过面容 ID 解锁”。
    ///   - showsDowngradeNotice: 是否展示自签降级提示入口，默认 `false`。
    ///   - downgradeNoticeText: 自签降级提示文案，默认空字符串。
    ///   - showsCancelButton: 是否展示取消按钮，默认 `true`。
    ///   - onUnlockPassword: 提交主密码回调，参数为输入的主密码。
    ///   - onBiometricUnlock: 生物识别解锁回调，`nil` 表示不展示该入口。
    ///   - onSelectEntry: 选中条目回调。
    ///   - onCancel: 取消（关闭扩展）回调。
    ///   - onRetry: 错误界面重试回调，`nil` 表示不展示重试入口。
    public init(
        mode: AutoFillRootMode = .unlock,
        candidates: [ExtensionCandidateItem] = [],
        domainHint: String? = nil,
        errorMessage: String? = nil,
        pendingConfirmation: ExtensionCandidateItem? = nil,
        biometricEnabled: Bool = false,
        biometricTitle: String = "通过面容 ID 解锁",
        showsDowngradeNotice: Bool = false,
        downgradeNoticeText: String = "",
        showsCancelButton: Bool = true,
        onUnlockPassword: @escaping (String) -> Void = { _ in },
        onBiometricUnlock: (() -> Void)? = nil,
        onSelectEntry: @escaping (ExtensionCandidateItem) -> Void = { _ in },
        onCancel: @escaping () -> Void = {},
        onRetry: (() -> Void)? = nil
    ) {
        self.mode = mode
        self.candidates = candidates
        self.domainHint = domainHint
        self.errorMessage = errorMessage
        self.pendingConfirmation = pendingConfirmation
        self.biometricEnabled = biometricEnabled
        self.biometricTitle = biometricTitle
        self.showsDowngradeNotice = showsDowngradeNotice
        self.downgradeNoticeText = downgradeNoticeText
        self.showsCancelButton = showsCancelButton
        self.onUnlockPassword = onUnlockPassword
        self.onBiometricUnlock = onBiometricUnlock
        self.onSelectEntry = onSelectEntry
        self.onCancel = onCancel
        self.onRetry = onRetry
    }

    // MARK: Body

    public var body: some View {
        ZStack {
            (mode == .list ? Color(.systemGroupedBackground) : Color(.systemBackground))
                .ignoresSafeArea()

            VStack(spacing: 0) {
                header
                content
            }
        }
    }

    // MARK: 顶部栏

    private var header: some View {
        HStack {
            if let domainHint, !domainHint.isEmpty {
                HStack(spacing: 6) {
                    Image(systemName: "globe")
                        .foregroundColor(.secondary)
                    Text(domainHint)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            if showsCancelButton {
                Button(action: onCancel) {
                    Text("取消")
                        .font(.body)
                }
                .accessibilityLabel("取消并关闭自动填充")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }

    // MARK: 内容区

    @ViewBuilder
    private var content: some View {
        switch mode {
        case .unlock:
            UnlockView(
                domainHint: nil,
                errorMessage: errorMessage,
                biometricEnabled: biometricEnabled,
                biometricTitle: biometricTitle,
                showsDowngradeNotice: showsDowngradeNotice,
                downgradeNoticeText: downgradeNoticeText,
                onUnlockPassword: onUnlockPassword,
                onBiometricUnlock: onBiometricUnlock
            )
        case .loading:
            loadingView
        case .list:
            CredentialSelectionView(
                candidates: candidates,
                domainHint: domainHint,
                onSelectEntry: onSelectEntry,
                onCancel: onCancel
            )
        case .passkeyConfirm:
            passkeyConfirmView
        case .error:
            errorView
        }
    }

    private var loadingView: some View {
        VStack(spacing: 16) {
            Spacer()
            ProgressView()
                .controlSize(.large)
            Text("正在解密密码库…")
                .font(.callout)
                .foregroundColor(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    private var passkeyConfirmView: some View {
        ScrollView {
            VStack(spacing: 20) {
                Spacer(minLength: 24)
                Image(systemName: "person.badge.key")
                    .font(.system(size: 48))
                    .foregroundColor(.accentColor)

                if let item = pendingConfirmation {
                    VStack(spacing: 8) {
                        Text(item.title)
                            .font(.headline)
                            .multilineTextAlignment(.center)
                        if !item.username.isEmpty {
                            Text(item.username)
                                .font(.subheadline)
                                .foregroundColor(.secondary)
                        }
                    }
                } else {
                    Text("确认通行密钥")
                        .font(.headline)
                }

                Text("使用通行密钥继续登录该站点。")
                    .font(.callout)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)

                Button(action: {
                    if let item = pendingConfirmation {
                        onSelectEntry(item)
                    }
                }) {
                    Label("使用通行密钥继续", systemImage: "person.badge.key.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Button(role: .cancel, action: onCancel) {
                    Text("使用其它方式")
                }
                .controlSize(.large)

                Spacer(minLength: 24)
            }
            .padding(.horizontal, 24)
        }
    }

    private var displayedError: String {
        guard let errorMessage, !errorMessage.isEmpty else { return "加载失败" }
        return errorMessage
    }

    private var errorView: some View {
        VStack(spacing: 16) {
            Spacer()
            Image(systemName: "exclamationmark.triangle")
                .font(.system(size: 44))
                .foregroundColor(.orange)
            Text(displayedError)
                .font(.callout)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 32)

            if let onRetry {
                Button(action: onRetry) {
                    Label("重试", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }
}
