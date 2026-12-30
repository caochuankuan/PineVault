//
//  KeyboardViewController.swift
//  PineVault 辅助键盘扩展
//
//  定位：当自签名环境无法启用系统 AutoFill（凭据提供程序）时的可选辅助键盘。
//  仅用于在「非密码框」中插入非敏感文本（邮箱、用户名、自定义常用文本等）。
//
//  ⚠️ 系统硬性限制（与 README.md 一致，不做虚假承诺）：
//  * 密码字段（iOS `secureTextEntry`）由系统安全策略强制接管：第三方键盘会被
//    系统自动切回系统键盘，本扩展无法读取、插入或自动填充密码框。
//  * 因此本扩展只插入非敏感常用文本，不接触密码 / TOTP 密钥 / Passkey 私钥。
//
//  纯 UIKit 代码构建界面，不使用 XIB / Storyboard。
//

import UIKit

/// 一条常用文本（非敏感）：按钮展示 `label`，点击时向输入框插入 `value`。
struct KeyboardQuickText: Equatable {
    let label: String
    let value: String
}

/// 辅助键盘主控制器。
final class KeyboardViewController: UIInputViewController {

    // MARK: - 配置常量

    /// Info.plist 中读取 App Group 标识的键（与主 App / AutoFillExtension 约定一致）。
    private static let groupInfoDictionaryKey = "PineVaultAppGroupIdentifier"
    /// 构建变量未替换时的占位符；命中即视为不可用。
    private static let groupIdentifierPlaceholder = "$(APP_GROUP_IDENTIFIER)"
    /// 共享 UserDefaults 中常用文本数组的键。
    private static let quickTextsDefaultsKey = "PineVaultQuickTexts"
    private static let quickTextTitleKey = "title"
    private static let quickTextValueKey = "text"

    // MARK: - Subviews

    private let containerStack = UIStackView()
    private let bannerLabel = UILabel()
    private let quickTextsStack = UIStackView()
    private let emptyHintLabel = UILabel()
    private let toolbarStack = UIStackView()

    /// 当前展示的常用文本（索引与按钮 tag 对齐）。
    private var quickTexts: [KeyboardQuickText] = []

    // MARK: - Lifecycle

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .secondarySystemBackground

        setupContainer()
        setupBanner()
        setupQuickTextsArea()
        setupToolbar()
        activateLayoutConstraints()
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        reloadQuickTexts()
    }

    // MARK: - 共享配置读取（groupID 不硬编码）

    /// 从 Info.plist 读取 App Group 标识；占位符未替换或为空时返回 nil。
    private static func resolvedGroupIdentifier() -> String? {
        let raw = Bundle.main.object(forInfoDictionaryKey: groupInfoDictionaryKey) as? String
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty, trimmed != groupIdentifierPlaceholder else { return nil }
        return trimmed
    }

    /// 共享容器的 UserDefaults；App Group 不可用时返回 nil（按钮区显示未配置提示）。
    private static func sharedDefaults() -> UserDefaults? {
        guard let groupID = resolvedGroupIdentifier() else { return nil }
        return UserDefaults(suiteName: groupID)
    }

    /// 解析常用文本配置。支持两种非敏感写法：
    /// 1. `[String]`：纯字符串数组，按钮文案与插入内容相同；
    /// 2. `[[String: String]]`：字典数组，`title` 为按钮文案，`text` 为插入内容。
    private static func readQuickTexts(from defaults: UserDefaults?) -> [KeyboardQuickText] {
        guard let defaults else { return [] }

        if let strings = defaults.array(forKey: quickTextsDefaultsKey) as? [String] {
            return strings
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .map { KeyboardQuickText(label: $0, value: $0) }
        }

        if let dictionaries = defaults.array(forKey: quickTextsDefaultsKey) as? [[String: String]] {
            return dictionaries.compactMap { dictionary in
                let value = dictionary[quickTextValueKey] ?? ""
                let trimmedValue = value.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedValue.isEmpty else { return nil }
                let label = dictionary[quickTextTitleKey] ?? value
                return KeyboardQuickText(label: label, value: value)
            }
        }

        return []
    }

    // MARK: - UI 搭建

    private func setupContainer() {
        containerStack.axis = .vertical
        containerStack.spacing = 10
        containerStack.alignment = .fill
        containerStack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(containerStack)
    }

    private func setupBanner() {
        bannerLabel.text = "仅辅助文本输入；密码框由系统自动切回系统键盘"
        bannerLabel.numberOfLines = 0
        bannerLabel.textAlignment = .center
        bannerLabel.font = .systemFont(ofSize: 12, weight: .medium)
        bannerLabel.textColor = .secondaryLabel
        bannerLabel.backgroundColor = .tertiarySystemBackground
        bannerLabel.layer.cornerRadius = 8
        bannerLabel.clipsToBounds = true
        bannerLabel.directionalLayoutMargins = NSDirectionalEdgeInsets(top: 8, leading: 10, bottom: 8, trailing: 10)
        containerStack.addArrangedSubview(bannerLabel)
    }

    private func setupQuickTextsArea() {
        quickTextsStack.axis = .vertical
        quickTextsStack.spacing = 8
        quickTextsStack.alignment = .fill

        emptyHintLabel.textAlignment = .center
        emptyHintLabel.font = .systemFont(ofSize: 13)
        emptyHintLabel.textColor = .secondaryLabel
        emptyHintLabel.text = "未配置常用文本（可在主 App 共享配置中添加）"

        containerStack.addArrangedSubview(quickTextsStack)
    }

    private func setupToolbar() {
        let globeButton = makeToolbarButton(imageName: "globe", title: nil)
        globeButton.accessibilityLabel = "切换到下一键盘"
        globeButton.addTarget(self, action: #selector(switchToNextInputMode), for: .touchUpInside)

        let switchButton = makeToolbarButton(imageName: nil, title: "切换到下一键盘")
        switchButton.addTarget(self, action: #selector(switchToNextInputMode), for: .touchUpInside)

        let backspaceButton = makeToolbarButton(imageName: "delete.left", title: nil)
        backspaceButton.accessibilityLabel = "删除字符"
        backspaceButton.addTarget(self, action: #selector(deleteBackwardTapped), for: .touchUpInside)

        toolbarStack.axis = .horizontal
        toolbarStack.spacing = 8
        toolbarStack.distribution = .fillEqually
        toolbarStack.addArrangedSubview(globeButton)
        toolbarStack.addArrangedSubview(switchButton)
        toolbarStack.addArrangedSubview(backspaceButton)

        containerStack.addArrangedSubview(toolbarStack)
    }

    private func makeToolbarButton(imageName: String?, title: String?) -> UIButton {
        var configuration = UIButton.Configuration.filled()
        configuration.title = title
        if let imageName {
            configuration.image = UIImage(systemName: imageName)
            configuration.imagePadding = 6
        }
        configuration.baseBackgroundColor = .systemBackground
        configuration.baseForegroundColor = .label
        configuration.background.cornerRadius = 8
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 8, bottom: 12, trailing: 8)
        return UIButton(configuration: configuration)
    }

    private func activateLayoutConstraints() {
        NSLayoutConstraint.activate([
            containerStack.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 8),
            containerStack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            containerStack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -12),
            containerStack.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -8)
        ])
    }

    // MARK: - 常用文本按钮刷新

    private func reloadQuickTexts() {
        quickTexts = Self.readQuickTexts(from: Self.sharedDefaults())

        quickTextsStack.arrangedSubviews.forEach { $0.removeFromSuperview() }

        guard !quickTexts.isEmpty else {
            quickTextsStack.addArrangedSubview(emptyHintLabel)
            return
        }

        let columns = 3
        for rowStart in stride(from: 0, to: quickTexts.count, by: columns) {
            let rowStack = UIStackView()
            rowStack.axis = .horizontal
            rowStack.spacing = 8
            rowStack.distribution = .fillEqually
            rowStack.alignment = .fill

            let rowEnd = min(rowStart + columns, quickTexts.count)
            for index in rowStart..<rowEnd {
                rowStack.addArrangedSubview(makeQuickTextButton(for: quickTexts[index], index: index))
            }
            quickTextsStack.addArrangedSubview(rowStack)
        }
    }

    private func makeQuickTextButton(for text: KeyboardQuickText, index: Int) -> UIButton {
        var configuration = UIButton.Configuration.filled()
        configuration.title = text.label
        configuration.baseBackgroundColor = .systemBackground
        configuration.baseForegroundColor = .label
        configuration.background.cornerRadius = 8
        configuration.contentInsets = NSDirectionalEdgeInsets(top: 12, leading: 8, bottom: 12, trailing: 8)
        let button = UIButton(configuration: configuration)
        button.tag = index
        button.addTarget(self, action: #selector(quickTextTapped(_:)), for: .touchUpInside)
        return button
    }

    // MARK: - 输入行为

    /// 点击常用文本按钮：向当前输入框插入对应非敏感文本。
    @objc private func quickTextTapped(_ sender: UIButton) {
        guard quickTexts.indices.contains(sender.tag) else { return }
        textDocumentProxy.insertText(quickTexts[sender.tag].value)
    }

    /// 切换到下一已启用键盘（系统键盘 / 其它第三方键盘）。
    @objc private func switchToNextInputMode() {
        advanceToNextInputMode()
    }

    /// 退格：删除光标前一个字符（可选辅助按键，单次删除一个字符）。
    @objc private func deleteBackwardTapped() {
        textDocumentProxy.deleteBackward()
    }
}
