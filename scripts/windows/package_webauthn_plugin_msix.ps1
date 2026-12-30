<#
.SYNOPSIS
    将 PineVault（松匣）WebAuthn EXE server 打包为 MSIX（官方 MSIX COM EXE server 路径）。

.DESCRIPTION
    本脚本对应微软 PasskeyManager 官方样例的打包形态：
      https://github.com/microsoft/Windows-classic-samples/tree/main/Samples/PasskeyManager
    流程：
      1. 读取 windows\plugins\webauthn_plugin\packaging\Package.appxmanifest.template，
         替换 CLSID / Publisher / 版本 / EXE 文件名等占位符，生成 staging 目录下的
         AppxManifest.xml；
      2. 复制 EXE server 产物（及可选 Assets 图标）到 staging 目录；
      3. 调用 Windows SDK MakeAppx.exe 打包为 .msix；
      4. （可选）用 SignTool 按证书指纹签名；未提供证书时给出开发者模式 / 自签证书
         的本机测试说明。

    官方机制核实：
      - 插件为 MSIX 打包、runFullTrust 桌面应用；COM 类在清单 windows.comServer /
        com:ExeServer 声明为进程外本地服务器。
      - 平台注册（WebAuthNPluginAddAuthenticator）不由打包流程完成，而由宿主/主应用
        运行时调用；样例中是交互式应用 Register 按钮触发
        （PluginManagement/PluginRegistrationManager.cpp::RegisterPlugin）。
        本机等价命令：pinevault_webauthn_server.exe --register <clsid>。

    门槛：Windows 11 24H2 (build 26100, UBR >= 6725) / 25H2 (26200, UBR >= 6725)，
    Windows SDK >= 10.0.26100.7175。

.PARAMETER BuildDir
    Release x64 产物目录（包含 pinevault_webauthn_server.exe）。默认：
    windows\plugins\webauthn_plugin\build\Release。

.PARAMETER OutDir
    MSIX 输出目录。默认：脚本同级目录下 out\。

.PARAMETER Publisher
    清单 Identity.Publisher（CN=...），必须与签名证书 Subject 一致。默认 CN=PineVaultDev。

.PARAMETER Version
    包版本（四段式 1.0.0.0）。默认 1.0.0.0。

.PARAMETER Clsid
    插件 COM 类 GUID（与 src/ 工厂 CLSID、host --register 的 rclsid 一致）。
    缺省使用与 host_main.cpp 占位 CLSID 对齐的测试 GUID。

.PARAMETER ExeName
    打包进包的 EXE server 文件名。默认 pinevault_webauthn_server.exe。

.PARAMETER SkipSigning
    跳过签名步骤；仅用于开发者模式 / 本机测试。

.PARAMETER CertificateThumbprint
    代码签名证书 SHA1 指纹；提供后调用 SignTool 签名。省略则不签名并提示测试流程。

.EXAMPLE
    .\package_webauthn_plugin_msix.ps1 -BuildDir ..\..\windows\plugins\webauthn_plugin\build\Release `
        -Publisher "CN=PineVaultDev" -SkipSigning
#>

#Requires -Version 5.1

[CmdletBinding()]
param(
    [string]$BuildDir,
    [string]$OutDir,
    [string]$Publisher = "CN=PineVaultDev",
    [string]$Version = "1.0.0.0",
    [string]$Clsid = "b5a1a000-00a1-40a1-9a50-000000000001",
    [string]$ExeName = "pinevault_webauthn_server.exe",
    [switch]$SkipSigning,
    [string]$CertificateThumbprint
)

$ErrorActionPreference = "Stop"

# ---- 路径解析 ----------------------------------------------------------------
$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$repoRoot  = Resolve-Path (Join-Path $scriptDir "..\..")
$pluginDir = Join-Path $repoRoot "windows\plugins\webauthn_plugin"
$templatePath = Join-Path $pluginDir "packaging\Package.appxmanifest.template"

if (-not $BuildDir) {
    $BuildDir = Join-Path $pluginDir "build\Release"
}
if (-not (Test-Path $BuildDir)) {
    throw "BuildDir 不存在：$BuildDir（先在 Windows 上 cmake --build 生成 EXE server）。"
}
if (-not $OutDir) {
    $OutDir = Join-Path $scriptDir "out"
}
New-Item -ItemType Directory -Force -Path $OutDir | Out-Null

$serverExe = Join-Path $BuildDir $ExeName
if (-not (Test-Path $serverExe)) {
    throw "未找到 EXE server：$serverExe"
}

# ---- 占位符替换 --------------------------------------------------------------
if (-not (Test-Path $templatePath)) {
    throw "清单模板不存在：$templatePath"
}
$manifest = Get-Content -Raw -Encoding UTF8 $templatePath

$placeholders = @{
    "__PACKAGE_NAME__"           = "PineVault.WebAuthnPlugin"
    "__PUBLISHER__"              = $Publisher
    "__VERSION__"                = $Version
    "__APP_ID__"                 = "PineVaultWebAuthnServer"
    "__EXE_NAME__"               = $ExeName
    "__ENTRY_POINT__"            = "Windows.FullTrustApplication"
    "__DISPLAY_NAME__"           = "松匣 Passkey Authenticator"
    "__PUBLISHER_DISPLAY_NAME__" = "PineVault"
    "__CLASS_ID__"               = $Clsid
    "__COM_ARGUMENTS__"          = "-Embedding"
    "__MIN_VERSION__"            = "10.0.26100.6725"
    "__MAX_VERSION_TESTED__"     = "10.0.26100.6725"
}
foreach ($key in $placeholders.Keys) {
    $manifest = $manifest.Replace($key, $placeholders[$key])
}

# ---- staging 目录 ------------------------------------------------------------
$staging = Join-Path $env:TEMP ("pv_webauthn_msix_" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Force -Path $staging | Out-Null
try {
    Copy-Item $serverExe (Join-Path $staging $ExeName) -Force

    # 可选图标：BuildDir\Assets 或 pluginDir\packaging\Assets；缺省时清单引用的
    # Assets\*.png 缺失，MakeAppx 可能告警；正式包请补齐图标资源。
    $assetDir = $null
    if (Test-Path (Join-Path $BuildDir "Assets")) {
        $assetDir = Join-Path $BuildDir "Assets"
    } elseif (Test-Path (Join-Path $pluginDir "packaging\Assets")) {
        $assetDir = Join-Path $pluginDir "packaging\Assets"
    }
    if ($assetDir) {
        Copy-Item $assetDir (Join-Path $staging "Assets") -Recurse -Force
    } else {
        Write-Warning "未发现 Assets 图标目录；清单引用的 Assets\*.png 将缺失，正式分发前请补齐。"
    }

    $manifest | Set-Content -Encoding UTF8 (Join-Path $staging "AppxManifest.xml")

    # ---- 定位 Windows SDK MakeAppx.exe --------------------------------------
    function Find-SdkTool([string]$toolName) {
        $kitsRoots = @(
            "${env:ProgramFiles(x86)}\Windows Kits\10\bin",
            "${env:ProgramFiles}\Windows Kits\10\bin"
        )
        $cmd = Get-Command $toolName -ErrorAction SilentlyContinue
        if ($cmd) { return $cmd.Source }
        foreach ($root in $kitsRoots) {
            if (-not (Test-Path $root)) { continue }
            $found = Get-ChildItem $root -Recurse -Filter $toolName -ErrorAction SilentlyContinue |
                Where-Object { $_.FullName -like "*\x64\$toolName" } |
                Sort-Object FullName -Descending | Select-Object -First 1
            if ($found) { return $found.FullName }
        }
        throw "未找到 $toolName（请安装 Windows SDK 10.0.26100.7175+）。"
    }

    $makeAppx = Find-SdkTool "MakeAppx.exe"
    $msixPath = Join-Path $OutDir ("PineVault.WebAuthnPlugin_" + $Version + "_x64.msix")
    if (Test-Path $msixPath) { Remove-Item $msixPath -Force }

    Write-Host "MakeAppx: $makeAppx"
    & $makeAppx pack /d $staging /p $msixPath /nv
    if ($LASTEXITCODE -ne 0) { throw "MakeAppx 打包失败（exit $LASTEXITCODE）。" }

    # ---- 签名 ----------------------------------------------------------------
    if (-not $SkipSigning) {
        if ($CertificateThumbprint) {
            $signTool = Find-SdkTool "signtool.exe"
            & $signTool sign /fd SHA256 /sha1 $CertificateThumbprint $msixPath
            if ($LASTEXITCODE -ne 0) { throw "SignTool 签名失败（exit $LASTEXITCODE）。" }
        } else {
            Write-Warning @'
未提供 -CertificateThumbprint，MSIX 未签名。本机测试可二选一：
  1. 开启开发者模式后用 Add-AppxPackage -Path <msix> 安装（见 install_dev_webauthn_plugin.ps1）；
  2. 自签测试证书（仅本机，勿用于分发）：
       New-SelfSignedCertificate -Type CodeSigningCert -Subject "CN=PineVaultDev" `
         -KeyUsage DigitalSignature -CertStoreLocation Cert:\CurrentUser\My
       # 导出指纹后重新运行本脚本：
       #   -CertificateThumbprint <SHA1>
       # 自签证书需先导入受信任人员（管理员）：
       #   Import-Certificate -FilePath <cert.cer> -CertStoreLocation Cert:\LocalMachine\TrustedPeople
'@
        }
    }

    Write-Host "MSIX 已生成：$msixPath"
    Write-Host "下一步：运行 install_dev_webauthn_plugin.ps1 安装；随后执行"
    Write-Host "        $ExeName --register $Clsid 完成平台注册（样例 Register 按钮等价流程）。"
}
finally {
    Remove-Item $staging -Recurse -Force -ErrorAction SilentlyContinue
}
