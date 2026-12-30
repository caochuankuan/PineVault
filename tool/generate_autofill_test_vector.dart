// Generates a deterministic real Dart encryption test vector for the
// autofill / native (Rust, Swift) integration tests.
//
// Reproduce with (package root as working directory):
//   /Users/chuankuan/sdk/flutter/bin/dart run tool/generate_autofill_test_vector.dart
//
// All random material (salt, nonces, vault key) is fixed below, so every run
// produces byte-identical fixtures. The encryption follows the exact scheme
// implemented in lib/data/services/crypto_service.dart:
//   - KDF:      Argon2id13, libsodium interactive limits, salt length 16
//   - Wrap:     XChaCha20-Poly1305 IETF wraps the 32-byte vault key,
//               AD = "PINEVAULT|1|<vaultId>|argon2id13|<saltB64>|<ops>|<mem>"
//   - Payload:  XChaCha20-Poly1305 IETF encrypts the vault JSON,
//               AD = "PINEVAULT-PAYLOAD|<vaultId>|1"
import 'dart:async';
import 'dart:convert';
import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:typed_data';

import 'package:pine_vault/data/models/vault_envelope.dart';
import 'package:pine_vault/data/serialization/vault_codec.dart';
import 'package:sodium/sodium_sumo.dart';

// ---- Fixed deterministic material ----
const String _password = 'PineVault-Autofill-Test-Passphrase-2026!';
const String _vaultId = 'pv-autofill-test-vault';

// 16-byte KDF salt.
final Uint8List _fixedSalt = _hex(
  'a1b2c3d4e5f60718293a4b5c6d7e8f90',
);
// 24-byte nonce that wraps the vault key.
final Uint8List _fixedWrappingNonce = _hex(
  '0102030405060708090a0b0c0d0e0f101112131415161718',
);
// 24-byte nonce that encrypts the vault payload.
final Uint8List _fixedPayloadNonce = _hex(
  'f0efe9e8e7e6e5e4e3e2e1e0dfdedcdbd9d8d7d6d5d4d3d2',
);
// 32-byte vault (payload) key.
final Uint8List _fixedVaultKey = _hex(
  '00112233445566778899aabbccddeeff00112233445566778899aabbccddeeff',
);

Uint8List _hex(String input) {
  final out = <int>[];
  for (var i = 0; i < input.length; i += 2) {
    out.add(int.parse(input.substring(i, i + 2), radix: 16));
  }
  return Uint8List.fromList(out);
}

String _hexEncode(Uint8List bytes) =>
    bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();

Map<String, dynamic> _clone(Map<String, dynamic> value) =>
    jsonDecode(jsonEncode(value)) as Map<String, dynamic>;

/// Resolves the native libsodium library for a plain `dart run` VM.
///
/// The tool intentionally uses the FFI-only `package:sodium` (not
/// `sodium_libs`) so it compiles without the Flutter/dart:ui embedding.
/// Resolution order: PINEVAULT_LIBSODIUM env override -> bundled macOS
/// xcframework in the pub cache -> Linux system paths -> current process.
FutureOr<ffi.DynamicLibrary> _loadLibsodium() {
  final env = Platform.environment['PINEVAULT_LIBSODIUM'];
  if (env != null && env.isNotEmpty) {
    return ffi.DynamicLibrary.open(env);
  }

  final home = Platform.environment['HOME'];
  if (home != null) {
    String baseName(String path) =>
        path.split('/').where((s) => s.isNotEmpty).last;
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
            if (File(binary).existsSync()) return ffi.DynamicLibrary.open(binary);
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

Future<void> main() async {
  final sodium = await SodiumSumoInit.init(_loadLibsodium);
  final aead = sodium.crypto.aeadXChaCha20Poly1305IETF;
  final pwhash = sodium.crypto.pwhash;

  final createdAt = DateTime.utc(2026, 12, 28, 8, 0, 0);
  final iso = createdAt.toUtc().toIso8601String();

  // --- Vault plaintext (model-shaped JSON) ---
  final expectedVaultJson = <String, dynamic>{
    'id': _vaultId,
    'schemaVersion': 4,
    'createdAt': iso,
    'updatedAt': iso,
    'items': <Map<String, dynamic>>[
      // 1. Website domain A, with TOTP (base32 secret).
      <String, dynamic>{
        'id': 'item-login-example-com',
        'groupId': 'default',
        'type': 'login',
        'title': 'Example 账户',
        'username': 'alice@example.com',
        'password': 'CorrectHorseBatteryStaple!2026',
        'urls': ['https://login.example.com/account'],
        'notes': '主站登录条目，含 TOTP。',
        'tags': ['work'],
        'totp': {
          'secret': 'JBSWY3DPEHPK3PXP',
          'algorithm': 'sha1',
          'digits': 6,
          'period': 30,
          'issuer': 'Example',
          'account': 'alice',
        },
        'favorite': true,
        'createdAt': iso,
        'updatedAt': iso,
        'revision': 1,
      },
      // 2. A different website domain, no TOTP.
      <String, dynamic>{
        'id': 'item-login-shop-example-org',
        'groupId': 'default',
        'type': 'login',
        'title': 'Example Shop',
        'username': 'bob+shop@example.org',
        'password': 'Tr0ub4dor&3-ExampleOrg-2026',
        'urls': ['https://shop.example.org/checkout'],
        'notes': '不同域名站点，无 TOTP。',
        'tags': ['personal'],
        'favorite': false,
        'createdAt': iso,
        'updatedAt': iso,
        'revision': 1,
      },
      // 3. Android package-name scenario, carrying an example passkey field.
      <String, dynamic>{
        'id': 'item-android-com-example-pineapp',
        'groupId': 'default',
        'type': 'login',
        'title': 'PineApp (Android)',
        'username': 'pineapp_user',
        'password': 'AndroidLocalPass!987654',
        'urls': ['com.example.pineapp'],
        'notes': 'Android 应用场景，按包名匹配；含示例 passkey 凭据。',
        'tags': ['android'],
        'favorite': false,
        'createdAt': iso,
        'updatedAt': iso,
        'revision': 1,
      },
    ],
    'groups': [
      {'id': 'default', 'name': '未分组', 'createdAt': iso, 'updatedAt': iso},
    ],
    'tombstones': <String>[],
    'groupTombstones': <String>[],
    'groupOrderUpdatedAt': iso,
  };

  // Exact plaintext that gets encrypted: item 3 additionally carries the
  // passkey block (a native-side field the Dart codec ignores on read).
  final plaintextJson = _clone(expectedVaultJson);
  final androidItem =
      (plaintextJson['items'] as List<dynamic>).last as Map<String, dynamic>;
  androidItem['passkey'] = <String, dynamic>{
    'rpId': 'com.example.pineapp',
    'credentialId': 'AQIDBAUGBwgJCgsMDQ4PEA==',
    'userHandle': 'cGluZWFwcF91c2Vy',
    'publicKeySpkiBase64':
        'MFkwEwYHKoZIzj0CAQYIKoZIzj0DAQcDQAwAAh7BBljZSBleGFtcGxlL3B1YmxpYy1rZXk=',
    'signCount': 0,
    'transports': ['internal'],
    'createdAt': iso,
  };

  final operations = pwhash.opsLimitInteractive;
  final memory = pwhash.memLimitInteractive;

  final kdf = KdfParameters(
    algorithm: 'argon2id13',
    salt: base64Encode(_fixedSalt),
    operations: operations,
    memory: memory,
  );

  final passwordBytes = Uint8List.fromList(utf8.encode(_password));
  late final SecureKey wrappingKey;
  late final SecureKey vaultKey;
  late final Uint8List wrappedKey;
  late final Uint8List payloadCipher;

  try {
    wrappingKey = pwhash(
      outLen: aead.keyBytes,
      password: passwordBytes.buffer.asInt8List(),
      salt: _fixedSalt,
      opsLimit: operations,
      memLimit: memory,
      alg: CryptoPwhashAlgorithm.argon2id13,
    );
    vaultKey = SecureKey.fromList(sodium, _fixedVaultKey);

    // Wrap the vault key (mirrors CryptoService._associatedData).
    final wrapAd = Uint8List.fromList(
      utf8.encode(
        '${VaultEnvelope.expectedMagic}|${VaultEnvelope.currentVersion}|'
        '$_vaultId|${kdf.algorithm}|${kdf.salt}|$operations|$memory',
      ),
    );
    wrappedKey = aead.encrypt(
      message: _fixedVaultKey,
      nonce: _fixedWrappingNonce,
      key: wrappingKey,
      additionalData: wrapAd,
    );

    // Encrypt the vault payload (mirrors CryptoService._payloadAssociatedData).
    final plaintextBytes = Uint8List.fromList(
      utf8.encode(jsonEncode(plaintextJson)),
    );
    final payloadAd = Uint8List.fromList(
      utf8.encode('PINEVAULT-PAYLOAD|$_vaultId|1'),
    );
    payloadCipher = aead.encrypt(
      message: plaintextBytes,
      nonce: _fixedPayloadNonce,
      key: vaultKey,
      additionalData: payloadAd,
    );
  } finally {
    passwordBytes.fillRange(0, passwordBytes.length, 0);
  }

  final envelope = VaultEnvelope(
    magic: VaultEnvelope.expectedMagic,
    version: VaultEnvelope.currentVersion,
    vaultId: _vaultId,
    kdf: kdf,
    wrappedKey: CipherPayload(
      nonce: base64Encode(_fixedWrappingNonce),
      ciphertext: base64Encode(wrappedKey),
    ),
    payload: CipherPayload(
      nonce: base64Encode(_fixedPayloadNonce),
      ciphertext: base64Encode(payloadCipher),
    ),
  );

  final codec = const VaultCodec();
  final envelopeJson = codec.encodeEnvelope(envelope);
  final pvltBytes = utf8.encode(envelopeJson);

  final wrappingKeyBytes = wrappingKey.extractBytes();
  final fixture = <String, dynamic>{
    'description':
        'Deterministic autofill round-trip test vector generated by '
        'tool/generate_autofill_test_vector.dart. Re-running the script '
        'reproduces byte-identical fixtures.',
    'format': {
      'magic': VaultEnvelope.expectedMagic,
      'version': VaultEnvelope.currentVersion,
      'kdfAlgorithm': 'argon2id13',
      'cipher': 'xchacha20poly1305_ietf',
      'saltLength': pwhash.saltBytes,
      'nonceLength': aead.nonceBytes,
      'keyLength': aead.keyBytes,
      'wrappingKeyAssociatedData':
          'PINEVAULT|1|<vaultId>|argon2id13|<saltB64>|<operations>|<memory>',
      'payloadAssociatedData': 'PINEVAULT-PAYLOAD|<vaultId>|1',
    },
    'masterPassword': _password,
    'vaultId': _vaultId,
    'vaultKeyBase64': base64Encode(_fixedVaultKey),
    'wrappingKeyBase64': base64Encode(wrappingKeyBytes),
    'kdf': {
      'algorithm': 'argon2id13',
      'salt': kdf.salt,
      'saltHex': _hexEncode(_fixedSalt),
      'operations': operations,
      'memory': memory,
    },
    'wrappedKey': {
      'nonce': base64Encode(_fixedWrappingNonce),
      'nonceHex': _hexEncode(_fixedWrappingNonce),
      'ciphertext': base64Encode(wrappedKey),
    },
    'payload': {
      'nonce': base64Encode(_fixedPayloadNonce),
      'nonceHex': _hexEncode(_fixedPayloadNonce),
      'ciphertext': base64Encode(payloadCipher),
    },
    'envelopeJson': envelopeJson,
    'vaultPvltBase64': base64Encode(pvltBytes),
    'plaintextJson': plaintextJson,
    'expectedVaultJson': expectedVaultJson,
  };

  final encodedFixture = const JsonEncoder.withIndent('  ').convert(fixture);
  final jsonText = '$encodedFixture\n';

  // Primary fixture location (owned by this task).
  Directory('test/fixtures').createSync(recursive: true);
  File('test/fixtures/autofill_vault_vector.json').writeAsStringSync(jsonText);
  File('test/fixtures/autofill_vault_vector.pvlt').writeAsBytesSync(pvltBytes);

  // Mirror for the native Rust core tests.
  final nativeDir = Directory('native/pinevault_core/tests/fixtures');
  nativeDir.createSync(recursive: true);
  File('${nativeDir.path}/autofill_vault_vector.json').writeAsStringSync(jsonText);

  stdout.writeln(
    'Generated autofill vector: ops=$operations mem=$memory '
    'pvlt=${pvltBytes.length}B',
  );

  wrappingKey.dispose();
  vaultKey.dispose();
  wrappingKeyBytes.fillRange(0, wrappingKeyBytes.length, 0);
}
