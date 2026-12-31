import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../../domain/models/vault_item.dart';
import '../../domain/services/ipc_protocol.dart';
import 'fallback_autofill_service.dart';
import 'local_ipc_service.dart';
import 'native_autofill_service.dart';
import 'totp_service.dart';
import 'win_auto_type_hotkey_store.dart';

/// Auto-Type 默认输入模板：账号 → Tab → 密码 → 回车。
///
/// 与设置页 `autoTypeTemplate` 保持一致；服务层不反向依赖 UI 组件。
const String kAutoTypeTemplate = '{USERNAME}{TAB}{PASSWORD}{ENTER}';

/// 桌面 Native Host 默认使用的固定通道名（与 Rust `default_endpoint()` 对齐）。
const String kIpcSocketFileName = 'pinevault_bridge.sock';
const String kIpcTokenFileName = 'bridge_token';

/// 桌面平台本地 IPC 路径解析结果。
class DesktopIpcPaths {
  const DesktopIpcPaths({required this.socketPath, required this.tokenPath});

  /// UDS 套接字路径（Windows 下仅作参考，实际管道由 C++ Runner 持有）。
  final String socketPath;

  /// 本机共享 token 文件路径（0600）。
  final String tokenPath;

  @override
  bool operator ==(Object other) =>
      other is DesktopIpcPaths &&
      other.socketPath == socketPath &&
      other.tokenPath == tokenPath;

  @override
  int get hashCode => Object.hash(socketPath, tokenPath);
}

/// 解析桌面平台本地 IPC 路径，与 Native Host（Rust `protocol.rs`）逐字节对齐：
///
/// * Unix 套接字：`$XDG_RUNTIME_DIR/pinevault_bridge.sock`，环境变量缺失时
///   回退 `/tmp/pinevault_bridge.sock`（与 Rust `default_endpoint()` 一致）。
/// * macOS token：`$HOME/Library/Application Support/PineVault/bridge_token`。
/// * Linux token：`$XDG_CONFIG_HOME/PineVault/bridge_token`，缺失时回退
///   `$HOME/.config/PineVault/bridge_token`，再缺失回退 `/etc/xdg/PineVault/bridge_token`。
/// * Windows token：`%APPDATA%/PineVault/bridge_token`（管道 `\\.\pipe\pinevault_bridge`
///   由 C++ Runner 持有，Dart 侧不绑定 UDS）。
///
/// 所有输入均显式传入，便于单元测试覆盖各平台分支；不读取 `Platform.environment`。
DesktopIpcPaths resolveDesktopIpcPaths({
  required String platform,
  String? homeDir,
  String? runtimeDir,
  String? xdgConfigHome,
  String? appDataDir,
}) {
  final socketPath = (runtimeDir != null && runtimeDir.isNotEmpty)
      ? '$runtimeDir/$kIpcSocketFileName'
      : '/tmp/$kIpcSocketFileName';

  String tokenPath;
  switch (platform) {
    case 'macos':
      final home = (homeDir ?? '').trim();
      tokenPath = home.isEmpty
          ? 'Library/Application Support/PineVault/$kIpcTokenFileName'
          : '$home/Library/Application Support/PineVault/$kIpcTokenFileName';
    case 'linux':
      final configHome = (xdgConfigHome ?? '').trim();
      if (configHome.isNotEmpty) {
        tokenPath = '$configHome/PineVault/$kIpcTokenFileName';
      } else {
        final home = (homeDir ?? '').trim();
        tokenPath = home.isEmpty
            ? '/etc/xdg/PineVault/$kIpcTokenFileName'
            : '$home/.config/PineVault/$kIpcTokenFileName';
      }
    case 'windows':
      final appData = (appDataDir ?? '').trim();
      tokenPath = appData.isEmpty
          ? r'PineVault\bridge_token'
          : '$appData\\PineVault\\$kIpcTokenFileName';
    default:
      tokenPath = '/tmp/$kIpcTokenFileName';
  }

  return DesktopIpcPaths(socketPath: socketPath, tokenPath: tokenPath);
}

/// 从条目 URL 列表中提取可匹配的主机名（去 `www.`、去尾点、小写）。
List<String> extractDomains(List<String> urls) {
  final hosts = <String>{};
  for (final raw in urls) {
    final value = raw.trim().toLowerCase();
    if (value.isEmpty) continue;
    final uri = Uri.tryParse(value.contains('://') ? value : '//$value');
    var host = uri?.host ?? '';
    host = host
        .replaceFirst(RegExp(r'^www\.'), '')
        .replaceAll(RegExp(r'\.$'), '');
    if (host.isNotEmpty) hosts.add(host);
  }
  return hosts.toList(growable: false);
}

/// 把内存中的条目列表映射为原生自动填充桥接的最小索引条目。
///
/// 安全约束：只保留匹配 / 展示所需的非敏感元数据；密码、TOTP 密钥、
/// Passkey 私钥绝不进入最小索引。
List<MinimalIndexEntryPayload> buildMinimalIndex(List<VaultItem> items) {
  final payloads = <MinimalIndexEntryPayload>[];
  for (final item in items) {
    if (item.type != VaultItemType.login) continue;
    payloads.add(
      MinimalIndexEntryPayload(
        id: item.id,
        title: item.title,
        username: item.username,
        domains: extractDomains(item.urls),
        // 条目模型当前不持有 Android 包名列表，预留空列表。
        packageNames: const [],
        hasTotp: item.totp != null,
        hasPasskey: item.passkeys.isNotEmpty,
      ),
    );
  }
  return payloads;
}

/// 把条目内的 Passkey 序列化为下发给平台的 Map 列表。
///
/// Android 侧 `PasskeyStore.importFromUnlockedVaultItem` 需要私钥材料
/// （`privateKeyCoseOrPkcs8`），因此这里透传完整 `toJson()`；
/// iOS / macOS 原生桥接会在白名单拷贝时主动剔除私钥字段。
List<Map<String, dynamic>> buildPasskeyCredentials(List<VaultItem> items) {
  final credentials = <Map<String, dynamic>>[];
  for (final item in items) {
    for (final passkey in item.passkeys) {
      credentials.add(passkey.toJson());
    }
  }
  return credentials;
}

/// Auto-Type 选中结果（已解锁、匹配到条目后由 coordinator 组装）。
class AutoTypeSelection {
  const AutoTypeSelection({
    required this.entryId,
    required this.title,
    required this.username,
    required this.password,
    this.totp,
  });

  final String entryId;
  final String title;
  final String username;
  final String password;
  final String? totp;

  Map<String, dynamic> toResponseMap({
    String? titlePattern,
    String? processName,
  }) {
    return <String, dynamic>{
      'entryId': entryId,
      'template': kAutoTypeTemplate,
      'username': username,
      'password': password,
      if (totp != null && totp!.isNotEmpty) 'totp': totp,
      if (titlePattern != null && titlePattern.isNotEmpty)
        'titlePattern': titlePattern,
      if (processName != null && processName.isNotEmpty)
        'processName': processName,
    };
  }
}

/// 在候选条目里选出最适合 Auto-Type 的条目：
/// 1. 标题命中前台窗口标题模式（大小写不敏感包含）优先；
/// 2. 否则收藏条目优先；
/// 3. 都不命中时取最近更新的条目。
///
/// 仅参与排序与匹配，不返回任何明文之外的敏感派生数据。
AutoTypeSelection? selectAutoTypeEntry(
  List<VaultItem> items, {
  String? titlePattern,
  TotpService? totpService,
}) {
  final loginItems = [
    for (final item in items)
      if (item.type == VaultItemType.login && item.password.isNotEmpty) item,
  ];
  if (loginItems.isEmpty) return null;

  final pattern = (titlePattern ?? '').trim().toLowerCase();
  VaultItem? chosen;
  if (pattern.isNotEmpty) {
    for (final item in loginItems) {
      if (item.title.toLowerCase().contains(pattern)) {
        chosen = item;
        break;
      }
    }
  }
  if (chosen == null) {
    for (final item in loginItems) {
      if (item.favorite) {
        chosen = item;
        break;
      }
    }
  }
  if (chosen == null) {
    loginItems.sort((a, b) => b.updatedAt.compareTo(a.updatedAt));
    chosen = loginItems.first;
  }

  final totp = chosen.totp == null
      ? null
      : (totpService ?? const TotpService()).generate(chosen.totp!);

  return AutoTypeSelection(
    entryId: chosen.id,
    title: chosen.title,
    username: chosen.username,
    password: chosen.password,
    totp: totp,
  );
}

/// 主 App 侧解锁 / 锁定状态提供者，由上层（ViewModel / Repository）注入。
typedef VaultItemsProvider = FutureOr<List<VaultItem>> Function();
typedef VaultUnlockedChecker = bool Function();

/// 主 App 与原生自动填充 / Passkey / 桌面 IPC / Auto-Type 之间的运行时编排器。
///
/// 职责：
/// * 装配 `LocalIpcService` 与注入的 `VaultBridge` 适配；
/// * 监听保险库解锁 / 锁定状态，异步把最小索引、Passkey、设备保护密钥同步到原生；
/// * 在 `app.pinevault.client/autofill_bridge` 通道上注册唯一的反向调用 handler，
///   处理 Windows C++ 管道帧转发（`handleIpcFrame`）与热键触发（`onHotkeyTriggered`）；
/// * 桌面非 Windows 平台在 Dart 侧绑定与 Native Host 对齐的 UDS 套接字。
///
/// 安全约束：未解锁状态下，桥接链路不返回任何明文凭据；所有原生通道调用失败
/// （`MissingPluginException` / `PlatformException`）均被吞掉并记录，不影响 App 启动。
class AutofillRuntimeCoordinator {
  AutofillRuntimeCoordinator({
    required this.lookupItems,
    required this.isUnlocked,
    this.onRequestDeviceUnlock,
    this.onExternalUnlockRequest,
    this.onPasswordUnlockRequest,
    this.onMainWindowBecameVisible,
    this.onSaveCredential,
    this.vaultKeyProvider,
    this.vaultFileBase64Provider,
    this.tokenStore,
    this.totpService = const TotpService(),
    TargetPlatform? platform,
    FallbackAutofillService? fallbackService,
  }) : _platform = platform,
       _fallbackService = fallbackService ?? FallbackAutofillService();

  /// 当前内存条目读取回调（已解锁时返回解密后的条目列表）。
  final VaultItemsProvider lookupItems;

  /// 当前保险库是否处于解锁状态（由 ViewModel 状态映射）。
  final VaultUnlockedChecker isUnlocked;

  /// 供 macOS Auto-Type 选择浮窗「解锁」按钮触发的设备解锁（Touch ID / 密码）。
  final Future<void> Function()? onRequestDeviceUnlock;

  /// 外部解锁请求（浏览器插件 / 浮窗）：优先设备解锁，不自动弹出主窗口。
  final Future<Map<String, Object?>> Function()? onExternalUnlockRequest;

  /// Windows 浮窗内直接输入主密码解锁：成功返回 true，失败返回 false。
  final Future<bool> Function(String password)? onPasswordUnlockRequest;

  /// Windows 用户通过托盘 / 任务栏真正打开主窗口时触发（用于锁定时弹一次设备验证）。
  final void Function()? onMainWindowBecameVisible;

  /// 浏览器扩展存密回调；为空时 IPC 存密返回失败。
  final FutureOr<bool> Function(IpcCredentialRecord record)? onSaveCredential;

  /// 受设备保护的 VaultKey 提供者（标准 base64 字符串）；无现成 getter 时为 null。
  final FutureOr<String?> Function()? vaultKeyProvider;

  /// 加密 `.pvlt` 文件原始字节的标准 base64 提供者；解锁后随最小索引一起
  /// 下发给原生桥，供扩展容器复制密文（macOS/iOS `vaultBytesBase64`）。
  final FutureOr<String?> Function()? vaultFileBase64Provider;

  /// 可注入的 IPC token 存储（测试用）；生产默认落盘到对齐路径。
  final IpcTokenStore? tokenStore;

  final TotpService totpService;

  final TargetPlatform? _platform;
  late final TargetPlatform platform = _platform ?? defaultTargetPlatform;

  final FallbackAutofillService _fallbackService;

  /// 降级复制填充服务，供设置页注入 `FallbackAutofillSheet`。
  FallbackAutofillService get fallbackService => _fallbackService;

  MethodChannel? _channel;
  LocalIpcService? _ipcService;
  IpcTokenStore? _resolvedTokenStore;
  ServerSocket? _udsSocket;
  final Set<Socket> _udsSockets = {};
  final Map<Socket, List<int>> _udsBuffers = {};
  ChangeNotifier? _stateNotifier;
  bool _lastUnlocked = false;
  bool _started = false;
  bool _disposed = false;
  bool _autoTypeEnabled = false;

  /// 最近一次原生桥接调用是否出现过通道缺失 / 平台异常（观测用，不回传明文）。
  bool bridgeUnavailable = false;

  /// 平台键名，与 `resolveDesktopIpcPaths` 的 `platform` 入参对齐。
  String get _platformKey => switch (platform) {
    TargetPlatform.macOS => 'macos',
    TargetPlatform.linux => 'linux',
    TargetPlatform.windows => 'windows',
    TargetPlatform.android => 'android',
    TargetPlatform.iOS => 'ios',
    _ => 'other',
  };

  /// 是否需要在 Dart 侧绑定 UDS 套接字（Windows 管道由 C++ Runner 持有）。
  bool get _shouldBindUds =>
      platform == TargetPlatform.macOS || platform == TargetPlatform.linux;

  DesktopIpcPaths get resolvedPaths => resolveDesktopIpcPaths(
    platform: _platformKey,
    homeDir: Platform.environment['HOME'],
    runtimeDir: Platform.environment['XDG_RUNTIME_DIR'],
    xdgConfigHome: Platform.environment['XDG_CONFIG_HOME'],
    appDataDir: Platform.environment['APPDATA'],
  );

  /// 启动编排器：注册通道 handler、装配 IPC 服务、（桌面非 Windows）绑定 UDS。
  Future<void> start() async {
    if (_started || _disposed) return;
    _started = true;

    _channel = const MethodChannel(NativeAutofillBridge.channelName);
    // 全工程目前没有其它位置给该通道注册反向 handler，这里注册唯一一份。
    _channel!.setMethodCallHandler(_handleMethodCall);

    _resolvedTokenStore = tokenStore ?? _defaultTokenStore();
    _ipcService = LocalIpcService(
      bridge: _VaultBridgeAdapter(this),
      tokenStore: _resolvedTokenStore!,
      onUnlockRequest: onExternalUnlockRequest,
    );

    if (_shouldBindUds) {
      unawaited(_bindUds());
    }
    if (platform == TargetPlatform.windows) {
      unawaited(restoreWindowsHotkeys());
    }
  }

  /// 应用启动时恢复用户已开启并持久化的 Windows 全局热键。
  Future<void> restoreWindowsHotkeys() async {
    if (platform != TargetPlatform.windows || _disposed) return;
    final settings = WinAutoTypeHotkeyStore.forTokenPath(
      resolvedPaths.tokenPath,
    ).read();
    try {
      if (settings.mainEnabled) {
        final r = await _invokeMap('registerHotkey', {
          'modifiers': settings.mainModifiers,
          'virtualKey': settings.mainVirtualKey,
          'hotkeyId': 1,
        });
        _autoTypeEnabled = r?['ok'] == true;
      }
      if (settings.totpEnabled) {
        await _invokeMap('registerTotpHotkey', {
          'modifiers': settings.totpModifiers,
          'virtualKey': settings.totpVirtualKey,
          'hotkeyId': 2,
        });
      }
    } on PlatformException {
      bridgeUnavailable = true;
    }
  }

  IpcTokenStore _defaultTokenStore() {
    final paths = resolvedPaths;
    return FileIpcTokenStore(File(paths.tokenPath));
  }

  /// 挂载保险库状态通知源：监听解锁 / 锁定状态翻转，异步触发同步或清理。
  ///
  /// 与 ViewModel 解耦：只依赖 [ChangeNotifier]，具体状态由 [isUnlocked] 回调读取。
  void attachToViewModel(ChangeNotifier notifier) {
    _stateNotifier = notifier;
    _lastUnlocked = isUnlocked();
    notifier.addListener(_handleStateChange);
  }

  void _handleStateChange() {
    if (_disposed) return;
    final unlocked = isUnlocked();
    if (unlocked && !_lastUnlocked) {
      unawaited(onVaultUnlocked());
    } else if (!unlocked && _lastUnlocked) {
      unawaited(onVaultLocked());
    }
    _lastUnlocked = unlocked;
  }

  // ---------------------------------------------------------------------------
  // 解锁 / 锁定同步链路
  // ---------------------------------------------------------------------------

  /// 保险库解锁成功后调用（不阻塞解锁 UI）：同步最小索引、Passkey、可选 VaultKey。
  Future<void> onVaultUnlocked() async {
    if (_disposed || platform == TargetPlatform.android) return;
    await Future.wait([_syncMinimalIndex(), _syncPasskeys()]);
    final key = await vaultKeyProvider?.call();
    if (key != null && key.isNotEmpty) {
      await _safeBridge(
        () => NativeAutofillBridge.storeDeviceProtectedVaultKey(key),
      );
    }
  }

  /// 保险库锁定后调用：只清会话侧状态。
  ///
  /// 保守默认：不主动清除 Keychain / Keystore 里的设备保护 VaultKey；
  /// 需要显式清除时调用 [clearStoredVaultKey]。
  Future<void> onVaultLocked() async {
    if (_disposed) return;
    // 当前 IPC 适配器每次读取 [isUnlocked]，锁定后明文链路自然关闭；
    // 这里保留扩展点，便于后续挂接会话侧清理。
  }

  /// 显式清除原生侧保存的设备保护 VaultKey（保守默认不调用）。
  Future<void> clearStoredVaultKey() async {
    await _safeBridge(() => NativeAutofillBridge.clearNativeVaultKey());
  }

  /// 手动触发一次最小索引 + Passkey 同步（设置页「同步保险库索引」按钮）。
  Future<bool> resyncAndSyncIndex() async {
    final indexOk = await _syncMinimalIndex();
    final passkeyOk = await _syncPasskeys();
    return indexOk && passkeyOk;
  }

  Future<bool> _syncMinimalIndex() async {
    final items = await lookupItems();
    final payloads = buildMinimalIndex(items);
    final vaultB64 = await vaultFileBase64Provider?.call();
    return _safeBridge(() async {
      await _channel?.invokeMethod('syncMinimalIndexToNative', {
        'entries': payloads.map((entry) => entry.toMap()).toList(),
        if (vaultB64 != null && vaultB64.isNotEmpty)
          'vaultBytesBase64': vaultB64,
      });
    });
  }

  Future<bool> _syncPasskeys() async {
    final items = await lookupItems();
    final credentials = buildPasskeyCredentials(items);
    return _safeBridge(
      () => NativeAutofillBridge.syncPasskeyCredentialsToPlatform(credentials),
    );
  }

  /// 打开系统自动填充 / 凭据提供程序设置页。
  Future<void> openSystemSettings() =>
      _safeBridge(() => NativeAutofillBridge.openAutoFillSystemSettings());

  /// 触发 macOS 全局自动类型（按条目 ID）。
  Future<void> triggerMacAutoType(String entryId) =>
      _safeBridge(() => NativeAutofillBridge.triggerMacAutoType(entryId));

  /// 浏览器扩展桥接是否已在本地就绪（IPC 服务已装配，且通道 / 套接字已启动）。
  Future<bool> checkBrowserBridgeStatus() async {
    if (_disposed || !_started || _ipcService == null) return false;
    return true;
  }

  /// 最近一次浏览器扩展（经 Native Host）通过 HMAC 鉴权的本地时间；未连入过为 null。
  DateTime? get lastBrowserBridgeActivityAt => _ipcService?.lastAuthenticatedAt;

  // ---------------------------------------------------------------------------
  // 桌面 Auto-Type 热键 / 匹配规则（Dart → Native，经同一通道）
  // ---------------------------------------------------------------------------

  bool get autoTypeEnabled => _autoTypeEnabled;

  /// 切换桌面 Auto-Type 全局热键；返回是否成功。
  Future<bool> toggleAutoType(bool enabled) async {
    final isWin = platform == TargetPlatform.windows;
    final store = isWin
        ? WinAutoTypeHotkeyStore.forTokenPath(resolvedPaths.tokenPath)
        : null;
    final settings = store?.read();
    final prev = _autoTypeEnabled;
    _autoTypeEnabled = enabled;
    if (enabled) {
      // Windows 原生会按传入值直接调 RegisterHotKey，必须传真实键值（不能传 0）；
      // macOS 原生忽略参数沿用本地已保存热键配置。
      final result = await _invokeMap('registerHotkey', {
        'modifiers': isWin ? (settings?.mainModifiers ?? 0x0003) : 0,
        'virtualKey': isWin ? (settings?.mainVirtualKey ?? 0x41) : 0,
        'hotkeyId': 1,
      });
      if (result?['ok'] != true) {
        _autoTypeEnabled = prev;
        if (store != null && settings != null) {
          await store.write(settings.copyWith(mainEnabled: false));
        }
        final msg = result?['message']?.toString() ?? '';
        throw StateError(
          msg.isEmpty ? 'registerHotkey failed' : 'registerHotkey failed: $msg',
        );
      }
      if (store != null && settings != null) {
        await store.write(settings.copyWith(mainEnabled: true));
      }
      return true;
    }
    final result = await _invokeMap('unregisterHotkey', {'hotkeyId': 1});
    if (result?['ok'] != true) {
      _autoTypeEnabled = prev;
      throw StateError('unregisterHotkey failed');
    }
    if (store != null && settings != null) {
      await store.write(settings.copyWith(mainEnabled: false));
    }
    _autoTypeEnabled = false;
    return false;
  }

  /// 注入窗口匹配规则（标题模式 / 进程名）。
  Future<void> setAutoTypeMatcher(List<Map<String, String>> rules) async {
    await _invokeMap('setMatcher', {'rules': rules});
  }

  /// 由原生请求执行一次 Auto-Type 键入（参数已由原生选定）。
  Future<void> runAutoType({
    required String template,
    required String username,
    required String password,
    String? totp,
    String? entryId,
  }) async {
    await _invokeMap('runAutoType', {
      'template': template,
      'username': username,
      'password': password,
      'totp': ?totp,
      'entryId': ?entryId,
    });
  }

  // ---------------------------------------------------------------------------
  // 反向 MethodChannel handler
  // ---------------------------------------------------------------------------

  /// 原生反向调 Dart 的方法：
  /// * `handleIpcFrame`（#54 C++ 管道）：args 含 `connId`(int)、`requestTag`(int)、
  ///   `frame`(Uint8List)；把完整含 4B LE 头的帧交给 [handleFrameBytes]，原样返回响应帧。
  /// * `onHotkeyTriggered`：args 为空 Map；已解锁时返回选中条目填充结构，否则返回 null。
  /// * `requestAutoTypeCredentials`（#66 macOS AutoType 回放）：args 可选 `entryId`、
  ///   `title`；返回 `{username, password, totp?, title, template}`，未解锁 / 无匹配返回 null。
  ///
  /// 另兼容早期 / 其它实现可能使用的帧方法别名：`handleFrameBytes`、`pipeIpcFrame`、
  /// `localIpcFrame`。
  static const List<String> _frameMethodAliases = [
    'handleIpcFrame',
    'handleFrameBytes',
    'pipeIpcFrame',
    'localIpcFrame',
  ];

  Future<dynamic> _handleMethodCall(MethodCall call) async {
    if (_frameMethodAliases.contains(call.method)) {
      final raw = _extractFrameBytes(call.arguments);
      if (raw == null) return null;
      final response = await handleFrameBytes(Uint8List.fromList(raw));
      return response.isEmpty ? null : response;
    }

    if (call.method == 'onHotkeyTriggered') {
      return _handleHotkeyTriggered(call.arguments);
    }

    if (call.method == 'requestAutoTypeCredentials') {
      return _handleAutoTypeCredentials(call.arguments);
    }

    if (call.method == 'listAutoTypeEntries') {
      final onlyTotp =
          call.arguments is Map && (call.arguments as Map)['onlyTotp'] == true;
      return _handleListAutoTypeEntries(onlyTotp: onlyTotp);
    }
    if (call.method == 'unlockVaultWithPassword') {
      final cb = onPasswordUnlockRequest;
      final pwd = call.arguments is Map
          ? ((call.arguments as Map)['password']?.toString() ?? '')
          : '';
      if (cb == null || pwd.isEmpty) {
        return {'unlocked': isUnlocked()};
      }
      final ok = await cb(pwd);
      return {'unlocked': ok || isUnlocked()};
    }

    if (call.method == 'unlockVaultForAutoType') {
      if (!isUnlocked()) {
        final cb = onExternalUnlockRequest;
        if (cb != null) {
          final r = await cb();
          return {'unlocked': r['unlocked'] == true || isUnlocked()};
        }
        await onRequestDeviceUnlock?.call();
      }
      return {'unlocked': isUnlocked()};
    }

    if (call.method == 'mainWindowBecameVisible') {
      onMainWindowBecameVisible?.call();
      return null;
    }

    // 非本协调器负责的方法：回空结果，原生侧按未实现处理。
    return null;
  }

  Map<String, dynamic>? _handleHotkeyTriggered(Object? arguments) {
    if (!isUnlocked()) return null;
    String? titlePattern;
    String? processName;
    if (arguments is Map) {
      titlePattern = arguments['titlePattern']?.toString();
      processName = arguments['processName']?.toString();
    }
    final selection = selectAutoTypeEntry(
      _synchronousItems(),
      titlePattern: titlePattern,
      totpService: totpService,
    );
    return selection?.toResponseMap(
      titlePattern: titlePattern,
      processName: processName,
    );
  }

  /// 响应 macOS AutoType 回放凭据请求：按 `entryId` 优先，否则按标题模式匹配。
  Map<String, dynamic> _handleListAutoTypeEntries({bool onlyTotp = false}) {
    if (!isUnlocked()) {
      return {'unlocked': false, 'items': <Map<String, String>>[]};
    }
    final items = [
      for (final item in _synchronousItems())
        if (item.type == VaultItemType.login &&
            (onlyTotp ? item.totp != null : item.password.isNotEmpty))
          {
            'id': item.id,
            'title': item.title,
            'username': item.username,
            'urls': item.urls,
          },
    ];
    return {'unlocked': true, 'items': items};
  }

  Map<String, dynamic>? _handleAutoTypeCredentials(Object? arguments) {
    if (!isUnlocked()) return null;
    String? entryId;
    String? titlePattern;
    if (arguments is Map) {
      entryId = arguments['entryId']?.toString();
      titlePattern = arguments['title']?.toString();
    }
    final items = _synchronousItems();
    VaultItem? chosen;
    if (entryId != null && entryId.isNotEmpty) {
      for (final item in items) {
        if (item.id == entryId) {
          chosen = item;
          break;
        }
      }
    }
    if (chosen == null) {
      final selection = selectAutoTypeEntry(
        items,
        titlePattern: titlePattern,
        totpService: totpService,
      );
      if (selection == null) return null;
      for (final item in items) {
        if (item.id == selection.entryId) {
          chosen = item;
          break;
        }
      }
    }
    if (chosen == null) return null;

    final totp = chosen.totp == null
        ? null
        : totpService.generate(chosen.totp!);
    return <String, dynamic>{
      'username': chosen.username,
      'password': chosen.password,
      if (totp != null && totp.isNotEmpty) 'totp': totp,
      'title': chosen.title,
      'template': kAutoTypeTemplate,
    };
  }

  List<VaultItem> _synchronousItems() {
    final result = lookupItems();
    if (result is List<VaultItem>) return result;
    return const [];
  }

  /// 把原生传来的帧字节从 Uint8List / int 列表 / Map 包装中解出。
  List<int>? _extractFrameBytes(Object? arguments) {
    if (arguments is Uint8List) return List<int>.from(arguments);
    if (arguments is List<int>) return List<int>.from(arguments);
    if (arguments is Map) {
      for (final key in const ['frame', 'bytes', 'data', 'frameBytes']) {
        final value = arguments[key];
        if (value is Uint8List) return List<int>.from(value);
        if (value is List<int>) return List<int>.from(value);
      }
    }
    return null;
  }

  /// 处理一整帧（完整含 4B LE 头），返回完整响应帧；供通道与 UDS 共用。
  Future<Uint8List> handleFrameBytes(Uint8List frame) async {
    final service = _ipcService;
    if (service == null) {
      return IpcFrameCodec.encode({
        'id': '',
        'type': 'health',
        'ok': false,
        'error': {
          'code': IpcErrorCode.internalError,
          'message': 'ipc service not ready',
        },
      });
    }
    return service.handleFrameBytes(frame);
  }

  // ---------------------------------------------------------------------------
  // Dart 侧 UDS 主机（macOS / Linux；Windows 由 C++ 管道转发帧）
  // ---------------------------------------------------------------------------

  Future<void> _bindUds() async {
    final paths = resolvedPaths;
    final socketFile = File(paths.socketPath);
    try {
      if (await socketFile.exists()) await socketFile.delete();
    } catch (_) {
      // 陈旧套接字文件删除失败不阻塞后续绑定尝试。
    }
    try {
      _udsSocket = await ServerSocket.bind(
        InternetAddress(paths.socketPath, type: InternetAddressType.unix),
        0,
      );
      await Process.run('chmod', ['0600', paths.socketPath]);
      _udsSocket!.listen(
        _onUdsConnection,
        onError: (_) {
          // 通道不可用 / 平台不支持时静默降级，不影响 App 启动。
        },
      );
    } catch (_) {
      bridgeUnavailable = true;
    }
  }

  void _onUdsConnection(Socket socket) {
    if (_disposed) {
      socket.close();
      return;
    }
    _udsSockets.add(socket);
    _udsBuffers.putIfAbsent(socket, () => <int>[]);
    socket.listen(
      (data) => _onUdsData(socket, data),
      onDone: () => _closeUdsSocket(socket),
      onError: (_) => _closeUdsSocket(socket),
    );
  }

  void _onUdsData(Socket socket, Uint8List data) {
    final buffer = _udsBuffers.putIfAbsent(socket, () => <int>[]);
    buffer.addAll(data);
    _drainUdsFrames(socket, buffer);
  }

  void _drainUdsFrames(Socket socket, List<int> buffer) {
    while (buffer.length >= ipcHeaderBytes) {
      final payloadLength = ByteData.sublistView(
        Uint8List.fromList(buffer),
      ).getUint32(0, Endian.little);
      final totalLength = ipcHeaderBytes + payloadLength;
      if (payloadLength > ipcMaxFrameBytes || buffer.length < totalLength) {
        break;
      }
      final frame = Uint8List.fromList(buffer.sublist(0, totalLength));
      buffer.removeRange(0, totalLength);
      unawaited(_respondUdsFrame(socket, frame));
    }
  }

  Future<void> _respondUdsFrame(Socket socket, Uint8List frame) async {
    if (_disposed) return;
    try {
      final response = await handleFrameBytes(frame);
      socket.add(response);
    } catch (_) {
      // 单帧处理失败不关闭整连接；下一交换由 Native Host 重连。
    }
  }

  void _closeUdsSocket(Socket socket) {
    _udsSockets.remove(socket);
    _udsBuffers.remove(socket);
    socket.close();
  }

  // ---------------------------------------------------------------------------
  // 通用通道调用
  // ---------------------------------------------------------------------------

  Future<bool> _safeBridge(Future<void> Function() action) async {
    try {
      await action();
      bridgeUnavailable = false;
      return true;
    } on MissingPluginException {
      bridgeUnavailable = true;
      return false;
    } on PlatformException {
      bridgeUnavailable = true;
      return false;
    }
  }

  Future<Map<String, dynamic>?> _invokeMap(
    String method, [
    Map<String, dynamic>? args,
  ]) async {
    try {
      return await _channel?.invokeMapMethod<String, dynamic>(method, args);
    } on MissingPluginException {
      bridgeUnavailable = true;
      return null;
    } on PlatformException {
      bridgeUnavailable = true;
      return null;
    }
  }

  /// 释放资源：关闭 UDS 套接字与连接，解绑通道 handler。
  Future<void> dispose() async {
    _disposed = true;
    _stateNotifier?.removeListener(_handleStateChange);
    _stateNotifier = null;
    await _udsSocket?.close();
    for (final socket in _udsSockets) {
      socket.close();
    }
    _udsSockets.clear();
    _udsBuffers.clear();
    _channel?.setMethodCallHandler(null);
  }
}

/// 注入给 `LocalIpcService` 的 `VaultBridge` 适配：明文读取全部经 coordinator 状态校验。
class _VaultBridgeAdapter implements VaultBridge {
  _VaultBridgeAdapter(this._coordinator);

  final AutofillRuntimeCoordinator _coordinator;

  @override
  Future<bool> isUnlocked() async => _coordinator.isUnlocked();

  @override
  Future<List<IpcCredentialSummary>> search(
    String query, {
    int limit = 20,
  }) async {
    final items = await _coordinator.lookupItems();
    final normalized = query.trim().toLowerCase();
    final matched = items.where((item) {
      if (item.type != VaultItemType.login) return false;
      if (normalized.isEmpty) return true;
      return item.title.toLowerCase().contains(normalized) ||
          item.username.toLowerCase().contains(normalized) ||
          item.urls.any((url) => url.toLowerCase().contains(normalized));
    });
    return matched
        .map(
          (item) => IpcCredentialSummary(
            id: item.id,
            title: item.title,
            username: item.username,
            urls: List.unmodifiable(item.urls),
            tags: List.unmodifiable(item.tags),
            favorite: item.favorite,
          ),
        )
        .take(limit)
        .toList(growable: false);
  }

  @override
  Future<IpcCredentialRecord?> getCredential(String id) async {
    final items = await _coordinator.lookupItems();
    for (final item in items) {
      if (item.id != id) continue;
      return IpcCredentialRecord(
        id: item.id,
        title: item.title,
        username: item.username,
        password: item.password,
        urls: List.unmodifiable(item.urls),
        notes: item.notes,
        tags: List.unmodifiable(item.tags),
        totpSecret: item.totp?.secret,
      );
    }
    return null;
  }

  @override
  Future<bool> saveCredential(IpcCredentialRecord record) async {
    final onSave = _coordinator.onSaveCredential;
    if (onSave == null) return false;
    return onSave(record);
  }
}
