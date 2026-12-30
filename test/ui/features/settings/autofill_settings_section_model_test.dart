import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pine_vault/ui/features/settings/autofill_settings_section.dart';

void main() {
  group('resolveAutofillKind', () {
    test('识别 Android 平台', () {
      expect(
        resolveAutofillKind(TargetPlatform.android, isWeb: false),
        AutofillPlatformKind.android,
      );
    });

    test('识别 iOS 平台', () {
      expect(
        resolveAutofillKind(TargetPlatform.iOS, isWeb: false),
        AutofillPlatformKind.iOS,
      );
    });

    test('识别 macOS 平台', () {
      expect(
        resolveAutofillKind(TargetPlatform.macOS, isWeb: false),
        AutofillPlatformKind.macOS,
      );
    });

    test('识别 Windows 平台', () {
      expect(
        resolveAutofillKind(TargetPlatform.windows, isWeb: false),
        AutofillPlatformKind.windows,
      );
    });

    test('Web 环境优先于原生平台判定', () {
      expect(
        resolveAutofillKind(TargetPlatform.android, isWeb: true),
        AutofillPlatformKind.web,
      );
    });

  });

  group('clipboardCleanupLabel', () {
    test('30 秒默认清理时长显示为「30 秒」', () {
      expect(
        clipboardCleanupLabel(const Duration(seconds: 30)),
        '30 秒',
      );
    });

    test('0 秒清理时长显示为「立即清空」', () {
      expect(
        clipboardCleanupLabel(Duration.zero),
        '立即清空',
      );
    });

  });

  group('autoTypeHotKeyLabel', () {
    test('macOS 热键为 Ctrl + Option + A', () {
      expect(
        autoTypeHotKeyLabel(AutofillPlatformKind.macOS),
        'Ctrl + Option + A',
      );
    });

    test('Windows 热键为 Ctrl + Alt + A', () {
      expect(
        autoTypeHotKeyLabel(AutofillPlatformKind.windows),
        'Ctrl + Alt + A',
      );
    });

    test('非桌面平台热键返回占位符「—」', () {
      expect(autoTypeHotKeyLabel(AutofillPlatformKind.android), '—');
      expect(autoTypeHotKeyLabel(AutofillPlatformKind.web), '—');
      expect(autoTypeHotKeyLabel(AutofillPlatformKind.other), '—');
    });
  });

  group('Passkey 自签限制判断', () {
    test('自签时 Passkey 系统级注册受限', () {
      expect(isPasskeyRestrictedForSelfSigned(true), isTrue);
    });

  });

  group('autoTypeTemplate', () {
    test('模板占位符顺序为 账号 → Tab → 密码 → 回车', () {
      expect(autoTypeTemplate, '{USERNAME}{TAB}{PASSWORD}{ENTER}');
    });
  });
}
