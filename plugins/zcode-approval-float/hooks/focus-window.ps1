#requires -Version 5.1
<#
.SYNOPSIS
    Brings the ZCode window back to the front.

.DESCRIPTION
    A completion toast carries launch="zcode-approval-float://open?open=1&...",
    so clicking the notification body lands here. Two entry points can start it:
    the protocol handler (VBS, when no COM activator is registered) and the
    activator itself (when one is - the shell routes body clicks there too).

    ZCode exposes no documented deep link that selects a session, so this
    restores and raises the main window; the session id is only logged.

    Raising a window from a background process is the hard part: Windows
    refuses SetForegroundWindow when the caller does not own the foreground.
    Three escalating attempts are made, and each one is verified by reading
    GetForegroundWindow back:
      1. ShowWindow(SW_RESTORE) + SetForegroundWindow
      2. a synthetic ALT tap to release the foreground lock, then retry
      3. AttachThreadInput to the foreground thread, then retry
    SwitchToThisWindow stays as the last resort.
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
using System.Collections.Generic;
using System.Runtime.InteropServices;

public static class ZafWindow {
    public delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc callback, IntPtr lParam);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr after, int x, int y, int cx, int cy, uint flags);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool BringWindowToTop(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);
    [DllImport("user32.dll")] public static extern int GetWindowTextLength(IntPtr hWnd);
    [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint idAttach, uint idAttachTo, bool fAttach);
    [DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint flags, UIntPtr extra);
    [DllImport("user32.dll")] public static extern void SwitchToThisWindow(IntPtr hWnd, bool altTab);

    public static IntPtr[] WindowsOf(uint[] processIds) {
        var hits = new List<IntPtr>();
        EnumWindows(delegate(IntPtr hWnd, IntPtr lParam) {
            uint pid;
            GetWindowThreadProcessId(hWnd, out pid);
            if (Array.IndexOf(processIds, pid) >= 0) hits.Add(hWnd);
            return true;
        }, IntPtr.Zero);
        return hits.ToArray();
    }
}
'@
}

$processes = @(Get-Process -Name $ProcessName -ErrorAction SilentlyContinue)
if ($processes.Count -eq 0) {
    Write-FocusLog -Event 'no-process' -Extra @{ process = $ProcessName; session = $SessionId }
    exit 0
}

# MainWindowHandle is 0 for a window parked in the tray, so enumerate instead:
# prefer a visible window, then one with a title, then anything at all.
$pids = [uint32[]]@($processes | ForEach-Object { [uint32]$_.Id })
$windows = @([ZafWindow]::WindowsOf($pids))
if ($windows.Count -eq 0) {
    Write-FocusLog -Event 'no-window' -Extra @{ process = $ProcessName; session = $SessionId }
    exit 0
}

$candidates = @($windows | Where-Object { [ZafWindow]::IsWindowVisible($_) })
if ($candidates.Count -eq 0) { $candidates = $windows }
$titled = @($candidates | Where-Object { [ZafWindow]::GetWindowTextLength($_) -gt 0 })
if ($titled.Count -gt 0) { $candidates = $titled }
$handle = $candidates[0]

$raised = $false

function Wait-Foreground {
    param([IntPtr]$Handle, [int]$TimeoutMs = 500)
    $deadline = (Get-Date).AddMilliseconds($TimeoutMs)
    while ((Get-Date) -lt $deadline) {
        # Three conditions, all required. A minimized window still counts as
        # "visible" to IsWindowVisible and can still be reported as the
        # foreground window, so checking only those two reports success while
        # the user keeps looking at whatever was on screen.
        if ([ZafWindow]::IsWindowVisible($Handle) -and
            (-not [ZafWindow]::IsIconic($Handle)) -and
            ([ZafWindow]::GetForegroundWindow() -eq $Handle)) { return $true }
        Start-Sleep -Milliseconds 60
    }
    return ([ZafWindow]::IsWindowVisible($Handle) -and
        (-not [ZafWindow]::IsIconic($Handle)) -and
        ([ZafWindow]::GetForegroundWindow() -eq $Handle))
}

try {
    $visibleAtStart = [bool][ZafWindow]::IsWindowVisible($handle)
    $iconicAtStart = [bool][ZafWindow]::IsIconic($handle)

    # 1) Undo the minimized state first: IsWindowVisible stays true for a
    #    minimized window, so testing visibility alone skips the restore.
    if ($iconicAtStart) {
        [void][ZafWindow]::ShowWindow($handle, 9)   # SW_RESTORE
        Start-Sleep -Milliseconds 150
    }

    # 2) A window parked in the tray is neither iconic nor visible, and SW_SHOW
    #    does not always bring it back; fall back to SetWindowPos.
    if (-not [ZafWindow]::IsWindowVisible($handle)) {
        [void][ZafWindow]::ShowWindow($handle, 5)   # SW_SHOW
        Start-Sleep -Milliseconds 150
        if (-not [ZafWindow]::IsWindowVisible($handle)) {
            [void][ZafWindow]::SetWindowPos($handle, [IntPtr]::Zero, 0, 0, 0, 0, 0x0043)  # SHOWWINDOW|NOMOVE|NOSIZE
            Start-Sleep -Milliseconds 150
        }
    }

    # 3) Put it at the top of the non-topmost band. A fullscreen video window
    #    can otherwise stay painted above even after we take the foreground.
    [void][ZafWindow]::SetWindowPos($handle, [IntPtr]::Zero, 0, 0, 0, 0, 0x0003)  # HWND_TOP|NOMOVE|NOSIZE

    [void][ZafWindow]::SetForegroundWindow($handle)
    if (Wait-Foreground -Handle $handle) { $raised = $true }

    if (-not $raised) {
        # A synthetic ALT tap releases the foreground lock, so the next
        # SetForegroundWindow is allowed through.
        [ZafWindow]::keybd_event(0x12, 0, 0, [UIntPtr]::Zero)
        [ZafWindow]::keybd_event(0x12, 0, 2, [UIntPtr]::Zero)
        [void][ZafWindow]::SetForegroundWindow($handle)
        if (Wait-Foreground -Handle $handle) { $raised = $true }
    }

    if (-not $raised) {
        $fg = [ZafWindow]::GetForegroundWindow()
        $fgPid = [uint32]0
        $fgThread = [ZafWindow]::GetWindowThreadProcessId($fg, [ref]$fgPid)
        $selfThread = [ZafWindow]::GetCurrentThreadId()
        if ($fgThread -ne 0 -and $fgThread -ne $selfThread) {
            [void][ZafWindow]::AttachThreadInput($fgThread, $selfThread, $true)
            try {
                [void][ZafWindow]::BringWindowToTop($handle)
                [void][ZafWindow]::SetForegroundWindow($handle)
            }
            finally {
                [void][ZafWindow]::AttachThreadInput($fgThread, $selfThread, $false)
            }
            if (Wait-Foreground -Handle $handle) { $raised = $true }
        }
    }

    if (-not $raised) {
        [ZafWindow]::SwitchToThisWindow($handle, $true)
        if (Wait-Foreground -Handle $handle) { $raised = $true }
    }

    # The switch is animated and can land a moment after the call returns, so
    # give it one last window before reporting failure.
    if (-not $raised) { $raised = Wait-Foreground -Handle $handle -TimeoutMs 800 }

    Write-FocusLog -Event 'focused' -Extra @{
        process        = $ProcessName
        hwnd           = $handle.ToInt64()
        session        = $SessionId
        ok             = $raised
        visibleAtStart = $visibleAtStart
        iconicAtStart  = $iconicAtStart
        visible        = [bool][ZafWindow]::IsWindowVisible($handle)
        iconic         = [bool][ZafWindow]::IsIconic($handle)
    }
}
catch {
    Write-FocusLog -Event 'focus-error' -Extra @{ error = $_.Exception.Message; session = $SessionId }
}

exit 0
