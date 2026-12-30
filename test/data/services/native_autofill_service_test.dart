import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pine_vault/data/services/native_autofill_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late TestDefaultBinaryMessenger messenger;
  late List<MethodCall> bridgeCalls;
  late List<MethodCall> authCalls;

  MethodChannel bridgeChannel() =>
      const MethodChannel(NativeAutofillBridge.channelName);

  const authChannel = MethodChannel('app.pinevault.client/autofill_auth');

  void installBridgeHandler(
    Future<dynamic> Function(MethodCall call)? handler,
  ) {
    messenger.setMockMethodCallHandler(bridgeChannel(), (call) async {
      bridgeCalls.add(call);
      return handler?.call(call);
    });
  }

  void installAuthHandler(
    Future<dynamic> Function(MethodCall call)? handler,
  ) {
    messenger.setMockMethodCallHandler(authChannel, (call) async {
      authCalls.add(call);
      return handler?.call(call);
    });
  }

  setUp(() {
    messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    bridgeCalls = [];
    authCalls = [];
  });

  tearDown(() {
    messenger.setMockMethodCallHandler(bridgeChannel(), null);
    messenger.setMockMethodCallHandler(authChannel, null);
  });

  group('NativeAutofillBridge.syncMinimalIndexToNative', () {
    test('下发方法名与最小索引参数，且不包含密码或私钥字段', () async {
      installBridgeHandler((_) async => null);

      const entries = [
        MinimalIndexEntryPayload(
          id: 'entry-1',
          title: '邮箱',
          username: 'alice@example.com',
          domains: ['mail.example.com', 'example.com'],
          packageNames: ['com.example.mail'],
          hasTotp: true,
          hasPasskey: false,
        ),
        MinimalIndexEntryPayload(id: 'entry-2', title: '银行', username: 'bob'),
      ];

      await NativeAutofillBridge.syncMinimalIndexToNative(entries);

      expect(bridgeCalls, hasLength(1));
      final call = bridgeCalls.single;
      expect(call.method, 'syncMinimalIndexToNative');

      final args = Map<String, dynamic>.from(
        call.arguments as Map<dynamic, dynamic>,
      );
      final list = args['entries'] as List<dynamic>;
      expect(list, hasLength(2));

      final first = Map<String, dynamic>.from(
        list[0] as Map<dynamic, dynamic>,
      );
      expect(first['id'], 'entry-1');
      expect(first['title'], '邮箱');
      expect(first['username'], 'alice@example.com');
      expect(first['domains'], ['mail.example.com', 'example.com']);
      expect(first['packageNames'], ['com.example.mail']);
      expect(first['hasTotp'], isTrue);
      expect(first['hasPasskey'], isFalse);

      final second = Map<String, dynamic>.from(
        list[1] as Map<dynamic, dynamic>,
      );
      expect(second['domains'], isEmpty);
      expect(second['packageNames'], isEmpty);
      expect(second['hasTotp'], isFalse);
      expect(second['hasPasskey'], isFalse);

      // 安全约束：payload 中绝不能出现机密字段。
      for (final raw in list) {
        final map = Map<String, dynamic>.from(raw as Map<dynamic, dynamic>);
        expect(map.containsKey('password'), isFalse);
        expect(map.containsKey('notes'), isFalse);
        expect(map.containsKey('secret'), isFalse);
        expect(map.containsKey('privateKey'), isFalse);
        expect(map.containsKey('totpSecret'), isFalse);
        expect(map.containsKey('private_key'), isFalse);
      }
    });

    test('空列表时仍按约定下发空 entries', () async {
      installBridgeHandler((_) async => null);

      await NativeAutofillBridge.syncMinimalIndexToNative(const []);

      expect(bridgeCalls.single.method, 'syncMinimalIndexToNative');
      final args = Map<String, dynamic>.from(
        bridgeCalls.single.arguments as Map<dynamic, dynamic>,
      );
      expect(args['entries'], isEmpty);
    });
  });

  group('NativeAutofillBridge 密钥存储', () {
    test('storeDeviceProtectedVaultKey 下发方法名与密钥参数', () async {
      installBridgeHandler((_) async => null);

      await NativeAutofillBridge.storeDeviceProtectedVaultKey('device-key-abc');

      expect(bridgeCalls.single.method, 'storeDeviceProtectedVaultKey');
      expect(
        bridgeCalls.single.arguments,
        {'key': 'device-key-abc'},
      );
    });

    test('clearNativeVaultKey 下发方法名且无参数', () async {
      installBridgeHandler((_) async => null);

      await NativeAutofillBridge.clearNativeVaultKey();

      expect(bridgeCalls.single.method, 'clearNativeVaultKey');
      expect(bridgeCalls.single.arguments, isNull);
    });
  });

  group('NativeAutofillBridge.getNativeAutofillStatus', () {
    test('解析平台返回的聚合状态', () async {
      installBridgeHandler((_) async => {
        'credentialProviderEnabled': true,
        'autofillEnabled': false,
        'appGroupAvailable': true,
        'fallbackNeeded': false,
      });

      final status = await NativeAutofillBridge.getNativeAutofillStatus();

      expect(bridgeCalls.single.method, 'getNativeAutofillStatus');
      expect(status.credentialProviderEnabled, isTrue);
      expect(status.autofillEnabled, isFalse);
      expect(status.appGroupAvailable, isTrue);
      expect(status.fallbackNeeded, isFalse);
      expect(status.unavailable, isFalse);
    });

    test('平台返回空 Map 时全部默认为 false', () async {
      installBridgeHandler((_) async => <String, dynamic>{});

      final status = await NativeAutofillBridge.getNativeAutofillStatus();

      expect(status.credentialProviderEnabled, isFalse);
      expect(status.autofillEnabled, isFalse);
      expect(status.appGroupAvailable, isFalse);
      expect(status.fallbackNeeded, isFalse);
      expect(status.unavailable, isTrue);
    });
  });

  group('NativeAutofillBridge 其余桥接方法', () {
    test('openAutoFillSystemSettings 下发方法名', () async {
      installBridgeHandler((_) async => null);

      await NativeAutofillBridge.openAutoFillSystemSettings();

      expect(bridgeCalls.single.method, 'openAutoFillSystemSettings');
      expect(bridgeCalls.single.arguments, isNull);
    });

    test('triggerMacAutoType 下发方法名与 entryId', () async {
      installBridgeHandler((_) async => null);

      await NativeAutofillBridge.triggerMacAutoType('entry-99');

      expect(bridgeCalls.single.method, 'triggerMacAutoType');
      expect(bridgeCalls.single.arguments, {'entryId': 'entry-99'});
    });

    test('syncPasskeyCredentialsToPlatform 下发凭据列表', () async {
      installBridgeHandler((_) async => null);

      const credentials = [
        {
          'rpId': 'example.com',
          'credentialId': 'base64-id-1',
        },
        {
          'rpId': 'bank.example.com',
          'credentialId': 'base64-id-2',
        },
      ];

      await NativeAutofillBridge.syncPasskeyCredentialsToPlatform(credentials);

      expect(bridgeCalls.single.method, 'syncPasskeyCredentialsToPlatform');
      final args = Map<String, dynamic>.from(
        bridgeCalls.single.arguments as Map<dynamic, dynamic>,
      );
      expect(args['credentials'], credentials);
    });
  });

  group('错误处理', () {
    test('平台抛出 PlatformException 时向上抛出', () async {
      installBridgeHandler((_) async => throw PlatformException(
            code: 'native_error',
            message: 'bridge unavailable',
          ));

      expect(
        () => NativeAutofillBridge.storeDeviceProtectedVaultKey('k'),
        throwsA(isA<PlatformException>()),
      );
      expect(bridgeCalls.single.method, 'storeDeviceProtectedVaultKey');
    });

    test('状态查询平台异常时不吞掉错误', () async {
      installBridgeHandler((_) async => throw PlatformException(
            code: 'status_error',
          ));

      expect(
        NativeAutofillBridge.getNativeAutofillStatus(),
        throwsA(isA<PlatformException>()),
      );
    });
  });

  group('现有 API 回归', () {
    test('NativeAutofillAuth.request 解析原生保存请求', () async {
      installAuthHandler((_) async => {
        'mode': 'save',
        'packageNames': ['com.example.app'],
        'webDomains': ['app.example.com'],
        'saveTitle': '示例',
        'saveUsername': 'u1',
        'savePassword': 'p1',
        'saveUrl': 'https://app.example.com',
      });

      final request = await NativeAutofillAuth.request();

      expect(authCalls.single.method, 'request');
      expect(request.isSaveRequest, isTrue);
      expect(request.packageNames, ['com.example.app']);
      expect(request.webDomains, ['app.example.com']);
      expect(request.saveTitle, '示例');
      expect(request.saveUsername, 'u1');
      expect(request.savePassword, 'p1');
      expect(request.saveUrl, 'https://app.example.com');
    });

    test('NativeAutofillAuth.complete 下发标签/用户名/密码', () async {
      installAuthHandler((_) async => null);

      await NativeAutofillAuth.complete(
        label: '标签',
        username: 'u1',
        password: 'p1',
      );

      expect(authCalls.single.method, 'complete');
      expect(authCalls.single.arguments, {
        'label': '标签',
        'username': 'u1',
        'password': 'p1',
      });
    });
  });
}
