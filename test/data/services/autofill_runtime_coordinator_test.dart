import 'package:flutter_test/flutter_test.dart';
import 'package:pine_vault/data/services/autofill_runtime_coordinator.dart';
import 'package:pine_vault/domain/models/passkey_credential.dart';
import 'package:pine_vault/domain/models/totp_config.dart';
import 'package:pine_vault/domain/models/vault_item.dart';

VaultItem _login({
  String id = 'item-1',
  String title = 'GitHub',
  String username = 'octocat',
  String password = 'gh-pa-123',
  List<String> urls = const ['https://github.com'],
  bool favorite = false,
  TotpConfig? totp,
  List<PasskeyCredential> passkeys = const [],
  DateTime? updatedAt,
}) {
  return VaultItem(
    id: id,
    type: VaultItemType.login,
    title: title,
    username: username,
    password: password,
    urls: urls,
    notes: '',
    tags: const [],
    totp: totp,
    passkeys: passkeys,
    favorite: favorite,
    createdAt: DateTime.utc(2026, 1, 1),
    updatedAt: updatedAt ?? DateTime.utc(2026, 1, 1),
    revision: 1,
  );
}

PasskeyCredential _passkey({
  String credentialId = 'cred-1',
  String rpId = 'github.com',
}) {
  return PasskeyCredential(
    credentialId: credentialId,
    rpId: rpId,
    userHandle: 'handle-1',
    username: 'octocat',
    privateKeyCoseOrPkcs8: 'private-material',
    publicKeyCose: 'public-material',
    signCount: 2,
    transports: const ['internal'],
    createdAt: DateTime.utc(2026, 1, 1),
  );
}

void main() {
  group('resolveDesktopIpcPaths', () {
    test('macOS 默认 token 目录与 /tmp 套接字回退', () {
      final paths = resolveDesktopIpcPaths(
        platform: 'macos',
        homeDir: '/Users/chuankuan',
      );
      expect(paths.socketPath, '/tmp/pinevault_bridge.sock');
      expect(
        paths.tokenPath,
        '/Users/chuankuan/Library/Application Support/PineVault/bridge_token',
      );
    });

    test('macOS 套接字跟随 XDG_RUNTIME_DIR', () {
      final paths = resolveDesktopIpcPaths(
        platform: 'macos',
        homeDir: '/Users/chuankuan',
        runtimeDir: '/run/user/501',
      );
      expect(paths.socketPath, '/run/user/501/pinevault_bridge.sock');
    });

    test('Linux 优先 XDG_CONFIG_HOME，回退 ~/.config', () {
      final explicit = resolveDesktopIpcPaths(
        platform: 'linux',
        homeDir: '/home/me',
        xdgConfigHome: '/home/me/.config',
      );
      expect(explicit.tokenPath, '/home/me/.config/PineVault/bridge_token');

      final fallback = resolveDesktopIpcPaths(
        platform: 'linux',
        homeDir: '/home/me',
      );
      expect(fallback.tokenPath, '/home/me/.config/PineVault/bridge_token');
    });

    test('Linux 无 HOME 时回退 /etc/xdg', () {
      final paths = resolveDesktopIpcPaths(platform: 'linux');
      expect(paths.tokenPath, '/etc/xdg/PineVault/bridge_token');
    });

    test('Windows token 落在 APPDATA 下', () {
      final paths = resolveDesktopIpcPaths(
        platform: 'windows',
        appDataDir: r'C:\Users\me\AppData\Roaming',
      );
      expect(
        paths.tokenPath,
        r'C:\Users\me\AppData\Roaming\PineVault\bridge_token',
      );
    });
  });

  group('extractDomains', () {
    test('去 www、小写、去尾点并去重', () {
      expect(
        extractDomains(const [
          'https://www.Example.com/a',
          'example.com.',
          'http://example.com',
        ]),
        ['example.com'],
      );
    });

    test('裸主机名也能提取', () {
      expect(extractDomains(const ['mail.example.com']), ['mail.example.com']);
    });
  });

  group('buildMinimalIndex', () {
    test('只映射非敏感元数据，不带密码 / TOTP 密钥 / 私钥', () {
      final items = [
        _login(
          totp: const TotpConfig(secret: 'JBSWY3DPEHPK3PXP'),
          passkeys: [_passkey()],
        ),
        VaultItem(
          id: 'note-1',
          type: VaultItemType.secureNote,
          title: '备忘',
          username: '',
          password: 'note-secret',
          urls: const [],
          notes: '',
          favorite: false,
          createdAt: DateTime.utc(2026, 1, 1),
          updatedAt: DateTime.utc(2026, 1, 1),
          revision: 1,
        ),
      ];

      final index = buildMinimalIndex(items);
      expect(index, hasLength(1));
      final payload = index.first;
      expect(payload.id, 'item-1');
      expect(payload.domains, ['github.com']);
      expect(payload.hasTotp, isTrue);
      expect(payload.hasPasskey, isTrue);

      final map = payload.toMap();
      expect(map.containsKey('password'), isFalse);
      expect(map.containsKey('totpSecret'), isFalse);
      expect(map.containsKey('privateKeyCoseOrPkcs8'), isFalse);
      expect(map['domains'], ['github.com']);
    });

    test('packageNames 预留空列表', () {
      final payload = buildMinimalIndex([_login()]).first;
      expect(payload.packageNames, isEmpty);
    });
  });

  group('buildPasskeyCredentials', () {
    test('透传完整凭据（含私钥材料，供 Android Keystore 包裹落盘）', () {
      final items = [
        _login(
          passkeys: [
            _passkey(),
            _passkey(credentialId: 'cred-2'),
          ],
        ),
      ];
      final credentials = buildPasskeyCredentials(items);
      expect(credentials, hasLength(2));
      final first = credentials.first;
      expect(first['credentialId'], 'cred-1');
      expect(first['rpId'], 'github.com');
      expect(first['privateKeyCoseOrPkcs8'], 'private-material');
      expect(first['publicKeyCose'], 'public-material');
    });
  });

  group('selectAutoTypeEntry', () {
    test('标题命中窗口模式优先于收藏', () {
      final target = _login(id: 'a', title: '邮箱', favorite: false);
      final favorite = _login(id: 'b', title: 'GitHub', favorite: true);
      final selection = selectAutoTypeEntry([
        favorite,
        target,
      ], titlePattern: '邮箱');
      expect(selection?.entryId, 'a');
    });

    test('无模式命中时收藏条目优先', () {
      final favorite = _login(id: 'b', title: 'GitHub', favorite: true);
      final other = _login(id: 'a', title: '邮箱');
      final selection = selectAutoTypeEntry([other, favorite]);
      expect(selection?.entryId, 'b');
    });

    test('无收藏时取最近更新条目', () {
      final older = _login(
        id: 'a',
        title: 'GitHub',
        updatedAt: DateTime.utc(2026, 1, 1),
      );
      final newer = _login(
        id: 'b',
        title: '邮箱',
        updatedAt: DateTime.utc(2026, 1, 2),
      );
      final selection = selectAutoTypeEntry([older, newer]);
      expect(selection?.entryId, 'b');
    });

    test('空候选返回 null', () {
      expect(selectAutoTypeEntry(const []), isNull);
    });

    test('带 TOTP 时生成验证码', () {
      final item = _login(totp: const TotpConfig(secret: 'JBSWY3DPEHPK3PXP'));
      final selection = selectAutoTypeEntry([item]);
      expect(selection?.totp, isNotNull);
      expect(selection?.totp, hasLength(6));
    });

    test('响应结构包含模板与可选 totp', () {
      final selection = selectAutoTypeEntry([_login()]);
      final map = selection!.toResponseMap(
        titlePattern: '邮箱',
        processName: 'chrome',
      );
      expect(map['entryId'], 'item-1');
      expect(map['template'], '{USERNAME}{TAB}{PASSWORD}{ENTER}');
      expect(map['username'], 'octocat');
      expect(map['password'], 'gh-pa-123');
      expect(map['titlePattern'], '邮箱');
      expect(map['processName'], 'chrome');
      expect(map.containsKey('totp'), isFalse);
    });
  });
}
