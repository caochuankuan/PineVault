//
//  AutoTypeSequence.swift
//  PineVault
//
//  Pure Foundation (no AppKit / Carbon) template parser for auto-type.
//  Produces an ordered list of typed actions that the auto-type service
//  can replay against a frontmost application.
//

import Foundation

/// A single action in the expanded auto-type sequence.
public enum AutoTypeAction: Equatable {
  /// A run of literal characters to be typed as Unicode text.
  case text(String)
  /// A virtual key press identified by a Carbon virtual key code.
  case key(keyCode: UInt16, name: String)
  /// A pause before the next action, in milliseconds.
  case delay(ms: Int)
}

/// Errors thrown by the auto-type template parser.
public enum AutoTypeSequenceError: Error, Equatable {
  /// The placeholder name is not one of the supported tokens.
  case unknownPlaceholder(String)
  /// A `{` was never closed by a matching `}`.
  case unclosedPlaceholder
  /// The template references `{TOTP}` but no TOTP secret/value was provided.
  case missingTOTP
  /// A placeholder name is empty or contains unsupported characters.
  case malformedPlaceholder(String)
}

/// Parses an auto-type template into a replayable action sequence.
///
/// Supported placeholders:
/// - `{USERNAME}`: the account username
/// - `{PASSWORD}`: the account password
/// - `{TOTP}`: the current TOTP code (optional; requires a non-nil value)
/// - `{TAB}`: Tab key press
/// - `{ENTER}`: Return/Enter key press
///
/// Escaping:
/// - `{{` produces a literal `{`
/// - `}}` produces a literal `}`
///
/// Plain characters between placeholders are merged into a single
/// consecutive `text` action instead of being split per character.
public enum AutoTypeSequenceBuilder {
  /// Default template used when the caller does not supply one.
  public static let defaultTemplate = "{USERNAME}{TAB}{PASSWORD}{ENTER}"

  /// Carbon virtual key codes used by the built-in key tokens.
  public static let keyCodeTab: UInt16 = 48
  public static let keyCodeReturn: UInt16 = 36

  /// Expands `template` into an action sequence.
  ///
  /// - Parameters:
  ///   - template: The auto-type template, e.g. `{USERNAME}{TAB}{PASSWORD}{ENTER}`.
  ///   - username: Value substituted for `{USERNAME}`.
  ///   - password: Value substituted for `{PASSWORD}`.
  ///   - totp: Value substituted for `{TOTP}`; nil throws if `{TOTP}` appears.
  /// - Returns: The ordered list of actions to replay.
  /// - Throws: `AutoTypeSequenceError` for unknown/unclosed/malformed placeholders
  ///   or a missing TOTP value.
  public static func parse(
    template: String,
    username: String,
    password: String,
    totp: String?
  ) throws -> [AutoTypeAction] {
    var actions: [AutoTypeAction] = []
    var textBuffer: String = ""

    func flushText() {
      if !textBuffer.isEmpty {
        actions.append(.text(textBuffer))
        textBuffer.removeAll()
      }
    }

    var index = template.startIndex
    while index < template.endIndex {
      let character = template[index]

      if character == "{" {
        let next = template.index(after: index)
        if next < template.endIndex, template[next] == "{" {
          // Escaped opening brace: `{{` -> `{`
          textBuffer.append("{")
          index = template.index(next, offsetBy: 1)
          continue
        }
        guard let close = template.firstIndex(of: "}", after: next) else {
          throw AutoTypeSequenceError.unclosedPlaceholder
        }
        let name = String(template[next..<close])
        flushText()
        actions.append(try placeholderAction(
          name: name,
          username: username,
          password: password,
          totp: totp
        ))
        index = template.index(after: close)
      } else if character == "}" {
        let next = template.index(after: index)
        if next < template.endIndex, template[next] == "}" {
          // Escaped closing brace: `}}` -> `}`
          textBuffer.append("}")
          index = template.index(next, offsetBy: 1)
          continue
        }
        // A stray `}` outside an escaped pair is treated as a literal character.
        textBuffer.append("}")
        index = next
      } else {
        textBuffer.append(character)
        index = template.index(after: index)
      }
    }
    flushText()
    return actions
  }

  private static func placeholderAction(
    name: String,
    username: String,
    password: String,
    totp: String?
  ) throws -> AutoTypeAction {
    switch name {
    case "USERNAME":
      return .text(username)
    case "PASSWORD":
      return .text(password)
    case "TOTP":
      guard let totp = totp, !totp.isEmpty else {
        throw AutoTypeSequenceError.missingTOTP
      }
      return .text(totp)
    case "TAB":
      return .key(keyCode: keyCodeTab, name: "tab")
    case "ENTER":
      return .key(keyCode: keyCodeReturn, name: "enter")
    case "":
      throw AutoTypeSequenceError.malformedPlaceholder(name)
    default:
      throw AutoTypeSequenceError.unknownPlaceholder(name)
    }
  }
}

private extension String {
  /// Returns the first index of `character` strictly after `start`.
  func firstIndex(of character: Character, after start: Index) -> Index? {
    var cursor = start
    while cursor < endIndex {
      if self[cursor] == character {
        return cursor
      }
      cursor = index(after: cursor)
    }
    return nil
  }
}
