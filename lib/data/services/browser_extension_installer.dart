import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import 'local_ipc_service.dart';

/// 支持的 macOS 浏览器描述（Chrome / Edge / Brave / Chromium）。
class MacBrowserTarget {
  const MacBrowserTarget({
    required this.key,
    required this.displayName,
    required this.appName,
    required this.appBundleName,
    required this.extensionsUrl,
    required this.nativeMessagingSubdir,
  });

  /// 内部标识（如 chrome / edge / brave / arc / yandex）。
  final String key;

  /// UI 展示名称（如 Google Chrome）。
  final String displayName;

  /// `open -a` 使用的 App 名称。
  final String appName;

  /// `/Applications` 或 `~/Applications` 下的 `.app` 包名。
  final String appBundleName;

  /// 扩展管理页地址（如 chrome://extensions）。
  final String extensionsUrl;

  /// 相对 `<Application Support>` 的 NativeMessagingHosts 目录路径。
  final String nativeMessagingSubdir;
}

/// 一键安装 / 配置执行结果。
class BrowserExtensionInstallResult {
  const BrowserExtensionInstallResult({
    required this.extensionDir,
    required this.extensionId,
    required this.nativeHostWrapperPath,
    required this.configuredBrowsers,
    required this.messages,
  });

  final String extensionDir;
  final String extensionId;
  final String nativeHostWrapperPath;
  final List<String> configuredBrowsers;
  final List<String> messages;
}

/// 单个浏览器当前的配置状态。
class BrowserExtensionTargetStatus {
  const BrowserExtensionTargetStatus({
    required this.browser,
    required this.isAppInstalled,
    required this.extensionReady,
    required this.nativeHostReady,
    required this.nativeHostManifestPath,
  });

  final MacBrowserTarget browser;
  final bool isAppInstalled;
  final bool extensionReady;
  final bool nativeHostReady;
  final String nativeHostManifestPath;
}

typedef ProcessRunner = Future<ProcessResult> Function(
  String executable,
  List<String> arguments,
);

/// macOS 浏览器扩展一键安装与 Native Messaging 配置器。
///
/// 解决手工安装的四类繁琐步骤：
/// 1. 扩展释放到固定非 Documents 保护目录（避开 macOS TCC 对 Documents 下可执行文件的拦截），
///    并依靠 manifest `key` 保持**固定扩展 ID**，白名单一次写好不再变动；
/// 2. 自动安装 Native Host wrapper + 真实二进制，并与主 App 共享同一个 bridge_token；
/// 3. 自动写入所选浏览器的 NativeMessagingHosts manifest（白名单即固定扩展 ID）；
/// 4. 自动打开浏览器扩展页并在 Finder 选中扩展文件夹，用户只需开启开发者模式并拖入。
///
/// 所有目录参数均可注入，便于在临时目录做完整单元测试而不触碰真实系统目录。
class BrowserExtensionInstaller {
  BrowserExtensionInstaller({
    String? homeDirectory,
    String? applicationSupportDir,
    String? appBundleResourcesDir,
    this.repoRootDir,
    ProcessRunner? processRunner,
    this.nativeHostBinaryOverride,
    this.extensionSourceDirOverride,
  }) : appBundleResourcesDir = appBundleResourcesDir ?? _bundleResourcesDirOfExecutable(),
       _applicationSupportDir = applicationSupportDir ??
            (Platform.isWindows && homeDirectory == null
                ? (Platform.environment['APPDATA'] ?? '')
                : (homeDirectory != null && homeDirectory.isNotEmpty
                    ? '$homeDirectory/Library/Application Support'
                    : '${Platform.environment['HOME'] ?? ''}/Library/Application Support')),
       _processRunner = processRunner ?? _defaultProcessRunner;

  static const String nativeHostName = 'app.pinevault.bridge';
  static const String nativeHostDescription =
      'PineVault 松匣本地密码库浏览器桥接 Host（stdio Native Messaging）。';

  static const List<MacBrowserTarget> supportedBrowsers = [
    MacBrowserTarget(
      key: 'chrome',
      displayName: 'Google Chrome',
      appName: 'Google Chrome',
      appBundleName: 'Google Chrome.app',
      extensionsUrl: 'chrome://extensions',
      nativeMessagingSubdir: 'Google/Chrome/NativeMessagingHosts',
    ),
    MacBrowserTarget(
      key: 'edge',
      displayName: 'Microsoft Edge',
      appName: 'Microsoft Edge',
      appBundleName: 'Microsoft Edge.app',
      extensionsUrl: 'edge://extensions',
      nativeMessagingSubdir: 'Microsoft Edge/NativeMessagingHosts',
    ),
    MacBrowserTarget(
      key: 'brave',
      displayName: 'Brave',
      appName: 'Brave Browser',
      appBundleName: 'Brave Browser.app',
      extensionsUrl: 'brave://extensions',
      nativeMessagingSubdir: 'BraveSoftware/Brave-Browser/NativeMessagingHosts',
    ),
    MacBrowserTarget(
      key: 'chromium',
      displayName: 'Chromium',
      appName: 'Chromium',
      appBundleName: 'Chromium.app',
      extensionsUrl: 'chrome://extensions',
      nativeMessagingSubdir: 'Chromium/NativeMessagingHosts',
    ),
    MacBrowserTarget(
      key: 'arc',
      displayName: 'Arc',
      appName: 'Arc',
      appBundleName: 'Arc.app',
      extensionsUrl: 'arc://extensions',
      nativeMessagingSubdir: 'Arc/User Data/NativeMessagingHosts',
    ),
    MacBrowserTarget(
      key: 'vivaldi',
      displayName: 'Vivaldi',
      appName: 'Vivaldi',
      appBundleName: 'Vivaldi.app',
      extensionsUrl: 'vivaldi://extensions',
      nativeMessagingSubdir: 'Vivaldi/NativeMessagingHosts',
    ),
    MacBrowserTarget(
      key: 'opera',
      displayName: 'Opera',
      appName: 'Opera',
      appBundleName: 'Opera.app',
      extensionsUrl: 'opera://extensions',
      nativeMessagingSubdir: 'com.operasoftware.Opera/NativeMessagingHosts',
    ),
    MacBrowserTarget(
      key: 'yandex',
      displayName: 'Yandex Browser',
      appName: 'Yandex',
      appBundleName: 'Yandex.app',
      extensionsUrl: 'chrome://extensions',
      nativeMessagingSubdir: 'Yandex/YandexBrowser/NativeMessagingHosts',
    ),
  ];

  final String _applicationSupportDir;
  final String? appBundleResourcesDir;

  /// 未显式注入时，从 .app/Contents/MacOS/<可执行文件> 推导 Contents/Resources。
  static String? _bundleResourcesDirOfExecutable() {
    if (Platform.isWindows) {
      final dir = File(Platform.resolvedExecutable).parent.path;
      return File('$dir/browser-extension/manifest.json').existsSync() ? dir : null;
    }
    final resources = '${File(Platform.resolvedExecutable).parent.parent.path}/Resources';
    return File('$resources/browser-extension/manifest.json').existsSync() ? resources : null;
  }
  final String? repoRootDir;
  final ProcessRunner _processRunner;

  /// 显式指定 Native Host 二进制路径（测试或脚本用）。
  final String? nativeHostBinaryOverride;

  /// 显式指定扩展源目录路径（测试或脚本用）。
  final String? extensionSourceDirOverride;

  /// PineVault 数据目录（存扩展副本、bin、bridge_token）。
  String get dataDir => '$_applicationSupportDir/PineVault';

  /// 浏览器加载用的扩展目录（落在非 Documents 保护目录）。
  String get extensionInstallDir => '$dataDir/browser-extension/chrome';

  /// 固定 ID 扩展的 Native Host wrapper 路径。
  String get nativeHostWrapperPath =>
      Platform.isWindows
          ? '$dataDir/bin/pinevault-native-host.exe'
          : '$dataDir/bin/pinevault-native-host';

  String get _nativeHostRealPath =>
      '$dataDir/bin/pinevault-native-host.real';

  String get _tokenPath => '$dataDir/bridge_token';

  /// 按 Chrome 规则从 manifest `key`（base64 DER SPKI）推导固定 32 位扩展 ID。
  static String deriveExtensionId(String publicKeyBase64) {
    final spki = base64.decode(publicKeyBase64.trim());
    final digest = sha256.convert(spki).bytes;
    const alphabet = 'abcdefghijklmnop';
    final buffer = StringBuffer();
    for (var i = 0; i < 16; i++) {
      final byte = digest[i];
      buffer.write(alphabet[byte >> 4]);
      buffer.write(alphabet[byte & 0x0f]);
    }
    return buffer.toString();
  }

  static Future<ProcessResult> _defaultProcessRunner(
    String executable,
    List<String> arguments,
  ) =>
      Process.run(executable, arguments);

  MacBrowserTarget? browserByKey(String key) {
    for (final b in supportedBrowsers) {
      if (b.key == key) return b;
    }
    return null;
  }

  /// 本机实际安装了的受支持浏览器（扫描 /Applications 与 ~/Applications）。
  static const List<String> windowsBrowserKeys = [
    'chrome',
    'edge',
    'brave',
    'chromium',
  ];

  static const Map<String, String> _winNativeHostRegSubkeys = {
    'chrome': r'HKCU\Software\Google\Chrome\NativeMessagingHosts\app.pinevault.bridge',
    'edge': r'HKCU\Software\Microsoft\Edge\NativeMessagingHosts\app.pinevault.bridge',
    'brave': r'HKCU\Software\BraveSoftware\Brave-Browser\NativeMessagingHosts\app.pinevault.bridge',
    'chromium': r'HKCU\Software\Chromium\NativeMessagingHosts\app.pinevault.bridge',
  };

  static String? _winBrowserExePath(String key) {
    final pf = Platform.environment['ProgramFiles'] ?? r'C:\Program Files';
    final pfx86 =
        Platform.environment['ProgramFiles(x86)'] ?? r'C:\Program Files (x86)';
    final local = Platform.environment['LOCALAPPDATA'] ?? '';
    final candidates = switch (key) {
      'chrome' => [
          '$pf/Google/Chrome/Application/chrome.exe',
          '$pfx86/Google/Chrome/Application/chrome.exe',
          if (local.isNotEmpty) '$local/Google/Chrome/Application/chrome.exe',
        ],
      'edge' => [
          '$pfx86/Microsoft/Edge/Application/msedge.exe',
          '$pf/Microsoft/Edge/Application/msedge.exe',
        ],
      'brave' => [
          '$pf/BraveSoftware/Brave-Browser/Application/brave.exe',
          '$pfx86/BraveSoftware/Brave-Browser/Application/brave.exe',
          if (local.isNotEmpty) '$local/BraveSoftware/Brave-Browser/Application/brave.exe',
        ],
      'chromium' => [
          if (local.isNotEmpty) '$local/Chromium/Application/chrome.exe',
          '$pf/Chromium/Application/chrome.exe',
        ],
      _ => const <String>[],
    };
    for (final path in candidates) {
      if (File(path).existsSync()) return path;
    }
    return null;
  }

  List<MacBrowserTarget> detectInstalledBrowsers() {
    if (Platform.isWindows) {
      return supportedBrowsers
          .where((b) =>
              windowsBrowserKeys.contains(b.key) &&
              _winBrowserExePath(b.key) != null)
          .toList(growable: false);
    }
    final home = (Platform.environment['HOME'] ?? '').trim();
    return supportedBrowsers.where((b) {
      return File('/Applications/${b.appBundleName}').existsSync() ||
          Directory('/Applications/${b.appBundleName}').existsSync() ||
          (home.isNotEmpty &&
              Directory('$home/Applications/${b.appBundleName}').existsSync());
    }).toList(growable: false);
  }

  /// 读取当前已安装扩展目录中的固定扩展 ID（未安装或读取失败返回 null）。
  Future<String?> readInstalledExtensionId() async {
    try {
      final f = File('$extensionInstallDir/manifest.json');
      if (!await f.exists()) return null;
      final m = jsonDecode(await f.readAsString());
      final key = m is Map<String, dynamic> ? m['key']?.toString() : null;
      if (key == null || key.isEmpty) return null;
      return deriveExtensionId(key);
    } catch (_) {
      return null;
    }
  }

  String nativeHostManifestPathFor(MacBrowserTarget browser) =>
      Platform.isWindows
          ? '$dataDir/NativeMessagingHosts/$nativeHostName.json'
          : '$_applicationSupportDir/${browser.nativeMessagingSubdir}/$nativeHostName.json';

  /// 从用户粘贴的「个人资料路径」规整出浏览器用户数据目录：
  /// 去掉首尾空白与末尾斜杠；末尾为 Default 或 Profile N 时去掉该子目录。
  static String userDataDirFromProfilePath(String rawPath) {
    var p = rawPath.trim();
    while (p.endsWith('/') || p.endsWith('\\')) {
      p = p.substring(0, p.length - 1);
    }
    final segments = p.split(RegExp(r'[/\\]'));
    if (segments.length > 1) {
      final last = segments.last;
      if (last.toLowerCase() == 'default' || RegExp(r'^Profile \d+$', caseSensitive: false).hasMatch(last)) {
        p = p.substring(0, p.length - last.length - 1);
      }
    }
    return p;
  }

  /// 自定义浏览器 Native Host manifest 应写入的位置。
  static String customNativeHostManifestPath(String rawProfilePath) =>
      '${userDataDirFromProfilePath(rawProfilePath)}/NativeMessagingHosts/$nativeHostName.json';

  /// 查询本机扩展与浏览器配置状态。
  Future<List<BrowserExtensionTargetStatus>> inspect({
    List<String>? browserKeys,
  }) async {
    if (Platform.isWindows) return _inspectWindows();
    final appDir = Directory(extensionInstallDir);
    final manifestFile = File('$extensionInstallDir/manifest.json');
    var extReady = false;
    if (await appDir.exists() && await manifestFile.exists()) {
      try {
        final m = jsonDecode(await manifestFile.readAsString());
        extReady = m is Map<String, dynamic> &&
            m['key'] != null &&
            m['manifest_version'] == 3;
      } catch (_) {
        extReady = false;
      }
    }
    final wrapperOk = await File(nativeHostWrapperPath).exists();
    final realOk = await File(_nativeHostRealPath).exists();

    final targets = browserKeys == null
        ? supportedBrowsers
        : [
            for (final k in browserKeys)
              if (browserByKey(k) != null) browserByKey(k)!,
          ];

    final result = <BrowserExtensionTargetStatus>[];
    for (final b in targets) {
      final manifestPath = nativeHostManifestPathFor(b);
      var hostReady = wrapperOk && realOk && await File(manifestPath).exists();
      if (hostReady) {
        try {
          final m = jsonDecode(await File(manifestPath).readAsString());
          final origins = (m['allowed_origins'] as List<Object?>? ?? const [])
              .map((e) => e.toString())
              .toList();
          // 进一步校验 manifest 的 key 推导出的固定 ID 在白名单内。
          var idOk = false;
          if (await manifestFile.exists()) {
            final extM = jsonDecode(await manifestFile.readAsString());
            final key = extM['key']?.toString() ?? '';
            if (key.isNotEmpty) {
              final id = deriveExtensionId(key);
              idOk = origins.contains('chrome-extension://$id/');
            }
          }
          hostReady = hostReady &&
              m['name'] == nativeHostName &&
              m['type'] == 'stdio' &&
              m['path'] == nativeHostWrapperPath &&
              idOk;
        } catch (_) {
          hostReady = false;
        }
      }
      result.add(
        BrowserExtensionTargetStatus(
          browser: b,
          isAppInstalled: detectInstalledBrowsers().any((x) => x.key == b.key),
          extensionReady: extReady,
          nativeHostReady: hostReady,
          nativeHostManifestPath: manifestPath,
        ),
      );
    }
    return result;
  }

  /// 一键准备扩展文件、Native Host、共享 token 与所选浏览器的白名单配置，
  /// 随后打开浏览器扩展管理页并在 Finder 中选中扩展文件夹（由用户拖拽完成加载）。
  Future<BrowserExtensionInstallResult> install({
    required List<String> browserKeys,
    bool openBrowserPages = true,
    List<String> customProfilePaths = const [],
  }) async {
    if (Platform.isWindows) {
      return _installWindows(
        browserKeys: browserKeys,
        openBrowserPages: openBrowserPages,
      );
    }
    final customDirs = customProfilePaths
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList(growable: false);
    if (browserKeys.isEmpty && customDirs.isEmpty) {
      throw ArgumentError('请至少选择一个要安装的浏览器');
    }
    final messages = <String>[];

    // 1. 解析源目录与源二进制。
    final extSource = await _locateExtensionSource();
    final manifestJson = jsonDecode(
      await File('${extSource.path}/manifest.json').readAsString(),
    ) as Map<String, dynamic>;
    final key = manifestJson['key']?.toString() ?? '';
    if (key.isEmpty) {
      throw StateError('扩展 manifest.json 缺少固定公钥 key，无法固定扩展 ID。');
    }
    final extensionId = deriveExtensionId(key);
    final hostBinary = await _locateNativeHostBinary(extSource.parent.path);

    // 2. 原子替换扩展目录（先写临时兄弟目录，成功后替换，避免残留旧文件）。
    final extParent = Directory('$dataDir/browser-extension');
    await extParent.create(recursive: true);
    final tmpDir = Directory('$dataDir/browser-extension/.chrome.tmp-$pid');
    if (await tmpDir.exists()) await tmpDir.delete(recursive: true);
    await tmpDir.create(recursive: true);
    await _copyExtensionTree(extSource, tmpDir);
    final destDir = Directory(extensionInstallDir);
    if (await destDir.exists()) {
      await destDir.delete(recursive: true);
    }
    await tmpDir.rename(extensionInstallDir);
    messages.add('扩展已释放到：$extensionInstallDir（固定 ID：$extensionId）');

    // 3. 复制 Native Host 二进制并生成 wrapper（与 Python 安装器逻辑一致）。
    final binDir = Directory('$dataDir/bin');
    await binDir.create(recursive: true);
    final realFile = File(_nativeHostRealPath);
    final realTmp = File('$_nativeHostRealPath.new-$pid');
    await hostBinary.copy(realTmp.path);
    if (await realFile.exists()) await realFile.delete();
    await realTmp.rename(realFile.path);
    await Process.run('chmod', ['0755', realFile.path]);

    final wrapperContent = _shellWrapperText();
    final wrapperTmp = File('$nativeHostWrapperPath.new-$pid');
    await wrapperTmp.writeAsString(wrapperContent, flush: true);
    if (await File(nativeHostWrapperPath).exists()) {
      await File(nativeHostWrapperPath).delete();
    }
    await wrapperTmp.rename(nativeHostWrapperPath);
    await Process.run('chmod', ['0755', nativeHostWrapperPath]);
    await Process.run('chmod', ['0700', dataDir]);
    messages.add('本机桥接程序（Native Host）已安装到非 Documents 目录');

    // 4. 确保主 App 与 Native Host 共享同一个 token（0600）。
    await FileIpcTokenStore(File(_tokenPath)).readOrCreateToken();
    await Process.run('chmod', ['0700', Directory(_tokenPath).parent.path]);

    // 5. 写入所选浏览器的 NativeMessagingHosts manifest。
    final configured = <String>[];
    for (final keyName in browserKeys) {
      final b = browserByKey(keyName);
      if (b == null) continue;
      final manifestPath = nativeHostManifestPathFor(b);
      final mf = File(manifestPath);
      await mf.parent.create(recursive: true);
      final payload = {
        'name': nativeHostName,
        'description': nativeHostDescription,
        'type': 'stdio',
        'path': nativeHostWrapperPath,
        'allowed_origins': ['chrome-extension://$extensionId/'],
      };
      await mf.writeAsString(
        '${const JsonEncoder.withIndent('  ').convert(payload)}\n',
        flush: true,
      );
      await Process.run('chmod', ['0644', mf.path]);
      configured.add(b.displayName);
      messages.add('已为 ${b.displayName} 配置通信白名单');

      if (openBrowserPages) {
        try {
          await _processRunner('open', ['-a', b.appName, b.extensionsUrl]);
        } catch (e) {
          messages.add('打开 ${b.displayName} 扩展页失败：$e');
        }
      }
    }

    // 6. 自定义浏览器（如国产 Chromium 浏览器）：按用户给定的个人资料/用户数据目录写入白名单。
    final manifestJsonText = jsonEncode({
      'name': nativeHostName,
      'description': nativeHostDescription,
      'type': 'stdio',
      'path': nativeHostWrapperPath,
      'allowed_origins': ['chrome-extension://$extensionId/'],
    });
    for (final rawPath in customDirs) {
      final mf = File(customNativeHostManifestPath(rawPath));
      await mf.parent.create(recursive: true);
      await mf.writeAsString(manifestJsonText, flush: true);
      await Process.run('chmod', ['0644', mf.path]);
      messages.add('已为自定义浏览器写入通信白名单：${mf.parent.path}');
    }

    if (openBrowserPages) {
      try {
        await _processRunner('open', ['-R', extensionInstallDir]);
      } catch (e) {
        messages.add('在 Finder 中定位扩展文件夹失败：$e');
      }
    }

    return BrowserExtensionInstallResult(
      extensionDir: extensionInstallDir,
      extensionId: extensionId,
      nativeHostWrapperPath: nativeHostWrapperPath,
      configuredBrowsers: configured,
      messages: messages,
    );
  }

  /// 卸载所选浏览器的本机 Native Host 注册配置（不碰用户其它扩展配置）。
  /// 浏览器内的扩展本体由用户在 chrome://extensions 页面移除。
  Future<List<String>> uninstallNativeHost({
    List<String>? browserKeys,
  }) async {
    if (Platform.isWindows) {
      final removed = <String>[];
      final keys = browserKeys ?? windowsBrowserKeys;
      for (final k in keys) {
        final regKey = _winNativeHostRegSubkeys[k];
        if (regKey == null) continue;
        final b = browserByKey(k);
        final res = await _processRunner('reg', ['delete', regKey, '/f']);
        if (res.exitCode == 0) {
          removed.add(b?.displayName ?? k);
        }
      }
      return removed;
    }
    final removed = <String>[];
    final keys = browserKeys ?? supportedBrowsers.map((b) => b.key).toList();
    for (final k in keys) {
      final b = browserByKey(k);
      if (b == null) continue;
      final mf = File(nativeHostManifestPathFor(b));
      if (!await mf.exists()) continue;
      try {
        final m = jsonDecode(await mf.readAsString());
        if (m is Map<String, dynamic> && m['name'] == nativeHostName) {
          await mf.delete();
          removed.add(b.displayName);
        }
      } catch (_) {
        // 非合法 JSON 且非本程序配置时不强删，保护用户文件。
      }
    }
    return removed;
  }

  /// 仅打开浏览器扩展管理页。
  Future<void> openExtensionsPage(MacBrowserTarget browser) async {
    if (Platform.isWindows) {
      final exe = _winBrowserExePath(browser.key);
      if (exe != null) {
        await _processRunner(exe, [browser.extensionsUrl]);
      } else {
        await _processRunner('explorer.exe', [browser.extensionsUrl]);
      }
      return;
    }
    await _processRunner('open', ['-a', browser.appName, browser.extensionsUrl]);
  }

  /// 在 Finder 中显示扩展安装目录。
  Future<void> revealExtensionFolder() async {
    if (Platform.isWindows) {
      final winPath = extensionInstallDir.replaceAll('/', '\\');
      await _processRunner('explorer.exe', ['/select,$winPath']);
      return;
    }
    await _processRunner('open', ['-R', extensionInstallDir]);
  }

  String _shellWrapperText() {
    return '''#!/bin/sh
# AUTO-GENERATED by PineVault BrowserExtensionInstaller. 请勿手工编辑。
set -eu
_HERE="\$(cd "\$(dirname "\$0")" && pwd)"
_REAL="\$_HERE/pinevault-native-host.real"
_DATA="\$(cd "\$_HERE/.." && pwd)"
exec "\$_REAL" --token-file="\$_DATA/bridge_token" "\$@"
''';
  }

  Future<List<BrowserExtensionTargetStatus>> _inspectWindows() async {
    final manifestFile = File('$extensionInstallDir/manifest.json');
    final extM = manifestFile.existsSync()
        ? jsonDecode(manifestFile.readAsStringSync())
        : null;
    final keyStr = extM is Map ? extM['key']?.toString() ?? '' : '';
    final expectedId = keyStr.isNotEmpty ? deriveExtensionId(keyStr) : '';
    final expectedOrigin = 'chrome-extension://$expectedId/';
    final hostMf = File(nativeHostManifestPathFor(supportedBrowsers.first));

    final hostBinOk = File(nativeHostWrapperPath).existsSync();
    var mfOk = false;
    if (await hostMf.exists()) {
      try {
        final m = jsonDecode(await hostMf.readAsString());
        final origins = (m['allowed_origins'] as List<Object?>? ?? const [])
            .map((e) => e.toString())
            .toList();
        final p1 = m['path']?.toString().replaceAll('/', '\\') ?? '';
        final p2 = nativeHostWrapperPath.replaceAll('/', '\\');
        mfOk = m['name'] == nativeHostName &&
            m['type'] == 'stdio' &&
            p1.toLowerCase() == p2.toLowerCase() &&
            origins.contains(expectedOrigin);
      } catch (_) {
        mfOk = false;
      }
    }

    final extReady = extM is Map &&
        extM['key'] != null &&
        extM['manifest_version'] == 3;

    final result = <BrowserExtensionTargetStatus>[];
    for (final key in windowsBrowserKeys) {
      final b = browserByKey(key)!;
      final regKey = _winNativeHostRegSubkeys[key]!;
      var regOk = false;
      try {
        final q = await _processRunner('reg', ['query', regKey, '/ve']);
        if (q.exitCode == 0) {
          final out = q.stdout.toString();
          regOk = out.contains('$nativeHostName.json');
        }
      } catch (_) {
        regOk = false;
      }
      result.add(BrowserExtensionTargetStatus(
        browser: b,
        isAppInstalled: _winBrowserExePath(key) != null,
        extensionReady: extReady,
        nativeHostReady: hostBinOk && mfOk && regOk,
        nativeHostManifestPath: nativeHostManifestPathFor(b),
      ));
    }
    return result;
  }

  Future<BrowserExtensionInstallResult> _installWindows({
    required List<String> browserKeys,
    required bool openBrowserPages,
  }) async {
    final extSource = await _locateExtensionSource();
    final destDir = Directory(extensionInstallDir);
    if (await destDir.exists()) await destDir.delete(recursive: true);
    await destDir.create(recursive: true);
    await _copyExtensionTree(extSource, destDir);

    final m = jsonDecode(
        await File('${destDir.path}/manifest.json').readAsString());
    final extensionId = deriveExtensionId(m['key']?.toString() ?? '');

    final hostSrc = await _locateNativeHostBinary(extSource.parent.path);
    final hostDest = File(nativeHostWrapperPath);
    await hostDest.parent.create(recursive: true);
    if (await hostDest.exists()) await hostDest.delete();
    await hostSrc.copy(hostDest.path);
    await FileIpcTokenStore(File(_tokenPath)).readOrCreateToken();

    final mf = File(nativeHostManifestPathFor(supportedBrowsers.first));
    await mf.parent.create(recursive: true);
    final exeWinPath = hostDest.absolute.path.replaceAll('/', '\\');
    final mfWinPath = mf.absolute.path.replaceAll('/', '\\');
    await mf.writeAsString(
      '${const JsonEncoder.withIndent('  ').convert({
            'name': nativeHostName,
            'description': nativeHostDescription,
            'type': 'stdio',
            'path': exeWinPath,
            'allowed_origins': ['chrome-extension://$extensionId/'],
          })}\n',
      encoding: utf8,
      flush: true,
    );

    final configured = <String>[];
    final messages = <String>[];
    for (final key in browserKeys) {
      final regKey = _winNativeHostRegSubkeys[key];
      if (regKey == null) continue;
      final b = browserByKey(key)!;
      final r = await _processRunner(
          'reg', ['add', regKey, '/ve', '/t', 'REG_SZ', '/d', mfWinPath, '/f']);
      if (r.exitCode == 0) {
        configured.add(b.displayName);
      } else {
        messages.add('${b.displayName} 写入注册表失败：${r.stderr}');
      }
      if (openBrowserPages) {
        try {
          await openExtensionsPage(b);
        } catch (e) {
          messages.add('打开 ${b.displayName} 扩展页失败：$e');
        }
      }
    }
    if (openBrowserPages) {
      try {
        await revealExtensionFolder();
      } catch (e) {
        messages.add('打开扩展文件夹失败：$e');
      }
    }
    messages.add('浏览器插件已释放、Native Host 与通信白名单已配置完成');

    return BrowserExtensionInstallResult(
      extensionDir: extensionInstallDir,
      extensionId: extensionId,
      nativeHostWrapperPath: nativeHostWrapperPath,
      configuredBrowsers: configured,
      messages: messages,
    );
  }

  Future<Directory> _locateExtensionSource() async {
    final candidates = <String>[
      ?extensionSourceDirOverride,
      if (appBundleResourcesDir != null)
        '$appBundleResourcesDir/browser-extension',
      ..._ancestorCandidates('browser-extension'),
    ];
    for (final path in candidates) {
      final dir = Directory(path);
      if (await File('${dir.path}/manifest.json').exists()) {
        return dir.absolute;
      }
    }
    throw StateError(
      '未找到内置浏览器扩展资源（manifest.json）。'
      '请确认松匣安装包包含 browser-extension，或在仓库内运行。',
    );
  }

  Future<File> _locateNativeHostBinary(String extSourceParent) async {
    final candidates = <String>[
      ?nativeHostBinaryOverride,
      if (Platform.isWindows && appBundleResourcesDir != null)
        '$appBundleResourcesDir/native-host/pinevault-native-host.exe',
      if (!Platform.isWindows && appBundleResourcesDir != null)
        '$appBundleResourcesDir/native-host/pinevault-native-host',
      '$extSourceParent/native/browser_host/target/release/pinevault-native-host',
      ..._ancestorCandidates(
        'native/browser_host/target/release/pinevault-native-host',
      ),
      ..._ancestorCandidates(
        'native/browser_host/target/debug/pinevault-native-host',
      ),
    ];
    for (final path in candidates) {
      final f = File(path);
      if (await f.exists()) return f.absolute;
    }
    throw StateError(
      '未找到 Native Host 可执行文件 pinevault-native-host。'
      '请先运行 cargo build --release --manifest-path native/browser_host/Cargo.toml，'
      '或使用包含内嵌资源的安装包。',
    );
  }

  List<String> _ancestorCandidates(String relativePath) {
    final roots = <String>{Directory.current.absolute.path};
    try {
      final scriptPath = Platform.script.toFilePath();
      if (scriptPath.isNotEmpty) {
        roots.add(File(scriptPath).parent.absolute.path);
      }
    } catch (_) {
      // 非 file: URI 忽略。
    }
    if (repoRootDir != null) roots.add(repoRootDir!);
    final results = <String>[];
    for (final start in roots) {
      var current = start;
      for (var i = 0; i < 8; i++) {
        results.add('$current/$relativePath');
        final parent = Directory(current).parent.path;
        if (parent == current) break;
        current = parent;
      }
    }
    return results;
  }

  Future<void> _copyExtensionTree(Directory source, Directory dest) async {
    await for (final entity in source.list(followLinks: false)) {
      final name = entity.path.split(Platform.pathSeparator).last;
      if (name.startsWith('.') || name == 'node_modules' || name == 'tests') {
        continue;
      }
      final targetPath = '${dest.path}/$name';
      if (entity is Directory) {
        final subDest = Directory(targetPath)..createSync(recursive: true);
        await _copyExtensionTree(entity, subDest);
      } else if (entity is File) {
        await entity.copy(targetPath);
      }
    }
  }
}
