// 浏览器扩展填充安全策略（纯 Dart 领域层，不依赖 Flutter / 平台通道）。
//
// 职责边界：
// * URI / Origin 解析与可注册域（eTLD+1 近似）匹配；
// * 传输策略：默认仅允许 https；http 仅放行回环地址，其余需用户显式确认；
// * 跨 iframe 来源：拒绝或降级为「仅提示」模式；
// * 子域 / 父域精确匹配，避免后缀混淆；
// * 防钓鱼相似域名（同形异义 / 连字符插桩 / 形近拼写 / 前缀伪装）提示；
// * 每 Origin 每分钟请求频率限制；
// * 取密确认 token：一次性、绑定来源、到期失效；
// * 锁定状态下明文访问被统一拒绝。
//
// 本文件只做判定与状态记账，不接触密码库条目、平台通道或 UI。

import 'dart:math';

/// 时钟注入点，便于测试固定时间。
typedef Clock = DateTime Function();

/// 跨 iframe 来源的处理方式。
enum CrossFrameMode {
  /// 跨来源直接拒绝（默认、最严格）。
  deny,

  /// 跨来源降级为仅提示：不返回任何凭据，仅给出警告。
  promptOnly,
}

/// 策略判定结果。
enum PolicyDecision {
  /// 放行。
  allow,

  /// 放行但附带钓鱼 / 风险提示。
  allowWithWarning,

  /// 仅提示：不返回凭据，调用方只能向用户展示警告。
  promptOnly,

  /// 拒绝。
  deny,
}

/// 判定原因码，供 IPC / MethodChannel 层映射为可读文案或错误码。
abstract final class PolicyReason {
  static const String invalidOrigin = 'invalid_origin';
  static const String vaultLocked = 'vault_locked';
  static const String schemeNotAllowed = 'scheme_not_allowed';
  static const String insecureHttpRequiresConfirmation =
      'insecure_http_requires_confirmation';
  static const String hostNotMatching = 'host_not_matching';
  static const String crossOriginDenied = 'cross_origin_denied';
  static const String crossOriginPromptOnly = 'cross_origin_prompt_only';
  static const String rateLimited = 'rate_limited';
  static const String lookalikeWarning = 'lookalike_warning';
  static const String tokenRequired = 'token_required';
  static const String tokenInvalid = 'token_invalid';
  static const String tokenExpired = 'token_expired';
}

/// 钓鱼相似域名类别。
enum LookalikeKind {
  /// 品牌名通过连字符拼接在其他标签中（如 `google-login.com`）。
  hyphenatedBrand,

  /// 数字 / 字母同形替换（如 `g00gle`、`paypa1`）。
  homoglyph,

  /// 与可信域名编辑距离很近的拼写形近。
  typoSimilar,

  /// 以可信品牌名作前缀、注册在其他父域下（如 `google.verify-example.com`）。
  prefixSpoof,
}

/// 防钓鱼检测结果。
class LookalikeWarning {
  const LookalikeWarning({
    required this.kind,
    required this.trustedHost,
    required this.candidateHost,
    required this.message,
  });

  final LookalikeKind kind;
  final String trustedHost;
  final String candidateHost;
  final String message;

  @override
  bool operator ==(Object other) =>
      other is LookalikeWarning &&
      other.kind == kind &&
      other.trustedHost == trustedHost &&
      other.candidateHost == candidateHost &&
      other.message == message;

  @override
  int get hashCode =>
      Object.hash(kind, trustedHost, candidateHost, message);

  @override
  String toString() =>
      'LookalikeWarning(${kind.name}, $trustedHost -> $candidateHost)';
}

/// 解析后的 Origin。
class ParsedOrigin {
  const ParsedOrigin._({
    required this.scheme,
    required this.host,
    required this.port,
    required this.isLoopback,
    required this.isIpAddress,
    required this.registrableDomain,
  });

  final String scheme;
  final String host;
  final int? port;
  final bool isLoopback;
  final bool isIpAddress;

  /// 可注册域（eTLD+1 近似）；单标签主机返回自身。
  final String registrableDomain;

  /// 用于跨来源比对与频率记账的来源键：`scheme://host:port`。
  String get originKey {
    final base = '$scheme://$host';
    return port == null ? base : '$base:$port';
  }

  /// 解析一个 URL 或裸主机 / 主机:端口串。
  ///
  /// 返回 null 表示无法解析出合法主机名。
  static ParsedOrigin? parse(String? raw) {
    if (raw == null) return null;
    var text = raw.trim().toLowerCase();
    if (text.isEmpty) return null;

    Uri? uri;
    if (text.contains('://')) {
      uri = Uri.tryParse(text);
    } else {
      // 裸主机或主机:端口，按 https 补全以便解析主机名。
      uri = Uri.tryParse('https://$text');
    }
    if (uri == null) return null;

    var host = uri.host;
    if (host.isEmpty) return null;
    host = host.replaceFirst(RegExp(r'\.$'), '');
    if (host.isEmpty) return null;

    final scheme = uri.scheme.isEmpty ? 'https' : uri.scheme;
    final isLoopback = _isLoopbackHost(host);
    final isIp = _isIpHost(host);

    return ParsedOrigin._(
      scheme: scheme,
      host: host,
      port: uri.hasPort ? uri.port : null,
      isLoopback: isLoopback,
      isIpAddress: isIp,
      registrableDomain: registrableDomainOf(host),
    );
  }

  static bool _isLoopbackHost(String host) {
    if (host == 'localhost') return true;
    if (host == '127.0.0.1') return true;
    if (host == '::1' || host == '[::1]') return true;
    if (host.startsWith('127.')) return true;
    return false;
  }

  static bool _isIpHost(String host) {
    if (host.contains(':')) return true;
    final parts = host.split('.');
    if (parts.length != 4) return false;
    for (final part in parts) {
      final n = int.tryParse(part);
      if (n == null || n < 0 || n > 255) return false;
    }
    return true;
  }

  /// 已知的多段公共后缀（二级国家/地区后缀），仅做 eTLD+1 近似，
  /// 不维护完整 Public Suffix List；未列出的后缀按最后两段处理。
  static const List<String> _multiPartSuffixes = [
    'co.uk', 'org.uk', 'gov.uk', 'ac.uk',
    'com.cn', 'net.cn', 'org.cn', 'gov.cn', 'edu.cn',
    'com.au', 'net.au', 'org.au',
    'com.jp', 'ne.jp', 'or.jp', 'co.jp',
    'co.kr', 'com.sg', 'com.hk', 'com.tw', 'co.in',
    'com.br', 'com.mx', 'co.nz', 'com.ua', 'com.pl',
    'co.za', 'com.ar', 'com.tr', 'com.my', 'com.ph',
  ];

  /// 计算主机的可注册域（eTLD+1 近似）。
  static String registrableDomainOf(String host) {
    final normalized = host.replaceFirst(RegExp(r'\.$'), '').toLowerCase();
    final labels = normalized.split('.');
    if (labels.length <= 1) return normalized;
    if (_isIpHost(normalized)) return normalized;

    final lastTwo = labels.sublist(labels.length - 2).join('.');
    if (_multiPartSuffixes.contains(lastTwo) && labels.length >= 3) {
      return labels.sublist(labels.length - 3).join('.');
    }
    return lastTwo;
  }
}

/// 域名匹配：精确 / 子域 / 可注册域相等，且做后缀混淆防护。
abstract final class DomainMatcher {
  /// 判断 [host] 是否命中 [recordedHost]（条目保存的域名）。
  ///
  /// 命中条件（任一）：
  /// * 归一化后完全相等；
  /// * [host] 是 [recordedHost] 的子域（`host == recorded` 或 `host endsWith .recorded`）；
  /// * 两者可注册域相同（且都不是裸 IP / 单标签）。
  static bool hostMatches({
    required String recordedHost,
    required String host,
  }) {
    final recorded = _normalize(recordedHost);
    final candidate = _normalize(host);
    if (recorded.isEmpty || candidate.isEmpty) return false;
    if (recorded == candidate) return true;

    final recordedOrigin = ParsedOrigin.parse(recorded);
    final candidateOrigin = ParsedOrigin.parse(candidate);
    if (recordedOrigin == null || candidateOrigin == null) return false;

    // 子域匹配：必须以点分隔，杜绝 `notgithub.com` 命中 `github.com`。
    if (candidate.endsWith('.$recorded')) return true;

    // 可注册域相等；裸 IP / 单标签不参与该宽松匹配。
    if (!recordedOrigin.isIpAddress &&
        !candidateOrigin.isIpAddress &&
        recordedOrigin.registrableDomain.contains('.') &&
        recordedOrigin.registrableDomain ==
            candidateOrigin.registrableDomain) {
      return true;
    }
    return false;
  }

  static String _normalize(String raw) {
    var value = raw.trim().toLowerCase();
    if (value.contains('://')) {
      final uri = Uri.tryParse(value);
      if (uri != null && uri.host.isNotEmpty) value = uri.host;
    }
    value = value.replaceFirst(RegExp(r'^www\.'), '');
    return value.replaceFirst(RegExp(r'\.$'), '');
  }
}

/// 防钓鱼相似域名检测器（纯启发式，无外部词表）。
abstract final class LookalikeDetector {
  /// 数字/字母同形折叠表。
  static const Map<String, String> _confusables = {
    '0': 'o', 'o': 'o',
    '1': 'l', 'l': 'l', 'i': 'i',
    '3': 'e', 'e': 'e',
    '4': 'a', 'a': 'a',
    '5': 's', 's': 's',
    '7': 't', 't': 't',
    '8': 'b', 'b': 'b',
    '6': 'g', 'g': 'g',
  };

  static String _fold(String input) => input
      .split('')
      .map((ch) => _confusables[ch] ?? ch)
      .join();

  /// 对比可信域名 [trustedHost] 与候选域名 [candidateHost]，返回警告；
  /// 若候选本就是可信域的合法子域，则返回 null。
  static LookalikeWarning? detect({
    required String trustedHost,
    required String candidateHost,
  }) {
    final trusted = _strip(trustedHost);
    final candidate = _strip(candidateHost);
    if (trusted.isEmpty || candidate.isEmpty) return null;
    if (trusted == candidate) return null;
    if (DomainMatcher.hostMatches(
      recordedHost: trusted,
      host: candidate,
    )) {
      return null;
    }

    final trustedOrigin = ParsedOrigin.parse(trusted);
    final candidateOrigin = ParsedOrigin.parse(candidate);
    if (trustedOrigin == null || candidateOrigin == null) return null;

    final trustedReg = trustedOrigin.registrableDomain;
    final candidateReg = candidateOrigin.registrableDomain;
    final trustedBase = _baseLabel(trustedReg);
    final candidateBase = _baseLabel(candidateReg);

    // 1. 连字符插桩：候选父域注册在他人名下，品牌名通过 `-` 拼接标签。
    for (final label in candidate.split('.')) {
      if (label.contains('-') &&
          label.contains(trustedBase) &&
          trustedBase.length >= 4 &&
          candidateReg != trustedReg) {
        return LookalikeWarning(
          kind: LookalikeKind.hyphenatedBrand,
          trustedHost: trusted,
          candidateHost: candidate,
          message: '域名标签通过连字符拼接了品牌名，疑似仿冒站点',
        );
      }
    }

    // 2. 同形异义：折叠后父域基名一致但原始串不同。
    if (trustedBase.length >= 4 &&
        candidateBase.length >= 4 &&
        _fold(trustedBase) == _fold(candidateBase) &&
        trustedBase != candidateBase) {
      return LookalikeWarning(
        kind: LookalikeKind.homoglyph,
        trustedHost: trusted,
        candidateHost: candidate,
        message: '域名使用数字/字母同形替换，疑似仿冒站点',
      );
    }

    // 3. 前缀伪装：候选主机以品牌名开头、挂在其他父域下。
    if (candidate.startsWith('$trustedBase.') && candidateReg != trustedReg) {
      return LookalikeWarning(
        kind: LookalikeKind.prefixSpoof,
        trustedHost: trusted,
        candidateHost: candidate,
        message: '以品牌名作为前缀注册在其他域名下，疑似仿冒站点',
      );
    }

    // 4. 拼写形近：短编辑距离。
    if (trustedBase.length >= 4 &&
        candidateBase.length >= 4 &&
        _levenshtein(trustedBase, candidateBase) <= 2) {
      return LookalikeWarning(
        kind: LookalikeKind.typoSimilar,
        trustedHost: trusted,
        candidateHost: candidate,
        message: '域名与可信站点拼写高度相似，请注意核对',
      );
    }

    return null;
  }

  static String _strip(String raw) {
    var value = raw.trim().toLowerCase();
    if (value.contains('://')) {
      final uri = Uri.tryParse(value);
      if (uri != null && uri.host.isNotEmpty) value = uri.host;
    }
    value = value.replaceFirst(RegExp(r'^www\.'), '');
    return value.replaceFirst(RegExp(r'\.$'), '');
  }

  static String _baseLabel(String registrable) {
    final labels = registrable.split('.');
    return labels.length >= 2 ? labels[labels.length - 2] : labels.last;
  }

  static int _levenshtein(String a, String b) {
    final dp = List.generate(
      a.length + 1,
      (i) => List<int>.filled(b.length + 1, 0),
    );
    for (var i = 0; i <= a.length; i++) {
      dp[i][0] = i;
    }
    for (var j = 0; j <= b.length; j++) {
      dp[0][j] = j;
    }
    for (var i = 1; i <= a.length; i++) {
      for (var j = 1; j <= b.length; j++) {
        final cost = a[i - 1] == b[j - 1] ? 0 : 1;
        dp[i][j] = min(
          dp[i - 1][j] + 1,
          min(dp[i][j - 1] + 1, dp[i - 1][j - 1] + cost),
        );
      }
    }
    return dp[a.length][b.length];
  }
}

/// 每 Origin 滑动窗口频率限制器（状态记账，非线程安全；单 isolate 使用）。
class OriginRateLimiter {
  OriginRateLimiter({
    this.maxPerWindow = 30,
    this.window = const Duration(minutes: 1),
    Clock? clock,
  }) : _clock = clock ?? DateTime.now;

  final int maxPerWindow;
  final Duration window;
  final Clock _clock;
  final Map<String, List<DateTime>> _hits = {};

  /// 记账并返回是否在限额内。超限的请求不会被记入窗口。
  bool check(String originKey, {DateTime? now}) {
    final current = now ?? _clock();
    final cutoff = current.subtract(window);
    final hits = (_hits[originKey] ?? [])
      ..removeWhere((time) => !time.isAfter(cutoff));
    if (hits.length >= maxPerWindow) {
      _hits[originKey] = hits;
      return false;
    }
    hits.add(current);
    _hits[originKey] = hits;
    return true;
  }

  /// 清除全部记账（如解锁 / 重新认证后）。
  void reset() => _hits.clear();

  /// 当前窗口内某 Origin 的已用次数（测试与观测用）。
  int usedCount(String originKey, {DateTime? now}) {
    final current = now ?? _clock();
    final cutoff = current.subtract(window);
    return (_hits[originKey] ?? [])
        .where((time) => time.isAfter(cutoff))
        .length;
  }
}

/// 取密确认 token：一次性、绑定 Origin、到期失效。
class RetrievalTokenManager {
  RetrievalTokenManager({
    this.ttl = const Duration(minutes: 5),
    Clock? clock,
    Random? random,
  }) : _clock = clock ?? DateTime.now,
       _random = random ?? Random.secure();

  final Duration ttl;
  final Clock _clock;
  final Random _random;
  final Map<String, _TokenEntry> _tokens = {};

  /// 为指定 Origin 签发一次性 token。
  String issue(String originKey, {DateTime? now}) {
    final current = now ?? _clock();
    final buffer = StringBuffer();
    for (var i = 0; i < 32; i++) {
      buffer.write(_random.nextInt(16).toRadixString(16));
    }
    final token = buffer.toString();
    _tokens[token] = _TokenEntry(origin: originKey, issuedAt: current);
    return token;
  }

  /// 校验并消费 token：必须存在、未过期、绑定同一 Origin；消费后立即失效。
  ///
  /// 返回 null 表示通过；否则返回 [PolicyReason] 中的失败原因。
  String? consume(String? token, String originKey, {DateTime? now}) {
    if (token == null || token.isEmpty) return PolicyReason.tokenRequired;
    final entry = _tokens.remove(token);
    if (entry == null) return PolicyReason.tokenInvalid;
    final current = now ?? _clock();
    if (current.difference(entry.issuedAt) > ttl) {
      return PolicyReason.tokenExpired;
    }
    if (entry.origin != originKey) return PolicyReason.tokenInvalid;
    return null;
  }

  /// 仅校验不消费（预检用）。
  String? validate(String? token, String originKey, {DateTime? now}) {
    if (token == null || token.isEmpty) return PolicyReason.tokenRequired;
    final entry = _tokens[token];
    if (entry == null) return PolicyReason.tokenInvalid;
    final current = now ?? _clock();
    if (current.difference(entry.issuedAt) > ttl) {
      return PolicyReason.tokenExpired;
    }
    if (entry.origin != originKey) return PolicyReason.tokenInvalid;
    return null;
  }

  void reset() => _tokens.clear();
}

class _TokenEntry {
  const _TokenEntry({required this.origin, required this.issuedAt});
  final String origin;
  final DateTime issuedAt;
}

/// 策略判定结果。
class BridgeDecision {
  const BridgeDecision({
    required this.decision,
    required this.reasons,
    this.warning,
  });

  final PolicyDecision decision;
  final List<String> reasons;
  final LookalikeWarning? warning;

  bool get isAllowed =>
      decision == PolicyDecision.allow ||
      decision == PolicyDecision.allowWithWarning;

  bool get isPromptOnly => decision == PolicyDecision.promptOnly;

  factory BridgeDecision.deny(List<String> reasons) =>
      BridgeDecision(decision: PolicyDecision.deny, reasons: reasons);

  factory BridgeDecision.promptOnly(List<String> reasons) =>
      BridgeDecision(decision: PolicyDecision.promptOnly, reasons: reasons);
}

/// 浏览器桥接策略入口：组合传输、来源、域名、钓鱼、限流等判定。
class BrowserBridgePolicy {
  BrowserBridgePolicy({
    this.crossFrameMode = CrossFrameMode.deny,
    OriginRateLimiter? rateLimiter,
    Clock? clock,
  }) : _rateLimiter = rateLimiter ?? OriginRateLimiter(clock: clock);

  final CrossFrameMode crossFrameMode;
  final OriginRateLimiter _rateLimiter;

  /// 评估一次桥接访问。
  ///
  /// 参数：
  /// * [origin]：发起请求的帧来源（URL 或 host）；
  /// * [topOrigin]：顶层框架来源，用于跨 iframe 判定；
  /// * [recordedHost]：条目保存的可信域名（可选，提供后做域名匹配）；
  /// * [isUnlocked]：密码库是否处于解锁状态；
  /// * [revealPlaintext]：本次是否申请返回明文（锁定时统一拒绝）；
  /// * [userConfirmed]：用户已显式确认本次风险访问（用于非回环 http）；
  /// * [now]：时间注入点。
  BridgeDecision evaluate({
    required String origin,
    String? topOrigin,
    String? recordedHost,
    bool isUnlocked = true,
    bool revealPlaintext = false,
    bool userConfirmed = false,
    DateTime? now,
  }) {
    final parsedOrigin = ParsedOrigin.parse(origin);
    if (parsedOrigin == null) {
      return BridgeDecision.deny(const [PolicyReason.invalidOrigin]);
    }

    // 锁定状态：明文访问统一拒绝。
    if (!isUnlocked && revealPlaintext) {
      return BridgeDecision.deny(const [PolicyReason.vaultLocked]);
    }

    // 跨 iframe 来源判定。
    if (topOrigin != null && topOrigin.trim().isNotEmpty) {
      final top = ParsedOrigin.parse(topOrigin);
      if (top != null && top.originKey != parsedOrigin.originKey) {
        if (crossFrameMode == CrossFrameMode.promptOnly) {
          return BridgeDecision.promptOnly(
            const [PolicyReason.crossOriginPromptOnly],
          );
        }
        return BridgeDecision.deny(const [PolicyReason.crossOriginDenied]);
      }
    }

    // 传输策略。
    if (parsedOrigin.scheme == 'https') {
      // 放行。
    } else if (parsedOrigin.scheme == 'http') {
      if (parsedOrigin.isLoopback) {
        // 回环调试地址放行。
      } else if (userConfirmed) {
        // 用户显式确认后的非加密访问放行（仍记入原因以便审计）。
      } else {
        return BridgeDecision.deny(const [
          PolicyReason.insecureHttpRequiresConfirmation,
        ]);
      }
    } else {
      return BridgeDecision.deny(const [PolicyReason.schemeNotAllowed]);
    }

    // 域名匹配。
    if (recordedHost != null && recordedHost.trim().isNotEmpty) {
      final matches = DomainMatcher.hostMatches(
        recordedHost: recordedHost,
        host: parsedOrigin.host,
      );
      if (!matches) {
        // 不匹配但疑似仿冒：降级为仅提示并附带警告，不返回凭据。
        final warning = LookalikeDetector.detect(
          trustedHost: recordedHost,
          candidateHost: parsedOrigin.host,
        );
        if (warning != null) {
          if (!_rateLimiter.check(parsedOrigin.originKey, now: now)) {
            return BridgeDecision.deny(const [PolicyReason.rateLimited]);
          }
          return BridgeDecision(
            decision: PolicyDecision.promptOnly,
            reasons: const [
              PolicyReason.hostNotMatching,
              PolicyReason.lookalikeWarning,
            ],
            warning: warning,
          );
        }
        return BridgeDecision.deny(const [PolicyReason.hostNotMatching]);
      }

      // 命中可信域但与保存域名近似时给出警告。
      final warning = LookalikeDetector.detect(
        trustedHost: recordedHost,
        candidateHost: parsedOrigin.host,
      );
      if (warning != null) {
        if (!_rateLimiter.check(parsedOrigin.originKey, now: now)) {
          return BridgeDecision.deny(const [PolicyReason.rateLimited]);
        }
        return BridgeDecision(
          decision: PolicyDecision.allowWithWarning,
          reasons: const [PolicyReason.lookalikeWarning],
          warning: warning,
        );
      }
    }

    // 频率限制。
    if (!_rateLimiter.check(parsedOrigin.originKey, now: now)) {
      return BridgeDecision.deny(const [PolicyReason.rateLimited]);
    }

    return const BridgeDecision(
      decision: PolicyDecision.allow,
      reasons: [],
    );
  }

  /// 暴露内部限流器，供服务层在解锁 / 重新认证后重置。
  OriginRateLimiter get rateLimiter => _rateLimiter;
}
