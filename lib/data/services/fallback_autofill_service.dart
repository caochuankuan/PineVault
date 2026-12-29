import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

/// 剪贴板写入函数，测试时可注入内存实现，避免依赖系统剪贴板。
typedef ClipboardWriter = Future<void> Function(String text);

/// 剪贴板读取函数，测试时可注入内存实现。
typedef ClipboardReader = Future<String?> Function();

/// 外部 App / URL scheme 启动回调，测试时可注入 fake 实现。
typedef UrlLauncherCallback = Future<bool> Function(Uri uri, LaunchMode mode);

/// 降级填充中涉及的可复制字段。
enum FallbackField { username, password, totp }

/// 单次复制动作的结果摘要。
class FallbackAutofillCopyResult {
  const FallbackAutofillCopyResult({
    required this.field,
    required this.label,
    required this.willBeCleared,
    this.cleanupTtl,
  });

  final FallbackField field;
  final String label;
  final bool willBeCleared;
  final Duration? cleanupTtl;
}

/// 当前降级填充的界面状态，供 Sheet / Dialog 订阅展示。
class FallbackAutofillStatus {
  const FallbackAutofillStatus({
    this.copiedFields = const [],
    this.guardedField,
    this.remainingSeconds,
    this.totalSeconds,
  });

  /// 本次会话内已经复制过的字段（按复制顺序）。
  final List<FallbackField> copiedFields;

  /// 正在等待定时清理的字段；为 null 表示没有待清理内容。
  final FallbackField? guardedField;

  /// 待清理字段距离自动清空的剩余秒数。
  final int? remainingSeconds;

  /// 待清理字段本次定时清理的总秒数。
  final int? totalSeconds;

  bool get hasActiveCleanup => guardedField != null;
}

class _CleanupEntry {
  _CleanupEntry({
    required this.field,
    required this.secret,
    required this.ttl,
  });

  final FallbackField field;
  final String secret;
  final Duration ttl;
  Timer? timer;
  Timer? ticker;
  late int remainingSeconds = ttl.inSeconds;

  void dispose() {
    timer?.cancel();
    ticker?.cancel();
  }
}

/// 系统自动填充（iOS/macOS 自签后系统 AutoFill）不可用时的降级服务。
///
/// 流程：逐项把账号 / 密码 / 动态验证码写入剪贴板，由用户手动粘贴回来源 App；
/// 密码与动态验证码复制后启动可配置秒数（默认 30 秒）的定时清理。
/// 清理时仅当剪贴板内容仍等于当初复制的敏感值才清空，避免误清用户新复制的内容。
/// 本服务不把任何明文写入日志。
class FallbackAutofillService {
  FallbackAutofillService({
    ClipboardWriter? clipboardWriter,
    ClipboardReader? clipboardReader,
    UrlLauncherCallback? launcher,
    Duration cleanupTtl = const Duration(seconds: 30),
  })  : _writeClipboard = clipboardWriter ?? _defaultWriteClipboard,
        _readClipboard = clipboardReader ?? _defaultReadClipboard,
        _launcher = launcher ?? _defaultLaunch,
        defaultCleanupTtl = cleanupTtl;

  final ClipboardWriter _writeClipboard;
  final ClipboardReader _readClipboard;
  final UrlLauncherCallback _launcher;

  /// 敏感字段（密码 / 动态验证码）默认的自动清理时长。
  final Duration defaultCleanupTtl;

  /// 界面订阅的实时状态；不包含任何明文。
  final ValueNotifier<FallbackAutofillStatus> status =
      ValueNotifier(const FallbackAutofillStatus());

  final Map<FallbackField, _CleanupEntry> _entries = {};
  final List<FallbackField> _copiedFields = [];
  FallbackField? _activeField;
  bool _disposed = false;

  /// 回源明确禁止的 scheme：浏览器网页、危险协议、商店/包名 scheme。
  static const _blockedSchemes = {
    'http',
    'https',
    'javascript',
    'data',
    'file',
    'vbscript',
    'about',
    'intent',
    'android-app',
  };

  /// 合法自定义 App scheme 语法：首字母，其后可含字母数字 / + . -。
  static final _schemePattern = RegExp(r'^[a-z][a-z0-9+.-]*$');

  static const _labels = {
    FallbackField.username: '账号',
    FallbackField.password: '密码',
    FallbackField.totp: '动态验证码',
  };

  static String labelOf(FallbackField field) => _labels[field]!;

  /// 复制账号到剪贴板。账号不属于高敏感信息，不挂定时清理。
  Future<FallbackAutofillCopyResult> copyUsername(String username) async {
    if (_disposed) return _emptyResult(FallbackField.username);
    final value = username.trim();
    await _writeClipboard(value);
    if (_disposed) return _emptyResult(FallbackField.username);
    _markCopied(FallbackField.username);
    _syncStatus();
    return FallbackAutofillCopyResult(
      field: FallbackField.username,
      label: labelOf(FallbackField.username),
      willBeCleared: false,
    );
  }

  /// 复制密码到剪贴板，并启动定时清理。
  Future<FallbackAutofillCopyResult> copyPassword(
    String password, {
    Duration? ttl,
  }) {
    return _copySecret(FallbackField.password, password, ttl);
  }

  /// 复制动态验证码到剪贴板，同样走定时清理。
  Future<FallbackAutofillCopyResult> copyTotp(
    String code, {
    Duration? ttl,
  }) {
    return _copySecret(FallbackField.totp, code.trim(), ttl);
  }

  /// 切回来源 App：通过注入的 launcher 打开来源 App 提供的 URL scheme。
  /// 返回 false 表示无法启动（scheme 不合法、被系统拒绝或启动抛异常）。
  Future<bool> returnToSourceApp(Uri sourceScheme) async {
    if (_disposed) return false;
    final uri = _validateSourceScheme(sourceScheme);
    if (uri == null) return false;
    try {
      final opened = await _launcher(uri, LaunchMode.externalApplication);
      if (_disposed) return false;
      return opened;
    } catch (_) {
      // 平台通道抛 PlatformException 等异常时安全降级，不向外抛出未捕获异常。
      return false;
    }
  }

  /// 校验回源 scheme：仅放行调用方显式传入的合法自定义 App scheme。
  /// 浏览器网页、危险协议、`android-app://` 与裸域名一律拒绝。
  Uri? _validateSourceScheme(Uri input) {
    final scheme = input.scheme.toLowerCase();
    if (scheme.isEmpty) return null;
    if (_blockedSchemes.contains(scheme)) return null;
    if (!_schemePattern.hasMatch(scheme)) return null;
    if (input.host.isEmpty) return null;
    return input;
  }

  /// 取消所有待执行的清理计时（例如 Sheet 关闭时调用）。
  void cancelPendingCleanup() {
    if (_disposed) return;
    for (final entry in _entries.values) {
      entry.dispose();
    }
    _entries.clear();
    _activeField = null;
    _syncStatus();
  }

  /// 释放资源，取消未完成的计时器；二次调用幂等安全。
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    cancelPendingCleanup();
    status.dispose();
  }

  Future<FallbackAutofillCopyResult> _copySecret(
    FallbackField field,
    String secret,
    Duration? ttl,
  ) async {
    if (_disposed) return _emptyResult(field);

    // 空秘密：先判空，绝不覆写用户现有剪贴板，也不启动清理 Timer。
    if (secret.trim().isEmpty) {
      _syncStatus();
      return _emptyResult(field);
    }

    await _writeClipboard(secret);
    if (_disposed) return _emptyResult(field);
    _markCopied(field);

    final effectiveTtl = ttl ?? defaultCleanupTtl;
    _entries[field]?.dispose();

    final entry = _CleanupEntry(field: field, secret: secret, ttl: effectiveTtl);
    _entries[field] = entry;

    entry.timer = Timer(effectiveTtl, () => _onTimerFired(entry));
    entry.ticker = Timer.periodic(
      const Duration(seconds: 1),
      (_) {
        if (_disposed) return;
        entry.remainingSeconds =
            (entry.remainingSeconds - 1).clamp(0, entry.ttl.inSeconds).toInt();
        _syncStatus();
      },
    );
    _activeField = field;

    _syncStatus();
    return FallbackAutofillCopyResult(
      field: field,
      label: labelOf(field),
      willBeCleared: true,
      cleanupTtl: effectiveTtl,
    );
  }

  Future<void> _onTimerFired(_CleanupEntry entry) async {
    entry.ticker?.cancel();
    _entries.remove(entry.field);
    if (_activeField == entry.field) _activeField = null;

    final current = await _readClipboard();
    if (_disposed) return;
    // 仅当剪贴板仍是当初复制的敏感值时才清空；已被其它内容覆盖则保留。
    if (current == entry.secret) {
      await _writeClipboard('');
      if (_disposed) return;
    }
    _syncStatus();
  }

  FallbackAutofillCopyResult _emptyResult(FallbackField field) =>
      FallbackAutofillCopyResult(
        field: field,
        label: labelOf(field),
        willBeCleared: false,
      );

  void _markCopied(FallbackField field) {
    _copiedFields.remove(field);
    _copiedFields.add(field);
  }

  void _syncStatus() {
    if (_disposed) return;
    final active = _activeField == null ? null : _entries[_activeField];
    status.value = FallbackAutofillStatus(
      copiedFields: List.unmodifiable(_copiedFields),
      guardedField: active?.field,
      remainingSeconds: active?.remainingSeconds,
      totalSeconds: active?.ttl.inSeconds,
    );
  }

  static Future<void> _defaultWriteClipboard(String text) =>
      Clipboard.setData(ClipboardData(text: text));

  static Future<String?> _defaultReadClipboard() async =>
      (await Clipboard.getData('text/plain'))?.text;

  static Future<bool> _defaultLaunch(Uri uri, LaunchMode mode) async {
    // 真正启动前先做可用性预检；预检不可用则不发起 launch。
    if (!await canLaunchUrl(uri)) return false;
    return launchUrl(uri, mode: mode);
  }
}
