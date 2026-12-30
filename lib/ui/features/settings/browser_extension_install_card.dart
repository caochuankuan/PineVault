import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../data/services/browser_extension_installer.dart';
import '../../core/app_feedback.dart';

/// macOS「浏览器插件一键安装」卡片。
///
/// 在松匣 App 内一键完成：释放扩展（固定 ID）→ 安装 Native Host 与共享 token →
/// 配置浏览器白名单 → 打开浏览器扩展页并在 Finder 选中扩展文件夹。
/// 随后实时轮询本机通信配置与扩展 HMAC 握手状态，自动提示已连接。
class BrowserExtensionInstallCard extends StatefulWidget {
  const BrowserExtensionInstallCard({
    super.key,
    this.installer,
    this.onGetLastBridgeActivity,
    this.pollInterval = const Duration(seconds: 2),
  });

  final BrowserExtensionInstaller? installer;
  final DateTime? Function()? onGetLastBridgeActivity;

  /// 状态轮询间隔；传 null 时不启动周期定时器（便于确定性测试）。
  final Duration? pollInterval;

  @override
  State<BrowserExtensionInstallCard> createState() =>
      _BrowserExtensionInstallCardState();
}

class _BrowserExtensionInstallCardState
    extends State<BrowserExtensionInstallCard> {
  late final BrowserExtensionInstaller _installer =
      widget.installer ?? BrowserExtensionInstaller();

  late List<MacBrowserTarget> _availableBrowsers;
  final Set<String> _selectedKeys = {};

  bool _busy = false;
  bool _installedOnce = false;
  final TextEditingController _customProfileCtrl = TextEditingController();
  String? _extensionId;
  DateTime? _lastConnectedAt;
  Timer? _pollTimer;

  @override
  void initState() {
    super.initState();
    final supportedPool = Platform.isWindows
        ? BrowserExtensionInstaller.supportedBrowsers
            .where((b) =>
                BrowserExtensionInstaller.windowsBrowserKeys.contains(b.key))
            .toList(growable: false)
        : BrowserExtensionInstaller.supportedBrowsers;
    _availableBrowsers = _installer
        .detectInstalledBrowsers()
        .where((b) => supportedPool.any((x) => x.key == b.key))
        .toList();
    if (_availableBrowsers.isEmpty) {
      _availableBrowsers = supportedPool;
    }
    // 默认勾选本机已检测到的浏览器；若全未检测到则默认选第一个。
    _selectedKeys.addAll(_availableBrowsers.map((b) => b.key));
    final interval = widget.pollInterval;
    if (interval != null) {
      _pollTimer = Timer.periodic(interval, (_) {
        unawaited(_refreshQuietly());
      });
    }
    unawaited(_refreshQuietly());
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    _customProfileCtrl.dispose();
    super.dispose();
  }

  Future<void> _refreshQuietly() async {
    final last = widget.onGetLastBridgeActivity?.call();
    final statuses = await _installer.inspect();
    final extId = _extensionId ?? await _installer.readInstalledExtensionId();
    if (!mounted) return;
    setState(() {
      _lastConnectedAt = last;
      _extensionId = extId;
      _latestStatuses = statuses;
    });
  }

  List<BrowserExtensionTargetStatus> _latestStatuses = const [];

  Future<void> _runInstall() async {
    if (_selectedKeys.isEmpty) {
      showAppMessage(context, '请先勾选要安装浏览器插件的浏览器');
      return;
    }
    setState(() => _busy = true);
    try {
      final result = await _installer.install(
        browserKeys: _selectedKeys.toList(growable: false),
      );
      if (!mounted) return;
      setState(() {
        _installedOnce = true;
        _extensionId = result.extensionId;
      });
      await _refreshQuietly();
      if (mounted) {
        if (Platform.isWindows) {
          await Clipboard.setData(ClipboardData(text: _installer.extensionInstallDir.replaceAll('/', '\\')));
          if (!mounted) return;
          await _showWindowsLoadGuide();
        } else {
          showAppMessage(
            context,
            '本机通信已配置完成，请在已打开的浏览器页面加载扩展',
          );
        }
      }
    } catch (e) {
      if (!mounted) return;
      showAppMessage(context, '安装配置失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _pickProfileFolder() async {
    final dir = await FilePicker.getDirectoryPath(
      dialogTitle: '选择浏览器的用户数据目录或个人资料文件夹',
    );
    if (dir != null && mounted) {
      setState(() => _customProfileCtrl.text = dir);
    }
  }

  Future<void> _runCustomInstall() async {
    final path = _customProfileCtrl.text.trim();
    if (path.isEmpty) {
      showAppMessage(context, '请粘贴个人资料路径或点击「选择目录」');
      return;
    }
    setState(() => _busy = true);
    try {
      final result = await _installer.install(
        browserKeys: const [],
        customProfilePaths: [path],
      );
      if (!mounted) return;
      setState(() {
        _installedOnce = true;
        _extensionId = result.extensionId;
      });
      await _refreshQuietly();
      if (mounted) {
        showAppMessage(
          context,
          '已写入通信配置，请在对应浏览器打开 chrome://extensions 开启开发者模式并加载下方扩展文件夹',
        );
      }
    } catch (e) {
      if (!mounted) return;
      showAppMessage(context, '自定义浏览器配置失败：$e');
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _showWindowsLoadGuide() async {
    if (!mounted) return;
    final winPath = _installer.extensionInstallDir.replaceAll('/', '\\');
    final key = _selectedKeys.isNotEmpty
        ? _selectedKeys.first
        : BrowserExtensionInstaller.windowsBrowserKeys.first;
    final targets = BrowserExtensionInstaller.supportedBrowsers
        .where((b) => b.key == key);
    final pageLabel = targets.isNotEmpty
        ? targets.first.extensionsUrl
        : 'chrome://extensions';
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('本机配置已完成，只差最后一步加载插件'),
        content: SizedBox(
          width: 460,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const Text(
                'Chrome / Edge 安全限制：本地插件不能由软件自动装入浏览器，必须在扩展页手动确认一次。以下两步做完即可永久使用：',
              ),
              const SizedBox(height: 14),
              Text('1. 切到刚打开的浏览器 $pageLabel 页面，打开右上角「开发者模式」。',
                  style: const TextStyle(height: 1.45)),
              const SizedBox(height: 8),
              const Text('2. 任选一种方式加载插件：',
                  style: TextStyle(height: 1.45, fontWeight: FontWeight.w600)),
              const Padding(
                padding: EdgeInsets.only(left: 14, top: 4),
                child: Text('• 直接把刚弹出的资源管理器里选中的 chrome 文件夹拖进扩展页；\n• 或点扩展页左上角「加载已解压的扩展程序」，在弹窗地址栏按 Ctrl + V 粘贴（路径已为你复制到剪贴板）回车，选中文件夹确定。',
                    style: TextStyle(height: 1.5)),
              ),
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Colors.black.withValues(alpha: 0.05),
                  borderRadius: BorderRadius.circular(6),
                ),
                child: Row(
                  children: [
                    Expanded(
                      child: SelectableText(winPath,
                          style: const TextStyle(fontSize: 12)),
                    ),
                    TextButton(
                      onPressed: () async {
                        await Clipboard.setData(ClipboardData(text: winPath));
                        if (ctx.mounted) {
                          showAppMessage(ctx, '扩展路径已复制');
                        }
                      },
                      child: const Text('复制路径'),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => _installer.openExtensionsPage(targets.first),
            child: const Text('重新打开扩展页'),
          ),
          TextButton(
            onPressed: () => _installer.revealExtensionFolder(),
            child: const Text('打开扩展文件夹'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('我知道了'),
          ),
        ],
      ),
    );
  }

  Future<void> _uninstallHost() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('移除本机通信配置？'),
        content: const Text(
          '这会删除已写入浏览器的松匣 Native Host 注册配置，浏览器扩展将无法再连接主 App。'
          '浏览器扩展列表中的图标请在浏览器扩展管理页手动移除。',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('移除'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    final removed = await _installer.uninstallNativeHost(
      browserKeys: _selectedKeys.toList(),
    );
    if (!mounted) return;
    setState(() => _installedOnce = false);
    await _refreshQuietly();
    if (mounted) {
      showAppMessage(
        context,
        removed.isEmpty ? '没有需要移除的配置' : '已移除 ${removed.join('、')} 的通信配置',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final extDir = _installer.extensionInstallDir;
    final allNativeReady = _latestStatuses.isNotEmpty &&
        _latestStatuses
            .where((s) => _selectedKeys.contains(s.browser.key))
            .every((s) => s.nativeHostReady);
    final hasActivity = _lastConnectedAt != null;
    final timeStr = _lastConnectedAt == null
        ? ''
        : '${_lastConnectedAt!.hour.toString().padLeft(2, '0')}:'
            '${_lastConnectedAt!.minute.toString().padLeft(2, '0')}:'
            '${_lastConnectedAt!.second.toString().padLeft(2, '0')}';

    return Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.45),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: theme.colorScheme.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Icon(Icons.extension_outlined,
                    color: theme.colorScheme.primary),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '一键安装浏览器插件',
                    style: theme.textTheme.titleSmall?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                Icon(Icons.circle, size: 8, color: hasActivity ? Colors.green : theme.colorScheme.outline),
                const SizedBox(width: 6),
                Text(
                  hasActivity ? '扩展已连入 $timeStr' : (allNativeReady ? '本机通信已就绪' : '未配置'),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: hasActivity ? Colors.green.shade700 : theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Text(
              '自动释放固定 ID 扩展、安装本机桥接（Native Host）并写好浏览器通信白名单，'
              '无需手动复制扩展 ID 或运行终端命令。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 12,
              runSpacing: 4,
              children: [
                for (final b in _availableBrowsers)
                  FilterChip(
                    label: Text(b.displayName),
                    selected: _selectedKeys.contains(b.key),
                    onSelected: _busy
                        ? null
                        : (selected) {
                            setState(() {
                              if (selected) {
                                _selectedKeys.add(b.key);
                              } else {
                                _selectedKeys.remove(b.key);
                              }
                            });
                          },
                  ),
              ],
            ),
            const SizedBox(height: 12),
            FilledButton.icon(
              onPressed: _busy ? null : _runInstall,
              icon: _busy
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.download_outlined),
              label: Text(_busy ? '正在配置…' : '一键安装并配置浏览器插件'),
            ),
            if (!Platform.isWindows)
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: Text(
                '其他浏览器（夸克 / QQ / 360 等）手动配置',
                style: theme.textTheme.bodySmall?.copyWith(fontWeight: FontWeight.w500),
              ),
              children: [
                Align(
                  alignment: Alignment.centerLeft,
                  child: Text(
                    '在该浏览器地址栏输入 chrome://version，复制「个人资料路径」粘贴到下方'
                    '（或点「选择目录」选对应文件夹），程序会自动写入通信白名单到该浏览器的 NativeMessagingHosts。',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _customProfileCtrl,
                  style: theme.textTheme.bodySmall,
                  decoration: const InputDecoration(
                    isDense: true,
                    border: OutlineInputBorder(),
                    hintText: '粘贴个人资料路径（如 .../Default 或用户数据目录）',
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    OutlinedButton.icon(
                      onPressed: _busy ? null : _pickProfileFolder,
                      icon: const Icon(Icons.folder_open_outlined, size: 16),
                      label: const Text('选择目录'),
                    ),
                    FilledButton.tonalIcon(
                      onPressed: _busy ? null : _runCustomInstall,
                      icon: const Icon(Icons.link_outlined, size: 16),
                      label: const Text('写入配置到此浏览器'),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
              ],
            ),
            if (_installedOnce) ...[
              const Divider(height: 24),
              Text(
                '还差两步（Chrome 安全限制，本地插件需确认一次）：',
                style: theme.textTheme.bodySmall?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 6),
              const Text(
                '1. 浏览器扩展页已在浏览器中打开，请在右上角开启「开发者模式」。',
              ),
              const SizedBox(height: 4),
              Text(
                Platform.isWindows
                    ? '2. 在已打开的扩展页面点「加载已解压的扩展程序」，粘贴或选择下方文件夹路径。'
                    : '2. 在弹出的 Finder 窗口中，把已选中的 chrome 文件夹直接拖进扩展页面即可（或点「加载已解压的扩展程序」粘贴下方路径）。',
              ),
              const SizedBox(height: 8),
              SelectableText(
                extDir,
                style: theme.textTheme.bodySmall?.copyWith(
                  fontFamily: 'monospace',
                ),
              ),
              if (_extensionId != null) ...[
                const SizedBox(height: 4),
                SelectableText(
                  '固定扩展 ID：$_extensionId',
                  style: theme.textTheme.bodySmall?.copyWith(
                    fontFamily: 'monospace',
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ],
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    onPressed: () async {
                      await Clipboard.setData(ClipboardData(text: extDir));
                      if (context.mounted) {
                        showAppMessage(context, '扩展文件夹路径已复制');
                      }
                    },
                    icon: const Icon(Icons.copy_outlined, size: 16),
                    label: const Text('复制路径'),
                  ),
                  OutlinedButton.icon(
                    onPressed: () => _installer.revealExtensionFolder(),
                    icon: const Icon(Icons.folder_open_outlined, size: 16),
                    label: Text(Platform.isWindows ? '打开扩展文件夹' : '在 Finder 显示'),
                  ),
                  TextButton(
                    onPressed: _uninstallHost,
                    child: const Text('移除通信配置'),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                '加载成功后，或点一下浏览器工具栏的松匣图标，这里会在几秒内自动显示「扩展已连入」。'
                '更新插件后若提示覆盖，请在扩展页点一次刷新图标。',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
