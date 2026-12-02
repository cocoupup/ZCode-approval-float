#requires -Version 5.1
<#
.SYNOPSIS
    ZCode approval float - foreground and user-presence probe (P1 / M2).

.DESCRIPTION
    Answers one question for the permission hook: is ZCode's own approval UI
    actually in front of the user?

    The decision is "native" only when the foreground window belongs to ZCode,
    is visible, and is not minimized. Everything else returns "toast":
    another app in front, ZCode minimized, ZCode closed to the tray (window
    hidden), no foreground window at all (locked or switching desktops), or a
    failed query. In every one of those the native prompt would sit in a window
    the user cannot see.

    Idle time is measured and reported but deliberately does NOT decide: when
    ZCode is in front, the native card is already on screen, so posting a second
    prompt in the corner only makes the user answer the same question twice.
    (2026-12-01: the old rule treated "in front but idle > 60 s" as toast, which
    produced exactly that double prompt in real use.)

    QUNS (SHQueryUserNotificationState) is reported but deliberately does NOT
    change the native/toast decision either: an in-app prompt stays visible
    under Do Not Disturb. QUNS only picks the toast scenario - see
    Get-ZafScenario in toast-engine.ps1.

    This file is a library: no param block and no CLI, so dot-sourcing it can
    never rebind the caller's variables (a param block on a dot-sourced script
    silently overwrites same-named variables in the caller's scope). Command
    line use goes through tools\foreground-test.ps1.

.NOTES
    Dot-source, then call Get-ZafForegroundState:

        . "$PSScriptRoot\foreground.ps1"
        $state = Get-ZafForegroundState -ProcessName 'ZCode' -IdleThresholdMs 60000
        if ($state.decision -eq 'native') { ... }
#>

function Initialize-ZafNative {
    if ('ZafNative' -as [type]) { return }

    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;

public static class ZafNative {
    [StructLayout(LayoutKind.Sequential)]
    public struct LASTINPUTINFO {
        public uint cbSize;
        public uint dwTime;
    }

    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();

    [DllImport("user32.dll")]
    public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint processId);

    [DllImport("user32.dll")]
    public static extern bool IsIconic(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern int GetWindowTextW(IntPtr hWnd, StringBuilder text, int count);

    [DllImport("user32.dll")]
    public static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);

    [DllImport("kernel32.dll")]
    public static extern uint GetTickCount();

    [DllImport("shell32.dll")]
    public static extern int SHQueryUserNotificationState(out int state);
}
'@
}

function Get-ZafQunsState {
    <#
        Returns the numeric SHQueryUserNotificationState, or -1 when the query
        fails. Enum (Windows SDK):
          1 QUNS_NOT_PRESENT             5 QUNS_ACCEPTS_NOTIFICATIONS
          2 QUNS_BUSY                    6 QUNS_QUIET_TIME
          3 QUNS_RUNNING_D3D_FULL_SCREEN 7 QUNS_APP
          4 QUNS_PRESENTATION_MODE
        Several implementations mislabel these starting from 0. The ordinal is
        the truth: 5 accepts notifications, 1-4 and 6-7 are suppressed.
    #>
    Initialize-ZafNative

    $state = 0
    $hr = [ZafNative]::SHQueryUserNotificationState([ref]$state)
    if ($hr -ne 0) { return -1 }
    return [int]$state
}

function Get-ZafQunsName {
    param([int]$State)
    switch ($State) {
        -1 { return 'unknown' }
        1 { return 'not-present' }
        2 { return 'busy' }
        3 { return 'd3d-fullscreen' }
        4 { return 'presentation' }
        5 { return 'accepts-notifications' }
        6 { return 'quiet-time' }
        7 { return 'app-fullscreen' }
        default { return "state-$State" }
    }
}

function Get-ZafIdleMs {
    <#
        Milliseconds since the last keyboard or mouse input in this session.
        GetTickCount wraps after 49.7 days, hence the unsigned fix-up.
    #>
    Initialize-ZafNative

    $info = New-Object ZafNative+LASTINPUTINFO
    $info.cbSize = [uint32][System.Runtime.InteropServices.Marshal]::SizeOf($info)
    if (-not [ZafNative]::GetLastInputInfo([ref]$info)) { return -1 }

    $now = [uint64][ZafNative]::GetTickCount()
    $last = [uint64]$info.dwTime
    if ($now -ge $last) { return [int64]($now - $last) }
    return [int64](4294967296 - $last + $now)
}

function Get-ZafForegroundState {
    <#
        Returns one object; .decision is 'native' or 'toast'.
        Idle time is reported for diagnostics only - it never decides.
    #>
    param(
        [string]$ProcessName = 'ZCode'
    )

    Initialize-ZafNative

    $hwnd = [ZafNative]::GetForegroundWindow()
    $fgPid = 0
    if ($hwnd -ne [IntPtr]::Zero) {
        [void][ZafNative]::GetWindowThreadProcessId($hwnd, [ref]$fgPid)
    }

    $fgName = ''
    $fgTitle = ''
    if ($fgPid -gt 0) {
        $proc = Get-Process -Id $fgPid -ErrorAction SilentlyContinue
        if ($proc) { $fgName = $proc.ProcessName }
        if ($hwnd -ne [IntPtr]::Zero) {
            $buffer = New-Object System.Text.StringBuilder 512
            [void][ZafNative]::GetWindowTextW($hwnd, $buffer, $buffer.Capacity)
            $fgTitle = $buffer.ToString()
        }
    }

    $visible = ($hwnd -ne [IntPtr]::Zero) -and [ZafNative]::IsWindowVisible($hwnd)
    $minimized = ($hwnd -ne [IntPtr]::Zero) -and [ZafNative]::IsIconic($hwnd)
    $idleMs = Get-ZafIdleMs
    $quns = Get-ZafQunsState

    $isZCode = ($fgPid -gt 0) -and ($fgName -eq $ProcessName)

    if ($fgPid -eq 0) {
        $decision = 'toast'
        $reason = 'no-foreground-window'
    }
    elseif (-not $isZCode) {
        $decision = 'toast'
        $reason = "foreground-$fgName"
    }
    elseif (-not $visible) {
        # Closed to the tray: hidden window, nothing on screen to click.
        $decision = 'toast'
        $reason = 'zcode-hidden'
    }
    elseif ($minimized) {
        $decision = 'toast'
        $reason = 'zcode-minimized'
    }
    else {
        $decision = 'native'
        $reason = 'zcode-foreground'
    }

    [pscustomobject]@{
        decision       = $decision
        reason         = $reason
        isZCode        = [bool]$isZCode
        visible        = [bool]$visible
        minimized      = [bool]$minimized
        idleMs         = [int64]$idleMs
        foregroundPid  = [int]$fgPid
        foregroundName = $fgName
        foregroundHwnd = $hwnd.ToInt64()
        title          = $fgTitle
        quns           = [int]$quns
        qunsName       = (Get-ZafQunsName -State $quns)
        process        = $ProcessName
    }
}
