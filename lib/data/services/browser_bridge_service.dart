import '../../domain/models/totp_config.dart';
import '../../domain/models/vault_item.dart';
import '../../domain/services/autofill_matcher.dart';
import '../../domain/services/browser_bridge_policy.dart';

/// 条目查询回调：返回当前密码库中可供域名匹配的全部条目。
///
/// 生产实现由仓储层注入；测试中可传入内存列表。
typedef EntryLookup = List<VaultItem> Function();

/// 最近使用回调：取密成功后通知上层（如记录最近填充、更新排序）。
typedef RecentUseCallback = void Function(
  VaultItem item,
  ParsedOrigin origin,
);

/// 查询结果中的建议条目（不含明文密码）。
class BridgeSuggestion {
  const BridgeSuggestion({
    required this.id,
    required this.title,
    required this.username,
    required this.urls,
  });

  final String id;
  final String title;
  final String username;
  final List<String> urls;

  factory BridgeSuggestion.fromItem(VaultItem item) => BridgeSuggestion(
        id: item.id,
        title: item.title,
        username: item.username,
        urls: List.unmodifiable(item.urls),
      );

  Map<String, dynamic> toJson() => {
        'id': id,
        'title': title,
        'username': username,
        'urls': urls,
      };
}

/// 条目查询结果（供 local_ipc_service / MethodChannel 序列化返回）。
class BridgeQueryResult {
  const BridgeQueryResult({
    required this.decision,
    required this.suggestions,
  });

  final BridgeDecision decision;
  final List<BridgeSuggestion> suggestions;

  bool get allowed => decision.isAllowed;

  Map<String, dynamic> toJson() => {
        'decision': decision.decision.name,
        'reasons': decision.reasons,
        'warning': decision.warning?.message,
        'suggestions': suggestions.map((s) => s.toJson()).toList(),
      };
}

/// 明文取密结果。
class BridgeRetrievalResult {
  const BridgeRetrievalResult({
    required this.success,
    this.password,
    this.totp,
    required this.reasons,
    this.warning,
  });

  final bool success;
  final String? password;
  final TotpConfig? totp;
  final List<String> reasons;
  final LookalikeWarning? warning;

  factory BridgeRetrievalResult.denied(List<String> reasons,
          {LookalikeWarning? warning}) =>
      BridgeRetrievalResult(
        success: false,
        reasons: reasons,
        warning: warning,
      );

  factory BridgeRetrievalResult.ok(
    VaultItem item, {
    LookalikeWarning? warning,
  }) =>
      BridgeRetrievalResult(
        success: true,
        password: item.password,
        totp: item.totp,
        reasons: const [],
        warning: warning,
      );

  Map<String, dynamic> toJson() => {
        'success': success,
        'password': success ? password : null,
        'totp': totp?.toJson(),
        'reasons': reasons,
        'warning': warning?.message,
      };
}

/// 浏览器桥接服务：组合领域策略、解锁状态、条目查询与最近使用记录。
///
/// 调用方（local_ipc_service 或原生 MethodChannel）只面向本类接口：
/// * [queryEntries]：按来源查询匹配建议（不返回明文）；
/// * [issueRetrievalToken]：用户手势确认后签发取密一次性 token；
/// * [retrievePlaintext]：校验 token + 策略后返回明文；
/// * [unlock] / [lock]：同步密码库解锁状态。
class BrowserBridgeService {
  BrowserBridgeService({
    required EntryLookup lookup,
    BrowserBridgePolicy? policy,
    RetrievalTokenManager? tokenManager,
    RecentUseCallback? onRecentUse,
    this.maxRecent = 10,
  })  : _lookup = lookup,
        _policy = policy ?? BrowserBridgePolicy(),
        _tokenManager = tokenManager ?? RetrievalTokenManager(),
        _onRecentUse = onRecentUse;

  final EntryLookup _lookup;
  final BrowserBridgePolicy _policy;
  final RetrievalTokenManager _tokenManager;
  final RecentUseCallback? _onRecentUse;
  final int maxRecent;

  bool _unlocked = false;
  final List<VaultItem> _recent = [];

  bool get isUnlocked => _unlocked;

  /// 当前最近使用条目（最近一次在前）。
  List<VaultItem> get recentEntries => List.unmodifiable(_recent);

  void unlock() {
    _unlocked = true;
    _policy.rateLimiter.reset();
    _tokenManager.reset();
  }

  void lock() {
    _unlocked = false;
    _recent.clear();
    _tokenManager.reset();
  }

  /// 解析来源（供调用方做 Origin 透传与审计）。
  ParsedOrigin? parseOrigin(String origin) => ParsedOrigin.parse(origin);

  /// 查询匹配条目建议。策略不通过时返回空列表与对应判定。
  BridgeQueryResult queryEntries({
    required String origin,
    String? topOrigin,
    bool userConfirmed = false,
  }) {
    final parsed = ParsedOrigin.parse(origin);
    if (parsed == null) {
      return BridgeQueryResult(
        decision: BridgeDecision.deny(const [PolicyReason.invalidOrigin]),
        suggestions: const [],
      );
    }

    final decision = _policy.evaluate(
      origin: origin,
      topOrigin: topOrigin,
      isUnlocked: _unlocked,
      revealPlaintext: false,
      userConfirmed: userConfirmed,
    );

    if (!decision.isAllowed) {
      return BridgeQueryResult(decision: decision, suggestions: const []);
    }

    final all = _lookup();
    final matched = matchingAutofillItems(
      items: all,
      domains: [parsed.host],
      packageNames: const [],
    );

    return BridgeQueryResult(
      decision: decision,
      suggestions: matched.map(BridgeSuggestion.fromItem).toList(),
    );
  }

  /// 用户手势确认后，为指定来源签发取密一次性 token。
  ///
  /// 来源不可解析、密码库未解锁或基础策略不通过时返回 null。
  String? issueRetrievalToken({
    required String origin,
    String? topOrigin,
  }) {
    final parsed = ParsedOrigin.parse(origin);
    if (parsed == null || !_unlocked) return null;

    final decision = _policy.evaluate(
      origin: origin,
      topOrigin: topOrigin,
      isUnlocked: _unlocked,
      revealPlaintext: false,
    );
    if (!decision.isAllowed) return null;
    return _tokenManager.issue(parsed.originKey);
  }

  /// 校验 token 与策略后返回条目明文。
  ///
  /// 校验顺序：来源可解析 → 解锁状态 → token 一次性消费 → 条目存在且
  /// 域名匹配 → 领域策略（传输 / 跨帧 / 钓鱼 / 限流）。
  BridgeRetrievalResult retrievePlaintext({
    required String origin,
    String? topOrigin,
    required String itemId,
    String? token,
    bool userConfirmed = false,
  }) {
    final parsed = ParsedOrigin.parse(origin);
    if (parsed == null) {
      return BridgeRetrievalResult.denied(
        const [PolicyReason.invalidOrigin],
      );
    }

    if (!_unlocked) {
      return BridgeRetrievalResult.denied(const [PolicyReason.vaultLocked]);
    }

    final tokenError = _tokenManager.consume(token, parsed.originKey);
    if (tokenError != null) {
      return BridgeRetrievalResult.denied([tokenError]);
    }

    final all = _lookup();
    VaultItem? item;
    for (final candidate in all) {
      if (candidate.id == itemId) {
        item = candidate;
        break;
      }
    }
    if (item == null) {
      return BridgeRetrievalResult.denied(const [PolicyReason.hostNotMatching]);
    }

    // 取条目保存的域名做策略比对；优先取与当前主机可匹配的 URL。
    String? recordedHost;
    for (final url in item.urls) {
      if (url.trim().isNotEmpty &&
          DomainMatcher.hostMatches(recordedHost: url, host: parsed.host)) {
        recordedHost = url;
        break;
      }
    }
    if (recordedHost == null) {
      return BridgeRetrievalResult.denied(const [PolicyReason.hostNotMatching]);
    }

    final decision = _policy.evaluate(
      origin: origin,
      topOrigin: topOrigin,
      recordedHost: recordedHost,
      isUnlocked: _unlocked,
      revealPlaintext: true,
      userConfirmed: userConfirmed,
    );

    if (!decision.isAllowed) {
      return BridgeRetrievalResult.denied(
        decision.reasons,
        warning: decision.warning,
      );
    }

    _recordRecent(item);
    _onRecentUse?.call(item, parsed);
    return BridgeRetrievalResult.ok(item, warning: decision.warning);
  }

  void _recordRecent(VaultItem item) {
    _recent.removeWhere((entry) => entry.id == item.id);
    _recent.insert(0, item);
    if (_recent.length > maxRecent) {
      _recent.removeRange(maxRecent, _recent.length);
    }
  }
}
