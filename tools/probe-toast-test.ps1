#requires -Version 5.1
<#
.SYNOPSIS
    离线验证 M3 完整链路：Toast 投递 → 协议激活 → hook 输出决策。

.DESCRIPTION
    以样例 hook 输入启动 permission-probe.ps1（-Mode toast -ToastAlways），等它把
    token 写进 probe.log，再用 Start-Process 走真实的 zcode-approval-float:// 协议
    触发一次"点击"，最后打印探针的 stdout 与退出码。

    这里刻意不直接写 actions 文件：走协议才能一并验证 handler.vbs、注册表项和
    URL 规范化（Windows 会把 //allow? 改写成 //allow/?）。

.PARAMETER Action
    要模拟的点击：allow / allow-session / reject；timeout 表示不点，验证超时回退。

.EXAMPLE
    powershell -NoProfile -File tools\probe-toast-test.ps1 -Action allow
    powershell -NoProfile -File tools\probe-toast-test.ps1 -Action allow-session
    powershell -NoProfile -File tools\probe-toast-test.ps1 -Action reject
    powershell -NoProfile -File tools\probe-toast-test.ps1 -Action timeout -WaitMs 5000
#>
[CmdletBinding()]
param(
    [ValidateSet('allow', 'allow-session', 'reject', 'timeout')]
    [string]$Action = 'allow',

    [int]$WaitMs = 20000,

    [string]$DataDir
)

$ErrorActionPreference = 'Stop'

if (-not $DataDir) {
    $DataDir = if ($env:ZCODE_APPROVAL_FLOAT_DATA) { $env:ZCODE_APPROVAL_FLOAT_DATA }
    else { Join-Path $env:LOCALAPPDATA 'zcode-approval-float' }
}

$probe = Join-Path $PSScriptRoot '..\plugins\zcode-approval-float\hooks\permission-probe.ps1'
$sample = Join-Path $PSScriptRoot 'sample-permission-request.json'
$log = Join-Path $DataDir 'probe.log'

if (-not (Test-Path -LiteralPath $log)) { New-Item -ItemType File -Path $log -Force | Out-Null }
$skip = @(Get-Content -LiteralPath $log -Encoding UTF8).Count

$arguments = "-NoProfile -ExecutionPolicy Bypass -File `"$probe`" -Mode toast -ToastAlways -Silent -WaitMs $WaitMs -DataDir `"$DataDir`""

$proc = New-Object System.Diagnostics.Process
$proc.StartInfo.FileName = (Get-Process -Id $PID).Path
$proc.StartInfo.Arguments = $arguments
$proc.StartInfo.UseShellExecute = $false
$proc.StartInfo.CreateNoWindow = $true
$proc.StartInfo.RedirectStandardInput = $true
$proc.StartInfo.RedirectStandardOutput = $true
$proc.StartInfo.RedirectStandardError = $true

[void]$proc.Start()
$proc.StandardInput.Write((Get-Content -LiteralPath $sample -Raw -Encoding UTF8))
$proc.StandardInput.Close()

# Wait for the probe to publish its token.
$token = $null
$deadline = (Get-Date).AddSeconds(30)
while ((Get-Date) -lt $deadline) {
    $lines = @(Get-Content -LiteralPath $log -Encoding UTF8 | Select-Object -Skip $skip)
    foreach ($line in $lines) {
        $match = [regex]::Match($line, '"event":"toast-posted".*?"token":"([0-9a-f]{32})"')
        if ($match.Success) { $token = $match.Groups[1].Value; break }
    }
    if ($token) { break }
    Start-Sleep -Milliseconds 300
}

if (-not $token) {
    try { $proc.Kill() } catch { }
    Write-Output 'RESULT: FAIL no token published (probe did not post a toast)'
    exit 1
}

Write-Output ("token   : " + $token)

if ($Action -ne 'timeout') {
    Start-Process "zcode-approval-float://$Action`?token=$token"
    Write-Output ("clicked : " + $Action)
}
else {
    Write-Output 'clicked : (none, waiting for timeout)'
}

if (-not $proc.WaitForExit($WaitMs + 30000)) {
    try { $proc.Kill() } catch { }
    Write-Output 'RESULT: FAIL probe did not exit in time'
    exit 1
}

$stdout = $proc.StandardOutput.ReadToEnd().Trim()
$stderr = $proc.StandardError.ReadToEnd().Trim()

Write-Output ("exit    : " + $proc.ExitCode)
Write-Output ("stdout  : " + $stdout)
if ($stderr) { Write-Output ("stderr  : " + $stderr) }

$ok = $true
switch ($Action) {
    'allow' {
        $ok = $stdout -eq '{"hookSpecificOutput":{"hookEventName":"PermissionRequest","decision":{"behavior":"allow"}}}'
    }
    'allow-session' {
        $ok = $stdout -like '*"behavior":"allow"*' -and $stdout -like '*"permissionUpdates"*'
    }
    'reject' {
        $ok = $stdout -like '*"behavior":"deny"*' -and $stdout -like '*Rejected from ZCode approval toast*'
    }
    'timeout' {
        $ok = ($stdout -eq '') -and ($proc.ExitCode -eq 0)
    }
}

if ($ok) { Write-Output 'RESULT: PASS' } else { Write-Output 'RESULT: FAIL'; exit 1 }
