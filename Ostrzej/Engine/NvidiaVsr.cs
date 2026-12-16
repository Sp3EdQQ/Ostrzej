using System.Runtime.InteropServices;
using Ostrzej.Native;

namespace Ostrzej.Engine;

/// <summary>
/// NVIDIA RTX Video Super Resolution: sieć neuronowa wbudowana w sterownik. Włączamy ją tak samo jak Chrome,
/// przez rozszerzenie procesora wideo Direct3D 11.
/// </summary>
internal sealed unsafe class NvidiaVsr : IDisposable
{
    [StructLayout(LayoutKind.Sequential)]
    private struct ContentDesc
    {
        public int FrameFormat; public uint InNum, InDen, InW, InH, OutNum, OutDen, OutW, OutH; public int Usage;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct InputViewDesc { public uint FourCC; public int Dimension; public uint Mip, Slice; }

    [StructLayout(LayoutKind.Sequential)]
    private struct OutputViewDesc { public int Dimension; public uint Mip, First, Count; }

    [StructLayout(LayoutKind.Sequential)]
    private struct Stream
    {
        public int Enable; public uint OutputIndex, InputFrame, Past, Future;
        public void* PastSurfaces, Input, FutureSurfaces, PastRight, InputRight, FutureRight;
    }

    private readonly void* _device, _context, _enumerator, _processor, _inView, _outView;

    public NvidiaVsr(Gpu gpu, Tex input, Tex output, bool enable = true)
    {
        _device = Com.Query(gpu.Dev, new Guid("10EC4D5B-975A-4689-B9E4-D0AAC30FE333"), "ID3D11VideoDevice");
        _context = Com.Query(gpu.Ctx, new Guid("61F21C45-3C0E-4A74-9CEA-67100D9AD5E4"), "ID3D11VideoContext");

        var cd = new ContentDesc
        {
            InNum = 24, InDen = 1, OutNum = 24, OutDen = 1, InW = (uint)input.W, InH = (uint)input.H,
            OutW = (uint)output.W, OutH = (uint)output.H, Usage = 0,
        };
        void* p;
        Com.Check(((delegate* unmanaged[Stdcall]<void*, ContentDesc*, void**, int>)Com.Slot(_device, 10))(_device, &cd, &p), "CreateVideoProcessorEnumerator");
        _enumerator = p;
        Com.Check(((delegate* unmanaged[Stdcall]<void*, void*, uint, void**, int>)Com.Slot(_device, 4))(_device, _enumerator, 0, &p), "CreateVideoProcessor");
        _processor = p;

        var iv = new InputViewDesc { Dimension = 1 };
        Com.Check(((delegate* unmanaged[Stdcall]<void*, void*, void*, InputViewDesc*, void**, int>)Com.Slot(_device, 8))(_device, input.Ptr, _enumerator, &iv, &p), "CreateVideoProcessorInputView");
        _inView = p;
        var ov = new OutputViewDesc { Dimension = 1 };
        Com.Check(((delegate* unmanaged[Stdcall]<void*, void*, void*, OutputViewDesc*, void**, int>)Com.Slot(_device, 9))(_device, output.Ptr, _enumerator, &ov, &p), "CreateVideoProcessorOutputView");
        _outView = p;

        // Wejście: BT.709 w zakresie filmowym 16–235. Wyjście: pełny zakres RGB, bez „poprawiania” kolorów przez sterownik.
        uint rgb = 0, video = (1 << 2) | (1 << 4);
        ((delegate* unmanaged[Stdcall]<void*, void*, uint*, void>)Com.Slot(_context, 15))(_context, _processor, &rgb);
        ((delegate* unmanaged[Stdcall]<void*, void*, uint, uint*, void>)Com.Slot(_context, 28))(_context, _processor, 0, &video);
        ((delegate* unmanaged[Stdcall]<void*, void*, uint, int, void>)Com.Slot(_context, 27))(_context, _processor, 0, 0);
        ((delegate* unmanaged[Stdcall]<void*, void*, uint, int, void>)Com.Slot(_context, 37))(_context, _processor, 0, 0);

        if (!enable) return;
        uint* ext = stackalloc uint[3] { 1, 2, 1 }; // wersja, metoda = Super Resolution, włącz
        Guid ppe = new("D43CE1B3-1F4B-48AC-BAEE-C3C25375E6F7");
        int hr = ((delegate* unmanaged[Stdcall]<void*, void*, uint, Guid*, uint, void*, int>)Com.Slot(_context, 39))(_context, _processor, 0, &ppe, 12, ext);
        Com.Check(hr, "Sterownik nie obsługuje RTX Video Super Resolution");
    }

    /// <summary>
    /// Sterownik przyjmuje polecenie nawet wtedy, gdy funkcja jest wyłączona w NVIDIA App, i po cichu skaluje zwyczajnie.
    /// Dlatego porównujemy wynik na wzorze testowym z siecią i bez niej.
    /// </summary>
    public static bool IsActive(Gpu gpu)
    {
        if (!gpu.IsNvidia) return false;
        const int w = 1280, h = 720, outW = 2560, outH = 1440;
        try
        {
            (Tex frame, Tex luma, Tex chroma) = gpu.CreateNv12(w, h);
            using (frame) using (luma) using (chroma)
            using (Buf cb = gpu.CreateConstants([0, 0, 0, 0]))
            using (Tex staging = gpu.CreateTex(outW / 4, outH / 4, Fmt.Bgra8, Bind.None, staging: true))
            {
                void* vs = gpu.Shader(Pipeline.FullscreenVs, 'v');
                gpu.Draw(vs, gpu.Shader("""
                    float main(float4 p : SV_Position) : SV_Target {
                        float2 q = p.xy - float2(200, 150);
                        float rings = sin(length(q) * 0.35) > 0.3, bars = frac((p.x + 2 * p.y) / 23) < 0.2;
                        return 0.15 + 0.6 * saturate(rings * 0.7 + bars * 0.5);
                    }
                    """, 'p'), [], luma, cb);
                gpu.Draw(vs, gpu.Shader("float2 main(float4 p : SV_Position) : SV_Target { return 0.502; }", 'p'), [], chroma, cb);
                byte[] with = Sample(true), without = Sample(false);
                long diff = 0;
                for (int i = 0; i < with.Length; i++) diff += Math.Abs(with[i] - without[i]);
                return (double)diff / with.Length > 0.25;

                byte[] Sample(bool enable)
                {
                    using Tex big = gpu.CreateTex(outW, outH, Fmt.Bgra8, Bind.Srv | Bind.Rtv);
                    using var vsr = new NvidiaVsr(gpu, frame, big, enable);
                    for (int i = 0; i < 3; i++) vsr.Run();
                    gpu.CopyRegion(staging, 0, 0, big.Ptr, 100, 100, staging.W, staging.H);
                    return gpu.Read(staging, wait: true)!;
                }
            }
        }
        catch (GpuException e) when (!e.DeviceLost) { Log.Write(e.Message); return false; }
    }

    public void Run()
    {
        var s = new Stream { Enable = 1, Input = _inView };
        Com.Check(((delegate* unmanaged[Stdcall]<void*, void*, void*, uint, uint, Stream*, int>)Com.Slot(_context, 53))(_context, _processor, _outView, 0, 1, &s), "VideoProcessorBlt");
    }

    public void Dispose()
    {
        Com.Release(_inView); Com.Release(_outView); Com.Release(_processor);
        Com.Release(_enumerator); Com.Release(_context); Com.Release(_device);
    }
}
