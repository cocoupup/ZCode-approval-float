#requires -Version 5.1
<#
.SYNOPSIS
    ZCode Stop hook - task-completion notification (P2a).

.DESCRIPTION
    Posts a notification-only toast when the main session finishes a turn while
    ZCode is not in front of the user. When ZCode is visible and in front, the
    result of the turn is already on screen, so the hook stays silent - the same
    rule the approval path uses (see foreground.ps1).

    Payload arrives on stdin, verified against zcode.cjs (0.18.3):

        agent_type, hook_event_name, permission_mode, session_id,
        transcript_path, last_assistant_message, stop_hook_active

    last_assistant_message is the text the model just produced; it becomes the
    toast body (whitespace collapsed, truncated).

    This hook never decides anything, so it writes nothing to stdout. The
    "continue the model" variant - top-level {"decision":"block","reason":...} -
    is deliberately not implemented: it changes conversation semantics and needs
    its own verification round.

.NOTES
    Config: <data>\notify.json, all keys optional

        { "enabled": true, "always": false, "silent": false,
          "foregroundProcess": "ZCode", "maxBodyChars": 160,
          "reply": false, "replyWaitMs": 60000 }

    enabled            false turns notifications off (default true)
    always             skip the foreground gate; manual testing only
    silent             post without sound (default false: ZCode's own
                       task notification can be switched off in its settings,
                       so this toast is the only audible cue left)
    foregroundProcess  process name that counts as "the app is in front"
    maxBodyChars       body truncation length
    reply              P2b: add up to three reply buttons to the toast and, when
                       one is clicked within replyWaitMs, continue the session
                       with that button's text (top-level {"decision":"block"} -
                       the text arrives as hook context, not as a user message)
    replyWaitMs        how long the hook keeps waiting for that click
    replies            [{ label, text }] pairs used as those buttons
    replyInput         true (default) adds a 「回复…」 button that opens a small
                       text dialog (reply-input.ps1); false keeps only the
                       fixed choices

    Why buttons and not a text box: protocol activation delivers only the URL.
    A toast text input is only visible to background activation, which needs a
    COM activator (same work as P3's packaged activator). Verified 2026-12-02:
    clicking a send button with text typed in produced a URL with the token and
    nothing else.

    The runtime caps Stop-hook continuations at 3 per turn (U0c in zcode.cjs),
    and sets stop_hook_active on the next Stop, which this hook treats as
    "do not notify again".

    Log: <data>\notify.log

.EXAMPLE
    Get-Content tools\sample-stop.json -Raw |
      powershell -NoProfile -ExecutionPolicy Bypass -File `
        plugins\zcode-approval-float\hooks\stop-notify.ps1 -Always -DryRun
#>
[CmdletBinding()]
param(
    [string]$DataDir,

    # The process that counts as "the app is in front of the user".
    [string]$ForegroundProcess,

    # Skip the foreground gate. Manual verification only.
    [switch]$Always,

    # Post without sound.
    [switch]$Silent,

    # P2b: add a reply box to the toast and continue the session with the answer.
    [switch]$Reply,

    [int]$ReplyWaitMs = -1,

    # Log the decision and print what would be posted, without posting.
    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

function Resolve-DataDir {
    # Same order as permission-probe.ps1: ${ZCODE_PLUGIN_DATA} only exists
    # inside the hook process, so terminal tools must not rely on it.
    if ($DataDir) { return $DataDir }
    if ($env:ZCODE_APPROVAL_FLOAT_DATA) { return $env:ZCODE_APPROVAL_FLOAT_DATA }
    return (Join-Path $env:LOCALAPPDATA 'zcode-approval-float')
}

function Write-NotifyLog {
    param(
        [Parameter(Mandatory = $true)][string]$Event,
        [hashtable]$Extra = @{}
    )

    $record = [ordered]@{
        ts    = (Get-Date).ToString('o')
        pid   = $PID
        event = $Event
    }
    foreach ($key in $Extra.Keys) { $record[$key] = $Extra[$key] }

    try {
        $line = $record | ConvertTo-Json -Compress -Depth 6
        Add-Content -LiteralPath (Join-Path $script:DataDir 'notify.log') -Value $line -Encoding UTF8
    }
    catch {
        # Logging must never break the turn.
    }
}

function Get-NotifyConfig {
    <#
        notify.json is optional; every key falls back to a default.
    #>
    $defaults = [ordered]@{
        enabled           = $true
        always            = $false
        silent            = $false
        foregroundProcess = 'ZCode'
        maxBodyChars      = 160
        reply             = $false
        replyWaitMs       = 60000
        replyInput        = $true
        replies           = @(
            [ordered]@{ label = '继续'; text = '继续' }
            [ordered]@{ label = '知道了'; ack = $true }
            [ordered]@{ label = '重做'; text = '刚才的结果不对，换个思路重做' }
        )
    }

    $path = Join-Path $script:DataDir 'notify.json'
    if (-not (Test-Path -LiteralPath $path)) { return [pscustomobject]$defaults }

    try {
        $cfg = Get-Content -LiteralPath $path -Raw -Encoding UTF8 | ConvertFrom-Json
        foreach ($key in @($defaults.Keys)) {
            if ($null -eq $cfg.PSObject.Properties[$key]) { continue }
            $defaults[$key] = $cfg.$key
        }
    }
    catch {
        Write-NotifyLog -Event 'config-error' -Extra @{ error = $_.Exception.Message }
    }
    return [pscustomobject]$defaults
}

function Format-NotifyBody {
    param([string]$Text, [int]$MaxChars = 160)

    if (-not $Text) { return '' }
    $flat = ($Text -replace '\s+', ' ').Trim()
    if ($flat.Length -eq 0) { return '' }
    if ($flat.Length -gt $MaxChars) { $flat = $flat.Substring(0, $MaxChars) + '…' }
    return $flat
}

function ConvertTo-ZafAsciiJson {
    <#
        stdout must stay ASCII: PowerShell 5.1 has no reliable UTF-8 output
        encoding for a native child process. ConvertTo-Json handles quoting and
        control characters, then every non-ASCII character is escaped as \\uXXXX.
    #>
    param($Object)

    $json = $Object | ConvertTo-Json -Compress -Depth 5
    $sb = New-Object System.Text.StringBuilder
    foreach ($ch in $json.ToCharArray()) {
        $code = [int]$ch
        if ($code -gt 127) { [void]$sb.Append('\u' + $code.ToString('x4')) }
        else { [void]$sb.Append($ch) }
    }
    return $sb.ToString()
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------

$script:DataDir = Resolve-DataDir
if (-not (Test-Path -LiteralPath $script:DataDir)) {
    New-Item -ItemType Directory -Path $script:DataDir -Force | Out-Null
}

# Both are libraries (no param blocks): dot-sourcing cannot rebind our params.
. (Join-Path $PSScriptRoot 'foreground.ps1')
. (Join-Path $PSScriptRoot 'toast-engine.ps1')
[void](Set-ZafDataDir -Path $script:DataDir)

# ZCode writes the payload as UTF-8. [Console]::In decodes with the OEM code
# page (936 on this machine), which turns every Chinese character into '?' -
# and the body of this notification is Chinese. Read the raw stream as UTF-8.
$stdinStream = [Console]::OpenStandardInput()
$reader = New-Object System.IO.StreamReader($stdinStream, (New-Object System.Text.UTF8Encoding($false)))
try { $rawInput = $reader.ReadToEnd() } finally { $reader.Dispose() }
$hookInput = $null
if ($rawInput -and $rawInput.Trim().Length -gt 0) {
    try { $hookInput = $rawInput | ConvertFrom-Json }
    catch { Write-NotifyLog -Event 'input-parse-error' -Extra @{ error = $_.Exception.Message } }
}

$config = Get-NotifyConfig
if ($PSBoundParameters.ContainsKey('ForegroundProcess') -and $ForegroundProcess) { $config.foregroundProcess = $ForegroundProcess }
if ($Always) { $config.always = $true }
if ($Silent) { $config.silent = $true }
if ($Reply) { $config.reply = $true }
if ($ReplyWaitMs -ge 0) { $config.replyWaitMs = $ReplyWaitMs }

$agent = if ($hookInput -and $hookInput.agent_type) { [string]$hookInput.agent_type } else { '' }
$stopActive = ($hookInput -and $hookInput.stop_hook_active -eq $true)
$message = if ($hookInput -and $hookInput.last_assistant_message) { [string]$hookInput.last_assistant_message } else { '' }
$body = Format-NotifyBody -Text $message -MaxChars ([int]$config.maxBodyChars)
if (-not $body) { $body = '本轮已结束' }

$baseExtra = @{
    agent   = $agent
    session = $(if ($hookInput) { [string]$hookInput.session_id } else { '' })
    body    = $body
}
$sessionId = [string]$baseExtra.session

# Body click: the handler raises the ZCode window. Carrying the token makes the
# waiting hook consume the click immediately instead of sitting out replyWaitMs.
$openArgs = 'open=1'
if ($sessionId) { $openArgs += '&session=' + [uri]::EscapeDataString($sessionId) }
$openUrl = "$($script:ZafToastProtocol)://open?$openArgs"

Write-NotifyLog -Event 'start' -Extra $baseExtra

try {
    if ($config.enabled -ne $true) {
        Write-NotifyLog -Event 'skip' -Extra @{ reason = 'disabled' }
        exit 0
    }

    # Set when the model is already continuing because of this hook. Notifying
    # again there would double-post for one user-visible turn.
    if ($stopActive) {
        Write-NotifyLog -Event 'skip' -Extra @{ reason = 'stop-hook-active' }
        exit 0
    }

    # Subagents end their own turns; only the main session maps to "the task".
    if ($agent -and $agent -ne 'main') {
        Write-NotifyLog -Event 'skip' -Extra @{ reason = 'subagent' }
        exit 0
    }

    if ($config.always -ne $true) {
        $gate = Get-ZafForegroundState -ProcessName ([string]$config.foregroundProcess)
        Write-NotifyLog -Event 'gate' -Extra @{
            decision = $gate.decision
            reason   = $gate.reason
            fg       = $gate.foregroundName
            visible  = $gate.visible
            quns     = $gate.quns
        }
        if ($gate.decision -eq 'native') {
            Write-NotifyLog -Event 'skip' -Extra @{ reason = 'zcode-visible' }
            exit 0
        }
    }

    if ($DryRun) {
        Write-NotifyLog -Event 'dry-run' -Extra @{ title = 'ZCode 任务完成'; body = $body }
        [pscustomobject]@{
            wouldPost = $true
            title     = 'ZCode 任务完成'
            body      = $body
            scenario  = (Get-ZafScenario)
            silent    = [bool]$config.silent
            agent     = $agent
        } | Format-List
        exit 0
    }

    $title = 'ZCode 任务完成'
    $tag = New-ZafTag

    if ($config.reply -eq $true) {
        # P2b: three reply buttons instead of a text box. Protocol activation
        # cannot carry typed text (verified 2026-12-02: the activation URL had
        # the token and nothing else), so the answer travels as "which button".
        # The hook stays alive until a button is clicked or the wait expires,
        # because only a hook that is still running can turn it into a
        # continuation.
        $token = New-ZafToken
        $inline = $false
        $choices = @()
        $index = 0
        foreach ($item in @($config.replies)) {
            if ($index -ge 3) { break }
            if (-not $item) { continue }
            # An "ack" entry dismisses the toast without answering: the hook
            # gets a click, writes no decision and the turn stays finished.
            if (-not $item.ack -and -not $item.text) { continue }
            $choices += @{
                label = [string]$item.label
                url   = (Get-ZafActionUrl -Action 'reply' -Token $token) + "&r=$index"
            }
            $index++
        }
        if ($config.replyInput -ne $false) {
            # First notification on a fresh install: the AUMID and the activator
            # are not there yet, and inline input needs both. Registering here
            # (once) compiles the activator inside the hook's 90s budget; if the
            # machine has no MSVC the fallback dialog is used instead.
            if (-not (Test-ZafToastRegistered)) { [void](Register-ZafToastApp) }

            # Inline input needs the COM activator: Windows hands the typed text
            # to a background-activated button only (P3b). Without the
            # activator, fall back to the dialog so free text stays possible.
            if (Test-ZafActivatorReady) {
                $inline = $true
            }
            else {
                $choices += @{ label = '回复…'; url = (Get-ZafActionUrl -Action 'reply' -Token $token) + '&input=1' }
            }
        }

        if ($choices.Count -eq 0 -and -not $inline) {
            Write-NotifyLog -Event 'skip' -Extra @{ reason = 'no-reply-choices' }
            exit 0
        }

        $toastArgs = @{
            Title    = $title
            Body     = $body
            Tag      = $tag
            OpenUrl  = ($openUrl + '&token=' + $token)
            Sound    = (-not $config.silent)
            Choices  = $choices
        }
        if ($inline) {
            $toastArgs.InputId = 'reply'
            $toastArgs.InputPlaceholder = '回复 ZCode…'
            $toastArgs.InputText = '发送'
            $toastArgs.InputUrl = (Get-ZafActionUrl -Action 'reply' -Token $token) + '&inline=1'
        }

        $posted = Show-ZafToast @toastArgs
        Write-NotifyLog -Event 'posted' -Extra @{
            tag    = $tag
            ok     = $posted.ok
            error  = $posted.error
            reply  = $true
            inline = $inline
            token  = $token
            agent  = $agent
        }
        if (-not $posted.ok) { exit 0 }

        $waitMs = [int]$config.replyWaitMs
        if ($waitMs -le 0) { $waitMs = 60000 }

        $action = Wait-ZafDecision -Token $token -TimeoutMs $waitMs
        [void](Remove-ZafToast -Tag $tag)

        $replyText = ''
        $acknowledged = $false
        $opened = $false
        if ($action -and $action.action -eq 'open') {
            # Body click: focus-window.ps1 already raised ZCode. Nothing to say.
            $opened = $true
            Write-NotifyLog -Event 'opened' -Extra @{ tag = $tag; session = $sessionId }
        }
        elseif ($action -and $action.action -eq 'reply') {
            if ($action.choice -match '^\d+$') {
                $picked = @($config.replies)[[int]$action.choice]
                if ($picked -and $picked.ack) { $acknowledged = $true }
                elseif ($picked) { $replyText = [string]$picked.text }
            }
            elseif ($action.text) {
                # Written by the reply dialog (reply-input.ps1).
                $replyText = [string]$action.text
            }
        }

        if ($acknowledged) {
            Write-NotifyLog -Event 'ack' -Extra @{ tag = $tag; session = $sessionId }
        }
        elseif ($replyText) {
            Write-NotifyLog -Event 'reply' -Extra @{ tag = $tag; chars = $replyText.Length; text = $replyText }
            # Top-level decision, not hookSpecificOutput: the runtime reads it
            # there and injects the text as hook context (U0c caps this at 3).
            [Console]::Out.Write((ConvertTo-ZafAsciiJson -Object ([ordered]@{ decision = 'block'; reason = $replyText })))
        }
        elseif (-not $opened) {
            Write-NotifyLog -Event 'reply-none' -Extra @{ tag = $tag; waitedMs = $waitMs }
        }
        exit 0
    }

    # Plain notice: no buttons, but the body still focuses ZCode. Without a
    # token the handler stops after focusing, so nothing is left to clean up.
    $posted = Show-ZafToast -Title $title -Body $body -Tag $tag -OpenUrl $openUrl -Sound:(-not $config.silent)
    Write-NotifyLog -Event 'posted' -Extra @{
        tag   = $tag
        ok    = $posted.ok
        error = $posted.error
        agent = $agent
    }
}
catch {
    Write-NotifyLog -Event 'error' -Extra @{ error = $_.Exception.Message; at = $_.InvocationInfo.PositionMessage }
}

Write-NotifyLog -Event 'end'
exit 0
