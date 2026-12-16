using System.Runtime.InteropServices;

namespace Ostrzej.Native;

/// <summary>Minimalne wywołania COM przez tablicę metod (bez bibliotek zewnętrznych).</summary>
internal static unsafe class Com
{
    public static void* Slot(void* obj, int index) => (*(void***)obj)[index];

    public static void Check(int hr, string what)
    {
        if (hr < 0) throw new GpuException(what, hr);
    }

    public static void* Query(void* obj, Guid iid, string what)
    {
        void* result = TryQuery(obj, iid, out int hr);
        Check(hr, what);
        return result;
    }

    public static void* TryQuery(void* obj, Guid iid, out int hr)
    {
        void* result = null;
        hr = ((delegate* unmanaged[Stdcall]<void*, Guid*, void**, int>)Slot(obj, 0))(obj, &iid, &result);
        return hr < 0 ? null : result;
    }

    public static void Release(void* obj)
    {
        if (obj != null) ((delegate* unmanaged[Stdcall]<void*, uint>)Slot(obj, 2))(obj);
    }

    /// <summary>Zamyka obiekt WinRT (IClosable.Close) i zwalnia go.</summary>
    public static void CloseAndRelease(void* obj)
    {
        if (obj == null) return;
        void* closable = TryQuery(obj, new Guid("30D5A829-7FA4-4026-83BB-D75BAE4EA99E"), out _);
        if (closable != null)
        {
            ((delegate* unmanaged[Stdcall]<void*, int>)Slot(closable, 6))(closable);
            Release(closable);
        }
        Release(obj);
    }
}

internal sealed class GpuException(string what, int hr)
    : Exception($"{what}: 0x{hr:X8} ({Marshal.GetExceptionForHR(hr)?.Message})")
{
    public int Code { get; } = hr;

    /// <summary>Sterownik został zrestartowany / karta usunięta — trzeba zbudować wszystko od nowa.</summary>
    public bool DeviceLost => Code is unchecked((int)0x887A0005) or unchecked((int)0x887A0006)
        or unchecked((int)0x887A0007) or unchecked((int)0x887A0020);
}
