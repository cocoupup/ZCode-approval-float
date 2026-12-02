#requires -Version 5.1
<#
.SYNOPSIS
    离线验证前台判定（M2），不需要 ZCode 配合。

.DESCRIPTION
    只是 hooks\foreground.ps1 的命令行入口。判定逻辑本身在库里，这里不做任何加工，
    所以手工看到的结论和 hook 将来拿到的完全一致。

.PARAMETER ProcessName
    被监视的进程名（不带扩展名）。ZCode 桌面端是 "ZCode"。改这个参数可以模拟
    "前台是别的程序" 分支。

.EXAMPLE
    powershell -NoProfile -File tools\foreground-test.ps1

.EXAMPLE
    # 模拟"前台是别的程序"
    powershell -NoProfile -File tools\foreground-test.ps1 -ProcessName ChatGPT
#>
[CmdletBinding()]
param(
    [string]$ProcessName = 'ZCode',
    [switch]$Json
)

$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot '..\plugins\zcode-approval-float\hooks\foreground.ps1')

$state = Get-ZafForegroundState -ProcessName $ProcessName

if ($Json) {
    $state | ConvertTo-Json -Compress
    exit 0
}

Write-Output ("decision   : " + $state.decision + " (" + $state.reason + ")")
Write-Output ("foreground : pid " + $state.foregroundPid + " '" + $state.foregroundName + "' hwnd " + $state.foregroundHwnd)
Write-Output ("title      : " + $state.title)
Write-Output ("visible    : " + $state.visible + " / minimized: " + $state.minimized)
Write-Output ("idle       : " + $state.idleMs + " ms（仅记录，不参与判定）")
Write-Output ("quns       : " + $state.quns + " (" + $state.qunsName + ")")
