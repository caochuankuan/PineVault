import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

/// Windows 全局 Auto-Type / TOTP 热键持久化配置。
///
/// 与主密码库无关的非敏感偏好，保存为 %APPDATA%\PineVault\autotype_hotkeys.json，
/// 供设置页录入展示与启动时自动恢复全局热键使用。
class WinAutoTypeHotkeySettings {
  const WinAutoTypeHotkeySettings({
    this.mainModifiers = 0x0003, // MOD_CONTROL | MOD_ALT
    this.mainVirtualKey = 0x41, // 'A'
    this.mainEnabled = false,
    this.totpModifiers = 0x0003,
    this.totpVirtualKey = 0x54, // 'T'
    this.totpEnabled = false,
  });

  final int mainModifiers;
  final int mainVirtualKey;
  final bool mainEnabled;
  final int totpModifiers;
  final int totpVirtualKey;
  final bool totpEnabled;

  WinAutoTypeHotkeySettings copyWith({
    int? mainModifiers,
    int? mainVirtualKey,
    bool? mainEnabled,
    int? totpModifiers,
    int? totpVirtualKey,
    bool? totpEnabled,
  }) {
    return WinAutoTypeHotkeySettings(
      mainModifiers: mainModifiers ?? this.mainModifiers,
      mainVirtualKey: mainVirtualKey ?? this.mainVirtualKey,
      mainEnabled: mainEnabled ?? this.mainEnabled,
      totpModifiers: totpModifiers ?? this.totpModifiers,
      totpVirtualKey: totpVirtualKey ?? this.totpVirtualKey,
      totpEnabled: totpEnabled ?? this.totpEnabled,
    );
  }

  Map<String, dynamic> toJson() => {
        'mainModifiers': mainModifiers,
        'mainVirtualKey': mainVirtualKey,
        'mainEnabled': mainEnabled,
        'totpModifiers': totpModifiers,
        'totpVirtualKey': totpVirtualKey,
        'totpEnabled': totpEnabled,
      };

  factory WinAutoTypeHotkeySettings.fromJson(Map<String, dynamic> json) {
    int readInt(String k, int fallback) {
      final v = json[k];
      return v is int ? v : fallback;
    }

    bool readBool(String k) => json[k] == true;

    return WinAutoTypeHotkeySettings(
      mainModifiers: readInt('mainModifiers', 0x0003),
      mainVirtualKey: readInt('mainVirtualKey', 0x41),
      mainEnabled: readBool('mainEnabled'),
      totpModifiers: readInt('totpModifiers', 0x0003),
      totpVirtualKey: readInt('totpVirtualKey', 0x54),
      totpEnabled: readBool('totpEnabled'),
    );
  }
}

class WinAutoTypeHotkeyStore {
  WinAutoTypeHotkeyStore(this.file);

  factory WinAutoTypeHotkeyStore.forTokenPath(String tokenPath) {
    final normalized = tokenPath.replaceAll('\\', '/');
    final idx = normalized.lastIndexOf('/');
    final dir = idx > 0 ? normalized.substring(0, idx) : '.';
    return WinAutoTypeHotkeyStore(File('$dir/autotype_hotkeys.json'));
  }

  final File file;

  WinAutoTypeHotkeySettings read() {
    try {
      if (!file.existsSync()) return const WinAutoTypeHotkeySettings();
      final decoded = jsonDecode(file.readAsStringSync(encoding: utf8));
      if (decoded is Map<String, dynamic>) {
        return WinAutoTypeHotkeySettings.fromJson(decoded);
      }
      if (decoded is Map) {
        return WinAutoTypeHotkeySettings.fromJson(
          decoded.map((k, v) => MapEntry(k.toString(), v)),
        );
      }
    } catch (_) {
      // 文件损坏时回落默认快捷键，不让设置页打不开。
    }
    return const WinAutoTypeHotkeySettings();
  }

  Future<void> write(WinAutoTypeHotkeySettings settings) async {
    await file.parent.create(recursive: true);
    await file.writeAsString(
      const JsonEncoder.withIndent('  ').convert(settings.toJson()),
      encoding: utf8,
      flush: true,
    );
  }

  static String displayFor(int modifiers, int virtualKey) {
    final parts = <String>[];
    if (modifiers & 0x0002 != 0) parts.add('Ctrl');
    if (modifiers & 0x0001 != 0) parts.add('Alt');
    if (modifiers & 0x0004 != 0) parts.add('Shift');
    if (modifiers & 0x0008 != 0) parts.add('Win');
    parts.add(keyLabel(virtualKey));
    return parts.join(' + ');
  }

  static String keyLabel(int vk) {
    if (vk >= 0x41 && vk <= 0x5A) return String.fromCharCode(vk);
    if (vk >= 0x30 && vk <= 0x39) return String.fromCharCode(vk);
    if (vk >= 0x70 && vk <= 0x87) return 'F${vk - 0x6F}';
    switch (vk) {
      case 0x20:
        return 'Space';
      case 0x0D:
        return 'Enter';
      case 0x09:
        return 'Tab';
      case 0x24:
        return 'Home';
      case 0x23:
        return 'End';
      case 0x21:
        return 'PageUp';
      case 0x22:
        return 'PageDown';
      case 0x2D:
        return 'Insert';
      case 0x2E:
        return 'Delete';
      case 0xBA:
        return ';';
      case 0xBB:
        return '=';
      case 0xBC:
        return ',';
      case 0xBD:
        return '-';
      case 0xBE:
        return '.';
      case 0xBF:
        return '/';
      case 0xC0:
        return '`';
      case 0xDB:
        return '[';
      case 0xDC:
        return '\\';
      case 0xDD:
        return ']';
      case 0xDE:
        return "'";
    }
    return '0x${vk.toRadixString(16).toUpperCase()}';
  }

  /// 将 Flutter 逻辑键映射为 Win32 Virtual-Key Code；不支持的键返回 null。
  static int? virtualKeyForLogical(LogicalKeyboardKey key) {
    const letters = [
      LogicalKeyboardKey.keyA, LogicalKeyboardKey.keyB, LogicalKeyboardKey.keyC,
      LogicalKeyboardKey.keyD, LogicalKeyboardKey.keyE, LogicalKeyboardKey.keyF,
      LogicalKeyboardKey.keyG, LogicalKeyboardKey.keyH, LogicalKeyboardKey.keyI,
      LogicalKeyboardKey.keyJ, LogicalKeyboardKey.keyK, LogicalKeyboardKey.keyL,
      LogicalKeyboardKey.keyM, LogicalKeyboardKey.keyN, LogicalKeyboardKey.keyO,
      LogicalKeyboardKey.keyP, LogicalKeyboardKey.keyQ, LogicalKeyboardKey.keyR,
      LogicalKeyboardKey.keyS, LogicalKeyboardKey.keyT, LogicalKeyboardKey.keyU,
      LogicalKeyboardKey.keyV, LogicalKeyboardKey.keyW, LogicalKeyboardKey.keyX,
      LogicalKeyboardKey.keyY, LogicalKeyboardKey.keyZ,
    ];
    final li = letters.indexOf(key);
    if (li >= 0) return 0x41 + li;

    const digits = [
      LogicalKeyboardKey.digit0, LogicalKeyboardKey.digit1,
      LogicalKeyboardKey.digit2, LogicalKeyboardKey.digit3,
      LogicalKeyboardKey.digit4, LogicalKeyboardKey.digit5,
      LogicalKeyboardKey.digit6, LogicalKeyboardKey.digit7,
      LogicalKeyboardKey.digit8, LogicalKeyboardKey.digit9,
    ];
    final di = digits.indexOf(key);
    if (di >= 0) return 0x30 + di;

    const fkeys = [
      LogicalKeyboardKey.f1, LogicalKeyboardKey.f2, LogicalKeyboardKey.f3,
      LogicalKeyboardKey.f4, LogicalKeyboardKey.f5, LogicalKeyboardKey.f6,
      LogicalKeyboardKey.f7, LogicalKeyboardKey.f8, LogicalKeyboardKey.f9,
      LogicalKeyboardKey.f10, LogicalKeyboardKey.f11, LogicalKeyboardKey.f12,
    ];
    final fi = fkeys.indexOf(key);
    if (fi >= 0) return 0x70 + fi;
    final map = <LogicalKeyboardKey, int>{
      LogicalKeyboardKey.space: 0x20,
      LogicalKeyboardKey.enter: 0x0D,
      LogicalKeyboardKey.numpadEnter: 0x0D,
      LogicalKeyboardKey.tab: 0x09,
      LogicalKeyboardKey.home: 0x24,
      LogicalKeyboardKey.end: 0x23,
      LogicalKeyboardKey.pageUp: 0x21,
      LogicalKeyboardKey.pageDown: 0x22,
      LogicalKeyboardKey.insert: 0x2D,
      LogicalKeyboardKey.delete: 0x2E,
      LogicalKeyboardKey.semicolon: 0xBA,
      LogicalKeyboardKey.equal: 0xBB,
      LogicalKeyboardKey.comma: 0xBC,
      LogicalKeyboardKey.minus: 0xBD,
      LogicalKeyboardKey.period: 0xBE,
      LogicalKeyboardKey.slash: 0xBF,
      LogicalKeyboardKey.backquote: 0xC0,
      LogicalKeyboardKey.bracketLeft: 0xDB,
      LogicalKeyboardKey.backslash: 0xDC,
      LogicalKeyboardKey.bracketRight: 0xDD,
      LogicalKeyboardKey.quote: 0xDE,
    };
    return map[key];
  }
}
