#include "auto_type_template.h"

#include <cctype>
#include <cstdio>
#include <ostream>
#include <sstream>

namespace pinevault::autotype {

namespace {

std::string Trim(const std::string& s) {
  size_t a = 0;
  while (a < s.size() && std::isspace(static_cast<unsigned char>(s[a]))) ++a;
  size_t b = s.size();
  while (b > a && std::isspace(static_cast<unsigned char>(s[b - 1]))) --b;
  return s.substr(a, b - a);
}

void AppendWarning(ParseResult& result, const std::string& message) {
  result.warn_only = true;
  result.warnings.push_back(message);
}

// Flushes pending plain text into a merged kText action.
void FlushText(std::string& pending, std::vector<Action>& actions) {
  if (pending.empty()) return;
  Action a;
  a.type = ActionType::kText;
  a.text = std::move(pending);
  actions.push_back(std::move(a));
  pending.clear();
}

bool IsSeparatorKey(const Action& a) {
  if (a.type != ActionType::kKey) return false;
  return a.key == KeyName::kTab || a.key == KeyName::kEnter;
}

}  // namespace

std::string KeyNameToString(KeyName key) {
  switch (key) {
    case KeyName::kTab: return "TAB";
    case KeyName::kEnter: return "ENTER";
    case KeyName::kSpace: return "SPACE";
    case KeyName::kBackspace: return "BACKSPACE";
    case KeyName::kEscape: return "ESC";
  }
  return "UNKNOWN";
}

bool KeyNameFromString(const std::string& spelling, KeyName& out) {
  std::string s;
  s.reserve(spelling.size());
  for (char c : spelling) s.push_back(static_cast<char>(std::toupper(static_cast<unsigned char>(c))));

  if (s == "TAB") { out = KeyName::kTab; return true; }
  if (s == "ENTER" || s == "RETURN") { out = KeyName::kEnter; return true; }
  if (s == "SPACE") { out = KeyName::kSpace; return true; }
  if (s == "BACKSPACE" || s == "BACK") { out = KeyName::kBackspace; return true; }
  if (s == "ESC" || s == "ESCAPE") { out = KeyName::kEscape; return true; }
  return false;
}

ParseResult ParseAutoTypeSequence(const std::string& tpl,
                                  const std::string& username,
                                  const std::string& password,
                                  const std::string& totp,
                                  const ParseOptions& opts) {
  ParseResult result;
  std::string pending;
  bool drop_next_separator = false;

  const size_t n = tpl.size();
  size_t i = 0;

  while (i < n) {
    const char c = tpl[i];

    // --- Escaped braces -----------------------------------------------------
    if (c == '{' && i + 1 < n && tpl[i + 1] == '{') {
      pending.push_back('{');
      i += 2;
      continue;
    }
    if (c == '}' && i + 1 < n && tpl[i + 1] == '}') {
      pending.push_back('}');
      i += 2;
      continue;
    }

    // --- Placeholder --------------------------------------------------------
    if (c == '{') {
      size_t close = tpl.find('}', i + 1);
      if (close == std::string::npos) {
        result.error = "Unterminated placeholder starting at offset " + std::to_string(i);
        return result;
      }
      const std::string token = Trim(tpl.substr(i + 1, close - i - 1));

      // Normalize to uppercase for matching; DELAY keeps its numeric suffix.
      std::string upper;
      upper.reserve(token.size());
      for (char ch : token) upper.push_back(static_cast<char>(std::toupper(static_cast<unsigned char>(ch))));

      if (upper == "USERNAME") {
        FlushText(pending, result.actions);
        if (username.empty()) {
          AppendWarning(result, "Username is empty; {USERNAME} resolves to empty text.");
        }
        Action a;
        a.type = ActionType::kText;
        a.text = username;
        result.actions.push_back(std::move(a));
      } else if (upper == "PASSWORD") {
        FlushText(pending, result.actions);
        if (password.empty()) {
          AppendWarning(result, "Password is empty; {PASSWORD} resolves to empty text.");
        }
        Action a;
        a.type = ActionType::kText;
        a.text = password;
        a.secret = true;
        result.actions.push_back(std::move(a));
      } else if (upper == "TOTP") {
        FlushText(pending, result.actions);
        if (totp.empty()) {
          if (!opts.allow_empty_totp) {
            result.error = "{TOTP} referenced but no TOTP code is available.";
            return result;
          }
          // Drop the placeholder and clean an adjacent separator so a
          // trailing TAB/ENTER does not land in the next field.
          if (!result.actions.empty() && IsSeparatorKey(result.actions.back())) {
            result.actions.pop_back();
          }
          drop_next_separator = true;
        } else {
          Action a;
          a.type = ActionType::kText;
          a.text = totp;
          a.secret = true;
          result.actions.push_back(std::move(a));
        }
      } else if (upper.rfind("DELAY=", 0) == 0) {
        FlushText(pending, result.actions);
        const std::string number = Trim(token.substr(6));
        if (number.empty()) {
          result.error = "{DELAY} requires a millisecond value, e.g. {DELAY=200}.";
          return result;
        }
        bool numeric = !number.empty();
        int value = 0;
        for (size_t k = 0; k < number.size(); ++k) {
          if (!std::isdigit(static_cast<unsigned char>(number[k]))) { numeric = false; break; }
          value = value * 10 + (number[k] - '0');
          if (value > opts.max_delay_ms) { numeric = false; break; }
        }
        if (!numeric || value < opts.min_delay_ms || value > opts.max_delay_ms) {
          result.error = "{DELAY=" + number + "} is out of range "
                         + std::to_string(opts.min_delay_ms) + ".."
                         + std::to_string(opts.max_delay_ms) + " ms.";
          return result;
        }
        Action a;
        a.type = ActionType::kDelay;
        a.delay_ms = value;
        result.actions.push_back(std::move(a));
      } else {
        KeyName key;
        if (KeyNameFromString(token, key)) {
          FlushText(pending, result.actions);
          if (drop_next_separator) {
            // This separator follows an empty dropped TOTP; skip it. Also
            // drop a separator kept immediately before the TOTP placeholder.
            drop_next_separator = false;
            if (!result.actions.empty() && IsSeparatorKey(result.actions.back())) {
              result.actions.pop_back();
            }
            i = close + 1;
            continue;
          }
          Action a;
          a.type = ActionType::kKey;
          a.key = key;
          result.actions.push_back(std::move(a));
        } else {
          result.error = "Unknown or unsupported placeholder: {" + token + "}";
          return result;
        }
      }

      i = close + 1;
      continue;
    }

    // --- Bare closing brace -------------------------------------------------
    if (c == '}') {
      result.error = "Unmatched '}' at offset " + std::to_string(i);
      return result;
    }

    // --- Plain text ---------------------------------------------------------
    pending.push_back(c);
    ++i;
  }

  FlushText(pending, result.actions);
  result.ok = true;
  return result;
}

namespace {

void AppendJsonString(std::ostream& out, const std::string& s, bool redact) {
  out << '"';
  if (redact) {
    out << "***";
  } else {
    for (unsigned char ch : s) {
      switch (ch) {
        case '"': out << "\\\""; break;
        case '\\': out << "\\\\"; break;
        case '\n': out << "\\n"; break;
        case '\r': out << "\\r"; break;
        case '\t': out << "\\t"; break;
        default:
          if (ch < 0x20) {
            char buf[8];
            std::snprintf(buf, sizeof(buf), "\\u%04x", ch);
            out << buf;
          } else {
            out << static_cast<char>(ch);
          }
      }
    }
  }
  out << '"';
}

}  // namespace

std::string SerializeActionsToJson(const std::vector<Action>& actions, bool redact) {
  std::ostringstream out;
  out << "{\"actions\":[";
  for (size_t k = 0; k < actions.size(); ++k) {
    const Action& a = actions[k];
    if (k > 0) out << ',';
    switch (a.type) {
      case ActionType::kText:
        out << "{\"type\":\"text\",\"text\":";
        AppendJsonString(out, a.text, redact && a.secret);
        out << ",\"secret\":" << (a.secret ? "true" : "false") << '}';
        break;
      case ActionType::kKey:
        out << "{\"type\":\"key\",\"key\":\"" << KeyNameToString(a.key) << "\"}";
        break;
      case ActionType::kDelay:
        out << "{\"type\":\"delay\",\"delayMs\":" << a.delay_ms << '}';
        break;
    }
  }
  out << "]}";
  return out.str();
}

std::string SerializeResultToJson(const ParseResult& result, bool redact) {
  std::ostringstream out;
  out << "{\"ok\":" << (result.ok ? "true" : "false")
      << ",\"warnOnly\":" << (result.warn_only ? "true" : "false");
  if (!result.error.empty()) {
    out << ",\"error\":";
    AppendJsonString(out, result.error, false);
  }
  out << ",\"warnings\":[";
  for (size_t k = 0; k < result.warnings.size(); ++k) {
    if (k > 0) out << ',';
    AppendJsonString(out, result.warnings[k], false);
  }
  out << "],\"actions\":";
  // Extract the raw array from the actions serializer: {"actions":[...]}
  const std::string actions_json = SerializeActionsToJson(result.actions, redact);
  const size_t lb = actions_json.find('[');
  const size_t rb = actions_json.rfind(']');
  out << actions_json.substr(lb, rb - lb + 1);
  out << '}';
  return out.str();
}

}  // namespace pinevault::autotype
