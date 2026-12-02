#requires -Version 5.1
<#
.SYNOPSIS
    手工验证 Toast 引擎（M1），不需要触发 ZCode 审批。

.DESCRIPTION
    直接 dot-source hooks\toast-engine.ps1 后调用，走的是和 hook 完全相同的代码
    路径（含中文文案、AUMID 注册与协议激活）。

    Action
      status     打印 build / QUNS / 推断出的 scenario / 注册状态
      register   只注册 AUMID 与协议 handler
      show       投递一条三按钮审批 Toast（自动选通道），并记下 tag
      urgent     同上，但强制走 urgent 通道（验证抑制态分流）
      remove     撤掉最近一条（或 -Tag 指定的）Toast
      unregister 移除 AUMID 与协议注册（注册表 + 协议文件 + 看护任务）
      uninstall  卸载：unregister + 清掉运行时目录（队列、生成文件、设置、日志）
      audit      只读：列出卸载后仍残留的注册项 / 文件 / 任务

    -KeepLogs 只对 uninstall 有效：保留 probe/notify/toast/actions 四个日志
    -DryRun   只对 uninstall 有效：只打印会删什么，不动磁盘

.EXAMPLE
    powershell -NoProfile -File tools\toast-test.ps1 -Action status

.EXAMPLE
    powershell -NoProfile -File tools\toast-test.ps1 -Action audit

.EXAMPLE
    # 验收：先 dry-run 看清单，再真删（想留日志加 -KeepLogs）
    powershell -NoProfile -File tools\toast-test.ps1 -Action uninstall -DryRun
    powershell -NoProfile -File tools\toast-test.ps1 -Action uninstall
    powershell -NoProfile -File tools\toast-test.ps1 -Action audit
#>
[CmdletBinding()]
param(
    [ValidateSet('status', 'register', 'show', 'urgent', 'remove', 'unregister', 'uninstall', 'audit')]
    [string]$Action = 'status',

    [string]$Tag,

    [string]$DataDir,

    [switch]$KeepLogs,

    [switch]$DryRun
)

$ErrorActionPreference = 'Stop'

. (Join-Path $PSScriptRoot '..\plugins\zcode-approval-float\hooks\toast-engine.ps1')

if ($DataDir) { [void](Set-ZafDataDir -Path $DataDir) }

$tagFile = Join-Path $script:ZafDataDir 'last-tag.txt'
$script:TagFile = $tagFile

# -DataDir only moves the runtime directory. The AUMID, the protocol handler and
# the sweeper task are machine-wide (HKCU + Task Scheduler), so unregister and
# uninstall still touch them - a scratch directory is not an isolated sandbox.
if ($DataDir -and $Action -in @('unregister', 'uninstall')) {
    Write-Warning ("-DataDir 只换运行时目录；注册表与计划任务仍是全局的，会一并被清理。")
}

function Show-TestToast {
    param([string]$Scenario = 'auto', [string]$Title)

    $newTag = New-ZafTag
    $result = Show-ZafToast -Title $Title `
        -Body '工具 Bash 请求执行：npm test -- --filter approval' `
        -Tag $newTag `
        -Scenario $Scenario `
        -AllowText '允许一次' -SessionText '本会话允许' -RejectText '拒绝' `
        -AllowUrl "zcode-approval-float://allow?token=$newTag" `
        -SessionUrl "zcode-approval-float://allow-session?token=$newTag" `
        -RejectUrl "zcode-approval-float://reject?token=$newTag"

    Write-Output ("show=" + $result.ok + " tag=" + $result.tag + " scenario=" + $result.scenario + " error=" + $result.error)
    if ($result.ok) {
        Set-Content -LiteralPath $script:TagFile -Value $result.tag -NoNewline -Encoding ASCII
    }
}

switch ($Action) {
    'status' {
        Write-Output ("dataDir    : " + $script:ZafDataDir)
        Write-Output ("registered : " + (Test-ZafToastRegistered))
        Write-Output ("build      : " + (Get-ZafWindowsBuild))
        $state = Get-ZafQunsState
        Write-Output ("quns       : " + $state + " (" + (Get-ZafQunsName -State $state) + ")")
        Write-Output ("scenario   : " + (Get-ZafScenario -State $state))
        if (Test-Path -LiteralPath $tagFile) {
            Write-Output ("last tag   : " + (Get-Content -LiteralPath $tagFile -Raw).Trim())
        }
    }

    'register' {
        Write-Output ("register=" + (Register-ZafToastApp))
    }

    'show' {
        Show-TestToast -Scenario 'auto' -Title 'ZCode 需要你的确认'
    }

    'urgent' {
        Show-TestToast -Scenario 'urgent' -Title 'ZCode 审批（urgent 通道）'
    }

    'remove' {
        $target = $Tag
        if (-not $target) {
            if (-not (Test-Path -LiteralPath $tagFile)) {
                Write-Output 'remove=skipped no tag recorded'
                exit 1
            }
            $target = (Get-Content -LiteralPath $tagFile -Raw).Trim()
        }
        $ok = Remove-ZafToast -Tag $target
        Write-Output ("remove=" + $ok + " tag=" + $target)
        if ($ok) { Remove-Item -LiteralPath $tagFile -Force -ErrorAction SilentlyContinue }
    }

    'unregister' {
        Unregister-ZafToastApp
        Write-Output 'unregister=done'
    }

    'uninstall' {
        if ($DryRun) {
            # Registration and task go first in the real path; the file plan
            # below covers the data directory. Nothing is touched here.
            foreach ($row in @(Get-ZafUninstallAudit)) {
                if ($row.Present -and ($row.Kind -eq 'registry' -or $row.Kind -eq 'task')) {
                    Write-Output ('would-remove: ' + $row.Item)
                }
            }
            $plan = Remove-ZafRuntimeData -KeepLogs:$KeepLogs -DryRun
            foreach ($path in $plan.Removed) { Write-Output ('would-remove-file: ' + $path) }
            Write-Output 'uninstall=DRY-RUN (nothing changed)'
            break
        }

        [void](Unregister-ZafToastApp)
        $result = Remove-ZafRuntimeData -KeepLogs:$KeepLogs
        foreach ($path in $result.Removed) { Write-Output ('removed: ' + $path) }
        foreach ($path in $result.Kept) { Write-Output ('kept: ' + $path) }
        Write-Output ('uninstall=done logs=' + (-not $KeepLogs))
        # A kept log is not a leftover; the data directory itself is only a
        # leftover when something inside it survived.
        $left = @(Get-ZafUninstallAudit | Where-Object {
            $_.Present -and $_.Kind -ne 'dir' -and -not ($KeepLogs -and $_.Kind -eq 'log')
        })
        Write-Output ('leftovers=' + $left.Count)
        foreach ($row in $left) { Write-Output ('  ' + $row.Item) }
    }

    'audit' {
        $rows = @(Get-ZafUninstallAudit)
        foreach ($row in $rows) {
            $state = 'present'
            if (-not $row.Present) { $state = 'absent' }
            $detail = ''
            if ($row.PSObject.Properties['Detail'] -and $null -ne $row.Detail -and $row.Detail -ne '') {
                $detail = ' (' + $row.Detail + ')'
            }
            Write-Output (('{0,-8} {1}{2}  # {3}' -f $state, $row.Item, $detail, $row.Kind))
        }
        # The data directory is expected to be absent after uninstall; count it
        # as an item only when something else inside it survived. On an
        # installed machine these rows are the installation itself, so the
        # summary says "present-items", not "leftovers".
        $left = @($rows | Where-Object { $_.Present -and $_.Kind -ne 'dir' })
        Write-Output ('present-items=' + $left.Count)
    }
}
