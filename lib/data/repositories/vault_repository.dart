import 'dart:typed_data';

import 'package:sodium_libs/sodium_libs_sumo.dart';
import 'package:uuid/uuid.dart';

import '../../domain/models/vault.dart';
import '../../domain/models/vault_item.dart';
import '../../domain/models/totp_config.dart';
import '../../domain/models/vault_group.dart';
import '../../domain/models/webdav_configuration.dart';
import '../models/kdbx_transfer_data.dart';
import '../models/vault_envelope.dart';
import '../serialization/vault_codec.dart';
import '../services/crypto_service.dart';
import '../services/kdbx_duplicate_detector.dart';
import '../services/vault_file_service.dart';

class VaultRepository {
  VaultRepository({
    required SodiumCryptoService cryptoService,
    required VaultFileService fileService,
    required VaultCodec codec,
    Uuid uuid = const Uuid(),
  }) : _cryptoService = cryptoService,
       _fileService = fileService,
       _codec = codec,
       _uuid = uuid;

  final SodiumCryptoService _cryptoService;
  final VaultFileService _fileService;
  final VaultCodec _codec;
  final Uuid _uuid;

  Vault? _vault;
  VaultEnvelope? _envelope;
  SecureKey? _key;
  int _sessionVersion = 0;

  Vault? get vault => _vault;
  String? get currentVaultId => _envelope?.vaultId;

  Future<String> storedVaultId() async {
    return _codec.decodeEnvelope(await _fileService.read()).vaultId;
  }

  VaultEnvelope decodeEnvelope(String encoded) =>
      _codec.decodeEnvelope(encoded);

  String exportEncryptedVault() {
    final envelope = _envelope;
    if (envelope == null) throw StateError('Vault is locked.');
    return _codec.encodeEnvelope(envelope);
  }

  String encryptVaultForExport(Vault vault) {
    final current = _requireVault();
    final envelope = _envelope;
    final key = _key;
    if (envelope == null || key == null) throw StateError('Vault is locked.');
    if (vault.id != current.id) {
      throw const FormatException('不能导出其他密码库');
    }
    final encrypted = _cryptoService.encryptVault(
      envelope: envelope,
      key: key,
      vault: vault,
    );
    return _codec.encodeEnvelope(encrypted);
  }

  Vault decryptEncryptedVault(String encoded) {
    final current = _requireVault();
    final key = _key;
    if (key == null) throw StateError('Vault is locked.');
    final envelope = _codec.decodeEnvelope(encoded);
    if (envelope.vaultId != current.id) {
      throw const FormatException('同步文件不属于当前密码库');
    }
    return _cryptoService.decryptVault(envelope: envelope, key: key);
  }

  Future<void> replaceVault(Vault vault) async {
    final current = _requireVault();
    if (vault.id != current.id) {
      throw const FormatException('不能替换为其他密码库');
    }
    await _save(vault);
  }

  Future<bool> hasVault() => _fileService.exists();

  String validateRestore(String masterPassword, String encoded) {
    final envelope = _codec.decodeEnvelope(encoded);
    final unlocked = _cryptoService.unlock(
      masterPassword: masterPassword,
      envelope: envelope,
    );
    try {
      return unlocked.vault.id;
    } finally {
      unlocked.key.dispose();
    }
  }

  String prepareRestoreExisting(String masterPassword, String encoded) {
    final current = _requireVault();
    final envelope = _codec.decodeEnvelope(encoded);
    if (envelope.vaultId != current.id) {
      throw const FormatException('备份不属于当前密码库');
    }
    final unlocked = _cryptoService.unlock(
      masterPassword: masterPassword,
      envelope: envelope,
    );
    try {
      final restoredVault = unlocked.vault.copyWith(
        webDavCredentials: current.webDavCredentials,
        clearWebDavCredentials: current.webDavCredentials == null,
      );
      return _codec.encodeEnvelope(
        _cryptoService.encryptVault(
          envelope: unlocked.envelope,
          key: unlocked.key,
          vault: restoredVault,
        ),
      );
    } finally {
      unlocked.key.dispose();
    }
  }

  Future<void> restore(String masterPassword, String encoded) async {
    if (await hasVault()) throw StateError('本机已经存在密码库');
    final envelope = _codec.decodeEnvelope(encoded);
    final unlocked = _cryptoService.unlock(
      masterPassword: masterPassword,
      envelope: envelope,
    );
    try {
      await _fileService.write(encoded);
    } catch (_) {
      unlocked.key.dispose();
      rethrow;
    }
    _replaceSession(
      vault: unlocked.vault,
      envelope: unlocked.envelope,
      key: unlocked.key,
    );
  }

  Future<void> restoreExisting(String masterPassword, String encoded) async {
    final sessionVersion = _sessionVersion;
    final current = _requireVault();
    final envelope = _codec.decodeEnvelope(encoded);
    if (envelope.vaultId != current.id) {
      throw const FormatException('备份不属于当前密码库');
    }
    final unlocked = _cryptoService.unlock(
      masterPassword: masterPassword,
      envelope: envelope,
    );
    try {
      final restoredVault = unlocked.vault.copyWith(
        webDavCredentials: current.webDavCredentials,
        clearWebDavCredentials: current.webDavCredentials == null,
      );
      final restoredEnvelope = _cryptoService.encryptVault(
        envelope: unlocked.envelope,
        key: unlocked.key,
        vault: restoredVault,
      );
      await _fileService.write(_codec.encodeEnvelope(restoredEnvelope));
      if (sessionVersion != _sessionVersion) {
        unlocked.key.dispose();
        return;
      }
      _replaceSession(
        vault: restoredVault,
        envelope: restoredEnvelope,
        key: unlocked.key,
      );
    } catch (_) {
      unlocked.key.dispose();
      rethrow;
    }
  }

  Future<void> create(String masterPassword) async {
    final now = DateTime.now().toUtc();
    final vault = Vault(
      id: _uuid.v4(),
      schemaVersion: 4,
      createdAt: now,
      updatedAt: now,
      items: const [],
      groups: [
        VaultGroup(id: 'default', name: '未分组', createdAt: now, updatedAt: now),
      ],
      tombstones: const [],
      groupOrderUpdatedAt: now,
    );
    final created = _cryptoService.createVault(
      masterPassword: masterPassword,
      vault: vault,
    );
    try {
      await _fileService.write(_codec.encodeEnvelope(created.envelope));
    } catch (_) {
      created.key.dispose();
      rethrow;
    }
    _replaceSession(vault: vault, envelope: created.envelope, key: created.key);
  }

  Future<void> unlock(String masterPassword) async {
    final envelope = _codec.decodeEnvelope(await _fileService.read());
    final unlocked = _cryptoService.unlock(
      masterPassword: masterPassword,
      envelope: envelope,
    );
    _replaceSession(
      vault: unlocked.vault,
      envelope: unlocked.envelope,
      key: unlocked.key,
    );
  }

  Future<void> unlockWithDeviceKey(Uint8List rawVaultKey) async {
    final envelope = _codec.decodeEnvelope(await _fileService.read());
    final unlocked = _cryptoService.unlockWithVaultKey(
      rawVaultKey: rawVaultKey,
      envelope: envelope,
    );
    _replaceSession(
      vault: unlocked.vault,
      envelope: unlocked.envelope,
      key: unlocked.key,
    );
  }

  Future<void> reloadUnlocked() async {
    final sessionVersion = _sessionVersion;
    final key = _key;
    final currentVault = _vault;
    if (key == null || currentVault == null) {
      throw StateError('Vault is locked.');
    }
    final envelope = _codec.decodeEnvelope(await _fileService.read());
    if (envelope.vaultId != currentVault.id) {
      throw const FormatException('本地密码库已更换');
    }
    final vault = _cryptoService.decryptVault(envelope: envelope, key: key);
    if (sessionVersion != _sessionVersion || !identical(_key, key)) return;
    _vault = vault;
    _envelope = envelope;
  }

  Uint8List exportDeviceUnlockKey(String masterPassword) {
    final envelope = _envelope;
    final key = _key;
    if (envelope == null || key == null) {
      throw StateError('密码库尚未解锁');
    }
    final verified = _cryptoService.unlock(
      masterPassword: masterPassword,
      envelope: envelope,
    );
    verified.key.dispose();
    return key.extractBytes();
  }

  /// 当前会话 VaultKey 的原始字节副本（供设备保护存储 / 原生自动填充桥同步）。
  /// 锁定时返回 null；调用方应在使用后覆写临时字节，勿写入日志。
  Uint8List? exportSessionVaultKeyBytes() {
    final key = _key;
    if (key == null) return null;
    return key.extractBytes();
  }

  Future<void> upsert({
    VaultItem? existing,
    String groupId = 'default',
    required String title,
    required String username,
    required String password,
    required String url,
    required String notes,
    List<String> tags = const [],
    TotpConfig? totp,
    required bool favorite,
  }) async {
    final vault = _requireVault();
    final now = DateTime.now().toUtc();
    final item = existing == null
        ? VaultItem(
            id: _uuid.v4(),
            groupId: groupId,
            type: VaultItemType.login,
            title: title.trim(),
            username: username.trim(),
            password: password,
            urls: url.trim().isEmpty ? const [] : [url.trim()],
            notes: notes,
            tags: tags,
            totp: totp,
            favorite: favorite,
            createdAt: now,
            updatedAt: now,
            revision: 1,
          )
        : existing.copyWith(
            groupId: groupId,
            title: title.trim(),
            username: username.trim(),
            password: password,
            urls: url.trim().isEmpty ? const [] : [url.trim()],
            notes: notes,
            tags: tags,
            totp: totp,
            clearTotp: totp == null,
            favorite: favorite,
            updatedAt: now,
            revision: existing.revision + 1,
          );

    final items = [...vault.items];
    final index = items.indexWhere((candidate) => candidate.id == item.id);
    if (index == -1) {
      items.add(item);
    } else {
      items[index] = item;
    }
    await _save(vault.copyWith(updatedAt: now, items: items));
  }

  Future<void> createGroup(String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) throw const FormatException('分组名称不能为空');
    final vault = _requireVault();
    if (vault.groups.any((group) => group.name == trimmed)) {
      throw const FormatException('分组名称已存在');
    }
    final now = DateTime.now().toUtc();
    final group = VaultGroup(
      id: _uuid.v4(),
      name: trimmed,
      createdAt: now,
      updatedAt: now,
    );
    await _save(
      vault.copyWith(
        updatedAt: now,
        groups: [...vault.groups, group],
        groupOrderUpdatedAt: now,
      ),
    );
  }

  Future<void> renameGroup(String groupId, String name) async {
    final trimmed = name.trim();
    if (trimmed.isEmpty) throw const FormatException('分组名称不能为空');
    if (groupId == 'default') {
      throw const FormatException('默认分组不能重命名');
    }
    final vault = _requireVault();
    final index = vault.groups.indexWhere((group) => group.id == groupId);
    if (index == -1) throw const FormatException('分组不存在');
    if (vault.groups.any(
      (group) => group.id != groupId && group.name == trimmed,
    )) {
      throw const FormatException('分组名称已存在');
    }
    final now = DateTime.now().toUtc();
    final groups = [...vault.groups];
    groups[index] = groups[index].copyWith(name: trimmed, updatedAt: now);
    await _save(vault.copyWith(updatedAt: now, groups: groups));
  }

  Future<void> deleteGroup(String groupId) async {
    if (groupId == 'default') {
      throw const FormatException('默认分组不能删除');
    }
    final vault = _requireVault();
    if (!vault.groups.any((group) => group.id == groupId)) {
      throw const FormatException('分组不存在');
    }
    final now = DateTime.now().toUtc();
    final items = [
      for (final item in vault.items)
        item.groupId == groupId
            ? item.copyWith(
                groupId: 'default',
                updatedAt: now,
                revision: item.revision + 1,
              )
            : item,
    ];
    await _save(
      vault.copyWith(
        updatedAt: now,
        items: items,
        groups: vault.groups.where((group) => group.id != groupId).toList(),
        groupTombstones: {...vault.groupTombstones, groupId}.toList(),
        groupOrderUpdatedAt: now,
      ),
    );
  }

  Future<void> reorderGroups(int oldIndex, int newIndex) async {
    final vault = _requireVault();
    final groups = [...vault.groups];
    if (oldIndex < 0 ||
        oldIndex >= groups.length ||
        newIndex < 0 ||
        newIndex >= groups.length ||
        oldIndex == newIndex) {
      return;
    }
    if (oldIndex == 0 || newIndex == 0) return;
    final group = groups.removeAt(oldIndex);
    groups.insert(newIndex, group);
    final now = DateTime.now().toUtc();
    await _save(
      vault.copyWith(updatedAt: now, groups: groups, groupOrderUpdatedAt: now),
    );
  }

  int countKdbxDuplicates(KdbxImportData data) {
    final vault = _requireVault();
    return const KdbxDuplicateDetector().count(vault: vault, data: data);
  }

  Set<int> findKdbxDuplicateIndexes(KdbxImportData data) {
    final vault = _requireVault();
    return const KdbxDuplicateDetector().duplicateIndexes(
      vault: vault,
      data: data,
    );
  }

  Future<KdbxImportSummary> importKdbx(
    KdbxImportData data, {
    required bool skipDuplicates,
  }) async {
    final vault = _requireVault();
    final now = DateTime.now().toUtc();
    final groups = [...vault.groups];
    final groupIdsByName = <String, String>{
      for (final group in groups) group.name: group.id,
    };
    var createdGroupCount = 0;
    final items = [...vault.items];
    final entriesToImport = skipDuplicates
        ? const KdbxDuplicateDetector().withoutDuplicates(
            vault: vault,
            data: data,
          )
        : data.entries;
    final skippedDuplicateCount = data.entries.length - entriesToImport.length;

    for (final imported in entriesToImport) {
      var groupId = groupIdsByName[imported.groupName];
      if (groupId == null) {
        groupId = _uuid.v4();
        groups.add(
          VaultGroup(
            id: groupId,
            name: imported.groupName,
            createdAt: now,
            updatedAt: now,
          ),
        );
        groupIdsByName[imported.groupName] = groupId;
        createdGroupCount++;
      }
      items.add(
        VaultItem(
          id: _uuid.v4(),
          groupId: groupId,
          type: VaultItemType.login,
          title: imported.title,
          username: imported.username,
          password: imported.password,
          urls: imported.url.trim().isEmpty ? const [] : [imported.url.trim()],
          notes: imported.notes,
          tags: imported.tags,
          totp: imported.totp,
          favorite: imported.favorite,
          createdAt: imported.createdAt,
          updatedAt: imported.updatedAt,
          revision: 1,
        ),
      );
    }

    final importedCount = entriesToImport.length;
    if (importedCount > 0) {
      await _save(vault.copyWith(updatedAt: now, groups: groups, items: items));
    }
    return KdbxImportSummary(
      itemCount: importedCount,
      createdGroupCount: createdGroupCount,
      skippedDuplicateCount: skippedDuplicateCount,
    );
  }

  Future<void> delete(VaultItem item) async {
    final vault = _requireVault();
    final items = vault.items
        .where((candidate) => candidate.id != item.id)
        .toList(growable: false);
    final tombstones = {...vault.tombstones, item.id}.toList(growable: false);
    await _save(
      vault.copyWith(
        updatedAt: DateTime.now().toUtc(),
        items: items,
        tombstones: tombstones,
      ),
    );
  }

  Future<void> deleteItems(Iterable<String> ids) async {
    final selected = ids.toSet();
    if (selected.isEmpty) return;
    final vault = _requireVault();
    final now = DateTime.now().toUtc();
    final items = vault.items.where((item) => !selected.contains(item.id));
    await _save(
      vault.copyWith(
        updatedAt: now,
        items: items.toList(growable: false),
        tombstones: {...vault.tombstones, ...selected}.toList(growable: false),
      ),
    );
  }

  Future<void> updateItems(
    Iterable<String> ids, {
    bool? favorite,
    String? groupId,
  }) async {
    final selected = ids.toSet();
    if (selected.isEmpty) return;
    final vault = _requireVault();
    final now = DateTime.now().toUtc();
    final items = [
      for (final item in vault.items)
        selected.contains(item.id)
            ? item.copyWith(
                favorite: favorite,
                groupId: groupId,
                updatedAt: now,
                revision: item.revision + 1,
              )
            : item,
    ];
    await _save(vault.copyWith(updatedAt: now, items: items));
  }

  Future<void> saveWebDavCredentials(WebDavCredentials credentials) async {
    final vault = _requireVault();
    await _save(
      vault.copyWith(
        updatedAt: DateTime.now().toUtc(),
        webDavCredentials: credentials,
      ),
    );
  }

  Future<void> clearWebDavCredentials() async {
    final vault = _requireVault();
    await _save(
      vault.copyWith(
        updatedAt: DateTime.now().toUtc(),
        clearWebDavCredentials: true,
      ),
    );
  }

  Future<void> changeMasterPassword({
    required String currentPassword,
    required String newPassword,
  }) async {
    if (newPassword.length < 8) {
      throw const FormatException('新主密码至少需要 8 个字符');
    }
    final sessionVersion = _sessionVersion;
    final envelope = _envelope;
    final key = _key;
    if (envelope == null || key == null) {
      throw StateError('密码库尚未解锁');
    }
    final updatedEnvelope = _cryptoService.changeMasterPassword(
      currentPassword: currentPassword,
      newPassword: newPassword,
      envelope: envelope,
      vaultKey: key,
    );
    await _fileService.write(_codec.encodeEnvelope(updatedEnvelope));
    if (sessionVersion != _sessionVersion || !identical(_key, key)) return;
    _envelope = updatedEnvelope;
  }

  Future<void> adoptKeyWrapping(String encoded) async {
    final sessionVersion = _sessionVersion;
    final current = _envelope;
    final key = _key;
    if (current == null || key == null) {
      throw StateError('密码库尚未解锁');
    }
    final remote = _codec.decodeEnvelope(encoded);
    if (remote.vaultId != current.vaultId) {
      throw const FormatException('同步文件不属于当前密码库');
    }
    final updated = current.copyWithWrapping(
      newKdf: remote.kdf,
      newWrappedKey: remote.wrappedKey,
    );
    await _fileService.write(_codec.encodeEnvelope(updated));
    if (sessionVersion != _sessionVersion || !identical(_key, key)) return;
    _envelope = updated;
  }

  /// 删除本地加密保险库并清空当前会话（不触碰云端）。
  Future<void> deleteLocalVault() async {
    lock();
    await _fileService.deleteAll();
  }

  void lock() {
    _sessionVersion++;
    _key?.dispose();
    _key = null;
    _vault = null;
    _envelope = null;
  }

  Future<void> _save(Vault vault) async {
    final sessionVersion = _sessionVersion;
    final key = _key;
    final envelope = _envelope;
    if (key == null || envelope == null) {
      throw StateError('Vault is locked.');
    }
    final updatedEnvelope = _cryptoService.encryptVault(
      envelope: envelope,
      key: key,
      vault: vault,
    );
    final encoded = _codec.encodeEnvelope(updatedEnvelope);
    _codec.decodeEnvelope(encoded);
    await _fileService.write(encoded);
    if (sessionVersion != _sessionVersion || !identical(_key, key)) return;
    _vault = vault;
    _envelope = updatedEnvelope;
  }

  Vault _requireVault() {
    final vault = _vault;
    if (vault == null) throw StateError('Vault is locked.');
    return vault;
  }

  void _replaceSession({
    required Vault vault,
    required VaultEnvelope envelope,
    required SecureKey key,
  }) {
    _sessionVersion++;
    _key?.dispose();
    _vault = vault;
    _envelope = envelope;
    _key = key;
  }
}
