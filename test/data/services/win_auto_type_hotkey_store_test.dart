import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pine_vault/data/services/autofill_runtime_coordinator.dart';
import 'package:pine_vault/data/services/native_autofill_service.dart';
import 'package:pine_vault/data/services/win_auto_type_hotkey_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('默认热键参数与 display 格式化正确', () {
    const s = WinAutoTypeHotkeySettings();
    expect(s.mainModifiers, 0x0003);
    expect(s.mainVirtualKey, 0x41);
    expect(s.totpModifiers, 0x0003);
    expect(s.totpVirtualKey, 0x54);
    expect(WinAutoTypeHotkeyStore.displayFor(0x0003, 0x41), 'Ctrl + Alt + A');
    expect(WinAutoTypeHotkeyStore.displayFor(0x0003, 0x54), 'Ctrl + Alt + T');
    expect(WinAutoTypeHotkeyStore.displayFor(0x0006, 0x72), 'Ctrl + Shift + F3');
  });

  test('Store 写入与读取保持用户自定义参数与开关状态', () async {
    final tmp = Directory.systemTemp.createTempSync('pv_hotkey_store_');
    try {
      final store = WinAutoTypeHotkeyStore(File('${tmp.path}/autotype_hotkeys.json'));
      await store.write(const WinAutoTypeHotkeySettings(
        mainModifiers: 0x0006,
        mainVirtualKey: 0x57, // W
        mainEnabled: true,
        totpModifiers: 0x0003,
        totpVirtualKey: 0x54,
        totpEnabled: true,
      ));
      final read = store.read();
      expect(read.mainModifiers, 0x0006);
      expect(read.mainVirtualKey, 0x57);
      expect(read.mainEnabled, isTrue);
      expect(read.totpEnabled, isTrue);
      expect(WinAutoTypeHotkeyStore.displayFor(read.mainModifiers, read.mainVirtualKey),
          'Ctrl + Shift + W');
    } finally {
      tmp.deleteSync(recursive: true);
    }
  });

  test('coordinator Windows toggleAutoType 传真实键值且开关失败回滚', () async {
    final calls = <MethodCall>[];
    var failNext = false;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
      const MethodChannel(NativeAutofillBridge.channelName),
      (call) async {
        calls.add(call);
        if (call.method == 'registerHotkey') {
          if (failNext) {
            return {'ok': false, 'message': 'hotkey already registered'};
          }
          return {'ok': true};
        }
        if (call.method == 'unregisterHotkey') return {'ok': true};
        return null;
      },
    );

    final cleanupFile = File('autotype_hotkeys.json');
    AutofillRuntimeCoordinator? coordToDispose;
    final cleanupDir = Directory('PineVault');
    try {
      final coord = AutofillRuntimeCoordinator(
        lookupItems: () => const [],
        isUnlocked: () => true,
        platform: TargetPlatform.windows,
      );
      coordToDispose = coord;
      await coord.start();
      await Future<void>.delayed(Duration.zero);
      calls.clear();
      expect(await coord.toggleAutoType(true), isTrue);
      final regCall = calls.lastWhere((c) => c.method == 'registerHotkey');
      expect(regCall.arguments['modifiers'], isNot(0));
      expect(regCall.arguments['virtualKey'], isNot(0));

      expect(await coord.toggleAutoType(false), isFalse);
      expect(coord.autoTypeEnabled, isFalse);

      failNext = true;
      try {
        await coord.toggleAutoType(true);
        fail('expected StateError');
      } on StateError catch (e) {
        expect(e.message, contains('hotkey already registered'));
      }
      expect(coord.autoTypeEnabled, isFalse);
    } finally {
      // ignore: no_leading_underscores_for_local_identifiers
      if (coordToDispose != null) coordToDispose!.dispose();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel(NativeAutofillBridge.channelName),
        null,
      );
      if (cleanupFile.existsSync()) cleanupFile.deleteSync();
      if (cleanupDir.existsSync()) cleanupDir.deleteSync(recursive: true);

    }
  });
}
