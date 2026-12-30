import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pine_vault/data/services/local_ipc_service.dart';
import 'package:pine_vault/domain/services/ipc_protocol.dart';

class _FakeBridge implements VaultBridge {
  _FakeBridge() {
    records.addAll([
      IpcCredentialRecord(
        id: 'x1',
        title: 'GitHub',
        username: 'octocat',
        password: 'gh-pa-123',
        urls: const ['https://github.com'],
        tags: const ['work'],
      ),
      IpcCredentialRecord(
        id: 'x2',
        title: '邮箱',
        username: 'me@example.com',
        password: 'mail-pa-456',
        urls: const ['https://mail.example.com'],
      ),
    ]);
  }

  bool unlocked = false;
  final List<IpcCredentialRecord> records = [];
  int searchCalls = 0;
  int getCalls = 0;
  int saveCalls = 0;

  @override
  Future<bool> isUnlocked() async => unlocked;

  @override
  Future<List<IpcCredentialSummary>> search(
    String query, {
    int limit = 20,
  }) async {
    searchCalls++;
    final matched = records.where(
      (record) =>
          record.title.contains(query) || record.username.contains(query),
    );
    return matched
        .map(
          (record) => IpcCredentialSummary(
            id: record.id!,
            title: record.title,
            username: record.username,
            urls: record.urls,
            tags: record.tags,
            favorite: false,
          ),
        )
        .take(limit)
        .toList();
  }

  @override
  Future<IpcCredentialRecord?> getCredential(String id) async {
    getCalls++;
    for (final record in records) {
      if (record.id == id) return record;
    }
    return null;
  }

  @override
  Future<bool> saveCredential(IpcCredentialRecord record) async {
    saveCalls++;
    records.add(record);
    return true;
  }
}

(Map<String, Object?>, Uint8List) _decode(Uint8List frame) {
  final decoded = IpcFrameCodec.decode(frame);
  expect(decoded.status, IpcFrameStatus.ok, reason: 'frame 必须解码成功');
  return (decoded.json!, frame);
}

class _Harness {
  _Harness(this.token) {
    service = LocalIpcService(bridge: bridge, tokenStore: tokenStore);
  }

  final String token;
  final _FakeBridge bridge = _FakeBridge();
  late final IpcTokenStore tokenStore = InMemoryIpcTokenStore(
    utf8.encode(token),
  );
  late final LocalIpcService service;

  Future<String> hello() async {
    final frame = IpcFrameCodec.encode(const {
      'id': 'hello-1',
      'type': 'hello',
    });
    final (body, _) = _decode(await service.handleFrameBytes(frame));
    expect(body['ok'], isTrue);
    final challenge = (body['body'] as Map<String, Object?>)['challenge'];
    expect(challenge, isNotNull);
    return challenge as String;
  }

  Future<Map<String, Object?>> send({
    required IpcRequestType type,
    required Map<String, Object?> body,
    String? challenge,
    String? nonce,
    String? hmac,
    bool sign = true,
  }) async {
    final id = 'req-${DateTime.now().microsecondsSinceEpoch}-${body.hashCode}';
    final usedNonce = nonce ?? randomBase64Url(16);
    final usedChallenge = challenge ?? await hello();
    String? resolvedHmac = hmac;
    if (sign) {
      final bodyJson = jsonEncode(body);
      resolvedHmac ??= IpcAuth.sign(
        utf8.encode(token),
        IpcAuth.canonicalMessage(
          id: id,
          type: type.name,
          challenge: usedChallenge,
          nonce: usedNonce,
          bodyJson: bodyJson,
        ),
      );
    }
    final frame = IpcFrameCodec.encode({
      'id': id,
      'type': type.name,
      'nonce': usedNonce,
      'challenge': usedChallenge,
      'hmac': resolvedHmac,
      'body': body,
    });
    final (response, _) = _decode(await service.handleFrameBytes(frame));
    return response;
  }
}

void main() {
  const token = 'local-shared-token-9f3c2a71';

  test('hello 下发 challenge 与帧上限', () async {
    final harness = _Harness(token);
    final frame = IpcFrameCodec.encode(const {'id': 'h', 'type': 'hello'});
    final (body, _) = _decode(await harness.service.handleFrameBytes(frame));

    expect(body['ok'], isTrue);
    final payload = body['body'] as Map<String, Object?>;
    expect(payload['challenge'], isNotNull);
    expect(payload['maxFrameBytes'], ipcMaxFrameBytes);
    expect(payload['expiresInMs'], greaterThan(0));
  });

  test('health 无需认证即返回存活', () async {
    final harness = _Harness(token);
    final frame = IpcFrameCodec.encode(const {'id': 'hp', 'type': 'health'});
    final (body, _) = _decode(await harness.service.handleFrameBytes(frame));

    expect(body['ok'], isTrue);
    expect((body['body'] as Map)['status'], 'ok');
  });

  test('未携带 HMAC 的请求被拒绝', () async {
    final harness = _Harness(token);
    final response = await harness.send(
      type: IpcRequestType.search,
      body: const {'query': 'GitHub'},
      sign: false,
    );

    expect(response['ok'], isFalse);
    expect((response['error'] as Map)['code'], IpcErrorCode.unauthorized);
    expect(harness.bridge.searchCalls, 0);
  });

  test('HMAC 错误被拒绝', () async {
    final harness = _Harness(token);
    final response = await harness.send(
      type: IpcRequestType.search,
      body: const {'query': 'GitHub'},
      hmac: 'deadbeef',
    );

    expect(response['ok'], isFalse);
    expect((response['error'] as Map)['code'], IpcErrorCode.unauthorized);
    expect(harness.bridge.searchCalls, 0);
  });

  test('challenge 一次性：重复使用第二个请求被拒', () async {
    final harness = _Harness(token);
    final challenge = await harness.hello();

    final first = await harness.send(
      type: IpcRequestType.ping,
      body: const {},
      challenge: challenge,
    );
    expect(first['ok'], isTrue);

    final second = await harness.send(
      type: IpcRequestType.ping,
      body: const {},
      challenge: challenge,
    );
    expect(second['ok'], isFalse);
    expect((second['error'] as Map)['code'], IpcErrorCode.unauthorized);
  });

  test('搜索回调：解锁后返回条目且列表不含口令；未解锁拒绝', () async {
    final harness = _Harness(token);

    final locked = await harness.send(
      type: IpcRequestType.search,
      body: const {'query': 'GitHub'},
    );
    expect(locked['ok'], isFalse);
    expect((locked['error'] as Map)['code'], IpcErrorCode.locked);

    harness.bridge.unlocked = true;
    final unlocked = await harness.send(
      type: IpcRequestType.search,
      body: const {'query': 'GitHub'},
    );

    expect(unlocked['ok'], isTrue);
    final items = (unlocked['body'] as Map)['items'] as List<Object?>;
    expect(items.length, 1);
    final item = items.first as Map<String, Object?>;
    expect(item['title'], 'GitHub');
    expect(item.containsKey('password'), isFalse);
    expect(harness.bridge.searchCalls, 1);
  });

  test('取密：解锁后返回整条；未知 id 报 notFound；未解锁报 locked', () async {
    final harness = _Harness(token);
    harness.bridge.unlocked = true;

    final found = await harness.send(
      type: IpcRequestType.getCredential,
      body: const {'id': 'x1'},
    );
    expect(found['ok'], isTrue);
    final item = (found['body'] as Map)['item'] as Map<String, Object?>;
    expect(item['username'], 'octocat');
    expect(item['password'], 'gh-pa-123');

    final missing = await harness.send(
      type: IpcRequestType.getCredential,
      body: const {'id': 'nope'},
    );
    expect(missing['ok'], isFalse);
    expect((missing['error'] as Map)['code'], IpcErrorCode.notFound);

    harness.bridge.unlocked = false;
    final locked = await harness.send(
      type: IpcRequestType.getCredential,
      body: const {'id': 'x1'},
    );
    expect(locked['ok'], isFalse);
    expect((locked['error'] as Map)['code'], IpcErrorCode.locked);
  });

  test('取密：entryId 别名兼容；缺少 id 报 badRequest', () async {
    final harness = _Harness(token);
    harness.bridge.unlocked = true;

    // 旧扩展双发 `entryId` 时，Dart 侧应作为别名取到条目。
    final found = await harness.send(
      type: IpcRequestType.getCredential,
      body: const {'entryId': 'x1'},
    );
    expect(found['ok'], isTrue);
    final item = (found['body'] as Map)['item'] as Map<String, Object?>;
    expect(item['username'], 'octocat');

    // `id` / `entryId` 均缺失时保持原有 badRequest 错误码行为。
    final missing = await harness.send(
      type: IpcRequestType.getCredential,
      body: const {},
    );
    expect(missing['ok'], isFalse);
    expect((missing['error'] as Map)['code'], IpcErrorCode.badRequest);
    expect(harness.bridge.getCalls, 1);
  });

  test('存密：解锁后写入回调；未解锁拒绝', () async {
    final harness = _Harness(token);

    final locked = await harness.send(
      type: IpcRequestType.saveCredential,
      body: const {
        'title': '新条目',
        'username': 'new@example.com',
        'password': 'new-pa',
        'urls': ['https://example.com'],
      },
    );
    expect(locked['ok'], isFalse);
    expect((locked['error'] as Map)['code'], IpcErrorCode.locked);
    expect(harness.bridge.saveCalls, 0);

    harness.bridge.unlocked = true;
    final saved = await harness.send(
      type: IpcRequestType.saveCredential,
      body: const {
        'title': '新条目',
        'username': 'new@example.com',
        'password': 'new-pa',
        'urls': ['https://example.com'],
      },
    );
    expect(saved['ok'], isTrue);
    expect(harness.bridge.saveCalls, 1);
  });

  test('存密：兼容 url 单值 / 缺 title / 缺 id 的旧扩展负载', () async {
    final harness = _Harness(token);
    harness.bridge.unlocked = true;

    final saved = await harness.send(
      type: IpcRequestType.saveCredential,
      body: const {
        'url': 'https://example.com/login',
        'username': 'legacy@example.com',
        'password': 'legacy-pa',
      },
    );
    expect(saved['ok'], isTrue);
    expect(harness.bridge.saveCalls, 1);

    final record = harness.bridge.records.last;
    expect(record.urls, ['https://example.com/login']);
    expect(record.title, 'legacy@example.com');
    expect(record.id, isNull);
  });

  test('IpcCredentialRecord.fromJson：字段别名与缺省兜底不抛类型异常', () {
    // 旧扩展负载：仅 `url` 单值、无 username / title / id。
    final record = IpcCredentialRecord.fromJson(const {
      'url': 'https://a.example.com',
      'password': 'p',
    });
    expect(record.urls, ['https://a.example.com']);
    expect(record.title, 'https://a.example.com');
    expect(record.username, '');
    expect(record.id, isNull);

    // 新契约：`urls` 数组优先；显式 title / id 保留。
    final withUrls = IpcCredentialRecord.fromJson(const {
      'urls': ['https://b.example.com'],
      'url': 'https://legacy.example.com',
      'title': '备注标题',
      'username': 'u1',
      'password': 'p2',
      'id': 'c1',
    });
    expect(withUrls.urls, ['https://b.example.com']);
    expect(withUrls.title, '备注标题');
    expect(withUrls.id, 'c1');
  });

  test('超大帧与截断帧结构化拒绝', () async {
    final harness = _Harness(token);

    final oversized = Uint8List(ipcHeaderBytes + 4);
    ByteData.sublistView(
      oversized,
    ).setUint32(0, ipcMaxFrameBytes + 1, Endian.little);
    final big = await harness.service.handleFrameBytes(oversized);
    final bigBody = _decode(big).$1;
    expect(bigBody['ok'], isFalse);
    expect((bigBody['error'] as Map)['code'], IpcErrorCode.frameTooLarge);

    final truncated = Uint8List(ipcHeaderBytes + 2);
    ByteData.sublistView(truncated).setUint32(0, 100, Endian.little);
    final truncatedResp = await harness.service.handleFrameBytes(truncated);
    final truncatedBody = _decode(truncatedResp).$1;
    expect(truncatedBody['ok'], isFalse);
    expect((truncatedBody['error'] as Map)['code'], IpcErrorCode.badFrame);

    final badJson = Uint8List(ipcHeaderBytes + 5);
    ByteData.sublistView(badJson).setUint32(0, 5, Endian.little);
    badJson.setAll(ipcHeaderBytes, utf8.encode('{nope'));
    final malformedResp = await harness.service.handleFrameBytes(badJson);
    final malformedBody = _decode(malformedResp).$1;
    expect(malformedBody['ok'], isFalse);
    expect((malformedBody['error'] as Map)['code'], IpcErrorCode.malformedJson);
  });

  test('并发帧：多个认证搜索请求全部成功且回调次数一致', () async {
    final harness = _Harness(token);
    harness.bridge.unlocked = true;

    // 每个并发请求各自领取一次性 challenge。
    final challenges = await Future.wait(
      List.generate(8, (_) => harness.hello()),
    );

    final responses = await Future.wait(
      challenges.map(
        (challenge) => harness.send(
          type: IpcRequestType.search,
          body: const {'query': ''},
          challenge: challenge,
        ),
      ),
    );

    expect(responses.every((r) => r['ok'] == true), isTrue);
    expect(harness.bridge.searchCalls, 8);
    for (final response in responses) {
      final items = (response['body'] as Map)['items'] as List<Object?>;
      expect(items.length, 2);
    }
  });

  test('unlockStatus 如实返回解锁状态', () async {
    final harness = _Harness(token);

    final locked = await harness.send(
      type: IpcRequestType.unlockStatus,
      body: const {},
    );
    expect(locked['ok'], isTrue);
    expect((locked['body'] as Map)['unlocked'], isFalse);

    harness.bridge.unlocked = true;
    final unlocked = await harness.send(
      type: IpcRequestType.unlockStatus,
      body: const {},
    );
    expect((unlocked['body'] as Map)['unlocked'], isTrue);
  });
}
