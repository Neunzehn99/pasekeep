# PaseKeep

Keep a **TRYX Panorama SE** AIO cooler display running on Windows **without KANALI**, and manage its videos yourself: no admin rights, no network access, no extra drivers.

> Not affiliated with or endorsed by TRYX. "TRYX", "Panorama" and "KANALI" are trademarks of their respective owners and are used here only to describe compatibility. Licensed under GPL-3.0-or-later, provided without warranty; see [LICENSE](LICENSE) and [NOTICE](NOTICE).

## Why

- **KANALI requires administrator rights.** If you use Windows with a standard (non-admin) account, KANALI either prompts for admin credentials at every start or does not start at all, and the display stays dark.
- **The display needs the PC.** It plays videos stored on the display itself, but only while the PC sends a keepalive about every 2 seconds. Without it the panel switches off.
- **Upload quality.** KANALI re-encodes every upload. `pase-tool` converts once with x264 at high quality, removes black bars baked into the source and writes the format the display stores natively.

## What you get

| Component | What it does |
|---|---|
| `PaseKeep.exe` | Small background program, started at logon from your Startup folder. Opens a session with the display and sends the keepalive. Reconnects after sleep, unplugging or errors. Steps aside while KANALI runs (for example for firmware updates) |
| `pase-tool.ps1` | List, upload, select and delete videos; show device details (`-Info`); trim (`-Start`/`-End`), remove built-in black bars (`-AutoCrop`, `-Crop`), fill or fit the panel; backs up the playback settings before every change |
| `kanali-cleanup.ps1` | Optional, elevated: removes the scheduled task, autostart entries and downloaded updaters that KANALI recreates whenever it runs as admin |
| `pase-probe.ps1` | Diagnostics: runs the handshake interactively and logs every keepalive |

Everything runs as your normal user. No network access, no listener, no kernel driver of its own: the display is reached through the Microsoft `usbprint` driver that Windows already uses for it.

## Supported hardware

| Device | USB ID | Status |
|---|---|---|
| Panorama SE (`RK PASE`) | `391A:1021` | **Tested**: firmware `v2.0.6.20260713`, app `v2.0.4.20260804`, panel 2240x1080 |
| Other Panorama models | `391A:1011`, `391A:1031`, ... | **Not tested.** The protocol is related, but PaseKeep only looks for `391A:1021` |

A firmware update can change the protocol. If something stops working after an update, please open an issue with the output of `pase-probe.ps1`.

## Requirements

- Windows 10 or 11, 64-bit, Windows PowerShell 5.1 (built in)
- The .NET Framework 4.x compiler that ships with Windows (`%WINDIR%\Microsoft.NET\Framework64\v4.0.30319\csc.exe`); `install.ps1` builds the exe from source with it
- For uploads: `ffmpeg.exe` and `ffprobe.exe` (any current build with `libx264`, e.g. from the builds linked on ffmpeg.org), on PATH or passed with `-Ffmpeg`

## Install

In a **normal (not elevated)** PowerShell, as the user who should run it:

```powershell
powershell -ExecutionPolicy Bypass -File .\install.ps1
```

This compiles `PaseKeep.exe`, installs it with the scripts to `%LOCALAPPDATA%\PaseKeep`, adds a shortcut to your Startup folder, starts it and shows the log. The extracted folder can be deleted afterwards.

Optional: `-InstallCleanupScript` also copies `kanali-cleanup.ps1` to `C:\Program Files\PaseKeep-Admin` (one UAC prompt). That script is meant to run elevated, so it should live where only administrators can change it.

**Disable KANALI's own autostart** (KANALI settings, or Task Manager > Startup apps). PaseKeep pauses while KANALI runs and takes over 60 seconds after KANALI exits.

```powershell
Get-Content $env:LOCALAPPDATA\PaseKeep\pasekeep.log -Tail 20          # status
powershell -ExecutionPolicy Bypass -File .\uninstall.ps1               # remove (-Purge: also logs and backups)
```

## Managing videos

```powershell
cd $env:LOCALAPPDATA\PaseKeep
powershell -ExecutionPolicy Bypass -File .\pase-tool.ps1 -List
powershell -ExecutionPolicy Bypass -File .\pase-tool.ps1 -Info
powershell -ExecutionPolicy Bypass -File .\pase-tool.ps1 -Upload C:\Videos\clip.mp4 -AutoCrop -Select
powershell -ExecutionPolicy Bypass -File .\pase-tool.ps1 -Upload C:\Videos\long.mp4 -Start 4:55 -End 5:30 -AutoCrop
powershell -ExecutionPolicy Bypass -File .\pase-tool.ps1 -Play <name> -Loop All
powershell -ExecutionPolicy Bypass -File .\pase-tool.ps1 -Delete <name>
powershell -ExecutionPolicy Bypass -File .\pase-tool.ps1 -Refresh
powershell -ExecutionPolicy Bypass -File .\pase-tool.ps1 -RestoreConfig $env:LOCALAPPDATA\PaseKeep\config-backup-<yyyyMMdd-HHmmss>.bin
```

| Option | Meaning |
|---|---|
| `-Start`, `-End` | Keep only this part of the source (seconds, `m:ss` or `h:mm:ss`). Trimmed in the same conversion step |
| `-AutoCrop` | Detect black bars baked into the source (sampled at 7 points, union of the picture areas) and remove them |
| `-Crop W:H:X:Y` | Remove bars by hand, e.g. `1920:816:0:132` |
| `-Fit` | Black bars instead of cropping when the picture does not match the panel's 2.07:1 shape (default: fill) |
| `-Crf 17` | x264 quality (lower = better and larger); raise it if a file exceeds the 500 MB upload limit |
| `-Select` | After uploading, make the new video the selected one |
| `-Loop All\|Single\|Random` | Playback mode with `-Play`. `All` plays every uploaded video in turn |

Tips:
- Use the **original download** as input, not an already re-encoded copy, so the video is compressed only once more.
- The panel is 2240x1080 (about 2.07:1), wider than 16:9. "Fill" scales a 16:9 source up and crops about 7% at top and bottom; `-Fit` keeps the full picture with black side bars.
- Video names on the display follow KANALI's scheme (`yyyy-MM-dd_HH-mm-ss-fff.mp4.h264_2240x1080`). `%LOCALAPPDATA%\PaseKeep\uploads.csv` maps them to your source files.
- **Settings backups:** before every change to the playback settings (`-Play`, `-Upload`, `-Delete`, `-Refresh`, `-RestoreConfig`), pase-tool saves the display's current settings (selected video, loop mode and the rest of the configuration block, about 200 bytes) as `%LOCALAPPDATA%\PaseKeep\config-backup-yyyyMMdd-HHmmss.bin` and prints the path. `-List` and `-Info` only read and create none. `-RestoreConfig <file>` writes such a file back, e.g. to undo a change; the current settings are backed up first, so a restore can be undone too. List them with `Get-ChildItem $env:LOCALAPPDATA\PaseKeep\config-backup-*.bin | Sort-Object LastWriteTime`. A restore does not check that the videos it references are still on the display: an older backup may select a deleted video, so check with `-List` first and prefer `-Play` for normal changes. Backups are not rotated; they are small, delete old ones by hand if you like. `uninstall.ps1 -Purge` removes them with the rest of the folder.
- `-Delete` refuses built-in videos and the video currently referenced in the playback settings.
- `-Info` (since 0.4.0) shows the display's firmware, app and OS version, serial number, chip ID, storage, pump and fan values and screen settings. It only reads and changes nothing. Pump and fan values are shown as the display reports them; their unit is not documented. A query the firmware does not support is shown as not available, and a value it leaves out as not reported (on the tested firmware v2.0.6: no storage status, empty cooler status).
- **Playlist refresh (since 0.3.1):** in loop mode `All` the display keeps the playlist it built when the playback settings last changed; after a delete it froze on the last frame at the end of the round (missing file), and an upload without `-Select` did not join the loop. Rewriting identical settings is ignored, so after `-Delete` and after `-Upload` without `-Select` the tool switches the selection to another video and back (with a single video: the loop mode). `-Refresh` does the same by hand, e.g. if the display ever freezes on a frame.

## Using KANALI alongside (firmware updates)

1. Start KANALI ("Run as administrator"). PaseKeep releases the display within a few seconds.
2. Update the firmware or do what you need, then quit KANALI completely (tray icon > Exit).
3. Optional, in an elevated PowerShell: `powershell -ExecutionPolicy Bypass -File "C:\Program Files\PaseKeep-Admin\kanali-cleanup.ps1"` (`-WhatIf` shows what it would remove).
4. PaseKeep takes over again 60 seconds after KANALI exits.

Note: in our testing, a KANALI update deleted the videos uploaded to the display, and KANALI's uninstaller announces that the device will be restored to default. Keep your source files.

## How it works

- The display enumerates as a USB printer-class device (`usbprint`). PaseKeep opens its device interface with overlapped Win32 I/O and keeps one read armed while writing; a .NET `FileStream` stalled reads and the panel switched off after about 2 seconds.
- Frames are `TRYX` + uint32 little-endian length + a protobuf message. Session start: DeviceInformation (100), SystemConfiguration (102) and DeviceAuthentication (101) queries, then Ping (10) about every 2 seconds.
- Uploads: `TransferBegin` (400), 256 KiB `TransferChunk`s (401) with a Ping every 1.5 seconds, `TransferEnd` (402), verified by name and size in the media catalog (103). Playback settings: read-modify-write of the user configuration (104/200); only the work section changes, everything else stays byte-identical.
- The display stores raw Annex B H.264 at 2240x1080 without timestamps and plays it at **30 fps**, so uploads are converted to 30 fps (a 24 fps stream would otherwise play 25% fast).
- `PaseKeep.exe` and `pase-tool.ps1` coordinate through the mutex `Local\PaseKeepPause`; `pase-tool` opens the device exclusively, so the two never talk to the display at the same time.

## Credits

The protocol knowledge (frame format, message and field numbers, upload sequence) comes from **[DXVSI/Tryx-Linux-GUI](https://github.com/DXVSI/Tryx-Linux-GUI)** (GPL-3.0-or-later; releases up to 2.5.3 under MIT), a Linux application with its own clean-room protobuf schemas. PaseKeep is an independent Windows implementation written from scratch: it uses only the protocol facts (message and field numbers, sequence), no source code from that project, and no code, firmware, media or other files from TRYX or KANALI.

## License

Copyright (C) 2026 Neunzehn99. GNU General Public License, version 3 or (at your option) any later version: see [LICENSE](LICENSE). Third-party and trademark notices: [NOTICE](NOTICE).
