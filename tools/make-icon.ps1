#requires -Version 5.1
<#
.SYNOPSIS
    从 ZCode 的 Z 图标生成 plugins\zcode-approval-float\assets\zcode-toast.ico。

.DESCRIPTION
    AUMID 的 IconUri 需要一个真实文件，而 cache 里的插件路径会随重装变化，所以
    Register-ZafToastApp 会把这个 .ico 复制到数据目录再注册。

    源图需自己提供：ZCode 安装目录下的 resources\icon_windows.png（1024²）。
    生成结果是 PNG 压缩条目的 ICO（Vista 起支持），尺寸 16/20/24/32/40/48/64/256；
    256 的宽高字节按规范写 0。

    换图时直接传不同的 -Source，重新跑一次，再跑一次
    tools\toast-test.ps1 -Action register 让 Windows 重新读 IconUri。

.EXAMPLE
    powershell -NoProfile -File tools\make-icon.ps1 -Source 'C:\path\to\icon_windows.png'
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)][string]$Source,
    [string]$OutFile
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing

# $PSScriptRoot is not reliably populated inside a param default under -File
# in Windows PowerShell 5.1, so resolve the default here.
if (-not $OutFile) {
    $OutFile = Join-Path $PSScriptRoot '..\plugins\zcode-approval-float\assets\zcode-toast.ico'
}

if (-not (Test-Path -LiteralPath $Source)) {
    throw "找不到源图：$Source（用 -Source 指定 ZCode 图标路径）"
}

$sizes = @(16, 20, 24, 32, 40, 48, 64, 256)
# Not $source: the $Source parameter is typed [string], and assigning an Image
# to it silently converts the bitmap to the string "System.Drawing.Bitmap".
$sourceImage = [System.Drawing.Image]::FromFile((Resolve-Path -LiteralPath $Source).Path)

function Get-ResizedPngBytes {
    param([System.Drawing.Image]$Image, [int]$Size)

    $bmp = New-Object System.Drawing.Bitmap($Size, $Size, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CompositingMode = [System.Drawing.Drawing2D.CompositingMode]::SourceCopy
    $g.CompositingQuality = [System.Drawing.Drawing2D.CompositingQuality]::HighQuality
    $g.InterpolationMode = [System.Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
    $g.PixelOffsetMode = [System.Drawing.Drawing2D.PixelOffsetMode]::HighQuality
    $g.SmoothingMode = [System.Drawing.Drawing2D.SmoothingMode]::AntiAlias
    $g.Clear([System.Drawing.Color]::Transparent)
    $g.DrawImage($Image, 0, 0, $Size, $Size)
    $g.Dispose()

    $ms = New-Object System.IO.MemoryStream
    $bmp.Save($ms, [System.Drawing.Imaging.ImageFormat]::Png)
    $bytes = $ms.ToArray()
    $ms.Dispose()
    $bmp.Dispose()
    return $bytes
}

$images = @()
foreach ($size in $sizes) {
    $images += [pscustomobject]@{ Size = $size; Bytes = (Get-ResizedPngBytes -Image $sourceImage -Size $size) }
}
$sourceImage.Dispose()

$outDir = Split-Path -Parent $OutFile
if (-not (Test-Path -LiteralPath $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }

$ms = New-Object System.IO.MemoryStream
$w = New-Object System.IO.BinaryWriter($ms)
$w.Write([UInt16]0)                 # reserved
$w.Write([UInt16]1)                 # type: icon
$w.Write([UInt16]$images.Count)     # image count

$offset = 6 + (16 * $images.Count)
foreach ($img in $images) {
    # 256 is encoded as 0 in the single-byte width/height fields.
    $dim = if ($img.Size -ge 256) { 0 } else { $img.Size }
    $w.Write([Byte]$dim)            # width
    $w.Write([Byte]$dim)            # height
    $w.Write([Byte]0)               # palette colours
    $w.Write([Byte]0)               # reserved
    $w.Write([UInt16]1)             # colour planes
    $w.Write([UInt16]32)            # bits per pixel
    $w.Write([UInt32]$img.Bytes.Length)
    $w.Write([UInt32]$offset)
    $offset += $img.Bytes.Length
}
foreach ($img in $images) {
    # [byte[]] is load-bearing: without it PowerShell binds the PSObject-wrapped
    # array to Write(bool) and emits one 0x01 byte per image instead of the PNG.
    $w.Write([byte[]]$img.Bytes)
}
$w.Flush()
[IO.File]::WriteAllBytes($OutFile, $ms.ToArray())
$w.Dispose(); $ms.Dispose()

Write-Output ("icon=" + (Resolve-Path -LiteralPath $OutFile).Path)
Write-Output ("bytes=" + (Get-Item -LiteralPath $OutFile).Length + " sizes=" + ($sizes -join ','))
