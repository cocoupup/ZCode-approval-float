#requires -Version 5.1
<#
.SYNOPSIS
    Follow probe.log live while you trigger approvals in ZCode.

.EXAMPLE
    powershell -NoProfile -File tools\watch.ps1
    powershell -NoProfile -File tools\watch.ps1 -Tail 40
#>
[CmdletBinding()]
param(
    [int]$Tail = 20,
    [string]$DataDir
)

$ErrorActionPreference = 'Stop'

function Resolve-DataDir {
    if ($DataDir) { return $DataDir }
    if ($env:ZCODE_APPROVAL_FLOAT_DATA) { return $env:ZCODE_APPROVAL_FLOAT_DATA }
    return (Join-Path $env:LOCALAPPDATA 'zcode-approval-float')
}

$dir = Resolve-DataDir
$log = Join-Path $dir 'probe.log'

"watching: $log"
"press Ctrl+C to stop"
''

if (-not (Test-Path -LiteralPath $log)) {
    New-Item -ItemType Directory -Path $dir -Force | Out-Null
    New-Item -ItemType File -Path $log -Force | Out-Null
}

Get-Content -LiteralPath $log -Tail $Tail -Encoding UTF8 -Wait
