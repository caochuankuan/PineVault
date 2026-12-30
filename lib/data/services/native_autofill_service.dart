import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

class NativeAutofillService {
  static const _channel = MethodChannel(
    'app.pinevault.client/autofill_settings',
  );

  static bool get isSupported =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  static Future<bool> hasPendingSaveRefresh() async {
    if (!isSupported) return false;
    return await _channel.invokeMethod<bool>('hasPendingSaveRefresh') ?? false;
  }

  static Future<void> clearPendingSaveRefresh() async {
    if (!isSupported) return;
    await _channel.invokeMethod<void>('clearPendingSaveRefresh');
  }

  static Future<bool> isEnabled() async {
    if (!isSupported) return false;
    return await _channel.invokeMethod<bool>('isEnabled') ?? false;
  }

  static Future<bool> isBackgroundAllowed() async {
    if (!isSupported) return false;
    return await _channel.invokeMethod<bool>('isBackgroundAllowed') ?? false;
  }

  static Future<void> requestBackgroundAccess() async {
    if (!isSupported) return;
    await _channel.invokeMethod<void>('requestBackgroundAccess');
  }

  static Future<void> enable() async {
    if (!isSupported) return;
    await _channel.invokeMethod<void>('enable');
  }

  static Future<void> disable() async {
    if (!isSupported) return;
    await _channel.invokeMethod<void>('disable');
  }
}

class NativeAutofillRequest {
  const NativeAutofillRequest({
    required this.mode,
    required this.packageNames,
    required this.webDomains,
    required this.saveTitle,
    required this.saveUsername,
    required this.savePassword,
    required this.saveUrl,
  });

  final String mode;
  final List<String> packageNames;
  final List<String> webDomains;
  final String saveTitle;
  final String saveUsername;
  final String savePassword;
  final String saveUrl;

  bool get isSaveRequest => mode == 'save';
}

class NativeAutofillAuth {
  static const _channel = MethodChannel('app.pinevault.client/autofill_auth');

  static Future<NativeAutofillRequest> request() async {
    final result = await _channel.invokeMapMethod<String, dynamic>('request');
    return NativeAutofillRequest(
      mode: result?['mode'] as String? ?? '',
      packageNames: List<String>.from(
        result?['packageNames'] as List? ?? const [],
      ),
      webDomains: List<String>.from(result?['webDomains'] as List? ?? const []),
      saveTitle: result?['saveTitle'] as String? ?? '',
      saveUsername: result?['saveUsername'] as String? ?? '',
      savePassword: result?['savePassword'] as String? ?? '',
      saveUrl: result?['saveUrl'] as String? ?? '',
    );
  }

  static Future<void> complete({
    required String label,
    required String username,
    required String password,
  }) async {
    await _channel.invokeMethod<void>('complete', {
      'label': label,
      'username': username,
      'password': password,
    });
  }

  static Future<void> completeSave() =>
      _channel.invokeMethod<void>('completeSave');

  static Future<void> cancel() => _channel.invokeMethod<void>('cancel');
}

/// 同步给原生自动填充桥接的最小索引条目。
///
/// 安全约束：这里只携带匹配与展示所需的非敏感元数据，
/// **不包含**密码、TOTP 密钥、私钥或任何可解密凭据的内容。
class MinimalIndexEntryPayload {
  const MinimalIndexEntryPayload({
    required this.id,
    required this.title,
    required this.username,
    this.domains = const [],
    this.packageNames = const [],
    this.hasTotp = false,
    this.hasPasskey = false,
  });

  /// 条目标识（本地 vault 内的条目 ID）。
  final String id;

  /// 条目标题。
  final String title;

  /// 用户名 / 登录名。
  final String username;

  /// 可匹配的 Web 域名列表。
  final List<String> domains;

  /// 可匹配的 Android 包名列表。
  final List<String> packageNames;

  /// 是否存在可用的 TOTP。
  final bool hasTotp;

  /// 是否存在关联的 passkey（WebAuthn 凭据）。
  final bool hasPasskey;

  /// 序列化为传入原生侧的参数 Map。只暴露允许的非敏感字段。
  Map<String, dynamic> toMap() => {
    'id': id,
    'title': title,
    'username': username,
    'domains': List<String>.unmodifiable(domains),
    'packageNames': List<String>.unmodifiable(packageNames),
    'hasTotp': hasTotp,
    'hasPasskey': hasPasskey,
  };

  factory MinimalIndexEntryPayload.fromMap(Map<String, dynamic> map) {
    return MinimalIndexEntryPayload(
      id: map['id'] as String? ?? '',
      title: map['title'] as String? ?? '',
      username: map['username'] as String? ?? '',
      domains: List<String>.from(map['domains'] as List? ?? const []),
      packageNames: List<String>.from(map['packageNames'] as List? ?? const []),
      hasTotp: map['hasTotp'] as bool? ?? false,
      hasPasskey: map['hasPasskey'] as bool? ?? false,
    );
  }
}

/// 原生自动填充能力的聚合状态。
class NativeAutofillStatus {
  const NativeAutofillStatus({
    required this.credentialProviderEnabled,
    required this.autofillEnabled,
    required this.appGroupAvailable,
    required this.fallbackNeeded,
  });

  /// iOS 上系统凭据提供程序（Credential Provider）是否已启用。
  final bool credentialProviderEnabled;

  /// 平台自动填充服务（Android Autofill / 其他平台）是否已启用。
  final bool autofillEnabled;

  /// 共享 App Group（跨进程/扩展共享容器）是否可用。
  final bool appGroupAvailable;

  /// 是否需要回退到应用内手动填充（原生桥接不可用或权限缺失时为 true）。
  final bool fallbackNeeded;

  /// 全部能力均不可用，必须走应用内回退。
  bool get unavailable =>
      !credentialProviderEnabled && !autofillEnabled && !appGroupAvailable;

  factory NativeAutofillStatus.fromMap(Map<String, dynamic>? map) {
    final m = map ?? const {};
    return NativeAutofillStatus(
      credentialProviderEnabled:
          m['credentialProviderEnabled'] as bool? ?? false,
      autofillEnabled: m['autofillEnabled'] as bool? ?? false,
      appGroupAvailable: m['appGroupAvailable'] as bool? ?? false,
      fallbackNeeded: m['fallbackNeeded'] as bool? ?? false,
    );
  }

  Map<String, dynamic> toMap() => {
    'credentialProviderEnabled': credentialProviderEnabled,
    'autofillEnabled': autofillEnabled,
    'appGroupAvailable': appGroupAvailable,
    'fallbackNeeded': fallbackNeeded,
  };
}

/// 跨平台原生桥接封装，供 iOS / macOS / Android / 桌面侧调用。
///
/// 与 [NativeAutofillService]（仅 Android 自动填充设置）不同，本桥接不做
/// 平台裁剪：平台未注册对应 handler 时，方法调用会以
/// [MissingPluginException] / [PlatformException] 形式向上抛出，由调用方
/// 决定回退策略。
class NativeAutofillBridge {
  /// 原生桥接 MethodChannel 名称。
  static const String channelName = 'app.pinevault.client/autofill_bridge';

  static const MethodChannel _channel = MethodChannel(channelName);

  /// 将最小条目索引同步到原生侧（凭据提供程序 / 自动填充扩展）。
  ///
  /// 仅同步 [MinimalIndexEntryPayload] 中的非敏感元数据；密码、私钥等
  /// 机密内容绝不经过本通道下发。
  static Future<void> syncMinimalIndexToNative(
    List<MinimalIndexEntryPayload> entries,
  ) async {
    await _channel.invokeMethod<void>('syncMinimalIndexToNative', {
      'entries': entries.map((e) => e.toMap()).toList(),
    });
  }

  /// 将受设备保护（Keychain / Keystore / 桌面安全存储）的 vault 密钥
  /// 持久化到原生侧，供解锁后的自动填充扩展读取。
  static Future<void> storeDeviceProtectedVaultKey(String key) async {
    await _channel.invokeMethod<void>('storeDeviceProtectedVaultKey', {
      'key': key,
    });
  }

  /// 清除原生侧保存的受设备保护 vault 密钥。
  static Future<void> clearNativeVaultKey() async {
    await _channel.invokeMethod<void>('clearNativeVaultKey');
  }

  /// 查询原生自动填充能力与共享容器状态。
  static Future<NativeAutofillStatus> getNativeAutofillStatus() async {
    final result = await _channel.invokeMapMethod<String, dynamic>(
      'getNativeAutofillStatus',
    );
    return NativeAutofillStatus.fromMap(result);
  }

  /// 打开系统自动填充/凭据提供程序设置页。
  static Future<void> openAutoFillSystemSettings() async {
    await _channel.invokeMethod<void>('openAutoFillSystemSettings');
  }

  /// 请求 macOS 辅助功能权限并打开辅助功能设置列表。
  static Future<void> requestAccessibilityPermission() async {
    await _channel.invokeMethod<void>('requestAccessibilityPermission');
  }

  /// 查询当前 macOS Auto-Type 全局热键是否已注册启用。
  static Future<bool> queryAutoTypeEnabled() async {
    final result = await _channel.invokeMethod<Map<Object?, Object?>>(
      'getAutoTypeHotkeyEnabled',
    );
    return result?['enabled'] == true;
  }

  /// 获取 macOS 主热键与 TOTP 热键的显示文本及开关状态。
  static Future<Map<String, dynamic>> getAutoTypeHotKeySettings() async {
    final result = await _channel.invokeMethod<Map<Object?, Object?>>(
      'getAutoTypeHotKeySettings',
    );
    return result == null
        ? <String, dynamic>{}
        : Map<String, dynamic>.from(result);
  }

  /// 弹出原生窗口让用户录入新的快捷键，返回 {'ok': bool, 'display': String}。
  static Future<Map<String, dynamic>> pickAutoTypeHotKey(String target) async {
    final result = await _channel.invokeMethod<Map<Object?, Object?>>(
      'pickAutoTypeHotKey',
      {'target': target},
    );
    return result == null
        ? <String, dynamic>{'ok': false}
        : Map<String, dynamic>.from(result);
  }

  /// Windows 注册自定义参数的全局热键（主热键 totp=false / TOTP 热键 totp=true）。
  static Future<Map<String, dynamic>> registerWindowsHotkey({
    required int modifiers,
    required int virtualKey,
    bool totp = false,
  }) async {
    final result = await _channel.invokeMapMethod<String, dynamic>(
      totp ? 'registerTotpHotkey' : 'registerHotkey',
      {
        'modifiers': modifiers,
        'virtualKey': virtualKey,
        'hotkeyId': totp ? 2 : 1,
      },
    );
    return result ?? <String, dynamic>{'ok': false};
  }

  /// 激活并前置主窗口（浏览器扩展请求解锁、未开设备验证时引导用户输入主密码）。
  static Future<void> activateMainWindow() async {
    await _channel.invokeMethod<void>('activateMainWindow');
  }

  /// Windows 注销全局热键。
  static Future<Map<String, dynamic>> unregisterWindowsHotkey({
    bool totp = false,
  }) async {
    final result = await _channel.invokeMapMethod<String, dynamic>(
      totp ? 'unregisterTotpHotkey' : 'unregisterHotkey',
      {'hotkeyId': totp ? 2 : 1},
    );
    return result ?? <String, dynamic>{'ok': true};
  }

  /// 开关 macOS TOTP 验证码快捷键并持久化。
  static Future<bool> setTotpHotkeyEnabled(bool enabled) async {
    final result = await _channel.invokeMethod<Map<Object?, Object?>>(
      enabled ? 'registerTotpHotkey' : 'unregisterTotpHotkey',
    );
    return result?['ok'] == true;
  }

  /// 触发 macOS 全局自动填充（按当前前台应用与条目 ID 自动键入）。
  static Future<void> triggerMacAutoType(String entryId) async {
    await _channel.invokeMethod<void>('triggerMacAutoType', {
      'entryId': entryId,
    });
  }

  /// 将 passkey（WebAuthn）凭据同步到平台侧的凭据存储。
  ///
  /// [credentials] 为平台相关的凭据描述 Map 列表；具体字段由原生实现约定。
  static Future<void> syncPasskeyCredentialsToPlatform(
    List<Map<String, dynamic>> credentials,
  ) async {
    await _channel.invokeMethod<void>('syncPasskeyCredentialsToPlatform', {
      'credentials': credentials,
    });
  }
}
