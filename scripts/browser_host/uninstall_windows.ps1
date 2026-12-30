<#
.SYNOPSIS
    PineVault 松匣 —— Native Messaging Host（app.pinevault.bridge）Windows 卸载脚本。

.DESCRIPTION
    仅删除本 Host 对应的 manifest JSON、HKCU 注册表项与 wrapper / 二进制；
    不删除浏览器厂商父键，也不触碰主 App 的其它数据。

.EXAMPLE
    .\uninstall_windows.ps1

.EXAMPLE
    .\uninstall_windows.ps1 -UserBase $env:TEMP\pv-host-test -DryRun
#>

[CmdletBinding()]
param(
    [string]$UserBase,
    [switch]$DryRun,
    [string[]]$Browser
)

$ErrorActionPreference = 'Stop'

$HostName = 'app.pinevault.bridge'

$BrowserTable = [ordered]@{
    'chrome'   = 'Software\Google\Chrome\NativeMessagingHosts'
    'edge'     = 'Software\Microsoft\Edge\NativeMessagingHosts'
    'chromium' = 'Software\Chromium\NativeMessagingHosts'
    'brave'    = 'Software\BraveSoftware\Brave-Browser\NativeMessagingHosts'
    'firefox'  = 'Software\Mozilla\NativeMessagingHosts'
}
$DefaultBrowsers = @('chrome', 'edge', 'chromium', 'brave', 'firefox')

function Write-Log([string]$Message) { Write-Host $Message }

if ($UserBase) { $Root = Resolve-Path $UserBase } else { $Root = $env:LOCALAPPDATA }
$DataDir = Join-Path $Root 'PineVault'
$BinDir = Join-Path $DataDir 'bin'
$ManifestDir = Join-Path $DataDir 'NativeMessagingHosts'
if (-not $Browser -or $Browser.Count -eq 0) { $Browser = $DefaultBrowsers }

Write-Log "== 卸载 Native Host '$HostName'（DryRun=$DryRun）"

foreach ($name in $Browser) {
    $regParent = $BrowserTable[$name]
    if (-not $regParent) { continue }

    $manifestPath = Join-Path $ManifestDir "$HostName.json"
    if (Test-Path $manifestPath) {
        Write-Log "  删除 manifest: $manifestPath"
        if (-not $DryRun) { Remove-Item $manifestPath -Force }
    }
    else {
        Write-Log "  不存在: $manifestPath"
    }

    $regSubkey = "HKCU:\$regParent\$HostName"
    Write-Log "  registry: remove $regSubkey"
    if (-not $DryRun) {
        Remove-Item -Path $regSubkey -Recurse -Force -ErrorAction SilentlyContinue
    }
}

foreach ($name in @('pinevault-native-host.cmd', 'pinevault-native-host.real.exe')) {
    $f = Join-Path $BinDir $name
    if (Test-Path $f) {
        Write-Log "  删除文件: $f"
        if (-not $DryRun) { Remove-Item $f -Force }
    }
}

if ((-not $DryRun) -and (Test-Path $BinDir) -and -not (Get-ChildItem $BinDir)) {
    Remove-Item $BinDir -Force
    Write-Log "  移除空目录: $BinDir"
}

Write-Log '完成。'
