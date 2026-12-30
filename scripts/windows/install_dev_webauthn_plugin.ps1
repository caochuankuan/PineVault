<#
.SYNOPSIS
    开发机安装 PineVault WebAuthn EXE server 的 MSIX 包并核验安装状态。

.DESCRIPTION
    对应官方 PasskeyManager 样例的 MSIX 分发路径：
      https://github.com/microsoft/Windows-classic-samples/tree/main/Samples/PasskeyManager
    步骤：
      1. （可选）检查开发者模式状态；
      2. Add-AppxPackage 安装 MSIX；
      3. Get-AppxPackage 核验包已就位；
      4. 提示：平台注册需运行 EXE server 的 --register 命令（样例 Register 按钮
         等价流程），并在 设置 > 账户 > 密码（Passkeys）> 高级选项 中启用插件。

    样例真实流程对照（MainPage.xaml.cpp / PluginRegistrationManager.cpp）：
      - 样例启动交互式应用，点 Register 按钮触发 WebAuthNPluginAddAuthenticator；
      - 首次注册后插件处于 disabled 状态，需用户在设置中启用；
      - 后台 EXE（清单 Arguments 激活）只挂起 COM 类工厂等待仪式回调，不自行
        调用 AddAuthenticator。

.PARAMETER MsixPath
    待安装的 .msix 路径。省略时取 scripts\windows\out 下最新的 .msix。

.PARAMETER Clsid
    插件 CLSID；仅用于打印后续 --register 命令提示。

.PARAMETER Register
    安装成功后，尝试从 BuildDir 目录运行 pinevault_webauthn_server.exe --register <clsid>。

.PARAMETER BuildDir
    含 pinevault_webauthn_server.exe 的目录（-Register 时使用）。

.EXAMPLE
    .\install_dev_webauthn_plugin.ps1 -MsixPath .\out\PineVault.WebAuthnPlugin_1.0.0.0_x64.msix
#>

#Requires -Version 5.1

[CmdletBinding()]
param(
    [string]$MsixPath,
    [string]$Clsid = "b5a1a000-00a1-40a1-9a50-000000000001",
    [switch]$Register,
    [string]$BuildDir
)

$ErrorActionPreference = "Stop"

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

# ---- 开发者模式检查（未签名 / 本地打包包安装通常需要） ------------------------
$devModeKey = "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\AppModelUnlock"
$devMode = $false
if (Test-Path $devModeKey) {
    $devMode = [bool](Get-ItemProperty $devModeKey -Name AllowDevelopmentWithoutDevLicense -ErrorAction SilentlyContinue).AllowDevelopmentWithoutDevLicense
}
if (-not $devMode) {
    Write-Warning "开发者模式未开启。未签名 MSIX 可能无法安装；可在 设置 > 隐私和安全性 > 开发者选项 中开启，"
    Write-Warning "或先为 MSIX 配置受信任的签名证书（见 package_webauthn_plugin_msix.ps1 说明）。"
}

# ---- 定位 MSIX ---------------------------------------------------------------
if (-not $MsixPath) {
    $outDir = Join-Path $scriptDir "out"
    $latest = Get-ChildItem $outDir -Filter *.msix -ErrorAction SilentlyContinue |
        Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if (-not $latest) { throw "未找到 .msix，请先用 package_webauthn_plugin_msix.ps1 打包，或用 -MsixPath 指定。" }
    $MsixPath = $latest.FullName
}
if (-not (Test-Path $MsixPath)) { throw "MSIX 不存在：$MsixPath" }

# ---- 安装 --------------------------------------------------------------------
Write-Host "安装 MSIX：$MsixPath"
Add-AppxPackage -Path $MsixPath

# ---- 核验 --------------------------------------------------------------------
$pkg = Get-AppxPackage -Name "PineVault.WebAuthnPlugin" -ErrorAction SilentlyContinue
if (-not $pkg) {
    # 兜底：按 Publisher 模糊匹配
    $pkg = Get-AppxPackage | Where-Object { $_.Publisher -like "*PineVaultDev*" } | Select-Object -First 1
}
if (-not $pkg) { throw "安装后未查询到 PineVault WebAuthn 包，请查看上方 Add-AppxPackage 错误。" }

Write-Host "已安装：$($pkg.PackageFullName)"
Write-Host "安装位置：$($pkg.InstallLocation)"

# ---- 平台注册提示 ------------------------------------------------------------
Write-Host ""
Write-Host "下一步（对照样例 Register 按钮流程）："
Write-Host "  1. 平台注册：在含 pinevault_webauthn_server.exe 的目录运行："
Write-Host "       pinevault_webauthn_server.exe --register $Clsid"
if ($Register) {
    if (-not $BuildDir) {
        $repoRoot = Resolve-Path (Join-Path $scriptDir "..\..")
        $BuildDir = Join-Path $repoRoot "windows\plugins\webauthn_plugin\build\Release"
    }
    $serverExe = Join-Path $BuildDir "pinevault_webauthn_server.exe"
    if (Test-Path $serverExe) {
        & $serverExe --register $Clsid
    } else {
        Write-Warning "未找到 $serverExe；请在 Windows 构建后手动执行 --register。"
    }
}
Write-Host "  2. 打开 设置 > 账户 > 密码（Passkeys）> 高级选项，启用本插件；"
Write-Host "     （样例 README：Settings > Accounts > Passkeys > Advanced Options）"
Write-Host "  3. 在 Edge / Chrome 访问 https://webauthn.io ，在 Authenticator 列表中选择"
Write-Host "     松匣 Passkey Authenticator 做注册/登录回归。"
Write-Host ""
Write-Warning "本流程未在本机（macOS）实机验证；COM 激活、AddAuthenticator 与浏览器选择器"
Write-Warning "可见性以 Win11 24H2 (26100.6725+) / 25H2 (26200.6725+) 实机为准。"
