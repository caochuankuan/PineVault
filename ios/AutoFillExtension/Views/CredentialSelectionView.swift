//
//  CredentialSelectionView.swift
//  PineVault AutoFillExtension
//
//  纯 SwiftUI（iOS 16+）凭据选择视图：搜索 + 域名提示 + 空状态 + 条目选择回调。
//  自包含，不依赖控制器类或其它代理文件里的类型，不 import Flutter。
//

import SwiftUI

/// 凭据候选条目选择视图。
public struct CredentialSelectionView: View {

    // MARK: 注入状态

    /// 候选条目列表。
    public let candidates: [ExtensionCandidateItem]
    /// 当前请求来源域名（“匹配当前域名”提示）。
    public let domainHint: String?
    /// 搜索框占位文案。
    public let searchPlaceholder: String

    // MARK: 注入回调

    private let onSelectEntry: (ExtensionCandidateItem) -> Void
    private let onCancel: () -> Void

    // MARK: 内部状态

    @State private var searchText: String = ""

    // MARK: 初始化

    /// - Parameters:
    ///   - candidates: 候选条目列表。
    ///   - domainHint: 来源域名提示，默认 `nil`。
    ///   - searchPlaceholder: 搜索框占位文案，默认“搜索条目”。
    ///   - onSelectEntry: 选中条目回调。
    ///   - onCancel: 取消回调（留给控制器关闭扩展使用）。
    public init(
        candidates: [ExtensionCandidateItem],
        domainHint: String? = nil,
        searchPlaceholder: String = "搜索条目",
        onSelectEntry: @escaping (ExtensionCandidateItem) -> Void,
        onCancel: @escaping () -> Void
    ) {
        self.candidates = candidates
        self.domainHint = domainHint
        self.searchPlaceholder = searchPlaceholder
        self.onSelectEntry = onSelectEntry
        self.onCancel = onCancel
    }

    // MARK: Body

    public var body: some View {
        VStack(spacing: 0) {
            searchField
                .padding(.horizontal, 16)
                .padding(.top, 4)

            if searchText.isEmpty, hasDomainMatch {
                Text("匹配当前站点的条目已置顶")
                    .font(.footnote)
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 20)
                    .padding(.top, 8)
            }

            if filtered.isEmpty {
                emptyState
            } else {
                list
            }
        }
        .padding(.top, 8)
    }

    // MARK: 子视图

    private var searchField: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass")
                .foregroundColor(.secondary)
            TextField(searchPlaceholder, text: $searchText)
                .textContentType(.none)
                .disableAutocorrection(true)
                .textInputAutocapitalization(.never)
                .submitLabel(.search)
            if !searchText.isEmpty {
                Button(action: { searchText = "" }) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundColor(.secondary)
                }
                .accessibilityLabel("清空搜索")
            }
        }
        .padding(.horizontal, 14)
        .frame(height: 44)
        .background(Color.white)
        .cornerRadius(12)
    }

    private var list: some View {
        ScrollView {
            LazyVStack(spacing: 10) {
                ForEach(filtered) { item in
                    Button(action: { onSelectEntry(item) }) {
                        rowContent(item)
                            .padding(14)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.white)
                            .cornerRadius(14)
                            .contentShape(RoundedRectangle(cornerRadius: 14))
                    }
                    .buttonStyle(.plain)
                    .accessibilityHint("选择该条目完成自动填充")
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .scrollDismissesKeyboard(.interactively)
    }

    private func rowContent(_ item: ExtensionCandidateItem) -> some View {
        HStack(spacing: 12) {
            let meta = Self.kindMeta(item.kind)

            Image(systemName: meta.icon)
                .font(.system(size: 18))
                .foregroundColor(meta.color)
                .frame(width: 38, height: 38)
                .background(meta.color.opacity(0.12))
                .cornerRadius(10)

            VStack(alignment: .leading, spacing: 3) {
                Text(item.title.isEmpty ? item.username : item.title)
                    .font(.body.weight(.medium))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                Text(subtitleText(item))
                    .font(.subheadline)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .frame(height: 20, alignment: .leading)
            }

            Spacer(minLength: 8)

            kindChip(meta.label, color: meta.color)
        }
    }

    private func subtitleText(_ item: ExtensionCandidateItem) -> String {
        var parts: [String] = []
        if !item.username.isEmpty, item.username != item.title {
            parts.append(item.username)
        }
        let domain = item.subtitle.split(separator: ",").first.map {
            String($0).trimmingCharacters(in: .whitespaces)
        } ?? ""
        if !domain.isEmpty {
            parts.append(domain)
        }
        return parts.joined(separator: " · ")
    }

    private func kindChip(_ text: String, color: Color) -> some View {
        Text(text)
            .font(.caption2)
            .foregroundColor(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(0.12))
            .cornerRadius(6)
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "lock.doc")
                .font(.system(size: 40))
                .foregroundColor(.secondary)
            Text(emptyTitle)
                .font(.callout)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 32)
        .padding(.top, 56)
    }

    private var emptyTitle: String {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if candidates.isEmpty {
            return "暂无已保存的条目"
        }
        return query.isEmpty ? "没有匹配的条目" : "没有匹配“\(query)”的条目"
    }

    // MARK: 过滤

    private var hasDomainMatch: Bool {
        guard let rawHint = domainHint else { return false }
        let hint = Self.hostFromHint(rawHint)
        guard !hint.isEmpty else { return false }
        return candidates.contains { item in
            item.subtitle.split(separator: ",").contains { part in
                let d = Self.hostFromHint(String(part))
                return !d.isEmpty && (d == hint || hint.hasSuffix("." + d) || d.hasSuffix("." + hint))
            }
        }
    }

    private static func hostFromHint(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let schemeRange = s.range(of: "://") { s = String(s[schemeRange.upperBound...]) }
        if let end = s.firstIndex(where: { $0 == "/" || $0 == ":" || $0 == "@" }) { s = String(s[..<end]) }
        return s.trimmingCharacters(in: CharacterSet(charactersIn: "."))
    }

    private var filtered: [ExtensionCandidateItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return candidates }
        return candidates.filter { item in
            item.title.localizedCaseInsensitiveContains(query)
            || item.username.localizedCaseInsensitiveContains(query)
            || item.subtitle.localizedCaseInsensitiveContains(query)
        }
    }

    // MARK: 类型元数据

    private static func kindMeta(_ kind: ExtensionCandidateKind) -> (label: String, color: Color, icon: String) {
        switch kind {
        case .password:
            return ("密码", .blue, "key.fill")
        case .passkey:
            return ("通行密钥", .purple, "person.badge.key.fill")
        case .totp:
            return ("动态验证码", .green, "timer")
        }
    }
}
