#requires -Version 5.1
<#
.SYNOPSIS
    Control and inspect the zcode-approval-float probe.

.EXAMPLE
    powershell -NoProfile -File tools\control.ps1 -Mode allow
    powershell -NoProfile -File tools\control.ps1 -Mode control -WaitMs 20000
    powershell -NoProfile -File tools\control.ps1 -Decide allow -Session
    powershell -NoProfile -File tools\control.ps1 -Status -Tail 10
#>
[CmdletBinding()]
param(
    [ValidateSet('native', 'allow', 'deny', 'control', 'dialog', 'hold', 'toast')]
    [string]$Mode,

    [int]$WaitMs = 15000,

    # Write decision.json for -Mode control runs.
    [ValidateSet('allow', 'deny')]
    [string]$Decide,

    # Ask for the session-wide rule when deciding from a control run.
    [switch]$Session,

    [string]$Reason,

    [switch]$Status,

    # toast mode only: skip the foreground gate (mode.json -> toastAlways).
    [switch]$ForceToast,

    [int]$Tail = 0,

    [switch]$Clear,

    [string]$DataDir
)

$ErrorActionPreference = 'Stop'

function Resolve-DataDir {
    # Must match hooks/permission-probe.ps1 exactly. Do not use
    # ZCODE_PLUGIN_DATA here: the hook process sees it, this terminal does not.
    if ($DataDir) { return $DataDir }
    if ($env:ZCODE_APPROVAL_FLOAT_DATA) { return $env:ZCODE_APPROVAL_FLOAT_DATA }
    return (Join-Path $env:LOCALAPPDATA 'zcode-approval-float')
}

$dataDir = Resolve-DataDir
if (-not (Test-Path -LiteralPath $dataDir)) {
    New-Item -ItemType Directory -Path $dataDir -Force | Out-Null
}

$modeFile = Join-Path $dataDir 'mode.json'
$decisionFile = Join-Path $dataDir 'decision.json'
$logFile = Join-Path $dataDir 'probe.log'

if ($Clear) {
    foreach ($file in @($modeFile, $decisionFile, $logFile)) {
        Remove-Item -LiteralPath $file -Force -ErrorAction SilentlyContinue
    }
    "cleared: $dataDir"
    return
}

if ($Decide) {
    $payload = [ordered]@{
        behavior = $Decide
        session  = [bool]$Session
        ts       = (Get-Date).ToString('o')
    }
    if ($Reason) { $payload.message = $Reason }
    $payload | ConvertTo-Json -Compress -Depth 5 | Set-Content -LiteralPath $decisionFile -Encoding UTF8
    "decision written: $decisionFile ($Decide)"
    return
}

if ($Mode) {
    $payload = [ordered]@{
        mode    = $Mode
        waitMs  = $WaitMs
        updated = (Get-Date).ToString('o')
    }
    if ($Mode -eq 'toast' -and $ForceToast) { $payload.toastAlways = $true }
    $payload | ConvertTo-Json -Compress -Depth 5 | Set-Content -LiteralPath $modeFile -Encoding UTF8
    $suffix = if ($payload.toastAlways) { ', toastAlways=true' } else { '' }
    "mode set: $Mode (waitMs=$WaitMs$suffix)"
    return
}

if ($Status -or $Tail -gt 0) {
    "data dir : $dataDir"
    if (Test-Path -LiteralPath $modeFile) {
        "mode.json: " + (Get-Content -LiteralPath $modeFile -Raw -Encoding UTF8).Trim()
    }
    else {
        'mode.json: (absent -> native pass-through)'
    }
    if (Test-Path -LiteralPath $decisionFile) {
        "decision.json: " + (Get-Content -LiteralPath $decisionFile -Raw -Encoding UTF8).Trim()
    }
    if ($Tail -gt 0 -and (Test-Path -LiteralPath $logFile)) {
        ''
        "last $Tail log lines:"
        Get-Content -LiteralPath $logFile -Tail $Tail -Encoding UTF8
    }
    return
}

Get-Help $PSCommandPath -Detailed
