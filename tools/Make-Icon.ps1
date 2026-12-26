<#
.SYNOPSIS
    Draws Watched Status Sync's icon: white sync arrows round a tick on a solid sea green tile.

.DESCRIPTION
    Writes assets\Watched-Status-Sync.ico (16, 20, 24, 32, 40, 48, 64 and 256 pixels, each drawn at its own
    size so small ones stay sharp) and assets\Watched-Status-Sync.png (256 pixels, for the README and About
    box). The tile fills the whole square, so the taskbar icon is full size and solid. Sizes up to 64 px are
    stored as plain 32-bit bitmaps, not PNG (Windows' taskbar can show small PNG entries blank or faint);
    256 px is PNG. From 32 px there are two sync arrows round the tick; the smallest sizes show a big tick.
    The colour is read from $script:AccentColour in src\Watched-Status-Sync.ps1 unless -Colour is given.

.EXAMPLE
    .\tools\Make-Icon.ps1

.NOTES
    Copyright (c) 2026 Jason Rhodes - MIT licence (see LICENSE)
#>

#Requires -Version 5.1
[CmdletBinding()]
param(
    [ValidatePattern('^#[0-9A-Fa-f]{6}$')][string]$Colour,
    [string]$OutDir
)

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent (Split-Path -Parent $MyInvocation.MyCommand.Path)
if (-not $OutDir) { $OutDir = Join-Path $root 'assets' }
if (-not $Colour) {
    $text = [IO.File]::ReadAllText((Join-Path $root 'src\Watched-Status-Sync.ps1'))
    if ($text -match "AccentColour\s*=\s*'(#[0-9A-Fa-f]{6})'") { $Colour = $Matches[1] } else { $Colour = '#2E8B6A' }
}
Add-Type -AssemblyName System.Drawing

function New-RoundRect([single]$X, [single]$Y, [single]$W, [single]$H, [single]$R) {
    $p = New-Object Drawing.Drawing2D.GraphicsPath
    $d = 2 * $R
    $p.AddArc($X, $Y, $d, $d, 180, 90); $p.AddArc($X + $W - $d, $Y, $d, $d, 270, 90)
    $p.AddArc($X + $W - $d, $Y + $H - $d, $d, $d, 0, 90); $p.AddArc($X, $Y + $H - $d, $d, $d, 90, 90); $p.CloseFigure()
    return $p
}

function New-IconImage([int]$Size) {
    $bmp = New-Object Drawing.Bitmap $Size, $Size, ([Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [Drawing.Graphics]::FromImage($bmp)
    $g.SmoothingMode = 'AntiAlias'; $g.InterpolationMode = 'HighQualityBicubic'; $g.PixelOffsetMode = 'HighQuality'
    $g.Clear([Drawing.Color]::Transparent)
    $s = [single]$Size
    $base = [Drawing.ColorTranslator]::FromHtml($Colour)
    $top  = [Drawing.Color]::FromArgb(255, [Math]::Min(255, $base.R + 30), [Math]::Min(255, $base.G + 36), [Math]::Min(255, $base.B + 34))
    $deep = [Drawing.Color]::FromArgb(255, [int]($base.R * 0.62), [int]($base.G * 0.66), [int]($base.B * 0.66))
    $small = $Size -le 24

    # The tile: the whole square, rounded corners (less rounded when tiny, so the corners stay filled).
    $r = if ($small) { $s * 0.14 } else { $s * 0.2 }
    $brush = New-Object Drawing.Drawing2D.LinearGradientBrush (New-Object Drawing.RectangleF 0, 0, $s, $s), $top, $deep, 90.0
    $g.FillPath($brush, (New-RoundRect 0 0 $s $s $r))

    $white = [Drawing.Color]::White
    $cx = $s / 2; $cy = $s / 2
    if (-not $small) {
        # Two sync arrows going round, each a thick arc with an arrow head.
        $rr = $s * 0.33
        $w = [single]([Math]::Max(2.0, $s * 0.085))
        $pen = New-Object Drawing.Pen $white, $w
        $pen.StartCap = 'Flat'; $pen.EndCap = 'Flat'
        $rect = New-Object Drawing.RectangleF ($cx - $rr), ($cy - $rr), (2 * $rr), (2 * $rr)
        foreach ($startAngle in @(200.0, 20.0)) {
            $sweep = 120.0
            $g.DrawArc($pen, $rect, [single]$startAngle, [single]$sweep)
            # Arrow head at the end of the arc, pointing along it.
            $a = ($startAngle + $sweep) * [Math]::PI / 180
            $ex = $cx + [Math]::Cos($a) * $rr; $ey = $cy + [Math]::Sin($a) * $rr
            $tx = -[Math]::Sin($a); $ty = [Math]::Cos($a)          # the way the arc goes (clockwise)
            $nx = [Math]::Cos($a); $ny = [Math]::Sin($a)           # out from the middle
            $hl = $s * 0.15; $hw = $s * 0.11
            $pts = [Drawing.PointF[]]@(
                (New-Object Drawing.PointF ([single]($ex + $tx * $hl)), ([single]($ey + $ty * $hl))),
                (New-Object Drawing.PointF ([single]($ex + $nx * $hw - $tx * $s * 0.02)), ([single]($ey + $ny * $hw - $ty * $s * 0.02))),
                (New-Object Drawing.PointF ([single]($ex - $nx * $hw - $tx * $s * 0.02)), ([single]($ey - $ny * $hw - $ty * $s * 0.02))))
            $g.FillPolygon((New-Object Drawing.SolidBrush $white), $pts)
        }
        $tw = [single]([Math]::Max(2.0, $s * 0.09)); $sc = 0.155
    } else { $tw = [single]([Math]::Max(2.0, $s * 0.16)); $sc = 0.30 }
    # The tick in the middle.
    $tp = New-Object Drawing.Pen $white, $tw
    $tp.StartCap = 'Round'; $tp.EndCap = 'Round'; $tp.LineJoin = 'Round'
    $pts = [Drawing.PointF[]]@(
        (New-Object Drawing.PointF ([single]($cx - $s * $sc * 0.95)), ([single]($cy + $s * $sc * 0.05))),
        (New-Object Drawing.PointF ([single]($cx - $s * $sc * 0.25)), ([single]($cy + $s * $sc * 0.72))),
        (New-Object Drawing.PointF ([single]($cx + $s * $sc * 1.05)), ([single]($cy - $s * $sc * 0.70))))
    $g.DrawLines($tp, $pts)
    $g.Dispose()
    return $bmp
}function ConvertTo-IconDib([Drawing.Bitmap]$Bmp) {
    <# A plain 32-bit bitmap entry (BITMAPINFOHEADER, rows bottom-up, then an empty AND mask). #>
    $size = $Bmp.Width
    $rect = New-Object Drawing.Rectangle 0, 0, $size, $size
    $data = $Bmp.LockBits($rect, 'ReadOnly', ([Drawing.Imaging.PixelFormat]::Format32bppArgb))
    $stride = $size * 4
    $px = New-Object byte[] ($stride * $size)
    for ($y = 0; $y -lt $size; $y++) { [Runtime.InteropServices.Marshal]::Copy([IntPtr]($data.Scan0.ToInt64() + $y * $data.Stride), $px, $y * $stride, $stride) }
    $Bmp.UnlockBits($data)
    $mask = [int]([Math]::Ceiling($size / 32.0) * 4) * $size
    $ms = New-Object IO.MemoryStream; $w = New-Object IO.BinaryWriter $ms
    $w.Write([uint32]40); $w.Write([int32]$size); $w.Write([int32]($size * 2)); $w.Write([uint16]1); $w.Write([uint16]32)
    $w.Write([uint32]0); $w.Write([uint32]($px.Length + $mask)); $w.Write([int32]0); $w.Write([int32]0); $w.Write([uint32]0); $w.Write([uint32]0)
    for ($y = $size - 1; $y -ge 0; $y--) { $w.Write($px, $y * $stride, $stride) }
    $w.Write((New-Object byte[] $mask))
    $w.Flush()
    return , $ms.ToArray()
}

$sizes = 16, 20, 24, 32, 40, 48, 64, 256
$entries = foreach ($sz in $sizes) {
    $img = New-IconImage $sz
    if ($sz -eq 256) {
        $img.Save((Join-Path $OutDir 'Watched-Status-Sync.png'), [Drawing.Imaging.ImageFormat]::Png)
        $ms = New-Object IO.MemoryStream
        $img.Save($ms, [Drawing.Imaging.ImageFormat]::Png)
        $bytes = $ms.ToArray()
    } else { $bytes = ConvertTo-IconDib $img }
    $img.Dispose()
    , $bytes
}
$out = New-Object IO.MemoryStream
$bw = New-Object IO.BinaryWriter $out
$bw.Write([uint16]0); $bw.Write([uint16]1); $bw.Write([uint16]$sizes.Count)
$offset = 6 + 16 * $sizes.Count
for ($i = 0; $i -lt $sizes.Count; $i++) {
    $sz = $sizes[$i]; $len = $entries[$i].Length
    $bw.Write([byte]($sz % 256)); $bw.Write([byte]($sz % 256)); $bw.Write([byte]0); $bw.Write([byte]0)
    $bw.Write([uint16]1); $bw.Write([uint16]32); $bw.Write([uint32]$len); $bw.Write([uint32]$offset)
    $offset += $len
}
foreach ($e in $entries) { $bw.Write($e) }
$bw.Flush()
[IO.File]::WriteAllBytes((Join-Path $OutDir 'Watched-Status-Sync.ico'), $out.ToArray())
Write-Output "Watched-Status-Sync.ico ($($sizes -join ', ') px) and Watched-Status-Sync.png in $OutDir, colour $Colour"
