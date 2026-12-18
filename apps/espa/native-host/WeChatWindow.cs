// SPDX-License-Identifier: PolyForm-Noncommercial-1.0.0
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;

public static class WeChatWindow {
    delegate bool Visit(IntPtr handle, IntPtr data);
    [DllImport("user32")] static extern bool EnumWindows(Visit callback, IntPtr data);
    [DllImport("user32")] static extern IntPtr GetWindow(IntPtr handle, uint command);
    [DllImport("user32")] static extern uint GetWindowThreadProcessId(IntPtr handle, out uint pid);
    [DllImport("user32", CharSet=CharSet.Unicode)] static extern int GetClassName(IntPtr handle, StringBuilder value, int size);
    [DllImport("user32", CharSet=CharSet.Unicode)] static extern int GetWindowText(IntPtr handle, StringBuilder value, int size);
    [DllImport("user32")] public static extern bool IsWindowVisible(IntPtr handle);
    [DllImport("user32")] public static extern bool IsIconic(IntPtr handle);
    [DllImport("user32")] static extern bool ShowWindowAsync(IntPtr handle, int command);
    [DllImport("user32")] static extern bool SetForegroundWindow(IntPtr handle);
    [DllImport("user32")] static extern IntPtr GetForegroundWindow();
    [DllImport("kernel32")] static extern uint GetCurrentThreadId();
    [DllImport("user32")] static extern bool AttachThreadInput(uint from, uint to, bool attach);
    [DllImport("user32")] static extern bool IsHungAppWindow(IntPtr handle);
    [DllImport("user32")] static extern bool SetWindowPos(IntPtr handle, IntPtr after, int x, int y, int w, int h, uint flags);

    public static IntPtr[] HiddenClients(uint processId) {
        var result = new List<IntPtr>();
        EnumWindows(delegate(IntPtr h, IntPtr unused) {
            uint pid;
            GetWindowThreadProcessId(h, out pid);
            if (pid != processId || IsWindowVisible(h) || GetWindow(h, 4) != IntPtr.Zero) return true;
            var name = new StringBuilder(128);
            GetClassName(h, name, name.Capacity);
            if (name.ToString() == "mmui::MainWindow" || name.ToString() == "mmui::LoginWindow") {
                result.Add(h);
            } else if (Regex.IsMatch(name.ToString(), @"^Qt\d+QWindowIcon$")) {
                var title = new StringBuilder(80);
                GetWindowText(h, title, title.Capacity);
                if (title.ToString() == "微信" || title.ToString() == "WeChat" || title.ToString() == "Weixin") result.Add(h);
            }
            return true;
        }, IntPtr.Zero);
        return result.ToArray();
    }

    public static IntPtr ReviewWindow(string id) {
        var matches = new List<IntPtr>();
        string marker = "[" + id + "]";
        EnumWindows(delegate(IntPtr h, IntPtr unused) {
            if (!IsWindowVisible(h)) return true;
            var title = new StringBuilder(512);
            GetWindowText(h, title, title.Capacity);
            if (!title.ToString().StartsWith("ESPA", StringComparison.Ordinal) ||
                !title.ToString().Contains(marker)) return true;
            uint pid;
            GetWindowThreadProcessId(h, out pid);
            try {
                using (var p = System.Diagnostics.Process.GetProcessById((int)pid)) {
                    if (Regex.IsMatch(p.ProcessName, "^(chrome|msedge|firefox|brave|vivaldi|codex)$", RegexOptions.IgnoreCase))
                        matches.Add(h);
                }
            } catch (ArgumentException) { }
            return true;
        }, IntPtr.Zero);
        return matches.Count == 1 ? matches[0] : IntPtr.Zero;
    }

    public static bool ForegroundReview(string id) {
        IntPtr h = ReviewWindow(id);
        return h != IntPtr.Zero && GetForegroundWindow() == h;
    }

    public static bool Present(IntPtr handle) {
        if (IsIconic(handle)) ShowWindowAsync(handle, 9); // SW_RESTORE
        else if (!IsWindowVisible(handle)) ShowWindowAsync(handle, 5); // SW_SHOW
        for (int i = 0; i < 30 && (!IsWindowVisible(handle) || IsIconic(handle)); i++) Thread.Sleep(50);
        if (!IsWindowVisible(handle) || IsIconic(handle)) return false;
        SetForegroundWindow(handle);
        if (GetForegroundWindow() != handle) {
            IntPtr previous = GetForegroundWindow();
            uint pid;
            uint foreground = GetWindowThreadProcessId(previous, out pid);
            uint current = GetCurrentThreadId();
            // The approval UI and the helper run on separate input queues on the same desktop.
            if (foreground != 0 && foreground != current && !IsHungAppWindow(previous) && !IsHungAppWindow(handle) &&
                AttachThreadInput(current, foreground, true)) {
                try { SetForegroundWindow(handle); }
                finally { AttachThreadInput(current, foreground, false); }
            }
        }
        // An acknowledged foreground change can still leave Chrome above the Qt search field.
        if (!SetWindowPos(handle, IntPtr.Zero, 0, 0, 0, 0, 0x4003)) return false; // HWND_TOP, async, keep size and position
        for (int i = 0; i < 20; i++) {
            Thread.Sleep(50);
            if (GetForegroundWindow() == handle) return true;
        }
        return false;
    }

    public static void ReturnTo(IntPtr handle, IntPtr previous, bool hidden, bool minimized) {
        if (GetForegroundWindow() != handle) return;
        if (hidden) ShowWindowAsync(handle, 0);
        else if (minimized) ShowWindowAsync(handle, 7); // SW_SHOWMINNOACTIVE
        if (previous != IntPtr.Zero && previous != handle && IsWindowVisible(previous) && !IsIconic(previous)) {
            Present(previous);
        }
    }
}
