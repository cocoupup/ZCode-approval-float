#requires -Version 5.1
<#
.SYNOPSIS
    Offline harness for the P2 Stop-notification hook.

.DESCRIPTION
    Feeds tools\sample-stop.json into stop-notify.ps1 the same way ZCode does
    (JSON on stdin, no args but the hook's own), then shows the tail of
    notify.log so the decision path is visible.

    -Action dry    foreground gate is still applied; prints what would be posted
    -Action show   skips the gate and posts a real toast (visible on the desktop)
    -Action reply  posts the reply toast and plays a fixed-button click
    -Action inline posts the reply toast with a text box and drives the real
                   activator, so the typed text has to come back through
                   %LOCALAPPDATA%\zcode-approval-float\ZafToastActivator.exe
    -Action status notify.json plus the last log lines

.EXAMPLE
    powershell -NoProfile -File tools\stop-notify-test.ps1 -Action dry
    powershell -NoProfile -File tools\stop-notify-test.ps1 -Action show
    powershell -NoProfile -File tools\stop-notify-test.ps1 -Action inline -InlineText '继续，用方案B'
#>
[CmdletBinding()]
param(
    [ValidateSet('dry', 'show', 'status', 'reply', 'inline', 'ack', 'open')]
    [string]$Action = 'dry',

    [string]$DataDir,

    [string]$Sample,

    # -Action reply: which reply button the simulated click presses (0-based).
    [int]$ReplyIndex = 0,

    # -Action reply: text the hook is expected to return for that button.
    # Empty = derive from the installed notify.json replies[$ReplyIndex].
    [string]$ExpectText,

    # -Action inline: text typed into the toast, delivered through the activator.
    [string]$InlineText = '继续，用方案B',

    # -Action reply/inline: how long the hook waits for that click.
    [int]$ReplyWaitMs = 30000
)

$ErrorActionPreference = 'Stop'

function Resolve-DataDir {
    if ($DataDir) { return $DataDir }
    if ($env:ZCODE_APPROVAL_FLOAT_DATA) { return $env:ZCODE_APPROVAL_FLOAT_DATA }
    return (Join-Path $env:LOCALAPPDATA 'zcode-approval-float')
}

$root = Split-Path -Parent $PSScriptRoot
$hook = Join-Path $root 'plugins\zcode-approval-float\hooks\stop-notify.ps1'
if (-not $Sample) { $Sample = Join-Path $PSScriptRoot 'sample-stop.json' }

if (-not (Test-Path -LiteralPath $hook)) { throw "hook not found: $hook" }
if (-not (Test-Path -LiteralPath $Sample)) { throw "sample not found: $Sample" }

$dataDir = Resolve-DataDir
$notifyFile = Join-Path $dataDir 'notify.json'
$notifyLog = Join-Path $dataDir 'notify.log'

if ($Action -eq 'reply' -or $Action -eq 'inline' -or $Action -eq 'ack' -or $Action -eq 'open') {
    # Runs the hook with -Reply, then plays the click. reply: one of the fixed
    # buttons. ack: the "知道了" button (dismiss, no continuation). open: a
    # click on the body (focus ZCode, then let the hook exit). inline: the
    # toast's text box, routed through the real activator (-SelfTest drives the
    # same URI assembly and file write as a real click).
    $stamp = (Get-Date).ToString('HHmmss')

    # cmd redirection keeps the payload's UTF-8 bytes intact; piping through
    # PowerShell would re-encode them (HANDOVER §8.4-20).
    $ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    $hookArgs = "-NoProfile -NonInteractive -ExecutionPolicy Bypass -File `"$hook`" -Always -Reply -ReplyWaitMs $ReplyWaitMs"
    if ($DataDir) { $hookArgs += " -DataDir `"$DataDir`"" }

    # StandardInputEncoding does not exist on .NET Framework, so the payload is
    # written as raw UTF-8 bytes through the base stream. cmd redirection was
    # tried first and silently produced nothing (quoting), see §8.4-20.
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $ps
    $psi.Arguments = $hookArgs
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $proc = [System.Diagnostics.Process]::Start($psi)

    $payloadText = Get-Content -LiteralPath $Sample -Raw -Encoding UTF8
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($payloadText)
    $proc.StandardInput.BaseStream.Write($bytes, 0, $bytes.Length)
    $proc.StandardInput.BaseStream.Flush()
    $proc.StandardInput.Close()

    $token = $null
    # Only lines written after we started count: notify.log keeps the previous
    # run's "posted reply" line, and matching it hands out a stale token.
    $skipLines = if (Test-Path -LiteralPath $notifyLog) { @(Get-Content -LiteralPath $notifyLog -Encoding UTF8).Count } else { 0 }
    $deadline = (Get-Date).AddSeconds(20)
    while (-not $token -and (Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 250
        if (-not (Test-Path -LiteralPath $notifyLog)) { continue }
        $line = Get-Content -LiteralPath $notifyLog -Encoding UTF8 | Select-Object -Skip $skipLines |
        Where-Object { $_ -match '"event":"posted"' -and $_ -match '"reply":true' } | Select-Object -Last 1
        if ($line) { $token = ([regex]::Match($line, '"token":"([0-9a-f]{32})"')).Groups[1].Value }
    }
    if (-not $token) { throw 'no reply toast token appeared' }

    $expect = $ExpectText
    $expectSilent = ($Action -eq 'ack' -or $Action -eq 'open')
    $actions = Join-Path $dataDir 'actions'

    if ($Action -eq 'inline') {
        # The activator appends &reply=<percent-encoded> to the button args.
        $exe = Join-Path $dataDir 'ZafToastActivator.exe'
        if (-not (Test-Path -LiteralPath $exe)) {
            throw 'activator missing: run tools\toast-test.ps1 -Action register first'
        }
        $posted = Get-Content -LiteralPath $notifyLog -Encoding UTF8 | Select-Object -Skip $skipLines |
        Where-Object { $_ -match '"event":"posted"' } | Select-Object -Last 1
        if ($posted -notmatch '"inline":true') {
            $proc | Stop-Process -Force -ErrorAction SilentlyContinue
            throw 'toast was posted without inline input (activator not ready)'
        }
        "token  : $token"
        "inline : text=$InlineText"
        # The activator is a GUI-subsystem exe, so & does not wait for it;
        # Start-Process -Wait is the only way to see its exit code.
        $run = Start-Process -FilePath $exe -WindowStyle Hidden -Wait -PassThru -ArgumentList @(
            '-DataDir', ('"' + $dataDir + '"'),
            '-SelfTest', ('"' + $InlineText + '"'),
            '-SelfTestToken', $token
        )
        if ($run.ExitCode -ne 0) { throw "activator self-test exited $($run.ExitCode)" }
        $expect = $InlineText
    }
    else {
        if (-not (Test-Path -LiteralPath $actions)) { New-Item -ItemType Directory -Path $actions -Force | Out-Null }
        if (-not $ExpectText -and -not $expectSilent) {
            $expect = '继续'
            $notifyCfg = Join-Path $dataDir 'notify.json'
            if (Test-Path -LiteralPath $notifyCfg) {
                try {
                    $n = Get-Content -LiteralPath $notifyCfg -Raw -Encoding UTF8 | ConvertFrom-Json
                    if ($n.replies -and $n.replies.Count -gt $ReplyIndex) {
                        $entry = $n.replies[$ReplyIndex]
                        if ($entry.ack) { $expectSilent = $true } else { $expect = [string]$entry.text }
                    }
                } catch { }
            }
        }
        if (-not (Test-Path -LiteralPath $actions)) { New-Item -ItemType Directory -Path $actions -Force | Out-Null }
        "token  : $token"
        if ($Action -eq 'open') {
            "body   : click opens ZCode, hook must exit without a decision"
            $url = "zcode-approval-float://open?open=1&token=$token&session=session-sample-0002"
        }
        else {
            "button : #$ReplyIndex (expect: $(if ($expectSilent) { 'dismiss, no reply' } else { $expect }))"
            $url = "zcode-approval-float://reply/?token=$token&r=$ReplyIndex"
        }
        Set-Content -LiteralPath (Join-Path $actions ("sim-" + $token.Substring(0, 8) + ".url")) -Value $url -Encoding ASCII
    }

    [void]$proc.WaitForExit($ReplyWaitMs + 20000)

    $stdout = $proc.StandardOutput.ReadToEnd().Trim()
    $stderr = $proc.StandardError.ReadToEnd().Trim()
    if ($stderr) { "stderr : $stderr" }
    "stdout : $stdout"
    if ($stdout) {
        $obj = $stdout | ConvertFrom-Json
        "decoded: decision=$($obj.decision) reason=$($obj.reason)"
        if ($obj.decision -eq 'block' -and $obj.reason -eq $expect) { 'RESULT: PASS' } else { 'RESULT: FAIL mismatch' }
    }
    elseif ($expectSilent) {
        # ack / body click: the turn stays finished, so no decision on stdout.
        # Empty stdout alone would also match a hook that simply timed out and
        # never saw the click, so require the matching log line.
        $want = if ($Action -eq 'open') { '"event":"opened"' } else { '"event":"ack"' }
        $saw = $false
        if (Test-Path -LiteralPath $notifyLog) {
            $saw = [bool](Get-Content -LiteralPath $notifyLog -Encoding UTF8 | Select-Object -Skip $skipLines |
                Where-Object { $_.Contains($want) })
        }
        if ($saw) { 'RESULT: PASS (no decision, as expected)' } else { 'RESULT: FAIL hook never acknowledged the click' }
    }
    else {
        'RESULT: FAIL empty stdout'
    }

    return
}

if ($Action -eq 'status') {
    "data dir   : $dataDir"
    if (Test-Path -LiteralPath $notifyFile) {
        "notify.json: " + (Get-Content -LiteralPath $notifyFile -Raw -Encoding UTF8).Trim()
    }
    else {
        'notify.json: (absent -> enabled, gated, silent)'
    }
    if (Test-Path -LiteralPath $notifyLog) {
        ''
        'last notify.log lines:'
        Get-Content -LiteralPath $notifyLog -Tail 8 -Encoding UTF8
    }
    return
}

$payload = Get-Content -LiteralPath $Sample -Raw -Encoding UTF8

# PowerShell 5.1 encodes text piped to a native process with ASCII by default,
# which would turn the sample's Chinese into '?'. ZCode writes UTF-8 bytes, so
# the harness must too.
$OutputEncoding = New-Object System.Text.UTF8Encoding($false)

$hookArgs = @('-NoProfile', '-NonInteractive', '-ExecutionPolicy', 'Bypass', '-File', $hook)
if ($DataDir) { $hookArgs += @('-DataDir', $DataDir) }
if ($Action -eq 'show') { $hookArgs += '-Always' }
else { $hookArgs += '-DryRun' }

$skip = 0
if (Test-Path -LiteralPath $notifyLog) {
    $skip = @(Get-Content -LiteralPath $notifyLog -Encoding UTF8).Count
}

$payload | & powershell.exe @hookArgs | Out-Host
$exit = $LASTEXITCODE

"exit   : $exit"

if (Test-Path -LiteralPath $notifyLog) {
    ''
    'notify.log:'
    Get-Content -LiteralPath $notifyLog -Encoding UTF8 | Select-Object -Skip $skip | ForEach-Object { '  ' + $_ }
}
