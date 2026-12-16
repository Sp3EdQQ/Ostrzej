using System.IO;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;

namespace Ostrzej.Native;

internal enum Fmt : uint
{
    Rgba16F = 10,   // DXGI_FORMAT_R16G16B16A16_FLOAT
    Rgba8 = 28,     // DXGI_FORMAT_R8G8B8A8_UNORM
    R16F = 54,      // DXGI_FORMAT_R16_FLOAT
    Bgra8 = 87,     // DXGI_FORMAT_B8G8R8A8_UNORM
}

[Flags]
internal enum Bind : uint { None = 0, Srv = 0x8, Rtv = 0x20, Uav = 0x80 }

[StructLayout(LayoutKind.Sequential)]
internal struct TexDesc
{
    public uint Width, Height, MipLevels, ArraySize, Format, SampleCount, SampleQuality, Usage, BindFlags, CpuAccess, Misc;
}

[StructLayout(LayoutKind.Sequential)]
internal struct BufDesc { public uint ByteWidth, Usage, BindFlags, CpuAccess, Misc, Stride; }

[StructLayout(LayoutKind.Sequential)]
internal unsafe struct SubData { public void* Data; public uint Pitch, SlicePitch; }

[StructLayout(LayoutKind.Sequential)]
internal unsafe struct Mapped { public void* Data; public uint RowPitch, DepthPitch; }

[StructLayout(LayoutKind.Sequential)]
internal struct SamplerDesc
{
    public uint Filter, U, V, W;
    public float LodBias;
    public uint MaxAniso, Compare;
    public float B0, B1, B2, B3, MinLod, MaxLod;
}

[StructLayout(LayoutKind.Sequential)]
internal struct Viewport { public float X, Y, W, H, MinZ, MaxZ; }

[StructLayout(LayoutKind.Sequential)]
internal struct Box { public uint Left, Top, Front, Right, Bottom, Back; }

/// <summary>Tekstura na GPU razem z potrzebnymi widokami.</summary>
internal sealed unsafe class Tex : IDisposable
{
    public void* Ptr, Srv, Uav, Rtv;
    public int W, H;
    public Fmt Format;

    public void Dispose()
    {
        Com.Release(Srv); Com.Release(Uav); Com.Release(Rtv); Com.Release(Ptr);
        Srv = Uav = Rtv = Ptr = null;
    }
}

/// <summary>Bufor (stałe albo tablica wag) z opcjonalnym widokiem do odczytu.</summary>
internal sealed unsafe class Buf : IDisposable
{
    public void* Ptr, Srv;
    public void Dispose() { Com.Release(Srv); Com.Release(Ptr); Srv = Ptr = null; }
}

/// <summary>Urządzenie Direct3D 11 i jego kontekst.</summary>
internal sealed unsafe class Gpu : IDisposable
{
    public void* Dev, Ctx, Dxgi;
    public string AdapterName = "?";
    public bool IsNvidia;

    private void* _pointSampler, _linearSampler;
    private readonly Dictionary<string, nint> _shaders = [];
    private static readonly string CacheDir = Path.Combine(AppContext.BaseDirectory, "cache");

    [DllImport("d3d11.dll")]
    private static extern int D3D11CreateDevice(void* adapter, int driverType, void* software, uint flags,
        uint* levels, uint levelCount, uint sdk, void** device, uint* level, void** context);

    [DllImport("d3dcompiler_47.dll")]
    private static extern int D3DCompile(byte* src, nuint len, byte* name, void* defines, void* include,
        byte* entry, byte* target, uint flags1, uint flags2, void** code, void** errors);

    public Gpu()
    {
        const uint bgra = 0x20, video = 0x800;
        uint* levels = stackalloc uint[] { 0xb100, 0xb000 };
        void* dev, ctx; uint got;
        int hr = D3D11CreateDevice(null, 1, null, bgra | video, levels, 2, 7, &dev, &got, &ctx);
        if (hr < 0) hr = D3D11CreateDevice(null, 1, null, bgra, levels, 2, 7, &dev, &got, &ctx);
        Com.Check(hr, "Nie udało się uruchomić Direct3D 11");
        Dev = dev; Ctx = ctx;

        // Sterownik ma pozwalać na użycie urządzenia także z wątku przechwytywania.
        void* mt = Com.TryQuery(Ctx, new Guid("9B7E4E00-342C-4106-A19F-4F2704F689F0"), out _);
        if (mt != null)
        {
            ((delegate* unmanaged[Stdcall]<void*, int, int>)Com.Slot(mt, 5))(mt, 1);
            Com.Release(mt);
        }

        Dxgi = Com.Query(Dev, new Guid("77db970f-6276-48ba-ba28-070143b4392c"), "IDXGIDevice1");
        ((delegate* unmanaged[Stdcall]<void*, uint, int>)Com.Slot(Dxgi, 12))(Dxgi, 1); // SetMaximumFrameLatency(1)

        void* adapter;
        Com.Check(((delegate* unmanaged[Stdcall]<void*, void**, int>)Com.Slot(Dxgi, 7))(Dxgi, &adapter), "GetAdapter");
        byte* desc = stackalloc byte[512];
        if (((delegate* unmanaged[Stdcall]<void*, byte*, int>)Com.Slot(adapter, 8))(adapter, desc) >= 0)
        {
            AdapterName = new string((char*)desc).Trim();
            IsNvidia = *(uint*)(desc + 256) == 0x10DE;
        }
        Com.Release(adapter);

        _pointSampler = CreateSampler(0x0);
        _linearSampler = CreateSampler(0x15);
    }

    private void* CreateSampler(uint filter)
    {
        var d = new SamplerDesc { Filter = filter, U = 3, V = 3, W = 3, MaxAniso = 1, Compare = 1, MaxLod = float.MaxValue };
        void* s;
        Com.Check(((delegate* unmanaged[Stdcall]<void*, SamplerDesc*, void**, int>)Com.Slot(Dev, 23))(Dev, &d, &s), "CreateSamplerState");
        return s;
    }

    // ---------------------------------------------------------------- zasoby

    public Tex CreateTex(int w, int h, Fmt fmt, Bind bind, bool staging = false, byte[]? pixels = null, int pitch = 0)
    {
        var d = new TexDesc
        {
            Width = (uint)w, Height = (uint)h, MipLevels = 1, ArraySize = 1, Format = (uint)fmt, SampleCount = 1,
            Usage = staging ? 3u : 0u, BindFlags = staging ? 0u : (uint)bind, CpuAccess = staging ? 0x20000u : 0u,
        };
        void* p;
        fixed (byte* px = pixels)
        {
            var sd = new SubData { Data = px, Pitch = (uint)pitch };
            Com.Check(((delegate* unmanaged[Stdcall]<void*, TexDesc*, SubData*, void**, int>)Com.Slot(Dev, 5))(Dev, &d, px == null ? null : &sd, &p),
                $"Brak pamięci karty na teksturę {w}×{h}");
        }
        return Wrap(p, w, h, fmt, staging ? Bind.None : bind);
    }

    /// <summary>Tekstura wideo NV12 oraz widoki jej płaszczyzn: jasności (R8) i koloru (R8G8, połowa rozdzielczości).</summary>
    public (Tex Frame, Tex Luma, Tex Chroma) CreateNv12(int w, int h)
    {
        const uint nv12 = 103, r8 = 61, rg8 = 49;
        var d = new TexDesc { Width = (uint)w, Height = (uint)h, MipLevels = 1, ArraySize = 1, Format = nv12, SampleCount = 1, BindFlags = (uint)Bind.Rtv };
        void* p;
        Com.Check(((delegate* unmanaged[Stdcall]<void*, TexDesc*, SubData*, void**, int>)Com.Slot(Dev, 5))(Dev, &d, null, &p), "Karta nie obsługuje tekstur NV12");
        var frame = new Tex { Ptr = p, W = w, H = h };
        return (frame, Plane(frame, r8, w, h), Plane(frame, rg8, w / 2, h / 2));
    }

    private Tex Plane(Tex frame, uint format, int w, int h)
    {
        uint* desc = stackalloc uint[5] { format, 4, 0, 0, 0 };
        void* v;
        Com.Check(((delegate* unmanaged[Stdcall]<void*, void*, uint*, void**, int>)Com.Slot(Dev, 9))(Dev, frame.Ptr, desc, &v), "Widok płaszczyzny NV12");
        return new Tex { Rtv = v, W = w, H = h };
    }

    public Tex Wrap(void* texture, int w, int h, Fmt fmt, Bind views)
    {
        var t = new Tex { Ptr = texture, W = w, H = h, Format = fmt };
        void* v;
        if (views.HasFlag(Bind.Srv)) { Com.Check(CreateView(7, texture, &v), "CreateShaderResourceView"); t.Srv = v; }
        if (views.HasFlag(Bind.Uav)) { Com.Check(CreateView(8, texture, &v), "CreateUnorderedAccessView"); t.Uav = v; }
        if (views.HasFlag(Bind.Rtv)) { Com.Check(CreateView(9, texture, &v), "CreateRenderTargetView"); t.Rtv = v; }
        return t;
    }

    private int CreateView(int slot, void* resource, void** view) =>
        ((delegate* unmanaged[Stdcall]<void*, void*, void*, void**, int>)Com.Slot(Dev, slot))(Dev, resource, null, view);

    public Buf CreateConstants(ReadOnlySpan<float> values)
    {
        int count = (values.Length + 3) / 4 * 4;
        float* data = stackalloc float[count];
        for (int i = 0; i < count; i++) data[i] = i < values.Length ? values[i] : 0;
        var d = new BufDesc { ByteWidth = (uint)count * 4, BindFlags = 0x4 };
        var sd = new SubData { Data = data };
        void* p;
        Com.Check(((delegate* unmanaged[Stdcall]<void*, BufDesc*, SubData*, void**, int>)Com.Slot(Dev, 3))(Dev, &d, &sd, &p), "CreateBuffer");
        return new Buf { Ptr = p };
    }

    public void UpdateConstants(Buf buffer, ReadOnlySpan<float> values)
    {
        fixed (float* v = values)
            ((delegate* unmanaged[Stdcall]<void*, void*, uint, void*, void*, uint, uint, void>)Com.Slot(Ctx, 48))(Ctx, buffer.Ptr, 0, null, v, 0, 0);
    }

    public Buf CreateTable(float[] values)
    {
        var d = new BufDesc { ByteWidth = (uint)values.Length * 4, BindFlags = 0x8, Misc = 0x40, Stride = 4 };
        void* p, v;
        fixed (float* data = values)
        {
            var sd = new SubData { Data = data };
            Com.Check(((delegate* unmanaged[Stdcall]<void*, BufDesc*, SubData*, void**, int>)Com.Slot(Dev, 3))(Dev, &d, &sd, &p), "CreateBuffer");
        }
        Com.Check(CreateView(7, p, &v), "CreateShaderResourceView");
        return new Buf { Ptr = p, Srv = v };
    }

    // ---------------------------------------------------------------- shadery

    /// <summary>Kompiluje HLSL. Wynik trafia na dysk, więc kolejny start programu jest natychmiastowy.</summary>
    public static byte[] Compile(string hlsl, string target)
    {
        string key = Convert.ToHexString(SHA256.HashData(Encoding.UTF8.GetBytes(target + hlsl)))[..32];
        string file = Path.Combine(CacheDir, key + ".cso");
        try { if (File.Exists(file)) return File.ReadAllBytes(file); } catch (IOException) { }

        byte[] src = Encoding.UTF8.GetBytes(hlsl);
        void* code = null, err = null;
        int hr;
        fixed (byte* s = src)
        fixed (byte* entry = "main\0"u8)
        fixed (byte* tgt = Encoding.ASCII.GetBytes(target + "\0"))
            hr = D3DCompile(s, (nuint)src.Length, null, null, null, entry, tgt, 1 << 15, 0, &code, &err);
        if (hr < 0)
        {
            string msg = err != null ? Encoding.UTF8.GetString(BlobBytes(err)) : "";
            Com.Release(err);
            throw new InvalidOperationException($"Błąd kompilacji shadera: {msg}");
        }
        Com.Release(err);
        byte[] result = BlobBytes(code);
        Com.Release(code);
        try
        {
            Directory.CreateDirectory(CacheDir);
            string tmp = file + "." + Environment.CurrentManagedThreadId + ".tmp";
            File.WriteAllBytes(tmp, result);
            File.Move(tmp, file, true);
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        return result;
    }

    private static byte[] BlobBytes(void* blob)
    {
        void* p = ((delegate* unmanaged[Stdcall]<void*, void*>)Com.Slot(blob, 3))(blob);
        nuint n = ((delegate* unmanaged[Stdcall]<void*, nuint>)Com.Slot(blob, 4))(blob);
        return new ReadOnlySpan<byte>(p, (int)n).ToArray();
    }

    /// <param name="stage">'c' = obliczeniowy, 'v' = wierzchołków, 'p' = pikseli.</param>
    public void* Shader(string hlsl, char stage)
    {
        string key = stage + hlsl;
        if (_shaders.TryGetValue(key, out nint cached)) return (void*)cached;
        byte[] code = Compile(hlsl, stage + "s_5_0");
        int slot = stage switch { 'c' => 18, 'v' => 12, _ => 15 };
        void* s;
        fixed (byte* c = code)
            Com.Check(((delegate* unmanaged[Stdcall]<void*, void*, nuint, void*, void**, int>)Com.Slot(Dev, slot))(Dev, c, (nuint)code.Length, null, &s), "CreateShader");
        _shaders[key] = (nint)s;
        return s;
    }

    // ---------------------------------------------------------------- polecenia

    public void Dispatch(void* shader, ReadOnlySpan<nint> srvs, void* uav, Buf constants, int w, int h)
    {
        void** views = stackalloc void*[32];
        for (int i = 0; i < srvs.Length; i++) views[i] = (void*)srvs[i];
        void** samplers = stackalloc void*[2] { _pointSampler, _linearSampler };
        void* cb = constants.Ptr;
        void* nul = null;

        ((delegate* unmanaged[Stdcall]<void*, void*, void**, uint, void>)Com.Slot(Ctx, 69))(Ctx, shader, null, 0);
        ((delegate* unmanaged[Stdcall]<void*, uint, uint, void**, void>)Com.Slot(Ctx, 67))(Ctx, 0, (uint)srvs.Length, views);
        ((delegate* unmanaged[Stdcall]<void*, uint, uint, void**, uint*, void>)Com.Slot(Ctx, 68))(Ctx, 0, 1, &uav, null);
        ((delegate* unmanaged[Stdcall]<void*, uint, uint, void**, void>)Com.Slot(Ctx, 70))(Ctx, 0, 2, samplers);
        ((delegate* unmanaged[Stdcall]<void*, uint, uint, void**, void>)Com.Slot(Ctx, 71))(Ctx, 0, 1, &cb);
        ((delegate* unmanaged[Stdcall]<void*, uint, uint, uint, void>)Com.Slot(Ctx, 41))(Ctx, (uint)(w + 7) / 8, (uint)(h + 7) / 8, 1);

        // Odpinamy zasoby, żeby wynik można było od razu czytać w następnym kroku.
        ((delegate* unmanaged[Stdcall]<void*, uint, uint, void**, uint*, void>)Com.Slot(Ctx, 68))(Ctx, 0, 1, &nul, null);
        for (int i = 0; i < srvs.Length; i++) views[i] = null;
        ((delegate* unmanaged[Stdcall]<void*, uint, uint, void**, void>)Com.Slot(Ctx, 67))(Ctx, 0, (uint)srvs.Length, views);
    }

    /// <summary>Rysuje pełny prostokąt shaderem pikseli.</summary>
    public void Draw(void* vs, void* ps, ReadOnlySpan<nint> srvs, Tex target, Buf constants)
    {
        void** views = stackalloc void*[8];
        for (int i = 0; i < srvs.Length; i++) views[i] = (void*)srvs[i];
        void** samplers = stackalloc void*[2] { _pointSampler, _linearSampler };
        void* cb = constants.Ptr, rtv = target.Rtv, nul = null;
        var vp = new Viewport { W = target.W, H = target.H, MaxZ = 1 };

        ((delegate* unmanaged[Stdcall]<void*, uint, void**, void*, void>)Com.Slot(Ctx, 33))(Ctx, 1, &rtv, null);
        ((delegate* unmanaged[Stdcall]<void*, uint, Viewport*, void>)Com.Slot(Ctx, 44))(Ctx, 1, &vp);
        ((delegate* unmanaged[Stdcall]<void*, void*, void>)Com.Slot(Ctx, 17))(Ctx, null);
        ((delegate* unmanaged[Stdcall]<void*, int, void>)Com.Slot(Ctx, 24))(Ctx, 4);
        ((delegate* unmanaged[Stdcall]<void*, void*, void**, uint, void>)Com.Slot(Ctx, 11))(Ctx, vs, null, 0);
        ((delegate* unmanaged[Stdcall]<void*, void*, void**, uint, void>)Com.Slot(Ctx, 9))(Ctx, ps, null, 0);
        ((delegate* unmanaged[Stdcall]<void*, uint, uint, void**, void>)Com.Slot(Ctx, 8))(Ctx, 0, (uint)srvs.Length, views);
        ((delegate* unmanaged[Stdcall]<void*, uint, uint, void**, void>)Com.Slot(Ctx, 10))(Ctx, 0, 2, samplers);
        ((delegate* unmanaged[Stdcall]<void*, uint, uint, void**, void>)Com.Slot(Ctx, 16))(Ctx, 0, 1, &cb);
        ((delegate* unmanaged[Stdcall]<void*, uint, uint, void>)Com.Slot(Ctx, 13))(Ctx, 3, 0);

        for (int i = 0; i < srvs.Length; i++) views[i] = null;
        ((delegate* unmanaged[Stdcall]<void*, uint, uint, void**, void>)Com.Slot(Ctx, 8))(Ctx, 0, (uint)srvs.Length, views);
        ((delegate* unmanaged[Stdcall]<void*, uint, void**, void*, void>)Com.Slot(Ctx, 33))(Ctx, 1, &nul, null);
    }

    public void CopyRegion(Tex dst, int dx, int dy, void* src, int x, int y, int w, int h)
    {
        var b = new Box { Left = (uint)x, Top = (uint)y, Right = (uint)(x + w), Bottom = (uint)(y + h), Back = 1 };
        ((delegate* unmanaged[Stdcall]<void*, void*, uint, uint, uint, uint, void*, uint, Box*, void>)Com.Slot(Ctx, 46))
            (Ctx, dst.Ptr, 0, (uint)dx, (uint)dy, 0, src, 0, &b);
    }

    /// <summary>Odczytuje piksele 8-bitowe. Zwraca null, jeśli GPU jeszcze nie skończyło (gdy wait = false).</summary>
    public byte[]? Read(Tex staging, bool wait)
    {
        Mapped m;
        int hr = ((delegate* unmanaged[Stdcall]<void*, void*, uint, uint, uint, Mapped*, int>)Com.Slot(Ctx, 14))
            (Ctx, staging.Ptr, 0, 1, wait ? 0u : 0x100000u, &m);
        if (!wait && hr == unchecked((int)0x887A000A)) return null;
        Com.Check(hr, "Map");
        var data = new byte[staging.W * staging.H * 4];
        for (int y = 0; y < staging.H; y++)
            new ReadOnlySpan<byte>((byte*)m.Data + y * m.RowPitch, staging.W * 4).CopyTo(data.AsSpan(y * staging.W * 4));
        ((delegate* unmanaged[Stdcall]<void*, void*, uint, void>)Com.Slot(Ctx, 15))(Ctx, staging.Ptr, 0);
        return data;
    }

    public void Flush() => ((delegate* unmanaged[Stdcall]<void*, void>)Com.Slot(Ctx, 111))(Ctx);

    public void Dispose()
    {
        if (Dev == null) return;
        ((delegate* unmanaged[Stdcall]<void*, void>)Com.Slot(Ctx, 110))(Ctx);
        foreach (nint s in _shaders.Values) Com.Release((void*)s);
        _shaders.Clear();
        Com.Release(_pointSampler); Com.Release(_linearSampler);
        Com.Release(Dxgi); Com.Release(Ctx); Com.Release(Dev);
        Dev = Ctx = Dxgi = null;
    }
}

/// <summary>Mierzy rzeczywisty czas pracy karty nad jedną klatką.</summary>
internal sealed unsafe class GpuTimer : IDisposable
{
    private readonly Gpu _gpu;
    private readonly void* _disjoint, _start, _end;
    private bool _pending;
    public double Milliseconds { get; private set; }

    public GpuTimer(Gpu gpu)
    {
        _gpu = gpu;
        _disjoint = Make(3); _start = Make(2); _end = Make(2);
    }

    private void* Make(uint kind)
    {
        uint* d = stackalloc uint[2] { kind, 0 };
        void* q;
        Com.Check(((delegate* unmanaged[Stdcall]<void*, uint*, void**, int>)Com.Slot(_gpu.Dev, 24))(_gpu.Dev, d, &q), "CreateQuery");
        return q;
    }

    private void Begin(void* q) => ((delegate* unmanaged[Stdcall]<void*, void*, void>)Com.Slot(_gpu.Ctx, 27))(_gpu.Ctx, q);
    private void End(void* q) => ((delegate* unmanaged[Stdcall]<void*, void*, void>)Com.Slot(_gpu.Ctx, 28))(_gpu.Ctx, q);
    private int Get(void* q, void* data, uint size) =>
        ((delegate* unmanaged[Stdcall]<void*, void*, void*, uint, uint, int>)Com.Slot(_gpu.Ctx, 29))(_gpu.Ctx, q, data, size, 0);

    public bool Start()
    {
        if (_pending) { Poll(); if (_pending) return false; }
        Begin(_disjoint); End(_start);
        return true;
    }

    public void Stop() { End(_end); End(_disjoint); _pending = true; }

    public bool Poll()
    {
        if (!_pending) return true;
        ulong* dis = stackalloc ulong[2];
        ulong a, b;
        if (Get(_disjoint, dis, 16) != 0 || Get(_start, &a, 8) != 0 || Get(_end, &b, 8) != 0) return false;
        _pending = false;
        if ((int)dis[1] == 0 && dis[0] > 0) Milliseconds = (b - a) * 1000.0 / dis[0];
        return true;
    }

    public void Dispose() { Com.Release(_disjoint); Com.Release(_start); Com.Release(_end); }
}
