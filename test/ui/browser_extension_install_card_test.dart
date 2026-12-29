import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pine_vault/data/services/browser_extension_installer.dart';
import 'package:pine_vault/ui/features/settings/browser_extension_install_card.dart';

void main() {
  testWidgets('macOS 一键安装卡片：点击后配置完成、展示固定 ID 与连入状态', (tester) async {
    final tempDir = Directory.systemTemp.createTempSync('pv_card_test_');
    addTearDown(() => tempDir.deleteSync(recursive: true));
    final appSupport = '${tempDir.path}/Application Support';
    DateTime? lastActivity;

    final installer = BrowserExtensionInstaller(
      applicationSupportDir: appSupport,
      extensionSourceDirOverride: 'browser-extension',
      processRunner: (executable, args) async => ProcessResult(0, 0, '', ''),
    );

    await tester.runAsync(() async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: BrowserExtensionInstallCard(
              installer: installer,
              onGetLastBridgeActivity: () => lastActivity,
              pollInterval: null,
            ),
          ),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 300));
      await tester.pump();

      expect(find.text('一键安装浏览器插件'), findsOneWidget);
      expect(find.text('一键安装并配置浏览器插件'), findsOneWidget);

      await tester.tap(find.text('一键安装并配置浏览器插件'));
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await tester.pump();

      expect(find.textContaining('ccebdldgdladcjiiieeccbchnodlknai'), findsOneWidget);
      expect(find.text('复制路径'), findsOneWidget);

      // 模拟收到一次 HMAC 鉴权通信后，状态自动刷新为已连入。
      lastActivity = DateTime.now();
      await Future<void>.delayed(const Duration(seconds: 2, milliseconds: 200));
      await tester.pump();
      expect(find.textContaining('扩展已连入'), findsWidgets);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  });
}
