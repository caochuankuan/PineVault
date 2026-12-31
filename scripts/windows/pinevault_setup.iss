#define SourceDir GetEnv("PV_SOURCE_DIR")
#define PluginServerDir GetEnv("PV_PLUGIN_SERVER_DIR")
#define MsixDir GetEnv("PV_MSIX_DIR")
#define OutDir GetEnv("PV_OUT_DIR")
#define IconFile GetEnv("PV_ICON_FILE")
#define ExtSourceDir GetEnv("PV_EXT_SOURCE_DIR")
#define NativeHostDir GetEnv("PV_NATIVE_HOST_DIR")

[Setup]
AppId=3D3E5C36-B965-4FBE-8712-8A7ADFCE25A8
AppName=松匣
AppVersion=1.0.10
AppPublisher=松匣
AppPublisherURL=https://github.com/caochuankuan/PineVault
VersionInfoVersion=1.0.10.0
DefaultDirName={autopf}\PineVault
DefaultGroupName=松匣
DisableProgramGroupPage=yes
OutputDir={#OutDir}
OutputBaseFilename=Songxia-Windows-Setup
SetupIconFile={#IconFile}
Compression=lzma2
SolidCompression=yes
WizardStyle=modern
PrivilegesRequired=admin
ArchitecturesAllowed=x64compatible
ArchitecturesInstallIn64BitMode=x64compatible

[Tasks]
Name: "desktopicon"; Description: "创建桌面快捷方式"; GroupDescription: "附加任务:"; Flags: checkedonce

[Languages]
Name: "english"; MessagesFile: "compiler:Default.isl"

[Files]
Source: "{#SourceDir}\*"; DestDir: "{app}"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "{#PluginServerDir}\pinevault_webauthn_server.exe"; DestDir: "{app}\webauthn"; Flags: ignoreversion
Source: "{#ExtSourceDir}\*"; DestDir: "{app}\browser-extension"; Excludes: "tests\*,node_modules\*,.git*"; Flags: ignoreversion recursesubdirs createallsubdirs
Source: "{#NativeHostDir}\pinevault-native-host.exe"; DestDir: "{app}\native-host"; Flags: ignoreversion
Source: "{#MsixDir}\PineVault.WebAuthnPlugin_1.0.10.0_x64.msix"; DestDir: "{tmp}"; Flags: deleteafterinstall
Source: "{#MsixDir}\PineVaultDev.cer"; DestDir: "{tmp}"; Flags: deleteafterinstall
Source: "{#IconFile}"; DestDir: "{app}"; DestName: "app_icon_v3.ico"; Flags: ignoreversion

[Icons]
Name: "{group}\松匣"; Filename: "{app}\Songxia.exe"; IconFilename: "{app}\app_icon_v3.ico"
Name: "{autodesktop}\松匣"; Filename: "{app}\Songxia.exe"; IconFilename: "{app}\app_icon_v3.ico"; Tasks: desktopicon

[Run]
Filename: "{app}\Songxia.exe"; Description: "立即启动松匣"; Flags: nowait postinstall skipifsilent

[Code]
procedure CurStepChanged(CurStep: TSetupStep);
var
  PsScript: String;
  PsPath: String;
  TmpDir: String;
  AppDir: String;
  LogPath: String;
  ResultCode: Integer;
begin
  if CurStep = ssPostInstall then
  begin
    TmpDir := ExpandConstant('{tmp}');
    AppDir := ExpandConstant('{app}');
    PsPath := TmpDir + '\install_webauthn_plugin.ps1';
    LogPath := AppDir + '\webauthn-plugin-install.log';

    PsScript :=
      '$ErrorActionPreference = "Stop"' + #13#10 +
      '$log = "' + LogPath + '"' + #13#10 +
      'function Write-Log($m) { Add-Content -Path $log -Value ((Get-Date -Format "s") + " " + $m) -Encoding UTF8 }' + #13#10 +
      'try {' + #13#10 +
      '  Import-Certificate -FilePath "' + TmpDir + '\PineVaultDev.cer" -CertStoreLocation Cert:\LocalMachine\TrustedPeople | Out-Null' + #13#10 +
      '  Write-Log "Imported self-signed cert to LocalMachine\TrustedPeople."' + #13#10 +
      '  Add-AppxPackage -Path "' + TmpDir + '\PineVault.WebAuthnPlugin_1.0.10.0_x64.msix" -ForceApplicationShutdown' + #13#10 +
      '  Write-Log "Add-AppxPackage succeeded."' + #13#10 +
      '} catch {' + #13#10 +
      '  Write-Log ("Plugin MSIX install failed: " + $_.Exception.Message)' + #13#10 +
      '  exit 20' + #13#10 +
      '}' + #13#10 +
      '$pkg = Get-AppxPackage -Name PineVault.WebAuthnPlugin' + #13#10 +
      'if ($pkg) {' + #13#10 +
      '  $serverExe = Join-Path $pkg.InstallLocation "pinevault_webauthn_server.exe"' + #13#10 +
      '  $out = & $serverExe --register b5a1a000-00a1-40a1-9a50-000000000001 2>&1 | Out-String' + #13#10 +
      '  $code = $LASTEXITCODE' + #13#10 +
      '  Write-Log ("--register exit=" + $code + " output: " + $out)' + #13#10 +
      '  if ($code -ne 0) { exit $code }' + #13#10 +
      '} else { exit 21 }' + #13#10 +
      'exit 0' + #13#10;

    SaveStringToFile(PsPath, PsScript, False);

    if not Exec('powershell.exe', '-NoProfile -ExecutionPolicy Bypass -File "' + PsPath + '"', '', SW_HIDE, ewWaitUntilTerminated, ResultCode) then
    begin
      MsgBox('松匣主程序已安装，但插件安装脚本无法启动。详情可查看：' + LogPath, mbInformation, MB_OK);
    end
    else if ResultCode <> 0 then
    begin
      MsgBox('松匣主程序已安装，但 WebAuthn 插件包部署或平台注册未完成（退出码 ' + IntToStr(ResultCode) + '）。' + #13#10 +
             '详细原因已写入日志：' + LogPath + #13#10 +
             '请确认系统为 Windows 11 24H2 (Build 26100.6725+) 后再重试。', mbInformation, MB_OK);
    end;

    // Force Windows to drop the stale cached icon for the desktop shortcut.
    Exec(ExpandConstant('{sys}\ie4uinit.exe'), '-ClearIconCache', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
    Exec(ExpandConstant('{sys}\ie4uinit.exe'), '-show', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  end;
end;

procedure CurUninstallStepChanged(CurUninstallStep: TUninstallStep);
var
  ResultCode: Integer;
begin
  if CurUninstallStep = usPostUninstall then
  begin
    Exec('powershell.exe', '-NoProfile -ExecutionPolicy Bypass -Command "Get-AppxPackage -Name PineVault.WebAuthnPlugin | Remove-AppxPackage -ErrorAction SilentlyContinue"', '', SW_HIDE, ewWaitUntilTerminated, ResultCode);
  end;
end;
