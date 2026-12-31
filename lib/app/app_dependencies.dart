import 'dart:async';
import 'dart:convert';

import 'package:sodium_libs/sodium_libs_sumo.dart';

import '../data/repositories/vault_repository.dart';
import '../data/repositories/backup_repository.dart';
import '../data/repositories/webdav_repository.dart';
import '../data/serialization/vault_codec.dart';
import '../data/services/autofill_runtime_coordinator.dart';
import '../data/services/crypto_service.dart';
import '../data/services/backup_state_service.dart';
import '../data/services/local_backup_service.dart';
import '../data/services/device_unlock_service.dart';
import '../data/services/kdbx_transfer_service.dart';
import '../data/services/sync_state_service.dart';
import '../data/services/sync_history_service.dart';
import '../data/services/vault_file_service.dart';
import '../data/services/webdav_credential_store.dart';
import '../data/services/webdav_service.dart';
import '../domain/models/totp_config.dart';
import '../domain/use_cases/restore_vault_use_case.dart';
import '../domain/use_cases/sync_vault_use_case.dart';
import '../domain/use_cases/vault_merge_service.dart';
import '../ui/features/settings/webdav_settings_view_model.dart';
import '../ui/features/backup/backup_view_model.dart';
import '../ui/features/vault/vault_view_model.dart';

class AppDependencies {
  AppDependencies._({
    required this.vaultViewModel,
    required this.webDavSettingsViewModel,
    required this.backupViewModel,
    required this.autofillCoordinator,
  });

  final VaultViewModel vaultViewModel;
  final WebDavSettingsViewModel webDavSettingsViewModel;
  final BackupViewModel backupViewModel;

  /// 自动填充 / Passkey / 桌面 IPC / Auto-Type 运行时编排器。
  final AutofillRuntimeCoordinator autofillCoordinator;

  static Future<AppDependencies> create({bool enableVaultSync = true}) async {
    final sodium = await SodiumSumoInit.init();
    final codec = const VaultCodec();
    final repository = VaultRepository(
      cryptoService: SodiumCryptoService(sodium),
      fileService: VaultFileService(),
      codec: codec,
    );
    final webDavRepository = WebDavRepository(
      credentialStore: VaultWebDavCredentialStore(repository),
      service: WebDavService(),
    );
    final syncStateService = SyncStateService();
    final syncVault = SyncVaultUseCase(
      vaultRepository: repository,
      webDavRepository: webDavRepository,
      stateService: syncStateService,
      mergeService: VaultMergeService(),
    );
    final restoreVault = RestoreVaultUseCase(
      vaultRepository: repository,
      webDavRepository: webDavRepository,
      stateService: syncStateService,
    );
    final backupRepository = BackupRepository(
      vaultRepository: repository,
      webDavRepository: webDavRepository,
      localService: LocalBackupService(),
      stateService: BackupStateService(),
      syncStateService: syncStateService,
    );
    final vaultViewModel = VaultViewModel(
      repository: repository,
      deviceUnlockService: DeviceUnlockService(),
      kdbxTransferService: KdbxTransferService(),
      syncVault: syncVault,
      restoreVault: restoreVault,
      syncHistoryService: SyncHistoryService(),
      enableVaultSync: enableVaultSync,
    );
    final autofillCoordinator = AutofillRuntimeCoordinator(
      lookupItems: () => repository.vault?.items ?? const [],
      isUnlocked: () => vaultViewModel.state == VaultAppState.unlocked,
      onRequestDeviceUnlock: () => vaultViewModel.unlockWithDevice(),
      onExternalUnlockRequest: () async {
        if (vaultViewModel.state == VaultAppState.unlocked) {
          return {'unlocked': true};
        }
        if (vaultViewModel.deviceUnlockEnabled) {
          await vaultViewModel.unlockWithDevice();
          if (vaultViewModel.state == VaultAppState.unlocked) {
            return {'unlocked': true};
          }
        }
        // Never bring the main window to front on external unlock requests.
        return {
          'unlocked': vaultViewModel.state == VaultAppState.unlocked,
        };
      },
      onPasswordUnlockRequest: (password) async {
        await vaultViewModel.unlock(password);
        return vaultViewModel.state == VaultAppState.unlocked;
      },
      onMainWindowBecameVisible: () {
        if (vaultViewModel.state == VaultAppState.locked &&
            vaultViewModel.deviceUnlockEnabled) {
          unawaited(vaultViewModel.unlockWithDevice());
        }
      },
      vaultKeyProvider: () {
        final bytes = repository.exportSessionVaultKeyBytes();
        if (bytes == null) return null;
        try {
          return base64Encode(bytes);
        } finally {
          for (var i = 0; i < bytes.length; i++) {
            bytes[i] = 0;
          }
        }
      },
      vaultFileBase64Provider: () {
        try {
          return base64Encode(utf8.encode(repository.exportEncryptedVault()));
        } catch (_) {
          return null;
        }
      },
      onSaveCredential: (record) async {
        await repository.upsert(
          existing: null,
          groupId: 'default',
          title: record.title,
          username: record.username,
          password: record.password,
          url: record.urls.isNotEmpty ? record.urls.first : '',
          notes: record.notes,
          tags: record.tags,
          totp: record.totpSecret == null || record.totpSecret!.isEmpty
              ? null
              : TotpConfig(secret: record.totpSecret!),
          favorite: false,
        );
        return true;
      },
    );

    return AppDependencies._(
      vaultViewModel: vaultViewModel,
      webDavSettingsViewModel: WebDavSettingsViewModel(
        repository: webDavRepository,
        onConfigurationSaved: vaultViewModel.requestAutoSync,
      ),
      backupViewModel: BackupViewModel(
        repository: backupRepository,
        vaultViewModel: vaultViewModel,
      ),
      autofillCoordinator: autofillCoordinator,
    );
  }
}
