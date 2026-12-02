#requires -Version 5.1
<#
.SYNOPSIS
    Free-text reply box for the P2b toast (opened by the protocol handler).

.DESCRIPTION
    A toast text input is invisible to protocol activation, so the "回复…"
    button cannot carry typed text back. Instead that button asks the handler to
    open this small dialog: whatever is typed here is written as a normal
    activation file, the same shape the hook already waits for.

    Writes <data>\actions\<random>.url containing
        zcode-approval-float://reply/?token=<token>&reply=<url-encoded text>
    and logs one line to actions.log.

.NOTES
    Started by the generated approval-handler.vbs, not by ZCode:
        powershell -NoProfile -ExecutionPolicy Bypass -File reply-input.ps1 -Token <token>
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Token,
    [string]$DataDir
)

$ErrorActionPreference = 'Stop'

function Resolve-DataDir {
    if ($DataDir) { return $DataDir }
    if ($env:ZCODE_APPROVAL_FLOAT_DATA) { return $env:ZCODE_APPROVAL_FLOAT_DATA }
    return (Join-Path $env:LOCALAPPDATA 'zcode-approval-float')
}

$dataDir = Resolve-DataDir
$actionsDir = Join-Path $dataDir 'actions'
if (-not (Test-Path -LiteralPath $actionsDir)) {
    New-Item -ItemType Directory -Path $actionsDir -Force | Out-Null
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$form = New-Object System.Windows.Forms.Form
$form.Text = '回复 ZCode'
$form.Width = 460
$form.Height = 170
$form.StartPosition = 'CenterScreen'
$form.FormBorderStyle = 'FixedDialog'
$form.MaximizeBox = $false
$form.MinimizeBox = $false
$form.TopMost = $true
$form.ShowInTaskbar = $false

$label = New-Object System.Windows.Forms.Label
$label.Text = '输入要回给会话的话，回车提交：'
$label.SetBounds(14, 12, 420, 22)
$form.Controls.Add($label)

$box = New-Object System.Windows.Forms.TextBox
$box.SetBounds(14, 38, 420, 26)
$box.Font = New-Object System.Drawing.Font('Microsoft YaHei UI', 10)
$form.Controls.Add($box)

$ok = New-Object System.Windows.Forms.Button
$ok.Text = '发送'
$ok.SetBounds(248, 82, 88, 30)
$ok.Add_Click({ $form.DialogResult = [System.Windows.Forms.DialogResult]::OK; $form.Close() })
$form.Controls.Add($ok)

$cancel = New-Object System.Windows.Forms.Button
$cancel.Text = '取消'
$cancel.SetBounds(346, 82, 88, 30)
$cancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel
$form.Controls.Add($cancel)

$form.AcceptButton = $ok
$form.CancelButton = $cancel
$form.Add_Shown({ $form.Activate(); $box.Focus() })

$result = $form.ShowDialog()
$text = $box.Text
$form.Dispose()

if ($result -ne [System.Windows.Forms.DialogResult]::OK) { exit 0 }
if (-not $text -or $text.Trim().Length -eq 0) { exit 0 }

$url = "zcode-approval-float://reply/?token=$Token&reply=" + [Uri]::EscapeDataString($text.Trim())
$name = 'dialog-' + [guid]::NewGuid().ToString('N').Substring(0, 8) + '.url'
$path = Join-Path $actionsDir $name

# ASCII: the URL is percent-encoded, so the file stays 7-bit like the handler's.
[IO.File]::WriteAllText($path, $url, [Text.Encoding]::ASCII)

try {
    $line = '{0} dialog token={1} chars={2}' -f (Get-Date -Format 'yyyy/M/d HH:mm:ss'), $Token, $text.Trim().Length
    Add-Content -LiteralPath (Join-Path $dataDir 'actions.log') -Value $line -Encoding UTF8
}
catch { }

exit 0
