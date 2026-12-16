using System.Runtime.InteropServices;

namespace Ostrzej.Native;

/// <summary>Przechwytuje jedno okno przez Windows.Graphics.Capture (bez nakładki programu i bez kursora).</summary>
internal sealed unsafe class WindowCapture : IDisposable
{
    [StructLayout(LayoutKind.Sequential)]
    private struct SizeInt32 { public int W, H; }

    [DllImport("combase.dll")]
    private static extern int RoGetActivationFactory(nint className, Guid* iid, void** factory);

    [DllImport("combase.dll", CharSet = CharSet.Unicode)]
    private static extern int WindowsCreateString(string text, int length, out nint hstring);

    [DllImport("combase.dll")]
    private static extern int WindowsDeleteString(nint hstring);

    [DllImport("d3d11.dll")]
    private static extern int CreateDirect3D11DeviceFromDXGIDevice(void* dxgiDevice, void** graphicsDevice);

    private void* _device, _item, _pool, _session;
    public int W { get; }
    public int H { get; }

    private static void* Factory(string name, Guid iid)
    {
        Com.Check(WindowsCreateString(name, name.Length, out nint hs), "WindowsCreateString");
        void* f;
        int hr = RoGetActivationFactory(hs, &iid, &f);
        WindowsDeleteString(hs);
        Com.Check(hr, name);
        return f;
    }

    public WindowCapture(Gpu gpu, nint hwnd)
    {
        try
        {
            void* inspectable;
            Com.Check(CreateDirect3D11DeviceFromDXGIDevice(gpu.Dxgi, &inspectable), "CreateDirect3D11DeviceFromDXGIDevice");
            _device = Com.Query(inspectable, new Guid("A37624AB-8D5F-4650-9D3E-9EAE3D9BC670"), "IDirect3DDevice");
            Com.Release(inspectable);

            void* interop = Factory("Windows.Graphics.Capture.GraphicsCaptureItem", new Guid("3628E81B-3CAC-4C60-B7F4-23CE0E0C3356"));
            Guid itemIid = new("79c3f95b-31f7-4ec2-a464-632ef5d30760");
            void* item;
            int hr = ((delegate* unmanaged[Stdcall]<void*, nint, Guid*, void**, int>)Com.Slot(interop, 3))(interop, hwnd, &itemIid, &item);
            Com.Release(interop);
            Com.Check(hr, "Tego okna nie da się przechwycić");
            _item = item;

            SizeInt32 size;
            Com.Check(((delegate* unmanaged[Stdcall]<void*, SizeInt32*, int>)Com.Slot(_item, 7))(_item, &size), "get_Size");
            W = size.W; H = size.H;

            void* statics = Factory("Windows.Graphics.Capture.Direct3D11CaptureFramePool", new Guid("589b103f-6bbc-5df5-a991-02e28b3b66d5"));
            void* pool;
            hr = ((delegate* unmanaged[Stdcall]<void*, void*, int, int, SizeInt32, void**, int>)Com.Slot(statics, 6))
                (statics, _device, (int)Fmt.Bgra8, 2, size, &pool);
            Com.Release(statics);
            Com.Check(hr, "CreateFreeThreaded");
            _pool = pool;

            void* session;
            Com.Check(((delegate* unmanaged[Stdcall]<void*, void*, void**, int>)Com.Slot(_pool, 10))(_pool, _item, &session), "CreateCaptureSession");
            _session = session;

            SetFlag("2c39ae40-7d2e-5044-804e-8b6799d4cf9e", 0); // bez kursora — system rysuje go sam, nad nakładką
            SetFlag("f2cdd966-22ae-5ea1-9596-3a289344c3be", 0); // bez żółtej ramki

            // Domyślnie Windows oddaje najwyżej ok. 60 klatek/s; 4 ms wystarcza na filmy 120 Hz.
            void* s5 = Com.TryQuery(_session, new Guid("67c0ea62-1f85-5061-925a-239be0ac09cb"), out _);
            if (s5 != null)
            {
                ((delegate* unmanaged[Stdcall]<void*, long, int>)Com.Slot(s5, 7))(s5, 40_000);
                Com.Release(s5);
            }

            Com.Check(((delegate* unmanaged[Stdcall]<void*, int>)Com.Slot(_session, 6))(_session), "StartCapture");
        }
        catch { Dispose(); throw; }
    }

    private void SetFlag(string iid, byte value)
    {
        void* s = Com.TryQuery(_session, new Guid(iid), out _);
        if (s == null) return;
        ((delegate* unmanaged[Stdcall]<void*, byte, int>)Com.Slot(s, 7))(s, value);
        Com.Release(s);
    }

    /// <summary>Kopiuje najnowszą klatkę do <paramref name="target"/>. Zwraca false, gdy nic nowego nie ma.</summary>
    public bool TryGrab(Gpu gpu, Tex target, out bool sizeChanged)
    {
        sizeChanged = false;
        void* last = null;
        while (true)
        {
            void* f = null;
            if (((delegate* unmanaged[Stdcall]<void*, void**, int>)Com.Slot(_pool, 7))(_pool, &f) < 0 || f == null) break;
            Com.CloseAndRelease(last);
            last = f;
        }
        if (last == null) return false;

        SizeInt32 size;
        ((delegate* unmanaged[Stdcall]<void*, SizeInt32*, int>)Com.Slot(last, 8))(last, &size);
        bool ok = false;
        if (size.W != W || size.H != H) sizeChanged = true;
        else
        {
            void* surface, texture;
            if (((delegate* unmanaged[Stdcall]<void*, void**, int>)Com.Slot(last, 6))(last, &surface) >= 0)
            {
                void* access = Com.Query(surface, new Guid("A9B3D012-3DF2-4EE3-B8D1-8695F457D3C1"), "IDirect3DDxgiInterfaceAccess");
                Guid texIid = new("6f15aaf2-d208-4e89-9ab4-489535d34f9c");
                int hr = ((delegate* unmanaged[Stdcall]<void*, Guid*, void**, int>)Com.Slot(access, 3))(access, &texIid, &texture);
                Com.Release(access); Com.Release(surface);
                if (hr >= 0)
                {
                    gpu.CopyRegion(target, 0, 0, texture, 0, 0, Math.Min(W, target.W), Math.Min(H, target.H));
                    Com.Release(texture);
                    ok = true;
                }
            }
        }
        Com.CloseAndRelease(last);
        return ok;
    }

    public void Dispose()
    {
        Com.CloseAndRelease(_session); Com.CloseAndRelease(_pool);
        Com.Release(_item); Com.CloseAndRelease(_device);
        _session = _pool = _item = _device = null;
    }
}
