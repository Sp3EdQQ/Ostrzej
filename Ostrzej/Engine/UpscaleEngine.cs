using System.Diagnostics;
using Ostrzej.Native;

namespace Ostrzej.Engine;

public enum EngineState { Starting, Waiting, Paused, Preparing, Running, Protected, Error }

public sealed record EngineStatus(EngineState State, string Program = "", int SrcW = 0, int SrcH = 0, int OutW = 0, int OutH = 0,
    bool Detected = false, double GpuMs = 0, double Fps = 0, bool Compare = false, string Message = "", string Gpu = "", bool Nvidia = true, bool RtxOff = false);

/// <summary>Wątek, który pilnuje filmów na pełnym ekranie i na bieżąco je poprawia.</summary>
internal sealed unsafe class UpscaleEngine(Settings settings) : IDisposable
{
    private const int Strips = 8, StripW = 16;
    private const int BlackLimit = 5; // tyle czarnych próbek z rzędu (ok. 1,5 s) oznacza film chroniony

    private volatile bool _stop, _reconfigure, _toggle, _compare, _redraw;
    private Thread? _worker;
    private Gpu? _gpu;
    private Session? _session;
    private nint _ignored; // okno, dla którego użytkownik wyłączył poprawianie
    private nint _forced;  // okno włączone ręcznie, także spoza listy programów

    public event Action<EngineStatus>? StatusChanged;
    public EngineStatus Status { get; private set; } = new(EngineState.Starting);

    /// <summary>Wszystko, co żyje tak długo, jak trwa jeden film.</summary>
    private sealed class Session : IDisposable
    {
        public required nint Target;
        public required string Program;
        public required WindowCapture Capture;
        public required Overlay Overlay;
        public required Pipeline Pipeline;
        public required GpuTimer Timer;
        public required Tex Staging;
        public bool StagingPending, HasFrame, IsDetected;
        public int SameDetections, BlackCount, Frames;
        public Detected? Candidate;
        public Task<(Detected? Found, bool Conclusive)>? Detection;
        public int Misses;        // kolejne wyraźne klatki bez śladu rozciągania
        public bool Native;       // obraz jest w rozdzielczości ekranu, nie ma czego cofać
        public long NextProbe, FpsSince = Stopwatch.GetTimestamp();
        public double Fps;

        public void Dispose()
        {
            Overlay.Hide();
            Capture.Dispose(); Pipeline.Dispose(); Timer.Dispose(); Staging.Dispose(); Overlay.Dispose();
        }
    }

    public void Start()
    {
        _worker = new Thread(Run) { IsBackground = true, Name = "Ostrzej", Priority = ThreadPriority.AboveNormal };
        _worker.SetApartmentState(ApartmentState.MTA);
        _worker.Start();
    }

    public void Reconfigure() => _reconfigure = true;
    public void Toggle() => _toggle = true;
    public bool Compare { get => _compare; set { _compare = value; _redraw = true; } }

    private void Report(EngineStatus s)
    {
        s = s with { Gpu = _gpu?.AdapterName ?? "", Nvidia = _gpu?.IsNvidia ?? true, Compare = _compare };
        if (s == Status) return;
        Status = s;
        StatusChanged?.Invoke(s);
    }

    private void Run()
    {
        Win32.RoInitialize(1);
        Win32.timeBeginPeriod(1);
        int failures = 0;
        while (!_stop)
        {
            long began = Environment.TickCount64;
            try
            {
                _gpu ??= new Gpu();
                Warmup();
                Loop();
            }
            catch (Exception e)
            {
                Log.Write(e.ToString());
                bool lost = e is GpuException { DeviceLost: true };
                Cleanup();
                if (!lost) Report(new EngineStatus(EngineState.Error, Message: e.Message));
                // Po błędzie próbujemy ponownie, ale coraz rzadziej.
                failures = Environment.TickCount64 - began > 60_000 ? 0 : Math.Min(failures + 1, 5);
                for (int i = 0; i < 1 << failures && !_stop; i++) Thread.Sleep(250);
            }
        }
        Cleanup();
        Win32.timeEndPeriod(1);
    }

    private void Cleanup()
    {
        try { _session?.Dispose(); } catch (GpuException) { }
        _session = null;
        _gpu?.Dispose();
        _gpu = null;
    }

    /// <summary>Kompiluje sieci zawczasu, żeby start filmu nie trwał kilku sekund.</summary>
    private void Warmup()
    {
        if (settings.Mode is Mode.Nvidia or Mode.NoAi) return;
        Report(new EngineStatus(EngineState.Preparing));
        string size = Pipeline.NetSize(settings.Quality);
        string[] nets = settings.Mode switch
        {
            Mode.Anime => ["Restore_CNN_" + size, "Upscale_CNN_x2_" + size],
            Mode.AnimeSoft => ["Restore_CNN_Soft_" + size, "Upscale_CNN_x2_" + size],
            _ => ["Upscale_Denoise_CNN_x2_" + size],
        };
        Parallel.ForEach(nets.SelectMany(Anime4K.Load), new ParallelOptions { MaxDegreeOfParallelism = Math.Max(1, Environment.ProcessorCount * 2 / 3) },
            p => Gpu.Compile(p.Hlsl, "cs_5_0"));
    }

    private void Loop()
    {
        long nextWatch = 0;
        while (!_stop)
        {
            while (Win32.PeekMessage(out Msg m, 0, 0, 0, 1)) { Win32.TranslateMessage(m); Win32.DispatchMessage(m); }

            if (_toggle) { _toggle = false; DoToggle(); nextWatch = 0; }
            if (_reconfigure)
            {
                _reconfigure = false;
                if (_session == null) Warmup();
                else Rebuild(_session, _session.Candidate, _session.IsDetected);
                nextWatch = 0;
            }

            long now = Environment.TickCount64;
            if (now >= nextWatch) { nextWatch = now + 150; Watch(); }
            if (_session != null) Frame(_session);

            // 1 ms w trakcie filmu, inaczej prawie zero pracy procesora.
            Win32.MsgWaitForMultipleObjectsEx(0, null, _session != null ? 1u : 120u, 0x1CFF, 4);
        }
    }

    // ---------------------------------------------------------------- wykrywanie filmu

    private void Watch()
    {
        if (_session is { } s)
        {
            if (Win32.IsFullscreen(s.Target) && (settings.Auto || s.Target == _forced))
            {
                if (s.HasFrame && s.BlackCount < BlackLimit) s.Overlay.PlaceAbove(s.Target);
                PublishRunning(s);
                return;
            }
            StopSession(settings.Auto ? "okno wyszło z pełnego ekranu" : "wyłączono automatyczne włączanie");
            _forced = 0;
        }
        if (_ignored != 0 && !Win32.IsFullscreen(_ignored)) _ignored = 0;

        nint fg = Win32.GetAncestor(Win32.GetForegroundWindow(), 2);
        if (fg != _ignored && Win32.IsFullscreen(fg))
        {
            string program = Win32.ProcessName(fg);
            bool listed = settings.Programs.Any(x => string.Equals(x, program, StringComparison.OrdinalIgnoreCase));
            if (fg == _forced || (listed && settings.Auto))
            {
                StartSession(fg, program);
                return;
            }
        }
        Report(new EngineStatus(_ignored != 0 || !settings.Auto ? EngineState.Paused : EngineState.Waiting));
    }

    private void DoToggle()
    {
        if (_session is { } s) { _ignored = s.Target; _forced = 0; StopSession("wyłączone skrótem"); return; }
        nint fg = Win32.GetAncestor(Win32.GetForegroundWindow(), 2);
        if (!Win32.IsFullscreen(fg)) return;
        _ignored = 0;
        _forced = fg;
    }

    private void StopSession(string reason)
    {
        if (_session is not { } s) return;
        Log.Write($"Koniec: {reason}. Ostatnio {s.Fps:0.0} kl./s, {s.Timer.Milliseconds:0.0} ms na klatkę.");
        s.Dispose();
        _session = null;
    }

    private void StartSession(nint target, string program)
    {
        Gpu gpu = _gpu!;
        Rect area = Win32.MonitorRect(target);
        Report(new EngineStatus(EngineState.Preparing, program, OutW: area.W, OutH: area.H));

        WindowCapture? capture = null; Overlay? overlay = null; Pipeline? pipeline = null;
        try
        {
            capture = new WindowCapture(gpu, target);
            if (capture.W != area.W || capture.H != area.H)
                throw new InvalidOperationException($"Okno ma {capture.W}×{capture.H}, a ekran {area.W}×{area.H}.");
            PipelineConfig cfg = MakeConfig(area.W, area.H, null);
            Log.Write($"Start: {program}, {cfg}");
            pipeline = new Pipeline(gpu, cfg);
            overlay = new Overlay(gpu, area);
            _session = new Session
            {
                Target = target, Program = program, Capture = capture, Overlay = overlay, Pipeline = pipeline,
                Timer = new GpuTimer(gpu), Staging = gpu.CreateTex(Strips * StripW, area.H, Fmt.Bgra8, Bind.None, staging: true),
            };
        }
        catch { overlay?.Dispose(); pipeline?.Dispose(); capture?.Dispose(); throw; }
    }

    /// <summary>Rozdzielczość źródła: z ustawień, z wykrycia albo rozsądne założenie (na ekranie 2K i 4K — film FHD).</summary>
    private PipelineConfig MakeConfig(int w, int h, Detected? d, bool native = false)
    {
        double scale = Math.Max(1, settings.SourceHeight > 0 ? (double)h / settings.SourceHeight : d?.Scale ?? (h > 1080 && !native ? h / 1080.0 : 1));
        return new PipelineConfig(w, h, scale, settings.SourceHeight > 0 ? 0 : d?.ShiftY ?? 0, d?.Kernel ?? Kernel.Bilinear, settings.Mode, settings.Quality);
    }

    private void Rebuild(Session s, Detected? source, bool detected)
    {
        PipelineConfig cfg = MakeConfig(s.Overlay.Area.W, s.Overlay.Area.H, detected ? source : null, s.Native);
        s.IsDetected = detected;
        _redraw = true;
        if (cfg == s.Pipeline.Config) return;
        Log.Write("Nowy tor: " + cfg);
        var next = new Pipeline(_gpu!, cfg);
        _gpu!.CopyRegion(next.Input, 0, 0, s.Pipeline.Input.Ptr, 0, 0, cfg.ScreenW, cfg.ScreenH);
        s.Pipeline.Dispose();
        s.Pipeline = next;
    }

    // ---------------------------------------------------------------- jedna klatka

    private void Frame(Session s)
    {
        bool fresh = s.Capture.TryGrab(_gpu!, s.Pipeline.Input, out bool resized);
        if (resized) { StopSession("zmienił się rozmiar okna"); return; }
        Probe(s);
        s.Timer.Poll();

        double sec = Stopwatch.GetElapsedTime(s.FpsSince).TotalSeconds;
        if (sec >= 2) { s.Fps = s.Frames / sec; s.Frames = 0; s.FpsSince = Stopwatch.GetTimestamp(); }
        if (!fresh && !(_redraw && s.HasFrame)) return;
        _redraw = false;

        bool timed = s.Timer.Start();
        s.Pipeline.Run();
        s.Overlay.Render(s.Pipeline.Result, s.Pipeline.Input, settings.Sharpen / 100f, _compare ? 0.5f : 0);
        if (timed) s.Timer.Stop();
        s.Overlay.Present();
        if (fresh) s.Frames++;
        if (!s.HasFrame)
        {
            s.HasFrame = true;
            s.Overlay.PlaceAbove(s.Target);
        }
    }

    /// <summary>Co jakiś czas pobiera kilka pionowych pasków obrazu: rozpoznaje rozdzielczość i czarny obraz DRM.</summary>
    private void Probe(Session s)
    {
        Gpu gpu = _gpu!;
        if (s.Detection is { IsCompleted: true } done)
        {
            s.Detection = null;
            if (done.IsFaulted) Log.Write(done.Exception!.ToString());
            else Accept(s, done.Result.Found, done.Result.Conclusive);
        }
        if (s.StagingPending)
        {
            byte[]? px = gpu.Read(s.Staging, wait: false);
            if (px == null) return;
            s.StagingPending = false;
            CheckProtected(s, px);
            if (settings.SourceHeight == 0 && s.Detection == null && s.BlackCount == 0)
            {
                int w = s.Staging.W, h = s.Staging.H, screenW = s.Pipeline.Config.ScreenW;
                s.Detection = Task.Run(() => (SourceDetector.Run(ToColumns(px, w, h), screenW, out bool ok), ok));
            }
            return;
        }
        long now = Environment.TickCount64;
        if (!s.HasFrame || now < s.NextProbe) return;
        s.NextProbe = now + (s.BlackCount > 0 ? 250 : s.IsDetected || s.Native ? 4000 : 500);
        for (int i = 0; i < Strips; i++)
            gpu.CopyRegion(s.Staging, i * StripW, 0, s.Pipeline.Input.Ptr, StripX(i, s.Pipeline.Input.W), 0, StripW, s.Staging.H);
        gpu.Flush();
        s.StagingPending = true;
    }

    internal static int StripX(int index, int width) => (int)((index + 1.0) / (Strips + 1) * width) - StripW / 2;

    internal static double[][] ToColumns(byte[] bgra, int w, int h)
    {
        var cols = new double[w][];
        for (int x = 0; x < w; x++)
        {
            var c = cols[x] = new double[h];
            for (int y = 0; y < h; y++)
            {
                int o = (y * w + x) * 4;
                c[y] = 0.114 * bgra[o] + 0.587 * bgra[o + 1] + 0.299 * bgra[o + 2];
            }
        }
        return cols;
    }

    private void Accept(Session s, Detected? d, bool conclusive)
    {
        if (d == null)
        {
            // Wiele wyraźnych klatek bez śladu skalowania: to film w rozdzielczości ekranu albo zwykła strona.
            if (conclusive && ++s.Misses == 6 && !s.Native)
            {
                Log.Write("Obraz nie jest rozciągany, pracuję w rozdzielczości ekranu");
                s.Native = true;
                s.Candidate = null;
                Rebuild(s, null, false);
            }
            return;
        }
        s.Misses = 0;
        s.SameDetections = d.SameAs(s.Candidate) ? s.SameDetections + 1 : 1;
        s.Candidate = d;
        // Dwa zgodne wyniki z rzędu: pojedyncza nietypowa scena niczego nie przełącza.
        if (s.SameDetections != 2) return;
        Log.Write($"Wykryto film {d.Width}×{d.Height}, skala {d.Scale:F4}, przesunięcie {d.ShiftY}, filtr {d.Kernel}, pewność {d.Confidence:F1}");
        s.Native = false;
        Rebuild(s, d, true);
    }

    private static void CheckProtected(Session s, byte[] px)
    {
        int black = 0, total = px.Length / 4;
        for (int i = 0; i < px.Length; i += 4) if ((px[i] | px[i + 1] | px[i + 2]) == 0) black++;
        if (black <= total * 0.97) s.BlackCount = 0;
        else if (++s.BlackCount == BlackLimit)
        {
            s.Overlay.Hide();
            Log.Write("Czarny obraz: film chroniony (DRM) albo czarna scena");
        }
    }

    private void PublishRunning(Session s)
    {
        PipelineConfig c = s.Pipeline.Config;
        (int srcW, int srcH) = s is { IsDetected: true, Candidate: { } d } ? (d.Width, d.Height) : (c.SrcW, c.SrcH);
        Report(new EngineStatus(s.BlackCount >= BlackLimit ? EngineState.Protected : EngineState.Running, s.Program, srcW, srcH, c.ScreenW, c.ScreenH,
            s.IsDetected, Math.Round(s.Timer.Milliseconds, 1), Math.Round(s.Fps), RtxOff: s.Pipeline.RtxOff));
    }

    public void Dispose()
    {
        _stop = true;
        _worker?.Join(3000);
    }
}
