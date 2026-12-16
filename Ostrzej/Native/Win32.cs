using System.Runtime.InteropServices;
using System.Text;

namespace Ostrzej.Native;

[StructLayout(LayoutKind.Sequential)]
internal struct Rect
{
    public int Left, Top, Right, Bottom;
    public readonly int W => Right - Left;
    public readonly int H => Bottom - Top;
}

[StructLayout(LayoutKind.Sequential)]
internal struct Msg { public nint Hwnd; public uint Message; public nint W, L; public uint Time; public int X, Y; }

internal static unsafe class Win32
{
    [StructLayout(LayoutKind.Sequential)]
    public struct WndClass
    {
        public uint Size, Style; public nint Proc; public int ClsExtra, WndExtra;
        public nint Instance, Icon, Cursor, Background, Menu, Name, IconSm;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MonitorInfo { public int Size; public Rect Monitor, Work; public uint Flags; }

    [DllImport("user32.dll")] public static extern nint GetForegroundWindow();
    [DllImport("user32.dll")] public static extern nint GetAncestor(nint h, uint flags);
    [DllImport("user32.dll")] public static extern nint GetWindow(nint h, uint cmd);
    [DllImport("user32.dll")] public static extern bool IsWindow(nint h);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(nint h);
    [DllImport("user32.dll")] public static extern bool IsIconic(nint h);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(nint h, out Rect r);
    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")] public static extern nint GetWindowLong(nint h, int index);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(nint h, out uint pid);
    [DllImport("user32.dll")] public static extern nint MonitorFromWindow(nint h, uint flags);
    [DllImport("user32.dll", EntryPoint = "GetMonitorInfoW")] private static extern bool GetMonitorInfo(nint m, MonitorInfo* info);
    [DllImport("user32.dll", EntryPoint = "RegisterClassExW")] public static extern ushort RegisterClassEx(WndClass* wc);
    [DllImport("user32.dll", EntryPoint = "CreateWindowExW", CharSet = CharSet.Unicode)]
    public static extern nint CreateWindowEx(uint ex, string cls, string name, uint style, int x, int y, int w, int h, nint parent, nint menu, nint inst, nint param);
    [DllImport("user32.dll", EntryPoint = "DefWindowProcW")] public static extern nint DefWindowProc(nint h, uint m, nint w, nint l);
    [DllImport("user32.dll")] public static extern bool DestroyWindow(nint h);
    [DllImport("user32.dll")] public static extern bool ShowWindow(nint h, int cmd);
    [DllImport("user32.dll")] public static extern bool SetWindowPos(nint h, nint after, int x, int y, int w, int hh, uint flags);
    [DllImport("user32.dll")] public static extern bool SetLayeredWindowAttributes(nint h, uint key, byte alpha, uint flags);
    [DllImport("user32.dll", EntryPoint = "PeekMessageW")] public static extern bool PeekMessage(out Msg m, nint h, uint min, uint max, uint remove);
    [DllImport("user32.dll")] public static extern bool TranslateMessage(in Msg m);
    [DllImport("user32.dll", EntryPoint = "DispatchMessageW")] public static extern nint DispatchMessage(in Msg m);
    [DllImport("user32.dll")] public static extern uint MsgWaitForMultipleObjectsEx(uint count, nint* handles, uint ms, uint mask, uint flags);
    [DllImport("user32.dll", SetLastError = true)] public static extern bool RegisterHotKey(nint h, int id, uint mods, uint vk);
    [DllImport("user32.dll")] public static extern bool UnregisterHotKey(nint h, int id);
    [DllImport("kernel32.dll", EntryPoint = "GetModuleHandleW")] public static extern nint GetModuleHandle(nint name);
    [DllImport("kernel32.dll")] private static extern nint OpenProcess(uint access, bool inherit, uint pid);
    [DllImport("kernel32.dll")] private static extern bool CloseHandle(nint h);
    [DllImport("kernel32.dll", EntryPoint = "QueryFullProcessImageNameW", CharSet = CharSet.Unicode)]
    private static extern bool QueryFullProcessImageName(nint p, uint flags, StringBuilder name, ref int size);
    [DllImport("dwmapi.dll")] private static extern int DwmGetWindowAttribute(nint h, uint attr, void* value, uint size);
    [DllImport("dwmapi.dll")] public static extern int DwmSetWindowAttribute(nint h, uint attr, void* value, uint size);
    [DllImport("winmm.dll")] public static extern uint timeBeginPeriod(uint ms);
    [DllImport("winmm.dll")] public static extern uint timeEndPeriod(uint ms);
    [DllImport("combase.dll")] public static extern int RoInitialize(int type);
    [DllImport("user32.dll", EntryPoint = "FindWindowW", CharSet = CharSet.Unicode)] public static extern nint FindWindow(string? cls, string? name);

    private const int GwlStyle = -16, GwlExStyle = -20;
    private const long WsCaption = 0xC00000;

    public static Rect MonitorRect(nint hwnd)
    {
        var mi = new MonitorInfo { Size = sizeof(MonitorInfo) };
        GetMonitorInfo(MonitorFromWindow(hwnd, 2), &mi);
        return mi.Monitor;
    }

    private static bool IsCloaked(nint h)
    {
        int v = 0;
        return DwmGetWindowAttribute(h, 14, &v, 4) >= 0 && v != 0;
    }

    public static bool IsTopmost(nint h) => (GetWindowLong(h, GwlExStyle) & 0x8) != 0;

    /// <summary>Czy okno wypełnia cały monitor (film na pełnym ekranie, a nie zwykłe zmaksymalizowane okno).</summary>
    public static bool IsFullscreen(nint h)
    {
        if (h == 0 || !IsWindow(h) || !IsWindowVisible(h) || IsIconic(h) || IsCloaked(h)) return false;
        if (!GetWindowRect(h, out Rect r)) return false;
        Rect m = MonitorRect(h);
        if (r.Left != m.Left || r.Top != m.Top || r.Right != m.Right || r.Bottom != m.Bottom) return false;
        return (GetWindowLong(h, GwlStyle) & WsCaption) != WsCaption;
    }

    /// <summary>Nazwa programu bez „.exe”.</summary>
    public static string ProcessName(nint h)
    {
        GetWindowThreadProcessId(h, out uint pid);
        nint p = OpenProcess(0x1000, false, pid);
        if (p == 0) return "";
        var sb = new StringBuilder(1024);
        int n = sb.Capacity;
        bool ok = QueryFullProcessImageName(p, 0, sb, ref n);
        CloseHandle(p);
        return ok ? System.IO.Path.GetFileNameWithoutExtension(sb.ToString()) : "";
    }
}
