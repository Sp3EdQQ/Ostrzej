using System.Globalization;
using Ostrzej.Native;

namespace Ostrzej.Engine;

public enum Mode { Anime, AnimeSoft, AnimeDenoise, Nvidia, NoAi }
public enum Quality { Fast, High, Max }

/// <param name="Scale">Ile pikseli ekranu przypada na piksel filmu; 1 oznacza, że obraz nie był rozciągany.</param>
/// <param name="ShiftY">Przesunięcie środka filmu względem środka ekranu w pikselach.</param>
public sealed record PipelineConfig(int ScreenW, int ScreenH, double Scale, double ShiftY, Kernel Kernel, Mode Mode, Quality Quality)
{
    // Zaokrąglenie w górę do liczby parzystej: środek filmu wypada wtedy zawsze między pikselami (480p → 854).
    public int SrcW => Even(ScreenW / Scale);
    public int SrcH => Even(ScreenH / Scale);
    public bool Stretched => Scale > 1.001;
    internal Axis X => new(ScreenW, SrcW, Scale);
    internal Axis Y => new(ScreenH, SrcH, Scale, ShiftY);
    private static int Even(double v) => (int)Math.Ceiling(v / 2 - 1e-4) * 2;
}

/// <summary>Cały tor obrazu: cofnięcie skalowania → sieć neuronowa → dopasowanie do ekranu.</summary>
internal sealed unsafe class Pipeline : IDisposable
{
    private readonly Gpu _gpu;
    private readonly List<IDisposable> _owned = [];
    private readonly Dictionary<string, Tex> _layers = [];
    private readonly List<Action> _steps = [];
    private Tex _current;

    public PipelineConfig Config { get; }
    public Tex Input { get; }
    public Tex Result => _current;
    public string Summary { get; private set; } = "";
    /// <summary>Wybrano tryb NVIDIA, ale sterownik go nie wykonuje.</summary>
    public bool RtxOff { get; private set; }

    public Pipeline(Gpu gpu, PipelineConfig cfg)
    {
        _gpu = gpu;
        Config = cfg;
        Input = Own(gpu.CreateTex(cfg.ScreenW, cfg.ScreenH, Fmt.Bgra8, Bind.Srv | Bind.Rtv));
        _current = Input;
        try { Build(); }
        catch { Dispose(); throw; }
    }

    public static string NetSize(Quality q) => q switch { Quality.Fast => "M", Quality.High => "VL", _ => "UL" };

    private T Own<T>(T resource) where T : IDisposable { _owned.Add(resource); return resource; }

    private void Build()
    {
        var c = Config;
        if (c.Stretched) Scale(Kernels.Descale(c.X, c.Kernel), Kernels.Descale(c.Y, c.Kernel));

        if (c.Mode == Mode.Nvidia && c.Stretched)
        {
            if (NvidiaVsr.IsActive(_gpu)) { BuildNvidia(); return; }
            RtxOff = true;
            Summary = "RTX Video wyłączone w sterowniku, zwykłe skalowanie";
        }
        if (c.Mode is Mode.NoAi or Mode.Nvidia) { ToScreen(Kernel.Lanczos3); return; }

        Tex peak = Highlights(_current);
        string size = NetSize(c.Quality);

        if (c.Mode == Mode.AnimeDenoise && c.Scale > 1.15) Network("Upscale_Denoise_CNN_x2_" + size);
        else
        {
            Network((c.Mode == Mode.Anime ? "Restore_CNN_" : "Restore_CNN_Soft_") + size);
            if (c.Scale > 1.15) Network("Upscale_CNN_x2_" + size);
        }
        // Przy 480p i 360p jedno podwojenie nie wystarcza. Druga sieć działa na 4× większym obrazie, więc jest mniejsza.
        if (c.Scale > 2.2)
        {
            Network(c.Mode == Mode.Anime ? "Restore_CNN_M" : "Restore_CNN_Soft_M");
            Network("Upscale_CNN_x2_M");
        }
        ClampHighlights(peak);
        ToScreen(Kernel.CatmullRom);
    }

    // ---------------------------------------------------------------- kroki

    private void Compute(string hlsl, Tex[] inputs, Tex output, float[]? constants = null, params Buf[] tables)
    {
        void* shader = _gpu.Shader(hlsl, 'c');
        Tex first = inputs[0];
        Buf cb = Own(_gpu.CreateConstants(constants ??
            [first.W, first.H, 1f / first.W, 1f / first.H, output.W, output.H, 1f / output.W, 1f / output.H]));
        nint[] srvs = [.. inputs.Select(t => (nint)t.Srv), .. tables.Select(b => (nint)b.Srv)];
        nint sh = (nint)shader;
        _steps.Add(() => _gpu.Dispatch((void*)sh, srvs, output.Uav, cb, output.W, output.H));
    }

    private Tex NewTex(int w, int h, Fmt f = Fmt.Rgba16F) => Own(_gpu.CreateTex(w, h, f, Bind.Srv | Bind.Uav));

    private void Network(string name)
    {
        NetPass[] passes = Anime4K.Load(name);
        // Kompilacja równoległa; gotowe shadery są później brane z dysku.
        Parallel.ForEach(passes, p => Gpu.Compile(p.Hlsl, "cs_5_0"));

        Tex main = _current;
        foreach (NetPass p in passes)
        {
            Tex[] inputs = [.. p.Inputs.Select(i => i == "MAIN" ? main : _layers[LayerKey(i, main)])];
            int w = inputs[0].W * p.Scale, h = inputs[0].H * p.Scale;
            if (p.Output == "MAIN")
            {
                Tex o = NewTex(w, h);
                Compute(p.Hlsl, inputs, o);
                main = o;
            }
            else
            {
                string key = LayerKey(p.Output, main);
                if (!_layers.TryGetValue(key, out Tex? o)) _layers[key] = o = NewTex(w, h);
                Compute(p.Hlsl, inputs, o);
            }
        }
        _current = main;
        Summary += (Summary == "" ? "" : " → ") + name.Replace("_CNN", "").Replace("_x2", "×2").Replace('_', ' ');
    }

    private static string LayerKey(string name, Tex main) => $"{name}@{main.W}x{main.H}";

    private void ToScreen(Kernel kernel)
    {
        int zoom = _current.W / Config.SrcW;
        if (zoom == 1 && !Config.Stretched) return;
        Scale(Kernels.Resample(Config.X, zoom, kernel), Kernels.Resample(Config.Y, zoom, kernel));
    }

    private void Scale(Weights horizontal, Weights vertical)
    {
        Tex mid = NewTex(horizontal.OutSize, _current.H);
        Filter(horizontal, _current, mid, true);
        Tex o = NewTex(horizontal.OutSize, vertical.OutSize);
        Filter(vertical, mid, o, false);
        _current = o;
    }

    private void Filter(Weights w, Tex input, Tex output, bool horizontal)
    {
        // Tabela: najpierw początki okien, potem wagi.
        var table = new float[w.OutSize + w.W.Length];
        for (int i = 0; i < w.OutSize; i++) table[i] = w.Start[i];
        w.W.CopyTo(table, w.OutSize);
        Buf buf = Own(_gpu.CreateTable(table));
        string axis = horizontal ? "x" : "y", swz = horizontal ? "int3(p, id.y, 0)" : "int3(id.x, p, 0)";
        string hlsl = string.Create(CultureInfo.InvariantCulture, $$"""
            Texture2D<float4> Src : register(t0); StructuredBuffer<float> Table : register(t1);
            RWTexture2D<float4> Out : register(u0);
            [numthreads(8, 8, 1)] void main(uint3 id : SV_DispatchThreadID) {
                if (any(id.xy >= uint2({{output.W}}, {{output.H}}))) return;
                int s = (int)Table[id.{{axis}}];
                float3 sum = 0;
                [loop] for (int k = 0; k < {{w.Taps}}; k++) {
                    int p = clamp(s + k, 0, {{w.InSize - 1}});
                    sum += Src.Load({{swz}}).rgb * Table[{{w.OutSize}} + id.{{axis}} * {{w.Taps}} + k];
                }
                Out[id.xy] = float4(sum, 1);
            }
            """);
        Compute(hlsl, [input], output, null, buf);
    }

    /// <summary>Zapamiętuje najjaśniejszy punkt okolicy, żeby sieć nie dorysowała jasnych obwódek wokół linii.</summary>
    private Tex Highlights(Tex src)
    {
        Tex peak = NewTex(src.W, src.H, Fmt.R16F);
        Compute("""
            Texture2D<float4> Src : register(t0); RWTexture2D<float> Out : register(u0);
            cbuffer C : register(b0) { float2 InSize; float2 InPt; float2 OutSize; float2 OutPt; };
            [numthreads(8, 8, 1)] void main(uint3 id : SV_DispatchThreadID) {
                if (any(id.xy >= uint2(OutSize))) return;
                float m = 0;
                for (int y = -2; y <= 2; y++) for (int x = -2; x <= 2; x++)
                    m = max(m, dot(Src.Load(int3(clamp(int2(id.xy) + int2(x, y), 0, int2(InSize) - 1), 0)).rgb, float3(0.299, 0.587, 0.114)));
                Out[id.xy] = m;
            }
            """, [src], peak);
        return peak;
    }

    private void ClampHighlights(Tex peak)
    {
        Tex o = NewTex(_current.W, _current.H);
        Compute("""
            Texture2D<float4> Src : register(t0); Texture2D<float> Peak : register(t1); RWTexture2D<float4> Out : register(u0);
            SamplerState Point : register(s0); SamplerState Linear : register(s1);
            cbuffer C : register(b0) { float2 InSize; float2 InPt; float2 OutSize; float2 OutPt; };
            [numthreads(8, 8, 1)] void main(uint3 id : SV_DispatchThreadID) {
                if (any(id.xy >= uint2(OutSize))) return;
                float3 c = Src.Load(int3(id.xy, 0)).rgb;
                float l = dot(c, float3(0.299, 0.587, 0.114));
                Out[id.xy] = float4(c - max(0, l - Peak.SampleLevel(Linear, (id.xy + 0.5) * OutPt, 0)), 1);
            }
            """, [_current, peak], o);
        _current = o;
    }

    /// <summary>
    /// Sterownik oczekuje obrazu w formacie filmowym NV12 (jasność osobno, kolor w połowie rozdzielczości),
    /// takim jak z dekodera wideo. Dlatego przepisujemy klatkę na dwie płaszczyzny tej samej tekstury.
    /// </summary>
    private void BuildNvidia()
    {
        Tex src = _current;
        int w = src.W / 2 * 2, h = src.H / 2 * 2;
        (Tex nv12, Tex luma, Tex chroma) = _gpu.CreateNv12(w, h);
        Own(nv12); Own(luma); Own(chroma);
        Tex big = Own(_gpu.CreateTex(Config.ScreenW, Config.ScreenH, Fmt.Bgra8, Bind.Srv | Bind.Rtv));

        nint vs = (nint)_gpu.Shader(FullscreenVs, 'v');
        nint psY = (nint)_gpu.Shader("""
            Texture2D<float4> Src : register(t0);
            float main(float4 p : SV_Position) : SV_Target {
                return (16 + 219 * dot(saturate(Src.Load(int3(p.xy, 0)).rgb), float3(0.2126, 0.7152, 0.0722))) / 255;
            }
            """, 'p');
        nint psUv = (nint)_gpu.Shader("""
            Texture2D<float4> Src : register(t0);
            float2 main(float4 p : SV_Position) : SV_Target {
                int2 o = int2(p.xy) * 2;
                float3 c = 0.25 * (saturate(Src.Load(int3(o, 0)).rgb) + saturate(Src.Load(int3(o + int2(1, 0), 0)).rgb)
                                 + saturate(Src.Load(int3(o + int2(0, 1), 0)).rgb) + saturate(Src.Load(int3(o + int2(1, 1), 0)).rgb));
                float y = dot(c, float3(0.2126, 0.7152, 0.0722));
                return (128 + 224 * float2((c.b - y) / 1.8556, (c.r - y) / 1.5748)) / 255;
            }
            """, 'p');
        Buf cb = Own(_gpu.CreateConstants([0, 0, 0, 0]));
        _steps.Add(() => { _gpu.Draw((void*)vs, (void*)psY, [(nint)src.Srv], luma, cb); _gpu.Draw((void*)vs, (void*)psUv, [(nint)src.Srv], chroma, cb); });
        NvidiaVsr vsr = Own(new NvidiaVsr(_gpu, nv12, big));
        _steps.Add(vsr.Run);
        _current = big;
        Summary = "NVIDIA RTX Video Super Resolution";
    }

    public const string FullscreenVs = """
        float4 main(uint i : SV_VertexID) : SV_Position { return float4(i == 1 ? 3 : -1, i == 2 ? -3 : 1, 0, 1); }
        """;

    public void Run() { foreach (Action s in _steps) s(); }

    public void Dispose()
    {
        _steps.Clear();
        for (int i = _owned.Count - 1; i >= 0; i--) _owned[i].Dispose();
        _owned.Clear(); _layers.Clear();
    }
}
