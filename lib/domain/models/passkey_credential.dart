/// 不可变的 Passkey（WebAuthn 凭证）条目。
///
/// 序列化输出使用 camelCase 键名；解析时同时兼容对应的 snake_case 别名。
class PasskeyCredential {
  const PasskeyCredential({
    required this.credentialId,
    required this.rpId,
    required this.userHandle,
    required this.username,
    required this.privateKeyCoseOrPkcs8,
    required this.publicKeyCose,
    this.signCount = 0,
    this.transports = const [],
    required this.createdAt,
  });

  /// 凭证标识（WebAuthn credential id，base64url/base64 编码字符串）。
  final String credentialId;

  /// 依赖方标识（Relying Party ID，通常为域名）。
  final String rpId;

  /// 用户句柄（WebAuthn user handle，编码字符串）。
  final String userHandle;

  /// 与该凭证关联的用户名。
  final String username;

  /// 私钥：COSE 私钥或 PKCS#8 编码（编码字符串）。
  final String privateKeyCoseOrPkcs8;

  /// 公钥：COSE 公钥（编码字符串）。
  final String publicKeyCose;

  /// 签名计数器，用于检测凭证是否被克隆。
  final int signCount;

  /// 传输方式，例如 `internal`、`usb`、`nfc`、`ble`、`hybrid`。
  final List<String> transports;

  /// 凭证创建时间（UTC）。
  final DateTime createdAt;

  factory PasskeyCredential.fromJson(Map<String, dynamic> json) {
    final transportsRaw =
        (json['transports'] as List<dynamic>? ?? const []);
    return PasskeyCredential(
      credentialId: _readString(json, 'credentialId', 'credential_id'),
      rpId: _readString(json, 'rpId', 'rp_id'),
      userHandle: _readString(json, 'userHandle', 'user_handle'),
      username: _readString(json, 'username', 'username'),
      privateKeyCoseOrPkcs8: _readString(
        json,
        'privateKeyCoseOrPkcs8',
        'private_key_cose_or_pkcs8',
      ),
      publicKeyCose: _readString(json, 'publicKeyCose', 'public_key_cose'),
      signCount: _readInt(json, 'signCount', 'sign_count'),
      transports: List.unmodifiable(transportsRaw.cast<String>()),
      createdAt: DateTime.parse(
        _readString(json, 'createdAt', 'created_at'),
      ),
    );
  }

  Map<String, dynamic> toJson() => {
    'credentialId': credentialId,
    'rpId': rpId,
    'userHandle': userHandle,
    'username': username,
    'privateKeyCoseOrPkcs8': privateKeyCoseOrPkcs8,
    'publicKeyCose': publicKeyCose,
    'signCount': signCount,
    if (transports.isNotEmpty) 'transports': List.unmodifiable(transports),
    'createdAt': createdAt.toUtc().toIso8601String(),
  };

  PasskeyCredential copyWith({
    String? credentialId,
    String? rpId,
    String? userHandle,
    String? username,
    String? privateKeyCoseOrPkcs8,
    String? publicKeyCose,
    int? signCount,
    List<String>? transports,
    DateTime? createdAt,
  }) {
    return PasskeyCredential(
      credentialId: credentialId ?? this.credentialId,
      rpId: rpId ?? this.rpId,
      userHandle: userHandle ?? this.userHandle,
      username: username ?? this.username,
      privateKeyCoseOrPkcs8:
          privateKeyCoseOrPkcs8 ?? this.privateKeyCoseOrPkcs8,
      publicKeyCose: publicKeyCose ?? this.publicKeyCose,
      signCount: signCount ?? this.signCount,
      transports: List.unmodifiable(transports ?? this.transports),
      createdAt: createdAt ?? this.createdAt,
    );
  }

  static String _readString(
    Map<String, dynamic> json,
    String camelKey,
    String snakeKey,
  ) =>
      (json[camelKey] ?? json[snakeKey]) as String;

  static int _readInt(Map<String, dynamic> json, String camelKey, String snakeKey) {
    final value = json[camelKey] ?? json[snakeKey];
    if (value is int) return value;
    if (value is num) return value.toInt();
    return 0;
  }
}
