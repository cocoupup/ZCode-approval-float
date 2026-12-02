#requires -Version 5.1
<#
.SYNOPSIS
    ZCode PermissionRequest hook — approval float probe.

.DESCRIPTION
    Reads the hook payload from stdin, records it, then produces a permission
    decision according to the mode selected in the plugin data directory
    (mode.json) or by -Mode.

    Modes
      native   pass through: exit 0 with no output, ZCode shows its own prompt (default)
      allow    immediately answer "allow"
      deny     immediately answer "deny"
      control  wait for a decision.json written by an external tester, then answer
      dialog   show a top-most WinForms dialog (stand-in for the eventual Toast)
      toast    P1: if ZCode is in front, pass through; otherwise post the Windows
               approval toast and wait for the clicked button (M3)
      hold     sleep for -WaitMs and exit 0; used to observe whether ZCode
               cancels a hook when the user answers in the app

    Decisions are written to stdout as the strict hookSpecificOutput JSON.
    Everything else goes to <data>\probe.log.

.NOTES
    This file is deliberately dependency free: PowerShell 5.1 only, no Node.
#>
[CmdletBinding()]
param(
    [ValidateSet('native', 'allow', 'deny', 'control', 'dialog', 'hold', 'toast')]
    [string]$Mode,

    [int]$WaitMs = -1,

    [string]$DataDir,

    # toast mode: the process that counts as "the app is in front of the user".
    [string]$ForegroundProcess = 'ZCode',

    # toast mode: skip the foreground gate. Manual verification only.
    [switch]$ToastAlways,

    # toast mode: keep the toast silent (tests, repeated runs).
    [switch]$Silent
)

$ErrorActionPreference = 'Stop'

function Resolve-DataDir {
    # Deliberately NOT ${ZCODE_PLUGIN_DATA}: ZCode injects it into the hook
    # process only, so a control script run from a terminal would resolve a
    # different directory and write mode.json where the hook never reads it.
    if ($DataDir) { return $DataDir }
    if ($env:ZCODE_APPROVAL_FLOAT_DATA) { return $env:ZCODE_APPROVAL_FLOAT_DATA }
    return (Join-Path $env:LOCALAPPDATA 'zcode-approval-float')
}

function Write-ProbeLog {
    param(
        [Parameter(Mandatory = $true)][string]$Event,
        [hashtable]$Extra = @{}
    )

    $record = [ordered]@{
        ts   = (Get-Date).ToString('o')
        pid  = $PID
        event = $Event
    }
    foreach ($key in $Extra.Keys) { $record[$key] = $Extra[$key] }

    try {
        $line = $record | ConvertTo-Json -Compress -Depth 6
        Add-Content -LiteralPath (Join-Path $script:DataDir 'probe.log') -Value $line -Encoding UTF8
    }
    catch {
        # Logging must never break a permission decision.
    }
}

function Format-ToolSummary {
    param($HookInput)

    if (-not $HookInput) { return '' }
    $toolInput = $HookInput.tool_input
    if (-not $toolInput) { return '' }

    if ($toolInput.PSObject.Properties['command'] -and $toolInput.command) {
        $text = [string]$toolInput.command
    }
    elseif ($toolInput.PSObject.Properties['file_path'] -and $toolInput.file_path) {
        $text = [string]$toolInput.file_path
    }
    else {
        try { $text = ($toolInput | ConvertTo-Json -Compress -Depth 4) } catch { $text = '' }
    }

    $text = ($text -replace '\s+', ' ').Trim()
    if ($text.Length -gt 400) { $text = $text.Substring(0, 400) + '…' }
    return $text
}

function Get-SessionRules {
    param($HookInput)

    if (-not $HookInput) { return @() }
    $suggestions = $HookInput.permission_suggestions
    if (-not $suggestions) { return @() }

    $updates = @()
    foreach ($item in @($suggestions)) {
        if (-not $item) { continue }
        if ($item.type -ne 'addRules' -or -not $item.rules) { continue }

        $rules = @()
        foreach ($rule in @($item.rules)) {
            if (-not $rule -or -not $rule.toolName) { continue }
            $entry = [ordered]@{ toolName = [string]$rule.toolName }
            if ($rule.ruleContent) { $entry.ruleContent = [string]$rule.ruleContent }
            $rules += $entry
        }
        if ($rules.Count -eq 0) { continue }

        $behavior = 'allow'
        if ($item.behavior -in @('allow', 'deny', 'ask')) { $behavior = [string]$item.behavior }
        $updates += [ordered]@{ type = 'addRules'; behavior = $behavior; rules = $rules }
    }
    return $updates
}

function Write-Decision {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('allow', 'deny')][string]$Behavior,
        [string]$Message,
        [array]$PermissionUpdates = @()
    )

    $decision = [ordered]@{ behavior = $Behavior }
    if ($Behavior -eq 'deny' -and $Message) { $decision.message = $Message }
    if ($Behavior -eq 'allow' -and $PermissionUpdates.Count -gt 0) {
        $decision.permissionUpdates = $PermissionUpdates
    }

    $payload = [ordered]@{
        hookSpecificOutput = [ordered]@{
            hookEventName = 'PermissionRequest'
            decision      = $decision
        }
    }

    # ASCII only: PowerShell 5.1 stdout encoding can corrupt non-ASCII JSON.
    $payload | ConvertTo-Json -Compress -Depth 10
}

function Resolve-Mode {
    param([int]$WaitMs)

    $forceToast = $false

    if ($Mode) {
        $effective = $Mode
    }
    else {
        $effective = $null
        $modeFile = Join-Path $script:DataDir 'mode.json'
        if (Test-Path -LiteralPath $modeFile) {
            try {
                $cfg = Get-Content -LiteralPath $modeFile -Raw -Encoding UTF8 | ConvertFrom-Json
                if ($cfg.mode) { $effective = [string]$cfg.mode }
                if ($WaitMs -lt 0 -and $cfg.waitMs) { $WaitMs = [int]$cfg.waitMs }
                # Testing switch: skip the foreground gate so the toast branch
                # can be exercised without rearranging windows.
                if ($cfg.toastAlways -eq $true) { $forceToast = $true }
            }
            catch { }
        }
        if (-not $effective) { $effective = 'native' }
    }

    if ($WaitMs -lt 0) { $WaitMs = 15000 }
    return [pscustomobject]@{ Mode = $effective; WaitMs = $WaitMs; ForceToast = $forceToast }
}

function Invoke-ControlMode {
    param([int]$WaitMs, [array]$PermissionUpdates)

    $decisionFile = Join-Path $script:DataDir 'decision.json'
    $deadline = (Get-Date).AddMilliseconds($WaitMs)

    while ((Get-Date) -lt $deadline) {
        if (Test-Path -LiteralPath $decisionFile) {
            try {
                $decision = Get-Content -LiteralPath $decisionFile -Raw -Encoding UTF8 | ConvertFrom-Json
                Remove-Item -LiteralPath $decisionFile -Force -ErrorAction SilentlyContinue

                $behavior = [string]$decision.behavior
                if ($behavior -notin @('allow', 'deny')) {
                    Write-ProbeLog -Event 'control-bad-behavior' -Extra @{ value = $behavior }
                    return $null
                }

                $useSession = $decision.session -eq $true
                $message = $null
                if ($decision.message) { $message = [string]$decision.message }

                $updates = @()
                if ($useSession) { $updates = $PermissionUpdates }

                return (Write-Decision -Behavior $behavior -Message $message -PermissionUpdates $updates)
            }
            catch {
                Write-ProbeLog -Event 'control-read-error' -Extra @{ error = $_.Exception.Message }
            }
        }
        Start-Sleep -Milliseconds 150
    }
    return $null
}

function Invoke-DialogMode {
    param([int]$WaitMs, [string]$ToolName, [string]$Summary, [array]$PermissionUpdates)

    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing

    $script:dialogChoice = $null

    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'ZCode 审批浮窗'
    $form.Width = 560
    $form.Height = 300
    $form.StartPosition = 'CenterScreen'
    $form.FormBorderStyle = 'FixedDialog'
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.TopMost = $true

    $title = New-Object System.Windows.Forms.Label
    $title.Text = "是否允许 $ToolName 执行该操作？"
    $title.Font = New-Object System.Drawing.Font('Segoe UI', 12, [System.Drawing.FontStyle]::Bold)
    $title.AutoSize = $false
    $title.SetBounds(16, 14, 520, 30)
    $form.Controls.Add($title)

    $body = New-Object System.Windows.Forms.Label
    $body.Text = $Summary
    $body.SetBounds(16, 52, 520, 120)
    $body.AutoEllipsis = $true
    $form.Controls.Add($body)

    $allowButton = New-Object System.Windows.Forms.Button
    $allowButton.Text = '允许'
    $allowButton.SetBounds(16, 190, 150, 34)
    $allowButton.Add_Click({ $script:dialogChoice = 'allow'; $form.Close() })
    $form.Controls.Add($allowButton)

    $sessionButton = New-Object System.Windows.Forms.Button
    $sessionButton.Text = '本会话允许'
    $sessionButton.SetBounds(180, 190, 150, 34)
    $sessionButton.Enabled = ($PermissionUpdates.Count -gt 0)
    $sessionButton.Add_Click({ $script:dialogChoice = 'allow-session'; $form.Close() })
    $form.Controls.Add($sessionButton)

    $denyButton = New-Object System.Windows.Forms.Button
    $denyButton.Text = '拒绝'
    $denyButton.SetBounds(344, 190, 150, 34)
    $denyButton.Add_Click({ $script:dialogChoice = 'deny'; $form.Close() })
    $form.Controls.Add($denyButton)

    $timeout = New-Object System.Windows.Forms.Timer
    $timeout.Interval = 250
    $deadline = (Get-Date).AddMilliseconds($WaitMs)
    $timeout.Add_Tick({
            if ((Get-Date) -ge $deadline) { $script:dialogChoice = 'timeout'; $form.Close() }
        })
    $timeout.Start()

    try {
        [void]$form.ShowDialog()
    }
    finally {
        $timeout.Stop()
        $timeout.Dispose()
        $form.Dispose()
    }

    switch ($script:dialogChoice) {
        'allow' { return (Write-Decision -Behavior 'allow') }
        'allow-session' { return (Write-Decision -Behavior 'allow' -PermissionUpdates $PermissionUpdates) }
        'deny' { return (Write-Decision -Behavior 'deny' -Message 'Rejected from ZCode approval dialog') }
        default { return $null }
    }
}

function Invoke-ToastMode {
    <#
        M3: gate on the foreground, then wait for a toast button.

        Returns { output, outcome }. A null output always means "fall back to
        native"; outcome records which of the four exits was taken so probe.log
        answers "why did nothing happen" without guessing.
    #>
    param(
        [int]$WaitMs,
        [string]$ToolName,
        [string]$Summary,
        [array]$PermissionUpdates,
        [switch]$ForceToast
    )

    $useSound = -not $Silent

    if (-not ($ForceToast -or $ToastAlways)) {
        $gate = Get-ZafForegroundState -ProcessName $ForegroundProcess
        Write-ProbeLog -Event 'toast-gate' -Extra @{
            decision = $gate.decision
            reason   = $gate.reason
            fg       = $gate.foregroundName
            visible  = $gate.visible
            idleMs   = $gate.idleMs
            quns     = $gate.quns
        }
        if ($gate.decision -eq 'native') {
            return [pscustomobject]@{ output = $null; outcome = 'toast-native' }
        }
    }

    $token = New-ZafToken
    $tag = New-ZafTag
    $body = if ($Summary) { "$ToolName`n$Summary" } else { $ToolName }

    # Register and arm the watchdog before the toast exists, so a kill in the
    # next few milliseconds still leaves something able to clean up. The Task
    # Scheduler watcher is the only cleanup path that survives ZCode's tree
    # kill; the old in-tree reaper was removed because it died with the tree.
    [void](New-ZafPending -Tag $tag -Token $token -Tool $ToolName -TimeoutMs $WaitMs)
    [void](Start-ZafToastWatcher -TimeoutMs $WaitMs)

    $shown = Show-ZafToast -Title 'ZCode 需要你的确认' -Body $body -Tag $tag -Token $token -Sound:$useSound
    Write-ProbeLog -Event 'toast-posted' -Extra @{
        tag      = $tag
        token    = $token
        ok       = $shown.ok
        scenario = $shown.scenario
        error    = $shown.error
    }
    if (-not $shown.ok) {
        Remove-ZafPending -Tag $tag
        return [pscustomobject]@{ output = $null; outcome = 'toast-unavailable' }
    }

    $action = Wait-ZafDecision -Token $token -TimeoutMs $WaitMs
    [void](Remove-ZafToast -Tag $tag)
    Remove-ZafPending -Tag $tag

    if (-not $action) {
        Write-ProbeLog -Event 'toast-timeout' -Extra @{ tag = $tag; waitMs = $WaitMs }
        return [pscustomobject]@{ output = $null; outcome = 'toast-timeout' }
    }

    Write-ProbeLog -Event 'toast-decision' -Extra @{ tag = $tag; action = $action.action }

    $output = switch ($action.action) {
        'allow' { Write-Decision -Behavior 'allow' }
        'allow-session' { Write-Decision -Behavior 'allow' -PermissionUpdates $PermissionUpdates }
        'reject' { Write-Decision -Behavior 'deny' -Message 'Rejected from ZCode approval toast' }
    }
    return [pscustomobject]@{ output = $output; outcome = 'toast-decision' }
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------

$script:DataDir = Resolve-DataDir
if (-not (Test-Path -LiteralPath $script:DataDir)) {
    New-Item -ItemType Directory -Path $script:DataDir -Force | Out-Null
}

# Both are libraries: no param blocks, so dot-sourcing cannot rebind -Mode,
# -WaitMs or -DataDir in this scope.
. (Join-Path $PSScriptRoot 'foreground.ps1')
. (Join-Path $PSScriptRoot 'toast-engine.ps1')
[void](Set-ZafDataDir -Path $script:DataDir)

# ZCode writes the payload as UTF-8 bytes; [Console]::In decodes with the OEM
# code page, which turns Chinese tool input into '?' in the toast body and in
# probe.log. Read the raw stream as UTF-8 instead.
$stdinStream = [Console]::OpenStandardInput()
$stdinReader = New-Object System.IO.StreamReader($stdinStream, (New-Object System.Text.UTF8Encoding($false)))
try { $rawInput = $stdinReader.ReadToEnd() } finally { $stdinReader.Dispose() }
$hookInput = $null
if ($rawInput -and $rawInput.Trim().Length -gt 0) {
    try { $hookInput = $rawInput | ConvertFrom-Json }
    catch { Write-ProbeLog -Event 'input-parse-error' -Extra @{ error = $_.Exception.Message } }
}

$resolved = Resolve-Mode -WaitMs $WaitMs
$toolName = ''
if ($hookInput -and $hookInput.tool_name) { $toolName = [string]$hookInput.tool_name }
$summary = Format-ToolSummary -HookInput $hookInput
$sessionUpdates = @(Get-SessionRules -HookInput $hookInput)

$startExtra = @{
    mode      = $resolved.Mode
    waitMs    = $resolved.WaitMs
    tool      = $toolName
    agent     = $(if ($hookInput) { [string]$hookInput.agent_type } else { '' })
    session   = $(if ($hookInput) { [string]$hookInput.session_id } else { '' })
    permMode  = $(if ($hookInput) { [string]$hookInput.permission_mode } else { '' })
    toolUseId = $(if ($hookInput) { [string]$hookInput.tool_use_id } else { '' })
    rules     = $sessionUpdates.Count
    summary   = $summary
}
Write-ProbeLog -Event 'start' -Extra $startExtra

$output = $null
$outcome = 'pass-through'

try {
    switch ($resolved.Mode) {
        'native' { $outcome = 'native' }

        'allow' {
            $output = Write-Decision -Behavior 'allow'
            $outcome = 'allow'
        }

        'deny' {
            $output = Write-Decision -Behavior 'deny' -Message 'Rejected from ZCode approval probe'
            $outcome = 'deny'
        }

        'control' {
            $output = Invoke-ControlMode -WaitMs $resolved.WaitMs -PermissionUpdates $sessionUpdates
            if ($output) { $outcome = 'control-decision' } else { $outcome = 'control-timeout' }
        }

        'dialog' {
            $output = Invoke-DialogMode -WaitMs $resolved.WaitMs -ToolName $toolName -Summary $summary -PermissionUpdates $sessionUpdates
            if ($output) { $outcome = 'dialog-decision' } else { $outcome = 'dialog-timeout' }
        }

        'toast' {
            $result = Invoke-ToastMode -WaitMs $resolved.WaitMs -ToolName $toolName -Summary $summary -PermissionUpdates $sessionUpdates -ForceToast:$resolved.ForceToast
            $output = $result.output
            $outcome = $result.outcome
        }

        'hold' {
            Write-ProbeLog -Event 'hold-begin' -Extra @{ waitMs = $resolved.WaitMs }
            Start-Sleep -Milliseconds $resolved.WaitMs
            $outcome = 'hold-end'
        }
    }
}
catch {
    Write-ProbeLog -Event 'error' -Extra @{ error = $_.Exception.Message; at = $_.InvocationInfo.PositionMessage }
    $outcome = 'error'
}

Write-ProbeLog -Event 'end' -Extra @{ outcome = $outcome; emitted = [bool]$output }

if ($output) {
    # stdout carries the decision and nothing else
    [Console]::Out.Write($output)
}

exit 0
