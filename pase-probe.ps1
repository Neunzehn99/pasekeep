# SPDX-License-Identifier: GPL-3.0-or-later
# Copyright (C) 2026 Neunzehn99. See LICENSE and NOTICE.
<#
  pase-probe.ps1  -  diagnostic keepalive run for TRYX Panorama SE (RK PASE, USB 391A:1021) test without KANALI

  Runs as a normal user. No admin, no driver change, no network.
  Talks to the display through the Microsoft usbprint driver.

  What it does:
    1. Session start: DeviceInfo, SystemConfiguration, DeviceAuth query
       (same handshake as KANALI and DXVSI/Tryx-Linux-GUI)
    2. Keepalive: Ping every 2 s, one diagnostic line per ping (raw USB IN reads,
       errors, unframed data), so the moment the screen goes dark can be matched

  v3: raw overlapped Win32 I/O instead of .NET FileStream.
    -Mode Half   : cancel the pending read before each write (default)
    -Mode Duplex : keep one read armed while writing (like libusb on Linux)

  Writes nothing to the display's storage or configuration.
  Protocol: DXVSI/Tryx-Linux-GUI (GPL-3.0-or-later; releases up to 2.5.3 under MIT), protocol/wire-v1/*.proto

  Usage (KANALI must be closed):
    powershell -ExecutionPolicy Bypass -File .\pase-probe.ps1 -Minutes 2 -Mode Half
#>
param([int]$Minutes = 2, [ValidateSet('Half', 'Duplex')][string]$Mode = 'Half')
$ErrorActionPreference = 'Stop'

$cs = @"
using System;
using System.IO;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

public class PaseLink : IDisposable {
    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr sa,
                                            uint disposition, uint flags, IntPtr template);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool ReadFile(SafeFileHandle h, IntPtr buf, uint n, IntPtr read, IntPtr ovl);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool WriteFile(SafeFileHandle h, IntPtr buf, uint n, IntPtr written, IntPtr ovl);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool GetOverlappedResult(SafeFileHandle h, IntPtr ovl, out uint n, bool wait);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CancelIoEx(SafeFileHandle h, IntPtr ovl);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr CreateEvent(IntPtr sa, bool manualReset, bool initialState, IntPtr name);
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern uint WaitForSingleObject(IntPtr h, uint ms);

    const int ERROR_IO_PENDING = 997;
    const int ReadSize = 65536;

    SafeFileHandle h;
    List<byte> buf = new List<byte>();
    IntPtr ovlR, bufR, evtR, ovlW, bufW, evtW;
    bool readPending;
    public bool HalfDuplex = true;
    public int RawReads, RawBytes, ReadErrors, ZeroReads, Unframed, Cancels, CancelHangs;
    public string LastError = "";
    public Queue<string> Diag = new Queue<string>();

    static string Hex(List<byte> b, int max) {
        var sb = new StringBuilder();
        for (int i = 0; i < b.Count && i < max; i++) sb.Append(b[i].ToString("X2")).Append(' ');
        return sb.ToString().Trim();
    }

    static IntPtr NewOverlapped(IntPtr evt) {
        IntPtr o = Marshal.AllocHGlobal(32);
        for (int i = 0; i < 32; i++) Marshal.WriteByte(o, i, 0);
        Marshal.WriteIntPtr(o, 24, evt);          // OVERLAPPED.hEvent (x64 layout)
        return o;
    }

    static void ResetOverlapped(IntPtr o) {
        IntPtr evt = Marshal.ReadIntPtr(o, 24);
        for (int i = 0; i < 24; i++) Marshal.WriteByte(o, i, 0);
        Marshal.WriteIntPtr(o, 24, evt);
    }

    public PaseLink(string path) {
        if (IntPtr.Size != 8) throw new InvalidOperationException("64-bit PowerShell required");
        // GENERIC_READ|GENERIC_WRITE, share read/write, OPEN_EXISTING, FILE_FLAG_OVERLAPPED
        h = CreateFile(path, 0xC0000000u, 3u, IntPtr.Zero, 3u, 0x40000000u, IntPtr.Zero);
        if (h.IsInvalid) throw new IOException("Open failed, Win32 error " + Marshal.GetLastWin32Error());
        evtR = CreateEvent(IntPtr.Zero, true, false, IntPtr.Zero);
        evtW = CreateEvent(IntPtr.Zero, true, false, IntPtr.Zero);
        ovlR = NewOverlapped(evtR); ovlW = NewOverlapped(evtW);
        bufR = Marshal.AllocHGlobal(ReadSize); bufW = Marshal.AllocHGlobal(1024 * 1024 + 8);
    }

    void Absorb(uint n) {
        RawReads++; RawBytes += (int)n;
        if (n == 0) { ZeroReads++; return; }
        byte[] tmp = new byte[n];
        Marshal.Copy(bufR, tmp, 0, (int)n);
        buf.AddRange(tmp);
    }

    void ReadFailed(int err) {
        ReadErrors++;
        LastError = "read error " + err;
        Thread.Sleep(50);
    }

    // Arms a read if none is pending. Returns true if data was absorbed synchronously.
    void ArmRead() {
        if (readPending) return;
        ResetOverlapped(ovlR);
        if (ReadFile(h, bufR, ReadSize, IntPtr.Zero, ovlR)) {
            uint n; GetOverlappedResult(h, ovlR, out n, false); Absorb(n); return;
        }
        int err = Marshal.GetLastWin32Error();
        if (err == ERROR_IO_PENDING) readPending = true; else ReadFailed(err);
    }

    // Waits up to ms for the pending read to complete.
    void PollRead(int ms) {
        ArmRead();
        if (!readPending) return;
        if (WaitForSingleObject(evtR, (uint)Math.Max(0, ms)) != 0) return;   // still pending
        uint n;
        readPending = false;
        if (GetOverlappedResult(h, ovlR, out n, false)) Absorb(n);
        else ReadFailed(Marshal.GetLastWin32Error());
    }

    // Cancels a pending read (half-duplex mode). Keeps any data that arrived before the cancel.
    void CancelRead() {
        if (!readPending) return;
        Cancels++;
        CancelIoEx(h, ovlR);
        if (WaitForSingleObject(evtR, 1000) != 0) {
            // driver did not complete the cancel: abandon this OVERLAPPED/buffer pair
            CancelHangs++;
            Diag.Enqueue("read cancel did not complete within 1 s");
            evtR = CreateEvent(IntPtr.Zero, true, false, IntPtr.Zero);
            ovlR = NewOverlapped(evtR); bufR = Marshal.AllocHGlobal(ReadSize);
            readPending = false;
            return;
        }
        uint n;
        readPending = false;
        if (GetOverlappedResult(h, ovlR, out n, false)) Absorb(n);   // completed before the cancel
    }

    public bool Send(byte[] payload, int timeoutMs) {
        if (HalfDuplex) CancelRead();
        byte[] f = new byte[8 + payload.Length];
        Encoding.ASCII.GetBytes("TRYX").CopyTo(f, 0);
        BitConverter.GetBytes((uint)payload.Length).CopyTo(f, 4);
        payload.CopyTo(f, 8);
        Marshal.Copy(f, 0, bufW, f.Length);
        ResetOverlapped(ovlW);
        uint n;
        if (!WriteFile(h, bufW, (uint)f.Length, IntPtr.Zero, ovlW)) {
            int err = Marshal.GetLastWin32Error();
            if (err != ERROR_IO_PENDING) { LastError = "write error " + err; return false; }
            if (WaitForSingleObject(evtW, (uint)timeoutMs) != 0) {
                CancelIoEx(h, ovlW);
                WaitForSingleObject(evtW, 1000);
                LastError = "write timeout";
                return false;
            }
        }
        if (!GetOverlappedResult(h, ovlW, out n, false)) { LastError = "write error " + Marshal.GetLastWin32Error(); return false; }
        if (n != f.Length) { LastError = "short write " + n + "/" + f.Length; return false; }
        return true;
    }

    byte[] TryTake() {
        int i = IndexOfMagic();
        if (i != 0 && buf.Count > 0) {
            // data before (or without) the TRYX magic: try it as a raw protobuf response
            List<byte> raw = i < 0 ? buf : buf.GetRange(0, i);
            byte[] cand = raw.ToArray();
            Diag.Enqueue("unframed " + cand.Length + " bytes: " + Hex(raw, 48));
            if (BodyField(cand) > 0 || HasOnlyHeader(cand)) {
                Unframed++;
                buf.RemoveRange(0, cand.Length);
                return cand;
            }
            if (i < 0) { if (buf.Count > 3) buf.RemoveRange(0, buf.Count - 3); return null; }
            buf.RemoveRange(0, i);
        }
        if (i < 0) return null;
        if (buf.Count < 8) return null;
        int len = buf[4] | (buf[5] << 8) | (buf[6] << 16) | (buf[7] << 24);
        if (len < 0 || len > 1024 * 1024) { buf.RemoveRange(0, 4); return null; }
        if (buf.Count < 8 + len) return null;
        byte[] p = buf.GetRange(8, len).ToArray();
        buf.RemoveRange(0, 8 + len);
        return p;
    }

    int IndexOfMagic() {
        for (int i = 0; i + 3 < buf.Count; i++)
            if (buf[i] == 'T' && buf[i + 1] == 'R' && buf[i + 2] == 'Y' && buf[i + 3] == 'X') return i;
        return -1;
    }

    public byte[] ReadFrame(int timeoutMs) {
        var sw = System.Diagnostics.Stopwatch.StartNew();
        while (true) {
            byte[] fr = TryTake();
            if (fr != null) return fr;
            int left = timeoutMs - (int)sw.ElapsedMilliseconds;
            if (left <= 0) return null;
            PollRead(left);
        }
    }

    public void Dispose() {
        try { CancelRead(); } catch { }
        try { h.Dispose(); } catch { }
    }

    public static bool HasOnlyHeader(byte[] resp) {
        try { var f = Fields(resp); return f.Count > 0 && f.TrueForAll(x => x.Key == 1 || x.Key == 2); } catch { return false; }
    }

    // ---- minimal protobuf reader ----
    public static ulong Varint(byte[] b, ref int i) {
        ulong v = 0; int s = 0;
        while (i < b.Length) { byte x = b[i++]; v |= (ulong)(x & 0x7F) << s; if ((x & 0x80) == 0) return v; s += 7; if (s > 63) break; }
        throw new FormatException("bad varint");
    }

    public static List<KeyValuePair<int, object>> Fields(byte[] b) {
        var r = new List<KeyValuePair<int, object>>();
        int i = 0;
        while (i < b.Length) {
            ulong key = Varint(b, ref i);
            int field = (int)(key >> 3), wt = (int)(key & 7);
            if (field == 0) throw new FormatException("field 0");
            if (wt == 0) r.Add(new KeyValuePair<int, object>(field, Varint(b, ref i)));
            else if (wt == 2) {
                int len = (int)Varint(b, ref i);
                if (len < 0 || i + len > b.Length) throw new FormatException("bad length");
                byte[] v = new byte[len]; Array.Copy(b, i, v, 0, len); i += len;
                r.Add(new KeyValuePair<int, object>(field, v));
            }
            else if (wt == 5) { if (i + 4 > b.Length) throw new FormatException("short"); r.Add(new KeyValuePair<int, object>(field, BitConverter.ToUInt32(b, i))); i += 4; }
            else if (wt == 1) { if (i + 8 > b.Length) throw new FormatException("short"); r.Add(new KeyValuePair<int, object>(field, BitConverter.ToUInt64(b, i))); i += 8; }
            else throw new FormatException("wire type " + wt);
        }
        return r;
    }

    static bool Printable(byte[] v) {
        if (v.Length == 0) return true;
        foreach (byte c in v) if (c < 0x20 || c > 0x7E) return false;
        return true;
    }

    public static string Dump(byte[] b, int depth, int skipField) {
        var sb = new StringBuilder();
        string pad = new string(' ', depth * 2);
        List<KeyValuePair<int, object>> fs;
        try { fs = Fields(b); } catch { return pad + "(not a message, " + b.Length + " bytes)\n"; }
        foreach (var f in fs) {
            if (f.Key == skipField) { sb.Append(pad + f.Key + ": (omitted)\n"); continue; }
            byte[] v = f.Value as byte[];
            if (v == null) { sb.Append(pad + f.Key + ": " + f.Value + "\n"); continue; }
            if (v.Length > 0 && depth < 5) {
                bool nested = false;
                try { var t = Fields(v); nested = t.Count > 0 && !Printable(v); } catch { }
                if (nested) { sb.Append(pad + f.Key + ":\n" + Dump(v, depth + 1, -1)); continue; }
            }
            if (Printable(v)) sb.Append(pad + f.Key + ": \"" + Encoding.ASCII.GetString(v) + "\"\n");
            else sb.Append(pad + f.Key + ": <" + v.Length + " bytes>\n");
        }
        return sb.ToString();
    }

    public static int BodyField(byte[] resp) {
        try { foreach (var f in Fields(resp)) if (f.Key != 1 && f.Key != 2) return f.Key; } catch { }
        return -1;
    }
}
"@
Add-Type -TypeDefinition $cs

# ---- locate the display ----
if (Get-Process KANALI, UDB, Screen -ErrorAction SilentlyContinue) { throw 'KANALI is running. Close it (tray > Exit) and retry.' }
$guid = '{28d78fad-5a12-11d1-ae5b-0000f803a8c2}'   # GUID_DEVINTERFACE_USBPRINT
$key = Get-ChildItem "HKLM:\SYSTEM\CurrentControlSet\Control\DeviceClasses\$guid" |
    Where-Object PSChildName -match 'VID_391A&PID_1021' | Select-Object -First 1
if (-not $key) { throw 'No usbprint interface for 391A:1021 found.' }
$path = $key.PSChildName -replace '^##\?#', '\\?\'
"Device: $path"

# ---- hand-encoded requests (field numbers from transport.proto) ----
function Bytes([string]$hex) { [byte[]]($hex -split ' ' | ForEach-Object { [Convert]::ToByte($_, 16) }) }
$track = 0
function Hdr { $script:track++; Bytes ("0A 04 08 01 10 {0:X2}" -f ($script:track % 128)) }   # header{version=1, track_id}
$q = Bytes '04 0A 02 4E 41'                                         # QueryToken{dummy="NA"}, length-prefixed
$reqDevInfo = (Bytes '0A 02 08 01') + (Bytes 'A2 06') + $q          # field 100
$reqSysCfg  = (Bytes '0A 02 08 01') + (Bytes 'B2 06') + $q          # field 102
$reqAuth    = Bytes '0A 02 08 01 AA 06 02 08 01'                    # field 101, key=1
$reqPing    = Bytes '0A 00 52 08 0A 06 68 65 6C 6C 6F 3F'           # header{}, ping{"hello?"}

$names = @{ 10='Pong'; 500='DeviceInformation'; 501='DeviceAuthentication'; 502='SystemConfiguration';
            503='MediaCatalog'; 504='UserConfiguration'; 600='Acknowledgement'; 987='AsynchronousEvent' }

# Returns the matching response payload, or $null. Diagnostics go to the host.
function Exchange($link, [byte[]]$req, [int]$want, [string]$label, [int]$timeoutMs = 3000) {
    if (-not $link.Send($req, 2000)) { Write-Host "  ${label}: write failed or timed out"; return $null }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    while ($sw.ElapsedMilliseconds -lt $timeoutMs) {
        $r = $link.ReadFrame([int]($timeoutMs - $sw.ElapsedMilliseconds))
        if (-not $r) { break }
        $b = [PaseLink]::BodyField($r)
        if ($b -eq $want) { return ,$r }
        Write-Host "  (${label}: skipped unrelated frame, body $b $($names[$b]))"
        if ($r.Length -gt 0) { Write-Host ([PaseLink]::Dump($r, 2, -1)) }
    }
    Write-Host "  ${label}: no matching response"
    return $null
}

$link = [PaseLink]::new($path)
$link.HalfDuplex = ($Mode -eq 'Half')
"Mode: $Mode"
try {
    "== 1. Session start =="
    $info = $null
    $deadline = [Diagnostics.Stopwatch]::StartNew()
    while (-not $info -and $deadline.ElapsedMilliseconds -lt 20000) {
        $info = Exchange $link $reqDevInfo 500 'DeviceInfo' 3000
        if (-not $info) { Start-Sleep -Milliseconds 1000 }
    }
    if (-not $info) { throw 'Display did not answer DeviceInfo within 20 s.' }
    "DeviceInformation:"; [PaseLink]::Dump($info, 1, -1)

    $sys = Exchange $link $reqSysCfg 502 'SystemConfiguration'
    if ($sys) { "SystemConfiguration:"; [PaseLink]::Dump($sys, 1, -1) }

    $auth = Exchange $link $reqAuth 501 'DeviceAuth'
    if ($auth) { "DeviceAuthentication: received (value not shown)" }

    "== 3. Keepalive for $Minutes min: one line per ping. Note the t= value when the screen goes black =="
    $end = (Get-Date).AddMinutes($Minutes)
    $start = Get-Date
    $pings = 0; $pongs = 0; $fails = 0
    while ((Get-Date) -lt $end) {
        $t0 = Get-Date
        $r0 = $link.RawReads; $b0 = $link.RawBytes; $e0 = $link.ReadErrors; $z0 = $link.ZeroReads
        $sw = [Diagnostics.Stopwatch]::StartNew()
        $ok = $link.Send($reqPing, 2000)
        $wms = $sw.ElapsedMilliseconds
        if ($ok) { $pings++ } else { $fails++ }
        $got = @()
        do {
            $r = $link.ReadFrame(200)
            if ($r) {
                $b = [PaseLink]::BodyField($r)
                if ($b -eq 10) { $pongs++; $got += 'pong' }
                elseif ($b -eq -1) { $got += 'header-only' }
                else { $got += "body $b $($names[$b]): " + ([PaseLink]::Dump($r, 0, 1).Trim() -replace '\s+', ' ') }
            }
        } while (((Get-Date) - $t0).TotalMilliseconds -lt 2000)
        while ($link.Diag.Count -gt 0) { "      " + $link.Diag.Dequeue() }
        $err = if ($link.ReadErrors -gt $e0) { " last-err='$($link.LastError)'" } else { '' }
        "t={0,4}s ping#{1,-3} write={2} ({3}ms) | IN reads={4} bytes={5} zero={6} err={7}{8} cancels={10} | {9}" -f `
            [int]((Get-Date) - $start).TotalSeconds, $pings, ($(if ($ok) {'ok'} else {'FAIL'})), $wms,
            ($link.RawReads - $r0), ($link.RawBytes - $b0), ($link.ZeroReads - $z0), ($link.ReadErrors - $e0), $err,
            ($(if ($got) { $got -join ', ' } else { '-' })), $link.Cancels
    }
    "Done: pings=$pings pongs=$pongs write-fails=$fails cancels=$($link.Cancels) cancel-hangs=$($link.CancelHangs) last-error=$($link.LastError)"
}
finally { $link.Dispose() }
