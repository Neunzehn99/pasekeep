# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 Neunzehn99. See LICENSE and NOTICE.
<#
  install.ps1  -  build and install PaseKeep for the current user (run in a normal, NOT elevated PowerShell)

  - compiles PaseKeep.cs + PaseProto.cs with the .NET Framework compiler that ships with Windows
  - installs to %LOCALAPPDATA%\PaseKeep (exe, copy of the source, pase-tool.ps1)
  - autostart: shortcut in the user's Startup folder (no admin, no scheduled task)
  - optional -InstallCleanupScript: copies kanali-cleanup.ps1 to C:\Program Files\PaseKeep-Admin
    (one UAC prompt). That script runs elevated, so it must live where only administrators can
    change it, not in a folder your normal user can write to
  - starts PaseKeep and shows the first log lines

  The extracted folder is not needed afterwards and can be deleted.

  Re-run after changing PaseKeep.cs; it stops the running copy first.
  Usage:  powershell -ExecutionPolicy Bypass -File .\install.ps1
#>
param([switch]$NoStart, [switch]$InstallCleanupScript)
$ErrorActionPreference = 'Stop'

$id = [Security.Principal.WindowsIdentity]::GetCurrent()
if (([Security.Principal.WindowsPrincipal]$id).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    throw 'Run this in a normal (not elevated) PowerShell as the user who should run PaseKeep.'
}

$src  = Join-Path $PSScriptRoot 'PaseKeep.cs'
$proto = Join-Path $PSScriptRoot 'PaseProto.cs'
$tool  = Join-Path $PSScriptRoot 'pase-tool.ps1'
$cleanup = Join-Path $PSScriptRoot 'kanali-cleanup.ps1'
$adminDir = Join-Path $env:ProgramFiles 'PaseKeep-Admin'
$dest = Join-Path $env:LOCALAPPDATA 'PaseKeep'
$exe  = Join-Path $dest 'PaseKeep.exe'
$csc  = Join-Path $env:WINDIR 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
foreach ($f in $src, $proto, $tool, $cleanup) { if (-not (Test-Path $f)) { throw "$(Split-Path $f -Leaf) not found next to install.ps1" } }
if (-not (Test-Path $csc)) { throw "Compiler not found: $csc" }

New-Item -ItemType Directory -Force $dest | Out-Null
Get-Process PaseKeep -ErrorAction SilentlyContinue | Stop-Process -Force
Start-Sleep -Milliseconds 500

& $csc /nologo /target:winexe /platform:x64 /optimize+ "/out:$exe" $src $proto
if ($LASTEXITCODE -ne 0) { throw "Build failed (csc exit code $LASTEXITCODE)" }
Copy-Item $src, $proto, $tool $dest -Force

$lnk = Join-Path ([Environment]::GetFolderPath('Startup')) 'PaseKeep.lnk'
$shell = New-Object -ComObject WScript.Shell
$s = $shell.CreateShortcut($lnk)
$s.TargetPath = $exe
$s.WorkingDirectory = $dest
$s.Description = 'TRYX Panorama keepalive (replaces KANALI autostart)'
$s.Save()

if ($InstallCleanupScript) {
    # Elevated copy of the admin-only script. The command only copies one fixed file; the hash
    # check below confirms the copy matches the file in this folder.
    $target = Join-Path $adminDir 'kanali-cleanup.ps1'
    $copy = "New-Item -ItemType Directory -Force '$adminDir' | Out-Null; Copy-Item '$cleanup' '$target' -Force"
    'Copying kanali-cleanup.ps1 to Program Files: confirm the UAC prompt ...'
    $p = Start-Process powershell.exe -Verb RunAs -Wait -PassThru `
            -ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-Command', $copy
    if ($p.ExitCode -ne 0) { throw "Elevated copy failed (exit code $($p.ExitCode))" }
    if ((Get-FileHash $cleanup).Hash -ne (Get-FileHash $target).Hash) { throw 'Copy check failed for kanali-cleanup.ps1' }
}

"Installed : $exe"
"SHA-256   : $((Get-FileHash $exe -Algorithm SHA256).Hash)"
"Autostart : $lnk"
"Tool      : $(Join-Path $dest 'pase-tool.ps1')"
if ($InstallCleanupScript) {
    "Admin     : $(Join-Path $adminDir 'kanali-cleanup.ps1')"
    "  SHA-256 : $((Get-FileHash (Join-Path $adminDir 'kanali-cleanup.ps1') -Algorithm SHA256).Hash)  (compare with the repo copy)"
}

if (-not $NoStart) {
    if (Get-Process KANALI, UDB, Screen -ErrorAction SilentlyContinue) {
        'KANALI is running: PaseKeep will wait until it is closed.'
    }
    Start-Process $exe
    Start-Sleep -Seconds 8
    '--- log ---'
    Get-Content (Join-Path $dest 'pasekeep.log') -Tail 10
}
