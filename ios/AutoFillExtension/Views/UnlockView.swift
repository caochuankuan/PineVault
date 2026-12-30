//
//  UnlockView.swift
//  PineVault AutoFillExtension
//
//  纯 SwiftUI（iOS 16+）解锁视图：主密码输入 + 生物识别回调。
//  自包含，不依赖控制器类或其它代理文件里的类型，不 import Flutter。
//

import SwiftUI

/// 密码库解锁视图。
public struct UnlockView: View {

    // MARK: 注入状态

    /// 当前请求来源域名提示（可选展示）。
    public let domainHint: String?
    /// 错误信息展示文案。
    public let errorMessage: String?
    /// 是否展示生物识别解锁按钮。
    public let biometricEnabled: Bool
    /// 生物识别按钮文案（面容 ID / 触控 ID 由控制器按设备传入）。
    public let biometricTitle: String
    /// 是否展示自签降级提示入口。
    public let showsDowngradeNotice: Bool
    /// 自签降级提示文案。
    public let downgradeNoticeText: String
    /// 副标题说明文案。
    public let subtitle: String?

    // MARK: 注入回调

    private let onUnlockPassword: (String) -> Void
    private let onBiometricUnlock: (() -> Void)?

    // MARK: 内部状态

    @State private var password: String = ""
    @State private var noticeExpanded: Bool = false
    @FocusState private var passwordFocused: Bool

    // MARK: 初始化

    /// - Parameters:
    ///   - domainHint: 来源域名提示，默认 `nil`。
    ///   - errorMessage: 错误信息，默认 `nil`。
    ///   - biometricEnabled: 是否展示生物识别按钮，默认 `false`。
    ///   - biometricTitle: 生物识别按钮文案，默认“通过面容 ID 解锁”。
    ///   - showsDowngradeNotice: 是否展示自签降级提示入口，默认 `false`。
    ///   - downgradeNoticeText: 自签降级提示文案，默认空字符串。
    ///   - subtitle: 副标题说明，默认 `nil`。
    ///   - onUnlockPassword: 提交主密码回调，参数为输入的主密码。
    ///   - onBiometricUnlock: 生物识别解锁回调，`nil` 表示不展示该入口。
    public init(
        domainHint: String? = nil,
        errorMessage: String? = nil,
        biometricEnabled: Bool = false,
        biometricTitle: String = "通过面容 ID 解锁",
        showsDowngradeNotice: Bool = false,
        downgradeNoticeText: String = "",
        subtitle: String? = nil,
        onUnlockPassword: @escaping (String) -> Void,
        onBiometricUnlock: (() -> Void)? = nil
    ) {
        self.domainHint = domainHint
        self.errorMessage = errorMessage
        self.biometricEnabled = biometricEnabled
        self.biometricTitle = biometricTitle
        self.showsDowngradeNotice = showsDowngradeNotice
        self.downgradeNoticeText = downgradeNoticeText
        self.subtitle = subtitle
        self.onUnlockPassword = onUnlockPassword
        self.onBiometricUnlock = onBiometricUnlock
    }

    // MARK: Body

    public var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                Spacer(minLength: 32)

                Image(systemName: "lock.shield")
                    .font(.system(size: 52))
                    .foregroundColor(.accentColor)

                VStack(spacing: 6) {
                    Text("解锁 PineVault")
                        .font(.title2.bold())
                    Text(subtitle ?? "输入主密码以访问密码库")
                        .font(.callout)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                }

                if let domainHint, !domainHint.isEmpty {
                    domainHintCard
                }

                passwordField

                if let errorMessage, !errorMessage.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "exclamationmark.circle")
                            .foregroundColor(.red)
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundColor(.red)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                unlockButton

                if biometricEnabled, let onBiometricUnlock {
                    Button(action: onBiometricUnlock) {
                        Label(biometricTitle, systemImage: "touchid")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    .accessibilityHint("使用生物识别解锁密码库")
                }

                if showsDowngradeNotice {
                    downgradeNotice
                }

                Spacer(minLength: 32)
            }
            .padding(.horizontal, 24)
        }
    }

    // MARK: 子视图

    private var domainHintCard: some View {
        HStack(spacing: 8) {
            Image(systemName: "globe")
                .foregroundColor(.secondary)
            Text(domainHint ?? "")
                .font(.subheadline)
                .foregroundColor(.secondary)
                .lineLimit(1)
            Spacer()
        }
        .padding(12)
        .background(Color(.secondarySystemBackground))
        .cornerRadius(10)
    }

    private var passwordField: some View {
        SecureField("主密码", text: $password)
            .textContentType(.password)
            .disableAutocorrection(true)
            .textInputAutocapitalization(.never)
            .focused($passwordFocused)
            .submitLabel(.done)
            .onSubmit(submitPassword)
            .padding(14)
            .background(Color(.secondarySystemBackground))
            .cornerRadius(12)
            .accessibilityLabel("主密码")
    }

    private var unlockButton: some View {
        Button(action: submitPassword) {
            Label("解锁", systemImage: "lock.open.fill")
                .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .controlSize(.large)
        .disabled(password.isEmpty)
    }

    private var downgradeNotice: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(isOn: $noticeExpanded) {
                HStack(spacing: 6) {
                    Image(systemName: "info.circle")
                        .foregroundColor(.orange)
                    Text("查看降级提示")
                        .font(.footnote)
                        .foregroundColor(.secondary)
                }
            }
            .toggleStyle(.switch)

            if noticeExpanded, !downgradeNoticeText.isEmpty {
                Text(downgradeNoticeText)
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .background(Color(.secondarySystemBackground))
        .cornerRadius(10)
    }

    // MARK: 动作

    private func submitPassword() {
        let trimmed = password.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        passwordFocused = false
        onUnlockPassword(trimmed)
    }
}
