import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

/// 浏览器 Native Host 与松匣主 App 之间的本地认证 IPC 协议定义。
///
/// 线格式（所有平台一致）：
///
/// ```
/// +------------------+---------------------------+
/// | 4 字节小端 uint32 | UTF-8 JSON 负载（无 BOM） |
/// | payloadLength     | payload                   |
/// +------------------+---------------------------+
/// ```
///
/// - 单帧最大 [ipcMaxFrameBytes]（长度头不计入 JSON 负载上限）。
/// - 认证：本机共享 token（受限权限文件 / 平台安全存储，首启生成）+
///   HMAC-SHA256(challenge, token)，防止本机其它进程冒充浏览器扩展。
/// - 本文件为纯 Dart 领域层，不依赖 Flutter / dart:io，可直接单元测试。

/// 单帧 JSON 负载最大字节数，1 MiB。
const int ipcMaxFrameBytes = 1 << 20;

/// 长度头字节数：4 字节小端 uint32。
const int ipcHeaderBytes = 4;

/// 支持的请求类型。
///
/// - [hello]：握手，换取服务端一次性 challenge（不需要 HMAC）。
/// - [health]：存活探测（不需要 HMAC）。
/// - [ping]：认证后回环。
/// - [unlockStatus]：查询密钥库是否已解锁。
/// - [search]：按关键字检索条目（列表项不含口令）。
/// - [getCredential]：按 id 取整条条目（含口令）。
/// - [saveCredential]：新增 / 保存条目。
enum IpcRequestType {
  hello,
  health,
  ping,
  unlockStatus,
  search,
  getCredential,
  saveCredential,
}

extension IpcRequestTypeX on IpcRequestType {
  static IpcRequestType? tryParse(String? value) =>
      IpcRequestType.values.asNameMap()[value];
}

/// 协议级错误码，随响应 `error.code` 返回。
abstract final class IpcErrorCode {
  static const String badFrame = 'badFrame';
  static const String malformedJson = 'malformedJson';
  static const String unknownType = 'unknownType';
  static const String badRequest = 'badRequest';
  static const String unauthorized = 'unauthorized';
  static const String challengeInvalid = 'challengeInvalid';
  static const String locked = 'locked';
  static const String notFound = 'notFound';
  static const String saveFailed = 'saveFailed';
  static const String frameTooLarge = 'frameTooLarge';
  static const String internalError = 'internalError';
}

/// 协议解析异常。
class IpcProtocolException implements Exception {
  IpcProtocolException(this.code, this.message);

  final String code;
  final String message;

  @override
  String toString() => 'IpcProtocolException($code): $message';
}

/// 帧解码结果状态。
enum IpcFrameStatus {
  ok,
  truncated,
  frameTooLarge,
  malformed,
}

class IpcDecodedFrame {
  const IpcDecodedFrame(this.status, {this.json});

  final IpcFrameStatus status;
  final Map<String, Object?>? json;

  bool get isOk => status == IpcFrameStatus.ok;
}

/// 长度分帧编解码（纯函数，无状态）。
abstract final class IpcFrameCodec {
  /// 将 JSON 负载编码为完整帧（4 字节小端长度头 + UTF-8 JSON）。
  ///
  /// 负载超过 [ipcMaxFrameBytes] 时抛出 [IpcProtocolException]。
  static Uint8List encode(Map<String, Object?> payload) {
    final body = utf8.encode(jsonEncode(payload));
    if (body.length > ipcMaxFrameBytes) {
      throw IpcProtocolException(
        IpcErrorCode.frameTooLarge,
        'payload ${body.length} bytes exceeds $ipcMaxFrameBytes',
      );
    }
    final frame = Uint8List(ipcHeaderBytes + body.length);
    ByteData.sublistView(frame).setUint32(0, body.length, Endian.little);
    frame.setAll(ipcHeaderBytes, body);
    return frame;
  }

  /// 解码一整帧（调用方需保证已交付完整帧边界；截断 / 超限 / 非法 JSON 均显式标注）。
  static IpcDecodedFrame decode(Uint8List frame) {
    if (frame.length < ipcHeaderBytes) {
      return const IpcDecodedFrame(IpcFrameStatus.malformed);
    }
    final payloadLength =
        ByteData.sublistView(frame).getUint32(0, Endian.little);
    if (payloadLength > ipcMaxFrameBytes) {
      return const IpcDecodedFrame(IpcFrameStatus.frameTooLarge);
    }
    if (frame.length < ipcHeaderBytes + payloadLength) {
      return const IpcDecodedFrame(IpcFrameStatus.truncated);
    }
    final body = Uint8List.sublistView(
      frame,
      ipcHeaderBytes,
      ipcHeaderBytes + payloadLength,
    );
    Object? decoded;
    try {
      decoded = jsonDecode(utf8.decode(body));
    } on FormatException {
      return const IpcDecodedFrame(IpcFrameStatus.malformed);
    }
    if (decoded is! Map<String, Object?>) {
      return const IpcDecodedFrame(IpcFrameStatus.malformed);
    }
    return IpcDecodedFrame(IpcFrameStatus.ok, json: decoded);
  }
}

/// 认证相关纯函数：HMAC-SHA256、报文规范化、常量时间比较。
abstract final class IpcAuth {
  /// 以 [token] 为密钥对规范化报文做 HMAC-SHA256，返回小写 hex。
  static String sign(List<int> token, String message) =>
      Hmac(sha256, token).convert(utf8.encode(message)).toString();

  /// 规范化请求体 JSON（键序由构造方保证，客户端与服务端使用同一份 Map 序列化）。
  static String canonicalBody(Map<String, Object?> body) => jsonEncode(body);

  /// 参与 HMAC 计算的规范化报文，字段以 `\n` 分隔，避免跨字段歧义。
  static String canonicalMessage({
    required String id,
    required String type,
    required String challenge,
    required String nonce,
    required String bodyJson,
  }) =>
      '$id\n$type\n$challenge\n$nonce\n$bodyJson';

  /// 校验请求 HMAC。任何字段缺失或不一致均返回 false（不泄露具体失败点）。
  static bool verify({
    required List<int> token,
    required String id,
    required String type,
    required String challenge,
    required String nonce,
    required Map<String, Object?> body,
    required String? providedHmac,
  }) {
    if (providedHmac == null || providedHmac.isEmpty) return false;
    final bodyJson = canonicalBody(body);
    final expected = sign(
      token,
      canonicalMessage(
        id: id,
        type: type,
        challenge: challenge,
        nonce: nonce,
        bodyJson: bodyJson,
      ),
    );
    return _constantTimeEquals(expected, providedHmac);
  }
}

bool _constantTimeEquals(String a, String b) {
  if (a.length != b.length) return false;
  var diff = 0;
  for (var i = 0; i < a.length; i++) {
    diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
  }
  return diff == 0;
}

/// 生成 [byteCount] 字节安全随机数的 base64url（无填充）。
String randomBase64Url(int byteCount) {
  final random = Random.secure();
  final bytes = List<int>.generate(byteCount, (_) => random.nextInt(256));
  return base64Url.encode(bytes).replaceAll('=', '');
}

/// 已解码的 IPC 请求。
class IpcRequest {
  const IpcRequest({
    required this.id,
    required this.type,
    this.nonce,
    this.challenge,
    this.hmac,
    this.body = const {},
  });

  final String id;
  final IpcRequestType type;
  final String? nonce;
  final String? challenge;
  final String? hmac;
  final Map<String, Object?> body;

  factory IpcRequest.fromJson(Map<String, Object?> json) {
    final id = json['id'];
    if (id is! String || id.isEmpty) {
      throw IpcProtocolException(
        IpcErrorCode.badRequest,
        'request id must be a non-empty string',
      );
    }
    final type = IpcRequestTypeX.tryParse(
      json['type'] is String ? json['type'] as String : null,
    );
    if (type == null) {
      throw IpcProtocolException(
        IpcErrorCode.unknownType,
        'unsupported request type: ${json['type']}',
      );
    }
    final rawBody = json['body'];
    if (rawBody != null && rawBody is! Map<String, Object?>) {
      throw IpcProtocolException(
        IpcErrorCode.badRequest,
        'request body must be a JSON object',
      );
    }
    // nonce / challenge / hmac 为可选字段；非字符串类型按缺失处理，避免 `as String?`
    // 抛出未捕获的 TypeError 击穿帧处理流程。
    String? optionalString(String key) =>
        json[key] is String ? json[key] as String : null;

    return IpcRequest(
      id: id,
      type: type,
      nonce: optionalString('nonce'),
      challenge: optionalString('challenge'),
      hmac: optionalString('hmac'),
      body: rawBody is Map<String, Object?> ? rawBody : const {},
    );
  }
}

/// 构造响应 JSON（尚未分帧；调用方经 [IpcFrameCodec.encode] 输出帧字节）。
Map<String, Object?> buildResponse({
  required String id,
  required IpcRequestType type,
  required bool ok,
  Object? body,
  String? challenge,
  String? errorCode,
  String? errorMessage,
}) {
  return {
    'id': id,
    'type': type.name,
    'ok': ok,
    'body': ?body,
    'challenge': ?challenge,
    if (!ok)
      'error': {
        'code': errorCode ?? IpcErrorCode.internalError,
        'message': errorMessage ?? '',
      },
  };
}
