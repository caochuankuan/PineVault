#ifndef RUNNER_AUTO_TYPE_TEMPLATE_H_
#define RUNNER_AUTO_TYPE_TEMPLATE_H_

#include <cstdint>
#include <functional>
#include <string>
#include <vector>

namespace pinevault::autotype {

// Action types produced by the template parser. kText carries UTF-8 text,
// kKey a logical keyboard key, kDelay a pause in milliseconds.
enum class ActionType : uint8_t {
  kText,
  kKey,
  kDelay,
};

// Logical key names that are stable across platforms; the Windows sender
// maps these to Win32 virtual-key codes.
enum class KeyName : uint8_t {
  kTab,
  kEnter,
  kSpace,
  kBackspace,
  kEscape,
};

// Canonical uppercase spelling used in JSON and error messages.
std::string KeyNameToString(KeyName key);

// Case-insensitive lookup. Returns false for unknown spellings.
bool KeyNameFromString(const std::string& spelling, KeyName& out);

struct Action {
  ActionType type = ActionType::kText;

  // UTF-8 text for kText.
  std::string text;

  // Valid for kKey.
  KeyName key = KeyName::kEnter;

  // Valid for kDelay, milliseconds, 0..5000.
  int delay_ms = 0;

  // True when the content originated from {PASSWORD} or {TOTP}. The JSON
  // redactor uses this flag to avoid leaking secrets into logs.
  bool secret = false;
};

struct ParseOptions {
  // When true and the template references {TOTP} but totp is empty, the
  // placeholder (and an adjacent TAB/ENTER used as a field separator) is
  // dropped. When false, an empty TOTP is a parse error.
  bool allow_empty_totp = true;

  // Delay bounds in milliseconds (0..5000 by default, anti-DoS guard).
  int min_delay_ms = 0;
  int max_delay_ms = 5000;
};

struct ParseResult {
  bool ok = false;
  std::string error;

  // Set when a referenced field was empty (username/password). The parse
  // still succeeds so a caller may type a single field; the Flutter side
  // should surface the warning.
  bool warn_only = false;
  std::vector<std::string> warnings;

  std::vector<Action> actions;
};

// Alias matching the public API contract.
using AutoTypeSequenceResult = ParseResult;

// Parses an Auto-Type template.
//
// Supported placeholders:
//   {USERNAME}  substitutes username
//   {PASSWORD}  substitutes password (marked secret)
//   {TOTP}      substitutes totp (marked secret); behavior on empty per opts
//   {TAB} {ENTER} {SPACE} {BACKSPACE} {ESC}
//   {DELAY=<ms>} pause, clamped-validated to min_delay_ms..max_delay_ms
//
// Escapes: {{ -> literal '{', }} -> literal '}'.
// Unknown {PLACEHOLDER} and malformed braces are parse errors; unknown text
// is never forwarded blindly to the target field.
ParseResult ParseAutoTypeSequence(const std::string& tpl,
                                  const std::string& username,
                                  const std::string& password,
                                  const std::string& totp = "",
                                  const ParseOptions& opts = {});

// Serializes actions to JSON. When redact is true, secret kText contents
// are replaced with "***"; use the redacted form for logs and the plain
// form only for in-process MethodChannel previews.
std::string SerializeActionsToJson(const std::vector<Action>& actions,
                                   bool redact = false);

// Serializes a full parse result (ok, warnings, actions) to JSON.
std::string SerializeResultToJson(const ParseResult& result, bool redact = false);

}  // namespace pinevault::autotype

#endif  // RUNNER_AUTO_TYPE_TEMPLATE_H_
