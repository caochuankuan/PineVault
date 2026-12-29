import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pine_vault/data/services/browser_extension_installer.dart';

void main() {
  late Directory tempDir;
  late String applicationSupportDir;
  final List<List<String>> openedCommands = [];

  Future<ProcessResult> fakeRunner(
    String executable,
    List<String> args,
  ) async {
    openedCommands.add([executable, ...args]);
    return ProcessResult(0, 0, '', '');
  }

  setUp(() async {
    tempDir = await Directory.systemTemp.createTemp('pv_ext_installer_test_');
    applicationSupportDir = '${tempDir.path}/Application Support';
    openedCommands.clear();
  });

  tearDown(() async {
    if (await tempDir.exists()) {
      await tempDir.delete(recursive: true);
    }
  });

  BrowserExtensionInstaller buildInstaller({String? hostBin}) {
    return BrowserExtensionInstaller(
      applicationSupportDir: applicationSupportDir,
      extensionSourceDirOverride: 'browser-extension',
      nativeHostBinaryOverride: hostBin,
      processRunner: fakeRunner,
    );
  }

  test('固定公钥推导出预期固定扩展 ID（与 Chromium 算法一致）', () {
    final m = jsonDecode(
      File('browser-extension/manifest.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    final id = BrowserExtensionInstaller.deriveExtensionId(m['key'] as String);
    expect(id, 'ccebdldgdladcjiiieeccbchnodlknai');
    expect(RegExp(r'^[a-p]{32}$').hasMatch(id), isTrue);
  });

  test('一键安装：释放固定 ID 扩展、配置 Native Host/token/浏览器白名单并打开引导', () async {
    final installer = buildInstaller();
    final result = await installer.install(
      browserKeys: ['chrome', 'edge'],
    );

    expect(result.extensionId, 'ccebdldgdladcjiiieeccbchnodlknai');
    expect(result.configuredBrowsers, ['Google Chrome', 'Microsoft Edge']);
    expect(result.extensionDir.startsWith(applicationSupportDir), isTrue);
    expect(result.extensionDir.contains('/Documents/'), isFalse);

    // 扩展目录就绪，且不含 tests / 隐藏文件。
    final dest = Directory(result.extensionDir);
    expect(File('${dest.path}/manifest.json').existsSync(), isTrue);
    expect(Directory('${dest.path}/tests').existsSync(), isFalse);
    expect(Directory('${dest.path}/src/background').existsSync(), isTrue);

    // wrapper 与真实二进制可执行，且 wrapper 指向 Application Support 下 token。
    final wrapper = File(result.nativeHostWrapperPath);
    expect(wrapper.existsSync(), isTrue);
    final real = File('${wrapper.parent.path}/pinevault-native-host.real');
    expect(real.existsSync(), isTrue);
    final wrapperText = wrapper.readAsStringSync();
    expect(wrapperText, contains(r'$_DATA/bridge_token'));
    expect(wrapperText, contains('pinevault-native-host.real'));
    expect(FileStat.statSync(wrapper.path).mode & 0x1FF, 0x1ED); // 0755

    // token 已生成且权限 0600。
    final tokenFile = File('${wrapper.parent.parent.path}/bridge_token');
    expect(tokenFile.existsSync(), isTrue);
    final tokenMode = FileStat.statSync(tokenFile.path).mode & 0x1FF;
    expect(tokenMode, 0x180); // 0600

    // 两个浏览器的 NativeMessagingHosts 配置精确包含固定 ID。
    for (final b in [installer.browserByKey('chrome')!, installer.browserByKey('edge')!]) {
      final mf = File(installer.nativeHostManifestPathFor(b));
      expect(mf.existsSync(), isTrue);
      final m = jsonDecode(mf.readAsStringSync()) as Map<String, dynamic>;
      expect(m['name'], 'app.pinevault.bridge');
      expect(m['type'], 'stdio');
      expect(m['path'], result.nativeHostWrapperPath);
      expect(m['allowed_origins'], [
        'chrome-extension://ccebdldgdladcjiiieeccbchnodlknai/',
      ]);
    }

    // 已触发打开浏览器扩展页与 Finder 定位（mock 不弹窗）。
    expect(openedCommands.any((c) => c[1] == '-a' && c[3] == 'chrome://extensions'), isTrue);
    expect(openedCommands.any((c) => c[1] == '-R' && c[2] == result.extensionDir), isTrue);

    // inspect 全部就绪。
    final statuses = await installer.inspect(browserKeys: ['chrome', 'edge']);
    expect(statuses.every((s) => s.extensionReady && s.nativeHostReady), isTrue);
    expect(await installer.readInstalledExtensionId(), result.extensionId);
  });

  test('重复安装幂等修复损坏配置；卸载只删本程序的 manifest 不碰其它配置', () async {
    final installer = buildInstaller();
    await installer.install(browserKeys: ['chrome']);

    // 人为破坏白名单后，inspect 应检出未就绪，重新 install 后修复。
    final chromeMf = File(
      installer.nativeHostManifestPathFor(installer.browserByKey('chrome')!),
    );
    final broken = jsonDecode(chromeMf.readAsStringSync()) as Map<String, dynamic>;
    broken['allowed_origins'] = ['chrome-extension://aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/'];
    chromeMf.writeAsStringSync(jsonEncode(broken));
    var st = await installer.inspect(browserKeys: ['chrome']);
    expect(st.single.nativeHostReady, isFalse);

    await installer.install(browserKeys: ['chrome'], openBrowserPages: false);
    st = await installer.inspect(browserKeys: ['chrome']);
    expect(st.single.nativeHostReady, isTrue);

    // 同目录其它 Host 文件不应被误删。
    final otherMf = File('${chromeMf.parent.path}/com.other.host.json');
    otherMf.writeAsStringSync('{"name":"com.other.host"}');

    final removed = await installer.uninstallNativeHost(browserKeys: ['chrome']);
    expect(removed, ['Google Chrome']);
    expect(chromeMf.existsSync(), isFalse);
    expect(otherMf.existsSync(), isTrue);
    st = await installer.inspect(browserKeys: ['chrome']);
    expect(st.single.nativeHostReady, isFalse);
  });

  test('自定义浏览器：个人资料路径规整与 NativeMessagingHosts 白名单写入', () async {
    expect(
      BrowserExtensionInstaller.userDataDirFromProfilePath(
        '/Users/a/Library/Application Support/Quark/Default/ ',
      ),
      '/Users/a/Library/Application Support/Quark',
    );
    expect(
      BrowserExtensionInstaller.userDataDirFromProfilePath(
        r'C:\Users\a\QQBrowser\Profile 1',
      ),
      r'C:\Users\a\QQBrowser',
    );
    expect(
      BrowserExtensionInstaller.userDataDirFromProfilePath('/Users/a/Library/Application Support/QQBrowser2'),
      '/Users/a/Library/Application Support/QQBrowser2',
    );

    final installer = buildInstaller();
    final customUserData = '${tempDir.path}/QuarkData';
    final result = await installer.install(
      browserKeys: const [],
      customProfilePaths: ['$customUserData/Default'],
      openBrowserPages: true,
    );
    expect(result.configuredBrowsers, isEmpty);

    final mf = File(
      BrowserExtensionInstaller.customNativeHostManifestPath('$customUserData/Default'),
    );
    expect(mf.existsSync(), isTrue);
    expect(mf.path, '$customUserData/NativeMessagingHosts/app.pinevault.bridge.json');
    final m = jsonDecode(mf.readAsStringSync()) as Map<String, dynamic>;
    expect(m['name'], 'app.pinevault.bridge');
    expect(m['path'], result.nativeHostWrapperPath);
    expect(m['allowed_origins'], [
      'chrome-extension://ccebdldgdladcjiiieeccbchnodlknai/',
    ]);
    // 自定义配置同样释放扩展并在 Finder 定位，不盲开未指定浏览器。
    expect(File('${result.extensionDir}/manifest.json').existsSync(), isTrue);
    expect(openedCommands.any((c) => c[1] == '-R' && c[2] == result.extensionDir), isTrue);
    expect(openedCommands.any((c) => c[1] == '-a'), isFalse);
  });
}
