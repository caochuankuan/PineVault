import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pine_vault/data/services/fallback_autofill_service.dart';
import 'package:pine_vault/ui/features/autofill/fallback_autofill_sheet.dart';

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
  List<Uri>? launches,
}) {
  final service = FallbackAutofillService(
    clipboardWriter: clipboard.write,
    clipboardReader: clipboard.read,
    launcher: (uri, mode) async {
      launches?.add(uri);
      return true;
    },
    cleanupTtl: ttl,
  );
  addTearDown(service.dispose);
  return service;
}

Widget _buildSheet(
  FallbackAutofillService service, {
  String username = 'alice@example.com',
  String password = 'p@ss-w0rd',
  String totpCode = '246810',
  Uri? sourceScheme,
}) {
  return MaterialApp(
    home: Scaffold(
      body: SingleChildScrollView(
        child: FallbackAutofillSheet(
          title: '一键复制填充（降级方案）',
          username: username,
          password: password,
          totpCode: totpCode,
          sourceScheme: sourceScheme,
          service: service,
        ),
      ),
    ),
  );
}

Future<void> _openViaShow(
  WidgetTester tester,
  FallbackAutofillService service, {
  String password = 'p@ss-w0rd',
  Uri? sourceScheme,
}) async {
  late BuildContext captured;
  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) {
          captured = context;
          return const SizedBox();
        },
      ),
    ),
  );
  await tester.pump();
  // show() 的 Future 直到路由关闭才完成，这里不 await，避免测试主体被挂起。
  unawaited(
    FallbackAutofillSheet.show(
      captured,
      title: '测试面板',
      password: password,
      sourceScheme: sourceScheme,
      service: service,
    ),
  );
  await tester.pump();
  await tester.pump();
}

void main() {
  testWidgets('渲染账号 / 密码 / 验证码条目与初始状态卡片', (tester) async {
    final clip = _FakeClipboard();
    final service = _buildService(clip);

    await tester.pumpWidget(_buildSheet(service));
    await tester.pump();

    expect(find.text('手动填充'), findsOneWidget);
    expect(find.text('复制账号'), findsOneWidget);
    expect(find.text('复制密码'), findsOneWidget);
    expect(find.text('复制动态验证码'), findsOneWidget);
    expect(find.text('尚未复制任何字段'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('点击复制密码：写入剪贴板、提示已复制并启动清理计时', (
    tester,
  ) async {
    final clip = _FakeClipboard();
    final service = _buildService(clip);

    await tester.pumpWidget(_buildSheet(service));
    await tester.pump();

    await tester.tap(find.text('复制密码'));
    await tester.pump();
    await tester.pump();

    expect(clip.value, 'p@ss-w0rd');
    expect(find.text('密码已复制，稍后自动清空'), findsOneWidget);
    expect(find.text('已复制：密码'), findsOneWidget);
    expect(service.status.value.hasActiveCleanup, isTrue);
    expect(service.status.value.remainingSeconds, 30);

    await tester.pump(const Duration(seconds: 2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('点击复制账号：写入剪贴板，账号不挂定时清理', (tester) async {
    final clip = _FakeClipboard();
    final service = _buildService(clip);

    await tester.pumpWidget(_buildSheet(service));
    await tester.pump();

    await tester.tap(find.text('复制账号'));
    await tester.pump();
    await tester.pump();

    expect(clip.value, 'alice@example.com');
    expect(find.text('账号已复制'), findsOneWidget);

    await tester.pump(const Duration(seconds: 30));
    await tester.pump();

    expect(clip.value, 'alice@example.com');
    expect(service.status.value.hasActiveCleanup, isFalse);

    await tester.pump(const Duration(seconds: 2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('面板未关闭时，默认 30 秒 TTL 到期后清空剪贴板', (tester) async {
    final clip = _FakeClipboard();
    final service = _buildService(clip);

    await tester.pumpWidget(_buildSheet(service));
    await tester.pump();

    await tester.tap(find.text('复制密码'));
    await tester.pump();

    await tester.pump(const Duration(seconds: 30));
    // 清理回调是异步的，再泵一帧执行读取与清空。
    await tester.pump();

    expect(clip.value, '');
    expect(clip.writes.last, '');
    expect(service.status.value.hasActiveCleanup, isFalse);

    await tester.pump(const Duration(seconds: 2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('清理只清自己写入的秘密：被其他内容覆盖后保留新内容', (
    tester,
  ) async {
    final clip = _FakeClipboard();
    final service = _buildService(clip);

    await tester.pumpWidget(_buildSheet(service));
    await tester.pump();

    await tester.tap(find.text('复制密码'));
    await tester.pump();

    // 用户在别处复制了新内容，覆盖待清理的密码。
    await clip.write('other-user-copy');

    await tester.pump(const Duration(seconds: 30));
    await tester.pump();

    expect(clip.value, 'other-user-copy');

    await tester.pump(const Duration(seconds: 2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('关闭面板后取消待执行计时器，推进时钟不再触发清空回调', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(800, 1200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final clip = _FakeClipboard();
    final service = _buildService(clip);
    late BuildContext captured;

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) {
              captured = context;
              return const SizedBox();
            },
          ),
        ),
      ),
    );
    await tester.pump();

    // 以普通路由推入面板，Navigator.pop 可正常退场并触发 State.dispose。
    Navigator.of(captured).push(
      MaterialPageRoute<void>(
        builder: (_) => FallbackAutofillSheet(
          title: '测试面板',
          password: 'p@ss-w0rd',
          service: service,
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    await tester.ensureVisible(find.text('复制密码'));
    await tester.tap(find.text('复制密码'));
    await tester.pump();
    await tester.pump();
    // 提示浮层 2 秒定时器跑完，避免遗留 pending Timer。
    await tester.pump(const Duration(seconds: 2));

    // 关闭面板：确认关闭按钮存在后通过 Navigator.pop 退场，等待路由退场动画结束。
    expect(find.byIcon(Icons.close), findsOneWidget);
    Navigator.of(captured).pop();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));

    expect(find.text('手动填充'), findsNothing);

    // 推进超过 30 秒 TTL 的假时钟：计时器已在 dispose 取消，不应触发清空。
    await tester.pump(const Duration(seconds: 35));
    await tester.pump();

    expect(clip.value, 'p@ss-w0rd');
    expect(service.status.value.hasActiveCleanup, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets('返回来源 App 走注入的 launcher，并弹出提示', (tester) async {
    final clip = _FakeClipboard();
    final launches = <Uri>[];
    final service = _buildService(clip, launches: launches);

    await tester.pumpWidget(
      _buildSheet(service, sourceScheme: Uri.parse('demo://auth')),
    );
    await tester.pump();

    expect(find.text('返回来源 App'), findsOneWidget);
    await tester.tap(find.text('返回来源 App'));
    await tester.pump();
    await tester.pump();

    expect(launches, [Uri.parse('demo://auth')]);
    expect(find.text('正在返回来源 App'), findsOneWidget);

    await tester.pump(const Duration(seconds: 2));
    expect(tester.takeException(), isNull);
  });

  testWidgets('静态 show 在窄屏以底部 Sheet 弹出', (tester) async {
    tester.view.physicalSize = const Size(400, 800);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final clip = _FakeClipboard();
    final service = _buildService(clip);

    await _openViaShow(tester, service);

    expect(find.text('手动填充'), findsOneWidget);
    expect(
      find.ancestor(of: find.text('手动填充'), matching: find.byType(Dialog)),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('静态 show 在宽屏以 Dialog 弹出', (tester) async {
    tester.view.physicalSize = const Size(800, 600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final clip = _FakeClipboard();
    final service = _buildService(clip);

    await _openViaShow(tester, service);

    expect(find.text('手动填充'), findsOneWidget);
    expect(
      find.ancestor(of: find.text('手动填充'), matching: find.byType(Dialog)),
      findsOneWidget,
    );
    expect(tester.takeException(), isNull);
  });
}
