import 'dart:io';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../data/services/browser_extension_installer.dart';
import '../../../data/services/fallback_autofill_service.dart';
import '../../../data/services/native_autofill_service.dart';
import '../../../data/services/win_auto_type_hotkey_store.dart';
import '../../core/app_feedback.dart';
import '../autofill/fallback_autofill_sheet.dart';
import 'browser_extension_install_card.dart';

/// 自动填充能力所属的运行平台分类。
///
/// 与 [TargetPlatform] 解耦：Web 单独成类，桌面其它平台归入 [AutofillPlatformKind.other]，
/// 方便纯模型逻辑在不依赖 dart:io 的情况下被单元测试覆盖。
enum AutofillPlatformKind { android, iOS, macOS, windows, web, other }

/// 根据 [TargetPlatform] 与是否运行在 Web 环境识别自动填充所属平台。
///
/// [isWeb] 默认为 [kIsWeb]；测试中可显式传入以便覆盖 Web 分支。
AutofillPlatformKind resolveAutofillKind(
  TargetPlatform platform, {
  bool isWeb = kIsWeb,
}) {
  if (isWeb) return AutofillPlatformKind.web;
  switch (platform) {
    case TargetPlatform.android:
      return AutofillPlatformKind.android;
    case TargetPlatform.iOS:
      return AutofillPlatformKind.iOS;
    case TargetPlatform.macOS:
      return AutofillPlatformKind.macOS;
    case TargetPlatform.windows:
      return AutofillPlatformKind.windows;
    default:
      return AutofillPlatformKind.other;
  }
}

/// 把剪贴板清理时长格式化为中文描述，例如 `30 秒`；0 秒时返回「立即清空」。
String clipboardCleanupLabel(Duration ttl) {
  final seconds = ttl.inSeconds;
  if (seconds <= 0) return '立即清空';
  return '$seconds 秒';
}

/// Auto-Type 全局热键标签；非桌面平台返回占位符「—」。
String autoTypeHotKeyLabel(AutofillPlatformKind kind) {
  switch (kind) {
    case AutofillPlatformKind.macOS:
      return 'Ctrl + Option + A';
    case AutofillPlatformKind.windows:
      return 'Ctrl + Alt + A';
    default:
      return '—';
  }
}

/// Auto-Type 输入模板占位符顺序：账号 → Tab → 密码 → 回车。
const String autoTypeTemplate = '{USERNAME}{TAB}{PASSWORD}{ENTER}';

/// 自签 / 无 Team ID 时，Passkey 系统级注册是否受限。
///
/// 仅做纯判断，文案拼装在组件层完成，便于模型测试。
bool isPasskeyRestrictedForSelfSigned(bool selfSigned) => selfSigned;

/// 「自动填充与通行密钥 / 浏览器扩展 / 剪贴板安全」设置分组。
///
/// 组件不直接依赖状态管理包：所有原生交互、索引同步、开关状态与桥接检测
/// 均通过构造回调注入；未注入回调时回退到 [NativeAutofillBridge] 静态通道，
/// 平台未注册 handler 时以降级提示收尾。
class AutofillSettingsSection extends StatefulWidget {
  const AutofillSettingsSection({
    super.key,
    this.onOpenSystemSettings,
    this.onSyncAutofillData,
    this.onRequestAccessibilityPermission,
    this.onToggleAutoType,
    this.autoTypeEnabled,
    this.onCheckBrowserBridgeStatus,
    this.onOpenFallback,
    this.fallbackService,
    this.clipboardCleanupTtl,
    this.browserExtensionInstaller,
    this.onGetLastBridgeActivity,
  });

  /// macOS 一键安装浏览器插件使用的安装器（测试可注入隔离目录实例）。
  final BrowserExtensionInstaller? browserExtensionInstaller;

  /// 获取浏览器扩展最近一次通过 HMAC 鉴权的本地时间。
  final DateTime? Function()? onGetLastBridgeActivity;

  /// 打开系统自动填充 / 凭据提供程序设置页。
  ///
  /// 为空时回退到 [NativeAutofillBridge.openAutoFillSystemSettings]；
  /// 原生桥未注册对应方法时，提示手动设置路径。
  final Future<void> Function()? onOpenSystemSettings;

  /// 把当前保险库的非敏感索引同步到原生层。返回 true 表示成功。
  ///
  /// 密码、私钥等机密内容不经过本回调下发；为空时按钮提示当前环境未提供入口。
  final Future<bool> Function()? onSyncAutofillData;

  /// 请求 macOS 辅助功能（Accessibility）权限。
  final Future<void> Function()? onRequestAccessibilityPermission;

  /// 切换桌面 Auto-Type 全局热键的启用状态。
  ///
  /// 开关状态由上层持久化；本组件只在本地镜像当前状态。
  final Future<void> Function(bool enabled)? onToggleAutoType;

  /// 上层持久化的 Auto-Type 热键初始状态。
  final bool? autoTypeEnabled;

  /// 查询浏览器扩展 Native Host 连接状态；返回 true 表示已连通。
  final Future<bool> Function()? onCheckBrowserBridgeStatus;

  /// 打开降级复制填充面板。
  ///
  /// 为空时直接使用 [FallbackAutofillSheet.show] 弹出空白条目模板。
  final VoidCallback? onOpenFallback;

  /// 降级填充使用的服务实例，透传给 [FallbackAutofillSheet]。
  final FallbackAutofillService? fallbackService;

  /// 密码 / 验证码复制后的自动清理时长；为空时取 30 秒默认值。
  final Duration? clipboardCleanupTtl;

  /// 便捷入口：一行接入主设置页。
  static Widget buildEntry({
    Future<void> Function()? onOpenSystemSettings,
    Future<bool> Function()? onSyncAutofillData,
    Future<void> Function()? onRequestAccessibilityPermission,
    Future<void> Function(bool enabled)? onToggleAutoType,
    bool? autoTypeEnabled,
    Future<bool> Function()? onCheckBrowserBridgeStatus,
    VoidCallback? onOpenFallback,
    FallbackAutofillService? fallbackService,
    Duration? clipboardCleanupTtl,
    BrowserExtensionInstaller? browserExtensionInstaller,
    DateTime? Function()? onGetLastBridgeActivity,
  }) {
    return AutofillSettingsSection(
      onOpenSystemSettings: onOpenSystemSettings,
      onSyncAutofillData: onSyncAutofillData,
      onRequestAccessibilityPermission: onRequestAccessibilityPermission,
      onToggleAutoType: onToggleAutoType,
      autoTypeEnabled: autoTypeEnabled,
      onCheckBrowserBridgeStatus: onCheckBrowserBridgeStatus,
      onOpenFallback: onOpenFallback,
      fallbackService: fallbackService,
      clipboardCleanupTtl: clipboardCleanupTtl,
      browserExtensionInstaller: browserExtensionInstaller,
      onGetLastBridgeActivity: onGetLastBridgeActivity,
    );
  }

  @override
  State<AutofillSettingsSection> createState() =>
      _AutofillSettingsSectionState();
}

class _AutofillSettingsSectionState extends State<AutofillSettingsSection> {
  late final AutofillPlatformKind _kind = resolveAutofillKind(
    defaultTargetPlatform,
  );

  bool _syncing = false;
  bool _autoTypeEnabled = false;
  bool _autoTypeBusy = false;
  bool _totpEnabled = false;
  bool _totpBusy = false;
  String _mainHotKeyDisplay = 'Ctrl + Option + A';
  String _totpHotKeyDisplay = 'Ctrl + Option + T';
  bool? _browserBridgeConnected;

  @override
  void initState() {
    super.initState();
    _autoTypeEnabled = widget.autoTypeEnabled ?? false;
    _loadHotKeySettings();
    if (widget.onCheckBrowserBridgeStatus != null) {
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => _checkBrowserBridge(),
      );
    }
  }

  Future<void> _openSystemSettings() async {
    try {
      final callback = widget.onOpenSystemSettings;
      if (callback != null) {
        await callback();
      } else {
        // 原生桥未注册 openAutoFillSystemSettings 时会抛出 MissingPluginException，
        // 由下方降级提示收尾。
        await NativeAutofillBridge.openAutoFillSystemSettings();
      }
    } catch (_) {
      if (!mounted) return;
      showAppMessage(context, '请手动前往：设置 → 密码与账号 / 密码与自动填充 → 自动填充服务');
    }
  }

  Future<void> _syncAutofillData() async {
    final callback = widget.onSyncAutofillData;
    if (callback == null) {
      showAppMessage(context, '当前环境未提供保险库索引同步入口');
      return;
    }
    setState(() => _syncing = true);
    bool succeeded;
    try {
      succeeded = await callback();
    } catch (_) {
      succeeded = false;
    }
    if (!mounted) return;
    setState(() => _syncing = false);
    showAppMessage(context, succeeded ? '保险库索引已同步到原生层' : '同步失败，请重试');
  }

  Future<void> _requestAccessibilityPermission() async {
    try {
      final callback = widget.onRequestAccessibilityPermission;
      if (callback != null) {
        await callback();
      } else {
        await NativeAutofillBridge.requestAccessibilityPermission();
      }
      if (!mounted) return;
      showAppMessage(context, '请在「辅助功能」列表中勾选松匣以允许控制电脑');
    } catch (_) {
      if (!mounted) return;
      showAppMessage(context, '无法请求辅助功能权限，请在系统设置中手动开启');
    }
  }

  Future<void> _toggleAutoType(bool value) async {
    final callback = widget.onToggleAutoType;
    if (callback == null) {
      setState(() => _autoTypeEnabled = value);
      return;
    }
    final prev = _autoTypeEnabled;
    setState(() => _autoTypeBusy = true);
    try {
      await callback(value);
      if (!mounted) return;
      setState(() => _autoTypeEnabled = value);
    } catch (e) {
      debugPrint('AutoType toggle failed: $e');
      if (!mounted) return;
      setState(() => _autoTypeEnabled = prev);
      showAppMessage(context, '热键开关切换失败：$e');
    } finally {
      if (mounted) setState(() => _autoTypeBusy = false);
    }
  }

  Future<void> _openFallback() async {
    final callback = widget.onOpenFallback;
    if (callback != null) {
      callback();
      return;
    }
    await FallbackAutofillSheet.show(
      context,
      title: '一键复制填充（降级方案）',
      service: widget.fallbackService,
    );
  }

  Future<void> _checkBrowserBridge() async {
    final checker = widget.onCheckBrowserBridgeStatus;
    if (checker == null) return;
    try {
      final connected = await checker();
      if (mounted) setState(() => _browserBridgeConnected = connected);
    } catch (_) {
      if (mounted) setState(() => _browserBridgeConnected = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cleanupTtl =
        widget.clipboardCleanupTtl ?? const Duration(seconds: 30);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Icon(Icons.password_outlined, color: theme.colorScheme.primary),
            const SizedBox(width: 12),
            Expanded(
              child: Text('自动填充与通行密钥', style: theme.textTheme.headlineSmall),
            ),
          ],
        ),
        const SizedBox(height: 12),
        _SectionCard(
          title: _platformStatusTitle(),
          icon: _platformIcon(),
          child: _buildPlatformBody(theme),
        ),
        if (_kind != AutofillPlatformKind.iOS &&
            _kind != AutofillPlatformKind.android) ...[
          const SizedBox(height: 16),
          _SectionCard(
            title: '浏览器扩展（Chrome / Edge / Firefox）',
            icon: Icons.extension_outlined,
            child: _buildBrowserExtensionBody(theme),
          ),
        ],
        const SizedBox(height: 16),
        _SectionCard(
          title: '剪贴板安全',
          icon: Icons.verified_user_outlined,
          child: _buildClipboardBody(theme, cleanupTtl),
        ),
      ],
    );
  }

  String _platformStatusTitle() {
    switch (_kind) {
      case AutofillPlatformKind.android:
        return 'Android 自动填充与凭据管理器';
      case AutofillPlatformKind.iOS:
        return 'iOS 凭据提供程序';
      case AutofillPlatformKind.macOS:
        return 'macOS Auto-Type';
      case AutofillPlatformKind.windows:
        return 'Windows Auto-Type';
      case AutofillPlatformKind.web:
        return 'Web 环境';
      case AutofillPlatformKind.other:
        return '当前桌面平台';
    }
  }

  IconData _platformIcon() {
    switch (_kind) {
      case AutofillPlatformKind.android:
        return Icons.smartphone_outlined;
      case AutofillPlatformKind.iOS:
        return Icons.phone_iphone_outlined;
      case AutofillPlatformKind.macOS:
        return Icons.laptop_mac_outlined;
      case AutofillPlatformKind.windows:
        return Icons.laptop_windows_outlined;
      case AutofillPlatformKind.web:
        return Icons.public_outlined;
      case AutofillPlatformKind.other:
        return Icons.devices_other_outlined;
    }
  }

  Widget _buildPlatformBody(ThemeData theme) {
    switch (_kind) {
      case AutofillPlatformKind.android:
        return _buildAndroidBody(theme);
      case AutofillPlatformKind.iOS:
        return _buildIosBody(theme);
      case AutofillPlatformKind.macOS:
        return _buildMacOsBody(theme);
      case AutofillPlatformKind.windows:
        return _buildWindowsBody(theme);
      case AutofillPlatformKind.web:
      case AutofillPlatformKind.other:
        return _buildUnsupportedBody(theme);
    }
  }

  Widget _buildAndroidBody(ThemeData theme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '密码自动填充（传统 AutofillService）+ 系统凭据管理器'
          '（Android 13/14+ Passkey / 密码）。',
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 12),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            FilledButton.icon(
              onPressed: _openSystemSettings,
              icon: const Icon(Icons.settings_outlined),
              label: const Text('打开系统自动填充设置'),
            ),
            OutlinedButton.icon(
              onPressed: _syncing ? null : _syncAutofillData,
              icon: _syncing
                  ? const SizedBox.square(
                      dimension: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.sync_outlined),
              label: Text(_syncing ? '正在同步…' : '同步保险库索引到原生层'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildIosBody(ThemeData theme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '在「系统设置 → 通用 → 自动填充与密码 → 凭据提供程序」中启用松匣。',
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          'Passkey 需开启 iCloud 钥匙串 / 通行密钥，并为 App 配置 Associated Domains；'
          '${isPasskeyRestrictedForSelfSigned(true) ? '自签、无 Team ID 的版本下，Passkey 系统级注册受限，' : ''}'
          '密码自动填充与降级复制仍可用。',
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 12),
        FilledButton.icon(
          onPressed: _openFallback,
          icon: const Icon(Icons.copy_all_outlined),
          label: const Text('一键复制填充（降级方案）'),
        ),
      ],
    );
  }

  WinAutoTypeHotkeyStore get _winHotkeyStore =>
      WinAutoTypeHotkeyStore.forTokenPath(_winTokenPath);

  String get _winTokenPath {
    final appData = Platform.environment['APPDATA'] ?? '';
    return '$appData\\PineVault\\bridge_token';
  }

  Future<void> _loadHotKeySettings() async {
    if (_kind == AutofillPlatformKind.windows) {
      final s = WinAutoTypeHotkeyStore.forTokenPath(_winTokenPath).read();
      if (!mounted) return;
      setState(() {
        _mainHotKeyDisplay = WinAutoTypeHotkeyStore.displayFor(
          s.mainModifiers,
          s.mainVirtualKey,
        );
        _totpHotKeyDisplay = WinAutoTypeHotkeyStore.displayFor(
          s.totpModifiers,
          s.totpVirtualKey,
        );
        _autoTypeEnabled = s.mainEnabled;
        _totpEnabled = s.totpEnabled;
      });
      return;
    }
    if (_kind != AutofillPlatformKind.macOS) return;
    try {
      final settings = await NativeAutofillBridge.getAutoTypeHotKeySettings();
      if (!mounted) return;
      setState(() {
        _mainHotKeyDisplay =
            settings['mainDisplay']?.toString() ?? _mainHotKeyDisplay;
        _totpHotKeyDisplay =
            settings['totpDisplay']?.toString() ?? _totpHotKeyDisplay;
        _autoTypeEnabled = settings['mainEnabled'] == true;
        _totpEnabled = settings['totpEnabled'] == true;
      });
    } catch (_) {
      // 非热键平台或原生未实现时保留默认值。
    }
  }

  Future<void> _pickHotKey(String target) async {
    if (_kind != AutofillPlatformKind.windows) {
      final result = await NativeAutofillBridge.pickAutoTypeHotKey(target);
      if (!mounted || result['ok'] != true) return;
      final display = result['display']?.toString() ?? '';
      setState(() {
        if (target == 'totp') {
          _totpHotKeyDisplay = display;
        } else {
          _mainHotKeyDisplay = display;
        }
      });
      return;
    }

    final picked = await showDialog<Map<String, int>>(
      context: context,
      builder: (_) => const _WinHotKeyCaptureDialog(),
    );
    if (!mounted || picked == null) return;
    final modifiers = picked['modifiers']!;
    final virtualKey = picked['virtualKey']!;
    final isTotp = target == 'totp';
    final prev = _winHotkeyStore.read();
    final next = isTotp
        ? prev.copyWith(totpModifiers: modifiers, totpVirtualKey: virtualKey)
        : prev.copyWith(mainModifiers: modifiers, mainVirtualKey: virtualKey);
    await _winHotkeyStore.write(next);

    final enabledNow = isTotp ? _totpEnabled : _autoTypeEnabled;
    if (enabledNow) {
      final r = await NativeAutofillBridge.registerWindowsHotkey(
        modifiers: modifiers,
        virtualKey: virtualKey,
        totp: isTotp,
      );
      if (!mounted) return;
      if (r['ok'] != true) {
        // 新热键被占用：回滚文件并恢复原热键注册。
        await _winHotkeyStore.write(prev);
        final pm = isTotp ? prev.totpModifiers : prev.mainModifiers;
        final pv = isTotp ? prev.totpVirtualKey : prev.mainVirtualKey;
        await NativeAutofillBridge.registerWindowsHotkey(
          modifiers: pm,
          virtualKey: pv,
          totp: isTotp,
        );
        if (!mounted) return;
        showAppMessage(
          context,
          '快捷键设置失败：${r['message'] ?? '可能被其他软件占用（如 QQ/微信）'}',
        );
        return;
      }
    }
    if (!mounted) return;
    setState(() {
      final display = WinAutoTypeHotkeyStore.displayFor(modifiers, virtualKey);
      if (isTotp) {
        _totpHotKeyDisplay = display;
      } else {
        _mainHotKeyDisplay = display;
      }
    });
  }

  Future<void> _showHotkeyDiagnostics() async {
    final appData = Platform.environment['APPDATA'] ?? '';
    final file = File('$appData\\PineVault\\autotype_debug.log');
    String content = '暂无日志（请先开启 Auto-Type 开关并按一次快捷键后再查看）';
    if (await file.exists()) {
      final raw = await file.readAsString();
      content = raw.length > 12000 ? raw.substring(raw.length - 12000) : raw;
      if (content.trim().isEmpty) {
        content = '日志文件为空';
      }
    }
    if (!mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('热键诊断日志'),
        content: SizedBox(
          width: 520,
          height: 360,
          child: SingleChildScrollView(child: SelectableText(content)),
        ),
        actions: [
          TextButton(
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: content));
              if (ctx.mounted) showAppMessage(ctx, '日志已复制，可直接发给开发者');
            },
            child: const Text('一键复制日志'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Future<void> _toggleTotp(bool value) async {
    setState(() => _totpBusy = true);
    try {
      if (_kind == AutofillPlatformKind.windows) {
        final store = _winHotkeyStore;
        final settings = store.read();
        final r = value
            ? await NativeAutofillBridge.registerWindowsHotkey(
                modifiers: settings.totpModifiers,
                virtualKey: settings.totpVirtualKey,
                totp: true,
              )
            : await NativeAutofillBridge.unregisterWindowsHotkey(totp: true);
        if (!mounted) return;
        if (r['ok'] == true) {
          await store.write(settings.copyWith(totpEnabled: value));
          if (!mounted) return;
          setState(() => _totpEnabled = value);
        } else {
          showAppMessage(
            context,
            'TOTP 快捷键${value ? '开启' : '关闭'}失败：${r['message'] ?? '可能被其它软件占用'}',
          );
        }
        return;
      }
      final ok = await NativeAutofillBridge.setTotpHotkeyEnabled(value);
      if (!mounted) return;
      if (ok) {
        setState(() => _totpEnabled = value);
      } else {
        showAppMessage(
          context,
          value ? 'TOTP 快捷键开启失败，可能被其它软件占用' : 'TOTP 快捷键关闭失败',
        );
      }
    } finally {
      if (mounted) setState(() => _totpBusy = false);
    }
  }

  Widget _buildMacOsBody(ThemeData theme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _HotKeyRow(hotKey: _mainHotKeyDisplay, template: autoTypeTemplate),
        const SizedBox(height: 12),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            OutlinedButton.icon(
              onPressed: _requestAccessibilityPermission,
              icon: const Icon(Icons.accessibility_new_outlined),
              label: const Text('请求辅助功能权限'),
            ),
          ],
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('启用 Auto-Type 热键'),
          subtitle: Text(autoTypeTemplate, style: theme.textTheme.bodySmall),
          value: _autoTypeEnabled,
          onChanged: _autoTypeBusy ? null : _toggleAutoType,
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('自定义密码填充快捷键'),
          subtitle: Text(
            '当前：$_mainHotKeyDisplay',
            style: theme.textTheme.bodySmall,
          ),
          trailing: OutlinedButton(
            onPressed: () => _pickHotKey('main'),
            child: const Text('点击修改'),
          ),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('启用 TOTP 验证码热键'),
          subtitle: Text(
            '只填入所选条目的当前动态验证码（模板 {TOTP}）',
            style: theme.textTheme.bodySmall,
          ),
          value: _totpEnabled,
          onChanged: _totpBusy ? null : _toggleTotp,
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('自定义 TOTP 快捷键'),
          subtitle: Text(
            '当前：$_totpHotKeyDisplay',
            style: theme.textTheme.bodySmall,
          ),
          trailing: OutlinedButton(
            onPressed: () => _pickHotKey('totp'),
            child: const Text('点击修改'),
          ),
        ),
        Text(
          '热键由轻量后台助手常驻监听：即使松匣完全退出（Cmd+Q）或未打开，按下对应热键也会自动唤起并弹出选择列表。',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }

  Widget _buildWindowsBody(ThemeData theme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _HotKeyRow(hotKey: _mainHotKeyDisplay, template: autoTypeTemplate),
        const SizedBox(height: 8),
        Text(
          '按热键弹出候选选择列表：当前窗口匹配的条目自动置顶，手动选择后再填入，不会乱填。'
          '以管理员身份运行的目标窗口受系统限制，普通权限的松匣无法向其发送按键。',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('启用 Auto-Type 热键'),
          subtitle: Text(autoTypeTemplate, style: theme.textTheme.bodySmall),
          value: _autoTypeEnabled,
          onChanged: _autoTypeBusy ? null : _toggleAutoType,
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('自定义密码填充快捷键'),
          subtitle: Text(
            '当前：$_mainHotKeyDisplay',
            style: theme.textTheme.bodySmall,
          ),
          trailing: OutlinedButton(
            onPressed: () => _pickHotKey('main'),
            child: const Text('点击修改'),
          ),
        ),
        SwitchListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('启用 TOTP 验证码热键'),
          subtitle: Text(
            '只填入所选条目的当前动态验证码（模板 {TOTP}）',
            style: theme.textTheme.bodySmall,
          ),
          value: _totpEnabled,
          onChanged: _totpBusy ? null : _toggleTotp,
        ),
        ListTile(
          contentPadding: EdgeInsets.zero,
          title: const Text('自定义 TOTP 快捷键'),
          subtitle: Text(
            '当前：$_totpHotKeyDisplay',
            style: theme.textTheme.bodySmall,
          ),
          trailing: OutlinedButton(
            onPressed: () => _pickHotKey('totp'),
            child: const Text('点击修改'),
          ),
        ),
        Align(
          alignment: Alignment.centerLeft,
          child: TextButton.icon(
            onPressed: _showHotkeyDiagnostics,
            icon: const Icon(Icons.bug_report_outlined, size: 18),
            label: const Text('查看热键诊断日志'),
          ),
        ),
      ],
    );
  }

  Widget _buildUnsupportedBody(ThemeData theme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '当前平台不提供系统级自动填充。可使用下方降级复制填充面板，'
          '逐项复制账号 / 密码 / 验证码后手动粘贴。',
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 12),
        FilledButton.icon(
          onPressed: _openFallback,
          icon: const Icon(Icons.copy_all_outlined),
          label: const Text('一键复制填充（降级方案）'),
        ),
      ],
    );
  }

  Widget _buildBrowserExtensionBody(ThemeData theme) {
    final status = _browserBridgeConnected;
    final statusText = switch (status) {
      true => 'Native Host 已连接',
      false => 'Native Host 未连接',
      null => '未检测（需桌面主 App 启动本地桥接服务）',
    };
    final statusIcon = switch (status) {
      true => Icons.check_circle_outline,
      false => Icons.cancel_outlined,
      null => Icons.help_outline,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_kind == AutofillPlatformKind.macOS ||
            _kind == AutofillPlatformKind.windows) ...[
          BrowserExtensionInstallCard(
            installer: widget.browserExtensionInstaller,
            onGetLastBridgeActivity: widget.onGetLastBridgeActivity,
          ),
          const SizedBox(height: 16),
        ],
        Text(switch (_kind) {
          AutofillPlatformKind.macOS =>
            '手动安装备用方式（一键安装不可用时）：运行 scripts/browser_host/install_macos.sh 安装 Native Host，'
                '在开发者模式加载 browser-extension/ 并将其 ID 加入 allowed_origins。',
          AutofillPlatformKind.windows =>
            '手动备用方式：浏览器扩展页开启「开发者模式」后，点「加载已解压的扩展程序」选择下方释放出的扩展文件夹。'
                'Chrome / Edge 首次加载需确认一次，之后固定扩展 ID 不变。',
          _ => '',
        }),
        const SizedBox(height: 8),
        Text(
          '密码不写入浏览器 storage；扩展仅做条目匹配建议，明文凭据留在本地保险库内。',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 12),
        Row(
          children: [
            Icon(
              statusIcon,
              size: 18,
              color: theme.colorScheme.onSurfaceVariant,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                statusText,
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            if (widget.onCheckBrowserBridgeStatus != null)
              IconButton(
                tooltip: '重新检测',
                onPressed: _checkBrowserBridge,
                icon: const Icon(Icons.refresh_outlined, size: 18),
              ),
          ],
        ),
      ],
    );
  }

  Widget _buildClipboardBody(ThemeData theme, Duration cleanupTtl) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          '密码 / 动态验证码复制后在 ${clipboardCleanupLabel(cleanupTtl)} 后自动清空；'
          '敏感值仅在内存短暂停留，不写入日志，也不会持久化到磁盘。',
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 8),
        Text(
          '密码字段在 iOS secureTextEntry 下由系统强制切换系统键盘，'
          '第三方键盘扩展无法拦截密码输入。',
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      ],
    );
  }
}

/// 分组卡片：标题 + 浅色容器，圆角与项目现有设置风格一致。
class _SectionCard extends StatelessWidget {
  const _SectionCard({required this.title, required this.child, this.icon});

  final String title;
  final IconData? icon;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(16),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              if (icon != null) ...[
                Icon(icon, size: 20, color: theme.colorScheme.primary),
                const SizedBox(width: 8),
              ],
              Expanded(
                child: Text(
                  title,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
          child,
        ],
      ),
    );
  }
}

/// Auto-Type 热键与输入模板占位符展示行。
class _HotKeyRow extends StatelessWidget {
  const _HotKeyRow({required this.hotKey, required this.template});

  final String hotKey;
  final String template;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      children: [
        Icon(Icons.bolt_outlined, size: 18, color: theme.colorScheme.primary),
        const SizedBox(width: 8),
        Expanded(
          child: Text.rich(
            TextSpan(
              children: [
                const TextSpan(text: '全局热键：'),
                TextSpan(
                  text: hotKey,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const TextSpan(text: '　模板：'),
                TextSpan(
                  text: template,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// Windows 快捷键录入对话框：监听真实按键组合（Ctrl/Alt/Shift/Win + 非修饰键）。
class _WinHotKeyCaptureDialog extends StatefulWidget {
  const _WinHotKeyCaptureDialog();

  @override
  State<_WinHotKeyCaptureDialog> createState() =>
      _WinHotKeyCaptureDialogState();
}

class _WinHotKeyCaptureDialogState extends State<_WinHotKeyCaptureDialog> {
  String _preview = '请直接按下想要的快捷键组合…';
  String? _hint;

  bool get _isModifierOnly {
    final hw = HardwareKeyboard.instance;
    return hw.logicalKeysPressed.every((k) => _isModifierKey(k));
  }

  static bool _isModifierKey(LogicalKeyboardKey k) {
    return k == LogicalKeyboardKey.controlLeft ||
        k == LogicalKeyboardKey.controlRight ||
        k == LogicalKeyboardKey.altLeft ||
        k == LogicalKeyboardKey.altRight ||
        k == LogicalKeyboardKey.shiftLeft ||
        k == LogicalKeyboardKey.shiftRight ||
        k == LogicalKeyboardKey.metaLeft ||
        k == LogicalKeyboardKey.metaRight;
  }

  KeyEventResult _onKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.handled;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape && _isModifierOnly) {
      Navigator.pop(context);
      return KeyEventResult.handled;
    }
    if (_isModifierKey(key)) {
      _updatePreviewOnlyModifiers();
      return KeyEventResult.handled;
    }
    final hw = HardwareKeyboard.instance;
    var modifiers = 0;
    if (hw.isControlPressed) modifiers |= 0x0002;
    if (hw.isAltPressed) modifiers |= 0x0001;
    if (hw.isShiftPressed) modifiers |= 0x0004;
    if (hw.isMetaPressed) modifiers |= 0x0008;

    final vk = WinAutoTypeHotkeyStore.virtualKeyForLogical(key);
    if (vk == null || modifiers == 0) {
      setState(() {
        _preview = WinAutoTypeHotkeyStore.keyLabel(vk ?? 0);
        _hint = '请同时按住 Ctrl / Alt / Shift / Win 中至少一个修饰键';
      });
      return KeyEventResult.handled;
    }
    Navigator.pop(context, <String, int>{
      'modifiers': modifiers,
      'virtualKey': vk,
    });
    return KeyEventResult.handled;
  }

  void _updatePreviewOnlyModifiers() {
    final hw = HardwareKeyboard.instance;
    final parts = <String>[];
    if (hw.isControlPressed) parts.add('Ctrl');
    if (hw.isAltPressed) parts.add('Alt');
    if (hw.isShiftPressed) parts.add('Shift');
    if (hw.isMetaPressed) parts.add('Win');
    setState(() {
      _preview = parts.isEmpty ? '请直接按下想要的快捷键组合…' : '${parts.join(' + ')} + …';
      _hint = null;
    });
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('录入快捷键'),
      content: Focus(
        autofocus: true,
        onKeyEvent: _onKeyEvent,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(_preview, style: Theme.of(context).textTheme.titleMedium),
            if (_hint != null) ...[
              const SizedBox(height: 8),
              Text(_hint!, style: TextStyle(color: Colors.orange.shade800)),
            ],
            const SizedBox(height: 12),
            Text(
              '至少包含一个修饰键；按 Esc 取消。若与 QQ/微信等截图热键冲突会导致注册失败。',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
      ],
    );
  }
}
