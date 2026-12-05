#requires -Version 5.1
<#
.SYNOPSIS
    ZCode approval float - Windows toast engine (P1 / M1).

.DESCRIPTION
    Posts and withdraws the approval toast, and registers the Windows app
    identity it needs.

    Why an AUMID of our own: borrowing another app's identity routes every
    button click to that app's activator, which silently drops it. So we
    register HKCU\Software\Classes\AppUserModelId\zcode-approval-float with a
    DisplayName plus a zcode-approval-float:// protocol handler that records the
    activation. An unpackaged PowerShell host cannot create a toast notifier
    without that registration (CreateToastNotifier fails with 0x80073D54).

    Toast shape follows the DSH approval toast: visual -> audio -> actions
    element order (audio placed after actions is ignored by Windows and can
    invalidate the content), and the scenario attribute picked from QUNS so the
    banner still breaks through focus assist / quiet hours / full-screen apps
    instead of being folded into Action Center. "urgent" exists on Windows 11
    22H2 (build 22621) and later; older builds only have "alarm".

    This file is a library: no param block, no CLI, so dot-sourcing it cannot
    rebind the caller's variables. Manual use goes through
    tools\toast-test.ps1.

.NOTES
    Provenance: structure, QUNS split and XML ordering derived from a DeepSeek
    Harness reference implementation (forked 2026-12-01 by project decision;
    this is an independent copy). Port fixes back by hand; the DSH side is not
    shared code.

    Dot-source, then:

        . "$PSScriptRoot\toast-engine.ps1"
        $result = Show-ZafToast -Title 'ZCode' -Body 'Bash: npm test' -AllowUrl $url
        if ($result.ok) { ... $result.tag ... }
        Remove-ZafToast -Tag $result.tag
#>

if (-not (Get-Command Get-ZafQunsState -ErrorAction SilentlyContinue)) {
    . (Join-Path $PSScriptRoot 'foreground.ps1')
}

$script:ZafToastAumid = 'zcode-approval-float'
$script:ZafToastGroup = 'zcode-approval-float'
$script:ZafToastProtocol = 'zcode-approval-float'
$script:ZafToastDisplayName = 'ZCode-Toast'
$script:ZafMaxTagLength = 16
$script:ZafWatchTaskName = 'ZCodeApprovalFloatWatch'
# Must match Activator in activator\ZafToastActivator.cs.
$script:ZafToastActivatorClsid = '{7C3E1B42-5A6D-4F0E-9B27-2E4D8A6C1F35}'

function Resolve-ZafDataDir {
    param([string]$Override)

    # Same resolution order as permission-probe.ps1, and for the same reason:
    # ZCODE_PLUGIN_DATA only exists inside the hook process, so a control
    # script run from a terminal would otherwise read a different directory.
    if ($Override) { return $Override }
    if ($env:ZCODE_APPROVAL_FLOAT_DATA) { return $env:ZCODE_APPROVAL_FLOAT_DATA }
    return (Join-Path $env:LOCALAPPDATA 'zcode-approval-float')
}

function Set-ZafDataDir {
    param([string]$Path)

    if (-not $Path) { $Path = Resolve-ZafDataDir }
    if (-not (Test-Path -LiteralPath $Path)) {
        New-Item -ItemType Directory -Path $Path -Force | Out-Null
    }
    $script:ZafDataDir = $Path
    return $Path
}

function Write-ZafLog {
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
        Add-Content -LiteralPath (Join-Path $script:ZafDataDir 'toast.log') -Value $line -Encoding UTF8
    }
    catch {
        # Logging must never break a toast.
    }
}

function Initialize-ZafWinRT {
    if ($script:ZafWinRTLoaded) { return }
    [Windows.UI.Notifications.ToastNotificationManager, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null
    [Windows.UI.Notifications.ToastNotification, Windows.UI.Notifications, ContentType = WindowsRuntime] | Out-Null
    [Windows.Data.Xml.Dom.XmlDocument, Windows.Data.Xml.Dom.XmlDocument, ContentType = WindowsRuntime] | Out-Null
    $script:ZafWinRTLoaded = $true
}

function Get-ZafWindowsBuild {
    try {
        $value = (Get-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion' -Name CurrentBuildNumber -ErrorAction Stop).CurrentBuildNumber
        return [int]$value
    }
    catch {
        return [int][Environment]::OSVersion.Version.Build
    }
}

function Get-ZafScenario {
    <#
        Picks the toast scenario for the current notification state.
        Suppressed states (1-4 locked/fullscreen/presentation, 6 quiet time,
        7 full-screen store app) get a channel that survives focus assist:
        urgent on build 22621+, alarm below that. Everything else, including a
        failed query (-1), uses reminder.
    #>
    param([int]$State = -2)

    if ($State -eq -2) { $State = Get-ZafQunsState }

    $suppressed = $State -in @(1, 2, 3, 4, 6, 7)
    if (-not $suppressed) { return 'reminder' }
    if ((Get-ZafWindowsBuild) -ge 22621) { return 'urgent' }
    return 'alarm'
}

function New-ZafTag {
    <#
        Unique per approval and short enough for the 16-character toast tag
        limit: 'z' + pid in hex + 6 random hex characters.
    #>
    $pidPart = $PID.ToString('x')
    $rand = -join ((1..6) | ForEach-Object { '0123456789abcdef'[(Get-Random -Maximum 16)] })
    $tag = 'z' + $pidPart + $rand
    if ($tag.Length -gt $script:ZafMaxTagLength) {
        $tag = $tag.Substring(0, $script:ZafMaxTagLength)
    }
    return $tag
}

function Test-ZafToastRegistered {
    # The DisplayName must match, not just exist: renaming the app identity has
    # to rewrite the key, otherwise Windows keeps showing the old name.
    $key = "HKCU:\Software\Classes\AppUserModelId\$($script:ZafToastAumid)"
    if (-not (Test-Path -LiteralPath $key)) { return $false }
    try {
        $name = (Get-ItemProperty -Path $key -Name DisplayName -ErrorAction Stop).DisplayName
        if ($name -ne $script:ZafToastDisplayName) { return $false }

        # IconUri is optional (older installs, or a build where the asset was
        # not copied), but when the asset is present the registration must
        # point at the copy in the data directory - otherwise a reinstalled
        # plugin keeps showing the previous identity's icon.
        if (Test-Path -LiteralPath (Get-ZafIconSource)) {
            $actual = $null
            try { $actual = (Get-ItemProperty -Path $key -Name IconUri -ErrorAction Stop).IconUri } catch { }
            if ($actual -ne (Get-ZafIconTarget)) { return $false }
        }

        # Same idea for the activator: once the exe exists the AUMID must point
        # at our CLSID, otherwise inline toast input silently stops working.
        if (Test-Path -LiteralPath (Get-ZafActivatorExe)) {
            $activator = $null
            try { $activator = (Get-ItemProperty -Path $key -Name CustomActivator -ErrorAction Stop).CustomActivator } catch { }
            if ([string]$activator -ne $script:ZafToastActivatorClsid) { return $false }
        }
        return $true
    }
    catch { return $false }
}

function Get-ZafHandlerPath {
    return (Join-Path $script:ZafDataDir 'approval-handler.vbs')
}

function Get-ZafIconSource {
    # Shipped with the plugin; ZCode's own Z mark, regenerated by
    # tools\make-icon.ps1.
    return (Join-Path (Join-Path $PSScriptRoot '..') 'assets\zcode-toast.ico')
}

function Get-ZafIconTarget {
    # IconUri has to point at a stable file: the plugin cache path changes when
    # the plugin is reinstalled, so the icon is copied next to the data files.
    return (Join-Path $script:ZafDataDir 'zcode-toast.ico')
}

function Get-ZafActivatorSource {
    # Shipped as C++; compiled at registration. Managed C# was tried first and
    # does not work: a CLR class object registers with CoRegisterClassObject
    # but the shell's activation call never arrives (verified 2026-12-02 with a
    # minimal repro). Native is the only shape that works here.
    return (Join-Path (Join-Path $PSScriptRoot '..') 'activator\ZafToastActivator.cpp')
}

function Get-ZafActivatorExe {
    return (Join-Path $script:ZafDataDir 'ZafToastActivator.exe')
}

function Get-ZafVcvarsPath {
    # vswhere ships with every Visual Studio 2017+ installer, including Build
    # Tools. No VS => no inline input; the caller falls back to the dialog.
    $vswhere = Join-Path ${env:ProgramFiles(x86)} 'Microsoft Visual Studio\Installer\vswhere.exe'
    if (-not (Test-Path -LiteralPath $vswhere)) { return $null }
    $install = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath 2>$null
    if (-not $install) { return $null }
    $vcvars = Join-Path ([string]$install).Trim() 'VC\Auxiliary\Build\vcvars64.bat'
    if (Test-Path -LiteralPath $vcvars) { return $vcvars }
    return $null
}

function Test-ZafActivatorReady {
    <#
        True when the compiled activator is on disk and the AUMID points at it.
        Callers use this to decide between inline toast input and the reply
        dialog.
    #>
    if (-not (Test-Path -LiteralPath (Get-ZafActivatorExe))) { return $false }
    $appKey = "HKCU:\Software\Classes\AppUserModelId\$($script:ZafToastAumid)"
    try {
        $value = (Get-ItemProperty -Path $appKey -Name CustomActivator -ErrorAction Stop).CustomActivator
        return ([string]$value -eq $script:ZafToastActivatorClsid)
    }
    catch { return $false }
}

function Register-ZafToastActivator {
    <#
        Compiles activator\ZafToastActivator.cs into the data directory, then
        registers the CLSID (LocalServer32) and the AUMID's CustomActivator.

        Background activation is the only path that delivers the text typed into
        a toast input: protocol activation carries the URL alone, and an action
        without hint-inputId arrives with the input id but no value.
    #>
    param([string]$AppKey)

    try {
        $source = Get-ZafActivatorSource
        if (-not (Test-Path -LiteralPath $source)) {
            Write-ZafLog -Event 'activator-skip' -Extra @{ reason = 'source-missing'; path = $source }
            return $false
        }

        $exe = Get-ZafActivatorExe
        $needsBuild = $true
        if (Test-Path -LiteralPath $exe) {
            $needsBuild = ((Get-Item -LiteralPath $exe).LastWriteTimeUtc -lt (Get-Item -LiteralPath $source).LastWriteTimeUtc)
        }

        if ($needsBuild) {
            $vcvars = Get-ZafVcvarsPath
            if (-not $vcvars) {
                Write-ZafLog -Event 'activator-error' -Extra @{ stage = 'msvc-missing' }
                return $false
            }
            # A previous server may still have the old exe loaded.
            Get-Process -Name ([IO.Path]::GetFileNameWithoutExtension($exe)) -ErrorAction SilentlyContinue |
                Stop-Process -Force -ErrorAction SilentlyContinue

            # cl.exe needs the vcvars environment, so it runs from a throwaway
            # .cmd. Strings are composed before the array literal: inside @(),
            # the comma binds tighter than +, so an inline
            # @('a', 'b' + $x + 'c') becomes four elements (a, b, x, c).
            $objectFile = Join-Path $script:ZafDataDir 'ZafToastActivator.obj'
            $buildScript = Join-Path $script:ZafDataDir 'build-activator.cmd'
            $callVcvars = 'call "' + $vcvars + '" >nul'
            $clCommand = 'cl /nologo /EHsc /O2 /W3 /Fe:"' + $exe + '" /Fo:"' + $objectFile + '" "' + $source + '" ole32.lib oleaut32.lib user32.lib shell32.lib /link /SUBSYSTEM:WINDOWS'
            $lines = @(
                '@echo off',
                $callVcvars,
                'if errorlevel 1 exit /b 1',
                $clCommand,
                'exit /b %errorlevel%'
            )
            [IO.File]::WriteAllText($buildScript, (($lines -join "`r`n") + "`r`n"), [Text.Encoding]::ASCII)
            $output = & cmd.exe /c $buildScript 2>&1
            $exitCode = $LASTEXITCODE
            Remove-Item -LiteralPath $buildScript -Force -ErrorAction SilentlyContinue
            Remove-Item -LiteralPath $objectFile -Force -ErrorAction SilentlyContinue

            if ($exitCode -ne 0 -or -not (Test-Path -LiteralPath $exe)) {
                Write-ZafLog -Event 'activator-error' -Extra @{ stage = 'compile'; output = [string]$output }
                return $false
            }
            Write-ZafLog -Event 'activator-built' -Extra @{ exe = $exe }
        }

        if (-not $AppKey) { $AppKey = "HKCU:\Software\Classes\AppUserModelId\$($script:ZafToastAumid)" }
        $clsidKey = "HKCU:\Software\Classes\CLSID\$($script:ZafToastActivatorClsid)"
        New-Item -Path $clsidKey -Force | Out-Null
        $localServerKey = Join-Path $clsidKey 'LocalServer32'
        New-Item -Path $localServerKey -Force | Out-Null
        $server = '"' + $exe + '" -DataDir "' + $script:ZafDataDir + '"'
        Set-ItemProperty -Path $localServerKey -Name '(default)' -Value $server -Force
        New-ItemProperty -Path $AppKey -Name CustomActivator -Value $script:ZafToastActivatorClsid -PropertyType String -Force | Out-Null
        return $true
    }
    catch {
        Write-ZafLog -Event 'activator-error' -Extra @{ stage = 'register'; error = $_.Exception.Message }
        return $false
    }
}

function Register-ZafToastApp {
    <#
        Idempotent. Registers the AUMID and the protocol handler in HKCU only:
        no machine-wide changes, no admin rights.
    #>
    try {
        [void](Set-ZafDataDir -Path $script:ZafDataDir)

        # One file per activation, named so concurrent clicks never collide.
        # The hook reads and deletes only the files whose token matches its own
        # approval; everything else is left for the owning hook or the sweeper.
        $handlerPath = Get-ZafHandlerPath
        $actionsDir = Get-ZafActionsDir
        $logPath = Join-Path $script:ZafDataDir 'actions.log'
        $inputSource = Join-Path $PSScriptRoot 'reply-input.ps1'
        $inputScript = Join-Path $script:ZafDataDir 'reply-input.ps1'
        if (Test-Path -LiteralPath $inputSource) {
            # Copied next to the handler so the VBS never embeds a cache path
            # that changes when the plugin is reinstalled.
            Copy-Item -LiteralPath $inputSource -Destination $inputScript -Force
        }
        $focusSource = Join-Path $PSScriptRoot 'focus-window.ps1'
        $focusScript = Join-Path $script:ZafDataDir 'focus-window.ps1'
        if (Test-Path -LiteralPath $focusSource) {
            Copy-Item -LiteralPath $focusSource -Destination $focusScript -Force
        }
        $vbs = @"
Option Explicit
Dim fso, sh, url, dir, name, f, logFile, token, k, amp, focusScript
If WScript.Arguments.Count = 0 Then WScript.Quit 0
url = WScript.Arguments(0)
Set fso = CreateObject("Scripting.FileSystemObject")
Set sh = CreateObject("WScript.Shell")
dir = "$actionsDir"
focusScript = "$focusScript"
If Not fso.FolderExists(dir) Then fso.CreateFolder dir
Set logFile = fso.OpenTextFile("$logPath", 8, True, 0)
logFile.WriteLine Now & " " & url
logFile.Close
k = InStr(url, "token=")
If k > 0 Then
  token = Mid(url, k + 6)
  amp = InStr(token, "&")
  If amp > 0 Then token = Left(token, amp - 1)
End If
' "回复…" click: open the input dialog instead of answering. The dialog writes
' the real answer file itself, so nothing is recorded here.
If InStr(url, "input=1") > 0 Then
  If Len(token) > 0 Then
    sh.Run """powershell.exe"" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File ""$inputScript"" -Token """ & token & """", 0, False
  End If
  WScript.Quit 0
End If
' Body click: raise the ZCode window. When the URL carries a token a hook is
' waiting, and that hook also needs the action file to stop waiting and take
' the toast down - so only the token-less case quits here.
If InStr(url, "open=1") > 0 Then
  sh.Run """powershell.exe"" -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File """ & focusScript & """", 0, False
  If Len(token) = 0 Then WScript.Quit 0
End If
Randomize
name = dir & "\" & CStr(Int(Timer() * 1000)) & "-" & CStr(Int(Rnd() * 100000)) & ".url"
Set f = fso.CreateTextFile(name, True)
f.Write url
f.Close
"@
        [IO.File]::WriteAllText($handlerPath, $vbs, [Text.Encoding]::ASCII)

        $appKey = "HKCU:\Software\Classes\AppUserModelId\$($script:ZafToastAumid)"

        # The notification platform caches an app identity's icon the first
        # time the AUMID is used: setting IconUri on an existing key is not
        # enough, the banner keeps the placeholder until the key is recreated
        # (verified 2026-12-02 by screenshotting the header). So when an install
        # predates the icon, rebuild the key once.
        $iconSource = Get-ZafIconSource
        $iconTarget = Get-ZafIconTarget
        if (Test-Path -LiteralPath $appKey) {
            $currentIcon = $null
            try { $currentIcon = (Get-ItemProperty -Path $appKey -Name IconUri -ErrorAction Stop).IconUri } catch { }
            if ((Test-Path -LiteralPath $iconSource) -and ($currentIcon -ne $iconTarget)) {
                Remove-Item -LiteralPath $appKey -Recurse -Force -ErrorAction SilentlyContinue
                Write-ZafLog -Event 'identity-rebuilt' -Extra @{ reason = 'icon-changed'; previousIcon = $currentIcon }
            }
        }

        New-Item -Path $appKey -Force | Out-Null
        New-ItemProperty -Path $appKey -Name DisplayName -Value $script:ZafToastDisplayName -PropertyType String -Force | Out-Null

        # Unpackaged apps have no package manifest, so the toast's app logo can
        # only come from IconUri. The file must live outside the plugin cache
        # (that path changes on reinstall) and the value must be a full path.
        if (Test-Path -LiteralPath $iconSource) {
            Copy-Item -LiteralPath $iconSource -Destination $iconTarget -Force
            New-ItemProperty -Path $appKey -Name IconUri -Value $iconTarget -PropertyType String -Force | Out-Null
        }

        # Optional: toast input. A compile failure only costs the inline reply,
        # the hook falls back to the reply dialog.
        [void](Register-ZafToastActivator -AppKey $appKey)

        $wscript = Join-Path $env:SystemRoot 'System32\wscript.exe'
        $command = '"' + $wscript + '" "' + $handlerPath + '" "%1"'

        $protoKey = "HKCU:\Software\Classes\$($script:ZafToastProtocol)"
        New-Item -Path $protoKey -Force | Out-Null
        Set-ItemProperty -Path $protoKey -Name '(default)' -Value 'URL:ZCode Approval' -Force
        New-ItemProperty -Path $protoKey -Name 'URL Protocol' -Value '' -PropertyType String -Force | Out-Null

        $commandKey = Join-Path $protoKey 'shell\open\command'
        New-Item -Path $commandKey -Force | Out-Null
        Set-ItemProperty -Path $commandKey -Name '(default)' -Value $command -Force

        Write-ZafLog -Event 'register-ok' -Extra @{ aumid = $script:ZafToastAumid; handler = $handlerPath }
        return $true
    }
    catch {
        Write-ZafLog -Event 'register-error' -Extra @{ error = $_.Exception.Message }
        return $false
    }
}

# ---------------------------------------------------------------------------
# Uninstall (P3)
#
# Everything below exists because ZCode has no uninstall hook: removing the
# plugin from the marketplace stops calling our hooks but leaves the Windows
# side behind - the AUMID, the protocol handler, the sweeper task and the
# generated files in the data directory. Registration is split between HKCU,
# Task Scheduler and the data directory, so a complete uninstall has to walk
# all three. Get-ZafRuntimeArtifacts is the single list of what we generate;
# uninstall, audit and the docs all read it, so a new artifact cannot be
# forgotten in one place only.
# ---------------------------------------------------------------------------

function Get-ZafRuntimeArtifacts {
    <#
        Files and directories this plugin creates under the data directory.
        Logs are deliberately not in this list: -KeepLogs relies on them
        surviving the rest of the cleanup.
    #>
    $dir = $script:ZafDataDir
    $items = @(
        @{ Name = 'approval-handler.vbs'; Kind = 'file'; Why = 'protocol handler' },
        @{ Name = 'reply-input.ps1';      Kind = 'file'; Why = 'reply dialog copy' },
        @{ Name = 'focus-window.ps1';     Kind = 'file'; Why = 'body-click focus helper copy' },
        @{ Name = 'watch.vbs';            Kind = 'file'; Why = 'sweeper launcher' },
        @{ Name = 'zcode-toast.ico';      Kind = 'file'; Why = 'toast app icon' },
        @{ Name = 'ZafToastActivator.exe'; Kind = 'file'; Why = 'toast input activator' },
        @{ Name = 'last-tag.txt';         Kind = 'file'; Why = 'toast-test helper' },
        @{ Name = 'mode.json';            Kind = 'file'; Why = 'probe mode' },
        @{ Name = 'notify.json';          Kind = 'file'; Why = 'notify settings' },
        @{ Name = 'decision.json';        Kind = 'file'; Why = 'control-mode decision' },
        @{ Name = 'pending';              Kind = 'dir';  Why = 'pending approvals' },
        @{ Name = 'actions';              Kind = 'dir';  Why = 'click rendezvous' }
    )
    foreach ($item in $items) {
        [pscustomobject]@{
            Name = $item.Name
            Path = (Join-Path $dir $item.Name)
            Kind = $item.Kind
            Why  = $item.Why
        }
    }
}

function Get-ZafRuntimeLogs {
    $dir = $script:ZafDataDir
    foreach ($name in @('probe.log', 'notify.log', 'toast.log', 'actions.log', 'activator.log', 'focus.log')) {
        [pscustomobject]@{ Name = $name; Path = (Join-Path $dir $name); Kind = 'log'; Why = 'log' }
    }
}

function Test-ZafWatchTask {
    try {
        & schtasks.exe /query /tn $script:ZafWatchTaskName 2>&1 | Out-Null
        return ($LASTEXITCODE -eq 0)
    }
    catch { return $false }
}

function Stop-ZafPendingToasts {
    <#
        Withdraws toasts that still have a pending record, so an uninstall does
        not leave a clickable banner whose handler is about to be deleted.
        Best effort: a toast that is already gone is not an error.
    #>
    $dir = Join-Path $script:ZafDataDir 'pending'
    $count = 0
    if (-not (Test-Path -LiteralPath $dir)) { return 0 }
    foreach ($file in (Get-ChildItem -LiteralPath $dir -Filter '*.json' -File -ErrorAction SilentlyContinue)) {
        try {
            $record = Get-Content -LiteralPath $file.FullName -Raw -Encoding UTF8 | ConvertFrom-Json
            if ($record.tag) {
                [void](Remove-ZafToast -Tag $record.tag)
                $count++
            }
        }
        catch { }
    }
    return $count
}

function Unregister-ZafToastApp {
    <#
        Removes the Windows-side registration: toasts still on screen, the
        AUMID key, the protocol handler key, the files the handler needs and
        the sweeper task. Idempotent; running it twice is not an error.

        The data directory itself is left alone here - Remove-ZafRuntimeData
        handles that, so a reinstall can keep its settings and logs.
    #>
    $withdrawn = Stop-ZafPendingToasts

    $appKey = "HKCU:\Software\Classes\AppUserModelId\$($script:ZafToastAumid)"
    $protoKey = "HKCU:\Software\Classes\$($script:ZafToastProtocol)"
    $clsidKey = "HKCU:\Software\Classes\CLSID\$($script:ZafToastActivatorClsid)"
    foreach ($key in @($appKey, $protoKey, $clsidKey)) {
        try {
            if (Test-Path -LiteralPath $key) {
                Remove-Item -LiteralPath $key -Recurse -Force -ErrorAction Stop
            }
        }
        catch {
            Write-ZafLog -Event 'unregister-error' -Extra @{ stage = 'registry'; key = $key; error = $_.Exception.Message }
        }
    }

    # The activator may be running from the previous notification; Windows
    # cannot delete a loaded exe.
    Get-Process -Name 'ZafToastActivator' -ErrorAction SilentlyContinue | Stop-Process -Force -ErrorAction SilentlyContinue

    foreach ($artifact in @(Get-ZafRuntimeArtifacts)) {
        if ($artifact.Name -in @('approval-handler.vbs', 'reply-input.ps1', 'watch.vbs', 'zcode-toast.ico', 'ZafToastActivator.exe')) {
            try {
                if (Test-Path -LiteralPath $artifact.Path) {
                    Remove-Item -LiteralPath $artifact.Path -Force -ErrorAction Stop
                }
            }
            catch {
                Write-ZafLog -Event 'unregister-error' -Extra @{ stage = 'file'; path = $artifact.Path; error = $_.Exception.Message }
            }
        }
    }

    try { & schtasks.exe /delete /tn $script:ZafWatchTaskName /f 2>&1 | Out-Null } catch { }

    Write-ZafLog -Event 'unregister' -Extra @{ withdrawn = $withdrawn }
    return $true
}

function Get-ZafUninstallAudit {
    <#
        Reports what an uninstall would still have to remove. Used by
        tools\toast-test.ps1 -Action audit and as the acceptance check after a
        real uninstall: every row must come back Present=False.
    #>
    $rows = @()

    $appKey = "HKCU:\Software\Classes\AppUserModelId\$($script:ZafToastAumid)"
    $protoKey = "HKCU:\Software\Classes\$($script:ZafToastProtocol)"
    $rows += [pscustomobject]@{ Item = "registry:$appKey";   Kind = 'registry'; Present = (Test-Path -LiteralPath $appKey) }
    $rows += [pscustomobject]@{ Item = "registry:$protoKey"; Kind = 'registry'; Present = (Test-Path -LiteralPath $protoKey) }
    $clsidKey = "HKCU:\Software\Classes\CLSID\$($script:ZafToastActivatorClsid)"
    $rows += [pscustomobject]@{ Item = "registry:$clsidKey"; Kind = 'registry'; Present = (Test-Path -LiteralPath $clsidKey) }

    # The 2026-12-02 COM activator spike registered a CLSID via a
    # CustomActivator value on the AUMID key. Deleting the key takes it with
    # it, but audit still looks, so a future spike cannot hide there.
    $activator = $null
    if (Test-Path -LiteralPath $appKey) {
        try { $activator = (Get-ItemProperty -Path $appKey -Name CustomActivator -ErrorAction Stop).CustomActivator } catch { }
    }
    $rows += [pscustomobject]@{ Item = 'registry:CustomActivator'; Kind = 'registry'; Present = [bool]$activator; Detail = $activator }

    foreach ($artifact in @(Get-ZafRuntimeArtifacts) + @(Get-ZafRuntimeLogs)) {
        $rows += [pscustomobject]@{ Item = $artifact.Path; Kind = $artifact.Kind; Present = (Test-Path -LiteralPath $artifact.Path) }
    }

    $rows += [pscustomobject]@{ Item = "task:$($script:ZafWatchTaskName)"; Kind = 'task'; Present = (Test-ZafWatchTask) }

    # A pending record with no owner is the sweeper's job, but an uninstall
    # must not leave the directory behind either.
    $pendingDir = Join-Path $script:ZafDataDir 'pending'
    $pendingCount = 0
    if (Test-Path -LiteralPath $pendingDir) {
        $pendingCount = @(Get-ChildItem -LiteralPath $pendingDir -Filter '*.json' -File -ErrorAction SilentlyContinue).Count
    }
    $rows += [pscustomobject]@{ Item = 'pending-records'; Kind = 'count'; Present = ($pendingCount -gt 0); Detail = $pendingCount }

    $rows += [pscustomobject]@{ Item = "dataDir:$($script:ZafDataDir)"; Kind = 'dir'; Present = (Test-Path -LiteralPath $script:ZafDataDir) }
    return $rows
}

function Remove-ZafRuntimeData {
    <#
        Deletes the queues, generated files, settings and (unless -KeepLogs)
        the logs, then the data directory if it ends up empty.

        -DryRun only reports; it is what an uninstall test asserts against
        before touching a machine that is in use.
    #>
    param(
        [switch]$KeepLogs,
        [switch]$DryRun
    )

    $removed = @()
    $kept = @()

    $targets = @(Get-ZafRuntimeArtifacts)
    if (-not $KeepLogs) { $targets += @(Get-ZafRuntimeLogs) }

    foreach ($target in $targets) {
        if (-not (Test-Path -LiteralPath $target.Path)) { continue }
        if ($DryRun) {
            $removed += $target.Path
            continue
        }
        try {
            Remove-Item -LiteralPath $target.Path -Recurse -Force -ErrorAction Stop
            $removed += $target.Path
        }
        catch {
            Write-ZafLog -Event 'purge-error' -Extra @{ path = $target.Path; error = $_.Exception.Message }
        }
    }

    if (Test-Path -LiteralPath $script:ZafDataDir) {
        $left = @(Get-ChildItem -LiteralPath $script:ZafDataDir -Force -ErrorAction SilentlyContinue)
        if ($left.Count -eq 0) {
            if (-not $DryRun) {
                try { Remove-Item -LiteralPath $script:ZafDataDir -Force -ErrorAction Stop } catch { }
            }
            $removed += $script:ZafDataDir
        }
        else {
            foreach ($item in $left) { $kept += $item.FullName }
        }
    }

    if (-not $DryRun) {
        # Logging into a directory that may have just been deleted would
        # recreate it; recreate first when logs were kept.
        if ($KeepLogs) {
            try {
                if (-not (Test-Path -LiteralPath $script:ZafDataDir)) { New-Item -ItemType Directory -Path $script:ZafDataDir -Force | Out-Null }
                Write-ZafLog -Event 'purge' -Extra @{ removed = $removed.Count; keptLogs = $true }
            }
            catch { }
        }
    }

    return [pscustomobject]@{ Removed = $removed; Kept = $kept }
}

function XmlEscape {
    param([string]$Value)
    if ($null -eq $Value) { return '' }
    return $Value.Replace('&', '&amp;').Replace('<', '&lt;').Replace('>', '&gt;').Replace('"', '&quot;').Replace("'", '&apos;')
}

function Show-ZafToast {
    <#
        Posts one approval toast and returns { ok, tag, scenario, error }.
        Never throws: the caller decides what to do when the toast is missing.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Title,
        [string]$Body = '',
        [string]$Tag,
        [ValidateSet('auto', 'reminder', 'urgent', 'alarm')][string]$Scenario = 'auto',
        [switch]$Sound,
        [string]$OpenUrl,
        [string]$Token,
        [string]$AllowUrl,
        [string]$AllowText = '允许一次',
        [string]$SessionUrl,
        [string]$SessionText = '本会话允许',
        [string]$RejectUrl,
        [string]$RejectText = '拒绝',
        # Reply choices: array of @{ label = '继续'; url = '...' }. Protocol
        # activation delivers only the URL, so an answer travels as "which
        # button" or as a URL written by the reply dialog - never as text typed
        # into the toast itself (verified 2026-12-02).
        [object[]]$Choices,
        # Clicking the body opens -OpenUrl (protocol activation). Pass
        # "...://open?open=1" and the handler raises the ZCode window; add a
        # token when a hook is waiting, so that click also releases the hook.
        [switch]$NoLaunch,

        # Inline input (P3b). Windows delivers the typed text only to a button
        # that uses hint-inputId + background activation, i.e. to the COM
        # activator; protocol activation carries the URL alone. Register the
        # activator first and check Test-ZafActivatorReady in the caller.
        [string]$InputId,
        [string]$InputPlaceholder = '输入回复…',
        [string]$InputText = '发送',
        [string]$InputUrl
    )

    if (-not $Tag) { $Tag = New-ZafTag }
    if ($Tag.Length -gt $script:ZafMaxTagLength) {
        $Tag = $Tag.Substring(0, $script:ZafMaxTagLength)
    }

    if ($Scenario -eq 'auto') { $Scenario = Get-ZafScenario }

    # A token alone is enough: all three buttons can be wired without the caller
    # spelling out URLs.
    if ($Token) {
        if (-not $AllowUrl) { $AllowUrl = Get-ZafActionUrl -Action 'allow' -Token $Token }
        if (-not $SessionUrl) { $SessionUrl = Get-ZafActionUrl -Action 'allow-session' -Token $Token }
        if (-not $RejectUrl) { $RejectUrl = Get-ZafActionUrl -Action 'reject' -Token $Token }
    }

    try {
        Initialize-ZafWinRT
        if (-not (Test-ZafToastRegistered)) {
            if (-not (Register-ZafToastApp)) {
                return [pscustomobject]@{ ok = $false; tag = $Tag; scenario = $Scenario; error = 'AUMID registration failed' }
            }
        }

        $visual = '<visual><binding template="ToastGeneric"><text>' + (XmlEscape $Title) + '</text><text>' + (XmlEscape $Body) + '</text></binding></visual>'

        $buttons = ''
        if ($AllowUrl) { $buttons += '<action content="' + (XmlEscape $AllowText) + '" activationType="protocol" arguments="' + (XmlEscape $AllowUrl) + '"/>' }
        if ($SessionUrl) { $buttons += '<action content="' + (XmlEscape $SessionText) + '" activationType="protocol" arguments="' + (XmlEscape $SessionUrl) + '"/>' }
        if ($RejectUrl) { $buttons += '<action content="' + (XmlEscape $RejectText) + '" activationType="protocol" arguments="' + (XmlEscape $RejectUrl) + '"/>' }
        foreach ($choice in @($Choices)) {
            if (-not $choice -or -not $choice.url) { continue }
            $label = if ($choice.label) { [string]$choice.label } else { '继续' }
            $buttons += '<action content="' + (XmlEscape $label) + '" activationType="protocol" arguments="' + (XmlEscape ([string]$choice.url)) + '"/>'
        }

        # Inputs must sit inside <actions> and before the buttons that use them.
        $inputs = ''
        if ($InputId -and $InputUrl) {
            $inputs = '<input id="' + (XmlEscape $InputId) + '" type="text" placeHolderContent="' + (XmlEscape $InputPlaceholder) + '" hintMaxLength="4000"/>'
            $buttons += '<action content="' + (XmlEscape $InputText) + '" activationType="background" hint-inputId="' + (XmlEscape $InputId) + '" arguments="' + (XmlEscape $InputUrl) + '"/>'
        }

        $actions = ''
        if ($inputs -or $buttons) { $actions = '<actions>' + $inputs + $buttons + '</actions>' }

        # Element order matters: visual -> audio -> actions.
        $audio = if ($Sound) { '<audio loop="false"/>' } else { '<audio silent="true"/>' }

        $launchAttr = ''
        if (-not $NoLaunch) {
            # open=1 routes the click to focus-window.ps1; without it the
            # handler would write an action file nobody consumes.
            $launchUrl = if ($OpenUrl) { $OpenUrl } else { "$($script:ZafToastProtocol)://open?open=1" }
            $launchAttr = ' launch="' + (XmlEscape $launchUrl) + '"'
        }
        $xml = '<toast scenario="' + $Scenario + '"' + $launchAttr + '>' + $visual + $audio + $actions + '</toast>'

        $doc = New-Object Windows.Data.Xml.Dom.XmlDocument
        $doc.LoadXml($xml)

        $toast = [Windows.UI.Notifications.ToastNotification]::new($doc)
        $toast.Tag = $Tag
        $toast.Group = $script:ZafToastGroup

        $notifier = [Windows.UI.Notifications.ToastNotificationManager]::CreateToastNotifier($script:ZafToastAumid)
        $notifier.Show($toast)

        Write-ZafLog -Event 'show-ok' -Extra @{ tag = $Tag; scenario = $Scenario; title = $Title; body = $Body; token = $Token }
        return [pscustomobject]@{ ok = $true; tag = $Tag; scenario = $Scenario; error = $null }
    }
    catch {
        Write-ZafLog -Event 'show-error' -Extra @{ tag = $Tag; scenario = $Scenario; error = $_.Exception.Message }
        return [pscustomobject]@{ ok = $false; tag = $Tag; scenario = $Scenario; error = $_.Exception.Message }
    }
}

function Remove-ZafToast {
    <#
        Withdraws one toast by tag. Safe to call for a tag that is already gone.
    #>
    param([Parameter(Mandatory = $true)][string]$Tag)

    try {
        Initialize-ZafWinRT
        [Windows.UI.Notifications.ToastNotificationManager]::History.Remove($Tag, $script:ZafToastGroup, $script:ZafToastAumid)
        Write-ZafLog -Event 'remove-ok' -Extra @{ tag = $Tag }
        return $true
    }
    catch {
        Write-ZafLog -Event 'remove-error' -Extra @{ tag = $Tag; error = $_.Exception.Message }
        return $false
    }
}

# ---------------------------------------------------------------------------
# Pending registry (M4)
#
# ZCode settles a permission with Promise.race([hooks, client decision]). When
# the client wins, the hook process is aborted and never runs its cleanup, so
# the toast it posted would sit in Action Center forever.
#
# The fix cannot live in the hook's own finally block (verified: it never runs).
# Instead each approval leaves one pending record; the Task Scheduler watchdog
# (toast-sweeper.ps1) polls those records, withdraws the toast once the hook
# process is gone, and exits. The pending file also tells the sweeper when to
# stop if pids are reused or the machine sleeps through the deadline.
# ---------------------------------------------------------------------------

function Get-ZafPendingDir {
    $dir = Join-Path $script:ZafDataDir 'pending'
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    return $dir
}

function Get-ZafPendingPath {
    param([Parameter(Mandatory = $true)][string]$Tag)
    return (Join-Path (Join-Path $script:ZafDataDir 'pending') "$Tag.json")
}

function New-ZafPending {
    <#
        Records what the sweeper needs to judge liveness. hookStart guards
        against pid reuse: a recycled pid with a different start time is not
        the hook that posted this toast.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Tag,
        [string]$Token,
        [string]$Tool,
        [int]$TimeoutMs = 1800000
    )

    [void](Get-ZafPendingDir)

    $startTime = $null
    try { $startTime = (Get-Process -Id $PID).StartTime.ToUniversalTime().ToString('o') } catch { }

    $now = [DateTime]::UtcNow
    $record = [ordered]@{
        tag        = $Tag
        token      = $Token
        tool       = $Tool
        hookPid    = $PID
        hookStart  = $startTime
        createdAt  = $now.ToString('o')
        expiresAt  = $now.AddMilliseconds($TimeoutMs + 60000).ToString('o')
    }

    $path = Get-ZafPendingPath -Tag $Tag
    $record | ConvertTo-Json -Compress -Depth 5 | Set-Content -LiteralPath $path -Encoding UTF8
    Write-ZafLog -Event 'pending-created' -Extra @{ tag = $Tag; hookPid = $PID }
    return $path
}

function Remove-ZafPending {
    param([Parameter(Mandatory = $true)][string]$Tag)
    try { Remove-Item -LiteralPath (Get-ZafPendingPath -Tag $Tag) -Force -ErrorAction Stop } catch { }
}

function Start-ZafToastWatcher {
    <#
        Primary watchdog, hosted by Task Scheduler so it is outside the process
        tree ZCode kills. The task is (re)created on every approval with the
        current script and data directory, then run immediately; the sweeper
        polls every 1.5s while any pending record exists and exits when none is
        left. A per-minute schedule stays behind as a safety net.

        Returns $true when the task was registered and triggered.
    #>
    param([int]$TimeoutMs = 1800000)

    try {
        $sweeperPath = Join-Path $PSScriptRoot 'toast-sweeper.ps1'
        if (-not (Test-Path -LiteralPath $sweeperPath)) { return $false }

        # schtasks caps /tr at 261 characters and the installed plugin lives
        # under a long cache path, so the task points at a tiny launcher in the
        # (much shorter) data directory.
        #
        # It has to be a VBS launcher, not a .cmd: a scheduled .cmd paints a
        # console window every time it fires, which the user sees as a black box
        # flashing on a timer. wscript + WshShell.Run(..., 0, ...) starts the
        # sweeper with no window at all.
        $powershell = (Get-Process -Id $PID).Path
        $launcherPath = Join-Path $script:ZafDataDir 'watch.vbs'
        $command = '"' + $powershell + '" -NoProfile -NonInteractive -ExecutionPolicy Bypass -File "' + $sweeperPath + '" -DataDir "' + $script:ZafDataDir + '"'
        $launcher = @(
            'Option Explicit',
            'Dim sh',
            'Set sh = CreateObject("WScript.Shell")',
            ('sh.Run "' + $command.Replace('"', '""') + '", 0, False')
        ) -join "`r`n"
        [IO.File]::WriteAllText($launcherPath, $launcher + "`r`n", [Text.Encoding]::ASCII)

        $wscript = Join-Path $env:SystemRoot 'System32\wscript.exe'
        $action = '"' + $wscript + '" //nologo "' + $launcherPath + '"'

        # Every 10 minutes is only a safety net; the /run below does the real
        # work right after a toast is posted.
        $create = & schtasks.exe /create /tn $script:ZafWatchTaskName /tr $action /sc minute /mo 10 /f 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-ZafLog -Event 'watcher-task-error' -Extra @{ stage = 'create'; output = [string]$create; length = $action.Length }
            return $false
        }

        $run = & schtasks.exe /run /tn $script:ZafWatchTaskName 2>&1
        if ($LASTEXITCODE -ne 0) {
            Write-ZafLog -Event 'watcher-task-error' -Extra @{ stage = 'run'; output = [string]$run }
            return $false
        }

        Write-ZafLog -Event 'watcher-started' -Extra @{ task = $script:ZafWatchTaskName; launcher = $launcherPath }
        return $true
    }
    catch {
        Write-ZafLog -Event 'watcher-error' -Extra @{ error = $_.Exception.Message }
        return $false
    }
}

# ---------------------------------------------------------------------------
# Action rendezvous (M3)
#
# A click cannot call back into the hook process: the hook has no listening
# socket and Windows hands the activation to a protocol handler. So the handler
# drops one small file per click and the hook polls for the file carrying its
# own token. One token per approval means concurrent sessions can never settle
# each other's requests, and no fixed port has to be allocated or coordinated.
# ---------------------------------------------------------------------------

function Get-ZafActionsDir {
    $dir = Join-Path $script:ZafDataDir 'actions'
    if (-not (Test-Path -LiteralPath $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    return $dir
}

function New-ZafToken {
    # 32 hex characters. Unguessable, and never shown to the user.
    return [guid]::NewGuid().ToString('N')
}

function Get-ZafActionUrl {
    param(
        [Parameter(Mandatory = $true)][ValidateSet('allow', 'allow-session', 'reject', 'reply', 'open')][string]$Action,
        [Parameter(Mandatory = $true)][string]$Token
    )
    return "$($script:ZafToastProtocol)://$Action" + "?token=$Token"
}

function ConvertFrom-ZafActionUrl {
    <#
        Parses an activation URL. Windows rewrites
        zcode-approval-float://allow?token=x into zcode-approval-float://allow/?token=x,
        so the action comes from the host segment and never from prefix matching.
    #>
    param([string]$Url)

    if (-not $Url) { return $null }

    $uri = $null
    if (-not [Uri]::TryCreate($Url, [UriKind]::Absolute, [ref]$uri)) { return $null }
    if ($uri.Scheme -ne $script:ZafToastProtocol) { return $null }

    $action = $uri.Host.ToLowerInvariant()
    if ($action -notin @('allow', 'allow-session', 'reject', 'reply', 'open')) { return $null }

    # Collect every parameter; callers pick the ones they care about.
    #   token  identifies the waiting hook
    #   r      which reply button was clicked (0-based)
    #   reply  literal answer, written by the reply dialog
    #   input  set when the click should open the dialog instead of answering
    #   open   set when the click landed on the body (focus ZCode, no answer)
    $params = @{}
    foreach ($pair in ($uri.Query.TrimStart('?') -split '&')) {
        if (-not $pair) { continue }
        $kv = $pair -split '=', 2
        if ($kv.Count -ne 2) { continue }
        $params[$kv[0]] = [Uri]::UnescapeDataString($kv[1].Replace('+', ' '))
    }

    $token = [string]$params['token']
    if (-not $token) { return $null }

    [pscustomobject]@{
        action = $action
        token  = $token
        choice = [string]$params['r']
        text   = [string]$params['reply']
        input  = [string]$params['input']
        url    = $Url
    }
}

function Read-ZafAction {
    <#
        Returns the first pending action for this token, or $null. Files that
        carry another token are left alone: they belong to a different, still
        waiting approval.
    #>
    param([Parameter(Mandatory = $true)][string]$Token)

    $dir = Join-Path $script:ZafDataDir 'actions'
    if (-not (Test-Path -LiteralPath $dir)) { return $null }

    foreach ($file in @(Get-ChildItem -LiteralPath $dir -Filter '*.url' -File -ErrorAction SilentlyContinue)) {
        $text = $null
        try {
            $text = (Get-Content -LiteralPath $file.FullName -Raw -ErrorAction Stop).Trim()
        }
        catch { continue }

        $parsed = ConvertFrom-ZafActionUrl -Url $text
        if ($null -eq $parsed) { continue }
        if ($parsed.token -ne $Token) { continue }

        Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue
        Write-ZafLog -Event 'action-taken' -Extra @{ action = $parsed.action; token = $Token; file = $file.Name }
        return $parsed
    }
    return $null
}

function Wait-ZafDecision {
    <#
        Blocks until the token's action file appears or the timeout expires.
        Returns the parsed action, or $null on timeout.
    #>
    param(
        [Parameter(Mandatory = $true)][string]$Token,
        [int]$TimeoutMs = 120000,
        [int]$PollMs = 200
    )

    $deadline = [DateTime]::UtcNow.AddMilliseconds($TimeoutMs)
    while ($true) {
        $action = Read-ZafAction -Token $Token
        if ($action) { return $action }
        if ([DateTime]::UtcNow -ge $deadline) { return $null }
        Start-Sleep -Milliseconds $PollMs
    }
}

function Remove-ZafStaleActions {
    <#
        Sweeps action files nobody consumed. Only used by the watchdog (M4) and
        by tests; a live hook never needs to delete another approval's file.
    #>
    param([int]$OlderThanMinutes = 10)

    $dir = Join-Path $script:ZafDataDir 'actions'
    if (-not (Test-Path -LiteralPath $dir)) { return 0 }

    $cutoff = (Get-Date).AddMinutes(-$OlderThanMinutes)
    $removed = 0
    foreach ($file in @(Get-ChildItem -LiteralPath $dir -Filter '*.url' -File -ErrorAction SilentlyContinue)) {
        if ($file.LastWriteTime -lt $cutoff) {
            Remove-Item -LiteralPath $file.FullName -Force -ErrorAction SilentlyContinue
            $removed++
        }
    }
    if ($removed -gt 0) { Write-ZafLog -Event 'stale-actions-removed' -Extra @{ count = $removed } }
    return $removed
}

# Library load: make logging work for every caller. A caller that resolved its
# own data directory calls Set-ZafDataDir again afterwards.
[void](Set-ZafDataDir -Path (Resolve-ZafDataDir))
