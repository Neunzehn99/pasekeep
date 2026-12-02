# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 Neunzehn99. See LICENSE and NOTICE.
<#
  pase-tool.ps1  -  manage media on the TRYX Panorama SE (RK PASE, USB 391A:1021) without KANALI

  Runs as a normal user (no admin, no network). Pauses PaseKeep while it works (mutex Local\PaseKeepPause)
  and opens the display exclusively, so no other program talks to it at the same time.

    -List                      media on the display, current playback settings
    -Info                      device details (read-only): firmware, app and OS version, serial number,
                               chip ID, storage, pump and fan, screen and display settings
    -Upload <file> [-Select]   convert with ffmpeg to raw H.264 2240x1080 @ 30 fps and upload;
                               -Select also makes it the current video
         [-Start <time>] [-End <time>] [-AutoCrop | -Crop W:H:X:Y]
         [-Crf 17] [-Fit] [-Ffmpeg <path>] [-KeepConverted]
                               -Start/-End: keep only this part (seconds, m:ss or h:mm:ss,
                                 times of the source video), cut in the same conversion step
                               -AutoCrop: detect black bars baked into the source (sampled
                                 across the video) and remove them before filling the panel
                               -Crop: remove bars by hand (picture area as ffmpeg cropdetect
                                 reports it, e.g. 1920:816:0:132)
                               -Fit: black bars instead of cropping to the panel
                               a .h264 input is uploaded as is (must already be raw H.264, 2240x1080,
                               30 fps: a raw stream has no timestamps and the display plays it at 30 fps)
                               Use the original download as input, not an already converted file,
                               so the video is compressed only once more.
    -Play <name> [-Loop All|Single|Random]
                               select a video on the display and set the loop mode
    -Delete <name>             delete a video (refused while it is selected or a default)
    -Refresh                   make the display rebuild its playlist (see below)
    -RestoreConfig <file>      write a saved playback configuration back (backups are made
                               automatically before every configuration change)

  Playlist refresh: in loop mode All the display keeps the playlist it built when the playback
  settings last changed. After a delete it would freeze at the end of the round on the missing
  file, and an upload without -Select would not join the loop. pase-tool therefore switches the
  selection to another video and back after -Delete and after -Upload without -Select (with a
  single video: switches the loop mode and back). Rewriting identical settings is ignored by the
  display, so an actual change is needed. -Refresh does the same by hand.

  <name> is the file name as shown by -List (e.g. 2026-11-21_05-10-00-123.mp4.h264_2240x1080).
  Uploads are logged to %LOCALAPPDATA%\PaseKeep\uploads.csv (device name <-> source file).

  Examples:
    powershell -ExecutionPolicy Bypass -File .\pase-tool.ps1 -List
    powershell -ExecutionPolicy Bypass -File .\pase-tool.ps1 -Upload C:\Videos\clip.mp4 -End 2:56 -AutoCrop -Select
#>
[CmdletBinding(DefaultParameterSetName = 'List')]
param(
    [Parameter(ParameterSetName = 'List')][switch]$List,
    [Parameter(ParameterSetName = 'Info', Mandatory)][switch]$Info,
    [Parameter(ParameterSetName = 'Upload', Mandatory)][string]$Upload,
    [Parameter(ParameterSetName = 'Upload')][switch]$Fit,
    [Parameter(ParameterSetName = 'Upload')][string]$Start,
    [Parameter(ParameterSetName = 'Upload')][string]$End,
    [Parameter(ParameterSetName = 'Upload')][switch]$AutoCrop,
    [Parameter(ParameterSetName = 'Upload')][ValidatePattern('^\d+:\d+:\d+:\d+$')][string]$Crop,
    [Parameter(ParameterSetName = 'Upload')][ValidateRange(0, 51)][int]$Crf = 17,
    [Parameter(ParameterSetName = 'Upload')][string]$Ffmpeg,
    [Parameter(ParameterSetName = 'Upload')][switch]$KeepConverted,
    [Parameter(ParameterSetName = 'Upload')][switch]$Select,
    [Parameter(ParameterSetName = 'Play', Mandatory)][string]$Play,
    [Parameter(ParameterSetName = 'Upload')][Parameter(ParameterSetName = 'Play')][ValidateSet('All', 'Single', 'Random')][string]$Loop,
    [Parameter(ParameterSetName = 'Delete', Mandatory)][string]$Delete,
    [Parameter(ParameterSetName = 'Refresh', Mandatory)][switch]$Refresh,
    [Parameter(ParameterSetName = 'Restore', Mandatory)][string]$RestoreConfig
)
$ErrorActionPreference = 'Stop'
$Version = '0.4.0'
$dataDir = Join-Path $env:LOCALAPPDATA 'PaseKeep'
New-Item -ItemType Directory -Force $dataDir | Out-Null


$protoPath = Join-Path $PSScriptRoot 'PaseProto.cs'
if (-not (Test-Path $protoPath)) { $protoPath = Join-Path $dataDir 'PaseProto.cs' }
if (-not (Test-Path $protoPath)) { throw 'PaseProto.cs not found next to pase-tool.ps1 or in %LOCALAPPDATA%\PaseKeep' }
if (-not ('PaseLink' -as [type])) { Add-Type -TypeDefinition (Get-Content -Raw $protoPath) }

$LoopCodes = @{ Single = 0; All = 1; Random = 2 }
$LoopNames = @{ 0 = 'Single'; 1 = 'All'; 2 = 'Random' }

# ---------------------------------------------------------------- helpers

function Get-Fields([byte[]]$msg) { if ($msg) { [Pb]::Fields($msg) } else { @() } }
function Get-Str([byte[]]$msg, [int]$field) {
    if (-not $msg) { return '' }
    $v = [Pb]::Sub($msg, $field)
    if ($v) { [Text.Encoding]::UTF8.GetString($v) } else { '' }
}
function Get-UInt([byte[]]$msg, [int]$field) {
    foreach ($f in (Get-Fields $msg)) { if ($f.Key -eq $field -and $f.Value -is [uint64]) { return [int64]$f.Value } }
    return 0
}
function Leaf([string]$path) { ($path -split '/')[-1] }

function Assert-Response($resp, [int]$want, [string]$what) {
    if (-not $resp) { throw "${what}: no reply from the display (last I/O error: $($link.LastError))" }
    $err = [Pase]::ErrorText($resp)
    if ($err) { throw "${what}: $err" }
    if ([Pb]::BodyField($resp) -ne $want) { throw "${what}: unexpected reply (body $([Pb]::BodyField($resp)))" }
}

function Get-Catalog {
    $r = [Pase]::Exchange($link, [Pase]::MediaCatalogQuery(), 503, 10000)
    Assert-Response $r 503 'MediaCatalog'
    $cat = [Pb]::Sub($r, 503)
    $items = @()
    foreach ($f in (Get-Fields $cat)) {
        if ($f.Value -isnot [byte[]]) { continue }
        $e = [byte[]]$f.Value
        $items += [pscustomobject]@{
            Name     = Leaf (Get-Str $e 1)
            Path     = Get-Str $e 1
            SizeMB   = [math]::Round((Get-UInt $e 3) / 1MB, 1)
            Bytes    = Get-UInt $e 3
            Kind     = $(if ($f.Key -eq 2) { 'preset' } else { 'user' })
            ReadOnly = (Get-UInt $e 4) -ne 0
        }
    }
    return $items
}

function Get-UserConfig {
    $r = [Pase]::Exchange($link, [Pase]::UserConfigQuery(), 504, 10000)
    Assert-Response $r 504 'UserConfiguration'
    return ,[Pb]::Sub($r, 504)
}

function Get-References([byte[]]$cfg) {
    # every media name the configuration points to: power-on, standby, work (single/dual/kaleidoscope), filter
    $refs = @()
    $refs += Leaf (Get-Str ([Pb]::Sub($cfg, 1)) 1)
    $refs += Leaf (Get-Str ([Pb]::Sub($cfg, 2)) 2)
    $work = [Pb]::Sub($cfg, 3)
    foreach ($n in 3, 4, 5, 6) { $refs += Leaf (Get-Str $work $n) }
    $filter = [Pb]::Sub($cfg, 4)
    foreach ($n in 2, 4, 5) { $refs += Leaf (Get-Str $filter $n) }
    return $refs | Where-Object { $_ }
}

function Save-ConfigBackup([byte[]]$cfg) {
    $file = Join-Path $dataDir ("config-backup-{0:yyyyMMdd-HHmmss}.bin" -f (Get-Date))
    [IO.File]::WriteAllBytes($file, $cfg)
    Write-Host "Saved current playback configuration: $file"
}

# Rebuilds UserConfiguration with a new work configuration; all other fields stay byte-identical.
function New-UserConfig([byte[]]$cfg, [string]$single, [int]$loopCode) {
    $oldWork = [Pb]::Sub($cfg, 3)
    $work = New-Object PbW
    foreach ($f in (Get-Fields $oldWork)) {
        if ($f.Key -in 1, 2, 3) { continue }          # media_mode, loop_mode, single file are rewritten
        if ($f.Value -is [byte[]]) { [void]$work.Bytes($f.Key, [byte[]]$f.Value) } else { [void]$work.UInt($f.Key, [uint64]$f.Value) }
    }
    [void]$work.UInt(1, 0)                             # MEDIA_SINGLE
    [void]$work.UInt(2, [uint64]$loopCode)
    [void]$work.Str(3, $single)
    $out = New-Object PbW
    foreach ($f in (Get-Fields $cfg)) {
        if ($f.Key -eq 3) { continue }
        if ($f.Value -is [byte[]]) { [void]$out.Bytes($f.Key, [byte[]]$f.Value) } else { [void]$out.UInt($f.Key, [uint64]$f.Value) }
    }
    [void]$out.Msg(3, $work)
    return ,$out.ToArray()
}

function Write-UserConfig([byte[]]$newCfg) {
    $r = [Pase]::Exchange($link, [Pase]::UserConfigWrite($newCfg), 600, 10000)
    Assert-Response $r 600 'UserConfiguration write'
}

# The display rebuilds its loop playlist only when the playback settings actually change.
# Switch to another video (or, with a single video, another loop mode) and back.
function Invoke-PlaylistRefresh([string]$reason) {
    $cfg = Get-UserConfig
    $work = [Pb]::Sub($cfg, 3)
    if (-not $work) { Write-Host 'Playlist refresh skipped: the display has no work configuration yet'; return }
    $users = @(Get-Catalog | Where-Object Kind -eq 'user')
    if ($users.Count -eq 0) { Write-Host 'Playlist refresh skipped: no uploaded videos'; return }
    $current = Leaf (Get-Str $work 3)
    $loopCode = [int](Get-UInt $work 2)
    $target = if ($current -and ($users.Name -contains $current)) { $current } else { $users[0].Name }
    Save-ConfigBackup $cfg
    $other = $users | Where-Object Name -ne $target | Select-Object -First 1
    if ($other) {
        Write-UserConfig (New-UserConfig $cfg $other.Name $loopCode)
    } else {
        $altLoop = if ($loopCode -eq 0) { 1 } else { 0 }
        Write-UserConfig (New-UserConfig $cfg $target $altLoop)
    }
    Start-Sleep -Milliseconds 1000
    Write-UserConfig (New-UserConfig $cfg $target $loopCode)
    $check = [Pb]::Sub((Get-UserConfig), 3)
    if ((Leaf (Get-Str $check 3)) -ne $target -or [int](Get-UInt $check 2) -ne $loopCode) {
        throw 'Playlist refresh: settings written, but the read-back does not match'
    }
    Write-Host "Playlist refreshed ($reason): playing $target (loop $($LoopNames[$loopCode]))"
}

function Show-State {
    $cat = Get-Catalog
    $cfg = Get-UserConfig
    $work = [Pb]::Sub($cfg, 3)
    $current = Leaf (Get-Str $work 3)
    $loop = $LoopNames[[int](Get-UInt $work 2)]
    $log = @{}
    $csv = Join-Path $dataDir 'uploads.csv'
    if (Test-Path $csv) { Import-Csv $csv | ForEach-Object { $log[$_.DeviceName] = $_.Source } }
    ''
    "Playing: $current   loop: $loop   (media mode $(Get-UInt $work 1), 0 = single)"
    $cat | Where-Object Kind -eq 'user' | ForEach-Object {
        [pscustomobject]@{
            ' '    = $(if ($_.Name -eq $current) { '>' } else { '' })
            Name   = $_.Name
            SizeMB = $_.SizeMB
            Source = $log[$_.Name]
        }
    } | Format-Table -AutoSize | Out-String -Width 250
    $presets = ($cat | Where-Object Kind -eq 'preset').Count
    $usedMB = [math]::Round((($cat | Measure-Object Bytes -Sum).Sum) / 1MB)
    "Presets: $presets   total media: $usedMB MB"
}

# ---------------------------------------------------------------- device details (read-only)

# One query; on an error reply or timeout the section is reported as not available and -Info goes on.
function Get-Section([byte[]]$req, [int]$want, [string]$what) {
    try {
        $r = [Pase]::Exchange($link, $req, $want, 10000)
        Assert-Response $r $want $what
        $body = [Pb]::Sub($r, $want)
        if (-not $body) { $body = [byte[]]@() }
        return ,$body
    }
    catch {
        Write-Host "  not available: $($_.Exception.Message)"
        return $null
    }
}
function Show-Line([string]$label, $value) { '  {0,-18} {1}' -f $label, $value }
function Show-OnOff([byte[]]$msg, [int]$field) { if ((Get-UInt $msg $field) -ne 0) { 'on' } else { 'off' } }
# proto3 leaves out zero values and empty sub-messages: only a present field is a reported value
function Test-Field([byte[]]$msg, [int]$field) {
    foreach ($f in (Get-Fields $msg)) { if ($f.Key -eq $field) { return $true } }
    return $false
}
function Show-Str([string]$label, [byte[]]$msg, [int]$field) {
    $v = Get-Str $msg $field
    if ($v) { Show-Line $label $v } else { Show-Line $label 'not reported' }
}

function Show-Info([byte[]]$di) {
    ''
    'Device'
    Show-Str 'Product' $di 4
    Show-Str 'Firmware' $di 3
    Show-Str 'App' $di 5
    $os = ("{0} {1}" -f (Get-Str $di 1), (Get-Str $di 2)).Trim()
    Show-Line 'OS' $(if ($os) { $os } else { 'not reported' })
    $sn = Get-Str $di 8
    if ($sn -and (Get-UInt $di 9) -ne 0) { $sn += ' (locked)' }
    Show-Line 'Serial number' $(if ($sn) { $sn } else { 'not reported' })
    Show-Str 'Chip ID' $di 10

    ''
    'Storage'
    $st = Get-Section ([Pase]::StorageStatusQuery()) 510 'StorageStatus'
    if ($null -ne $st) {
        if (-not (Test-Field $st 2)) { Show-Line 'Space' 'not reported' }
        else {
            $free = Get-UInt $st 2
            $total = Get-UInt $st 5
            if ($total -gt 0) {
                Show-Line 'Space' ('{0:N2} GB free of {1:N2} GB ({2:N0} % used)' -f ($free / 1GB), ($total / 1GB), (100 * ($total - $free) / $total))
            } else {
                Show-Line 'Space' ('{0:N2} GB free (total not reported)' -f ($free / 1GB))
            }
            Show-Line 'Type' (@{ 0 = 'eMMC'; 1 = 'TF card' }[[int](Get-UInt $st 1)])
        }
        if ((Get-UInt $st 3) -ne 0) { Show-Line 'State' ('ERROR: ' + (Get-Str $st 4)) }
    }

    ''
    'Cooler'
    $modes = @{ 0 = 'software'; 1 = 'motherboard' }
    $cs = Get-Section ([Pase]::CoolerStatusQuery()) 507 'CoolerStatus'
    if ($null -ne $cs) {
        if ($cs.Length -eq 0) { Show-Line 'Status' 'no data reported' }
        else {
            Show-Line 'Fan speed' ('{0} (as reported, unit not documented)' -f (Get-UInt $cs 1))
            Show-Line 'Pump speed' ('{0} (as reported, unit not documented)' -f (Get-UInt $cs 2))
            Show-Line 'Pump control' ($modes[[int](Get-UInt $cs 3)])
        }
    }
    $cc = Get-Section ([Pase]::CoolerConfigQuery()) 506 'CoolerConfig'
    if ($null -ne $cc) {
        if (-not (Test-Field $cc 2)) { Show-Line 'Pump setting' 'not reported' }
        else {
            $pump = [Pb]::Sub($cc, 2)
            Show-Line 'Pump setting' ('{0} %, {1} control' -f (Get-UInt $pump 1), $modes[[int](Get-UInt $pump 2)])
        }
    }

    ''
    'Screen'
    $sys = Get-Section ([Pase]::SysConfigQuery()) 502 'SystemConfiguration'
    if ($null -ne $sys) {
        $board = [Pb]::Sub($sys, 9)
        if ((Test-Field $sys 9) -and (Test-Field $board 2)) {
            $screen = [Pb]::Sub($board, 2)
            Show-Line 'Panel' $(if (Test-Field $screen 1) { @{ 0 = 'LCD'; 1 = 'OLED' }[[int](Get-UInt $screen 1)] } else { 'not reported' })
            Show-Line 'Max brightness' $(if (Test-Field $screen 3) { Get-UInt $screen 3 } else { 'not reported' })
        } else { Show-Line 'Panel' 'not reported' }
        if (Test-Field $sys 13) {
            $ui = [Pb]::Sub($sys, 13)
            Show-Line 'UI rotation' ('{0}, flip {1}' -f (Get-UInt $ui 1), (Show-OnOff $ui 2))
        }
        if (Test-Field $sys 14) { Show-Line 'USB keepalive' ('{0} (display-side setting)' -f (Show-OnOff ([Pb]::Sub($sys, 14)) 1)) }
    }
    $cfg = Get-Section ([Pase]::UserConfigQuery()) 504 'UserConfiguration'
    if ($null -ne $cfg) {
        if (Test-Field $cfg 5) {
            $disp = [Pb]::Sub($cfg, 5)
            Show-Line 'Backlight' ('{0}, brightness {1}' -f (Show-OnOff $disp 1), (Get-UInt $disp 2))
            Show-Line 'Mirror' (Show-OnOff $disp 3)
            Show-Line 'Rotation' ('UI {0}, media {1}' -f (Get-UInt $disp 4), (Get-UInt $disp 5))
        } else { Show-Line 'Display settings' 'not reported' }
    }
}

$Inv = [Globalization.CultureInfo]::InvariantCulture

# "176", "176.5", "2:56", "0:02:56", "2:56.5" -> seconds
function ConvertTo-Seconds([string]$t, [string]$what) {
    $parts = $t.Trim() -split ':'
    if ($parts.Count -gt 3) { throw "${what}: '$t' is not a time (use seconds, m:ss or h:mm:ss)" }
    $sec = 0.0
    foreach ($p in $parts) {
        $v = 0.0
        if (-not [double]::TryParse($p, [Globalization.NumberStyles]::Float, $Inv, [ref]$v) -or $v -lt 0) {
            throw "${what}: '$t' is not a time (use seconds, m:ss or h:mm:ss)"
        }
        $sec = $sec * 60 + $v
    }
    return $sec
}
function Fmt([double]$v) { $v.ToString('0.###', $Inv) }

function Resolve-Ffmpeg {
    $ff = $script:Ffmpeg
    if (-not $ff) {
        $cmd = Get-Command ffmpeg -ErrorAction SilentlyContinue
        $ff = if ($cmd) { $cmd.Source } else { $null }
    }
    if (-not $ff -or -not (Test-Path $ff)) { throw 'ffmpeg not found on PATH: pass -Ffmpeg <path to ffmpeg.exe>' }
    $probe = Join-Path (Split-Path $ff) 'ffprobe.exe'
    return @{ Ffmpeg = $ff; Ffprobe = $(if (Test-Path $probe) { $probe } else { $null }) }
}

function Get-SourceInfo($tools, [string]$src) {
    if (-not $tools.Ffprobe) { throw 'ffprobe.exe not found next to ffmpeg.exe (needed for -AutoCrop and -Start/-End checks)' }
    $lines = & $tools.Ffprobe -v error -select_streams v:0 -show_entries stream=width,height:format=duration -of default=nw=1 $src
    $info = @{}
    foreach ($l in $lines) { $k, $v = $l -split '=', 2; $info[$k] = $v }
    $dur = 0.0
    [void][double]::TryParse([string]$info['duration'], [Globalization.NumberStyles]::Float, $Inv, [ref]$dur)
    return @{ Width = [int]$info['width']; Height = [int]$info['height']; Duration = $dur }
}

# Samples cropdetect at 7 points across the kept range and takes the union of the detected
# picture areas, so a dark scene cannot cut into the picture. Returns "W:H:X:Y" or $null.
function Find-Crop($tools, [string]$src, $info, [double]$from, [double]$to) {
    $span = $to - $from
    $boxes = @()
    foreach ($i in 1..7) {
        $t = $from + $span * $i / 8
        $old = $ErrorActionPreference; $ErrorActionPreference = 'Continue'   # ffmpeg logs to stderr
        $log = & $tools.Ffmpeg -hide_banner -nostats -ss (Fmt $t) -i $src -t 2 -vf 'cropdetect=24:2:0' -an -f null - 2>&1
        $ErrorActionPreference = $old
        $last = $log | ForEach-Object { "$_" } | Where-Object { $_ -match 'crop=(\d+):(\d+):(\d+):(\d+)' } | Select-Object -Last 1
        if ($last -and $last -match 'crop=(\d+):(\d+):(\d+):(\d+)') {
            $w = [int]$Matches[1]; $h = [int]$Matches[2]; $x = [int]$Matches[3]; $y = [int]$Matches[4]
            # an almost black frame reports a tiny or odd box: ignore it
            if ($w -ge $info.Width / 2 -and $h -ge $info.Height / 2) { $boxes += ,@($x, $y, ($x + $w), ($y + $h)) }
        }
    }
    if ($boxes.Count -lt 3) { Write-Host '  AutoCrop: too few usable samples (very dark video?), no bars removed'; return $null }
    $x1 = ($boxes | ForEach-Object { $_[0] } | Measure-Object -Minimum).Minimum
    $y1 = ($boxes | ForEach-Object { $_[1] } | Measure-Object -Minimum).Minimum
    $x2 = ($boxes | ForEach-Object { $_[2] } | Measure-Object -Maximum).Maximum
    $y2 = ($boxes | ForEach-Object { $_[3] } | Measure-Object -Maximum).Maximum
    $w = [int]($x2 - $x1); $h = [int]($y2 - $y1)
    $w -= $w % 2; $h -= $h % 2
    if ($w -ge $info.Width - 8 -and $h -ge $info.Height - 8) { Write-Host '  AutoCrop: no black bars found'; return $null }
    Write-Host ("  AutoCrop: picture area {0}x{1} at {2},{3} of {4}x{5} ({6} of 7 samples)" -f $w, $h, $x1, $y1, $info.Width, $info.Height, $boxes.Count)
    return "${w}:${h}:${x1}:${y1}"
}

function Convert-Media([string]$src) {
    $tools = Resolve-Ffmpeg
    if ($AutoCrop -and $Crop) { throw 'Use either -AutoCrop or -Crop, not both' }

    $from = if ($Start) { ConvertTo-Seconds $Start '-Start' } else { 0.0 }
    $to = $null
    if ($End) { $to = ConvertTo-Seconds $End '-End' }
    $info = $null
    if ($AutoCrop -or $Start -or $End) {
        $info = Get-SourceInfo $tools $src
        if ($info.Duration -gt 0) {
            if ($from -ge $info.Duration) { throw ("-Start {0}s is beyond the end of the video ({1:N0}s)" -f $from, $info.Duration) }
            if ($to -and $to -gt $info.Duration) { Write-Host ("  -End is after the end of the video ({0:N1}s), using the full length" -f $info.Duration); $to = $null }
        }
    }
    if ($to -and $to -le $from) { throw '-End must be after -Start' }
    $rangeEnd = if ($to) { $to } elseif ($info -and $info.Duration -gt 0) { $info.Duration } else { $null }

    $cropFilter = ''
    if ($Crop) { $cropFilter = "crop=$Crop," }
    elseif ($AutoCrop) {
        if (-not $rangeEnd) { throw 'Cannot determine the video length for -AutoCrop' }
        Write-Host 'Detecting black bars ...'
        $c = Find-Crop $tools $src $info $from $rangeEnd
        if ($c) { $cropFilter = "crop=$c," }
    }

    $out = Join-Path $env:TEMP ("pase-{0:yyyyMMdd-HHmmss}.h264" -f (Get-Date))
    $vf = $cropFilter + $(if ($Fit) {
        'scale=2240:1080:force_original_aspect_ratio=decrease:flags=lanczos,pad=2240:1080:(ow-iw)/2:(oh-ih)/2:black,setsar=1,fps=30'
    } else {
        'scale=2240:1080:force_original_aspect_ratio=increase:flags=lanczos,crop=2240:1080,setsar=1,fps=30'
    })
    # Trimming: -ss before -i seeks, -t limits the length; with re-encoding both are frame-accurate.
    $trim = @()
    if ($from -gt 0) { $trim += '-ss', (Fmt $from) }
    $trimOut = @()
    if ($to) { $trimOut += '-t', (Fmt ($to - $from)) }
    # Raw Annex B H.264 like DXVSI/Tryx-Linux-GUI (-f h264), 30 fps like its PASE filter. VBV cap keeps
    # peaks within H.264 level 5.0 (2240x1080 needs level 5.0; KANALI/Linux output is level 5.x too).
    $ffArgs = @('-hide_banner', '-loglevel', 'error', '-stats', '-y') + $trim + @('-i', $src) + $trimOut + @(
              '-vf', $vf, '-an',
              '-c:v', 'libx264', '-preset', 'slow', '-crf', "$Crf", '-profile:v', 'high', '-pix_fmt', 'yuv420p',
              '-x264-params', 'aq-mode=3:vbv-maxrate=20000:vbv-bufsize=40000',
              '-f', 'h264', $out)
    $range = if ($from -gt 0 -or $to) { (" {0}s to {1}" -f (Fmt $from), $(if ($to) { (Fmt $to) + 's' } else { 'end' })) } else { '' }
    Write-Host "Converting with $($tools.Ffmpeg) (crf $Crf, $(if ($Fit) {'fit'} else {'fill'})$(if ($cropFilter) {', bars removed'}), 2240x1080 @ 30 fps$range) ..."
    & $tools.Ffmpeg @ffArgs
    if ($LASTEXITCODE -ne 0 -or -not (Test-Path $out)) { throw "ffmpeg failed (exit code $LASTEXITCODE)" }
    return $out
}

function Send-File([string]$file, [string]$name) {
    $size = (Get-Item $file).Length
    if ($size -le 0) { throw 'converted file is empty' }
    if ($size -gt [Pase]::MaxUploadBytes) { throw ("file is {0:N0} MB, limit 500 MB: use a higher -Crf" -f ($size / 1MB)) }

    $r = [Pase]::Exchange($link, [Pase]::TransferBegin($name, [uint32]$size), 800, 30000)
    Assert-Response $r 800 'TransferBegin'
    $st = [Pase]::TransferStatus($r, 800)
    if ($st -ne 0) { throw "TransferBegin refused: $(@('OK','not enough space on the display','file error','checksum failure')[$st])" }

    $fs = [IO.File]::OpenRead($file)
    try {
        $buf = New-Object byte[] ([Pase]::ChunkSize)
        $sent = 0L; $lastPct = -1
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $pingTimer = [Diagnostics.Stopwatch]::StartNew()
        while (($n = $fs.Read($buf, 0, $buf.Length)) -gt 0) {
            if ($pingTimer.ElapsedMilliseconds -ge 1500) {          # keep the display's watchdog fed
                [void]$link.Send([Pase]::Ping(), 2000)
                $pingTimer.Restart()
            }
            $r = [Pase]::Exchange($link, [Pase]::TransferChunk($buf, $n), 801, 30000)
            Assert-Response $r 801 ("chunk at {0:N0} MB" -f ($sent / 1MB))
            $st = [Pase]::TransferStatus($r, 801)
            if ($st -ne 0) { throw ("chunk at {0:N0} MB refused: status {1}" -f ($sent / 1MB), $st) }
            $sent += $n
            $pct = [int](100 * $sent / $size)
            if ($pct -ne $lastPct -and $pct % 5 -eq 0) {
                $rate = if ($sw.Elapsed.TotalSeconds -gt 0) { $sent / 1MB / $sw.Elapsed.TotalSeconds } else { 0 }
                Write-Host ("  {0,3}%  {1:N0}/{2:N0} MB  {3:N1} MB/s" -f $pct, ($sent / 1MB), ($size / 1MB), $rate)
                $lastPct = $pct
            }
        }
    } finally { $fs.Dispose() }

    $r = [Pase]::Exchange($link, [Pase]::TransferEnd(), 802, 60000)
    Assert-Response $r 802 'TransferEnd'
    $st = [Pase]::TransferStatus($r, 802)
    if ($st -ne 0) { throw "TransferEnd refused: status $st" }

    $entry = Get-Catalog | Where-Object Name -eq $name
    if (-not $entry) { throw "upload finished, but $name is not in the display's media list" }
    if ($entry.Bytes -ne $size) { throw "upload finished, but the display reports $($entry.Bytes) bytes instead of $size" }
    Write-Host ("Uploaded and verified: {0} ({1:N1} MB in {2:N0} s)" -f $name, ($size / 1MB), $sw.Elapsed.TotalSeconds)
}

function Select-Media([string]$name, [string]$loopName) {
    $cat = Get-Catalog
    if (-not ($cat | Where-Object Name -eq $name)) { throw "$name is not on the display (see -List)" }
    $cfg = Get-UserConfig
    $work = [Pb]::Sub($cfg, 3)
    if (-not $work) { throw 'the display has no work configuration yet; select a video once with KANALI' }
    $loopCode = if ($loopName) { $LoopCodes[$loopName] } else { [int](Get-UInt $work 2) }
    Save-ConfigBackup $cfg
    Write-UserConfig (New-UserConfig $cfg $name $loopCode)
    $check = [Pb]::Sub((Get-UserConfig), 3)
    if ((Leaf (Get-Str $check 3)) -ne $name -or [int](Get-UInt $check 2) -ne $loopCode) { throw 'configuration written, but the read-back does not match' }
    Write-Host "Now playing: $name (loop $($LoopNames[$loopCode]))"
}

# ---------------------------------------------------------------- session

$path = [Pase]::FindDevicePath()
if (-not $path) { throw 'Display (391A:1021) not found.' }
if (Get-Process KANALI, UDB, Screen -ErrorAction SilentlyContinue) { throw 'KANALI is running. Quit it completely (tray icon > Exit) and retry.' }

$converted = $null
if ($PSCmdlet.ParameterSetName -eq 'Upload') {
    if (-not (Test-Path $Upload)) { throw "File not found: $Upload" }
    $converted = if ([IO.Path]::GetExtension($Upload) -eq '.h264') { (Resolve-Path $Upload).Path } else { Convert-Media (Resolve-Path $Upload).Path }
    $mb = (Get-Item $converted).Length / 1MB
    Write-Host ("Ready to upload: {0:N1} MB" -f $mb)
}

$pause = New-Object Threading.Mutex($false, 'Local\PaseKeepPause')
$link = $null
try {
    # wait until PaseKeep has released the display (exclusive open fails with 32 while it holds it)
    $deadline = (Get-Date).AddSeconds(20)
    while (-not $link) {
        try { $link = New-Object PaseLink($path, $true) }
        catch {
            if ((Get-Date) -gt $deadline) { throw "Display is still in use by another program: $($_.Exception.InnerException.Message)" }
            Start-Sleep -Milliseconds 500
        }
    }
    $di = [Pase]::Bootstrap($link)
    if (-not $di) { throw "Session start failed ($($link.LastError))." }
    Write-Host "pase-tool $Version - $(Get-Str $di 4) firmware $(Get-Str $di 3), app $(Get-Str $di 5)"

    switch ($PSCmdlet.ParameterSetName) {
        'List' { Show-State }
        'Info' { Show-Info $di }
        'Upload' {
            $name = ('{0:yyyy-MM-dd_HH-mm-ss-fff}.mp4.h264_2240x1080' -f (Get-Date))    # KANALI's naming scheme
            Send-File $converted $name
            [pscustomobject]@{ DeviceName = $name; Source = $Upload; UploadedAt = (Get-Date -Format s) } |
                Export-Csv (Join-Path $dataDir 'uploads.csv') -Append -NoTypeInformation
            if ($Select) { Select-Media $name $Loop } else { Invoke-PlaylistRefresh 'new video added' }
            Show-State
        }
        'Play' { Select-Media $Play $Loop; Show-State }
        'Refresh' { Invoke-PlaylistRefresh 'requested'; Show-State }
        'Delete' {
            $entry = Get-Catalog | Where-Object Name -eq $Delete
            if (-not $entry) { throw "$Delete is not on the display (see -List)" }
            if ($entry.Kind -ne 'user' -or $entry.ReadOnly) { throw "$Delete is a built-in default and is not deleted" }
            if ((Get-References (Get-UserConfig)) -contains $Delete) { throw "$Delete is currently selected; select another video first (-Play <name>)" }
            $r = [Pase]::Exchange($link, [Pase]::FileRemoval($Delete), 600, 15000)
            Assert-Response $r 600 'FileRemoval'
            if (Get-Catalog | Where-Object Name -eq $Delete) { throw "the display acknowledged the deletion, but $Delete is still listed" }
            Write-Host "Deleted: $Delete"
            Invoke-PlaylistRefresh 'video deleted'
            Show-State
        }
        'Restore' {
            $bytes = [IO.File]::ReadAllBytes((Resolve-Path $RestoreConfig).Path)
            [void][Pb]::Fields($bytes)                       # throws if the file is not a protobuf message
            Save-ConfigBackup (Get-UserConfig)
            Write-UserConfig $bytes
            Write-Host "Restored playback configuration from $RestoreConfig"
            Show-State
        }
    }
}
finally {
    if ($link) { $link.Dispose() }
    $pause.Dispose()
    if ($converted -and -not $KeepConverted -and $converted -like "$env:TEMP\pase-*.h264") { Remove-Item $converted -ErrorAction SilentlyContinue }
    Write-Host 'Display released; PaseKeep takes over within a few seconds.'
}
