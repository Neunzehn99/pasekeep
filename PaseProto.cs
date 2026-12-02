// SPDX-License-Identifier: GPL-3.0-or-later
// Copyright (C) 2026 Neunzehn99. See LICENSE and NOTICE.
// PaseProto.cs: shared protocol code for PaseKeep and pase-tool.
// TRYX Panorama SE (RK PASE, USB 391A:1021) over the Microsoft usbprint driver.
// Frames: "TRYX" + uint32 LE length + protobuf; field numbers from
// DXVSI/Tryx-Linux-GUI protocol/wire-v1/*.proto
// (GPL-3.0-or-later; releases up to 2.5.3 under MIT); field numbers only, no code from that project. C# 5 (inbox csc.exe / Add-Type).

using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using Microsoft.Win32;
using Microsoft.Win32.SafeHandles;

// Overlapped Win32 I/O on the usbprint interface. One read stays armed while writing
// (full duplex), which is what keeps the display's replies flowing.
public sealed class PaseLink : IDisposable {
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
    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr h);

    const int ERROR_IO_PENDING = 997;
    const int ReadSize = 65536;
    const int MaxPayload = 1024 * 1024;

    readonly SafeFileHandle h;
    readonly List<byte> buf = new List<byte>();
    readonly List<IntPtr> allocations = new List<IntPtr>();
    readonly List<IntPtr> events = new List<IntPtr>();
    IntPtr ovlR, bufR, evtR, ovlW, bufW, evtW;
    bool readPending;
    bool readPairAbandoned;
    public string LastError = "";
    public int ReadErrors;

    public int OpenError;

    public PaseLink(string path) : this(path, false) { }

    // exclusive: share mode 0, fails with Win32 error 32 while any other program (PaseKeep, KANALI)
    // still holds the device. Used by pase-tool so it never interleaves with another session.
    public PaseLink(string path, bool exclusive) {
        // GENERIC_READ|GENERIC_WRITE, OPEN_EXISTING, FILE_FLAG_OVERLAPPED
        h = CreateFile(path, 0xC0000000u, exclusive ? 0u : 3u, IntPtr.Zero, 3u, 0x40000000u, IntPtr.Zero);
        if (h.IsInvalid) {
            OpenError = Marshal.GetLastWin32Error();
            throw new IOException("open failed, Win32 error " + OpenError);
        }
        evtW = NewEvent(); ovlW = NewOverlapped(evtW); bufW = Alloc(MaxPayload + 8);
        NewReadPair();
    }

    IntPtr Alloc(int size) { IntPtr p = Marshal.AllocHGlobal(size); allocations.Add(p); return p; }
    IntPtr NewEvent() { IntPtr e = CreateEvent(IntPtr.Zero, true, false, IntPtr.Zero); events.Add(e); return e; }

    IntPtr NewOverlapped(IntPtr evt) {
        IntPtr o = Alloc(32);
        for (int i = 0; i < 32; i++) Marshal.WriteByte(o, i, 0);
        Marshal.WriteIntPtr(o, 24, evt);          // OVERLAPPED.hEvent (x64 layout)
        return o;
    }

    void NewReadPair() { evtR = NewEvent(); ovlR = NewOverlapped(evtR); bufR = Alloc(ReadSize); }

    static void ResetOverlapped(IntPtr o) {
        IntPtr evt = Marshal.ReadIntPtr(o, 24);
        for (int i = 0; i < 24; i++) Marshal.WriteByte(o, i, 0);
        Marshal.WriteIntPtr(o, 24, evt);
    }

    void Absorb(uint n) {
        if (n == 0) return;
        byte[] tmp = new byte[n];
        Marshal.Copy(bufR, tmp, 0, (int)n);
        buf.AddRange(tmp);
        if (buf.Count > 4 * (MaxPayload + 8)) buf.Clear();   // runaway guard
    }

    void ReadFailed(int err) {
        ReadErrors++;
        LastError = "read error " + err;
        Thread.Sleep(50);
    }

    void ArmRead() {
        if (readPending) return;
        ResetOverlapped(ovlR);
        if (ReadFile(h, bufR, ReadSize, IntPtr.Zero, ovlR)) {
            uint n;
            if (GetOverlappedResult(h, ovlR, out n, false)) Absorb(n);
            return;
        }
        int err = Marshal.GetLastWin32Error();
        if (err == ERROR_IO_PENDING) readPending = true; else ReadFailed(err);
    }

    void PollRead(int ms) {
        ArmRead();
        if (!readPending) return;
        if (WaitForSingleObject(evtR, (uint)Math.Max(0, ms)) != 0) return;
        uint n;
        readPending = false;
        if (GetOverlappedResult(h, ovlR, out n, false)) Absorb(n);
        else ReadFailed(Marshal.GetLastWin32Error());
    }

    public bool Send(byte[] payload, int timeoutMs) {
        if (payload.Length > MaxPayload) { LastError = "payload too large"; return false; }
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

    int IndexOfMagic() {
        for (int i = 0; i + 3 < buf.Count; i++)
            if (buf[i] == 'T' && buf[i + 1] == 'R' && buf[i + 2] == 'Y' && buf[i + 3] == 'X') return i;
        return -1;
    }

    byte[] TryTake() {
        int i = IndexOfMagic();
        if (i != 0 && buf.Count > 0) {
            // data before (or without) the TRYX magic: accept it if it parses as a response
            byte[] cand = (i < 0 ? buf : buf.GetRange(0, i)).ToArray();
            if (Pb.BodyField(cand) > 0) { buf.RemoveRange(0, cand.Length); return cand; }
            if (i < 0) { if (buf.Count > 3) buf.RemoveRange(0, buf.Count - 3); return null; }
            buf.RemoveRange(0, i);
        }
        if (i < 0 || buf.Count < 8) return null;
        int len = buf[4] | (buf[5] << 8) | (buf[6] << 16) | (buf[7] << 24);
        if (len < 0 || len > MaxPayload) { buf.RemoveRange(0, 4); return null; }
        if (buf.Count < 8 + len) return null;
        byte[] p = buf.GetRange(8, len).ToArray();
        buf.RemoveRange(0, 8 + len);
        return p;
    }

    public byte[] ReadFrame(int timeoutMs) {
        Stopwatch sw = Stopwatch.StartNew();
        while (true) {
            byte[] fr = TryTake();
            if (fr != null) return fr;
            int left = timeoutMs - (int)sw.ElapsedMilliseconds;
            if (left <= 0) return null;
            PollRead(left);
        }
    }

    public void Dispose() {
        if (readPending) {
            CancelIoEx(h, ovlR);
            if (WaitForSingleObject(evtR, 1000) != 0) readPairAbandoned = true;
            readPending = false;
        }
        try { h.Dispose(); } catch { }
        // If the driver never completed the cancelled read, the kernel may still write into the
        // read buffer: leak it rather than free memory that is in use. Everything else is freed.
        foreach (IntPtr p in allocations)
            if (!(readPairAbandoned && (p == bufR || p == ovlR))) Marshal.FreeHGlobal(p);
        foreach (IntPtr e in events)
            if (!(readPairAbandoned && e == evtR)) CloseHandle(e);
        allocations.Clear(); events.Clear();
    }
}

// Minimal protobuf reader.
public static class Pb {
    public static ulong Varint(byte[] b, ref int i) {
        ulong v = 0; int s = 0;
        while (i < b.Length) {
            byte x = b[i++];
            v |= (ulong)(x & 0x7F) << s;
            if ((x & 0x80) == 0) return v;
            s += 7;
            if (s > 63) break;
        }
        throw new FormatException("bad varint");
    }

    public static List<KeyValuePair<int, object>> Fields(byte[] b) {
        List<KeyValuePair<int, object>> r = new List<KeyValuePair<int, object>>();
        int i = 0;
        while (i < b.Length) {
            ulong key = Varint(b, ref i);
            int field = (int)(key >> 3), wt = (int)(key & 7);
            if (field == 0) throw new FormatException("field 0");
            if (wt == 0) r.Add(new KeyValuePair<int, object>(field, Varint(b, ref i)));
            else if (wt == 2) {
                int len = (int)Varint(b, ref i);
                if (len < 0 || i + len > b.Length) throw new FormatException("bad length");
                byte[] v = new byte[len];
                Array.Copy(b, i, v, 0, len);
                i += len;
                r.Add(new KeyValuePair<int, object>(field, v));
            }
            else if (wt == 5) { if (i + 4 > b.Length) throw new FormatException("short"); r.Add(new KeyValuePair<int, object>(field, BitConverter.ToUInt32(b, i))); i += 4; }
            else if (wt == 1) { if (i + 8 > b.Length) throw new FormatException("short"); r.Add(new KeyValuePair<int, object>(field, BitConverter.ToUInt64(b, i))); i += 8; }
            else throw new FormatException("wire type " + wt);
        }
        return r;
    }

    // Top-level body field of a Response (1 = header, 2 = error are skipped), or -1.
    public static int BodyField(byte[] resp) {
        try { foreach (KeyValuePair<int, object> f in Fields(resp)) if (f.Key != 1 && f.Key != 2) return f.Key; } catch { }
        return -1;
    }

    public static byte[] Sub(byte[] msg, int field) {
        try { foreach (KeyValuePair<int, object> f in Fields(msg)) if (f.Key == field) return f.Value as byte[]; } catch { }
        return null;
    }

    public static string Str(byte[] msg, int field) {
        byte[] v = msg == null ? null : Sub(msg, field);
        return v == null ? "?" : Encoding.UTF8.GetString(v);
    }
}


// Minimal protobuf writer.
public sealed class PbW {
    readonly List<byte> b = new List<byte>();

    public PbW Varint(ulong v) {
        while (v >= 0x80) { b.Add((byte)(v | 0x80)); v >>= 7; }
        b.Add((byte)v);
        return this;
    }

    public PbW Tag(int field, int wireType) { return Varint(((ulong)field << 3) | (uint)wireType); }
    public PbW UInt(int field, ulong v) { Tag(field, 0); return Varint(v); }
    public PbW Bytes(int field, byte[] v) { Tag(field, 2); Varint((ulong)v.Length); b.AddRange(v); return this; }
    public PbW Str(int field, string v) { return Bytes(field, Encoding.UTF8.GetBytes(v)); }
    public PbW Msg(int field, PbW m) { return Bytes(field, m.ToArray()); }
    public PbW Raw(byte[] v) { b.AddRange(v); return this; }
    public byte[] ToArray() { return b.ToArray(); }
}

// Request builders and response helpers (transport.proto / configuration.proto).
public static class Pase {
    public const string UsbPrintGuid = "{28d78fad-5a12-11d1-ae5b-0000f803a8c2}";
    public const int ChunkSize = 0x40000;                 // 256 KiB, as DXVSI/Tryx-Linux-GUI
    public const long MaxUploadBytes = 500L * 1024 * 1024;

    static ulong track = (ulong)(DateTime.UtcNow.Ticks % 100000) + 1000;

    public static PbW Header(bool tracked) {
        PbW h = new PbW().UInt(1, 1);
        if (tracked) h.UInt(2, ++track);
        return h;
    }

    static byte[] Req(bool tracked, int field, PbW body) {
        return new PbW().Msg(1, Header(tracked)).Msg(field, body).ToArray();
    }

    static PbW Query() { return new PbW().Str(1, "NA"); }

    public static byte[] DeviceInfoQuery()   { return new PbW().Msg(1, new PbW().UInt(1, 1)).Msg(100, Query()).ToArray(); }
    public static byte[] SysConfigQuery()    { return new PbW().Msg(1, new PbW().UInt(1, 1)).Msg(102, Query()).ToArray(); }
    public static byte[] DeviceAuthQuery()   { return new PbW().Msg(1, new PbW().UInt(1, 1)).Msg(101, new PbW().UInt(1, 1)).ToArray(); }
    public static byte[] Ping()              { return new PbW().Msg(1, new PbW()).Msg(10, new PbW().Bytes(1, Encoding.ASCII.GetBytes("hello?"))).ToArray(); }
    public static byte[] MediaCatalogQuery() { return Req(true, 103, Query()); }
    public static byte[] UserConfigQuery()   { return Req(true, 104, Query()); }
    // Read-only status queries (replies 506, 507, 510). Older firmware may answer with an error instead.
    public static byte[] CoolerConfigQuery()  { return Req(true, 106, Query()); }
    public static byte[] CoolerStatusQuery()  { return Req(true, 107, Query()); }
    public static byte[] StorageStatusQuery() { return Req(true, 110, Query()); }

    public static byte[] TransferBegin(string name, uint size) {
        return Req(true, 400, new PbW().Bytes(1, Encoding.UTF8.GetBytes(name)).UInt(2, size));
    }
    public static byte[] TransferChunk(byte[] data, int count) {
        byte[] d = data;
        if (count != data.Length) { d = new byte[count]; Array.Copy(data, d, count); }
        return Req(true, 401, new PbW().Bytes(1, d));
    }
    public static byte[] TransferEnd() {
        return Req(true, 402, new PbW().Bytes(1, Encoding.ASCII.GetBytes("media")));   // checksum 0 (omitted)
    }
    public static byte[] FileRemoval(string name) {
        return Req(true, 403, new PbW().Str(1, name).Str(2, "media"));
    }
    public static byte[] UserConfigWrite(byte[] userConfiguration) {
        return new PbW().Msg(1, Header(true)).Bytes(200, userConfiguration).ToArray();
    }

    // ProtocolError (Response field 2): returns null when absent or SUCCESS.
    public static string ErrorText(byte[] resp) {
        byte[] e = Pb.Sub(resp, 2);
        if (e == null || e.Length == 0) return null;
        ulong code = 0; string why = "";
        foreach (KeyValuePair<int, object> f in Pb.Fields(e)) {
            if (f.Key == 1 && f.Value is ulong) code = (ulong)f.Value;
            if (f.Key == 2 && f.Value is byte[]) why = Encoding.UTF8.GetString((byte[])f.Value);
        }
        if (code == 0) return null;
        return "device error " + code + (why.Length > 0 ? ": " + why : "");
    }

    // TransferStatus code from a 800/801/802 body: 0 OK, 1 no space, 2 file error, 3 checksum.
    public static int TransferStatus(byte[] resp, int field) {
        byte[] s = Pb.Sub(resp, field);
        if (s == null) return -1;
        foreach (KeyValuePair<int, object> f in Pb.Fields(s)) if (f.Key == 1 && f.Value is ulong) return (int)(ulong)f.Value;
        return 0;
    }

    public static string FindDevicePath() {
        using (RegistryKey root = Registry.LocalMachine.OpenSubKey(@"SYSTEM\CurrentControlSet\Control\DeviceClasses\" + UsbPrintGuid)) {
            if (root == null) return null;
            foreach (string name in root.GetSubKeyNames()) {
                if (name.IndexOf("VID_391A&PID_1021", StringComparison.OrdinalIgnoreCase) < 0) continue;
                using (RegistryKey ctl = root.OpenSubKey(name + @"\#\Control")) {
                    object linked = ctl == null ? null : ctl.GetValue("Linked");
                    if (linked is int && (int)linked == 0) continue;
                }
                return @"\\?\" + name.Substring(4);
            }
        }
        return null;
    }

    // Sends a request and waits for a response with the wanted body field. Other frames
    // (Pongs, queued replies) are skipped. Returns null on timeout or write failure.
    public static byte[] Exchange(PaseLink link, byte[] req, int want, int timeoutMs) {
        if (!link.Send(req, 15000)) return null;
        Stopwatch sw = Stopwatch.StartNew();
        while (sw.ElapsedMilliseconds < timeoutMs) {
            byte[] r = link.ReadFrame((int)(timeoutMs - sw.ElapsedMilliseconds));
            if (r == null) return null;
            int body = Pb.BodyField(r);
            if (body == want) return r;
            if (body == -1 && ErrorText(r) != null) return r;     // header + error only: caller reports it
        }
        return null;
    }

    // Session start as KANALI and DXVSI/Tryx-Linux-GUI do it. Returns DeviceInformation body or null.
    public static byte[] Bootstrap(PaseLink link) {
        byte[] info = null;
        Stopwatch boot = Stopwatch.StartNew();
        while (info == null && boot.ElapsedMilliseconds < 20000) {
            info = Exchange(link, DeviceInfoQuery(), 500, 3000);
            if (info == null) Thread.Sleep(1000);
        }
        if (info == null) return null;
        if (Exchange(link, SysConfigQuery(), 502, 3000) == null) return null;
        if (Exchange(link, DeviceAuthQuery(), 501, 3000) == null) return null;
        return Pb.Sub(info, 500);
    }
}
