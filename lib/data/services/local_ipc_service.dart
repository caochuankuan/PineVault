import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../../domain/services/ipc_protocol.dart';

/// 浏览器 Native Host 与松匣主 App 的本地 IPC 服务。
///
/// 职责边界：
/// - 只处理本机帧字节（UDS / loopback TCP / Windows Named Pipe 均可接入），不直接联网。
/// - 搜索、取密、存密全部委托给注入的 [VaultBridge]；浏览器侧不解密密钥库、不持有主密钥，
///   只有主 App 解锁后回调才返回真实数据。
/// - 会话握手：`hello` 换取一次性 challenge；其后每个请求携带 challenge + nonce +
///   HMAC-SHA256，用本机共享 token 校验，防止本机其它进程冒充扩展。
///
/// 传输接入说明：
/// - macOS / Linux / Android：dart:io 已实测支持 Unix domain socket：
///   `ServerSocket.bind(InternetAddress(path, type: InternetAddressType.unix), 0)`，
///   客户端 `Socket.connect(InternetAddress(path, type: InternetAddressType.unix), 0)`；
///   套接字文件与 token 文件均应限制为 0600（目录 0700）。
/// - Windows：无 UDS，由 C++ Named Pipe 读出字节帧后经 MethodChannel 调入
///   [LocalIpcService.handleFrameBytes]，本服务不感知管道类型。
/// - 回退方案：若某平台 dart:io 不支持 UDS，改用 127.0.0.1 随机端口 loopback TCP，
///   端口 / 套接字路径写入 0600 描述文件；即使走 TCP，所有非握手请求仍必须通过
///   token + HMAC 校验，不接受裸连接。

/// 条目摘要（搜索列表返回，不含口令等敏感字段）。
class IpcCredentialSummary {
  const IpcCredentialSummary({
    required this.id,
    required this.title,
    required this.username,
    required this.urls,
    required this.tags,
    required this.favorite,
  });

  final String id;
  final String title;
  final String username;
  final List<String> urls;
  final List<String> tags;
  final bool favorite;

  Map<String, Object?> toJson() => {
    'id': id,
    'title': title,
    'username': username,
    'urls': urls,
    'tags': tags,
    'favorite': favorite,
  };
}

/// 整条条目（取密返回 / 存密入参）。
class IpcCredentialRecord {
  const IpcCredentialRecord({
    this.id,
    required this.title,
    required this.username,
    required this.password,
    this.urls = const [],
    this.notes = '',
    this.tags = const [],
    this.totpSecret,
  });

  final String? id;
  final String title;
  final String username;
  final String password;
  final List<String> urls;
  final String notes;
  final List<String> tags;
  final String? totpSecret;

  factory IpcCredentialRecord.fromJson(Map<String, Object?> json) {
    List<String> strings(String key) =>
        (json[key] is List<Object?> ? json[key] as List<Object?> : const [])
            .map((e) => e?.toString() ?? '')
            .toList();

    // 兼容扩展旧写法：`url` 单字符串兜底为 `urls` 数组。
    var urls = strings('urls');
    if (urls.isEmpty) {
      final singleUrl = json['url'];
      if (singleUrl != null && singleUrl.toString().isNotEmpty) {
        urls = [singleUrl.toString()];
      }
    }

    // `title` 缺失时回退用户名，再回退 url，保证归档条目有可读标题。
    final rawTitle = json['title']?.toString() ?? '';
    final rawUsername = json['username']?.toString() ?? '';
    final rawUrl = json['url']?.toString() ?? '';
    final fallbackTitle = rawUsername.isNotEmpty ? rawUsername : rawUrl;
    final title = rawTitle.isNotEmpty ? rawTitle : fallbackTitle;

    // `id` 缺失或非字符串时置空（可空字段），不抛类型转换异常。
    final rawId = json['id'];
    final id = rawId is String && rawId.isNotEmpty ? rawId : null;

    return IpcCredentialRecord(
      id: id,
      title: title,
      username: rawUsername,
      password: json['password']?.toString() ?? '',
      urls: urls,
      notes: json['notes']?.toString() ?? '',
      tags: strings('tags'),
      totpSecret: json['totpSecret']?.toString(),
    );
  }

  Map<String, Object?> toJson() => {
    if (id != null) 'id': id,
    'title': title,
    'username': username,
    'password': password,
    'urls': urls,
    'notes': notes,
    'tags': tags,
    if (totpSecret != null) 'totpSecret': totpSecret,
  };
}

/// 主 App 注入的密钥库回调。
///
/// 实现方必须保证：密钥库未解锁时 [isUnlocked] 返回 false，其余回调不得返回真实条目；
/// 浏览器扩展侧永远接触不到解密库与主密钥。
abstract class VaultBridge {
  Future<bool> isUnlocked();
  Future<List<IpcCredentialSummary>> search(String query, {int limit});
  Future<IpcCredentialRecord?> getCredential(String id);
  Future<bool> saveCredential(IpcCredentialRecord record);
}

/// 本机共享 token 存储。首启生成；后续读取同一 token。
abstract class IpcTokenStore {
  Future<List<int>> readOrCreateToken();
}

/// 内存 token 存储，主要用于测试。
class InMemoryIpcTokenStore implements IpcTokenStore {
  InMemoryIpcTokenStore(List<int> token)
    : _token = List<int>.unmodifiable(token);

  final List<int> _token;

  @override
  Future<List<int>> readOrCreateToken() async => List<int>.of(_token);
}

/// 默认本机 IPC 接入点路径常量，供后续 UDS / Named Pipe 集成对齐。
abstract final class IpcPaths {
  /// UDS 套接字文件名。
  static const String socketFileName = 'pinevault_bridge.sock';

  /// 受限数据目录下的 token 文件名。
  static const String tokenFileName = 'bridge_token';

  /// 默认 UDS 路径：优先 `$XDG_RUNTIME_DIR`，缺失时回退 `/tmp`。
  static String defaultSocketPath() {
    final runtimeDir = Platform.environment['XDG_RUNTIME_DIR'];
    if (runtimeDir != null && runtimeDir.isNotEmpty) {
      return '$runtimeDir/$socketFileName';
    }
    return '/tmp/$socketFileName';
  }

  /// 默认 token 文件路径：落在受限数据目录（通常为 app support 目录）。
  static String defaultTokenPath(String dataDir) => '$dataDir/$tokenFileName';
}

/// 受限权限文件 token 存储：首启生成 32 字节随机 token，以 0600 落盘。
///
/// token 以 base64url 文本写入；HMAC 密钥取其 UTF-8 字节。目录权限应由调用方
/// （平台安全存储封装或安装脚本）限制为 0700。
class FileIpcTokenStore implements IpcTokenStore {
  FileIpcTokenStore(this.file);

  final File file;

  @override
  Future<List<int>> readOrCreateToken() async {
    if (await file.exists()) {
      final existing = (await file.readAsString()).trim();
      if (existing.isNotEmpty) return utf8.encode(existing);
    }
    final token = randomBase64Url(32);
    await file.parent.create(recursive: true);
    await file.writeAsString(token, flush: true);
    await _restrictMode(file);
    return utf8.encode(token);
  }

  Future<void> _restrictMode(File file) async {
    if (Platform.isWindows) return;
    await Process.run('chmod', ['0600', file.path]);
  }
}

/// 一次性 challenge 登记表：签发即带过期时间，消费后立即移除。
class _ChallengeRegistry {
  final Map<String, DateTime> _issued = {};

  String issue(Duration ttl) {
    final challenge = randomBase64Url(32);
    _issued[challenge] = DateTime.now().add(ttl);
    return challenge;
  }

  /// 消费一个 challenge；不存在、已过期或已用过均返回 false。
  bool consume(String challenge) {
    final expiresAt = _issued.remove(challenge);
    if (expiresAt == null) return false;
    return expiresAt.isAfter(DateTime.now());
  }

  void pruneExpired() {
    final now = DateTime.now();
    _issued.removeWhere((_, expiresAt) => !expiresAt.isAfter(now));
  }
}

/// 串行化异步临界区（token 加载与 challenge 状态变更）。
class _AsyncMutex {
  Future<void> _chain = Future<void>.value();

  Future<T> lock<T>(FutureOr<T> Function() action) {
    final previous = _chain;
    final completer = Completer<void>();
    _chain = completer.future;
    return previous.then((_) => action()).whenComplete(completer.complete);
  }
}

class LocalIpcService {
  LocalIpcService({
    required this.bridge,
    required IpcTokenStore tokenStore,
    this.challengeTtl = const Duration(seconds: 30),
    this.onUnlockRequest,
  }) : _tokenStore = tokenStore;

  final VaultBridge bridge;
  final IpcTokenStore _tokenStore;
  final _ChallengeRegistry _challenges = _ChallengeRegistry();
  final _AsyncMutex _mutex = _AsyncMutex();
  final Duration challengeTtl;

  /// 外部（浏览器扩展）请求解锁回调：返回 `unlocked` 与可选 `pending`。
  final Future<Map<String, Object?>> Function()? onUnlockRequest;

  List<int>? _token;
  DateTime? _lastAuthenticatedAt;

  /// 最近一次通过 challenge + HMAC-SHA256 鉴权的请求时间（本地时间）。
  /// 用于主 App 判断浏览器扩展是否已通过 Native Host 连入。
  DateTime? get lastAuthenticatedAt => _lastAuthenticatedAt;

  /// 处理一整帧字节，返回完整响应帧字节。
  ///
  /// 入参应为交付完整边界的一帧（长度头 + JSON 负载）；解析失败、认证失败、
  /// 密钥库未解锁等情况均以结构化错误帧返回，不向调用方抛异常。
  Future<Uint8List> handleFrameBytes(Uint8List frame) async {
    final decoded = IpcFrameCodec.decode(frame);
    if (!decoded.isOk) {
      return _errorFrame(
        id: '',
        type: IpcRequestType.health,
        status: decoded.status,
      );
    }

    final IpcRequest request;
    try {
      request = IpcRequest.fromJson(decoded.json!);
    } on IpcProtocolException catch (e) {
      // 回显请求字段时同样做类型守卫：id / type 为非字符串时不得在错误帧构造阶段
      // 二次抛出 TypeError，避免击穿帧处理流程。
      final rawId = decoded.json?['id'];
      final rawType = decoded.json?['type'];
      return _errorFrame(
        id: rawId is String ? rawId : '',
        type:
            IpcRequestTypeX.tryParse(rawType is String ? rawType : null) ??
            IpcRequestType.health,
        code: e.code,
        message: e.message,
      );
    }

    return _dispatch(request);
  }

  Future<Uint8List> _dispatch(IpcRequest request) async {
    switch (request.type) {
      case IpcRequestType.hello:
        return _hello(request);
      case IpcRequestType.health:
        return _health(request);
      case IpcRequestType.ping:
      case IpcRequestType.unlockStatus:
      case IpcRequestType.unlock:
      case IpcRequestType.search:
      case IpcRequestType.getCredential:
      case IpcRequestType.saveCredential:
        break;
    }

    if (!await _authenticate(request)) {
      return _respond(
        request,
        ok: false,
        errorCode: IpcErrorCode.unauthorized,
        errorMessage: 'invalid or expired challenge / HMAC',
      );
    }

    switch (request.type) {
      case IpcRequestType.ping:
        return _respond(
          request,
          body: {
            'pong': true,
            'serverTime': DateTime.now().toUtc().toIso8601String(),
          },
          issueChallenge: true,
        );
      case IpcRequestType.unlockStatus:
        final unlocked = await bridge.isUnlocked();
        return _respond(
          request,
          body: {'unlocked': unlocked},
          issueChallenge: true,
        );
      case IpcRequestType.unlock:
        final cb = onUnlockRequest;
        final Map<String, Object?> body = cb != null
            ? await cb()
            : {'unlocked': await bridge.isUnlocked()};
        return _respond(request, body: body, issueChallenge: true);
      case IpcRequestType.search:
        if (!await bridge.isUnlocked()) return _locked(request);
        final query = request.body['query']?.toString() ?? '';
        final rawLimit = request.body['limit'];
        final limit = rawLimit is num ? rawLimit.toInt().clamp(1, 100) : 20;
        final items = await bridge.search(query, limit: limit);
        return _respond(
          request,
          body: {'items': items.map((item) => item.toJson()).toList()},
          issueChallenge: true,
        );
      case IpcRequestType.getCredential:
        if (!await bridge.isUnlocked()) return _locked(request);
        // 兼容扩展双发：契约字段 `id` 为主，`entryId` 为旧宿主别名过渡。
        final rawId = request.body['id'] ?? request.body['entryId'];
        final id = rawId?.toString();
        if (id == null || id.isEmpty) {
          return _respond(
            request,
            ok: false,
            errorCode: IpcErrorCode.badRequest,
            errorMessage: 'id required',
          );
        }
        final record = await bridge.getCredential(id);
        if (record == null) {
          return _respond(
            request,
            ok: false,
            errorCode: IpcErrorCode.notFound,
            errorMessage: 'credential not found',
          );
        }
        return _respond(
          request,
          body: {'item': record.toJson()},
          issueChallenge: true,
        );
      case IpcRequestType.saveCredential:
        if (!await bridge.isUnlocked()) return _locked(request);
        final record = IpcCredentialRecord.fromJson(request.body);
        final saved = await bridge.saveCredential(record);
        if (!saved) {
          return _respond(
            request,
            ok: false,
            errorCode: IpcErrorCode.saveFailed,
            errorMessage: 'save failed',
          );
        }
        return _respond(
          request,
          body: {'saved': true, 'id': record.id},
          issueChallenge: true,
        );
      case IpcRequestType.hello:
      case IpcRequestType.health:
        // 上面已分流，不会到达。
        return _respond(
          request,
          ok: false,
          errorCode: IpcErrorCode.internalError,
        );
    }
  }

  Future<Uint8List> _hello(IpcRequest request) async {
    final challenge = await _mutex.lock(() => _challenges.issue(challengeTtl));
    return _respond(
      request,
      body: {
        'challenge': challenge,
        'expiresInMs': challengeTtl.inMilliseconds,
        'maxFrameBytes': ipcMaxFrameBytes,
      },
    );
  }

  Future<Uint8List> _health(IpcRequest request) async {
    return _respond(
      request,
      body: {
        'status': 'ok',
        'serverTime': DateTime.now().toUtc().toIso8601String(),
      },
    );
  }

  Future<bool> _authenticate(IpcRequest request) async {
    final challenge = request.challenge;
    final nonce = request.nonce;
    if (challenge == null || nonce == null) return false;

    final consumed = await _mutex.lock(() => _challenges.consume(challenge));
    if (!consumed) return false;

    final token = await _loadToken();
    final verified = IpcAuth.verify(
      token: token,
      id: request.id,
      type: request.type.name,
      challenge: challenge,
      nonce: nonce,
      body: request.body,
      providedHmac: request.hmac,
    );
    if (verified) {
      _lastAuthenticatedAt = DateTime.now();
    }
    return verified;
  }

  Future<List<int>> _loadToken() => _mutex.lock(() async {
    _token ??= await _tokenStore.readOrCreateToken();
    return List<int>.of(_token!);
  });

  Future<Uint8List> _locked(IpcRequest request) => _respond(
    request,
    ok: false,
    errorCode: IpcErrorCode.locked,
    errorMessage: 'vault is locked',
  );

  Future<Uint8List> _respond(
    IpcRequest request, {
    bool ok = true,
    Object? body,
    String? errorCode,
    String? errorMessage,
    bool issueChallenge = false,
  }) async {
    // 非握手请求处理期间 challenge 已被消费（含鉴权失败、locked、notFound 等错误分支）。
    // 必须在响应里下发新的一次性 challenge，否则长驻 Native Host / Windows pipe 会话
    // 在第一次锁定/错误响应后永久陷入 challengeInvalid / unauthorized 死锁。
    final shouldIssueChallenge =
        issueChallenge ||
        (request.type != IpcRequestType.hello &&
            request.type != IpcRequestType.health);
    String? challenge;
    if (shouldIssueChallenge) {
      challenge = await _mutex.lock(() => _challenges.issue(challengeTtl));
    }
    final payload = buildResponse(
      id: request.id,
      type: request.type,
      ok: ok,
      body: body,
      challenge: challenge,
      errorCode: errorCode,
      errorMessage: errorMessage,
    );
    return IpcFrameCodec.encode(payload);
  }

  Uint8List _errorFrame({
    required String id,
    required IpcRequestType type,
    IpcFrameStatus? status,
    String? code,
    String? message,
  }) {
    final resolvedCode =
        code ??
        switch (status ?? IpcFrameStatus.malformed) {
          IpcFrameStatus.frameTooLarge => IpcErrorCode.frameTooLarge,
          IpcFrameStatus.truncated => IpcErrorCode.badFrame,
          IpcFrameStatus.malformed => IpcErrorCode.malformedJson,
          IpcFrameStatus.ok => IpcErrorCode.internalError,
        };
    final payload = buildResponse(
      id: id,
      type: type,
      ok: false,
      errorCode: resolvedCode,
      errorMessage: message ?? status?.name ?? 'invalid frame',
    );
    return IpcFrameCodec.encode(payload);
  }
}
