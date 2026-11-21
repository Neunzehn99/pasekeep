# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 Neunzehn99. See LICENSE and NOTICE.
<#
  uninstall.ps1  -  stop PaseKeep and remove its autostart (run as the user who installed it)
  -Purge also deletes %LOCALAPPDATA%\PaseKeep (exe, source copy, logs, upload list, settings
  backups) and C:\Program Files\PaseKeep-Admin (kanali-cleanup.ps1, one UAC prompt).
#>
param([switch]$Purge)
$ErrorActionPreference = 'Stop'

Get-Process PaseKeep -ErrorAction SilentlyContinue | Stop-Process -Force
$lnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'PaseKeep.lnk'
if (Test-Path $lnk) { Remove-Item $lnk; "Removed autostart: $lnk" }
if ($Purge) {
    Start-Sleep -Milliseconds 500
    $dest = Join-Path $env:LOCALAPPDATA 'PaseKeep'
    if (Test-Path $dest) { Remove-Item $dest -Recurse; "Removed: $dest" }
    $adminDir = Join-Path $env:ProgramFiles 'PaseKeep-Admin'
    if (Test-Path $adminDir) {
        'Removing the admin script folder: confirm the UAC prompt ...'
        $p = Start-Process powershell.exe -Verb RunAs -Wait -PassThru `
                -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', "Remove-Item '$adminDir' -Recurse -Force"
        if ($p.ExitCode -ne 0 -or (Test-Path $adminDir)) { throw "Could not remove $adminDir" }
        "Removed: $adminDir"
    }
}
'PaseKeep stopped. The display goes dark until KANALI or PaseKeep runs again.'
