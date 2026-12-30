import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pine_vault/domain/services/ipc_protocol.dart';

void main() {
  group('IpcFrameCodec 长度分帧', () {
    test('编解码回环保持 JSON 内容', () {
      const payload = {
        'id': 'r1',
        'type': 'search',
        'body': {
          'query': 'github',
          'limit': 10,
        },
      };

      final frame = IpcFrameCodec.encode(payload);
      final decoded = IpcFrameCodec.decode(frame);

      expect(decoded.status, IpcFrameStatus.ok);
      expect(decoded.json, payload);
    });

    test('长度头为 4 字节小端 uint32', () {
      final body = utf8.encode('{"a":1}');
      final frame = IpcFrameCodec.encode({'a': 1});
      final header = ByteData.sublistView(frame).getUint32(0, Endian.little);

      expect(header, body.length);
      expect(frame.length, ipcHeaderBytes + body.length);
    });

    test('负载超过 1MB 编码时拒绝', () {
      final huge = {'pad': 'x' * (ipcMaxFrameBytes + 1)};
      expect(
        () => IpcFrameCodec.encode(huge),
        throwsA(isA<IpcProtocolException>()),
      );
    });

    test('帧头声明的长度超过 1MB 时拒绝', () {
      final frame = Uint8List(ipcHeaderBytes + 8);
      ByteData.sublistView(frame)
          .setUint32(0, ipcMaxFrameBytes + 1, Endian.little);

      final decoded = IpcFrameCodec.decode(frame);
      expect(decoded.status, IpcFrameStatus.frameTooLarge);
    });

    test('实际字节少于帧头声明长度时判为截断', () {
      final frame = Uint8List(ipcHeaderBytes + 4);
      ByteData.sublistView(frame).setUint32(0, 100, Endian.little);

      final decoded = IpcFrameCodec.decode(frame);
      expect(decoded.status, IpcFrameStatus.truncated);
    });

    Uint8List rawFrame(String json) {
      final body = utf8.encode(json);
      final frame = Uint8List(ipcHeaderBytes + body.length);
      ByteData.sublistView(frame).setUint32(0, body.length, Endian.little);
      frame.setAll(ipcHeaderBytes, body);
      return frame;
    }

    test('非法 JSON / 非对象负载判为 malformed', () {
      expect(IpcFrameCodec.decode(rawFrame('{nope')).status,
          IpcFrameStatus.malformed);
      expect(IpcFrameCodec.decode(rawFrame('[1,2,3]')).status,
          IpcFrameStatus.malformed);
      expect(IpcFrameCodec.decode(rawFrame('42')).status,
          IpcFrameStatus.malformed);
      expect(IpcFrameCodec.decode(IpcFrameCodec.encode(const {'_': 1})).status,
          IpcFrameStatus.ok);
    });

    test('长度头不足 4 字节判为 malformed', () {
      final decoded = IpcFrameCodec.decode(Uint8List(3));
      expect(decoded.status, IpcFrameStatus.malformed);
    });
  });

  group('IpcAuth HMAC-SHA256', () {
    final token = utf8.encode('shared-token-0123456789');

    Map<String, Object?> defaultBody() => const {'query': 'github', 'limit': 10};

    String hmacFor({
      String id = 'r1',
      String type = 'search',
      String challenge = 'ch-1',
      String nonce = 'nonce-1',
      Map<String, Object?>? body,
      List<int>? key,
    }) {
      final bodyJson = jsonEncode(body ?? defaultBody());
      return IpcAuth.sign(
        key ?? token,
        IpcAuth.canonicalMessage(
          id: id,
          type: type,
          challenge: challenge,
          nonce: nonce,
          bodyJson: bodyJson,
        ),
      );
    }

    test('合法 HMAC 校验通过', () {
      expect(
        IpcAuth.verify(
          token: token,
          id: 'r1',
          type: 'search',
          challenge: 'ch-1',
          nonce: 'nonce-1',
          body: defaultBody(),
          providedHmac: hmacFor(),
        ),
        isTrue,
      );
    });

    test('HMAC 与 RFC 6234 风格实现一致（crypto 包交叉验证）', () {
      final expected = Hmac(sha256, token)
          .convert(utf8.encode(IpcAuth.canonicalMessage(
            id: 'r1',
            type: 'search',
            challenge: 'ch-1',
            nonce: 'nonce-1',
            bodyJson: jsonEncode(defaultBody()),
          )))
          .toString();
      expect(hmacFor(), expected);
    });

    test('token 错误时拒绝', () {
      expect(
        IpcAuth.verify(
          token: utf8.encode('other-token'),
          id: 'r1',
          type: 'search',
          challenge: 'ch-1',
          nonce: 'nonce-1',
          body: defaultBody(),
          providedHmac: hmacFor(),
        ),
        isFalse,
      );
    });

    test('篡改 id / type / challenge / nonce / body 均拒绝', () {
      final good = hmacFor();
      bool verifyWith(
              {String? id, String? type, String? challenge, String? nonce}) =>
          IpcAuth.verify(
            token: token,
            id: id ?? 'r1',
            type: type ?? 'search',
            challenge: challenge ?? 'ch-1',
            nonce: nonce ?? 'nonce-1',
            body: defaultBody(),
            providedHmac: good,
          );

      expect(verifyWith(id: 'r2'), isFalse);
      expect(verifyWith(type: 'ping'), isFalse);
      expect(verifyWith(challenge: 'ch-2'), isFalse);
      expect(verifyWith(nonce: 'nonce-2'), isFalse);
      expect(
        IpcAuth.verify(
          token: token,
          id: 'r1',
          type: 'search',
          challenge: 'ch-1',
          nonce: 'nonce-1',
          body: const {'query': 'gitlab'},
          providedHmac: good,
        ),
        isFalse,
      );
    });

    test('缺失 / 空 HMAC 或非法 hex 拒绝', () {
      expect(
        IpcAuth.verify(
          token: token,
          id: 'r1',
          type: 'search',
          challenge: 'ch-1',
          nonce: 'nonce-1',
          body: defaultBody(),
          providedHmac: null,
        ),
        isFalse,
      );
      expect(
        IpcAuth.verify(
          token: token,
          id: 'r1',
          type: 'search',
          challenge: 'ch-1',
          nonce: 'nonce-1',
          body: defaultBody(),
          providedHmac: '',
        ),
        isFalse,
      );
      expect(
        IpcAuth.verify(
          token: token,
          id: 'r1',
          type: 'search',
          challenge: 'ch-1',
          nonce: 'nonce-1',
          body: defaultBody(),
          providedHmac: 'not-a-hex',
        ),
        isFalse,
      );
    });
  });

  group('IpcRequest 解析', () {
    test('合法请求解析字段齐全', () {
      final request = IpcRequest.fromJson(const {
        'id': 'r1',
        'type': 'ping',
        'nonce': 'n1',
        'challenge': 'c1',
        'hmac': 'abc',
        'body': {'a': 1},
      });

      expect(request.id, 'r1');
      expect(request.type, IpcRequestType.ping);
      expect(request.nonce, 'n1');
      expect(request.body, {'a': 1});
    });

    test('缺少 id 抛 badRequest', () {
      expect(
        () => IpcRequest.fromJson(const {'type': 'ping'}),
        throwsA(isA<IpcProtocolException>()),
      );
    });

    test('未知 type 抛 unknownType', () {
      expect(
        () => IpcRequest.fromJson(const {'id': 'r1', 'type': 'explode'}),
        throwsA(isA<IpcProtocolException>().having(
          (e) => e.code,
          'code',
          IpcErrorCode.unknownType,
        )),
      );
    });

    test('body 非对象抛 badRequest', () {
      expect(
        () => IpcRequest.fromJson(const {'id': 'r1', 'type': 'ping', 'body': [1]}),
        throwsA(isA<IpcProtocolException>()),
      );
    });
  });

  group('buildResponse', () {
    test('成功响应携带 body', () {
      final response = buildResponse(
        id: 'r1',
        type: IpcRequestType.search,
        ok: true,
        body: const {
          'items': [
            {'id': 'x1', 'title': 'GitHub'},
          ],
        },
        challenge: 'ch-2',
      );

      expect(response['ok'], isTrue);
      expect(response['challenge'], 'ch-2');
      expect(response['body'], contains('items'));
      expect(response['error'], isNull);
    });

    test('失败响应携带 error 码与信息', () {
      final response = buildResponse(
        id: 'r1',
        type: IpcRequestType.search,
        ok: false,
        errorCode: IpcErrorCode.locked,
        errorMessage: 'vault is locked',
      );

      expect(response['ok'], isFalse);
      expect(response['error'], {
        'code': IpcErrorCode.locked,
        'message': 'vault is locked',
      });
    });
  });

  test('randomBase64Url 生成唯一且无填充', () {
    final values = {for (var i = 0; i < 20; i++) randomBase64Url(32)};
    expect(values.length, 20);
    expect(values.every((v) => !v.contains('=')), isTrue);
  });
}
