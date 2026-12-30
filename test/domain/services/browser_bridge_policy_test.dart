import 'package:flutter_test/flutter_test.dart';
import 'package:pine_vault/data/services/browser_bridge_service.dart';
import 'package:pine_vault/domain/models/totp_config.dart';
import 'package:pine_vault/domain/models/vault_item.dart';
import 'package:pine_vault/domain/services/browser_bridge_policy.dart';

VaultItem _makeItem({
  required String id,
  String? url,
  String username = 'user',
  String password = 'secret-pw',
  TotpConfig? totp,
}) =>
    VaultItem(
      id: id,
      type: VaultItemType.login,
      title: id,
      username: username,
      password: password,
      urls: [?url],
      notes: '',
      favorite: false,
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
      revision: 1,
      totp: totp,
    );

void main() {
  group('ParsedOrigin 解析', () {
    test('解析 https URL 的 scheme/host/port', () {
      final origin = ParsedOrigin.parse('https://mail.example.com:8443/path');
      expect(origin, isNotNull);
      expect(origin!.scheme, 'https');
      expect(origin.host, 'mail.example.com');
      expect(origin.port, 8443);
      expect(origin.originKey, 'https://mail.example.com:8443');
      expect(origin.isIpAddress, isFalse);
    });

    test('裸主机按 https 补全，端口保留', () {
      final origin = ParsedOrigin.parse('example.com:9000');
      expect(origin!.scheme, 'https');
      expect(origin.host, 'example.com');
      expect(origin.port, 9000);
    });

    test('空串 / null / 不可解析返回 null', () {
      expect(ParsedOrigin.parse(null), isNull);
      expect(ParsedOrigin.parse(''), isNull);
      expect(ParsedOrigin.parse('   '), isNull);
      expect(ParsedOrigin.parse('ht tp://x'), isNull);
    });

    test('识别回环地址', () {
      expect(ParsedOrigin.parse('http://localhost')!.isLoopback, isTrue);
      expect(ParsedOrigin.parse('http://127.0.0.1')!.isLoopback, isTrue);
      expect(ParsedOrigin.parse('http://127.10.20.30')!.isLoopback, isTrue);
      expect(ParsedOrigin.parse('http://[::1]')!.isLoopback, isTrue);
      expect(ParsedOrigin.parse('http://8.8.8.8')!.isLoopback, isFalse);
    });

    test('识别 IPv4', () {
      expect(ParsedOrigin.parse('http://127.0.0.1')!.isIpAddress, isTrue);
      expect(ParsedOrigin.parse('http://10.0.0.5')!.isIpAddress, isTrue);
      expect(ParsedOrigin.parse('https://example.com')!.isIpAddress, isFalse);
    });

    test('可注册域 eTLD+1 近似：普通与多段后缀', () {
      expect(ParsedOrigin.registrableDomainOf('github.com'), 'github.com');
      expect(ParsedOrigin.registrableDomainOf('gist.github.com'), 'github.com');
      expect(ParsedOrigin.registrableDomainOf('google.co.uk'), 'google.co.uk');
      expect(ParsedOrigin.registrableDomainOf('mail.google.co.uk'),
          'google.co.uk');
      expect(
        ParsedOrigin.registrableDomainOf('a.b.example.com.cn'),
        'example.com.cn',
      );
      expect(ParsedOrigin.registrableDomainOf('localhost'), 'localhost');
    });
  });

  group('DomainMatcher 域名匹配', () {
    test('精确匹配与子域匹配', () {
      expect(
        DomainMatcher.hostMatches(
            recordedHost: 'github.com', host: 'github.com'),
        isTrue,
      );
      expect(
        DomainMatcher.hostMatches(
            recordedHost: 'github.com', host: 'gist.github.com'),
        isTrue,
      );
      expect(
        DomainMatcher.hostMatches(
            recordedHost: 'https://github.com/login', host: 'github.com'),
        isTrue,
      );
    });

    test('后缀混淆防护：notgithub.com 不命中 github.com', () {
      expect(
        DomainMatcher.hostMatches(
            recordedHost: 'github.com', host: 'notgithub.com'),
        isFalse,
      );
      expect(
        DomainMatcher.hostMatches(
            recordedHost: 'github.com', host: 'github.com.evil.com'),
        isFalse,
      );
    });

    test('同可注册域的不同子域互相命中', () {
      expect(
        DomainMatcher.hostMatches(
            recordedHost: 'accounts.google.com', host: 'mail.google.com'),
        isTrue,
      );
    });

    test('剥离 www 前缀与末尾点号', () {
      expect(
        DomainMatcher.hostMatches(
            recordedHost: 'www.example.com', host: 'example.com.'),
        isTrue,
      );
    });

    test('裸 IP 不做宽松子域匹配', () {
      expect(
        DomainMatcher.hostMatches(
            recordedHost: '10.0.0.1', host: '10.0.0.2'),
        isFalse,
      );
    });

    test('空主机不命中', () {
      expect(
        DomainMatcher.hostMatches(recordedHost: '', host: 'example.com'),
        isFalse,
      );
      expect(
        DomainMatcher.hostMatches(recordedHost: 'example.com', host: ''),
        isFalse,
      );
    });
  });

  group('LookalikeDetector 防钓鱼', () {
    test('合法域及其子域不报警', () {
      expect(
        LookalikeDetector.detect(
            trustedHost: 'google.com', candidateHost: 'mail.google.com'),
        isNull,
      );
      expect(
        LookalikeDetector.detect(
            trustedHost: 'google.com', candidateHost: 'google.com'),
        isNull,
      );
    });

    test('连字符拼接品牌名判定 hyphenatedBrand', () {
      final warning = LookalikeDetector.detect(
        trustedHost: 'google.com',
        candidateHost: 'google-login.com',
      );
      expect(warning, isNotNull);
      expect(warning!.kind, LookalikeKind.hyphenatedBrand);
    });

    test('数字/字母同形替换判定 homoglyph', () {
      final warning = LookalikeDetector.detect(
        trustedHost: 'google.com',
        candidateHost: 'g00gle.com',
      );
      expect(warning, isNotNull);
      expect(warning!.kind, LookalikeKind.homoglyph);

      final paypal = LookalikeDetector.detect(
        trustedHost: 'paypal.com',
        candidateHost: 'paypa1.com',
      );
      expect(paypal?.kind, LookalikeKind.homoglyph);
    });

    test('品牌名前缀挂在其他父域判定 prefixSpoof', () {
      final warning = LookalikeDetector.detect(
        trustedHost: 'google.com',
        candidateHost: 'google.verify-example.com',
      );
      expect(warning, isNotNull);
      expect(warning!.kind, LookalikeKind.prefixSpoof);
    });

    test('形近拼写判定 typoSimilar', () {
      final warning = LookalikeDetector.detect(
        trustedHost: 'google.com',
        candidateHost: 'gogle.com',
      );
      expect(warning, isNotNull);
      expect(warning!.kind, LookalikeKind.typoSimilar);
    });

    test('无关域名不报警', () {
      expect(
        LookalikeDetector.detect(
            trustedHost: 'google.com', candidateHost: 'amazon.com'),
        isNull,
      );
    });
  });

  group('OriginRateLimiter 频率限制', () {
    test('窗口内达到上限后拒绝，窗口滑动后放行', () {
      var now = DateTime.utc(2026, 12, 28, 12, 0);
      final limiter = OriginRateLimiter(
        maxPerWindow: 3,
        window: const Duration(minutes: 1),
        clock: () => now,
      );

      for (var i = 0; i < 3; i++) {
        expect(limiter.check('https://a.com', now: now), isTrue);
      }
      expect(limiter.check('https://a.com', now: now), isFalse);

      now = now.add(const Duration(seconds: 61));
      expect(limiter.check('https://a.com', now: now), isTrue);
    });

    test('不同 Origin 互不影响', () {
      final now = DateTime.utc(2026, 12, 28, 12, 0);
      final limiter = OriginRateLimiter(maxPerWindow: 1, clock: () => now);
      expect(limiter.check('https://a.com', now: now), isTrue);
      expect(limiter.check('https://b.com', now: now), isTrue);
      expect(limiter.check('https://a.com', now: now), isFalse);
    });

    test('reset 清空记账', () {
      final now = DateTime.utc(2026, 12, 28, 12, 0);
      final limiter = OriginRateLimiter(maxPerWindow: 1, clock: () => now);
      expect(limiter.check('https://a.com', now: now), isTrue);
      limiter.reset();
      expect(limiter.check('https://a.com', now: now), isTrue);
    });
  });

  group('RetrievalTokenManager 取密 token', () {
    test('签发后一次性消费，重复消费失效', () {
      var now = DateTime.utc(2026, 12, 28, 12, 0);
      final tokens = RetrievalTokenManager(clock: () => now);
      final token = tokens.issue('https://a.com', now: now);
      expect(token, hasLength(32));
      expect(tokens.consume(token, 'https://a.com', now: now), isNull);
      expect(tokens.consume(token, 'https://a.com', now: now),
          PolicyReason.tokenInvalid);
    });

    test('null 或空 token 视为缺失', () {
      final tokens = RetrievalTokenManager();
      expect(tokens.consume(null, 'https://a.com'), PolicyReason.tokenRequired);
      expect(tokens.consume('', 'https://a.com'), PolicyReason.tokenRequired);
    });

    test('过期 token 被拒绝', () {
      var now = DateTime.utc(2026, 12, 28, 12, 0);
      final tokens = RetrievalTokenManager(
        ttl: const Duration(minutes: 5),
        clock: () => now,
      );
      final token = tokens.issue('https://a.com', now: now);
      now = now.add(const Duration(minutes: 6));
      expect(tokens.consume(token, 'https://a.com', now: now),
          PolicyReason.tokenExpired);
    });

    test('Origin 绑定不一致拒绝', () {
      final now = DateTime.utc(2026, 12, 28, 12, 0);
      final tokens = RetrievalTokenManager(clock: () => now);
      final token = tokens.issue('https://a.com', now: now);
      expect(tokens.consume(token, 'https://b.com', now: now),
          PolicyReason.tokenInvalid);
    });

    test('validate 不消费 token', () {
      final now = DateTime.utc(2026, 12, 28, 12, 0);
      final tokens = RetrievalTokenManager(clock: () => now);
      final token = tokens.issue('https://a.com', now: now);
      expect(tokens.validate(token, 'https://a.com', now: now), isNull);
      expect(tokens.validate(token, 'https://a.com', now: now), isNull);
    });
  });

  group('BrowserBridgePolicy 综合判定', () {
    BrowserBridgePolicy buildPolicy({
      required DateTime Function() clock,
      CrossFrameMode mode = CrossFrameMode.deny,
      int maxPerWindow = 30,
    }) {
      return BrowserBridgePolicy(
        crossFrameMode: mode,
        rateLimiter: OriginRateLimiter(
          maxPerWindow: maxPerWindow,
          clock: clock,
        ),
      );
    }

    test('https 默认放行', () {
      final now = DateTime.utc(2026, 12, 28, 12, 0);
      final policy = buildPolicy(clock: () => now);
      final decision = policy.evaluate(origin: 'https://example.com', now: now);
      expect(decision.decision, PolicyDecision.allow);
    });

    test('http 回环地址放行，非回环默认拒绝', () {
      final now = DateTime.utc(2026, 12, 28, 12, 0);
      final policy = buildPolicy(clock: () => now);

      final loopback =
          policy.evaluate(origin: 'http://localhost:8080', now: now);
      expect(loopback.decision, PolicyDecision.allow);

      final insecure = policy.evaluate(origin: 'http://example.com', now: now);
      expect(insecure.decision, PolicyDecision.deny);
      expect(insecure.reasons,
          contains(PolicyReason.insecureHttpRequiresConfirmation));
    });

    test('非回环 http 在用户显式确认后放行', () {
      final now = DateTime.utc(2026, 12, 28, 12, 0);
      final policy = buildPolicy(clock: () => now);
      final decision = policy.evaluate(
        origin: 'http://example.com',
        userConfirmed: true,
        now: now,
      );
      expect(decision.decision, PolicyDecision.allow);
    });

    test('非 http/https scheme 拒绝', () {
      final now = DateTime.utc(2026, 12, 28, 12, 0);
      final policy = buildPolicy(clock: () => now);
      expect(
        policy.evaluate(origin: 'file:///etc/passwd', now: now).decision,
        PolicyDecision.deny,
      );
      expect(
        policy.evaluate(origin: 'ftp://example.com', now: now).decision,
        PolicyDecision.deny,
      );
    });

    test('来源不可解析拒绝', () {
      final now = DateTime.utc(2026, 12, 28, 12, 0);
      final policy = buildPolicy(clock: () => now);
      final decision = policy.evaluate(origin: '', now: now);
      expect(decision.decision, PolicyDecision.deny);
      expect(decision.reasons, contains(PolicyReason.invalidOrigin));
    });

    test('锁定状态下明文访问统一拒绝', () {
      final now = DateTime.utc(2026, 12, 28, 12, 0);
      final policy = buildPolicy(clock: () => now);

      final plaintext = policy.evaluate(
        origin: 'https://example.com',
        isUnlocked: false,
        revealPlaintext: true,
        now: now,
      );
      expect(plaintext.decision, PolicyDecision.deny);
      expect(plaintext.reasons, contains(PolicyReason.vaultLocked));

      final suggestion = policy.evaluate(
        origin: 'https://example.com',
        isUnlocked: false,
        revealPlaintext: false,
        now: now,
      );
      expect(suggestion.decision, isNot(PolicyDecision.deny));
    });

    test('跨 iframe 不同来源：deny 模式拒绝', () {
      final now = DateTime.utc(2026, 12, 28, 12, 0);
      final policy = buildPolicy(clock: () => now);
      final decision = policy.evaluate(
        origin: 'https://evil.com',
        topOrigin: 'https://bank.com',
        now: now,
      );
      expect(decision.decision, PolicyDecision.deny);
      expect(decision.reasons, contains(PolicyReason.crossOriginDenied));
    });

    test('跨 iframe 不同来源：promptOnly 模式降级为仅提示', () {
      final now = DateTime.utc(2026, 12, 28, 12, 0);
      final policy = buildPolicy(
        clock: () => now,
        mode: CrossFrameMode.promptOnly,
      );
      final decision = policy.evaluate(
        origin: 'https://evil.com',
        topOrigin: 'https://bank.com',
        now: now,
      );
      expect(decision.decision, PolicyDecision.promptOnly);
      expect(decision.reasons, contains(PolicyReason.crossOriginPromptOnly));
    });

    test('同源跨帧放行', () {
      final now = DateTime.utc(2026, 12, 28, 12, 0);
      final policy = buildPolicy(clock: () => now);
      final decision = policy.evaluate(
        origin: 'https://bank.com',
        topOrigin: 'https://bank.com',
        now: now,
      );
      expect(decision.decision, PolicyDecision.allow);
    });

    test('同站点不同子域按跨来源处理', () {
      final now = DateTime.utc(2026, 12, 28, 12, 0);
      final policy = buildPolicy(clock: () => now);
      final decision = policy.evaluate(
        origin: 'https://mail.bank.com',
        topOrigin: 'https://bank.com',
        now: now,
      );
      expect(decision.decision, PolicyDecision.deny);
    });

    test('保存域名与请求主机不匹配拒绝', () {
      final now = DateTime.utc(2026, 12, 28, 12, 0);
      final policy = buildPolicy(clock: () => now);
      final decision = policy.evaluate(
        origin: 'https://evil.com',
        recordedHost: 'bank.com',
        now: now,
      );
      expect(decision.decision, PolicyDecision.deny);
      expect(decision.reasons, contains(PolicyReason.hostNotMatching));
    });

    test('子域命中保存域名放行', () {
      final now = DateTime.utc(2026, 12, 28, 12, 0);
      final policy = buildPolicy(clock: () => now);
      final decision = policy.evaluate(
        origin: 'https://mail.bank.com',
        recordedHost: 'bank.com',
        now: now,
      );
      expect(decision.decision, PolicyDecision.allow);
    });

    test('不匹配的疑似仿冒域名降级为仅提示并附带警告', () {
      final now = DateTime.utc(2026, 12, 28, 12, 0);
      final policy = buildPolicy(clock: () => now);
      final decision = policy.evaluate(
        origin: 'https://google-login.com',
        recordedHost: 'google.com',
        now: now,
      );
      expect(decision.decision, PolicyDecision.promptOnly);
      expect(decision.warning, isNotNull);
      expect(decision.warning!.kind, LookalikeKind.hyphenatedBrand);
      expect(decision.reasons, contains(PolicyReason.lookalikeWarning));
    });

    test('合法子域放行且无钓鱼警告', () {
      final now = DateTime.utc(2026, 12, 28, 12, 0);
      final policy = buildPolicy(clock: () => now);
      final decision = policy.evaluate(
        origin: 'https://mail.google.com',
        recordedHost: 'google.com',
        now: now,
      );
      expect(decision.decision, PolicyDecision.allow);
      expect(decision.warning, isNull);
    });

    test('超过每 Origin 每分钟上限后限流拒绝', () {
      final now = DateTime.utc(2026, 12, 28, 12, 0);
      final policy = buildPolicy(clock: () => now, maxPerWindow: 2);
      expect(policy.evaluate(origin: 'https://a.com', now: now).decision,
          PolicyDecision.allow);
      expect(policy.evaluate(origin: 'https://a.com', now: now).decision,
          PolicyDecision.allow);
      final limited = policy.evaluate(origin: 'https://a.com', now: now);
      expect(limited.decision, PolicyDecision.deny);
      expect(limited.reasons, contains(PolicyReason.rateLimited));
    });
  });

  group('BrowserBridgeService 服务层', () {
    VaultItem github() => _makeItem(
          id: 'item-gh',
          url: 'https://github.com/login',
          username: 'gh-user',
          password: 'gh-pw',
        );
    VaultItem gist() => _makeItem(
          id: 'item-gist',
          url: 'https://gist.github.com/x',
          username: 'gist-user',
          password: 'gist-pw',
        );
    VaultItem amazon() => _makeItem(
          id: 'item-amz',
          url: 'https://amazon.com',
          username: 'amz-user',
          password: 'amz-pw',
        );

    BrowserBridgeService buildService({
      required List<VaultItem> items,
      BrowserBridgePolicy? policy,
      RetrievalTokenManager? tokens,
      RecentUseCallback? onRecentUse,
    }) =>
        BrowserBridgeService(
          lookup: () => List.unmodifiable(items),
          policy: policy,
          tokenManager: tokens,
          onRecentUse: onRecentUse,
        );

    test('查询返回主机匹配的建议，不含明文密码', () {
      final service = buildService(items: [github(), gist(), amazon()]);
      service.unlock();

      final result = service.queryEntries(origin: 'https://github.com');
      expect(result.allowed, isTrue);
      expect(result.suggestions.map((s) => s.id), ['item-gh', 'item-gist']);
      for (final suggestion in result.suggestions) {
        expect(suggestion.toJson().containsValue('gh-pw'), isFalse);
      }
    });

    test('查询来源不可解析时拒绝', () {
      final service = buildService(items: [github()]);
      service.unlock();
      final result = service.queryEntries(origin: '');
      expect(result.allowed, isFalse);
      expect(result.suggestions, isEmpty);
    });

    test('跨帧 promptOnly 时查询降级为空建议', () {
      final policy = BrowserBridgePolicy(
        crossFrameMode: CrossFrameMode.promptOnly,
      );
      final service = buildService(items: [github()], policy: policy);
      service.unlock();
      final result = service.queryEntries(
        origin: 'https://evil.com',
        topOrigin: 'https://bank.com',
      );
      expect(result.decision.isPromptOnly, isTrue);
      expect(result.suggestions, isEmpty);
    });

    test('未解锁时签发 token 返回 null', () {
      final service = buildService(items: [github()]);
      expect(service.issueRetrievalToken(origin: 'https://github.com'), isNull);
    });

    test('取密成功：token 校验通过、返回明文并记录最近使用', () {
      final recent = <VaultItem>[];
      final service = buildService(
        items: [github(), amazon()],
        onRecentUse: (item, origin) => recent.add(item),
      );
      service.unlock();

      final token = service.issueRetrievalToken(origin: 'https://github.com');
      expect(token, isNotNull);

      final result = service.retrievePlaintext(
        origin: 'https://github.com',
        itemId: 'item-gh',
        token: token,
      );
      expect(result.success, isTrue);
      expect(result.password, 'gh-pw');
      expect(recent.single.id, 'item-gh');
      expect(service.recentEntries.single.id, 'item-gh');
    });

    test('缺 token 取密被拒绝', () {
      final service = buildService(items: [github()]);
      service.unlock();
      final result = service.retrievePlaintext(
        origin: 'https://github.com',
        itemId: 'item-gh',
        token: null,
      );
      expect(result.success, isFalse);
      expect(result.reasons, contains(PolicyReason.tokenRequired));
    });

    test('token 复用被拒绝', () {
      final service = buildService(items: [github()]);
      service.unlock();
      final token = service.issueRetrievalToken(origin: 'https://github.com')!;

      final first = service.retrievePlaintext(
        origin: 'https://github.com',
        itemId: 'item-gh',
        token: token,
      );
      expect(first.success, isTrue);

      final second = service.retrievePlaintext(
        origin: 'https://github.com',
        itemId: 'item-gh',
        token: token,
      );
      expect(second.success, isFalse);
      expect(second.reasons, contains(PolicyReason.tokenInvalid));
    });

    test('锁定状态取密统一拒绝明文', () {
      final service = buildService(items: [github()]);
      service.unlock();
      final token = service.issueRetrievalToken(origin: 'https://github.com')!;
      service.lock();

      final result = service.retrievePlaintext(
        origin: 'https://github.com',
        itemId: 'item-gh',
        token: token,
      );
      expect(result.success, isFalse);
      expect(result.reasons, contains(PolicyReason.vaultLocked));
    });

    test('条目域名与请求主机不匹配取密拒绝', () {
      final tokens = RetrievalTokenManager();
      final service = buildService(items: [github()], tokens: tokens);
      service.unlock();
      final token = tokens.issue('https://evil.com');

      final result = service.retrievePlaintext(
        origin: 'https://evil.com',
        itemId: 'item-gh',
        token: token,
      );
      expect(result.success, isFalse);
      expect(result.reasons, contains(PolicyReason.hostNotMatching));
    });

    test('不存在的条目取密拒绝', () {
      final service = buildService(items: [github()]);
      service.unlock();
      final token = service.issueRetrievalToken(origin: 'https://github.com')!;

      final result = service.retrievePlaintext(
        origin: 'https://github.com',
        itemId: 'missing',
        token: token,
      );
      expect(result.success, isFalse);
    });

    test('非回环 http 未确认时取密拒绝', () {
      final tokens = RetrievalTokenManager();
      final service = buildService(items: [github()], tokens: tokens);
      service.unlock();
      final token = tokens.issue('http://github.com');

      final result = service.retrievePlaintext(
        origin: 'http://github.com',
        itemId: 'item-gh',
        token: token,
      );
      expect(result.success, isFalse);
      expect(
        result.reasons,
        contains(PolicyReason.insecureHttpRequiresConfirmation),
      );
    });

    test('lock 清空最近使用记录与 token 记账', () {
      final service = buildService(items: [github()]);
      service.unlock();
      final token = service.issueRetrievalToken(origin: 'https://github.com')!;
      service.retrievePlaintext(
        origin: 'https://github.com',
        itemId: 'item-gh',
        token: token,
      );
      expect(service.recentEntries, isNotEmpty);

      service.lock();
      expect(service.recentEntries, isEmpty);
      expect(service.isUnlocked, isFalse);
    });

    test('最近使用按 LRU 置顶并截断到上限', () {
      final items = [
        _makeItem(id: 'a', url: 'https://a.com'),
        _makeItem(id: 'b', url: 'https://b.com'),
        _makeItem(id: 'c', url: 'https://c.com'),
      ];
      final service = BrowserBridgeService(
        lookup: () => List.unmodifiable(items),
        maxRecent: 2,
      );
      service.unlock();

      for (final item in items) {
        final token =
            service.issueRetrievalToken(origin: item.urls.first)!;
        service.retrievePlaintext(
          origin: item.urls.first,
          itemId: item.id,
          token: token,
        );
      }
      expect(service.recentEntries.map((e) => e.id), ['c', 'b']);
    });
  });
}
