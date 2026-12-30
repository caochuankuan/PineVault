import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:pine_vault/data/services/local_ipc_service.dart';
import 'package:pine_vault/domain/services/ipc_protocol.dart';

class _StubBridge implements VaultBridge {
  _StubBridge({required this.unlocked});

  bool unlocked;

  @override
  Future<bool> isUnlocked() async => unlocked;

  @override
  Future<IpcCredentialRecord?> getCredential(String id) async => null;

  @override
  Future<List<IpcCredentialSummary>> search(String query, {int limit = 20}) async =>
      const [];

  @override
  Future<bool> saveCredential(IpcCredentialRecord record) async => false;
}

Future<Map<String, Object?>> _sendUnlock(
  LocalIpcService service,
  List<int> token, {
  required String id,
}) async {
  final helloFrame = IpcFrameCodec.encode({'id': '$id-h', 'type': 'hello'});
  final helloResp = IpcFrameCodec.decode(
    await service.handleFrameBytes(Uint8List.fromList(helloFrame)),
  );
  final challenge =
      (helloResp.json!['body'] as Map)['challenge'] as String;
  const body = <String, Object?>{'origin': 'chrome-extension://abc'};
  final nonce = randomBase64Url(16);
  final hmac = IpcAuth.sign(
    token,
    IpcAuth.canonicalMessage(
      id: id,
      type: 'unlock',
      challenge: challenge,
      nonce: nonce,
      bodyJson: jsonEncode(body),
    ),
  );
  final req = IpcFrameCodec.encode({
    'id': id,
    'type': 'unlock',
    'nonce': nonce,
    'challenge': challenge,
    'hmac': hmac,
    'body': body,
  });
  final resp = IpcFrameCodec.decode(await service.handleFrameBytes(req));
  expect(resp.status, IpcFrameStatus.ok);
  return resp.json!;
}

void main() {
  final token = utf8.encode('test-token-unlock');

  test('IpcRequest 支持解析 unlock 类型', () {
    final req = IpcRequest.fromJson({'id': 'r1', 'type': 'unlock'});
    expect(req.type, IpcRequestType.unlock);
  });

  test('unlock 鉴权通过后调用 onUnlockRequest 并透传 pending 状态', () async {
    var called = 0;
    final service = LocalIpcService(
      bridge: _StubBridge(unlocked: false),
      tokenStore: InMemoryIpcTokenStore(token),
      onUnlockRequest: () async {
        called++;
        return {'unlocked': false, 'pending': true};
      },
    );
    final resp = await _sendUnlock(service, token, id: 'u1');
    expect(resp['ok'], isTrue);
    final body = resp['body'] as Map<String, Object?>;
    expect(body['unlocked'], isFalse);
    expect(body['pending'], isTrue);
    expect(resp['challenge'], isNotNull);
    expect(called, 1);
  });

  test('未提供 onUnlockRequest 时 unlock 回退返回当前解锁状态', () async {
    final service = LocalIpcService(
      bridge: _StubBridge(unlocked: true),
      tokenStore: InMemoryIpcTokenStore(token),
    );
    final resp = await _sendUnlock(service, token, id: 'u2');
    expect(resp['ok'], isTrue);
    expect((resp['body'] as Map<String, Object?>)['unlocked'], isTrue);
  });
}
