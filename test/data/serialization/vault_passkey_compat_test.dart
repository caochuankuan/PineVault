import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:pine_vault/data/serialization/vault_codec.dart';
import 'package:pine_vault/domain/models/passkey_credential.dart';
import 'package:pine_vault/domain/models/vault.dart';
import 'package:pine_vault/domain/models/vault_item.dart';

Map<String, dynamic> oldItemJson() => {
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
      'createdAt': '2026-12-28T08:30:00.000Z',
      'updatedAt': '2026-12-28T08:30:00.000Z',
      'revision': 1,
    };

Map<String, dynamic> vaultJson(Map<String, dynamic> item) => {
      'id': 'vault-id',
      'schemaVersion': 4,
      'createdAt': '2026-12-28T08:30:00.000Z',
      'updatedAt': '2026-12-28T08:30:00.000Z',
      'items': <dynamic>[item],
      'tombstones': <dynamic>[],
    };

void main() {
  const codec = VaultCodec();

  group('backward compatibility', () {
    test('old JSON without passkeys parses with empty passkeys', () {
      final item = VaultItem.fromJson(oldItemJson());

      expect(item.passkeys, isEmpty);

      final json = item.toJson();
      expect(json.containsKey('passkeys'), isFalse);
      // Existing field names are unchanged.
      expect(json['id'], 'item-old');
      expect(json['groupId'], 'default');
      expect(json['type'], 'login');
      expect(json['title'], 'Example');
      expect(json['username'], 'user@example.com');
      expect(json['password'], 'secret');
      expect(json['urls'], ['https://example.com']);
      expect(json['notes'], 'note');
      expect(json['tags'], ['work']);
      expect(json['favorite'], true);
      expect(json['revision'], 1);
    });

    test('re-serializing a legacy item does not add passkeys key', () {
      final item = VaultItem.fromJson(oldItemJson());
      final roundTripped = VaultItem.fromJson(jsonDecode(jsonEncode(item.toJson())));

      expect(roundTripped.passkeys, isEmpty);
      expect(jsonEncode(roundTripped.toJson()), jsonEncode(item.toJson()));
    });

    test('vault codec round trip keeps legacy items untouched', () {
      final vault = Vault.fromJson(vaultJson(oldItemJson()));
      final decoded = codec.decodeVault(codec.encodeVault(vault));

      expect(decoded.items.single.passkeys, isEmpty);
      expect(decoded.items.single.title, 'Example');
      final reEncoded = codec.decodeVault(codec.encodeVault(decoded));
      expect(reEncoded.items.single.toJson().containsKey('passkeys'), isFalse);
    });
  });

  group('passkey serialization', () {
    PasskeyCredential samplePasskey() => PasskeyCredential(
          credentialId: 'credential-id-1',
          rpId: 'example.com',
          userHandle: 'user-handle-1',
          username: 'user@example.com',
          privateKeyCoseOrPkcs8: 'MIGHAgEAMBMGByqGSM49',
          publicKeyCose: 'MFkwEwYHKoZIzj0CAQYI',
          signCount: 7,
          transports: ['internal', 'hybrid'],
          createdAt: DateTime.utc(2026, 12, 28, 8, 30),
        );

    test('item with camelCase passkeys round trips through vault codec', () {
      final item = VaultItem.fromJson(oldItemJson()).copyWith(
        passkeys: [samplePasskey()],
      );
      final vault = Vault.fromJson(vaultJson(jsonDecode(jsonEncode(item.toJson()))));

      expect(vault.items.single.passkeys, hasLength(1));
      final passkey = vault.items.single.passkeys.single;
      expect(passkey.credentialId, 'credential-id-1');
      expect(passkey.rpId, 'example.com');
      expect(passkey.userHandle, 'user-handle-1');
      expect(passkey.username, 'user@example.com');
      expect(passkey.privateKeyCoseOrPkcs8, 'MIGHAgEAMBMGByqGSM49');
      expect(passkey.publicKeyCose, 'MFkwEwYHKoZIzj0CAQYI');
      expect(passkey.signCount, 7);
      expect(passkey.transports, ['internal', 'hybrid']);

      final decoded = codec.decodeVault(codec.encodeVault(vault));
      expect(decoded.items.single.passkeys.single.rpId, 'example.com');
    });

    test('item parses passkeys stored with snake_case aliases', () {
      final itemJson = oldItemJson()
        ..['passkeys'] = <dynamic>[
          {
            'credential_id': 'credential-id-2',
            'rp_id': 'other.example.com',
            'user_handle': 'user-handle-2',
            'username': 'other@example.com',
            'private_key_cose_or_pkcs8': 'priv-2',
            'public_key_cose': 'pub-2',
            'sign_count': 3,
            'transports': <String>['usb'],
            'created_at': '2026-12-28T09:00:00.000Z',
          },
        ];

      final item = VaultItem.fromJson(itemJson);

      expect(item.passkeys, hasLength(1));
      final passkey = item.passkeys.single;
      expect(passkey.credentialId, 'credential-id-2');
      expect(passkey.rpId, 'other.example.com');
      expect(passkey.userHandle, 'user-handle-2');
      expect(passkey.username, 'other@example.com');
      expect(passkey.privateKeyCoseOrPkcs8, 'priv-2');
      expect(passkey.publicKeyCose, 'pub-2');
      expect(passkey.signCount, 3);
      expect(passkey.transports, ['usb']);
    });

    test('copyWith attaches passkeys and clearPasskeys removes them', () {
      final item = VaultItem.fromJson(oldItemJson());

      final withPasskey = item.copyWith(passkeys: [samplePasskey()]);
      expect(withPasskey.passkeys, hasLength(1));
      expect(withPasskey.title, item.title);
      expect(withPasskey.password, item.password);

      final cleared = withPasskey.copyWith(clearPasskeys: true);
      expect(cleared.passkeys, isEmpty);
      expect(cleared.toJson().containsKey('passkeys'), isFalse);

      final preserved = withPasskey.copyWith(title: 'Renamed');
      expect(preserved.passkeys, hasLength(1));
    });
  });
}
