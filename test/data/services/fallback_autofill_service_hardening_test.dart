import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pine_vault/data/services/fallback_autofill_service.dart';

class _FakeClipboard {
  _FakeClipboard({this.value});

  String? value;
  final List<String> writes = <String>[];

  Future<void> write(String text) async {
    value = text;
    writes.add(text);
  }

  Future<String?> read() async => value;
}

FallbackAutofillService _buildService(
  _FakeClipboard clipboard, {
  Duration ttl = const Duration(seconds: 30),
  List<Uri>? launches,
}) {
  final service = FallbackAutofillService(
    clipboardWriter: clipboard.write,
    clipboardReader: clipboard.read,
    launcher: launches == null
        ? null
        : (uri, mode) async {
            launches.add(uri);
            return true;
          },
    cleanupTtl: ttl,
  );
  addTearDown(() {
    service.dispose();
    clipboard.value = null;
  });
  return service;
}

void main() {
  testWidgets('empty secret does not overwrite non-empty clipboard, no timer',
      (tester) async {
    final clip = _FakeClipboard(value: 'existing-user-copy');
    final service = _buildService(clip);

    final result = await service.copyPassword('');

    expect(clip.value, 'existing-user-copy');
    expect(clip.writes, isNot(contains('')));
    expect(result.willBeCleared, isFalse);
    expect(service.status.value.hasActiveCleanup, isFalse);

    // 纯空白字符串同样视为空秘密：不写入、不挂计时。
    final clip2 = _FakeClipboard(value: 'keep-me');
    final service2 = _buildService(clip2);
    final result2 = await service2.copyTotp('   ');

    expect(clip2.value, 'keep-me');
    expect(clip2.writes, isNot(contains('')));
    expect(result2.willBeCleared, isFalse);
    expect(service2.status.value.hasActiveCleanup, isFalse);
  });

  testWidgets('same field: re-copy B replaces A timer, A expiry does not clear B',
      (tester) async {
    final clip = _FakeClipboard();
    final service = _buildService(clip, ttl: const Duration(seconds: 10));

    await service.copyPassword('secret-A');
    expect(clip.value, 'secret-A');

    // 第 6 秒连续复制秘密 B，A 的旧 Timer 被 dispose。
    await tester.pump(const Duration(seconds: 6));
    await service.copyPassword('secret-B');
    expect(clip.value, 'secret-B');

    // 走到 A 的原 TTL（第 12 秒）：旧 A 回调已被取消，不能把 B 清掉。
    await tester.pump(const Duration(seconds: 6));
    expect(clip.value, 'secret-B');

    // B 到期后才清空。
    await tester.pump(const Duration(seconds: 4));
    await tester.pump();
    expect(clip.value, '');
  });

  testWidgets('cross-field: two active timers are independent, own secret only',
      (tester) async {
    final clip = _FakeClipboard();
    final service = _buildService(clip, ttl: const Duration(seconds: 10));

    await service.copyPassword('pw-secret');
    await service.copyTotp(
      'otp-secret',
      ttl: const Duration(seconds: 5),
    );

    // 第 5 秒：totp 到期，剪贴板仍是 otp-secret，清成空串；密码计时不受影响。
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(clip.value, '');

    // 恢复密码文本，第 10 秒密码 Timer 独立到期并清掉自己的秘密。
    await clip.write('pw-secret');
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(clip.value, '');
    expect(service.status.value.hasActiveCleanup, isFalse);
  });

  testWidgets('manual clipboard overwrite is not cleared by timer',
      (tester) async {
    final clip = _FakeClipboard();
    final service = _buildService(clip, ttl: const Duration(seconds: 10));

    await service.copyPassword('p@ss-w0rd');
    // 用户在别处复制了新内容，覆盖了待清理的密码。
    await clip.write('other-user-copy');

    await tester.pump(const Duration(seconds: 10));
    await tester.pump();

    expect(clip.value, 'other-user-copy');
  });

  testWidgets('dispose: pending timers and in-flight callbacks stay silent',
      (tester) async {
    final clip = _FakeClipboard();
    final completer = Completer<String?>();
    final service = FallbackAutofillService(
      clipboardWriter: clip.write,
      clipboardReader: () => completer.future,
      cleanupTtl: const Duration(seconds: 1),
    );
    addTearDown(service.dispose);

    await service.copyPassword('secret');
    // Timer 到期，清理回调挂起在读取剪贴板的 await 上。
    await tester.pump(const Duration(seconds: 1));

    // dispose 幂等：二次调用安全。
    service.dispose();
    service.dispose();

    // dispose 后再调公开复制方法：安全返回，不写剪贴板、不碰状态。
    final result = await service.copyPassword('after-dispose');
    expect(result.willBeCleared, isFalse);
    expect(clip.writes, ['secret']);

    // 在途异步回调恢复：disposed 后不得再写剪贴板。
    completer.complete('secret');
    await tester.pump();
    await tester.pump();
    expect(clip.writes, ['secret']);
  });

  testWidgets('disposed service rejects returnToSourceApp without launcher',
      (tester) async {
    final launches = <Uri>[];
    final service = FallbackAutofillService(
      launcher: (uri, mode) async {
        launches.add(uri);
        return true;
      },
    );
    service.dispose();

    final opened = await service.returnToSourceApp(Uri.parse('demo://auth'));

    expect(opened, isFalse);
    expect(launches, isEmpty);
  });

  testWidgets('returnToSourceApp blocks web/dangerous schemes and bare domains',
      (tester) async {
    const rejected = <String>[
      'https://evil.com',
      'http://example.com',
      'javascript:alert(1)',
      'data:text/html,<h1>x</h1>',
      'file:///etc/passwd',
      'vbscript:msgbox(1)',
      'about:blank',
      'intent://x',
      'android-app://com.example.app',
      'github.com',
      'com.example.app',
    ];

    for (final raw in rejected) {
      final launches = <Uri>[];
      final service = FallbackAutofillService(
        launcher: (uri, mode) async {
          launches.add(uri);
          return true;
        },
      );
      addTearDown(service.dispose);

      final opened = await service.returnToSourceApp(Uri.parse(raw));

      expect(opened, isFalse, reason: '应拒绝 $raw');
      expect(launches, isEmpty, reason: '不得为 $raw 发起 launch');
    }
  });

  testWidgets('valid custom scheme reaches launcher; failure/exception safe',
      (tester) async {
    final launches = <Uri>[];
    final service = FallbackAutofillService(
      launcher: (uri, mode) async {
        launches.add(uri);
        return true;
      },
    );
    addTearDown(service.dispose);

    final opened = await service.returnToSourceApp(
      Uri.parse('demo://auth/callback?token=abc'),
    );

    expect(opened, isTrue);
    expect(launches, [Uri.parse('demo://auth/callback?token=abc')]);

    final denied = FallbackAutofillService(
      launcher: (uri, mode) async => false,
    );
    addTearDown(denied.dispose);
    expect(
      await denied.returnToSourceApp(Uri.parse('demo://denied')),
      isFalse,
    );

    final throwing = FallbackAutofillService(
      launcher: (uri, mode) async => throw Exception('boom'),
    );
    addTearDown(throwing.dispose);
    expect(
      await throwing.returnToSourceApp(Uri.parse('demo://throw')),
      isFalse,
    );
  });

  testWidgets('real Clipboard channel: write and clear through mocked platform',
      (tester) async {
    String? mockClip;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      switch (call.method) {
        case 'Clipboard.setData':
          mockClip = call.arguments['text'] as String?;
          return null;
        case 'Clipboard.getData':
          return {'text': mockClip};
      }
      return null;
    });

    final service = FallbackAutofillService(
      cleanupTtl: const Duration(seconds: 10),
    );
    addTearDown(() {
      service.dispose();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, null);
    });

    await service.copyPassword('channel-secret');
    expect(mockClip, 'channel-secret');

    await tester.pump(const Duration(seconds: 10));
    await tester.pump();
    expect(mockClip, '');
  });
}
