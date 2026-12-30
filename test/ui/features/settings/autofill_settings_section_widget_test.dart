import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pine_vault/ui/features/settings/autofill_settings_section.dart';

Widget _buildSection({
  Future<void> Function()? onOpenSystemSettings,
  Future<bool> Function()? onSyncAutofillData,
  Future<void> Function(bool enabled)? onToggleAutoType,
  bool? autoTypeEnabled,
  Future<bool> Function()? onCheckBrowserBridgeStatus,
}) {
  return MaterialApp(
    home: Scaffold(
      body: SingleChildScrollView(
        child: AutofillSettingsSection(
          onOpenSystemSettings: onOpenSystemSettings,
          onSyncAutofillData: onSyncAutofillData,
          onToggleAutoType: onToggleAutoType,
          autoTypeEnabled: autoTypeEnabled,
          onCheckBrowserBridgeStatus: onCheckBrowserBridgeStatus,
        ),
      ),
    ),
  );
}

void _prepareView(WidgetTester tester, Size size) {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _pumpSection(
  WidgetTester tester,
  TargetPlatform platform, {
  Future<void> Function()? onOpenSystemSettings,
  Future<bool> Function()? onSyncAutofillData,
  Future<void> Function(bool enabled)? onToggleAutoType,
  bool? autoTypeEnabled,
}) async {
  await tester.pumpWidget(
    _buildSection(
      onOpenSystemSettings: onOpenSystemSettings,
      onSyncAutofillData: onSyncAutofillData,
      onToggleAutoType: onToggleAutoType,
      autoTypeEnabled: autoTypeEnabled,
    ),
  );
  await tester.pump();
}

void main() {
  group('AutofillSettingsSection 平台渲染', () {
    testWidgets('Android 渲染系统自动填充与同步入口，无异常', (tester) async {
      _prepareView(tester, const Size(1200, 2400));
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        await _pumpSection(tester, TargetPlatform.android);

        expect(find.text('自动填充与通行密钥'), findsOneWidget);
        expect(find.text('Android 自动填充与凭据管理器'), findsOneWidget);
        expect(find.text('打开系统自动填充设置'), findsOneWidget);
        expect(find.text('同步保险库索引到原生层'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('macOS 展示 Auto-Type 热键、模板与辅助功能入口', (tester) async {
      _prepareView(tester, const Size(1200, 2400));
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      try {
        await _pumpSection(tester, TargetPlatform.macOS);

        expect(find.text('macOS Auto-Type'), findsOneWidget);
        expect(
          find.textContaining('Ctrl + Option + A', findRichText: true),
          findsWidgets,
        );
        expect(
          find.textContaining('{USERNAME}{TAB}{PASSWORD}{ENTER}', findRichText: true),
          findsWidgets,
        );
        expect(find.text('启用 Auto-Type 热键'), findsOneWidget);
        expect(find.text('请求辅助功能权限'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('Windows 展示 Auto-Type 热键与 UIPI 限制说明', (tester) async {
      _prepareView(tester, const Size(1200, 2400));
      debugDefaultTargetPlatformOverride = TargetPlatform.windows;
      try {
        await _pumpSection(tester, TargetPlatform.windows);

        expect(find.text('Windows Auto-Type'), findsOneWidget);
        expect(
          find.textContaining('Ctrl + Alt + A', findRichText: true),
          findsOneWidget,
        );
        expect(
          find.textContaining('以管理员身份运行的窗口受 UIPI 限制'),
          findsOneWidget,
        );
        expect(find.text('启用 Auto-Type 热键'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('iOS 展示凭据提供程序、自签限制与降级复制入口', (tester) async {
      _prepareView(tester, const Size(1200, 2400));
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      try {
        await _pumpSection(tester, TargetPlatform.iOS);

        expect(find.text('iOS 凭据提供程序'), findsOneWidget);
        expect(
          find.textContaining('自签、无 Team ID 的版本下，Passkey 系统级注册受限'),
          findsOneWidget,
        );
        expect(find.text('一键复制填充（降级方案）'), findsOneWidget);
        expect(find.textContaining('secureTextEntry'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('窄屏宽度下标题行不发生横向溢出', (tester) async {
      _prepareView(tester, const Size(360, 800));
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      try {
        await _pumpSection(tester, TargetPlatform.android);

        expect(find.text('自动填充与通行密钥'), findsOneWidget);
        expect(tester.takeException(), isNull);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });

  group('AutofillSettingsSection 交互', () {
    testWidgets('点击系统设置按钮触发 onOpenSystemSettings 回调', (tester) async {
      _prepareView(tester, const Size(1200, 2400));
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      var settingsCalls = 0;
      try {
        await _pumpSection(
          tester,
          TargetPlatform.android,
          onOpenSystemSettings: () async {
            settingsCalls++;
          },
        );

        await tester.ensureVisible(find.text('打开系统自动填充设置'));
        await tester.tap(find.text('打开系统自动填充设置'));
        await tester.pump();

        expect(settingsCalls, 1);
        expect(tester.takeException(), isNull);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('同步成功：点击后进入 loading，complete(true) 弹出成功提示', (
      tester,
    ) async {
      _prepareView(tester, const Size(1200, 2400));
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final completer = Completer<bool>();
      try {
        await _pumpSection(
          tester,
          TargetPlatform.android,
          onSyncAutofillData: () => completer.future,
        );

        await tester.ensureVisible(find.text('同步保险库索引到原生层'));
        await tester.tap(find.text('同步保险库索引到原生层'));
        await tester.pump();

        expect(find.byType(CircularProgressIndicator), findsOneWidget);
        expect(find.text('正在同步…'), findsOneWidget);

        completer.complete(true);
        await tester.pump();
        await tester.pump();

        expect(find.text('保险库索引已同步到原生层'), findsOneWidget);
        // 让提示浮层的 2 秒移除定时器跑完，避免遗留 pending Timer。
        await tester.pump(const Duration(seconds: 2));
        expect(tester.takeException(), isNull);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('同步失败：complete(false) 弹出失败提示', (tester) async {
      _prepareView(tester, const Size(1200, 2400));
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      final completer = Completer<bool>();
      try {
        await _pumpSection(
          tester,
          TargetPlatform.android,
          onSyncAutofillData: () => completer.future,
        );

        await tester.ensureVisible(find.text('同步保险库索引到原生层'));
        await tester.tap(find.text('同步保险库索引到原生层'));
        await tester.pump();

        completer.complete(false);
        await tester.pump();
        await tester.pump();

        expect(find.text('同步失败，请重试'), findsOneWidget);
        await tester.pump(const Duration(seconds: 2));
        expect(tester.takeException(), isNull);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets('Auto-Type 开关切换触发 onToggleAutoType 并翻转参数', (
      tester,
    ) async {
      _prepareView(tester, const Size(1200, 2400));
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      final toggled = <bool>[];
      try {
        await _pumpSection(
          tester,
          TargetPlatform.macOS,
          onToggleAutoType: (enabled) async {
            toggled.add(enabled);
          },
          autoTypeEnabled: false,
        );

        final autoTypeSwitch = find.widgetWithText(
          SwitchListTile,
          '启用 Auto-Type 热键',
        );
        await tester.ensureVisible(autoTypeSwitch);
        await tester.tap(autoTypeSwitch);
        await tester.pump();

        expect(toggled, [isTrue]);
        expect(tester.takeException(), isNull);
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });
  });
}
