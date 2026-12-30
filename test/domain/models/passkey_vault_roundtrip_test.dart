// Passkey 端到端往返核查：模型序列化、VaultItem.copyWith 保留、
// CryptoService 完整加密（.pvlt JSON 字符串）→ 解密 → Vault 反序列化，
// 以及对 lib/ 中手工构造 VaultItem(...) 的静态源码守卫。
//
// 运行（仓库根目录）：
//   /Users/chuankuan/sdk/flutter/bin/flutter test --no-pub \
//       test/domain/models/passkey_vault_roundtrip_test.dart
import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pine_vault/data/serialization/vault_codec.dart';
import 'package:pine_vault/data/services/crypto_service.dart';
import 'package:pine_vault/domain/models/passkey_credential.dart';
import 'package:pine_vault/domain/models/totp_config.dart';
import 'package:pine_vault/domain/models/vault.dart';
import 'package:pine_vault/domain/models/vault_group.dart';
import 'package:pine_vault/domain/models/vault_item.dart';
import 'package:pine_vault/domain/use_cases/vault_merge_service.dart';
import 'package:sodium/sodium_sumo.dart';

final DateTime _now = DateTime.utc(2026, 12, 28, 8, 30);

PasskeyCredential _passkey({
  required String credentialId,
  String rpId = 'example.com',
  String privateKey = 'MIGHAgEAMBMGByqGSM49',
  String publicKey = 'MFkwEwYHKoZIzj0CAQYI',
  int signCount = 7,
  List<String> transports = const ['internal', 'hybrid'],
}) {
  return PasskeyCredential(
    credentialId: credentialId,
    rpId: rpId,
    userHandle: 'handle-$credentialId',
    username: 'user@example.com',
    privateKeyCoseOrPkcs8: privateKey,
    publicKeyCose: publicKey,
    signCount: signCount,
    transports: transports,
    createdAt: _now,
  );
}

VaultItem _buildItem({
  required String id,
  required String title,
  required String password,
  String notes = '',
  TotpConfig? totp,
  List<PasskeyCredential> passkeys = const [],
}) {
  return VaultItem(
    id: id,
    groupId: 'default',
    type: VaultItemType.login,
    title: title,
    username: 'user@example.com',
    password: password,
    urls: const ['https://example.com'],
    notes: notes,
    tags: const ['work'],
    totp: totp,
    passkeys: passkeys,
    favorite: false,
    createdAt: _now,
    updatedAt: _now,
    revision: 1,
  );
}

void main() {
  group('PasskeyCredential 序列化往返', () {
    test('toJson → fromJson 全字段逐字段一致', () {
      final subject = _passkey(
        credentialId: 'credential-id-1',
        rpId: 'example.com',
        privateKey: 'MIGHAgEAMBMGByqGSM49',
        publicKey: 'MFkwEwYHKoZIzj0CAQYI',
        signCount: 11,
        transports: const ['usb', 'nfc'],
      );

      final decoded = PasskeyCredential.fromJson(subject.toJson());

      expect(decoded.credentialId, subject.credentialId);
      expect(decoded.rpId, subject.rpId);
      expect(decoded.userHandle, subject.userHandle);
      expect(decoded.username, subject.username);
      expect(decoded.privateKeyCoseOrPkcs8, subject.privateKeyCoseOrPkcs8);
      expect(decoded.publicKeyCose, subject.publicKeyCose);
      expect(decoded.signCount, subject.signCount);
      expect(decoded.transports, subject.transports);
      expect(decoded.createdAt, subject.createdAt);
    });

    test('私钥 / 公钥编码串逐字节一致（往返两次不被改写）', () {
      final subject = _passkey(
        credentialId: 'AQIDBAUGBwgJCgsMDQ4PEA==',
        privateKey: 'MIGHAgEAMBMGByqGSM49AGBvBwCEbFdJx9',
        publicKey: 'MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcD20',
      );

      var current = subject;
      for (var i = 0; i < 2; i++) {
        current = PasskeyCredential.fromJson(current.toJson());
      }

      expect(current.credentialId, subject.credentialId);
      expect(current.privateKeyCoseOrPkcs8, subject.privateKeyCoseOrPkcs8);
      expect(current.publicKeyCose, subject.publicKeyCose);
    });
  });

  group('VaultItem 兼容读取', () {
    Map<String, dynamic> legacyItemJson() => {
          'id': 'item-old',
          'groupId': 'default',
          'type': 'login',
          'title': 'Example',
          'username': 'user@example.com',
          'password': 'secret',
          'urls': <String>['https://example.com'],
          'notes': 'note',
          'tags': <String>['work'],
          'favorite': true,
          'createdAt': _now.toIso8601String(),
          'updatedAt': _now.toIso8601String(),
          'revision': 1,
        };

    test('旧 JSON 无 passkeys 键时解析为空列表', () {
      final item = VaultItem.fromJson(legacyItemJson());

      expect(item.passkeys, isEmpty);
      expect(item.toJson().containsKey('passkeys'), isFalse);
    });

    test('passkeys 数组读取多条凭据', () {
      final json = legacyItemJson()
        ..['passkeys'] = <dynamic>[
          _passkey(credentialId: 'pk-1').toJson(),
          _passkey(credentialId: 'pk-2').toJson(),
        ];

      final item = VaultItem.fromJson(json);

      expect(item.passkeys, hasLength(2));
      expect(item.passkeys[0].credentialId, 'pk-1');
      expect(item.passkeys[1].credentialId, 'pk-2');
    });

    test('旧版单数 passkey 对象按当前设计被忽略（Dart 侧仅读 passkeys[]）', () {
      // Rust 侧兼容旧单数 `passkey` 对象；Dart VaultItem 按设计只读
      // `passkeys` 数组，单数对象不参与 Dart 模型反序列化。此用例锁定
      // 当前行为：解析不抛异常，passkeys 为空。
      final json = legacyItemJson()
        ..['passkey'] = <String, dynamic>{
          'credentialId': 'singular-pk',
          'rpId': 'legacy.example.com',
          'userHandle': 'handle-legacy',
          'username': 'legacy@example.com',
          'privateKeyCoseOrPkcs8': 'legacy-priv',
          'publicKeyCose': 'legacy-pub',
          'signCount': 0,
          'createdAt': _now.toIso8601String(),
        };

      final item = VaultItem.fromJson(json);

      expect(item.passkeys, isEmpty);
    });
  });

  group('VaultItem.copyWith 保留 passkeys', () {
    test('改标题后 passkeys 列表与凭据内容不丢失', () {
      final item = _buildItem(
        id: 'item-1',
        title: '原标题',
        password: 'pw-1',
        passkeys: [
          _passkey(credentialId: 'pk-a'),
          _passkey(credentialId: 'pk-b'),
        ],
      );

      final updated = item.copyWith(title: '新标题');

      expect(updated.title, '新标题');
      expect(updated.password, item.password);
      expect(updated.passkeys, hasLength(2));
      expect(updated.passkeys[0].credentialId, 'pk-a');
      expect(updated.passkeys[1].credentialId, 'pk-b');
      expect(
        updated.passkeys[0].privateKeyCoseOrPkcs8,
        item.passkeys[0].privateKeyCoseOrPkcs8,
      );
    });

    test('改密码后 passkeys 保留（避免密码一改 passkey 被静默清掉）', () {
      final item = _buildItem(
        id: 'item-1',
        title: '标题',
        password: 'old-pw',
        passkeys: [_passkey(credentialId: 'pk-a')],
      );

      final updated = item.copyWith(password: 'new-pw-2026');

      expect(updated.password, 'new-pw-2026');
      expect(updated.passkeys, hasLength(1));
      expect(updated.passkeys.single.credentialId, 'pk-a');
    });

    test('不传 passkeys 参数时保留原值；显式传新列表时正确替换', () {
      final item = _buildItem(
        id: 'item-1',
        title: '标题',
        password: 'pw',
        passkeys: [_passkey(credentialId: 'pk-old')],
      );

      final preserved = item.copyWith(notes: '更新备注');
      expect(preserved.passkeys.single.credentialId, 'pk-old');

      final replaced = item.copyWith(
        passkeys: [
          _passkey(credentialId: 'pk-new-1'),
          _passkey(credentialId: 'pk-new-2'),
        ],
      );
      expect(replaced.passkeys, hasLength(2));
      expect(replaced.passkeys[0].credentialId, 'pk-new-1');
      expect(replaced.passkeys[1].credentialId, 'pk-new-2');
    });

    test('clearPasskeys 显式清空', () {
      final item = _buildItem(
        id: 'item-1',
        title: '标题',
        password: 'pw',
        passkeys: [_passkey(credentialId: 'pk-a')],
      );

      final cleared = item.copyWith(clearPasskeys: true);

      expect(cleared.passkeys, isEmpty);
      expect(cleared.toJson().containsKey('passkeys'), isFalse);
    });
  });

  group('CryptoService 加密 → .pvlt JSON → 解密往返', () {
    late SodiumSumo sodium;
    late SodiumCryptoService crypto;

    setUpAll(() async {
      sodium = await SodiumSumoInit.init(_loadLibsodium);
      crypto = SodiumCryptoService(sodium);
    });

    Vault mixedVault() {
      final totp = TotpConfig(
        secret: 'JBSWY3DPEHPK3PXP',
        issuer: 'Example',
        account: 'alice',
      );
      return Vault(
        id: 'pv-passkey-roundtrip-vault',
        schemaVersion: 4,
        createdAt: _now,
        updatedAt: _now,
        items: [
          _buildItem(
            id: 'item-passkey-2',
            title: 'Example 账户（双 passkey）',
            password: 'CorrectHorseBatteryStaple!2026',
            notes: '含两个 passkey 的登录条目。',
            passkeys: [
              _passkey(
                credentialId: 'pk-credential-1',
                rpId: 'example.com',
                privateKey: 'MIGHAgEAMBMGByqGSM49-priv-1',
                publicKey: 'MFkwEwYHKoZIzj0CAQYI-pub-1',
                signCount: 3,
                transports: const ['internal'],
              ),
              _passkey(
                credentialId: 'pk-credential-2',
                rpId: 'example.com',
                privateKey: 'MIGHAgEAMBMGByqGSM49-priv-2',
                publicKey: 'MFkwEwYHKoZIzj0CAQYI-pub-2',
                signCount: 18,
                transports: const ['hybrid', 'ble'],
              ),
            ],
          ),
          _buildItem(
            id: 'item-plain-pw',
            title: '普通密码条目',
            password: 'Tr0ub4dor&3',
            notes: '无 passkey、无 TOTP。',
          ),
          _buildItem(
            id: 'item-totp',
            title: 'TOTP 条目',
            password: 'totp-pw-123',
            notes: '带 TOTP 密钥。',
            totp: totp,
          ),
        ],
        groups: [
          VaultGroup(
            id: 'default',
            name: '未分组',
            createdAt: _now,
            updatedAt: _now,
          ),
        ],
        tombstones: const [],
        groupOrderUpdatedAt: _now,
      );
    }

    test('createVault → unlock 解密回 Vault，passkeys / password / TOTP 全一致', () {
      final vault = mixedVault();

      final created = crypto.createVault(
        masterPassword: 'PineVault-Roundtrip-Passphrase-2026!',
        vault: vault,
      );
      addTearDown(created.key.dispose);

      final unlocked = crypto.unlock(
        masterPassword: 'PineVault-Roundtrip-Passphrase-2026!',
        envelope: created.envelope,
      );
      addTearDown(unlocked.key.dispose);

      final decrypted = unlocked.vault;
      expect(decrypted.id, vault.id);
      expect(decrypted.items, hasLength(3));

      final pkItem = decrypted.items[0];
      expect(pkItem.passkeys, hasLength(2));
      expect(pkItem.password, 'CorrectHorseBatteryStaple!2026');
      expect(pkItem.notes, '含两个 passkey 的登录条目。');

      final expectedPasskeys = vault.items[0].passkeys;
      for (var i = 0; i < 2; i++) {
        expect(
          pkItem.passkeys[i].credentialId,
          expectedPasskeys[i].credentialId,
        );
        expect(
          pkItem.passkeys[i].privateKeyCoseOrPkcs8,
          expectedPasskeys[i].privateKeyCoseOrPkcs8,
        );
        expect(
          pkItem.passkeys[i].publicKeyCose,
          expectedPasskeys[i].publicKeyCose,
        );
        expect(pkItem.passkeys[i].rpId, expectedPasskeys[i].rpId);
        expect(pkItem.passkeys[i].userHandle, expectedPasskeys[i].userHandle);
        expect(pkItem.passkeys[i].username, expectedPasskeys[i].username);
        expect(pkItem.passkeys[i].signCount, expectedPasskeys[i].signCount);
        expect(pkItem.passkeys[i].transports, expectedPasskeys[i].transports);
      }

      expect(decrypted.items[1].password, 'Tr0ub4dor&3');
      expect(decrypted.items[1].notes, '无 passkey、无 TOTP。');
      expect(decrypted.items[1].passkeys, isEmpty);

      expect(decrypted.items[2].totp?.secret, 'JBSWY3DPEHPK3PXP');
      expect(decrypted.items[2].password, 'totp-pw-123');
      expect(decrypted.items[2].notes, '带 TOTP 密钥。');
    });

    test('加密成 .pvlt JSON 字符串 → 解码信封 → decryptVault，明文 JSON 逐键一致', () {
      const codec = VaultCodec();
      final vault = mixedVault();

      final created = crypto.createVault(
        masterPassword: 'PineVault-Roundtrip-Passphrase-2026!',
        vault: vault,
      );
      addTearDown(created.key.dispose);

      // 完整走到 .pvlt 格式的 JSON 字符串（信封编码），再落盘式回读。
      final pvltJson = codec.encodeEnvelope(created.envelope);
      expect(pvltJson, isNotEmpty);
      final restoredEnvelope = codec.decodeEnvelope(pvltJson);

      final decryptedVault = crypto.decryptVault(
        envelope: restoredEnvelope,
        key: created.key,
      );

      expect(
        jsonEncode(decryptedVault.toJson()),
        jsonEncode(vault.toJson()),
      );

      // 解密回 Map 后逐条复核 passkey 私钥 / credentialId。
      final plainMap = jsonDecode(jsonEncode(decryptedVault.toJson()))
          as Map<String, dynamic>;
      final plainItems = plainMap['items'] as List<dynamic>;
      final pkEntry = plainItems[0] as Map<String, dynamic>;
      final plainPasskeys = pkEntry['passkeys'] as List<dynamic>;
      expect(plainPasskeys, hasLength(2));
      expect(plainPasskeys[0]['credentialId'], 'pk-credential-1');
      expect(plainPasskeys[0]['privateKeyCoseOrPkcs8'], 'MIGHAgEAMBMGByqGSM49-priv-1');
      expect(plainPasskeys[1]['credentialId'], 'pk-credential-2');
      expect(plainPasskeys[1]['privateKeyCoseOrPkcs8'], 'MIGHAgEAMBMGByqGSM49-priv-2');
    });

    test('encryptVault 二次加密（保存/导出路径）后解密仍保留 passkeys', () {
      final vault = mixedVault();
      final created = crypto.createVault(
        masterPassword: 'PineVault-Roundtrip-Passphrase-2026!',
        vault: vault,
      );
      addTearDown(created.key.dispose);

      final reEncrypted = crypto.encryptVault(
        envelope: created.envelope,
        key: created.key,
        vault: vault,
      );
      final again = crypto.decryptVault(
        envelope: reEncrypted,
        key: created.key,
      );

      expect(again.items[0].passkeys, hasLength(2));
      expect(
        again.items[0].passkeys[1].privateKeyCoseOrPkcs8,
        vault.items[0].passkeys[1].privateKeyCoseOrPkcs8,
      );
      expect(again.items[2].totp?.secret, 'JBSWY3DPEHPK3PXP');
    });
  });

  group('合并冲突副本保留 passkeys（行为回归）', () {
    test('双向修改触发冲突时，冲突副本保留原条目的 passkeys', () {
      final original = _buildItem(
        id: 'same',
        title: 'Original',
        password: 'original-pw',
        passkeys: [
          _passkey(credentialId: 'pk-keep-1'),
          _passkey(credentialId: 'pk-keep-2'),
        ],
      );

      final vault = Vault(
        id: 'vault-id',
        schemaVersion: 4,
        createdAt: _now,
        updatedAt: _now,
        items: [original],
        tombstones: const [],
      );
      final local = Vault(
        id: 'vault-id',
        schemaVersion: 4,
        createdAt: _now,
        updatedAt: _now,
        items: [original.copyWith(title: 'Local', revision: 2)],
        tombstones: const [],
      );
      final remote = Vault(
        id: 'vault-id',
        schemaVersion: 4,
        createdAt: _now,
        updatedAt: _now,
        items: [original.copyWith(password: 'remote-pw', revision: 2)],
        tombstones: const [],
      );

      final result = VaultMergeService().merge(
        base: vault,
        local: local,
        remote: remote,
      );

      expect(result.conflictCount, 1);
      final conflictCopies = result.vault.items
          .where((item) => item.title.endsWith('（同步冲突）'))
          .toList();
      expect(conflictCopies, hasLength(1));
      expect(conflictCopies.single.passkeys, hasLength(2));
      expect(conflictCopies.single.passkeys[0].credentialId, 'pk-keep-1');
      expect(conflictCopies.single.passkeys[1].privateKeyCoseOrPkcs8,
          original.passkeys[1].privateKeyCoseOrPkcs8);
    });
  });

  group('静态源码守卫：手工构造 VaultItem 不得漏传 passkeys', () {
    test('lib/ 中引用已有条目上下文的 VaultItem( 构造均带 passkeys:', () {
      final libDir = Directory('lib');
      expect(libDir.existsSync(), isTrue,
          reason: 'flutter test 应以仓库根目录为工作目录');

      final dartFiles = libDir
          .listSync(recursive: true)
          .whereType<File>()
          .where((file) => file.path.endsWith('.dart'))
          .toList();

      final offenders = <String>[];
      for (final file in dartFiles) {
        final source = file.readAsStringSync();
        for (final block in _constructorBlocks(source, 'VaultItem')) {
          // 仅检查“已有条目上下文”的手工重建：块内引用了 item. / existing.
          // 纯新建条目（KDBX 导入、upsert 新建分支）默认 const [] 即可。
          final referencesExisting =
              block.contains('item.') || block.contains('existing.');
          if (referencesExisting && !block.contains('passkeys:')) {
            offenders.add(file.path);
          }
        }
      }

      expect(offenders, isEmpty,
          reason: '以下文件在已有条目上下文中手工构造 VaultItem 时遗漏 passkeys:');
    });

    test('repository 更新已有条目走 copyWith（copyWith 保留 passkeys）', () {
      final source = File('lib/data/repositories/vault_repository.dart')
          .readAsStringSync();
      // upsert 编辑分支必须经 existing.copyWith 合并，不能手写新构造。
      expect(source.contains('existing.copyWith('), isTrue);
    });
  });
}

/// 抽取源码中 `Name(` ... `)` 的平衡括号块（宽松匹配，容忍行内换行）。
List<String> _constructorBlocks(String source, String name) {
  final blocks = <String>[];
  final marker = '$name(';
  var index = 0;
  while (true) {
    final start = source.indexOf(marker, index);
    if (start == -1) break;
    final open = start + marker.length - 1;
    var depth = 0;
    var end = open;
    for (; end < source.length; end++) {
      final ch = source[end];
      if (ch == '(') {
        depth++;
      } else if (ch == ')') {
        depth--;
        if (depth == 0) break;
      }
    }
    blocks.add(source.substring(open, end + 1));
    index = end + 1;
  }
  return blocks;
}

/// 与 tool/generate_autofill_test_vector.dart 相同的 libsodium dylib 解析方式，
/// 使单元测试能在不依赖 sodium_libs 平台插件注册的情况下初始化 FFI 绑定。
FutureOr<ffi.DynamicLibrary> _loadLibsodium() {
  final env = Platform.environment['PINEVAULT_LIBSODIUM'];
  if (env != null && env.isNotEmpty) return ffi.DynamicLibrary.open(env);

  String baseName(String path) =>
      path.split('/').where((s) => s.isNotEmpty).last;
  final home = Platform.environment['HOME'];
  if (home != null) {
    final hostRoot = Directory('$home/.pub-cache/hosted');
    if (hostRoot.existsSync()) {
      for (final host in hostRoot.listSync()) {
        if (host is! Directory) continue;
        for (final pkg in host.listSync()) {
          if (pkg is! Directory ||
              !baseName(pkg.path).startsWith('sodium_libs-')) {
            continue;
          }
          final frameworkRoot = Directory(
            '${pkg.path}/darwin/Libraries/libsodium.xcframework',
          );
          if (!frameworkRoot.existsSync()) continue;
          for (final slice in frameworkRoot.listSync().whereType<Directory>()) {
            final binary =
                '${slice.path}/libsodium.framework/Versions/Current/libsodium';
            if (File(binary).existsSync()) {
              return ffi.DynamicLibrary.open(binary);
            }
          }
        }
      }
    }
  }

  for (final candidate in const [
    '/usr/lib/libsodium.so',
    '/usr/lib/x86_64-linux-gnu/libsodium.so',
    '/lib/libsodium.so',
  ]) {
    if (File(candidate).existsSync()) return ffi.DynamicLibrary.open(candidate);
  }

  return ffi.DynamicLibrary.process();
}
