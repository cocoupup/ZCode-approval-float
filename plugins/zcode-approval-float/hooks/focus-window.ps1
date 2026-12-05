#requires -Version 5.1
<#
.SYNOPSIS
    Brings the ZCode window back to the front.

.DESCRIPTION
    A completion toast carries launch="zcode-approval-float://open?open=1&...",
    so clicking the notification body lands here through the protocol handler.
    The handler starts this script before any hook sees the click, which means
    it also works for plain notices where no hook is waiting at all.

    ZCode exposes no documented deep link that selects a session, so this
    restores and raises the main window; the session id is only logged. If the
    runtime grows a deep link, add it here and the toast needs no change.

    Windows refuses SetForegroundWindow when the calling process does not own
    the foreground window, so the fallback attaches to the foreground thread
    for the duration of the call.
#>
[CmdletBinding()]
param(
    [string]$ProcessName = 'ZCode',
    [string]$SessionId,
    [string]$DataDir
)

$ErrorActionPreference = 'Stop'

function Resolve-DataDir {
    if ($DataDir) { return $DataDir }
    if ($env:ZCODE_APPROVAL_FLOAT_DATA) { return $env:ZCODE_APPROVAL_FLOAT_DATA }
    return (Join-Path $env:LOCALAPPDATA 'zcode-approval-float')
}

function Write-FocusLog {
    param([string]$Event, [hashtable]$Extra)
    try {
        $dir = Resolve-DataDir
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $record = [ordered]@{ ts = (Get-Date).ToString('o'); pid = $PID; event = $Event }
        if ($Extra) { foreach ($k in $Extra.Keys) { $record[$k] = $Extra[$k] } }
        $line = ($record | ConvertTo-Json -Compress -Depth 4)
        Add-Content -LiteralPath (Join-Path $dir 'focus.log') -Value $line -Encoding UTF8
    }
    catch { }
}

if (-not ('ZafWindow' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public static class ZafWindow {
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);
    [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);
}
'@
}

$target = Get-Process -Name $ProcessName -ErrorAction SilentlyContinue |
    Where-Object { $_.MainWindowHandle -ne 0 } |
    Select-Object -First 1

if (-not $target) {
    Write-FocusLog -Event 'no-window' -Extra @{ process = $ProcessName; session = $SessionId }
    exit 0
}

$handle = $target.MainWindowHandle

try {
    if ([ZafWindow]::IsIconic($handle)) { [void][ZafWindow]::ShowWindow($handle, 9) }

    $raised = [ZafWindow]::SetForegroundWindow($handle)
    if (-not $raised) {
        # Foreground lock: borrow the current foreground thread's input queue
        # for the two calls that the shell otherwise ignores.
        $fg = [ZafWindow]::GetForegroundWindow()
        $fgPid = [uint32]0
        $fgThread = [ZafWindow]::GetWindowThreadProcessId($fg, [ref]$fgPid)
        $selfThread = [ZafWindow]::GetCurrentThreadId()
        if ($fgThread -ne 0 -and $fgThread -ne $selfThread) {
            [void][ZafWindow]::AttachThreadInput($fgThread, $selfThread, $true)
            try {
                [void][ZafWindow]::BringWindowToTop($handle)
                $raised = [ZafWindow]::SetForegroundWindow($handle)
            }
            finally {
                [void][ZafWindow]::AttachThreadInput($fgThread, $selfThread, $false)
            }
        }
    }

    Write-FocusLog -Event 'focused' -Extra @{
        process = $ProcessName
        pid     = $target.Id
        session = $SessionId
        ok      = [bool]$raised
    }
}
catch {
    Write-FocusLog -Event 'focus-error' -Extra @{ error = $_.Exception.Message; session = $SessionId }
}

exit 0
