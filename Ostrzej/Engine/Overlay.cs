using System.Runtime.InteropServices;
using Ostrzej.Native;

namespace Ostrzej.Engine;

/// <summary>Niewidoczne dla myszy okno leżące dokładnie nad filmem, na którym rysujemy poprawiony obraz.</summary>
internal sealed unsafe class Overlay : IDisposable
{
    [StructLayout(LayoutKind.Sequential)]
    private struct SwapDesc
    {
        public uint Width, Height, Format; public int Stereo; public uint SampleCount, SampleQuality, Usage, Buffers;
        public int Scaling, SwapEffect, AlphaMode; public uint Flags;
    }

    private const string PixelShader = """
        Texture2D<float4> Img : register(t0); Texture2D<float4> Orig : register(t1);
        cbuffer C : register(b0) { float Sharpen; float Split; float W; float H; };
        float3 At(int2 p) { return saturate(Img.Load(int3(clamp(p, 0, int2(W, H) - 1), 0)).rgb); }
        float4 main(float4 pos : SV_Position) : SV_Target {
            int2 p = int2(pos.xy);
            if (Split > 0) {
                float d = pos.x - Split * W;
                if (abs(d) < 1.5) return float4(1, 0.77, 0.34, 1);
                if (d < 0) return float4(Orig.Load(int3(p, 0)).rgb, 1);
            }
            float3 e = At(p);
            if (Sharpen > 0) {
                // Wyostrzanie zależne od lokalnego kontrastu (RCAS): nie przepala jasnych ani ciemnych krawędzi.
                float3 b = At(p + int2(0, -1)), d = At(p + int2(-1, 0)), f = At(p + int2(1, 0)), h = At(p + int2(0, 1));
                float3 mn = min(min(b, d), min(f, h)), mx = max(max(b, d), max(f, h));
                float3 hitMin = mn / max(4 * mx, 1e-4), hitMax = (1 - mx) / min(4 * mn - 4, -1e-4);
                float3 l = max(-hitMin, hitMax);
                float lobe = max(-0.1875, min(max(l.r, max(l.g, l.b)), 0)) * Sharpen;
                e = saturate((lobe * (b + d + f + h) + e) / (4 * lobe + 1));
            }
            // Delikatny szum o amplitudzie pół odcienia usuwa pasy na gradientach (np. niebo w anime).
            float n = frac(52.9829189 * frac(dot(pos.xy, float2(0.06711056, 0.00583715)))) - 0.5;
            return float4(e + n / 255.0, 1);
        }
        """;

    private static bool _registered;

    private readonly Gpu _gpu;
    private readonly Buf _constants;
    private readonly float[] _values = new float[4];
    private void* _swap;
    private Tex? _back;

    public nint Hwnd { get; private set; }
    public Rect Area { get; }
    public bool Visible { get; private set; }

    [UnmanagedCallersOnly]
    private static nint WndProc(nint h, uint m, nint w, nint l) => m switch
    {
        0x84 => -1, // WM_NCHITTEST → HTTRANSPARENT: kliknięcia lecą do odtwarzacza
        0x21 => 3,  // WM_MOUSEACTIVATE → MA_NOACTIVATE
        0x14 => 1,  // WM_ERASEBKGND
        _ => Win32.DefWindowProc(h, m, w, l),
    };

    public Overlay(Gpu gpu, Rect area)
    {
        _gpu = gpu;
        Area = area;
        nint inst = Win32.GetModuleHandle(0);
        if (!_registered)
        {
            delegate* unmanaged<nint, uint, nint, nint, nint> proc = &WndProc;
            // Nazwa klasy musi żyć tak długo jak program.
            var wc = new Win32.WndClass
            {
                Size = (uint)sizeof(Win32.WndClass), Proc = (nint)proc, Instance = inst, Name = Marshal.StringToHGlobalUni("OstrzejOverlay"),
            };
            Win32.RegisterClassEx(&wc);
            _registered = true;
        }
        // LAYERED + TRANSPARENT + TOOLWINDOW: mysz przechodzi na wylot, a Chrome nie uznaje się za zasłonięte
        // (zasłonięta przeglądarka przestaje rysować film).
        const uint ex = 0x80000 | 0x20 | 0x80 | 0x08000000;
        Hwnd = Win32.CreateWindowEx(ex, "OstrzejOverlay", "Ostrzej – nakładka", 0x80000000, area.Left, area.Top, area.W, area.H, 0, 0, inst, 0);
        if (Hwnd == 0) throw new InvalidOperationException("Nie udało się utworzyć nakładki.");
        Win32.SetLayeredWindowAttributes(Hwnd, 0, 255, 2);
        int off = 1;
        Win32.DwmSetWindowAttribute(Hwnd, 3, &off, 4); // bez animacji pojawiania się

        void* adapter, factory, swap;
        Com.Check(((delegate* unmanaged[Stdcall]<void*, void**, int>)Com.Slot(gpu.Dxgi, 7))(gpu.Dxgi, &adapter), "GetAdapter");
        Guid f2 = new("50c83a1c-e072-4c48-87b0-3630fa36a6d0");
        int hr = ((delegate* unmanaged[Stdcall]<void*, Guid*, void**, int>)Com.Slot(adapter, 6))(adapter, &f2, &factory);
        Com.Release(adapter);
        Com.Check(hr, "IDXGIFactory2");
        var sd = new SwapDesc
        {
            Width = (uint)area.W, Height = (uint)area.H, Format = (uint)Fmt.Rgba8, SampleCount = 1, Usage = 0x20,
            Buffers = 2, Scaling = 0, SwapEffect = 4, AlphaMode = 3,
        };
        hr = ((delegate* unmanaged[Stdcall]<void*, void*, nint, SwapDesc*, void*, void*, void**, int>)Com.Slot(factory, 15))
            (factory, gpu.Dev, Hwnd, &sd, null, null, &swap);
        Com.Release(factory);
        Com.Check(hr, "CreateSwapChainForHwnd");
        _swap = swap;

        void* tex;
        Guid t2d = new("6f15aaf2-d208-4e89-9ab4-489535d34f9c");
        Com.Check(((delegate* unmanaged[Stdcall]<void*, uint, Guid*, void**, int>)Com.Slot(_swap, 9))(_swap, 0, &t2d, &tex), "GetBuffer");
        _back = gpu.Wrap(tex, area.W, area.H, Fmt.Rgba8, Bind.Rtv);
        _constants = gpu.CreateConstants([0, 0, 0, 0]);
    }

    /// <summary>Rysuje wynik. Ta sama funkcja służy nakładce i testom zapisującym plik.</summary>
    public static void Compose(Gpu gpu, Tex image, Tex original, Tex target, Buf constants, float[] values, float sharpen, float split)
    {
        values[0] = sharpen; values[1] = split; values[2] = image.W; values[3] = image.H;
        gpu.UpdateConstants(constants, values);
        gpu.Draw(gpu.Shader(Pipeline.FullscreenVs, 'v'), gpu.Shader(PixelShader, 'p'), [(nint)image.Srv, (nint)original.Srv], target, constants);
    }

    public void Render(Tex image, Tex original, float sharpen, float split) =>
        Compose(_gpu, image, original, _back!, _constants, _values, sharpen, split);

    public void Present()
    {
        int hr = ((delegate* unmanaged[Stdcall]<void*, uint, uint, int>)Com.Slot(_swap, 8))(_swap, 1, 0);
        Com.Check(hr, "Present");
    }

    /// <summary>Ustawia nakładkę tuż nad oknem filmu — inne okna nadal mogą ją normalnie zasłaniać.</summary>
    public void PlaceAbove(nint target)
    {
        const uint noActivate = 0x10, noOwnerZOrder = 0x200, show = 0x40;
        nint prev = Win32.GetWindow(target, 3);
        if (Visible && prev == Hwnd) return;
        uint flags = noActivate | noOwnerZOrder | (Visible ? 0 : show);
        nint after;
        if (Win32.IsTopmost(target)) after = -1;
        else if (prev != 0 && prev != Hwnd && !Win32.IsTopmost(prev)) after = prev;
        else
        {
            // Film jest najwyższym zwykłym oknem. Samo HWND_NOTOPMOST nic nie robi z oknem, które już jest zwykłe,
            // więc na moment wynosimy nakładkę na samą górę, a potem opuszczamy tuż nad film.
            Win32.SetWindowPos(Hwnd, -1, Area.Left, Area.Top, Area.W, Area.H, noActivate | noOwnerZOrder);
            after = -2;
        }
        Win32.SetWindowPos(Hwnd, after, Area.Left, Area.Top, Area.W, Area.H, flags);
        Visible = true;
    }

    public void Hide()
    {
        if (!Visible) return;
        Win32.ShowWindow(Hwnd, 0);
        Visible = false;
    }

    public void Dispose()
    {
        _back?.Dispose(); _back = null;
        _constants.Dispose();
        Com.Release(_swap); _swap = null;
        if (Hwnd != 0) Win32.DestroyWindow(Hwnd);
        Hwnd = 0;
        _gpu.Flush();
    }
}
