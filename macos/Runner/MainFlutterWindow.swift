import Cocoa
import Carbon
import CryptoKit
import FlutterMacOS
import LocalAuthentication
import Security

var sharedAutofillBridge: AutofillNativeBridge?
var retainedAppDelegate: AppDelegate?
let sharedAutoTypeService = AutoTypeService()
let sharedTotpService = AutoTypeService(hotKeyID: 2)

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    let windowFrame = self.frame
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)

    retainedAppDelegate = NSApp.delegate as? AppDelegate
    RegisterGeneratedPlugins(registry: flutterViewController)
    MacDeviceUnlock.register(with: flutterViewController)
    let bridge = AutofillNativeBridge()
    bridge.register(with: flutterViewController.engine.binaryMessenger)
    sharedAutofillBridge = bridge
    let provider: (String?) async -> (String, String, String?)? = { title in
      await (NSApp.delegate as? AppDelegate)?.resolveAutoTypeCredentials(title: title, entryId: nil)
    }
    let totpProvider: (String?) async -> (String, String, String?)? = { title in
      await (NSApp.delegate as? AppDelegate)?.resolveAutoTypeCredentials(title: title, entryId: sharedTotpService.pendingEntryId)
    }

    let mainCfg = loadHotKeyConfig(isMain: true)
    sharedAutoTypeService.hotKey = AutoTypeHotKey(keyCode: mainCfg.keyCode, modifiers: mainCfg.modifiers)
    sharedAutoTypeService.onHideWindow = { NSApp.hide(nil) }
    sharedAutoTypeService.credentialProvider = provider

    let totpCfg = loadHotKeyConfig(isMain: false)
    sharedTotpService.hotKey = AutoTypeHotKey(keyCode: totpCfg.keyCode, modifiers: totpCfg.modifiers)
    sharedTotpService.overrideTemplate = "{TOTP}"
    sharedTotpService.onHideWindow = { NSApp.hide(nil) }
    sharedTotpService.credentialProvider = totpProvider
    sharedTotpService.onPickEntryRequested = { AutoTypePickerController.shared.show(totpOnly: true) }

    AutofillNativeBridge.onSetAutoTypeEnabled = { enabled in
      do {
        if enabled {
          try sharedAutoTypeService.start()
        } else {
          sharedAutoTypeService.stop()
        }
        return true
      } catch {
        return false
      }
    }
    sharedAutoTypeService.onPickEntryRequested = { AutoTypePickerController.shared.show(totpOnly: false) }
    ProcessInfo.processInfo.disableAutomaticTermination("Background AutoType hotkey service")
    super.awakeFromNib()

    AutoTypeHelperLauncher.shared.ensureRunning()
    DistributedNotificationCenter.default().addObserver(
      forName: Notification.Name("app.pinevault.showAutoTypePicker"),
      object: nil,
      queue: .main
    ) { notification in
      let mode = notification.userInfo?["mode"] as? String
      AutoTypePickerController.shared.show(totpOnly: mode == "totp")
    }
    let args = CommandLine.arguments
    if args.contains("--autotype-main") || args.contains("--autotype-totp") {
      let totp = args.contains("--autotype-totp")
      DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
        AutoTypePickerController.shared.showWhenBridgeReady(totpOnly: totp)
      }
    }
  }
}


struct HotKeyConfig {
  let keyCode: UInt16
  let modifiers: UInt32
  let display: String
}

func loadHotKeyConfig(isMain: Bool) -> HotKeyConfig {
  let key = isMain ? "pinevault.mainHotKeyConfig" : "pinevault.totpHotKeyConfig"
  if let dict = UserDefaults.standard.dictionary(forKey: key),
     let code = dict["keyCode"] as? Int,
     let mods = dict["modifiers"] as? Int,
     let display = dict["display"] as? String {
    return HotKeyConfig(keyCode: UInt16(code), modifiers: UInt32(mods), display: display)
  }
  if isMain {
    return HotKeyConfig(keyCode: UInt16(kVK_ANSI_A), modifiers: UInt32(controlKey) | UInt32(optionKey), display: "Ctrl + Option + A")
  }
  return HotKeyConfig(keyCode: UInt16(kVK_ANSI_T), modifiers: UInt32(controlKey) | UInt32(optionKey), display: "Ctrl + Option + T")
}

func saveHotKeyConfig(isMain: Bool, keyCode: UInt16, modifiers: UInt32, display: String) {
  let key = isMain ? "pinevault.mainHotKeyConfig" : "pinevault.totpHotKeyConfig"
  UserDefaults.standard.set(["keyCode": Int(keyCode), "modifiers": Int(modifiers), "display": display], forKey: key)
}

func hotKeyDisplayText(keyCode: UInt16, modifiers: UInt32) -> String {
  var parts: [String] = []
  if modifiers & UInt32(controlKey) != 0 { parts.append("Ctrl") }
  if modifiers & UInt32(optionKey) != 0 { parts.append("Option") }
  if modifiers & UInt32(shiftKey) != 0 { parts.append("Shift") }
  if modifiers & UInt32(cmdKey) != 0 { parts.append("Cmd") }

  let letters: [(Int, String)] = [
    (kVK_ANSI_A, "A"), (kVK_ANSI_B, "B"), (kVK_ANSI_C, "C"), (kVK_ANSI_D, "D"), (kVK_ANSI_E, "E"),
    (kVK_ANSI_F, "F"), (kVK_ANSI_G, "G"), (kVK_ANSI_H, "H"), (kVK_ANSI_I, "I"), (kVK_ANSI_J, "J"),
    (kVK_ANSI_K, "K"), (kVK_ANSI_L, "L"), (kVK_ANSI_M, "M"), (kVK_ANSI_N, "N"), (kVK_ANSI_O, "O"),
    (kVK_ANSI_P, "P"), (kVK_ANSI_Q, "Q"), (kVK_ANSI_R, "R"), (kVK_ANSI_S, "S"), (kVK_ANSI_T, "T"),
    (kVK_ANSI_U, "U"), (kVK_ANSI_V, "V"), (kVK_ANSI_W, "W"), (kVK_ANSI_X, "X"), (kVK_ANSI_Y, "Y"), (kVK_ANSI_Z, "Z"),
    (kVK_ANSI_0, "0"), (kVK_ANSI_1, "1"), (kVK_ANSI_2, "2"), (kVK_ANSI_3, "3"), (kVK_ANSI_4, "4"),
    (kVK_ANSI_5, "5"), (kVK_ANSI_6, "6"), (kVK_ANSI_7, "7"), (kVK_ANSI_8, "8"), (kVK_ANSI_9, "9"),
    (kVK_Space, "Space"), (kVK_Return, "Return"), (kVK_F1, "F1"), (kVK_F2, "F2"), (kVK_F3, "F3"),
    (kVK_F4, "F4"), (kVK_F5, "F5"), (kVK_F6, "F6"), (kVK_F7, "F7"), (kVK_F8, "F8"), (kVK_F9, "F9"),
    (kVK_F10, "F10"), (kVK_F11, "F11"), (kVK_F12, "F12"), (kVK_UpArrow, "Up"), (kVK_DownArrow, "Down"),
    (kVK_LeftArrow, "Left"), (kVK_RightArrow, "Right")
  ]
  if let match = letters.first(where: { $0.0 == Int(keyCode) }) {
    parts.append(match.1)
  } else {
    parts.append("Key(\(keyCode))")
  }
  return parts.joined(separator: " + ")
}

func autoTypeCurrentHotKeySettings() -> [String: Any] {
  return [
    "mainDisplay": loadHotKeyConfig(isMain: true).display,
    "totpDisplay": loadHotKeyConfig(isMain: false).display,
    "mainEnabled": UserDefaults.standard.bool(forKey: "pinevault.autoTypeHotkeyEnabled"),
    "totpEnabled": UserDefaults.standard.bool(forKey: "pinevault.totpHotKeyEnabled"),
  ]
}

func setTotpHotKeyEnabled(_ enabled: Bool) -> Bool {
  UserDefaults.standard.set(enabled, forKey: "pinevault.totpHotKeyEnabled")
  notifyAutoTypeHotKeyConfigChanged()
  return true
}

func notifyAutoTypeHotKeyConfigChanged() {
  UserDefaults.standard.synchronize()
  AutoTypeHelperLauncher.shared.ensureRunning()
  CFNotificationCenterPostNotification(
    CFNotificationCenterGetDarwinNotifyCenter(),
    CFNotificationName("app.pinevault.hotkeyConfigChanged" as CFString),
    nil, nil, true
  )
}

final class AutoTypeHelperLauncher {
  static let shared = AutoTypeHelperLauncher()
  private let label = "app.pinevault.autotype.helper"
  private let domain = "gui/" + String(getuid())

  func ensureRunning() {
    let helpersDir = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers")
    let helperBin = helpersDir.appendingPathComponent("PineVaultAutoTypeHelper")
    guard FileManager.default.fileExists(atPath: helperBin.path) else { return }

    let plistDir = URL(fileURLWithPath: "/Users/" + NSUserName(), isDirectory: true)
      .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
    let plistURL = plistDir.appendingPathComponent("\(label).plist")
    do {
      try FileManager.default.createDirectory(at: plistDir, withIntermediateDirectories: true)
      let config: [String: Any] = [
        "Label": label,
        "ProgramArguments": [helperBin.path],
        "RunAtLoad": true,
        "KeepAlive": true,
        "ProcessType": "Background",
      ]
      let plistData = try PropertyListSerialization.data(fromPropertyList: config, format: .xml, options: 0)
      try plistData.write(to: plistURL)
    } catch {
      return
    }
    let p1 = Process()
    p1.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p1.arguments = ["bootout", "\(domain)/\(label)"]
    try? p1.run()
    p1.waitUntilExit()

    let p2 = Process()
    p2.executableURL = URL(fileURLWithPath: "/bin/launchctl")
    p2.arguments = ["bootstrap", domain, plistURL.path]
    try? p2.run()
    p2.waitUntilExit()
  }
}

final class HotKeyRecorderBox: NSObject {
  static var active: HotKeyRecorderBox?
  var monitor: Any?
  weak var panel: NSPanel?
  weak var statusLabel: NSTextField?
  var finished = false
  var finishClosure: (([String: Any]) -> Void)?
}

extension HotKeyRecorderBox: NSWindowDelegate {
  func windowWillClose(_ notification: Notification) {
    if !finished { finishClosure?(["ok": false]) }
  }
}

func presentHotKeyRecorder(target: String, completion: @escaping ([String: Any]) -> Void) {
  DispatchQueue.main.async {
    let isMain = (target != "totp")
    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: 400, height: 168),
      styleMask: [.titled, .closable],
      backing: .buffered,
      defer: false
    )
    panel.title = isMain ? "录入密码填充快捷键" : "录入 TOTP 快捷键"
    panel.isReleasedWhenClosed = false
    panel.center()

    guard let content = panel.contentView else {
      completion(["ok": false])
      return
    }
    let titleLabel = NSTextField(frame: NSRect(x: 18, y: 116, width: 364, height: 24))
    titleLabel.stringValue = "请直接按下新的组合键（需含 Ctrl / Option / Cmd）"
    titleLabel.font = NSFont.boldSystemFont(ofSize: 13)
    titleLabel.isBezeled = false
    titleLabel.drawsBackground = false
    titleLabel.isEditable = false
    content.addSubview(titleLabel)

    let status = NSTextField(frame: NSRect(x: 18, y: 80, width: 364, height: 24))
    status.stringValue = "按 Esc 取消"
    status.font = NSFont.systemFont(ofSize: 12)
    status.textColor = .secondaryLabelColor
    status.isBezeled = false
    status.drawsBackground = false
    status.isEditable = false
    content.addSubview(status)

    let cancelBtn = NSButton(title: "取消", target: nil, action: nil)
    cancelBtn.frame = NSRect(x: 296, y: 20, width: 84, height: 32)
    cancelBtn.bezelStyle = .rounded
    content.addSubview(cancelBtn)

    let box = HotKeyRecorderBox()
    box.panel = panel
    box.statusLabel = status
    panel.delegate = box
    HotKeyRecorderBox.active = box
    cancelBtn.target = box
    cancelBtn.action = #selector(HotKeyRecorderBox.cancelAction)

    box.finishClosure = { [weak box, weak panel] response in
      guard let box = box, !box.finished else { return }
      box.finished = true
      if let m = box.monitor { NSEvent.removeMonitor(m); box.monitor = nil }
      panel?.delegate = nil
      panel?.close()
      HotKeyRecorderBox.active = nil
      completion(response)
    }

    box.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak box] event in
      guard let box = box, !box.finished else { return event }
      let keyCode = event.keyCode
      if keyCode == UInt16(kVK_Escape) {
        box.finishClosure?(["ok": false])
        return nil
      }
      let flags = event.modifierFlags
      var carbonMods: UInt32 = 0
      if flags.contains(.control) { carbonMods |= UInt32(controlKey) }
      if flags.contains(.option) { carbonMods |= UInt32(optionKey) }
      if flags.contains(.shift) { carbonMods |= UInt32(shiftKey) }
      if flags.contains(.command) { carbonMods |= UInt32(cmdKey) }

      let mainMod = UInt32(controlKey) | UInt32(optionKey) | UInt32(cmdKey)
      if carbonMods & mainMod == 0 {
        box.statusLabel?.stringValue = "无效：必须同时按住 Ctrl、Option 或 Cmd 之一"
        box.statusLabel?.textColor = .systemRed
        return nil
      }

      let other = loadHotKeyConfig(isMain: !isMain)
      if other.keyCode == keyCode && other.modifiers == carbonMods {
        box.statusLabel?.stringValue = "与另一个热键重复，请换一个组合"
        box.statusLabel?.textColor = .systemRed
        return nil
      }

      let candidate = AutoTypeHotKey(keyCode: keyCode, modifiers: carbonMods)
      let currentSelf = loadHotKeyConfig(isMain: isMain)
      let isSameAsSelf = currentSelf.keyCode == keyCode && currentSelf.modifiers == carbonMods
      if !isSameAsSelf {
        let tester = AutoTypeService(hotKey: candidate, hotKeyID: 99)
        do {
          try tester.start()
        } catch {
          box.statusLabel?.stringValue = "该组合键已被其它软件占用，请换一个"
          box.statusLabel?.textColor = .systemRed
          return nil
        }
        tester.stop()
      }

      let display = hotKeyDisplayText(keyCode: keyCode, modifiers: carbonMods)
      saveHotKeyConfig(isMain: isMain, keyCode: keyCode, modifiers: carbonMods, display: display)
      notifyAutoTypeHotKeyConfigChanged()
      box.finishClosure?(["ok": true, "display": display])
      return nil
    }

    panel.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps: true)
  }
}

extension HotKeyRecorderBox {
  @objc func cancelAction() {
    finishClosure?(["ok": false])
  }
}

private final class FlippedView: NSView {
  override var isFlipped: Bool { true }
}

final class AutoTypePickerController: NSObject, NSWindowDelegate {
  static let shared = AutoTypePickerController()
  var isPickerShowing: Bool { panel?.isVisible == true }
  private var panel: NSPanel?
  private var searchField: NSTextField?
  private var passwordField: NSSecureTextField?
  private var lastUnlockError: String?
  private var scrollView: NSScrollView?
  private var documentView: FlippedView?
  private var statusLabel: NSTextField?
  private var unlockButton: NSButton?
  private var refreshButton: NSButton?
  private var pollTimer: Timer?
  private var isUnlockedView = false
  private var allItems: [[String: String]] = []
  private var filteredItems: [[String: String]] = []
  private var sourceAppPid: pid_t?
  private var totpOnly = false
  private var frontWindowContext: String = ""
  private static let rowStep: CGFloat = 40

  func showWhenBridgeReady(totpOnly: Bool, attempt: Int = 0) {
    if sharedAutofillBridge?.bridgeChannel != nil || attempt >= 12 {
      show(totpOnly: totpOnly)
    } else {
      DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
        self?.showWhenBridgeReady(totpOnly: totpOnly, attempt: attempt + 1)
      }
    }
  }

  func show(totpOnly: Bool = false) {
    self.totpOnly = totpOnly
    if let panel = panel, panel.isVisible {
      panel.title = totpOnly ? "松匣 · 选择 TOTP 验证码" : "松匣 · 选择填充条目"
      hideMainWindow()
      panel.makeKeyAndOrderFront(nil)
      loadEntries(showPlaceholder: true)
      return
    }
    let currentPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
    sourceAppPid = (currentPid != ProcessInfo.processInfo.processIdentifier) ? currentPid : sourceAppPid
    let appName = NSWorkspace.shared.frontmostApplication?.localizedName ?? ""
    let winTitle = sharedAutoTypeService.currentFrontWindowTitle() ?? ""
    frontWindowContext = "\(winTitle) \(appName)".lowercased()

    let contentWidth: CGFloat = 420
    let contentHeight: CGFloat = 460
    let panel = NSPanel(
      contentRect: NSRect(x: 0, y: 0, width: contentWidth, height: contentHeight),
      styleMask: [.titled, .closable, .nonactivatingPanel],
      backing: .buffered,
      defer: false
    )
    panel.title = totpOnly ? "松匣 · 选择 TOTP 验证码" : "松匣 · 选择填充条目"
    panel.level = .floating
    panel.isReleasedWhenClosed = false
    panel.isMovableByWindowBackground = true
    panel.center()

    guard let content = panel.contentView else { return }
    let field = NSTextField(frame: NSRect(x: 14, y: contentHeight - 44, width: contentWidth - 28, height: 28))
    field.placeholderString = "搜索标题或用户名（回车填入第一个结果）"
    field.font = NSFont.systemFont(ofSize: 13)
    field.target = self
    field.action = #selector(pickFirst)
    content.addSubview(field)

    let passwordField = NSSecureTextField(frame: NSRect(x: 14, y: contentHeight - 44, width: contentWidth - 28, height: 28))
    passwordField.placeholderString = "输入主密码后回车解锁（留空点下方解锁走 Touch ID）"
    passwordField.font = NSFont.systemFont(ofSize: 13)
    passwordField.target = self
    passwordField.action = #selector(unlockTapped)
    passwordField.isHidden = true
    content.addSubview(passwordField)

    let status = NSTextField(frame: NSRect(x: 16, y: contentHeight - 88, width: 208, height: 22))
    status.stringValue = "正在读取状态…"
    status.font = NSFont.systemFont(ofSize: 11)
    status.textColor = .secondaryLabelColor
    status.isBezeled = false
    status.drawsBackground = false
    status.isEditable = false
    content.addSubview(status)

    let unlockBtn = NSButton(title: "解锁", target: self, action: #selector(unlockTapped))
    unlockBtn.frame = NSRect(x: 228, y: contentHeight - 90, width: 80, height: 30)
    unlockBtn.bezelStyle = .rounded
    content.addSubview(unlockBtn)

    let refreshBtn = NSButton(title: "刷新", target: self, action: #selector(refreshTapped))
    refreshBtn.frame = NSRect(x: 316, y: contentHeight - 90, width: 80, height: 30)
    refreshBtn.bezelStyle = .rounded
    content.addSubview(refreshBtn)

    let scrollHeight = contentHeight - 104
    let scrollView = NSScrollView(frame: NSRect(x: 14, y: 12, width: contentWidth - 28, height: scrollHeight))
    scrollView.hasVerticalScroller = true
    scrollView.borderType = .bezelBorder
    scrollView.drawsBackground = true
    content.addSubview(scrollView)

    let doc = FlippedView(frame: NSRect(x: 0, y: 0, width: scrollView.contentSize.width, height: scrollHeight))
    scrollView.documentView = doc

    NotificationCenter.default.removeObserver(self, name: NSControl.textDidChangeNotification, object: nil)
    NotificationCenter.default.addObserver(self, selector: #selector(searchChanged), name: NSControl.textDidChangeNotification, object: field)

    panel.delegate = self
    self.panel = panel
    hideMainWindow()
    NotificationCenter.default.removeObserver(self, name: NSApplication.didBecomeActiveNotification, object: NSApp)
    NotificationCenter.default.addObserver(self, selector: #selector(onAppBecameActive), name: NSApplication.didBecomeActiveNotification, object: NSApp)
    self.searchField = field
    self.passwordField = passwordField
    self.lastUnlockError = nil
    self.scrollView = scrollView
    self.documentView = doc
    self.statusLabel = status
    self.unlockButton = unlockBtn
    self.refreshButton = refreshBtn
    field.stringValue = ""
    passwordField.stringValue = ""
    allItems = []
    filteredItems = []
    isUnlockedView = false
    panel.makeKeyAndOrderFront(nil)
    panel.makeFirstResponder(field)

    loadEntries(showPlaceholder: true)

    pollTimer?.invalidate()
    let timer = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in
      guard let self = self, let p = self.panel, p.isVisible, !self.isUnlockedView else { return }
      self.loadEntries(showPlaceholder: false)
    }
    RunLoop.main.add(timer, forMode: .common)
    pollTimer = timer
  }

  func windowWillClose(_ notification: Notification) {
    pollTimer?.invalidate()
    pollTimer = nil
    NotificationCenter.default.removeObserver(self, name: NSApplication.didBecomeActiveNotification, object: NSApp)
  }

  @objc private func onAppBecameActive() {
    guard isPickerShowing else { return }
    hideMainWindow()
    panel?.makeKeyAndOrderFront(nil)
  }

  private func hideMainWindow() {
    for w in NSApp.windows where !(w is NSPanel) {
      if w.isVisible { w.orderOut(nil) }
    }
  }

  private func loadEntries(showPlaceholder: Bool) {
    if showPlaceholder {
      renderList(placeholder: "正在加载密码库条目…")
    }
    sharedAutofillBridge?.bridgeChannel?.invokeMethod("listAutoTypeEntries", arguments: ["onlyTotp": self.totpOnly]) { [weak self] response in
      guard let self = self else { return }
      DispatchQueue.main.async {
        guard let p = self.panel, p.isVisible else { return }
        guard let dict = response as? [String: Any], dict["unlocked"] as? Bool == true,
              let rawItems = dict["items"] as? [[String: Any]] else {
          self.isUnlockedView = false
          self.passwordField?.isHidden = false
          self.searchField?.isHidden = true
          self.statusLabel?.stringValue = self.lastUnlockError ?? "密码库未解锁"
          if showPlaceholder {
            self.renderList(placeholder: "输入主密码后回车解锁，或点上方「解锁」尝试 Touch ID")
            self.panel?.makeFirstResponder(self.passwordField)
          }
          return
        }
        let items: [[String: String]] = rawItems.map { item in
          [
            "id": item["id"] as? String ?? "",
            "title": item["title"] as? String ?? "",
            "username": item["username"] as? String ?? "",
          ]
        }
        self.isUnlockedView = true
        self.lastUnlockError = nil
        self.passwordField?.stringValue = ""
        self.passwordField?.isHidden = true
        self.searchField?.isHidden = false
        self.statusLabel?.stringValue = "已解锁 · \(items.count) 个可选条目"
        self.allItems = items
        self.applyFilter()
      }
    }
  }

  @objc private func unlockTapped() {
    if isUnlockedView {
      loadEntries(showPlaceholder: true)
      return
    }
    let pwd = passwordField?.stringValue ?? ""
    passwordField?.stringValue = ""
    let usePassword = !pwd.isEmpty
    unlockButton?.isEnabled = false
    unlockButton?.title = "验证中…"
    let method = usePassword ? "unlockVaultWithPassword" : "unlockVaultForAutoType"
    let args: Any? = usePassword ? ["password": pwd] : nil
    sharedAutofillBridge?.bridgeChannel?.invokeMethod(method, arguments: args) { [weak self] result in
      guard let self = self else { return }
      DispatchQueue.main.async {
        self.unlockButton?.isEnabled = true
        self.unlockButton?.title = "解锁"
        guard let p = self.panel, p.isVisible else { return }
        if let dict = result as? [String: Any], dict["unlocked"] as? Bool == true {
          self.lastUnlockError = nil
          self.loadEntries(showPlaceholder: true)
        } else {
          self.lastUnlockError = usePassword ? "主密码错误或解锁失败，请重试" : "Touch ID 未完成，可输入主密码回车解锁"
          self.loadEntries(showPlaceholder: true)
        }
      }
    }
  }

  @objc private func refreshTapped() {
    loadEntries(showPlaceholder: true)
  }

  @objc private func searchChanged() { applyFilter() }

  @objc private func pickFirst() { pick(at: 0) }

  private func applyFilter() {
    let query = (searchField?.stringValue ?? "").trimmingCharacters(in: .whitespaces).lowercased()
    filteredItems = query.isEmpty ? allItems : allItems.filter {
      ($0["title"] ?? "").lowercased().contains(query) ||
      ($0["username"] ?? "").lowercased().contains(query)
    }
    let context = frontWindowContext.trimmingCharacters(in: .whitespaces)
    if !context.isEmpty, !filteredItems.isEmpty {
      filteredItems = filteredItems.enumerated().sorted { lhs, rhs in
        let ta = (lhs.element["title"] ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        let tb = (rhs.element["title"] ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        let ma = ta.count >= 2 && context.contains(ta)
        let mb = tb.count >= 2 && context.contains(tb)
        return ma != mb ? ma : lhs.offset < rhs.offset
      }.map { $0.element }
    }
    if filteredItems.isEmpty {
      renderList(placeholder: allItems.isEmpty ? (totpOnly ? "暂无配置了动态验证码(TOTP)的条目" : "暂无可用登录条目") : "没有匹配的条目")
    } else {
      renderList(placeholder: nil)
    }
  }

  private func renderList(placeholder: String?) {
    guard let doc = documentView, let scrollView = scrollView else { return }
    for sub in doc.subviews { sub.removeFromSuperview() }
    let rowWidth = scrollView.contentSize.width - 4
    if let placeholder = placeholder {
      let label = NSTextField(frame: NSRect(x: 12, y: 20, width: rowWidth - 24, height: 24))
      label.stringValue = placeholder
      label.isEditable = false
      label.isBezeled = false
      label.drawsBackground = false
      label.font = NSFont.systemFont(ofSize: 13)
      label.textColor = .secondaryLabelColor
      doc.addSubview(label)
      doc.frame = NSRect(x: 0, y: 0, width: rowWidth, height: scrollView.contentSize.height)
      return
    }
    for (index, item) in filteredItems.enumerated() {
      let title = item["title"] ?? ""
      let username = item["username"] ?? ""
      let button = NSButton(title: "\(title)   |   \(username)", target: self, action: #selector(pickClicked(_:)))
      button.tag = index
      button.frame = NSRect(x: 2, y: CGFloat(index) * Self.rowStep + 3, width: rowWidth - 4, height: 34)
      button.bezelStyle = .rounded
      button.alignment = .left
      button.font = NSFont.systemFont(ofSize: 13)
      button.lineBreakMode = .byTruncatingTail
      doc.addSubview(button)
    }
    let docHeight = max(scrollView.contentSize.height, CGFloat(filteredItems.count) * Self.rowStep + 8)
    doc.frame = NSRect(x: 0, y: 0, width: rowWidth, height: docHeight)
  }

  @objc private func pickClicked(_ sender: NSButton) {
    pick(at: sender.tag)
  }

  func pick(at index: Int) {
    guard index >= 0, index < filteredItems.count else { return }
    let entryId = filteredItems[index]["id"] ?? ""
    guard !entryId.isEmpty else { return }
    panel?.close()
    panel = nil

    if let pid = sourceAppPid, pid != ProcessInfo.processInfo.processIdentifier,
       let app = NSRunningApplication(processIdentifier: pid) {
      app.activate(options: [.activateIgnoringOtherApps])
    }
    let targetService = totpOnly ? sharedTotpService : sharedAutoTypeService
    DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
      targetService.replay(entryId: entryId)
    }
  }
}

private enum MacDeviceUnlockError: LocalizedError {
  case deviceUnavailable
  case invalidArguments
  case invalidBinding

  var errorDescription: String? {
    switch self {
    case .deviceUnavailable:
      return "此 Mac 没有可用的 Secure Enclave"
    case .invalidArguments:
      return "设备解锁参数无效"
    case .invalidBinding:
      return "设备解锁信息已失效"
    }
  }
}

private struct MacDeviceUnlockEnvelope: Codable {
  let version: Int
  let vaultId: String
  let privateKey: Data
  let peerPublicKey: Data
  let salt: Data
  let sealedVaultKey: Data
}

private final class MacDeviceUnlock {
  private static let channelName = "app.pinevault.client/device_unlock_macos"
  private static let sharedInfo = Data("PineVault macOS device unlock v1".utf8)

  static func register(with controller: FlutterViewController) {
    let channel = FlutterMethodChannel(
      name: channelName,
      binaryMessenger: controller.engine.binaryMessenger
    )
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "isAvailable":
        result(SecureEnclave.isAvailable)
      case "enable":
        guard
          let arguments = call.arguments as? [String: Any],
          let vaultId = arguments["vaultId"] as? String,
          let typedKey = arguments["vaultKey"] as? FlutterStandardTypedData
        else {
          result(flutterError(for: MacDeviceUnlockError.invalidArguments))
          return
        }
        perform(result: result) {
          try enable(vaultId: vaultId, vaultKey: typedKey.data)
          return nil
        }
      case "read":
        guard
          let arguments = call.arguments as? [String: Any],
          let vaultId = arguments["vaultId"] as? String
        else {
          result(flutterError(for: MacDeviceUnlockError.invalidArguments))
          return
        }
        perform(result: result) {
          FlutterStandardTypedData(bytes: try read(vaultId: vaultId))
        }
      case "disable":
        perform(result: result) {
          try disable()
          return nil
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private static func enable(vaultId: String, vaultKey: Data) throws {
    guard SecureEnclave.isAvailable else {
      throw MacDeviceUnlockError.deviceUnavailable
    }

    let context = authenticationContext(reason: "验证身份以开启松匣设备解锁")
    var accessError: Unmanaged<CFError>?
    guard let accessControl = SecAccessControlCreateWithFlags(
      nil,
      kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
      [.privateKeyUsage, .userPresence],
      &accessError
    ) else {
      if let error = accessError?.takeRetainedValue() {
        throw error
      }
      throw MacDeviceUnlockError.invalidBinding
    }

    let privateKey = try SecureEnclave.P256.KeyAgreement.PrivateKey(
      accessControl: accessControl,
      authenticationContext: context
    )
    let peerPrivateKey = P256.KeyAgreement.PrivateKey()
    let salt = try randomData(count: 32)
    let sharedSecret = try privateKey.sharedSecretFromKeyAgreement(
      with: peerPrivateKey.publicKey
    )
    let symmetricKey = sharedSecret.hkdfDerivedSymmetricKey(
      using: SHA256.self,
      salt: salt,
      sharedInfo: sharedInfo,
      outputByteCount: 32
    )
    let sealed = try AES.GCM.seal(vaultKey, using: symmetricKey)
    guard let combined = sealed.combined else {
      throw MacDeviceUnlockError.invalidBinding
    }

    let envelope = MacDeviceUnlockEnvelope(
      version: 1,
      vaultId: vaultId,
      privateKey: privateKey.dataRepresentation,
      peerPublicKey: peerPrivateKey.publicKey.x963Representation,
      salt: salt,
      sealedVaultKey: combined
    )
    let encoded = try JSONEncoder().encode(envelope)
    let file = try bindingFile()
    try FileManager.default.createDirectory(
      at: file.deletingLastPathComponent(),
      withIntermediateDirectories: true
    )
    try encoded.write(to: file, options: .atomic)
  }

  private static func read(vaultId: String) throws -> Data {
    guard SecureEnclave.isAvailable else {
      throw MacDeviceUnlockError.deviceUnavailable
    }
    let envelope = try JSONDecoder().decode(
      MacDeviceUnlockEnvelope.self,
      from: Data(contentsOf: try bindingFile())
    )
    guard envelope.version == 1, envelope.vaultId == vaultId else {
      throw MacDeviceUnlockError.invalidBinding
    }

    let context = authenticationContext(reason: "验证身份以解锁松匣")
    let privateKey = try SecureEnclave.P256.KeyAgreement.PrivateKey(
      dataRepresentation: envelope.privateKey,
      authenticationContext: context
    )
    let peerPublicKey = try P256.KeyAgreement.PublicKey(
      x963Representation: envelope.peerPublicKey
    )
    let sharedSecret = try privateKey.sharedSecretFromKeyAgreement(
      with: peerPublicKey
    )
    let symmetricKey = sharedSecret.hkdfDerivedSymmetricKey(
      using: SHA256.self,
      salt: envelope.salt,
      sharedInfo: sharedInfo,
      outputByteCount: 32
    )
    let sealed = try AES.GCM.SealedBox(combined: envelope.sealedVaultKey)
    return try AES.GCM.open(sealed, using: symmetricKey)
  }

  private static func disable() throws {
    let file = try bindingFile()
    if FileManager.default.fileExists(atPath: file.path) {
      try FileManager.default.removeItem(at: file)
    }
  }

  private static func authenticationContext(reason: String) -> LAContext {
    let context = LAContext()
    context.localizedReason = reason
    context.localizedFallbackTitle = "使用系统密码"
    return context
  }

  private static func randomData(count: Int) throws -> Data {
    var data = Data(count: count)
    let status = data.withUnsafeMutableBytes { bytes in
      SecRandomCopyBytes(kSecRandomDefault, count, bytes.baseAddress!)
    }
    guard status == errSecSuccess else {
      throw MacDeviceUnlockError.invalidBinding
    }
    return data
  }

  private static func bindingFile() throws -> URL {
    guard let support = FileManager.default.urls(
      for: .applicationSupportDirectory,
      in: .userDomainMask
    ).first else {
      throw MacDeviceUnlockError.invalidBinding
    }
    guard let bundleId = Bundle.main.bundleIdentifier else {
      throw MacDeviceUnlockError.invalidBinding
    }
    return support
      .appendingPathComponent(bundleId, isDirectory: true)
      .appendingPathComponent("PineVault", isDirectory: true)
      .appendingPathComponent("device_unlock_macos.json", isDirectory: false)
  }

  private static func perform(
    result: @escaping FlutterResult,
    operation: @escaping () throws -> Any?
  ) {
    DispatchQueue.global(qos: .userInitiated).async {
      do {
        let value = try operation()
        DispatchQueue.main.async { result(value) }
      } catch {
        let flutterError = flutterError(for: error)
        DispatchQueue.main.async { result(flutterError) }
      }
    }
  }

  private static func flutterError(for error: Error) -> FlutterError {
    let nsError = error as NSError
    let code: String
    if error is MacDeviceUnlockError {
      switch error as! MacDeviceUnlockError {
      case .deviceUnavailable:
        code = "device_unavailable"
      case .invalidArguments:
        code = "invalid_arguments"
      case .invalidBinding:
        code = "binding_invalid"
      }
    } else if nsError.domain == LAError.errorDomain {
      code = "authentication_failed"
    } else {
      code = "device_unlock_failed"
    }
    return FlutterError(
      code: code,
      message: error.localizedDescription,
      details: nil
    )
  }
}
