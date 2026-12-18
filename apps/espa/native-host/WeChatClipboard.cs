// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Forms;

// Keep the user's clipboard formats in memory while the verified editor handles Paste and Copy.
public sealed class WeChatClipboard : IDisposable {
    // Screenshot tools advertise the same 4K image as several uncompressed clipboard formats.
    const int MaxFormatBytes = 64 * 1024 * 1024;
    const int MaxSnapshotBytes = 256 * 1024 * 1024;
    [DllImport("user32")] static extern bool OpenClipboard(IntPtr owner);
    [DllImport("user32")] static extern bool CloseClipboard();
    [DllImport("user32")] static extern bool EmptyClipboard();
    [DllImport("user32")] static extern uint EnumClipboardFormats(uint format);
    [DllImport("user32")] static extern int CountClipboardFormats();
    [DllImport("user32")] static extern bool IsClipboardFormatAvailable(uint format);
    [DllImport("user32")] static extern IntPtr GetClipboardData(uint format);
    [DllImport("user32")] static extern IntPtr SetClipboardData(uint format, IntPtr data);
    [DllImport("user32")] static extern IntPtr GetClipboardOwner();
    [DllImport("user32")] static extern uint GetClipboardSequenceNumber();
    [DllImport("user32")] static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
    [DllImport("user32", CharSet=CharSet.Unicode)] static extern uint RegisterClipboardFormat(string name);
    [DllImport("kernel32")] static extern UIntPtr GlobalSize(IntPtr data);
    [DllImport("kernel32")] static extern IntPtr GlobalAlloc(uint flags, UIntPtr bytes);
    [DllImport("kernel32")] static extern IntPtr GlobalLock(IntPtr data);
    [DllImport("kernel32")] static extern bool GlobalUnlock(IntPtr data);
    [DllImport("kernel32")] static extern IntPtr GlobalFree(IntPtr data);
    [DllImport("user32")] static extern IntPtr CopyImage(IntPtr handle, uint type, int width, int height, uint flags);
    [DllImport("gdi32")] static extern bool DeleteObject(IntPtr handle);

    readonly Control owner = new Control();
    readonly List<KeyValuePair<uint,byte[]>> saved = new List<KeyValuePair<uint,byte[]>>();
    readonly uint targetPid;
    uint sequence;
    bool changed;
    IntPtr bitmap;

    public WeChatClipboard(IntPtr target) {
        GetWindowThreadProcessId(target, out targetPid);
        Lock();
        try {
            long bytes = 0;
            bool synthesizedBitmap = false;
            for (uint f = EnumClipboardFormats(0); f != 0; f = EnumClipboardFormats(f)) {
                if (f == 2) {
                    bitmap = CopyImage(GetClipboardData(f), 0, 0, 0, 0x2000);
                    if (bitmap == IntPtr.Zero) {
                        // Windows can regenerate CF_BITMAP from the saved DIB after the original owner exits.
                        if (!IsClipboardFormatAvailable(8) && !IsClipboardFormatAvailable(17))
                            throw new InvalidOperationException("无法备份剪贴板图片。");
                        synthesizedBitmap = true;
                    }
                    continue;
                }
                // GDI objects and owner-display formats cannot be restored from a byte buffer.
                if (!(f == 1 || f == 7 || f == 8 || f == 13 || f == 15 || f == 16 || f == 17 || f >= 0xc000))
                    throw new InvalidOperationException("剪贴板含特殊格式。请先保存其内容，再复制一段普通文字后重试。");
                IntPtr h = GetClipboardData(f);
                ulong size = GlobalSize(h).ToUInt64();
                if (size == 0 || size > MaxFormatBytes || (bytes += (long)size) > MaxSnapshotBytes)
                    throw new InvalidOperationException("当前剪贴板无法完整保留。请先保存其内容后重试。");
                IntPtr ptr = GlobalLock(h);
                if (ptr == IntPtr.Zero) throw new InvalidOperationException("无法备份剪贴板。");
                byte[] copy = new byte[(int)size];
                try { Marshal.Copy(ptr, copy, 0, copy.Length); } finally { GlobalUnlock(h); }
                saved.Add(new KeyValuePair<uint,byte[]>(f, copy));
            }
            if (saved.Count + (bitmap != IntPtr.Zero || synthesizedBitmap ? 1 : 0) != CountClipboardFormats())
                throw new InvalidOperationException("剪贴板格式已变化。");
            sequence = GetClipboardSequenceNumber();
        } catch { if (bitmap != IntPtr.Zero) DeleteObject(bitmap); owner.Dispose(); throw; }
        finally { CloseClipboard(); }
    }

    void Lock() {
        for (int i = 0; i < 20; i++) {
            if (OpenClipboard(owner.Handle)) return;
            Thread.Sleep(15);
        }
        throw new InvalidOperationException("剪贴板正忙。");
    }

    static void Put(uint format, byte[] bytes) {
        IntPtr data = GlobalAlloc(2, (UIntPtr)(uint)bytes.Length);
        try {
            IntPtr ptr = GlobalLock(data);
            if (ptr == IntPtr.Zero) throw new OutOfMemoryException();
            try { Marshal.Copy(bytes, 0, ptr, bytes.Length); } finally { GlobalUnlock(data); }
            if (SetClipboardData(format, data) == IntPtr.Zero) throw new InvalidOperationException("无法写入剪贴板。");
            data = IntPtr.Zero;
        } finally { if (data != IntPtr.Zero) GlobalFree(data); }
    }

    static string LineFeeds(string text) {
        return text.Replace("\r\n", "\n").Replace('\r', '\n');
    }

    public static bool SameText(string actual, string expected) {
        return actual != null && expected != null && String.Equals(LineFeeds(actual), LineFeeds(expected), StringComparison.Ordinal);
    }

    void StageData(uint format, byte[] data) {
        Lock();
        try {
            if (sequence != GetClipboardSequenceNumber() || !EmptyClipboard()) throw new InvalidOperationException("剪贴板已变化。");
            changed = true;
            Put(RegisterClipboardFormat("ExcludeClipboardContentFromMonitorProcessing"), new byte[4]);
            Put(format, data);
        } finally {
            CloseClipboard();
            if (GetClipboardOwner() == owner.Handle) sequence = GetClipboardSequenceNumber();
        }
    }

    public void Stage(string text) {
        StageData(13, Encoding.Unicode.GetBytes(LineFeeds(text).Replace("\n", "\r\n") + "\0"));
    }

    public void StageDib(byte[] dib) {
        StageData(8, dib);
    }

    public void StageFile(string path) {
        // CF_HDROP starts with a 20-byte DROPFILES header followed by a double-NUL-terminated UTF-16 list.
        var names = Encoding.Unicode.GetBytes(path + "\0\0");
        var drop = new byte[20 + names.Length];
        drop[0] = 20;
        drop[16] = 1;
        Buffer.BlockCopy(names, 0, drop, 20, names.Length);
        StageData(15, drop);
    }

    // Copy must publish a fresh value from this client's process, even if the staged text already matches.
    bool ReadCopy(Func<bool> compare) {
        for (int i = 0; i < 50; i++) {
            if (GetClipboardSequenceNumber() != sequence) {
                Lock();
                try {
                    uint pid;
                    GetWindowThreadProcessId(GetClipboardOwner(), out pid);
                    if (pid != targetPid) throw new InvalidOperationException("剪贴板由其他程序更新，已停止。");
                    changed = true;
                    sequence = GetClipboardSequenceNumber();
                    return compare();
                } finally { CloseClipboard(); }
            }
            Thread.Sleep(25);
        }
        return false;
    }

    static string CopiedText() {
        IntPtr h = GetClipboardData(13);
        IntPtr ptr = GlobalLock(h);
        if (ptr == IntPtr.Zero) return null;
        try { return Marshal.PtrToStringUni(ptr); } finally { GlobalUnlock(h); }
    }

    public bool MatchesCopy(string expected) { return ReadCopy(() => SameText(CopiedText(), expected)); }

    [DllImport("shell32", CharSet=CharSet.Unicode)] static extern uint DragQueryFile(IntPtr h, uint index, IntPtr name, uint length);

    public bool MatchesFile(string expectedPath) {
        return ReadCopy(delegate {
            IntPtr drop = GetClipboardData(15);
            if (drop == IntPtr.Zero || DragQueryFile(drop, UInt32.MaxValue, IntPtr.Zero, 0) != 1) return false;
            uint length = DragQueryFile(drop, 0, IntPtr.Zero, 0);
            if (length == 0 || length > 32767) return false;
            IntPtr buffer = Marshal.AllocHGlobal((int)(length + 1) * 2);
            try {
                if (DragQueryFile(drop, 0, buffer, length+1) != length) return false;
                string path = Marshal.PtrToStringUni(buffer);
                if (!Path.IsPathRooted(path) || path.StartsWith(@"\\") ||
                    !String.Equals(Path.GetFileName(path), Path.GetFileName(expectedPath), StringComparison.OrdinalIgnoreCase))
                    return false;
                if (String.Equals(path, expectedPath, StringComparison.OrdinalIgnoreCase)) return true;
                var actual = new FileInfo(path);
                if (!actual.Exists || actual.Length != new FileInfo(expectedPath).Length || actual.Length > 4194304 ||
                    (actual.Attributes & FileAttributes.ReparsePoint) != 0) return false;
                using (var a = File.OpenRead(path))
                using (var b = File.OpenRead(expectedPath))
                using (var hash = System.Security.Cryptography.SHA256.Create())
                    return Convert.ToBase64String(hash.ComputeHash(a)) == Convert.ToBase64String(hash.ComputeHash(b));
            } finally { Marshal.FreeHGlobal(buffer); }
        });
    }

    public bool MatchesPicture(Bitmap expected) {
        return ReadCopy(delegate {
            if (!String.IsNullOrEmpty(CopiedText())) return false;
            IntPtr files = GetClipboardData(15);
            if (files != IntPtr.Zero && DragQueryFile(files, UInt32.MaxValue, IntPtr.Zero, 0) != 1) return false;
            IntPtr png = GetClipboardData(RegisterClipboardFormat("image/png"));
            ulong size = GlobalSize(png).ToUInt64();
            if (size == 0 || size > MaxFormatBytes) return false;
            IntPtr ptr = GlobalLock(png);
            if (ptr == IntPtr.Zero) return false;
            var bytes = new byte[(int)size];
            try { Marshal.Copy(ptr, bytes, 0, bytes.Length); } finally { GlobalUnlock(png); }
            using (var stream = new MemoryStream(bytes))
            using (var actual = new Bitmap(stream)) {
                if (actual.Size != expected.Size) return false;
                var bounds = new Rectangle(Point.Empty, actual.Size);
                var a = actual.LockBits(bounds, ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
                try {
                    var b = expected.LockBits(bounds, ImageLockMode.ReadOnly, PixelFormat.Format24bppRgb);
                    try {
                        var x = new byte[actual.Width * 3]; var y = new byte[x.Length];
                        for (int row = 0; row < actual.Height; row++) {
                            Marshal.Copy(IntPtr.Add(a.Scan0, row*a.Stride), x, 0, x.Length);
                            Marshal.Copy(IntPtr.Add(b.Scan0, row*b.Stride), y, 0, y.Length);
                            for (int i=0; i<x.Length; i++) if (x[i] != y[i]) return false;
                        }
                    } finally { expected.UnlockBits(b); }
                } finally { actual.UnlockBits(a); }
            }
            return true;
        });
    }

    public void Dispose() {
        try {
            if (!changed) return;
            Lock();
            try {
                if (GetClipboardSequenceNumber() != sequence) return;
                if (!EmptyClipboard()) throw new InvalidOperationException("无法还原剪贴板。");
                foreach (var format in saved) Put(format.Key, format.Value);
                if (bitmap != IntPtr.Zero) {
                    if (SetClipboardData(2, bitmap) == IntPtr.Zero) throw new InvalidOperationException("无法还原剪贴板图片。");
                    bitmap = IntPtr.Zero;
                }
            } finally { CloseClipboard(); }
        } finally { if (bitmap != IntPtr.Zero) DeleteObject(bitmap); owner.Dispose(); saved.Clear(); }
    }
}
