//
//  AutoTypeService.swift
//  PineVault
//
//  macOS auto-type: accessibility permission check, global hotkey registration
//  (Carbon), frontmost window title inspection, and background replay of the
//  parsed action sequence through Quartz virtual events.
//
//  This file deliberately does not read or write the password to the clipboard.
//  Credentials are supplied by an injected provider closure; the service has no
//  direct dependency on any keychain/credentials model class.
//

import AppKit
import Carbon
import Foundation

/// A registered global hotkey: virtual key code + modifier flags.
public struct AutoTypeHotKey: Equatable {
  /// Carbon virtual key code, e.g. `kVK_ANSI_A`.
  public var keyCode: UInt16
  /// Carbon modifier flags, e.g. `UInt32(controlKey) | UInt32(optionKey)`.
  public var modifiers: UInt32

  public init(keyCode: UInt16, modifiers: UInt32) {
    self.keyCode = keyCode
    self.modifiers = modifiers
  }

  /// Default hotkey: Ctrl + Option + A.
  public static let `default` = AutoTypeHotKey(
    keyCode: UInt16(kVK_ANSI_A),
    modifiers: UInt32(controlKey) | UInt32(optionKey)
  )
}

/// Completion callback delivering resolved credentials as
/// `(username, password, totp)`, or nil to cancel auto-type.
public typealias AutoTypeCredentialCompletion = ((String, String, String?)?) -> Void

/// Closure-based credentials provider: receives the frontmost window title and
/// asynchronously invokes the completion with credentials.
public typealias AutoTypeCredentialRequester = (String?, @escaping AutoTypeCredentialCompletion) -> Void

/// Drives auto-type after the credentials provider resolves a match.
public final class AutoTypeService {

  // MARK: - Configuration

  /// Template expanded by `AutoTypeSequenceBuilder`; defaults to the built-in one.
  public var template: String = AutoTypeSequenceBuilder.defaultTemplate
  public var overrideTemplate: String?

  /// Pause after hiding the own window before injecting, in seconds.
  public var preInjectionDelay: TimeInterval = 0.25

  /// Pause between replayed tokens, clamped to 20–50 ms.
  public var tokenInterval: TimeInterval = 0.030 {
    didSet {
      tokenInterval = min(0.050, max(0.020, tokenInterval))
    }
  }

  /// Pause between individual characters inside one `text` token, in seconds.
  public var characterInterval: TimeInterval = 0.010

  // MARK: - Injected callbacks

  /// Callback that hides this app's own window before injection.
  /// Called on the main thread before the background replay starts.
  public var onHideWindow: (() -> Void)?

  /// Synchronous/closure-based credentials provider.
  ///
  /// - Parameter windowTitle: Title of the frontmost window, if available.
  /// - Parameter completion: Invoke with `(username, password, totp)` or `nil`
  ///   to cancel the auto-type. The closure may be called asynchronously.
  public var requestCredentials: AutoTypeCredentialRequester?

  /// Async credentials provider. Preferred over `requestCredentials` when set.
  /// Receives the frontmost window title and returns the credential tuple or nil.
  public var credentialProvider: ((String?) async -> (String, String, String?)?)?

  /// Optional rule matcher: return `false` to skip auto-type for this title.
  /// Runs before the credentials provider is consulted.
  public var titleRuleMatcher: ((String?) -> Bool)?

  /// Receives parse/injection errors; never touches the clipboard.
  public var injectionErrorHandler: ((Error) -> Void)?

  /// 待回放的条目标识（由 Dart 经 `triggerMacAutoType` 传入；热键路径为空串）。
  public var pendingEntryId: String = ""

  // MARK: - Hotkey state

  var hotKey: AutoTypeHotKey
  private var hotKeyRef: EventHotKeyRef?
  private var eventHandler: EventHandlerRef?
  private var eventTarget: EventTargetRef?

  private let hotKeySignature: OSType = 0x50564154 // "PVAT"
  private let hotKeyID: UInt32

  // MARK: - Lifecycle

  public init(hotKey: AutoTypeHotKey = .default, hotKeyID: UInt32 = 1) {
    self.hotKey = hotKey
    self.hotKeyID = hotKeyID
  }

  deinit {
    stop()
  }

  // MARK: - Accessibility permission

  /// Whether this process already has the Accessibility (assistive) permission.
  public static func hasAccessibilityPermission() -> Bool {
    return AXIsProcessTrusted()
  }

  /// Prompts the user to grant the Accessibility permission via the system
  /// preferences sheet (kAXTrustedCheckOptionPrompt). Does not open any URL.
  public static func requestAccessibilityPermission() {
    let options: [CFString: Any] = [
      kAXTrustedCheckOptionPrompt.takeUnretainedValue() as CFString: true
    ]
    _ = AXIsProcessTrustedWithOptions(options as CFDictionary)
  }

  // MARK: - Hotkey registration

  /// Registers the global hotkey. Re-registering is safe: any prior
  /// registration is unregistered first.
  public func start() throws {
    stop()

    let eventTarget = GetApplicationEventTarget()
    self.eventTarget = eventTarget

    var eventSpec = EventTypeSpec(
      eventClass: UInt32(kEventClassKeyboard),
      eventKind: UInt32(kEventHotKeyPressed)
    )

    let callback: EventHandlerProcPtr = { _, eventRef, userData -> OSStatus in
      guard let userData = userData, let eventRef = eventRef else { return noErr }
      let service = Unmanaged<AutoTypeService>.fromOpaque(userData).takeUnretainedValue()
      var pressedID = EventHotKeyID()
      let paramStatus = GetEventParameter(
        eventRef,
        EventParamName(kEventParamDirectObject),
        EventParamType(typeEventHotKeyID),
        nil,
        MemoryLayout<EventHotKeyID>.size,
        nil,
        &pressedID
      )
      guard paramStatus == noErr, pressedID.id == service.hotKeyID else { return noErr }
      service.handleHotKeyPressed()
      return noErr
    }

    let installStatus = InstallEventHandler(
      eventTarget,
      callback,
      1,
      &eventSpec,
      Unmanaged.passUnretained(self).toOpaque(),
      &eventHandler
    )
    guard installStatus == noErr else {
      throw AutoTypeServiceError.hotkeyInstallFailed(installStatus)
    }

    let hotKeyID = EventHotKeyID(signature: hotKeySignature, id: self.hotKeyID)
    let registerStatus = RegisterEventHotKey(
      UInt32(hotKey.keyCode),
      hotKey.modifiers,
      hotKeyID,
      eventTarget,
      0,
      &self.hotKeyRef
    )
    guard registerStatus == noErr else {
      RemoveEventHandler(eventHandler)
      eventHandler = nil
      throw AutoTypeServiceError.hotkeyRegisterFailed(registerStatus)
    }
  }

  /// Unregisters the hotkey and removes its event handler.
  public func stop() {
    if let ref = hotKeyRef {
      UnregisterEventHotKey(ref)
      hotKeyRef = nil
    }
    if let handler = eventHandler {
      RemoveEventHandler(handler)
      eventHandler = nil
    }
    eventTarget = nil
  }

  /// Replaces the current hotkey (unregister old, register new).
  public func updateHotKey(_ newHotKey: AutoTypeHotKey) throws {
    hotKey = newHotKey
    try start()
  }

  // MARK: - Hotkey dispatch

  public var onPickEntryRequested: (() -> Void)?
  public var isHotKeyActive: Bool { hotKeyRef != nil }

  private func handleHotKeyPressed() {
    if let onPickEntryRequested = onPickEntryRequested {
      DispatchQueue.main.async { onPickEntryRequested() }
      return
    }
    replay(entryId: "")
  }

  /// 程序化触发回放（与全局热键走同一凭据解析 + 注入路径）。
  /// - Parameter entryId: Dart 侧指定的条目标识；热键路径传空串。
  public func replay(entryId: String) {
    pendingEntryId = entryId
    DispatchQueue.main.async {
      let title = self.currentFrontWindowTitle()

      if let matcher = self.titleRuleMatcher, !matcher(title) {
        return
      }

      let finish: AutoTypeCredentialCompletion = { credentials in
        guard let credentials = credentials else { return }
        self.beginInjection(
          username: credentials.0,
          password: credentials.1,
          totp: credentials.2
        )
      }

      if let provider = self.credentialProvider {
        Task {
          let credentials = await provider(title)
          finish(credentials)
        }
      } else if let requester = self.requestCredentials {
        requester(title, finish)
      }
    }
  }

  // MARK: - Frontmost window title

  /// Reads the frontmost application's focused window title via the AX API.
  func currentFrontWindowTitle() -> String? {
    guard let frontApp = NSWorkspace.shared.frontmostApplication else {
      return nil
    }
    let appElement = AXUIElementCreateApplication(frontApp.processIdentifier)

    var focusedWindow: CFTypeRef?
    let focusError = AXUIElementCopyAttributeValue(
      appElement,
      kAXFocusedWindowAttribute as CFString,
      &focusedWindow
    )

    if focusError == .success,
      let windowElement = focusedWindow as! AXUIElement? {
      var windowTitle: CFTypeRef?
      let titleError = AXUIElementCopyAttributeValue(
        windowElement,
        kAXTitleAttribute as CFString,
        &windowTitle
      )
      if titleError == .success, let title = windowTitle as? String {
        return title
      }
    }

    // Fall back to the application-level title.
    var appTitle: CFTypeRef?
    let appError = AXUIElementCopyAttributeValue(
      appElement,
      kAXTitleAttribute as CFString,
      &appTitle
    )
    return appError == .success ? (appTitle as? String) : nil
  }

  // MARK: - Injection

  private func beginInjection(username: String, password: String, totp: String?) {
    // Hide this app's window on the main thread before the background replay.
    onHideWindow?()

    let workQueue = DispatchQueue.global(qos: .userInitiated)
    workQueue.asyncAfter(deadline: .now() + preInjectionDelay) { [weak self] in
      guard let self = self else { return }
      do {
        let actions = try AutoTypeSequenceBuilder.parse(
          template: self.overrideTemplate ?? self.template,
          username: username,
          password: password,
          totp: totp
        )
        let source = CGEventSource(stateID: .privateState)
        for action in actions {
          self.dispatch(action: action, source: source)
          usleep(UInt32(self.tokenInterval * 1_000_000))
        }
      } catch {
        self.injectionErrorHandler?(error)
      }
    }
  }

  private func dispatch(action: AutoTypeAction, source: CGEventSource?) {
    switch action {
    case .text(let text):
      dispatchText(text, source: source)
    case .key(let keyCode, _):
      dispatchVirtualKey(keyCode, source: source)
    case .delay(let ms):
      usleep(UInt32(max(0, ms)) * 1000)
    }
  }

  /// Types a text token one character at a time, sending each character's
  /// UTF-16 code units through `CGEvent.keyboardSetUnicodeString` so that
  /// Chinese characters, emoji, symbols and non-US layouts are handled.
  private func dispatchText(_ text: String, source: CGEventSource?) {
    for character in text {
      var units = Array(character.utf16)
      guard !units.isEmpty else { continue }

      guard let keyDown = CGEvent(
        keyboardEventSource: source,
        virtualKey: 0,
        keyDown: true
      ) else { continue }
      keyDown.flags = []
      keyDown.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
      keyDown.post(tap: .cghidEventTap)

      guard let keyUp = CGEvent(
        keyboardEventSource: source,
        virtualKey: 0,
        keyDown: false
      ) else { continue }
      keyUp.flags = []
      keyUp.keyboardSetUnicodeString(stringLength: units.count, unicodeString: &units)
      keyUp.post(tap: .cghidEventTap)

      usleep(UInt32(characterInterval * 1_000_000))
    }
  }

  /// Sends a virtual key down/up pair for a Carbon key code.
  private func dispatchVirtualKey(_ keyCode: UInt16, source: CGEventSource?) {
    guard let keyDown = CGEvent(
      keyboardEventSource: source,
      virtualKey: keyCode,
      keyDown: true
    ) else { return }
    keyDown.flags = []
    keyDown.post(tap: .cghidEventTap)

    guard let keyUp = CGEvent(
      keyboardEventSource: source,
      virtualKey: keyCode,
      keyDown: false
    ) else { return }
    keyUp.flags = []
    keyUp.post(tap: .cghidEventTap)
  }
}

/// Service-level errors (hotkey registration failures).
public enum AutoTypeServiceError: Error, Equatable {
  case hotkeyInstallFailed(OSStatus)
  case hotkeyRegisterFailed(OSStatus)
}

