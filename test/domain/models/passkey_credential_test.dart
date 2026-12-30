import 'package:flutter_test/flutter_test.dart';
import 'package:pine_vault/domain/models/passkey_credential.dart';

void main() {
  final createdAt = DateTime.utc(2026, 12, 28, 8, 30);

  PasskeyCredential buildSubject() => PasskeyCredential(
    credentialId: 'credential-id-1',
    rpId: 'example.com',
    userHandle: 'user-handle-1',
    username: 'user@example.com',
    privateKeyCoseOrPkcs8: 'MIGHAgEAMBMGByqGSM49',
    publicKeyCose: 'MFkwEwYHKoZIzj0CAQYI',
    signCount: 7,
    transports: const ['internal', 'hybrid'],
    createdAt: createdAt,
  );

  group('fromJson / toJson', () {
    test('camelCase JSON round trip preserves every value', () {
      final subject = buildSubject();

      final json = subject.toJson();
      final decoded = PasskeyCredential.fromJson(json);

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

    test('accepts snake_case aliases when parsing', () {
      final decoded = PasskeyCredential.fromJson({
        'credential_id': 'credential-id-1',
        'rp_id': 'example.com',
        'user_handle': 'user-handle-1',
        'username': 'user@example.com',
        'private_key_cose_or_pkcs8': 'MIGHAgEAMBMGByqGSM49',
        'public_key_cose': 'MFkwEwYHKoZIzj0CAQYI',
        'sign_count': 9,
        'transports': ['usb'],
        'created_at': '2026-12-28T08:30:00.000Z',
      });

      expect(decoded.credentialId, 'credential-id-1');
      expect(decoded.rpId, 'example.com');
      expect(decoded.userHandle, 'user-handle-1');
      expect(decoded.username, 'user@example.com');
      expect(decoded.privateKeyCoseOrPkcs8, 'MIGHAgEAMBMGByqGSM49');
      expect(decoded.publicKeyCose, 'MFkwEwYHKoZIzj0CAQYI');
      expect(decoded.signCount, 9);
      expect(decoded.transports, ['usb']);
      expect(decoded.createdAt, createdAt);
    });

    test('missing optional fields get sensible defaults', () {
      final decoded = PasskeyCredential.fromJson({
        'credentialId': 'credential-id-1',
        'rpId': 'example.com',
        'userHandle': 'user-handle-1',
        'username': 'user@example.com',
        'privateKeyCoseOrPkcs8': 'priv',
        'publicKeyCose': 'pub',
        'createdAt': '2026-12-28T08:30:00.000Z',
      });

      expect(decoded.signCount, 0);
      expect(decoded.transports, isEmpty);
    });

    test('toJson emits camelCase keys and omits empty transports', () {
      final subject = buildSubject();
      final json = subject.toJson();

      expect(json.containsKey('credential_id'), isFalse);
      expect(json.containsKey('rp_id'), isFalse);
      expect(json.containsKey('user_handle'), isFalse);
      expect(json.containsKey('private_key_cose_or_pkcs8'), isFalse);
      expect(json.containsKey('public_key_cose'), isFalse);
      expect(json.containsKey('sign_count'), isFalse);
      expect(json.containsKey('created_at'), isFalse);

      final noTransports = subject.copyWith(transports: const []);
      expect(noTransports.toJson().containsKey('transports'), isFalse);
    });
  });

  group('copyWith', () {
    test('keeps untouched fields and replaces provided ones', () {
      final subject = buildSubject();
      final updated = subject.copyWith(
        rpId: 'other.example.com',
        signCount: 12,
        transports: const ['nfc'],
      );

      expect(updated.credentialId, subject.credentialId);
      expect(updated.userHandle, subject.userHandle);
      expect(updated.username, subject.username);
      expect(updated.privateKeyCoseOrPkcs8, subject.privateKeyCoseOrPkcs8);
      expect(updated.publicKeyCose, subject.publicKeyCose);
      expect(updated.createdAt, subject.createdAt);
      expect(updated.rpId, 'other.example.com');
      expect(updated.signCount, 12);
      expect(updated.transports, ['nfc']);
    });

    test('exposes immutable transport list', () {
      final subject = buildSubject();

      expect(() => subject.transports.add('ble'), throwsUnsupportedError);
      expect(() => subject.copyWith(transports: const ['usb']).transports.add('ble'),
          throwsUnsupportedError);
    });
  });
}
