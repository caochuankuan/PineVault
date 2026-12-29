import Cocoa
import Carbon

private let prefsDomain = "app.pinevault.client" as CFString
private let configChangedNotify = "app.pinevault.hotkeyConfigChanged" as CFString

private struct HotKeySpec {
  let enabled: Bool
  let keyCode: UInt16
  let modifiers: UInt32
}

private class HotKeyMonitor {
  private var mainRef: EventHotKeyRef?
  private var totpRef: EventHotKeyRef?
  private var mainSpec: HotKeySpec?
  private var totpSpec: HotKeySpec?
  private var eventHandler: EventHandlerRef?
  private let signature: OSType = 0x5056484B // PVHK

  init() {
    installHandler()
  }

  private func installHandler() {
    var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
    InstallEventHandler(GetApplicationEventTarget(), { _, event, _ -> OSStatus in
      guard let event = event else { return OSStatus(eventNotHandledErr) }
      var hotKeyID = EventHotKeyID()
      guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &hotKeyID) == noErr else {
        return OSStatus(eventNotHandledErr)
      }
      if hotKeyID.id == 101 {
        HotKeyMonitor.shared.trigger(totp: false)
      } else if hotKeyID.id == 102 {
        HotKeyMonitor.shared.trigger(totp: true)
      }
      return noErr
    }, 1, &eventType, nil, &eventHandler)
  }

  static let shared = HotKeyMonitor()

  private func readBool(_ key: String) -> Bool {
    if let v = CFPreferencesCopyAppValue(key as CFString, prefsDomain) {
      return (v as? Bool) ?? false
    }
    return false
  }

  private func readHotKey(_ key: String, fallbackCode: UInt16, fallbackMods: UInt32) -> (UInt16, UInt32) {
    if let dict = CFPreferencesCopyAppValue(key as CFString, prefsDomain) as? [String: Any],
       let code = dict["keyCode"] as? Int,
       let mods = dict["modifiers"] as? Int {
      return (UInt16(code), UInt32(mods))
    }
    return (fallbackCode, fallbackMods)
  }

  func applyConfig() {
    CFPreferencesSynchronize(prefsDomain, kCFPreferencesCurrentUser, kCFPreferencesAnyHost)
    let mEnabled = readBool("pinevault.autoTypeHotkeyEnabled")
    let (mCode, mMods) = readHotKey("pinevault.mainHotKeyConfig", fallbackCode: UInt16(kVK_ANSI_A), fallbackMods: UInt32(controlKey) | UInt32(optionKey))
    let tEnabled = readBool("pinevault.totpHotKeyEnabled")
    let (tCode, tMods) = readHotKey("pinevault.totpHotKeyConfig", fallbackCode: UInt16(kVK_ANSI_T), fallbackMods: UInt32(controlKey) | UInt32(optionKey))

    let newMain = mEnabled ? HotKeySpec(enabled: true, keyCode: mCode, modifiers: mMods) : nil
    if newMain?.keyCode != mainSpec?.keyCode || newMain?.modifiers != mainSpec?.modifiers {
      if let ref = mainRef { UnregisterEventHotKey(ref); mainRef = nil }
      if let spec = newMain {
        var ref: EventHotKeyRef?
        RegisterEventHotKey(UInt32(spec.keyCode), spec.modifiers, EventHotKeyID(signature: signature, id: 101), GetApplicationEventTarget(), 0, &ref)
        mainRef = ref
      }
      mainSpec = newMain
    }

    let newTotp = tEnabled ? HotKeySpec(enabled: true, keyCode: tCode, modifiers: tMods) : nil
    if newTotp?.keyCode != totpSpec?.keyCode || newTotp?.modifiers != totpSpec?.modifiers {
      if let ref = totpRef { UnregisterEventHotKey(ref); totpRef = nil }
      if let spec = newTotp {
        var ref: EventHotKeyRef?
        RegisterEventHotKey(UInt32(spec.keyCode), spec.modifiers, EventHotKeyID(signature: signature, id: 102), GetApplicationEventTarget(), 0, &ref)
        totpRef = ref
      }
      totpSpec = newTotp
    }
  }

  func trigger(totp: Bool) {
    let center = DistributedNotificationCenter.default()
    if let running = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "app.pinevault.client" && !$0.isTerminated }) {
      // 确保松匣已连入桥接后再弹；若刚被拉起来引擎未就绪则由冷启动参数逻辑兜底
      center.postNotificationName(Notification.Name("app.pinevault.showAutoTypePicker"), object: nil, userInfo: ["mode": totp ? "totp" : "main"], deliverImmediately: true)
      _ = running
    } else {
      let exeURL = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
      let appURL = exeURL.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      let cfg = NSWorkspace.OpenConfiguration()
      cfg.arguments = [totp ? "--autotype-totp" : "--autotype-main"]
      cfg.activates = false
      NSWorkspace.shared.openApplication(at: appURL, configuration: cfg) { _, _ in }
    }
  }
}

// Darwin 通知 C 回调
private func onDarwinConfigChanged(_ center: CFNotificationCenter?, _ observer: UnsafeMutableRawPointer?, _ name: CFNotificationName?, _ object: UnsafeRawPointer?, _ userInfo: CFDictionary?) {
  DispatchQueue.main.async {
    HotKeyMonitor.shared.applyConfig()
  }
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
_ = HotKeyMonitor.shared

CFNotificationCenterAddObserver(
  CFNotificationCenterGetDarwinNotifyCenter(),
  nil,
  onDarwinConfigChanged,
  configChangedNotify,
  nil,
  .deliverImmediately
)

// 兜底轮询：2.5 秒同步一次配置（同时确保开机自启后配置就绪）
Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { _ in
  HotKeyMonitor.shared.applyConfig()
}

HotKeyMonitor.shared.applyConfig()
app.run()
