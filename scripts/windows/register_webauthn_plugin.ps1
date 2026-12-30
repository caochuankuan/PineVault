#Requires -RunAsAdministrator
<#
.SYNOPSIS
    将 PineVault WebAuthn 第三方 Authenticator 插件（COM InProc DLL）注册到本机。

.DESCRIPTION
    本脚本完成两件事：
      1. 校验 DLL 文件存在、Authenticode 签名状态、Windows 版本门槛；
      2. 在 HKLM 下写入该插件 COM 类的 InprocServer32 注册表项（x64 进程视角）。

    ===== 官方机制核实结论（见文末“来源”注释） =====
    根据 Microsoft Learn 与官方 PasskeyManager 样例：
      - 插件对平台的注册是由宿主进程在运行时调用 Win32 API
        WebAuthNPluginAddAuthenticator（链接 WebAuthnPlugin.lib / WebAuthnPlugin.dll，
        webauthnplugin.h）完成的；注销对应 WebAuthNPluginRemoveAuthenticator。
      - 官方样例是一个 MSIX 打包（runFullTrust）的桌面应用，COM 类通过
        Package.appxmanifest 的 windows.comServer / com:ExeServer 注册为
        **进程外本地服务器（EXE server）**，进程启动时 CoRegisterClassObject(
        CLSCTX_LOCAL_SERVER)。
      - 公开 Learn 文档**未记载**一条面向“裸 InProc DLL + HKLM\\SOFTWARE\\Classes\\CLSID
        InprocServer32”的 WebAuthn 插件注册路径，也未记载浏览器/平台对插件二进制的
        Authenticode 签名级别硬性要求。本脚本写入的 InprocServer32 属于经典本地 COM
        注册方式；平台能否直接激活这种未打包的 InProc DLL，**公开资料未确认，以实机验证为准**。
      - 本脚本**不调用** WebAuthNPluginAddAuthenticator；该 API 必须由插件宿主/主应用
        进程在具备对应 SDK 头文件与链接库的环境中调用。

    来源：
      - https://learn.microsoft.com/en-us/windows/security/identity-protection/hello-for-business/webauthn-apis
      - https://learn.microsoft.com/en-us/samples/microsoft/windows-classic-samples/passkeymanager/
      - https://learn.microsoft.com/en-us/windows/win32/api/_webauthn/
      - https://learn.microsoft.com/en-us/windows/win32/api/pluginauthenticator/nn-pluginauthenticator-ipluginauthenticator
      - https://learn.microsoft.com/en-us/windows/win32/api/webauthnplugin/nf-webauthnplugin-webauthnpluginaddauthenticator

.PARAMETER DllPath
    插件 DLL 路径。默认为本工程 Release x64 产物：
    windows\plugins\webauthn_plugin\build\Release\pinevault_webauthn_plugin.dll。

.PARAMETER Clsid
    插件 COM 类 GUID（形如 {xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx}）。
    不显式传入时，从 include\ 与 src\ 头文件中按 GUID 正则自动提取第一个匹配项。

.PARAMETER PluginName
    注册到 CLSID 默认值的显示名称（仅本地 COM 显示用途）。

.PARAMETER SkipBuildCheck
    保留参数：跳过产物路径存在性之外的额外构建检查（当前未使用，预留）。

.PARAMETER AllowUnsigned
    允许注册未通过 Authenticode 签名校验的 DLL。默认情况下签名非 Valid 时拒绝写入
    HKLM，以保护用户系统；仅测试用途可显式加此开关。

.PARAMETER Force
    跳过 Windows 版本门槛硬检查（版本不满足时仅告警不中止）。

.EXAMPLE
    .\register_webauthn_plugin.ps1 -DllPath C:\pv\build\Release\pinevault_webauthn_plugin.dll -Clsid '{00000000-0000-0000-0000-0000000000000}'

.EXAMPLE
    .\register_webauthn_plugin.ps1 -AllowUnsigned -Force
#>

[CmdletBinding()]
param(
    [string]$DllPath,
    [string]$Clsid,
    [string]$PluginName = 'PineVault Passkey Manager',
    [switch]$SkipBuildCheck,
    [switch]$AllowUnsigned,
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# 插件源码目录（相对本脚本：scripts\windows -> 工程根\windows\plugins\webauthn_plugin）
$SourceDir = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\..\windows\plugins\webauthn_plugin') -ErrorAction Stop).Path

# ---- 默认 DLL 路径（Release x64 产物） ----------------------------------------
if (-not $DllPath) {
    $DllPath = Join-Path $SourceDir 'build\Release\pinevault_webauthn_plugin.dll'
}
$DllPath = [System.IO.Path]::GetFullPath($DllPath)

# ---- 1. DLL 存在性检查 --------------------------------------------------------
if (-not (Test-Path -LiteralPath $DllPath -PathType Leaf)) {
    throw "找不到插件 DLL：$DllPath 。请先在 Windows 上完成 CMake 构建（见 README.md）。"
}
Write-Host "[1/4] 插件 DLL：$DllPath"

# ---- 2. Windows 版本门槛检查 --------------------------------------------------
# 官方样例要求：
#   Win11 24H2：build 26100，Revision(UBR) >= 6725
#   Win11 25H2：build 26200，Revision(UBR) >= 6725
# SDK 要求：Windows SDK >= 10.0.26100.7175。
$osVer = [Environment]::OSVersion.Version
$buildOk = ($osVer.Build -ge 26100 -and $osVer.Revision -ge 6725) -or ($osVer.Build -ge 26200)
if (-not $buildOk) {
    $msg = "当前系统版本 $($osVer.ToString()) 未达到官方门槛（24H2 build 26100 / 25H2 build 26200，UBR >= 6725）。"
    if ($Force) {
        Write-Warning "$msg 已用 -Force 跳过版本硬检查。"
    }
    else {
        throw "$msg 可加 -Force 跳过此检查（不推荐）。"
    }
}
else {
    Write-Host "[2/4] 系统版本满足门槛：$($osVer.ToString())"
}

# ---- 3. Authenticode 签名检查 -------------------------------------------------
$sig = Get-AuthenticodeSignature -FilePath $DllPath
Write-Host "[3/4] 签名状态：$($sig.Status)  签名者：$($sig.SignerCertificate.Subject)"
if ($sig.Status -ne [System.Management.Automation.SignatureStatus]::Valid) {
    if (-not $AllowUnsigned) {
        throw "DLL 签名非 Valid（Status=$($sig.Status)）。公开发布应使用受信任证书做 Authenticode 签名；" +
              "仅本机测试可显式加 -AllowUnsigned 后重试。"
    }
    Write-Warning "DLL 签名非 Valid（Status=$($sig.Status)），已按 -AllowUnsigned 继续（仅限测试用途）。"
}

# ---- 4. 解析 CLSID ------------------------------------------------------------
function Resolve-PluginClsid {
    param([string]$Provided, [string]$Root)

    $guidPattern = '[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}'

    if ($Provided) {
        $candidate = $Provided.Trim('{', '}')
        if ($candidate -notmatch "^$guidPattern$") {
            throw "传入的 -Clsid 不是合法 GUID：$Provided"
        }
        return "{$candidate}"
    }

    $headerFiles = @()
    foreach ($sub in @('include', 'src')) {
        $dir = Join-Path $Root $sub
        if (Test-Path -LiteralPath $dir) {
            $headerFiles += Get-ChildItem -LiteralPath $dir -Recurse -File -Include *.h,*.hpp,*.idl -ErrorAction SilentlyContinue
        }
    }

    # 形式一：字符串 GUID（注释或常量中出现的 xxxxxxxx-....）
    foreach ($file in $headerFiles) {
        $line = Select-String -Path $file.FullName -Pattern $guidPattern -List -ErrorAction SilentlyContinue
        if ($line) {
            $m = [regex]::Match($line.Line, $guidPattern)
            if ($m.Success) {
                Write-Host "      从 $($file.Name) 提取到 CLSID：{$($m.Value)}"
                return "{$($m.Value)}"
            }
        }
    }

    # 形式二：GUID 结构体字面量，例如
    #   static const GUID X = { 0xb5a1a000, 0x00a1, 0x40a1, {0x9a, 0x50, ...} };
    $structPattern = '0x([0-9a-fA-F]{1,8}),\s*0x([0-9a-fA-F]{1,4}),\s*0x([0-9a-fA-F]{1,4}),\s*\{\s*0x([0-9a-fA-F]{2}),\s*0x([0-9a-fA-F]{2}),\s*0x([0-9a-fA-F]{2}),\s*0x([0-9a-fA-F]{2}),\s*0x([0-9a-fA-F]{2}),\s*0x([0-9a-fA-F]{2}),\s*0x([0-9a-fA-F]{2}),\s*0x([0-9a-fA-F]{2})\s*\}'
    foreach ($file in $headerFiles) {
        $m = Select-String -Path $file.FullName -Pattern $structPattern -List -ErrorAction SilentlyContinue
        if ($m) {
            $g = [regex]::Match($m.Line, $structPattern).Groups
            $d1 = $g[1].Value.PadLeft(8, '0')
            $d2 = $g[2].Value.PadLeft(4, '0')
            $d3 = $g[3].Value.PadLeft(4, '0')
            $d4 = ($g[4].Value.PadLeft(2, '0') + $g[5].Value.PadLeft(2, '0'))
            $d5 = ($g[6..11] | ForEach-Object { $_.Value.PadLeft(2, '0') }) -join ''
            $guid = "$d1-$d2-$d3-$d4-$d5"
            Write-Host "      从 $($file.Name) 的 GUID 字面量提取到 CLSID：{$guid}"
            return "{$guid}"
        }
    }

    throw "未能从 include\\、src\\ 头文件中自动提取 CLSID（字符串 GUID 或 GUID 字面量均未匹配）；请用 -Clsid 显式传入。"
}

$Clsid = Resolve-PluginClsid -Provided $Clsid -Root $SourceDir
Write-Host "[4/4] 插件 CLSID：$Clsid"

# ---- 写入 COM 注册表（x64 进程视角，HKLM） -----------------------------------
# 说明：官方样例采用 MSIX 清单注册进程外 EXE server；下列 InprocServer32 是
# 经典本地 COM 注册方式。公开 Learn 文档未记载 WebAuthn 平台对裸 InProc DLL
# 的激活路径，此处在本机注册后能否被平台激活，以实机验证为准。
# 公开资料未发现“WebAuthn 插件专属平台注册表键”的文档定义；除经典 COM 键外，
# 本脚本不写入任何自创的平台特定键值。
$clsidRoot = "HKLM:\SOFTWARE\Classes\CLSID\$Clsid"
$inprocKey = Join-Path $clsidRoot 'InprocServer32'

New-Item -Path $clsidRoot -Force | Out-Null
New-Item -Path $inprocKey -Force | Out-Null

# CLSID 默认值：显示名称
Set-ItemProperty -Path $clsidRoot -Name '(default)' -Value $PluginName
# InprocServer32 默认值：DLL 绝对路径
Set-ItemProperty -Path $inprocKey -Name '(default)' -Value $DllPath
# 线程模型：COM InProc 标准值 Both（可在单线程/多线程单元中激活）
Set-ItemProperty -Path $inprocKey -Name 'ThreadingModel' -Value 'Both'

Write-Host "已注册 COM 类：$clsidRoot"
Write-Host "  InprocServer32 = $DllPath"
Write-Host "  ThreadingModel = Both"

Write-Host ""
Write-Host "注意：平台级插件注册需由主应用/宿主进程调用 WebAuthNPluginAddAuthenticator，" +
      "本脚本未执行该步骤；卸载请运行 unregister_webauthn_plugin.ps1。"
