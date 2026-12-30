<#
.SYNOPSIS
    PineVault 松匣 —— Native Messaging Host（app.pinevault.bridge）Windows 安装脚本。

.DESCRIPTION
    向 Chromium 家族（Chrome / Edge / Chromium / Brave）与 Firefox 注册 stdio Native Host。
    仅写 HKCU（当前用户）注册表，不要求管理员权限；manifest JSON 落在
    %LOCALAPPDATA%\PineVault\NativeMessagingHosts\。

.EXAMPLE
    .\install_windows.ps1 -ExtensionId aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa

.EXAMPLE
    .\install_windows.ps1 -UserBase $env:TEMP\pv-host-test -Binary C:\true.exe -DryRun
#>

[CmdletBinding()]
param(
    [string[]]$ExtensionId,
    [switch]$DevDefault,
    [string]$Binary,
    [string]$UserBase,
    [switch]$DryRun,
    [string[]]$Browser,
    [string]$ExtensionManifestDir = (Join-Path $PSScriptRoot '..\..\browser-extension'),
    [switch]$Uninstall
)

$ErrorActionPreference = 'Stop'

$HostName = 'app.pinevault.bridge'
$Description = 'PineVault 松匣本地密码库浏览器桥接 Host（stdio Native Messaging）。'
$DevDefaultId = 'a' * 32
$DefaultFirefoxId = 'pinevault@extension.local'

# 浏览器注册表表：family / 注册表父键（HKCU）。
$BrowserTable = [ordered]@{
    'chrome'   = @{ Family = 'chromium'; Reg = 'Software\Google\Chrome\NativeMessagingHosts' }
    'edge'     = @{ Family = 'chromium'; Reg = 'Software\Microsoft\Edge\NativeMessagingHosts' }
    'chromium' = @{ Family = 'chromium'; Reg = 'Software\Chromium\NativeMessagingHosts' }
    'brave'    = @{ Family = 'chromium'; Reg = 'Software\BraveSoftware\Brave-Browser\NativeMessagingHosts' }
    'firefox'  = @{ Family = 'firefox';  Reg = 'Software\Mozilla\NativeMessagingHosts' }
}
$DefaultBrowsers = @('chrome', 'edge', 'chromium', 'brave', 'firefox')

function Write-Log([string]$Message) { Write-Host $Message }

function Resolve-ChromiumIds {
    param([string[]]$Provided)

    $ids = New-Object System.Collections.Generic.List[string]
    if ($Provided) {
        foreach ($id in $Provided) {
            if ($id -notmatch '^[a-p0-9]{32}$') {
                throw "扩展 ID '$id' 非法：必须为 32 个字符（a-p 或 0-9）。"
            }
            $ids.Add($id)
        }
    }

    if ($ids.Count -eq 0 -and $ExtensionManifestDir) {
        $manifestPath = Join-Path $ExtensionManifestDir 'manifest.json'
        if (Test-Path $manifestPath) {
            $manifest = Get-Content $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($manifest.id -and ($manifest.id -match '^[a-p0-9]{32}$')) {
                $ids.Add($manifest.id)
            }
        }
    }

    if ($ids.Count -eq 0 -and $DevDefault) { $ids.Add($DevDefaultId) }

    if ($ids.Count -eq 0) {
        throw "未能解析出合法的 32 字符扩展 ID。请通过 -ExtensionId <ID> 显式指定（可多个），开发调试可加 -DevDefault。"
    }
    return $ids
}

function Resolve-FirefoxId {
    if (-not $ExtensionManifestDir) { return $DefaultFirefoxId }
    $ffPath = Join-Path $ExtensionManifestDir 'manifest.firefox.json'
    if (-not (Test-Path $ffPath)) { return $DefaultFirefoxId }
    $ff = Get-Content $ffPath -Raw -Encoding UTF8 | ConvertFrom-Json
    $geckoId = $ff.browser_specific_settings.gecko.id
    if ($geckoId) { return $geckoId }
    return $DefaultFirefoxId
}

function Build-Manifest {
    param([string]$Family, [string]$HostPath, [string[]]$ChromiumIds, [string]$FirefoxId)

    $manifest = [ordered]@{
        name        = $HostName
        description = $Description
        type        = 'stdio'
        path        = $HostPath
    }
    if ($Family -eq 'firefox') {
        $manifest['allowed_extensions'] = @($FirefoxId)
    }
    else {
        $origins = @($ChromiumIds | ForEach-Object { "chrome-extension://$_/" })
        $manifest['allowed_origins'] = $origins
    }
    return $manifest
}

# ---------------------------------------------------------------------------
# 路径解析
# ---------------------------------------------------------------------------

if ($UserBase) {
    $Root = Resolve-Path $UserBase
}
else {
    $Root = $env:LOCALAPPDATA
}
$DataDir = Join-Path $Root 'PineVault'
$BinDir = Join-Path $DataDir 'bin'
$ManifestDir = Join-Path $DataDir 'NativeMessagingHosts'

if (-not $Browser -or $Browser.Count -eq 0) { $Browser = $DefaultBrowsers }

# ---------------------------------------------------------------------------
# 卸载
# ---------------------------------------------------------------------------

if ($Uninstall) {
    Write-Log "== 卸载 Native Host '$HostName'（DryRun=$DryRun）"
    foreach ($name in $Browser) {
        $spec = $BrowserTable[$name]
        if (-not $spec) { continue }

        $manifestPath = Join-Path $ManifestDir "$HostName.json"
        if (Test-Path $manifestPath) {
            Write-Log "  删除 manifest: $manifestPath"
            if (-not $DryRun) { Remove-Item $manifestPath -Force }
        }

        $regSubkey = "HKCU:\$($spec.Reg)\$HostName"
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
    }
    Write-Log '完成。'
    return
}

# ---------------------------------------------------------------------------
# 安装
# ---------------------------------------------------------------------------

$ids = Resolve-ChromiumIds -Provided $ExtensionId
$firefoxId = Resolve-FirefoxId

if ($Binary) {
    $realBinary = $Binary
}
else {
    $realBinary = Join-Path $PSScriptRoot '..\..\native\browser_host\target\release\pinevault-native-host.exe'
}
if (-not (Test-Path $realBinary)) {
    throw "二进制不存在：$realBinary（可用 -Binary 指定）。"
}

Write-Log "== 安装 Native Host '$HostName'（DryRun=$DryRun）"
Write-Log "   数据目录：$DataDir"

if (-not $DryRun) {
    New-Item -ItemType Directory -Force -Path $BinDir | Out-Null
    New-Item -ItemType Directory -Force -Path $ManifestDir | Out-Null
}

$RealName = 'pinevault-native-host.real.exe'
$WrapperName = 'pinevault-native-host.cmd'
$RealPath = Join-Path $BinDir $RealName
$WrapperPath = Join-Path $BinDir $WrapperName

if (-not $DryRun) { Copy-Item $realBinary $RealPath -Force }
Write-Log "  binary : $RealPath <- $realBinary"

$wrapperLines = @(
    '@echo off',
    'rem AUTO-GENERATED by install_windows.ps1. 请勿手工编辑。',
    'setlocal',
    'set "_HERE=%~dp0"',
    "set `"_REAL=%_HERE%$RealName`"",
    "set `"PINEVAULT_BRIDGE_TOKEN_FILE=$DataDir\bridge_token`"",
    '"%_REAL%" %*'
)
$wrapperText = ($wrapperLines -join "`r`n") + "`r`n"
if (-not $DryRun) {
    Set-Content -Path $WrapperPath -Value $wrapperText -Encoding ASCII
}
Write-Log "  wrapper: $WrapperPath"

foreach ($name in $Browser) {
    $spec = $BrowserTable[$name]
    if (-not $spec) { throw "未知浏览器: $name" }

    $manifest = Build-Manifest -Family $spec.Family -HostPath $WrapperPath -ChromiumIds $ids -FirefoxId $firefoxId
    $manifestPath = Join-Path $ManifestDir "$HostName.json"
    Write-Log "   [$name] $manifestPath"

    if (-not $DryRun) {
        $json = $manifest | ConvertTo-Json -Depth 10
        Set-Content -Path $manifestPath -Value $json -Encoding UTF8
    }

    $regSubkey = "$($spec.Reg)\$HostName"
    Write-Log "  registry: HKCU:\$regSubkey = $manifestPath"
    if (-not $DryRun) {
        $parentKey = [Microsoft.Win32.Registry]::CurrentUser.OpenSubKey($spec.Reg, $true)
        if (-not $parentKey) {
            $parentKey = [Microsoft.Win32.Registry]::CurrentUser.CreateSubKey($spec.Reg)
        }
        $hostKey = $parentKey.CreateSubKey($HostName)
        $hostKey.SetValue('', $manifestPath)
        $hostKey.Close()
        $parentKey.Close()
    }
}

Write-Log '完成。'
