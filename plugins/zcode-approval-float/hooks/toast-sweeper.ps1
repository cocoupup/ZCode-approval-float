#requires -Version 5.1
<#
.SYNOPSIS
    Withdraws orphaned approval toasts (P1 / M4).

.DESCRIPTION
    ZCode settles a permission with Promise.race([hooks, client decision]). When
    the native card wins, ZCode aborts the hook with `taskkill /pid <hook> /T /F`
    - and /T kills the hook's whole process tree. Verified 2026-12-01: a reaper
    started by the hook via Start-Process dies together with it, so the watchdog
    must be hosted outside that tree.

    That is why this script is started by Task Scheduler (see
    Start-ZafToastWatcher in toast-engine.ps1) and not by the hook.

    One instance sweeps every pending record:
      * hook process gone (start time checked, so a recycled pid does not count)
      * pending record past its expiresAt
      * action files nobody claimed for 10 minutes
    and exits as soon as no pending record is left, so the periodic trigger does
    not keep a process alive when nothing is pending.

.EXAMPLE
    powershell -NoProfile -File toast-sweeper.ps1
#>
[CmdletBinding()]
param(
    [string]$DataDir,
    [int]$PollMs = 1500
)

$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot 'toast-engine.ps1')
if ($DataDir) { [void](Set-ZafDataDir -Path $DataDir) }

# Task Scheduler may fire while a previous run is still sweeping; the second
# instance has nothing to add, so let it exit instead of racing.
$mutex = New-Object System.Threading.Mutex($false, 'Global\ZcodeApprovalFloatSweeper')
if (-not $mutex.WaitOne(0)) { exit 0 }

function Test-PendingHookAlive {
    param($Record)

    try {
        $proc = Get-Process -Id ([int]$Record.hookPid) -ErrorAction Stop
    }
    catch {
        return $false
    }

    if ($Record.hookStart) {
        try {
            $expected = [DateTime]::Parse([string]$Record.hookStart, $null, [Globalization.DateTimeStyles]::RoundtripKind)
            $actual = $proc.StartTime.ToUniversalTime()
            if ([Math]::Abs(($actual - $expected).TotalSeconds) -gt 2) { return $false }
        }
        catch { }
    }
    return $true
}

$pendingDir = Get-ZafPendingDir
$nextSweep = [DateTime]::UtcNow

try {
    while ($true) {
        $records = @(Get-ChildItem -LiteralPath $pendingDir -Filter '*.json' -File -ErrorAction SilentlyContinue)
        if ($records.Count -eq 0) { exit 0 }

        foreach ($file in $records) {
            $record = $null
            try {
                $record = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
            }
            catch {
                # Unreadable record: drop it rather than sweep forever.
                Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue
                continue
            }

            $tag = [string]$record.tag
            if (-not $tag) {
                Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue
                continue
            }

            $expired = $false
            if ($record.expiresAt) {
                try {
                    $expiresAt = [DateTime]::Parse([string]$record.expiresAt, $null, [Globalization.DateTimeStyles]::RoundtripKind)
                    $expired = [DateTime]::UtcNow -ge $expiresAt
                }
                catch { }
            }

            if ($expired -or -not (Test-PendingHookAlive -Record $record)) {
                [void](Remove-ZafToast -Tag $tag)
                Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue
                Write-ZafLog -Event 'sweeper-removed' -Extra @{
                    tag    = $tag
                    reason = $(if ($expired) { 'expired' } else { 'hook-gone' })
                    hookPid = $record.hookPid
                }
            }
        }

        if ([DateTime]::UtcNow -ge $nextSweep) {
            [void](Remove-ZafStaleActions -OlderThanMinutes 10)
            $nextSweep = [DateTime]::UtcNow.AddSeconds(60)
        }

        Start-Sleep -Milliseconds $PollMs
    }
}
finally {
    try { $mutex.ReleaseMutex() } catch { }
    $mutex.Dispose()
}
