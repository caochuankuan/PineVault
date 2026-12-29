import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';

import 'app/app_dependencies.dart';
import 'app/autofill_app.dart';
import 'app/pine_vault_app.dart';
import 'data/services/native_autofill_service.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  await _migrateMacosSandboxVaultIfNeeded();
  final dependencies = await AppDependencies.create();
  await dependencies.vaultViewModel.initialize();
  dependencies.autofillCoordinator.attachToViewModel(
    dependencies.vaultViewModel,
  );
  unawaited(dependencies.autofillCoordinator.start());
  runApp(
    PineVaultApp(
      vaultViewModel: dependencies.vaultViewModel,
      webDavSettingsViewModel: dependencies.webDavSettingsViewModel,
      backupViewModel: dependencies.backupViewModel,
      autofillCoordinator: dependencies.autofillCoordinator,
    ),
  );
}

/// 从早期沙盒版（`--sandbox true`）迁移数据到当前非沙盒数据目录。
///
/// 只在目标目录尚无真实库（空库 < 4KB）而旧沙盒容器内存在真实 `vault.pvlt` 时
/// 执行一次；旧沙盒容器原件保留不动，目标已有内容先整体改名备份，不删除任何数据。
Future<void> _migrateMacosSandboxVaultIfNeeded() async {
  if (!Platform.isMacOS) return;
  final home = Platform.environment['HOME'];
  if (home == null || home.isEmpty) return;
  final support = await getApplicationSupportDirectory();
  if (!support.path.startsWith('$home/')) return;
  final relativeSupport = support.path.substring(home.length + 1);
  final source = Directory(
    '$home/Library/Containers/app.pinevault.client/Data/$relativeSupport/PineVault',
  );
  final destination = Directory('${support.path}/PineVault');
  final sourceVault = File('${source.path}/vault.pvlt');
  final destinationVault = File('${destination.path}/vault.pvlt');
  if (!sourceVault.existsSync()) return;
  final sourceSize = sourceVault.lengthSync();
  if (destinationVault.existsSync() &&
      (destinationVault.lengthSync() >= 4096 ||
          destinationVault.lengthSync() >= sourceSize)) {
    return;
  }
  if (destination.existsSync()) {
    final stamp = DateTime.now().millisecondsSinceEpoch;
    await destination.rename('${destination.parent.path}/PineVault.backup-$stamp');
  }
  await destination.create(recursive: true);
  await _copyDirectoryContents(source, destination);
}

Future<void> _copyDirectoryContents(Directory source, Directory destination) async {
  for (final entry in source.listSync()) {
    final name = entry.uri.pathSegments.where((s) => s.isNotEmpty).last;
    if (name == '.DS_Store') continue;
    final targetPath = '${destination.path}/$name';
    if (entry is File) {
      await entry.copy(targetPath);
    } else if (entry is Directory) {
      final sub = Directory(targetPath)..createSync(recursive: true);
      await _copyDirectoryContents(entry, sub);
    }
  }
}

@pragma('vm:entry-point')
Future<void> autofillEntryPoint() async {
  WidgetsFlutterBinding.ensureInitialized();
  final request = await NativeAutofillAuth.request();
  final dependencies = await AppDependencies.create(enableVaultSync: false);
  await dependencies.vaultViewModel.initialize();
  runApp(
    AutofillApp(vaultViewModel: dependencies.vaultViewModel, request: request),
  );
}
