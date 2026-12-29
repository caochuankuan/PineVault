import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {

    /// 自动填充原生桥接核心（与 MainFlutterWindow 注册共享同一实例，消除赋值时序问题）。
    private var autofillCore: AutofillBridgeCore? = .shared

    /// 全局自动类型服务（Carbon 热键 + AX/CGEvent 回放）。
    private let autoTypeService = sharedAutoTypeService

    /// 反向 MethodChannel（原生向 Dart 请求自动类型凭据），实时取自已注册的桥实例。
    private var channel: FlutterMethodChannel? {
        return sharedAutofillBridge?.bridgeChannel
    }

    override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        return false
    }

    override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if AutoTypePickerController.shared.isPickerShowing {
            return false
        }
        if !flag {
            for window in sender.windows {
                window.makeKeyAndOrderFront(self)
                break
            }
        }
        return true
    }

    override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        return true
    }

    override func applicationDidFinishLaunching(_ notification: Notification) {
        super.applicationDidFinishLaunching(notification)

        autofillCore?.onTriggerAutoType = { [weak self] entryId in
            self?.handleAutoTypeTrigger(entryId: entryId) ?? false
        }

            // AutoType hotkey closure and service provider are bound in MainFlutterWindow.awakeFromNib
    }

    override func applicationWillTerminate(_ notification: Notification) {
        autoTypeService.stop()
        sharedTotpService.stop()
        super.applicationWillTerminate(notification)
    }

    // MARK: - 自动类型（Auto-Type）服务

    /// Dart 经 `triggerMacAutoType` 触发自动类型入口。
    /// - Returns: 是否已接收处理（凭据由 credentialProvider 异步向 Dart 请求后回放）。
    @discardableResult
    private func handleAutoTypeTrigger(entryId: String) -> Bool {
        autoTypeService.replay(entryId: entryId)
        return true
    }

    /// 经反向通道向 Dart 请求当前窗口 / 指定条目匹配的凭据；返回 (用户名, 密码, 可选 TOTP)。
    func resolveAutoTypeCredentials(title: String?, entryId overrideId: String? = nil) async -> (String, String, String?)? {
        guard let channel else { return nil }

        let entryId = overrideId ?? autoTypeService.pendingEntryId
        let result: Any? = await withCheckedContinuation { continuation in
            channel.invokeMethod(
                "requestAutoTypeCredentials",
                arguments: ["entryId": entryId, "title": title ?? ""]
            ) { response in
                continuation.resume(returning: response)
            }
        }

        // Dart 未解锁 / 无匹配时返回 null（或 FlutterError），此时不回放。
        guard let dict = result as? [String: Any],
              let password = dict["password"] as? String,
              !password.isEmpty else { return nil }

        let username = (dict["username"] as? String) ?? ""
        let totp = (dict["totp"] as? String).flatMap { $0.isEmpty ? nil : $0 }

        if let template = dict["template"] as? String, !template.isEmpty {
            autoTypeService.template = template
        }

        return (username, password, totp)
    }


}
