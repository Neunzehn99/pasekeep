// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Neunzehn99. See LICENSE and NOTICE.
// PaseKeep: keepalive for the TRYX Panorama SE display (RK PASE, USB 391A:1021) without KANALI.
//
// Runs as the normal user, no admin, no network, no listener, no own driver.
// Talks to the display through the Microsoft usbprint driver (USB printer class).
// Protocol: "TRYX" + uint32 LE length + protobuf Request/Response, field numbers from
// DXVSI/Tryx-Linux-GUI protocol/wire-v1/transport.proto (GPL-3.0-or-later; releases up to 2.5.3 under MIT);
// field numbers only, no code from that project.
//
// Behaviour:
//   - session start: DeviceInfo, SystemConfiguration, DeviceAuth query
//   - Ping every 2 s; the display plays its stored media while Pings are answered
//   - reconnects on write failure, 5 missed Pongs, unplug or resume from sleep
//   - pauses while KANALI (KANALI.exe, UDB.exe, Screen.exe) runs, e.g. for firmware updates,
//     and waits 60 s after KANALI exits before taking over (KANALI restarts itself elevated)
//   - pauses while pase-tool holds the mutex Local\PaseKeepPause (uploads, deletes, config)
//   - log: %LOCALAPPDATA%\PaseKeep\pasekeep.log (rotates at 1 MB, one old copy)
//
// Build (inbox .NET Framework compiler, C# 5), shared protocol code in PaseProto.cs:
//   %WINDIR%\Microsoft.NET\Framework64\v4.0.30319\csc.exe /nologo /target:winexe /platform:x64 /optimize+ /out:PaseKeep.exe PaseKeep.cs PaseProto.cs

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;

static class Log {
    static string path;
    static readonly object gate = new object();

    public static string Dir {
        get {
            return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "PaseKeep");
        }
    }

    public static void Init() {
        Directory.CreateDirectory(Dir);
        path = Path.Combine(Dir, "pasekeep.log");
    }

    public static void W(string message) {
        lock (gate) {
            try {
                FileInfo fi = new FileInfo(path);
                if (fi.Exists && fi.Length > 1024 * 1024) {
                    string old = path + ".1";
                    if (File.Exists(old)) File.Delete(old);
                    File.Move(path, old);
                }
                File.AppendAllText(path, DateTime.Now.ToString("yyyy-MM-dd HH:mm:ss") + "  " + message + Environment.NewLine);
            } catch { }
        }
    }
}

static class Program {
    const string Version = "0.2.0";
    const int PingIntervalMs = 2000;
    const int MaxMissedPongs = 5;
    const string PauseMutexName = @"Local\PaseKeepPause";
    static readonly string[] Blockers = { "KANALI", "UDB", "Screen" };
    static readonly TimeSpan BlockerGrace = TimeSpan.FromSeconds(60);
    static DateTime lastBlockerSeenUtc = DateTime.MinValue;
    static readonly byte[] ReqPing = Pase.Ping();

    static string lastState = "";

    // Logs only when the state text changes, so waiting loops don't fill the log.
    static void State(string s) {
        if (s == lastState) return;
        lastState = s;
        Log.W(s);
    }

    [STAThread]
    static int Main(string[] args) {
        bool created;
        using (Mutex m = new Mutex(true, @"Local\PaseKeep", out created)) {
            if (!created) return 0;
            Log.Init();
            Log.W("PaseKeep " + Version + " started, pid " + Process.GetCurrentProcess().Id);
            while (true) {
                try { RunSession(); }
                catch (Exception ex) { State("error: " + ex.GetType().Name + ": " + ex.Message); }
                Thread.Sleep(5000);
            }
        }
    }

    static bool BlockerRunning() {
        foreach (string name in Blockers) {
            Process[] ps = Process.GetProcessesByName(name);
            bool any = ps.Length > 0;
            foreach (Process p in ps) p.Dispose();
            if (any) return true;
        }
        return false;
    }

    static bool PauseRequested() {
        Mutex m;
        if (Mutex.TryOpenExisting(PauseMutexName, out m)) { m.Dispose(); return true; }
        return false;
    }

    static void RunSession() {
        if (PauseRequested()) { State("paused for pase-tool"); return; }
        if (BlockerRunning()) {
            lastBlockerSeenUtc = DateTime.UtcNow;
            State("KANALI is running, paused");
            return;
        }
        if (DateTime.UtcNow - lastBlockerSeenUtc < BlockerGrace) {
            State("KANALI exited, waiting " + (int)BlockerGrace.TotalSeconds + " s before taking over");
            return;
        }

        string path = Pase.FindDevicePath();
        if (path == null) { State("display not found (391A:1021 usbprint interface), waiting"); return; }

        PaseLink link;
        try { link = new PaseLink(path); }
        catch (IOException ex) { State("cannot open display: " + ex.Message + ", waiting"); return; }

        using (link) {
            byte[] di = Pase.Bootstrap(link);
            if (di == null) { State("session start failed: no reply to DeviceInfo/SystemConfiguration/DeviceAuth (" + link.LastError + ")"); return; }
            State("session active: " + Pb.Str(di, 4) + " firmware " + Pb.Str(di, 3) + ", app " + Pb.Str(di, 5));

            int missed = 0;
            long pings = 0, pongs = 0;
            DateTime summaryDue = DateTime.Now.AddHours(6);
            while (true) {
                if (PauseRequested()) { State("pase-tool requested the display, releasing it"); return; }
                if (BlockerRunning()) {
                    lastBlockerSeenUtc = DateTime.UtcNow;
                    State("KANALI started, releasing the display");
                    return;
                }

                Stopwatch t = Stopwatch.StartNew();
                if (!link.Send(ReqPing, 2000)) { State("ping write failed (" + link.LastError + "), reconnecting"); return; }
                pings++;
                bool gotPong = false;
                while (t.ElapsedMilliseconds < PingIntervalMs) {
                    byte[] r = link.ReadFrame((int)(PingIntervalMs - t.ElapsedMilliseconds));
                    if (r == null) break;
                    if (Pb.BodyField(r) == 10) { gotPong = true; pongs++; }
                }
                if (gotPong) missed = 0;
                else if (++missed >= MaxMissedPongs) { State("no reply to " + MaxMissedPongs + " pings, reconnecting"); return; }

                if (DateTime.Now >= summaryDue) {
                    Log.W("alive: " + pings + " pings, " + pongs + " pongs in the last 6 h, read errors " + link.ReadErrors);
                    pings = 0; pongs = 0;
                    summaryDue = DateTime.Now.AddHours(6);
                }
                int rest = PingIntervalMs - (int)t.ElapsedMilliseconds;
                if (rest > 0) Thread.Sleep(rest);
            }
        }
    }
}
