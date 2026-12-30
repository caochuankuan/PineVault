import 'package:flutter/material.dart';

import '../../core/vault_brand.dart';

typedef UnlockVaultCallback = Future<void> Function(String masterPassword);

class UnlockScreen extends StatefulWidget {
  const UnlockScreen({
    super.key,
    required this.busy,
    required this.onUnlock,
    required this.deviceUnlockEnabled,
    required this.onDeviceUnlock,
    this.automaticDeviceUnlock = true,
    this.errorMessage,
    this.onCreateNew,
  });

  final bool busy;
  final String? errorMessage;
  final UnlockVaultCallback onUnlock;
  final bool deviceUnlockEnabled;
  final Future<void> Function() onDeviceUnlock;
  final bool automaticDeviceUnlock;
  final Future<void> Function()? onCreateNew;

  @override
  State<UnlockScreen> createState() => _UnlockScreenState();
}

class _UnlockScreenState extends State<UnlockScreen> {
  final _formKey = GlobalKey<FormState>();
  final _passwordController = TextEditingController();
  bool _obscurePassword = true;
  bool _autoUnlockRequested = false;

  @override
  void initState() {
    super.initState();
    _requestAutomaticDeviceUnlock();
  }

  @override
  void didUpdateWidget(UnlockScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if ((!oldWidget.deviceUnlockEnabled && widget.deviceUnlockEnabled) ||
        (!oldWidget.automaticDeviceUnlock && widget.automaticDeviceUnlock)) {
      _requestAutomaticDeviceUnlock();
    }
  }

  @override
  void dispose() {
    _passwordController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: SafeArea(
        child: Center(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(24),
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 440),
              child: Form(
                key: _formKey,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    const Align(child: VaultBrand()),
                    const SizedBox(height: 40),
                    Text(
                      '解锁密码库',
                      style: Theme.of(context).textTheme.headlineMedium,
                    ),
                    const SizedBox(height: 24),
                    TextFormField(
                      key: const Key('unlock-password'),
                      controller: _passwordController,
                      autofocus: true,
                      obscureText: _obscurePassword,
                      enableSuggestions: false,
                      autocorrect: false,
                      onFieldSubmitted: (_) => _submit(),
                      decoration: InputDecoration(
                        labelText: '主密码',
                        prefixIcon: const Icon(Icons.key_outlined),
                        suffixIcon: IconButton(
                          onPressed: () => setState(
                            () => _obscurePassword = !_obscurePassword,
                          ),
                          icon: Icon(
                            _obscurePassword
                                ? Icons.visibility_outlined
                                : Icons.visibility_off_outlined,
                          ),
                        ),
                      ),
                      validator: (value) =>
                          (value ?? '').isEmpty ? '请输入主密码' : null,
                    ),
                    if (widget.errorMessage case final message?) ...[
                      const SizedBox(height: 16),
                      Text(
                        message,
                        style: TextStyle(
                          color: Theme.of(context).colorScheme.error,
                        ),
                      ),
                    ],
                    const SizedBox(height: 24),
                    FilledButton.icon(
                      key: const Key('unlock-vault'),
                      onPressed: widget.busy ? null : _submit,
                      icon: widget.busy
                          ? const SizedBox.square(
                              dimension: 18,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.lock_open_outlined),
                      label: Text(widget.busy ? '正在解锁…' : '解锁'),
                    ),
                    if (widget.deviceUnlockEnabled) ...[
                      const SizedBox(height: 12),
                      OutlinedButton.icon(
                        key: const Key('device-unlock-vault'),
                        onPressed: widget.busy ? null : widget.onDeviceUnlock,
                        icon: const Icon(Icons.fingerprint),
                        label: const Text('使用设备验证解锁'),
                      ),
                    ],
                    if (widget.onCreateNew != null) ...[
                      const SizedBox(height: 8),
                      TextButton(
                        key: const Key('unlock-create-new-vault'),
                        onPressed: widget.busy ? null : _confirmCreateNew,
                        child: const Text('忘记主密码？新建保险库'),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> _confirmCreateNew() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('新建保险库？'),
        content: const Text(
          '此操作会删除本机上当前的密码库与设备解锁绑定（本机数据无法找回）。如果你在其他设备或云盘有同步/备份，之后仍可从备份恢复。确定继续吗？',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
            ),
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('删除并新建'),
          ),
        ],
      ),
    );
    if (confirmed == true) {
      await widget.onCreateNew?.call();
    }
  }

  Future<void> _submit() async {
    if (widget.busy || !(_formKey.currentState?.validate() ?? false)) return;
    await widget.onUnlock(_passwordController.text);
  }

  void _requestAutomaticDeviceUnlock() {
    if (_autoUnlockRequested ||
        !widget.deviceUnlockEnabled ||
        !widget.automaticDeviceUnlock) {
      return;
    }
    _autoUnlockRequested = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && !widget.busy) widget.onDeviceUnlock();
    });
  }
}
