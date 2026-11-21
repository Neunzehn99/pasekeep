# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 Neunzehn99. See LICENSE and NOTICE.
<#
  kanali-cleanup.ps1  -  remove what an elevated KANALI run leaves behind (run in an ELEVATED PowerShell)

  KANALI requires admin and on every elevated start recreates:
    - scheduled task KANALIRunTask (and older StartKANALI_admin)
    - a Run entry "KANALI" in the profile it ran under (your user and/or the admin account used for UAC)
    - downloaded updaters %APPDATA%\kanali\*.exe
  This script removes them, keeps the KANALI inbound firewall rules disabled,
  and prints the resulting state. PaseKeep keeps the display alive instead.

  Run after quitting KANALI completely (tray icon > Exit):
    powershell -ExecutionPolicy Bypass -File .\kanali-cleanup.ps1
  -WhatIf shows what would be removed without changing anything.
#>
param([switch]$WhatIf)
$ErrorActionPreference = 'Stop'

$id = [Security.Principal.WindowsIdentity]::GetCurrent()
if (-not ([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this in an elevated PowerShell (Run as administrator).'
}
if (Get-Process KANALI, UDB, Screen -ErrorAction SilentlyContinue) {
    throw 'KANALI is still running. Quit it completely (tray icon > Exit) and retry.'
}
$mode = if ($WhatIf) { 'would remove' } else { 'removed' }

# 1. Scheduled tasks
foreach ($t in Get-ScheduledTask | Where-Object { $_.TaskName -match 'kanali' }) {
    if (-not $WhatIf) { Unregister-ScheduledTask -TaskName $t.TaskName -TaskPath $t.TaskPath -Confirm:$false }
    "task      $mode $($t.TaskPath)$($t.TaskName) (user $($t.Principal.UserId))"
}

# 2. Run entries in every local user profile (loaded hives directly, others loaded temporarily)
$runPath = 'Software\Microsoft\Windows\CurrentVersion\Run'
$profiles = Get-ChildItem 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\ProfileList' |
    Where-Object { $_.PSChildName -match '^S-1-5-21-\d+-\d+-\d+-\d+$' }
foreach ($p in $profiles) {
    $sid = $p.PSChildName
    $profileDir = (Get-ItemProperty $p.PSPath).ProfileImagePath
    $user = Split-Path $profileDir -Leaf
    $hive = "Registry::HKEY_USERS\$sid"
    $tempName = $null
    if (-not (Test-Path $hive)) {
        $dat = Join-Path $profileDir 'NTUSER.DAT'
        if (-not (Test-Path $dat)) { continue }
        $tempName = "PaseKeepTmp_$($sid.Split('-')[-1])"
        $ErrorActionPreference = 'Continue'      # reg.exe writes to stderr on failure
        & reg.exe load "HKU\$tempName" $dat 2>&1 | Out-Null
        $ErrorActionPreference = 'Stop'
        if ($LASTEXITCODE -ne 0) { "run entry $user : profile hive in use or not loadable, check later"; continue }
        $hive = "Registry::HKEY_USERS\$tempName"
    }
    try {
        $key = Join-Path $hive $runPath
        $v = (Get-ItemProperty $key -ErrorAction SilentlyContinue).KANALI
        if ($v) {
            if (-not $WhatIf) { Remove-ItemProperty $key -Name KANALI }
            "run entry $mode $user : $v"
        }
    } finally {
        if ($tempName) {
            [GC]::Collect(); [GC]::WaitForPendingFinalizers()
            $ErrorActionPreference = 'Continue'
            & reg.exe unload "HKU\$tempName" 2>&1 | Out-Null
            $ErrorActionPreference = 'Stop'
            if ($LASTEXITCODE -ne 0) { "warning: could not unload temporary hive HKU\$tempName (reg unload it later)" }
        }
    }
}

# 3. Downloaded updaters (top level of %APPDATA%\kanali only, settings and logs stay)
foreach ($f in Get-ChildItem 'C:\Users\*\AppData\Roaming\kanali' -Filter *.exe -File -ErrorAction SilentlyContinue) {
    if (-not $WhatIf) { Remove-Item $f.FullName -Force }
    "updater   $mode $($f.FullName) (v$($f.VersionInfo.FileVersion))"
}

# 4. Firewall: KANALI inbound rules stay disabled
foreach ($r in Get-NetFirewallRule | Where-Object { $_.DisplayName -match 'kanali' -and $_.Enabled -eq 'True' }) {
    if (-not $WhatIf) { $r | Disable-NetFirewallRule }
    "firewall  $(if ($WhatIf) { 'would disable' } else { 'disabled' }) rule '$($r.DisplayName)' ($($r.Direction))"
}

# 5. Resulting state
''
'== State =='
$tasks = @(Get-ScheduledTask | Where-Object { $_.TaskName -match 'kanali' })
"scheduled tasks : $(if ($tasks) { ($tasks.TaskName -join ', ') } else { 'none' })"
foreach ($p in $profiles) {
    $sid = $p.PSChildName
    $user = Split-Path (Get-ItemProperty $p.PSPath).ProfileImagePath -Leaf
    $key = "Registry::HKEY_USERS\$sid\$runPath"
    if (Test-Path "Registry::HKEY_USERS\$sid") {
        "run entry $($user.PadRight(9)): $(if ((Get-ItemProperty $key -ErrorAction SilentlyContinue).KANALI) { 'PRESENT' } else { 'none' })"
    } else {
        "run entry $($user.PadRight(9)): profile not loaded (checked above if loadable)"
    }
}
$fw = @(Get-NetFirewallRule | Where-Object DisplayName -match 'kanali')
"firewall rules  : $(if ($fw) { ($fw | ForEach-Object { "$($_.DisplayName)=$($_.Enabled)" }) -join ', ' } else { 'none' })"
$pk = Get-Process PaseKeep -ErrorAction SilentlyContinue
"PaseKeep        : $(if ($pk) { "running (pid $($pk.Id -join ','))" } else { 'NOT running' })"
