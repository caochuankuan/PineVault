#Requires -RunAsAdministrator
<#
.SYNOPSIS
    从本机移除 PineVault WebAuthn 插件 COM 类的注册表注册。

.DESCRIPTION
    与 register_webauthn_plugin.ps1 对应，反向清理 HKLM 下该插件 CLSID 的
    InprocServer32 注册表项并核验清理结果。

    ===== 官方机制核实结论 =====
      - 平台级插件注销由宿主进程调用 WebAuthNPluginRemoveAuthenticator（按 CLSID）
        完成；本脚本不调用该 API，只清理经典 COM 注册表项。
      - 官方样例（MSIX 打包的进程外 EXE server，经 Package.appxmanifest 注册）
        的卸载/打包清理方式与本脚本不同；裸 InProc DLL 的 InprocServer32 注册路径
        在公开 Learn 文档中未被记载，**公开资料未确认，以实机验证为准**。

    来源：
      - https://learn.microsoft.com/en-us/windows/security/identity-protection/hello-for-business/webauthn-apis
      - https://learn.microsoft.com/en-us/samples/microsoft/windows-classic-samples/passkeymanager/
      - https://learn.microsoft.com/en-us/windows/win32/api/webauthnplugin/nf-webauthnplugin-webauthnpluginremoveauthenticator

.PARAMETER Clsid
    插件 COM 类 GUID。不显式传入时，从 include\ 与 src\ 头文件自动提取。

.PARAMETER DllPath
    可选：仅用于提示当前注册项中记录的 DLL 路径，便于核对是否与预期一致。

.PARAMETER Force
    版本/存在性告警不中止（清理动作本身不受影响）。

.EXAMPLE
    .\unregister_webauthn_plugin.ps1 -Clsid '{00000000-0000-0000-0000-0000000000000}'
#>

[CmdletBinding()]
param(
    [string]$Clsid,
    [string]$DllPath,
    [switch]$Force
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

$SourceDir = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..\..\windows\plugins\webauthn_plugin') -ErrorAction Stop).Path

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

    # 形式一：字符串 GUID
    foreach ($file in $headerFiles) {
        $line = Select-String -Path $file.FullName -Pattern $guidPattern -List -ErrorAction SilentlyContinue
        if ($line) {
            $m = [regex]::Match($line.Line, $guidPattern)
            if ($m.Success) {
                return "{$($m.Value)}"
            }
        }
    }

    # 形式二：GUID 结构体字面量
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
            return "{$d1-$d2-$d3-$d4-$d5}"
        }
    }

    throw "未能从 include\\、src\\ 头文件中自动提取 CLSID（字符串 GUID 或 GUID 字面量均未匹配）；请用 -Clsid 显式传入。"
}

$Clsid = Resolve-PluginClsid -Provided $Clsid -Root $SourceDir
$clsidRoot = "HKLM:\SOFTWARE\Classes\CLSID\$Clsid"

# ---- 核验现有注册项 -----------------------------------------------------------
if (-not (Test-Path -LiteralPath $clsidRoot)) {
    Write-Warning "注册表项不存在，无需清理：$clsidRoot"
    if (-not $Force) { return }
}
else {
    $inprocKey = Join-Path $clsidRoot 'InprocServer32'
    if (Test-Path -LiteralPath $inprocKey) {
        $registeredDll = (Get-ItemProperty -LiteralPath $inprocKey -Name '(default)' -ErrorAction SilentlyContinue).'(default)'
        Write-Host "现有注册 DLL：$registeredDll"
        if ($DllPath -and $registeredDll -ne $DllPath) {
            Write-Warning "传入的 -DllPath ($DllPath) 与注册项记录不一致，仍按 CLSID 清理。"
        }
    }

    # ---- 反向删除 CLSID 整棵子树 ---------------------------------------------
    Remove-Item -LiteralPath $clsidRoot -Recurse -Force -ErrorAction Stop
    Write-Host "已删除注册表项：$clsidRoot"
}

# ---- 清理结果核验 -------------------------------------------------------------
if (Test-Path -LiteralPath $clsidRoot) {
    throw "清理后注册表项仍存在：$clsidRoot，请检查权限或残留子键。"
}
Write-Host "核验通过：$clsidRoot 已不存在。"

Write-Host ""
Write-Host "注意：平台级插件注销需由主应用/宿主进程调用 WebAuthNPluginRemoveAuthenticator($Clsid)，" +
      "本脚本未执行该步骤；若宿主进程仍持有已注册插件，需在宿主侧完成移除。"
