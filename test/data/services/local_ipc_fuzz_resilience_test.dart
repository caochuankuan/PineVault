// 畸形帧 / 模糊输入 / 并发 socket 韧性测试。
//
// 覆盖攻击面：
// 1. 截断 / 畸形帧头（0~3 字节、长度头 0、声明长度与实际 body 不符）；
// 2. 超大 / 溢出长度字段（0xFFFFFFFF、0x80000000、2 MiB、1 MiB 边界）；
// 3. 非 UTF-8、畸形 JSON、非对象顶层、字段类型混淆（int / list / Map 串位）；
// 4. 深层嵌套（2000 层数组）与 200KB 大字符串；
// 5. HMAC / challenge 异常形态（空、奇数、非 hex、伪造、复用、长度不一致）；
// 6. 真实 UDS 传输层：半包重组、粘包拆分、30 个并发已认证客户端无串包。
//
// 韧性前提：`handleFrameBytes` 对任何不可信输入都返回结构化错误帧，
// 不向调用方抛出未捕获异常，且单次畸形输入不污染后续合法请求。

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pine_vault/data/services/local_ipc_service.dart';
import 'package:pine_vault/domain/services/ipc_protocol.dart';

const String _token = 'fuzz-shared-token-7c522bb9';

/// 带延迟的假桥接：模拟密钥库回调异步等待，暴露并发调度问题。
class _DelayedBridge implements VaultBridge {
  _DelayedBridge({this.unlocked = true});

  bool unlocked;
  int searchCalls = 0;
  int getCalls = 0;

  static final _rng = Random.secure();

  @override
  Future<bool> isUnlocked() async => unlocked;

  @override
  Future<List<IpcCredentialSummary>> search(
    String query, {
    int limit = 20,
  }) async {
    searchCalls++;
    await Future.delayed(Duration(milliseconds: 15 + _rng.nextInt(30)));
    return [
      IpcCredentialSummary(
        id: 'x1',
        title: 'GitHub',
        username: 'octocat',
        urls: const ['https://github.com'],
        tags: const ['work'],
        favorite: false,
      ),
    ];
  }

  @override
  Future<IpcCredentialRecord?> getCredential(String id) async {
    getCalls++;
    return null;
  }

  @override
  Future<bool> saveCredential(IpcCredentialRecord record) async => true;
}

/// 手工构造帧：4 字节小端长度头 + 指定 body 字节。
Uint8List _rawFrame(List<int> body, {int? declaredLength}) {
  final declared = declaredLength ?? body.length;
  final frame = Uint8List(ipcHeaderBytes + body.length);
  ByteData.sublistView(frame).setUint32(0, declared, Endian.little);
  frame.setAll(ipcHeaderBytes, body);
  return frame;
}

/// 断言响应帧自身满足 4B 头声明长度与实际 body 字节数一致。
Map<String, Object?> _expectConsistent(Uint8List frame) {
  expect(frame.length, greaterThanOrEqualTo(ipcHeaderBytes),
      reason: '错误帧至少含长度头');
  final len = ByteData.sublistView(frame).getUint32(0, Endian.little);
  expect(len, frame.length - ipcHeaderBytes,
      reason: '帧头声明长度必须与实际 body 字节数一致');
  final bodyBytes = Uint8List.sublistView(
    frame,
    ipcHeaderBytes,
    frame.length,
  );
  final decoded = IpcFrameCodec.decode(frame);
  expect(decoded.status, IpcFrameStatus.ok,
      reason: '错误帧本身必须是合法 JSON 负载: ${utf8.decode(bodyBytes)}');
  return decoded.json!;
}

/// 客户端侧持久化帧读取器：避免在同一 Socket 上重复创建流订阅丢缓冲。
class _ClientPeer {
  _ClientPeer(this.socket);

  final Socket socket;
  final BytesBuilder pending = BytesBuilder();
  final List<Completer<Uint8List>> waiting = [];
  bool listening = false;

  void _ensureListening() {
    if (listening) return;
    listening = true;
    socket.listen(_onData, onError: (_) {}, onDone: () {});
  }

  void _onData(List<int> chunk) {
    pending.add(chunk);
    _drain();
  }

  void _drain() {
    while (waiting.isNotEmpty) {
      final bytes = pending.toBytes();
      if (bytes.length < ipcHeaderBytes) return;
      final len = ByteData.sublistView(bytes).getUint32(0, Endian.little);
      if (len > ipcMaxFrameBytes) {
        pending.clear();
        waiting.removeAt(0).completeError(StateError('oversized frame'));
        return;
      }
      if (bytes.length < ipcHeaderBytes + len) return;
      final frame = Uint8List.sublistView(
        bytes,
        0,
        ipcHeaderBytes + len,
      );
      pending.clear();
      if (bytes.length > ipcHeaderBytes + len) {
        pending.add(Uint8List.sublistView(bytes, ipcHeaderBytes + len));
      }
      waiting.removeAt(0).complete(frame);
    }
  }

  Future<Uint8List> nextFrame() {
    _ensureListening();
    final completer = Completer<Uint8List>();
    waiting.add(completer);
    _drain();
    return completer.future;
  }

  void close() => socket.destroy();
}

class _Harness {
  _Harness({_DelayedBridge? bridge})
    : bridge = bridge ?? _DelayedBridge(),
      service = LocalIpcService(
        bridge: bridge ?? _DelayedBridge(),
        tokenStore: InMemoryIpcTokenStore(utf8.encode(_token)),
      );

  final _DelayedBridge bridge;
  final LocalIpcService service;

  String _sign(
    String id,
    IpcRequestType type,
    String challenge,
    String nonce,
    Map<String, Object?> body,
  ) {
    return IpcAuth.sign(
      utf8.encode(_token),
      IpcAuth.canonicalMessage(
        id: id,
        type: type.name,
        challenge: challenge,
        nonce: nonce,
        bodyJson: jsonEncode(body),
      ),
    );
  }

  /// 直接喂原始 JSON 对象给服务，返回解码后的响应。
  Future<Map<String, Object?>> sendJson(
    Map<String, Object?> payload, {
    Uint8List? rawBodyBytes,
  }) async {
    final body = rawBodyBytes ?? utf8.encode(jsonEncode(payload));
    final resp = await service.handleFrameBytes(_rawFrame(body));
    return _expectConsistent(resp);
  }

  Future<String> hello() async {
    final resp = await sendJson(const {'id': 'fuzz-hello', 'type': 'hello'});
    expect(resp['ok'], isTrue);
    final challenge =
        (resp['body'] as Map<String, Object?>)['challenge'] as String;
    expect(challenge, isNotEmpty);
    return challenge;
  }

  Future<Map<String, Object?>> sendSigned(
    IpcRequestType type,
    Map<String, Object?> body, {
    required String challenge,
    String? hmac,
    String? nonce,
    String? requestId,
  }) async {
    final id = requestId ?? 'fuzz-${Random.secure().nextInt(1 << 30)}';
    final usedNonce = nonce ?? randomBase64Url(16);
    final resolvedHmac = hmac ??
        _sign(id, type, challenge, usedNonce, body);
    final payload = <String, Object?>{
      'id': id,
      'type': type.name,
      'nonce': usedNonce,
      'challenge': challenge,
      'hmac': resolvedHmac,
      'body': body,
    };
    return sendJson(payload);
  }

  /// 合法存活探测，用于证明畸形输入后内部流状态未被污染。
  Future<bool> healthOk() async {
    final resp = await sendJson(const {'id': 'fuzz-health', 'type': 'health'});
    return resp['ok'] == true;
  }
}

void main() {
  group('1. 截断 / 畸形帧头', () {
    test('长度 0/1/2/3 字节输入不抛异常并返回错误帧', () async {
      final harness = _Harness();
      for (final length in [0, 1, 2, 3]) {
        final frame = Uint8List(length);
        Object? response;
        Object? thrown;
        try {
          response = await harness.service.handleFrameBytes(frame);
        } catch (e) {
          thrown = e;
        }
        expect(thrown, isNull, reason: '$length 字节输入不应击穿帧处理');
        final decoded = _expectConsistent(response as Uint8List);
        expect(decoded['ok'], isFalse);
      }
      expect(await harness.healthOk(), isTrue);
    });

    test('长度头声明 0（空 body）按畸形帧拒绝且后续 health 正常', () async {
      final harness = _Harness();
      final body = utf8.encode('');
      final resp = await harness.service.handleFrameBytes(
        _rawFrame(body, declaredLength: 0),
      );
      final decoded = _expectConsistent(resp);
      expect(decoded['ok'], isFalse);
      final code = (decoded['error'] as Map)['code'];
      expect(code, isIn(const [IpcErrorCode.malformedJson, IpcErrorCode.badFrame]));
      expect(await harness.healthOk(), isTrue);
    });

    test('头声明长度 5 但实际 body 仅 2 字节，判为截断错误帧', () async {
      final harness = _Harness();
      final body = utf8.encode('ab');
      final resp = await harness.service.handleFrameBytes(
        _rawFrame(body, declaredLength: 5),
      );
      final decoded = _expectConsistent(resp);
      expect(decoded['ok'], isFalse);
      expect((decoded['error'] as Map)['code'], IpcErrorCode.badFrame);
      expect(await harness.healthOk(), isTrue);
    });
  });

  group('2. 超大 / 溢出长度字段', () {
    Future<Map<String, Object?>> feedHeader(int declared, Uint8List body) {
      final harness = _Harness();
      final frame = _rawFrame(body, declaredLength: declared);
      return harness.service.handleFrameBytes(frame).then(_expectConsistent);
    }

    test('0xFFFFFFFF / 0x80000000 / 2 MiB 头声明拒绝为 frameTooLarge', () async {
      final body = utf8.encode('{"id":"r","type":"health"}');
      for (final declared in [
        0xFFFFFFFF,
        0x80000000,
        2 * 1024 * 1024,
      ]) {
        final decoded = await feedHeader(declared, body);
        expect(decoded['ok'], isFalse);
        expect(
          (decoded['error'] as Map)['code'],
          IpcErrorCode.frameTooLarge,
          reason: '声明 $declared 应判超限',
        );
      }
      expect(await _Harness().healthOk(), isTrue);
    });

    test('恰好 1 MiB 合法 JSON 负载被接受', () async {
      const base = {'id': 'r', 'type': 'health', 'pad': ''};
      final baseLength = utf8.encode(jsonEncode(base)).length;
      final padLen = ipcMaxFrameBytes - baseLength;
      expect(padLen, greaterThan(0));
      final payload = {
        'id': 'r',
        'type': 'health',
        'pad': 'x' * padLen,
      };
      final body = utf8.encode(jsonEncode(payload));
      expect(body.length, ipcMaxFrameBytes);

      final harness = _Harness();
      final resp = await harness.service.handleFrameBytes(_rawFrame(body));
      final decoded = _expectConsistent(resp);
      expect(decoded['ok'], isTrue);
    });

    test('1 MiB + 1 字节 body 拒绝为 frameTooLarge，错误帧自洽', () async {
      final harness = _Harness();
      final body = utf8.encode('x' * (ipcMaxFrameBytes + 1));
      final resp = await harness.service.handleFrameBytes(
        _rawFrame(body, declaredLength: ipcMaxFrameBytes + 1),
      );
      final decoded = _expectConsistent(resp);
      expect(decoded['ok'], isFalse);
      expect((decoded['error'] as Map)['code'], IpcErrorCode.frameTooLarge);
      expect(await harness.healthOk(), isTrue);
    });
  });

  group('3. 非 UTF-8 / 畸形 JSON / 非对象 / 类型混淆', () {
    test('非法 UTF-8 字节序列不抛异常', () async {
      final harness = _Harness();
      final resp = await harness.service.handleFrameBytes(
        _rawFrame(const [0xFF, 0xFE, 0x00, 0x41]),
      );
      final decoded = _expectConsistent(resp);
      expect(decoded['ok'], isFalse);
      expect(
        (decoded['error'] as Map)['code'],
        isIn(const [IpcErrorCode.malformedJson, IpcErrorCode.badFrame]),
      );
    });

    test('语法错误 JSON 判为 malformedJson', () async {
      final harness = _Harness();
      for (final badJson in ['{"type":', '{"a":1', '[1,2', 'NaN', '{"id":'] ) {
        final resp = await harness.service.handleFrameBytes(
          _rawFrame(utf8.encode(badJson)),
        );
        final decoded = _expectConsistent(resp);
        expect(decoded['ok'], isFalse, reason: '$badJson 应被拒绝');
      }
      expect(await harness.healthOk(), isTrue);
    });

    test('顶层为数字 / 字符串 / 数组 / null / 布尔的 JSON 判为 malformed', () async {
      final harness = _Harness();
      for (final topLevel in ['42', '"str"', '[1,2,3]', 'null', 'true']) {
        final resp = await harness.service.handleFrameBytes(
          _rawFrame(utf8.encode(topLevel)),
        );
        final decoded = _expectConsistent(resp);
        expect(decoded['ok'], isFalse);
        expect((decoded['error'] as Map)['code'], IpcErrorCode.malformedJson);
      }
    });

    test('字段类型混淆（int / list / Map 串位）全部回落结构化错误帧', () async {
      final harness = _Harness();
      final malformedPayloads = <Map<String, Object?>>[
        {'id': 'r1', 'type': 42},
        {'id': 'r1', 'type': ['search']},
        {'id': 'r1', 'type': 'search', 'body': 'not-an-object'},
        {'id': 'r1', 'type': 'search', 'body': 7},
        {'id': 'r1', 'type': 'search', 'body': [1, 2]},
        {'id': {'x': 1}, 'type': 'health'},
        {'id': 42, 'type': 'health'},
        {'id': 'r1', 'type': 'ping', 'nonce': 42},
        {'id': 'r1', 'type': 'ping', 'nonce': {'a': 1}},
        {'id': 'r1', 'type': 'ping', 'nonce': [1]},
        {'id': 'r1', 'type': 'ping', 'challenge': 42},
        {'id': 'r1', 'type': 'ping', 'challenge': {'c': 1}},
        {'id': 'r1', 'type': 'ping', 'challenge': [1]},
        {'id': 'r1', 'type': 'ping', 'hmac': 42},
        {'id': 'r1', 'type': 'ping', 'hmac': ['a']},
        {'id': 'r1', 'type': 'ping', 'hmac': {'h': 1}},
        {
          'id': 'r1',
          'type': 'search',
          'body': {'query': 'x', 'limit': [1, 2]},
        },
      ];
      for (final payload in malformedPayloads) {
        Object? thrown;
        Map<String, Object?> decoded;
        try {
          final resp = await harness.service.handleFrameBytes(
            _rawFrame(utf8.encode(jsonEncode(payload))),
          );
          decoded = _expectConsistent(resp);
        } catch (e) {
          thrown = e;
          rethrow;
        }
        expect(thrown, isNull, reason: 'payload=$payload 不应抛出未捕获异常');
        expect(decoded['ok'], isFalse, reason: 'payload=$payload 应被拒绝');
      }
      expect(await harness.healthOk(), isTrue);
    });

    test('存密路径 urls / tags 为非数组类型不抛 TypeError', () async {
      final harness = _Harness();
      final challenge = await harness.hello();
      for (final badBody in [
        {'title': 't', 'urls': 'not-a-list', 'tags': 'x'},
        {'title': 't', 'urls': 42},
        {'title': 1, 'username': true, 'password': null},
      ]) {
        final resp = await harness.sendSigned(
          IpcRequestType.saveCredential,
          badBody,
          challenge: challenge,
        );
        // 鉴权后进入 Record.fromJson；容错后应落到业务错误或成功，而非击穿。
        expect(resp, isA<Map<String, Object?>>());
      }
    });
  });

  group('4. 深层嵌套与超大字符串', () {
    test('2000 层嵌套数组不触发 StackOverflow / 未捕获异常', () async {
      final harness = _Harness();
      final depth = 2000;
      final buffer = StringBuffer()
        ..write('[' * depth)
        ..write('1')
        ..write(']' * depth);
      final body = utf8.encode(buffer.toString());

      Object? thrown;
      Map<String, Object?> decoded;
      try {
        final resp = await harness.service.handleFrameBytes(_rawFrame(body));
        decoded = _expectConsistent(resp);
      } catch (e) {
        thrown = e;
        rethrow;
      }
      expect(thrown, isNull);
      // 顶层数组非对象，协议层应判畸形；关键是进程未崩溃。
      expect(decoded['ok'], isFalse);
      expect(await harness.healthOk(), isTrue);
    });

    test('200KB 大字符串搜索请求响应不崩', () async {
      final harness = _Harness(bridge: _DelayedBridge(unlocked: true));
      final challenge = await harness.hello();
      final bigQuery = 'x' * 200 * 1024;
      final resp = await harness.sendSigned(
        IpcRequestType.search,
        {'query': bigQuery, 'limit': 10},
        challenge: challenge,
      );
      expect(resp['ok'], isTrue);
      expect((resp['body'] as Map)['items'], isNotEmpty);
    });
  });

  group('5. HMAC / challenge 时序与异常形态', () {
    final token = utf8.encode(_token);

    test('异常 HMAC（空 / 奇数长度 / 非 hex / 长度不符）校验返回 false 不抛异常', () {
      for (final hmac in ['', 'a', 'zz', 'zzz', 'not-a-hex', '00', 'A' * 63]) {
        Object? thrown;
        bool result;
        try {
          result = IpcAuth.verify(
            token: token,
            id: 'r1',
            type: 'search',
            challenge: 'ch-1',
            nonce: 'n1',
            body: const {'query': 'x'},
            providedHmac: hmac,
          );
        } catch (e) {
          thrown = e;
          rethrow;
        }
        expect(thrown, isNull, reason: 'hmac=$hmac 不应抛异常');
        expect(result, isFalse);
      }
      // 等长但内容错误同样返回 false。
      final good = IpcAuth.sign(token, 'r1\nsearch\nch-1\nn1\n{"query":"x"}');
      expect(
        IpcAuth.verify(
          token: token,
          id: 'r1',
          type: 'search',
          challenge: 'ch-1',
          nonce: 'n1',
          body: const {'query': 'x'},
          providedHmac: good,
        ),
        isTrue,
      );
      expect(
        IpcAuth.verify(
          token: token,
          id: 'r1',
          type: 'search',
          challenge: 'ch-1',
          nonce: 'n1',
          body: const {'query': 'x'},
          providedHmac: '0' * good.length,
        ),
        isFalse,
      );
    });

    test('伪造 / 缺失 / 复用 challenge 与错误 HMAC 均被拒绝', () async {
      final harness = _Harness();

      // 伪造 challenge（服务端从未签发）。
      final forged = await harness.sendSigned(
        IpcRequestType.ping,
        const {},
        challenge: 'forged-challenge-abc',
      );
      expect(forged['ok'], isFalse);
      expect((forged['error'] as Map)['code'], IpcErrorCode.unauthorized);

      // 合法签发但 HMAC 为空。
      final emptyChallenge = await harness.hello();
      final emptyHmac = await harness.sendSigned(
        IpcRequestType.ping,
        const {},
        challenge: emptyChallenge,
        hmac: '',
      );
      expect(emptyHmac['ok'], isFalse);
      expect((emptyHmac['error'] as Map)['code'], IpcErrorCode.unauthorized);

      // 同一 challenge 复用：第二次被拒（新签发一个干净 challenge）。
      final reuseChallenge = await harness.hello();
      final first = await harness.sendSigned(
        IpcRequestType.ping,
        const {},
        challenge: reuseChallenge,
      );
      expect(first['ok'], isTrue);
      final second = await harness.sendSigned(
        IpcRequestType.ping,
        const {},
        challenge: reuseChallenge,
      );
      expect(second['ok'], isFalse);
      expect((second['error'] as Map)['code'], IpcErrorCode.unauthorized);

      // 错误 HMAC。
      final another = await harness.hello();
      final badHmac = await harness.sendSigned(
        IpcRequestType.ping,
        const {},
        challenge: another,
        hmac: 'deadbeef',
      );
      expect(badHmac['ok'], isFalse);
      expect((badHmac['error'] as Map)['code'], IpcErrorCode.unauthorized);
      expect(await harness.healthOk(), isTrue);
    });
  });

  group('6. 真实 UDS 传输层：半包 / 粘包 / 并发', () {
    late ServerSocket server;
    late LocalIpcService service;
    late String socketPath;
    final peers = <Socket>[];

    Future<void> pumpPeer(Socket socket) async {
      final pending = BytesBuilder();
      await for (final chunk in socket) {
        pending.add(chunk);
        while (true) {
          final bytes = pending.toBytes();
          if (bytes.length < ipcHeaderBytes) break;
          final len = ByteData.sublistView(bytes).getUint32(
            0,
            Endian.little,
          );
          if (len > ipcMaxFrameBytes) {
            // 防御：超长声明不等待 body，直接回错误帧并清空缓冲。
            final resp = await service.handleFrameBytes(
              Uint8List.sublistView(bytes, 0, ipcHeaderBytes),
            );
            socket.add(resp);
            pending.clear();
            break;
          }
          if (bytes.length < ipcHeaderBytes + len) break;
          final frame = Uint8List.sublistView(bytes, 0, ipcHeaderBytes + len);
          final resp = await service.handleFrameBytes(frame);
          socket.add(resp);
          pending.clear();
          if (bytes.length > ipcHeaderBytes + len) {
            pending.add(
              Uint8List.sublistView(bytes, ipcHeaderBytes + len),
            );
          }
        }
      }
      socket.destroy();
    }

    setUpAll(() async {
      socketPath =
          '/tmp/pv_fuzz_${Random.secure().nextInt(1 << 30)}.sock';
      final bridge = _DelayedBridge(unlocked: true);
      service = LocalIpcService(
        bridge: bridge,
        tokenStore: InMemoryIpcTokenStore(utf8.encode(_token)),
      );
      if (await File(socketPath).exists()) {
        await File(socketPath).delete();
      }
      server = await ServerSocket.bind(
        InternetAddress(socketPath, type: InternetAddressType.unix),
        0,
      );
      server.listen((socket) {
        peers.add(socket);
        pumpPeer(socket);
      });
    });

    tearDownAll(() async {
      for (final socket in peers) {
        socket.destroy();
      }
      await server.close();
      final file = File(socketPath);
      if (await file.exists()) await file.delete();
      // 服务关闭后套接字文件必须被清理。
      expect(await file.exists(), isFalse);
    });

    test('半包：完整帧拆成 1 字节 / 7 字节 / 剩余字节分段送达', () async {
      final socket = await Socket.connect(
        InternetAddress(socketPath, type: InternetAddressType.unix),
        0,
      );
      final peer = _ClientPeer(socket);
      final payload = utf8.encode(
        jsonEncode(const {'id': 'half-1', 'type': 'health'}),
      );
      final frame = _rawFrame(payload);

      socket.add(frame.sublist(0, 1));
      await Future.delayed(const Duration(milliseconds: 20));
      socket.add(frame.sublist(1, 8));
      await Future.delayed(const Duration(milliseconds: 20));
      socket.add(frame.sublist(8));

      final resp = await peer.nextFrame();
      final decoded = _expectConsistent(resp);
      expect(decoded['ok'], isTrue);
      expect(decoded['id'], 'half-1');
      peer.close();
    });

    test('粘包：两个完整帧一次性连发，服务端拆成两个独立响应帧', () async {
      final socket = await Socket.connect(
        InternetAddress(socketPath, type: InternetAddressType.unix),
        0,
      );
      final peer = _ClientPeer(socket);
      final frame1 = _rawFrame(
        utf8.encode(jsonEncode(const {'id': 'stick-1', 'type': 'health'})),
      );
      final frame2 = _rawFrame(
        utf8.encode(jsonEncode(const {'id': 'stick-2', 'type': 'health'})),
      );
      socket.add([...frame1, ...frame2]);

      final resp1 = await peer.nextFrame();
      final resp2 = await peer.nextFrame();
      final d1 = _expectConsistent(resp1);
      final d2 = _expectConsistent(resp2);
      expect(d1['id'], 'stick-1');
      expect(d2['id'], 'stick-2');
      expect(d1['ok'], isTrue);
      expect(d2['ok'], isTrue);
      peer.close();
    });

    test('30 个并发已认证客户端：响应 id 与请求一一匹配，无串包', () async {
      const clientCount = 30;
      final futures = List<Future<Map<String, Object?>>>.generate(
        clientCount,
        (index) async {
          final socket = await Socket.connect(
            InternetAddress(socketPath, type: InternetAddressType.unix),
            0,
          );
          final peer = _ClientPeer(socket);
          try {
            // 握手取 challenge。
            socket.add(
              _rawFrame(
                utf8.encode(
                  jsonEncode({'id': 'c-$index-hello', 'type': 'hello'}),
                ),
              ),
            );
            final helloResp = await peer.nextFrame();
            final helloDecoded = _expectConsistent(helloResp);
            final challenge =
                (helloDecoded['body'] as Map<String, Object?>)['challenge']
                    as String;

            final requestId = 'c-$index-search';
            final nonce = randomBase64Url(16);
            const body = {'query': 'GitHub', 'limit': 5};
            final hmac = IpcAuth.sign(
              utf8.encode(_token),
              IpcAuth.canonicalMessage(
                id: requestId,
                type: IpcRequestType.search.name,
                challenge: challenge,
                nonce: nonce,
                bodyJson: jsonEncode(body),
              ),
            );
            socket.add(
              _rawFrame(
                utf8.encode(
                  jsonEncode(<String, Object?>{
                    'id': requestId,
                    'type': IpcRequestType.search.name,
                    'nonce': nonce,
                    'challenge': challenge,
                    'hmac': hmac,
                    'body': body,
                  }),
                ),
              ),
            );
            final resp = await peer.nextFrame();
            return _expectConsistent(resp);
          } finally {
            peer.close();
          }
        },
      );

      final responses = await Future.wait(futures);
      expect(responses.length, clientCount);
      for (var i = 0; i < clientCount; i++) {
        final resp = responses[i];
        expect(resp['ok'], isTrue, reason: '客户端 $i 应成功');
        expect(resp['id'], 'c-$i-search', reason: '响应不得串到其他请求');
        expect((resp['body'] as Map)['items'], isNotEmpty);
      }
    });
  });
}
