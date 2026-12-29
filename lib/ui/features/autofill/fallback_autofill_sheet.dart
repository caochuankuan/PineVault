import 'package:flutter/material.dart';

import '../../../data/services/fallback_autofill_service.dart';
import '../../core/app_feedback.dart';

/// 系统自动填充不可用时的降级填充面板。
///
/// 可作为底部 Sheet（窄屏）或 Dialog（宽屏）弹出，逐项复制账号 / 密码 / 验证码，
/// 并展示已复制字段与剩余清理秒数。敏感值由 [FallbackAutofillService] 定时清理。
class FallbackAutofillSheet extends StatefulWidget {
  const FallbackAutofillSheet({
    super.key,
    required this.title,
    this.username = '',
    this.password = '',
    this.totpCode = '',
    this.sourceScheme,
    FallbackAutofillService? service,
  }) : _service = service;

  /// 条目名称，仅用于界面展示。
  final String title;
  final String username;
  final String password;
  final String totpCode;

  /// 来源 App 提供的 URL scheme，用于一键切回；为空则不展示返回按钮。
  final Uri? sourceScheme;

  final FallbackAutofillService? _service;

  /// 便捷入口：窄屏以底部 Sheet 弹出，宽屏以 Dialog 弹出。
  static Future<void> show(
    BuildContext context, {
    required String title,
    String username = '',
    String password = '',
    String totpCode = '',
    Uri? sourceScheme,
    FallbackAutofillService? service,
  }) async {
    final child = FallbackAutofillSheet(
      title: title,
      username: username,
      password: password,
      totpCode: totpCode,
      sourceScheme: sourceScheme,
      service: service,
    );
    final window = MediaQuery.sizeOf(context);
    if (window.width < 600) {
      await showModalBottomSheet<void>(
        context: context,
        useSafeArea: true,
        showDragHandle: true,
        builder: (_) => SafeArea(child: child),
      );
    } else {
      await showDialog<void>(
        context: context,
        builder: (_) => Dialog(
          insetPadding: const EdgeInsets.symmetric(horizontal: 24, vertical: 24),
          clipBehavior: Clip.antiAlias,
          child: SizedBox(width: 480, child: child),
        ),
      );
    }
  }

  @override
  State<FallbackAutofillSheet> createState() => _FallbackAutofillSheetState();
}

class _FallbackAutofillSheetState extends State<FallbackAutofillSheet> {
  late final FallbackAutofillService _service;
  late final bool _ownsService;

  @override
  void initState() {
    super.initState();
    final injected = widget._service;
    if (injected != null) {
      _service = injected;
      _ownsService = false;
    } else {
      _service = FallbackAutofillService();
      _ownsService = true;
    }
  }

  @override
  void dispose() {
    // 面板关闭后取消待执行的剪贴板清理计时，避免遗留 Timer 在销毁后回调；
    // 仅当服务为本面板自建时释放其状态通知器。
    _service.cancelPendingCleanup();
    if (_ownsService) _service.dispose();
    super.dispose();
  }

  Future<void> _copyUsername() async {
    await _service.copyUsername(widget.username);
    if (mounted) showAppMessage(context, '账号已复制');
  }

  Future<void> _copyPassword() async {
    await _service.copyPassword(widget.password);
    if (mounted) showAppMessage(context, '密码已复制，稍后自动清空');
  }

  Future<void> _copyTotp() async {
    await _service.copyTotp(widget.totpCode);
    if (mounted) showAppMessage(context, '验证码已复制，稍后自动清空');
  }

  Future<void> _returnToSource() async {
    final scheme = widget.sourceScheme;
    if (scheme == null) return;
    final opened = await _service.returnToSourceApp(scheme);
    if (!mounted) return;
    showAppMessage(context, opened ? '正在返回来源 App' : '无法返回来源 App');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final keyboard = MediaQuery.viewInsetsOf(context).bottom;
    return Material(
      color: theme.colorScheme.surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(28)),
      ),
      clipBehavior: Clip.antiAlias,
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: EdgeInsets.fromLTRB(20, 12, 20, 12 + keyboard),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Icon(
                    Icons.copy_all_outlined,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      '手动填充',
                      style: theme.textTheme.headlineSmall?.copyWith(
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                '系统自动填充暂不可用。请先逐项复制，再切回来源 App 手动粘贴。'
                '密码与动态验证码复制后会在倒计时结束时自动清空剪贴板。',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 16),
              if (widget.username.trim().isNotEmpty)
                _CopyTile(
                  icon: Icons.person_outline,
                  label: '复制账号',
                  onTap: _copyUsername,
                ),
              if (widget.password.isNotEmpty)
                _CopyTile(
                  icon: Icons.password_outlined,
                  label: '复制密码',
                  onTap: _copyPassword,
                ),
              if (widget.totpCode.trim().isNotEmpty)
                _CopyTile(
                  icon: Icons.timer_outlined,
                  label: '复制动态验证码',
                  onTap: _copyTotp,
                ),
              const SizedBox(height: 12),
              _StatusCard(service: _service),
              if (widget.sourceScheme != null) ...[
                const SizedBox(height: 16),
                FilledButton.icon(
                  onPressed: _returnToSource,
                  icon: const Icon(Icons.open_in_new_outlined),
                  label: const Text('返回来源 App'),
                ),
              ],
              const SizedBox(height: 8),
            ],
          ),
        ),
      ),
    );
  }
}

class _CopyTile extends StatelessWidget {
  const _CopyTile({
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ListTile(
      leading: Icon(icon, color: theme.colorScheme.primary),
      title: Text(label),
      trailing: const Icon(Icons.copy_outlined),
      onTap: onTap,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: theme.colorScheme.outlineVariant),
      ),
    );
  }
}

class _StatusCard extends StatelessWidget {
  const _StatusCard({required this.service});

  final FallbackAutofillService service;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return ValueListenableBuilder<FallbackAutofillStatus>(
      valueListenable: service.status,
      builder: (context, status, _) {
        final copiedLabels = status.copiedFields
            .map(FallbackAutofillService.labelOf)
            .toList();
        return Container(
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: theme.colorScheme.surfaceContainerHighest,
            borderRadius: BorderRadius.circular(14),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    copiedLabels.isEmpty
                        ? Icons.fiber_manual_record_outlined
                        : Icons.check_circle_outline,
                    size: 18,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      copiedLabels.isEmpty
                          ? '尚未复制任何字段'
                          : '已复制：${copiedLabels.join('、')}',
                      style: theme.textTheme.bodyMedium,
                    ),
                  ),
                ],
              ),
              if (status.hasActiveCleanup) ...[
                const SizedBox(height: 8),
                Row(
                  children: [
                    Icon(
                      Icons.timer_outlined,
                      size: 18,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '${FallbackAutofillService.labelOf(status.guardedField!)}'
                        '将在 ${status.remainingSeconds ?? 0} 秒后自动清空剪贴板',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ],
          ),
        );
      },
    );
  }
}
