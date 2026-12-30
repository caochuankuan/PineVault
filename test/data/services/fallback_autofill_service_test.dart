import 'package:flutter_test/flutter_test.dart';
import 'package:pine_vault/data/services/fallback_autofill_service.dart';

class _FakeClipboard {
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
}) {
  final service = FallbackAutofillService(
    clipboardWriter: clipboard.write,
    clipboardReader: clipboard.read,
    cleanupTtl: ttl,
  );
  addTearDown(() {
    // tearDown 取消所有清理定时器并释放状态通知，避免遗留 Timer 拖住测试进程。
    service.dispose();
    clipboard.value = null;
  });
  return service;
}

void main() {
  testWidgets('password is copied and auto-cleared after TTL', (tester) async {
    final clip = _FakeClipboard();
    final service = _buildService(clip);

    await service.copyPassword('p@ss-w0rd');
    expect(clip.value, 'p@ss-w0rd');
    expect(service.status.value.hasActiveCleanup, isTrue);

    await tester.pump(const Duration(seconds: 30));
    // 清理回调是异步的，再泵一帧执行读取与清空。
    await tester.pump();

    expect(clip.value, '');
    expect(service.status.value.hasActiveCleanup, isFalse);
  });

  testWidgets('does not clear clipboard when overwritten by other content', (
    tester,
  ) async {
    final clip = _FakeClipboard();
    final service = _buildService(clip);

    await service.copyPassword('p@ss-w0rd');
    // 用户在别处复制了新内容，覆盖了待清理的密码。
    await clip.write('other-user-copy');

    await tester.pump(const Duration(seconds: 30));
    await tester.pump();

    expect(clip.value, 'other-user-copy');
  });

  testWidgets('totp code is copied and auto-cleared after TTL', (tester) async {
    final clip = _FakeClipboard();
    final service = _buildService(clip);

    await service.copyTotp('246810');
    expect(clip.value, '246810');

    await tester.pump(const Duration(seconds: 30));
    await tester.pump();

    expect(clip.value, '');
  });

  testWidgets('username is copied but not guarded by cleanup timer', (
    tester,
  ) async {
    final clip = _FakeClipboard();
    final service = _buildService(clip);

    await service.copyUsername('  alice@example.com  ');
    expect(clip.value, 'alice@example.com');

    await tester.pump(const Duration(seconds: 30));
    await tester.pump();

    // 账号不属于高敏感信息，超时后仍保留在剪贴板。
    expect(clip.value, 'alice@example.com');
    expect(service.status.value.hasActiveCleanup, isFalse);
  });

  testWidgets('status tracks copied fields and remaining seconds', (
    tester,
  ) async {
    final clip = _FakeClipboard();
    final service = _buildService(clip);

    await service.copyUsername('alice');
    await service.copyPassword('p@ss-w0rd');

    expect(
      service.status.value.copiedFields,
      [FallbackField.username, FallbackField.password],
    );
    expect(service.status.value.guardedField, FallbackField.password);
    expect(service.status.value.remainingSeconds, 30);
    expect(service.status.value.totalSeconds, 30);

    await tester.pump(const Duration(seconds: 1));

    expect(service.status.value.remainingSeconds, 29);

    // 用例结束前显式取消计时，避免框架检测到遗留 Timer。
    service.cancelPendingCleanup();
  });

  testWidgets('custom TTL is honored by cleanup timer', (tester) async {
    final clip = _FakeClipboard();
    final service = _buildService(
      clip,
      ttl: const Duration(seconds: 10),
    );

    await service.copyPassword('p@ss-w0rd');

    // 5 秒时仍未清理。
    await tester.pump(const Duration(seconds: 5));
    expect(clip.value, 'p@ss-w0rd');

    // 10 秒后清空。
    await tester.pump(const Duration(seconds: 5));
    await tester.pump();
    expect(clip.value, '');
  });

  test('returnToSourceApp delegates to injected launcher', () async {
    final launches = <Uri>[];
    final service = FallbackAutofillService(
      launcher: (uri, mode) async {
        launches.add(uri);
        return true;
      },
    );

    final ok = await service.returnToSourceApp(Uri.parse('demo://auth'));

    expect(ok, isTrue);
    expect(launches, [Uri.parse('demo://auth')]);

    final denied = FallbackAutofillService(
      launcher: (uri, mode) async => false,
    );
    expect(
      await denied.returnToSourceApp(Uri.parse('demo://denied')),
      isFalse,
    );
  });

  test('empty secret is not scheduled for cleanup', () async {
    final clip = _FakeClipboard();
    final service = _buildService(clip);

    final result = await service.copyPassword('');

    expect(result.willBeCleared, isFalse);
    expect(service.status.value.hasActiveCleanup, isFalse);
  });
}
