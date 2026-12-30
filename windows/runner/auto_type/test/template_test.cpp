// Unit assertions for the Auto-Type template parser.
// Build and run on macOS/Linux (non-Windows stubs are exercised too):
//
//   clang++ -std=c++17 -Wall -Wextra -I ../ \
//     ../auto_type_template.cpp ../auto_type.cpp template_test.cpp \
//     -o /tmp/pinevault_auto_type_test && /tmp/pinevault_auto_type_test
//
#include <cassert>
#include <iostream>
#include <string>
#include <vector>

#include "../auto_type.h"
#include "../auto_type_template.h"

namespace pinevault::autotype {
namespace {

static int checks = 0;
static int failures = 0;

#define CHECK(cond)                                                       \
  do {                                                                    \
    ++checks;                                                             \
    if (!(cond)) {                                                        \
      ++failures;                                                         \
      std::cerr << "FAIL " << __LINE__ << ": " << #cond << "\n";          \
    }                                                                     \
  } while (0)

void TestPlainTextMerging() {
  ParseResult r = ParseAutoTypeSequence("abcdef", "u", "p");
  CHECK(r.ok);
  CHECK(r.actions.size() == 1);
  CHECK(r.actions[0].type == ActionType::kText);
  CHECK(r.actions[0].text == "abcdef");

  // Plain text separated by a delay is not merged across the action boundary.
  ParseResult r2 = ParseAutoTypeSequence("abc{DELAY=10}def", "u", "p");
  CHECK(r2.ok);
  CHECK(r2.actions.size() == 3);
  CHECK(r2.actions[0].text == "abc");
  CHECK(r2.actions[1].type == ActionType::kDelay);
  CHECK(r2.actions[2].text == "def");
}

void TestPlaceholdersSubstituted() {
  ParseResult r = ParseAutoTypeSequence("{USERNAME}{ENTER}{PASSWORD}", "alice", "s3cret");
  CHECK(r.ok);
  CHECK(r.actions.size() == 3);
  CHECK(r.actions[0].type == ActionType::kText);
  CHECK(r.actions[0].text == "alice");
  CHECK(r.actions[0].secret == false);
  CHECK(r.actions[1].type == ActionType::kKey);
  CHECK(r.actions[1].key == KeyName::kEnter);
  CHECK(r.actions[2].type == ActionType::kText);
  CHECK(r.actions[2].text == "s3cret");
  CHECK(r.actions[2].secret == true);
}

void TestBracesEscaped() {
  ParseResult r = ParseAutoTypeSequence("a{{b}}c", "u", "p");
  CHECK(r.ok);
  CHECK(r.actions.size() == 1);
  CHECK(r.actions[0].text == "a{b}c");
}

void TestTotpPresent() {
  ParseResult r = ParseAutoTypeSequence("{USERNAME}{TAB}{TOTP}", "u", "p", "123456");
  CHECK(r.ok);
  CHECK(r.actions.size() == 3);
  CHECK(r.actions[2].type == ActionType::kText);
  CHECK(r.actions[2].text == "123456");
  CHECK(r.actions[2].secret == true);
}

void TestTotpEmptyDropsAdjacentSeparatorBefore() {
  // {TAB} right before the empty {TOTP} must be cleaned up.
  ParseResult r = ParseAutoTypeSequence("{USERNAME}{TAB}{TOTP}", "u", "p", "");
  CHECK(r.ok);
  CHECK(r.actions.size() == 1);
  CHECK(r.actions[0].text == "u");
}

void TestTotpEmptyDropsAdjacentSeparatorAfter() {
  // {TAB} right after the empty {TOTP} must be skipped.
  ParseResult r = ParseAutoTypeSequence("{TOTP}{TAB}{USERNAME}", "u", "p", "");
  CHECK(r.ok);
  CHECK(r.actions.size() == 1);
  CHECK(r.actions[0].text == "u");
}

void TestTotpEmptyRejectedWhenNotAllowed() {
  ParseOptions opts;
  opts.allow_empty_totp = false;
  ParseResult r = ParseAutoTypeSequence("{USERNAME}{TOTP}", "u", "p", "", opts);
  CHECK(!r.ok);
  CHECK(r.error.find("TOTP") != std::string::npos);
}

void TestDelayBounds() {
  ParseResult zero = ParseAutoTypeSequence("{DELAY=0}", "u", "p");
  CHECK(zero.ok);
  CHECK(zero.actions[0].delay_ms == 0);

  ParseResult max = ParseAutoTypeSequence("{DELAY=5000}", "u", "p");
  CHECK(max.ok);
  CHECK(max.actions[0].delay_ms == 5000);

  ParseResult too_big = ParseAutoTypeSequence("{DELAY=5001}", "u", "p");
  CHECK(!too_big.ok);
  CHECK(too_big.error.find("range") != std::string::npos);

  ParseResult negative = ParseAutoTypeSequence("{DELAY=-1}", "u", "p");
  CHECK(!negative.ok);

  ParseResult non_numeric = ParseAutoTypeSequence("{DELAY=abc}", "u", "p");
  CHECK(!non_numeric.ok);

  ParseResult missing_value = ParseAutoTypeSequence("{DELAY}", "u", "p");
  CHECK(!missing_value.ok);
}

void TestUnknownPlaceholderRejected() {
  ParseResult r = ParseAutoTypeSequence("{USERNAME}{FOO}", "u", "p");
  CHECK(!r.ok);
  CHECK(r.error.find("FOO") != std::string::npos);
}

void TestMalformedBracesRejected() {
  ParseResult unterminated = ParseAutoTypeSequence("abc {USERNAME", "u", "p");
  CHECK(!unterminated.ok);

  ParseResult bare_close = ParseAutoTypeSequence("abc }", "u", "p");
  CHECK(!bare_close.ok);
}

void TestUtf8ChineseTextPreserved() {
  const std::string kChinese = "你好，世界 🔑";
  ParseResult r = ParseAutoTypeSequence(kChinese, "u", "p");
  CHECK(r.ok);
  CHECK(r.actions.size() == 1);
  CHECK(r.actions[0].text == kChinese);
}

void TestEmptyFieldWarnings() {
  ParseResult pwd = ParseAutoTypeSequence("{PASSWORD}", "u", "");
  CHECK(pwd.ok);
  CHECK(pwd.warn_only);
  CHECK(!pwd.warnings.empty());
  CHECK(pwd.actions[0].text.empty());
  CHECK(pwd.actions[0].secret);

  ParseResult user = ParseAutoTypeSequence("{USERNAME}", "", "p");
  CHECK(user.ok);
  CHECK(user.warn_only);
  CHECK(!user.warnings.empty());
}

void TestKeyTokens() {
  ParseResult r = ParseAutoTypeSequence("{TAB}{ENTER}{SPACE}{BACKSPACE}{ESC}", "u", "p");
  CHECK(r.ok);
  CHECK(r.actions.size() == 5);
  CHECK(r.actions[0].key == KeyName::kTab);
  CHECK(r.actions[1].key == KeyName::kEnter);
  CHECK(r.actions[2].key == KeyName::kSpace);
  CHECK(r.actions[3].key == KeyName::kBackspace);
  CHECK(r.actions[4].key == KeyName::kEscape);

  CHECK(KeyNameToString(KeyName::kTab) == "TAB");
  CHECK(KeyNameToString(KeyName::kEnter) == "ENTER");
  CHECK(KeyNameToString(KeyName::kSpace) == "SPACE");
  CHECK(KeyNameToString(KeyName::kBackspace) == "BACKSPACE");
  CHECK(KeyNameToString(KeyName::kEscape) == "ESC");
}

void TestJsonSerializationAndRedaction() {
  ParseResult r = ParseAutoTypeSequence("{USERNAME}{ENTER}{PASSWORD}", "alice", "s3cret");
  CHECK(r.ok);

  const std::string plain = SerializeResultToJson(r, /*redact=*/false);
  CHECK(plain.find("\"type\":\"key\",\"key\":\"ENTER\"") != std::string::npos);
  CHECK(plain.find("alice") != std::string::npos);
  CHECK(plain.find("s3cret") != std::string::npos);

  const std::string redacted = SerializeResultToJson(r, /*redact=*/true);
  CHECK(redacted.find("alice") != std::string::npos);   // username not secret
  CHECK(redacted.find("s3cret") == std::string::npos);  // password masked
  CHECK(redacted.find("***") != std::string::npos);

  ParseResult delayed = ParseAutoTypeSequence("x{DELAY=200}", "u", "p");
  const std::string dj = SerializeActionsToJson(delayed.actions);
  CHECK(dj.find("\"type\":\"delay\",\"delayMs\":200") != std::string::npos);
}

void TestNonWindowsControllerStubs() {
  AutoTypeController controller;
  CHECK(controller.IsPlatformSupported() == false);

  ControllerResult started = controller.Start(HotKeyConfig{}, nullptr, nullptr);
  CHECK(started.status == ControllerStatus::kNotSupported);
  CHECK(started.message == "not_supported_on_this_platform");
  CHECK(controller.IsRunning() == false);

  std::vector<Action> actions;
  ControllerResult ran = controller.RunAgainstForeground(actions, nullptr);
  CHECK(ran.status == ControllerStatus::kNotSupported);
  CHECK(ran.message == "not_supported_on_this_platform");

  // Clipboard stubs must be no-ops on this platform.
  controller.RememberClipboardSecret("secret");
  controller.ClearClipboardIfSecretMatches();
  controller.Stop();
}

}  // namespace
}  // namespace pinevault::autotype

int main() {
  using namespace pinevault::autotype;

  TestPlainTextMerging();
  TestPlaceholdersSubstituted();
  TestBracesEscaped();
  TestTotpPresent();
  TestTotpEmptyDropsAdjacentSeparatorBefore();
  TestTotpEmptyDropsAdjacentSeparatorAfter();
  TestTotpEmptyRejectedWhenNotAllowed();
  TestDelayBounds();
  TestUnknownPlaceholderRejected();
  TestMalformedBracesRejected();
  TestUtf8ChineseTextPreserved();
  TestEmptyFieldWarnings();
  TestKeyTokens();
  TestJsonSerializationAndRedaction();
  TestNonWindowsControllerStubs();

  std::cout << "Checks: " << checks << ", failures: " << failures << "\n";
  if (failures != 0) return 1;
  std::cout << "ALL AUTO-TYPE TEMPLATE TESTS PASSED\n";
  return 0;
}
