//
//  ExtensionConfigurationView.swift
//  PineVault AutoFillExtension
//
//  扩展配置页（纯 SwiftUI View）：展示同步数量、上次同步时间，
//  提供手动同步与前往系统设置开启自动填充的入口。
//  自包含，不依赖控制器类或其它代理文件里的类型，不 import Flutter。
//
//  说明：受系统限制，`UIApplication.openSettingsURLString` 只能打开本应用的
//  设置页；“密码与自动填充”中具体扩展开关的深链由系统保留，第三方无法直接跳转，
//  用户需在「设置 → 密码与自动填充 → 自动填充密码」中手动勾选本扩展。
//

import SwiftUI
import UIKit

/// 扩展配置视图。
public struct ExtensionConfigurationView: View {

    // MARK: 注入状态

    /// 当前已同步到身份库的身份数量。
    public let syncCount: Int

    /// 上次成功同步时间；`nil` 表示尚未同步。
    public let lastSyncDate: Date?

    /// 是否正在同步。
    public let isSyncing: Bool

    /// 附加状态说明（如失败原因、未开启提示）；`nil` 表示不展示。
    public let statusMessage: String?

    /// 是否展示“前往系统设置”按钮。
    public let showsSettingsEntry: Bool

    // MARK: 注入回调

    /// 手动同步按钮回调。
    private let onManualSync: () -> Void

    /// 点击“前往系统设置”回调（宿主 App / 控制器可在此补充跳转逻辑）。
    private let onOpenSettings: () -> Void

    // MARK: 初始化

    /// - Parameters:
    ///   - syncCount: 已同步身份数量，默认 `0`。
    ///   - lastSyncDate: 上次同步时间，默认 `nil`。
    ///   - isSyncing: 是否正在同步，默认 `false`。
    ///   - statusMessage: 附加状态说明，默认 `nil`。
    ///   - showsSettingsEntry: 是否展示系统设置入口，默认 `true`。
    ///   - onManualSync: 手动同步回调，默认空操作。
    ///   - onOpenSettings: 前往系统设置回调，默认空操作。
    public init(
        syncCount: Int = 0,
        lastSyncDate: Date? = nil,
        isSyncing: Bool = false,
        statusMessage: String? = nil,
        showsSettingsEntry: Bool = true,
        onManualSync: @escaping () -> Void = {},
        onOpenSettings: @escaping () -> Void = {}
    ) {
        self.syncCount = syncCount
        self.lastSyncDate = lastSyncDate
        self.isSyncing = isSyncing
        self.statusMessage = statusMessage
        self.showsSettingsEntry = showsSettingsEntry
        self.onManualSync = onManualSync
        self.onOpenSettings = onOpenSettings
    }

    // MARK: Body

    public var body: some View {
        ScrollView {
            VStack(spacing: 20) {
                summaryCard
                actionSection
                noticeSection
            }
            .padding(.horizontal, 24)
            .padding(.top, 24)
        }
        .background(Color(.systemBackground).ignoresSafeArea())
    }

    // MARK: 概览卡片

    private var summaryCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("自动填充配置")
                    .font(.headline)
                Spacer()
                if isSyncing {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            row(title: "已同步身份", value: "\(syncCount)")

            row(
                title: "上次同步",
                value: lastSyncDate?.formatted(date: .abbreviated, time: .shortened) ?? "尚未同步"
            )

            if let statusMessage, !statusMessage.isEmpty {
                Text(statusMessage)
                    .font(.callout)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.leading)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(.secondarySystemBackground))
        .cornerRadius(16)
    }

    private func row(title: String, value: String) -> some View {
        HStack {
            Text(title)
                .font(.subheadline)
                .foregroundColor(.secondary)
            Spacer()
            Text(value)
                .font(.subheadline)
                .multilineTextAlignment(.trailing)
        }
    }

    // MARK: 操作区

    private var actionSection: some View {
        VStack(spacing: 12) {
            Button(action: onManualSync) {
                Label("手动同步", systemImage: "arrow.clockwise")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(isSyncing)

            if showsSettingsEntry {
                Button(action: openSettings) {
                    Label("前往系统设置开启", systemImage: "gear")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
        }
    }

    // MARK: 说明文案

    private var noticeSection: some View {
        Text("身份库仅保存站点标识与用户名，用于自动填充匹配；不会保存密码明文。"
             + "若列表中未出现本扩展，请在「设置 → 密码与自动填充 → 自动填充密码」中勾选。")
            .font(.footnote)
            .foregroundColor(.secondary)
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: 跳转设置

    private func openSettings() {
        // 扩展进程内不可用 `UIApplication.shared`；仅回注入闭包，
        // 由宿主 / 控制器侧（若可）处理跳转，扩展内不直接打开 URL。
        onOpenSettings()
    }
}
