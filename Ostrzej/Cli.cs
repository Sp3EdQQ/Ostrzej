using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using Ostrzej.Engine;
using Ostrzej.Native;

namespace Ostrzej;

/// <summary>Tryb testowy: przepuszcza pliki PNG przez ten sam tor obrazu co film i mierzy czas karty.</summary>
internal static unsafe class Cli
{
    private static string? Arg(string[] a, string name)
    {
        int i = Array.IndexOf(a, "--" + name);
        return i >= 0 && i + 1 < a.Length ? a[i + 1] : null;
    }

    public static int Run(string[] a)
    {
        Console.OutputEncoding = System.Text.Encoding.UTF8;
        CultureInfo.CurrentCulture = CultureInfo.InvariantCulture;
        try
        {
            switch (a[0])
            {
                case "--obraz": return Image(a);
                case "--wykryj": return Detect(a);
                case "--zrzut": return Dump(a);
                default: Console.WriteLine("Nieznane polecenie " + a[0]); return 2;
            }
        }
        catch (Exception e) { Console.WriteLine("BŁĄD: " + e); return 1; }
    }

    // --obraz wej.png wyj.png [--srch 1080] [--filtr Bilinear] [--tryb Anime] [--jakosc High] [--ostrosc 0] [--outw W --outh H] [--petla N]
    private static int Image(string[] a)
    {
        byte[] px = LoadPng(a[1], out int w, out int h);
        int srcH = int.Parse(Arg(a, "srch") ?? h.ToString());
        int outW = int.Parse(Arg(a, "outw") ?? w.ToString()), outH = int.Parse(Arg(a, "outh") ?? h.ToString());
        using var gpu = new Gpu();
        var kernel = Enum.Parse<Kernel>(Arg(a, "filtr") ?? "Bilinear");
        var mode = Enum.Parse<Mode>(Arg(a, "tryb") ?? "Anime");
        var quality = Enum.Parse<Quality>(Arg(a, "jakosc") ?? "High");
        float sharpen = float.Parse(Arg(a, "ostrosc") ?? "0") / 100;
        if (outW != w || outH != h) { px = Stretch(px, w, h, outW, outH, kernel); w = outW; h = outH; }

        var sw = Stopwatch.StartNew();
        using var p = new Pipeline(gpu, new PipelineConfig(w, h, double.Parse(Arg(a, "skala") ?? "0") is > 0 and var sc ? sc : (double)h / srcH, double.Parse(Arg(a, "przesun") ?? "0"), kernel, mode, quality));
        Console.WriteLine($"{gpu.AdapterName}: {p.Config.SrcW}x{p.Config.SrcH} -> {w}x{h} [{p.Summary}] przygotowanie {sw.ElapsedMilliseconds} ms");
        using Tex input = gpu.CreateTex(w, h, Fmt.Bgra8, Bind.Srv, pixels: px, pitch: w * 4);
        gpu.CopyRegion(p.Input, 0, 0, input.Ptr, 0, 0, w, h);
        using Tex target = gpu.CreateTex(w, h, Fmt.Bgra8, Bind.Rtv | Bind.Srv);
        using Tex staging = gpu.CreateTex(w, h, Fmt.Bgra8, Bind.None, staging: true);
        using Buf cb = gpu.CreateConstants([0, 0, 0, 0]);
        using var timer = new GpuTimer(gpu);
        var values = new float[4];
        var times = new List<double>();
        byte[]? result = null;
        int loops = int.Parse(Arg(a, "petla") ?? "30");
        for (int i = 0; i < loops; i++)
        {
            timer.Start();
            p.Run();
            Overlay.Compose(gpu, p.Result, p.Input, target, cb, values, sharpen, 0);
            timer.Stop();
            gpu.CopyRegion(staging, 0, 0, target.Ptr, 0, 0, w, h);
            result = gpu.Read(staging, wait: true);
            while (!timer.Poll()) Thread.Sleep(0);
            times.Add(timer.Milliseconds);
        }
        times.Sort();
        Console.WriteLine($"czas GPU na klatkę: mediana {times[times.Count / 2]:F2} ms, najdłużej {times[^1]:F2} ms");
        SavePng(a[2], result!, w, h);
        return 0;
    }

    // --wykryj obraz.png [--pokaz]
    private static int Detect(string[] a)
    {
        byte[] px = LoadPng(a[1], out int w, out int h);
        double[][] all = UpscaleEngine.ToColumns(px, w, h);
        double[][] cols = [.. from i in Enumerable.Range(0, 8) from x in Enumerable.Range(0, 16) select all[UpscaleEngine.StripX(i, w) + x]];
        var sw = Stopwatch.StartNew();
        Detected? d = SourceDetector.Run(cols, w, out bool conclusive, a.Contains("--pokaz") ? Console.WriteLine : null);
        Console.WriteLine(d == null ? $"brak rozpoznania, {(conclusive ? "obraz nierozciągany" : "za mało szczegółów")} ({sw.ElapsedMilliseconds} ms)" : $"{d.Width}x{d.Height}, {d.Kernel}, skala {d.Scale:F5}, przesunięcie {d.ShiftY}, pewność {d.Confidence:F1} ({sw.ElapsedMilliseconds} ms)");
        return 0;
    }

    // --zrzut <uchwyt lub tytuł okna> wyj.png — pojedyncza klatka przechwycona z okna
    private static int Dump(string[] a)
    {
        Win32.RoInitialize(1);
        nint h = nint.TryParse(a[1], out nint n) ? n : Win32.FindWindow(null, a[1]);
        if (h == 0) { Console.WriteLine("Nie ma takiego okna"); return 1; }
        using var gpu = new Gpu();
        using var cap = new WindowCapture(gpu, h);
        using Tex t = gpu.CreateTex(cap.W, cap.H, Fmt.Bgra8, Bind.Srv);
        using Tex st = gpu.CreateTex(cap.W, cap.H, Fmt.Bgra8, Bind.None, staging: true);
        for (int i = 0; i < 400; i++)
        {
            Thread.Sleep(5);
            if (!cap.TryGrab(gpu, t, out _)) continue;
            gpu.CopyRegion(st, 0, 0, t.Ptr, 0, 0, t.W, t.H);
            SavePng(a[2], gpu.Read(st, true)!, t.W, t.H);
            Console.WriteLine($"{t.W}x{t.H} zapisano");
            return 0;
        }
        Console.WriteLine("Brak klatek");
        return 1;
    }

    /// <summary>Symuluje przeglądarkę: rozciąga obraz wybranym filtrem do rozmiaru ekranu.</summary>
    private static byte[] Stretch(byte[] px, int w, int h, int ow, int oh, Kernel k)
    {
        Weights wx = Kernels.Resample(Axis.Full(ow, w), 1, k), wy = Kernels.Resample(Axis.Full(oh, h), 1, k);
        var mid = new float[ow * h * 3];
        Parallel.For(0, h, y =>
        {
            for (int x = 0; x < ow; x++)
                for (int t = 0; t < wx.Taps; t++)
                {
                    int s = (y * w + Math.Clamp(wx.Start[x] + t, 0, w - 1)) * 4;
                    for (int c = 0; c < 3; c++) mid[(y * ow + x) * 3 + c] += px[s + c] * wx.W[x * wx.Taps + t];
                }
        });
        var o = new byte[ow * oh * 4];
        Parallel.For(0, oh, y =>
        {
            for (int x = 0; x < ow; x++)
                for (int c = 0; c < 3; c++)
                {
                    float v = 0;
                    for (int t = 0; t < wy.Taps; t++) v += mid[(Math.Clamp(wy.Start[y] + t, 0, h - 1) * ow + x) * 3 + c] * wy.W[y * wy.Taps + t];
                    o[(y * ow + x) * 4 + c] = (byte)Math.Clamp(MathF.Round(v), 0, 255);
                }
        });
        return o;
    }

    private static byte[] LoadPng(string path, out int w, out int h)
    {
        var frame = BitmapFrame.Create(new Uri(Path.GetFullPath(path)), BitmapCreateOptions.PreservePixelFormat | BitmapCreateOptions.IgnoreColorProfile, BitmapCacheOption.OnLoad);
        var f = new FormatConvertedBitmap(frame, PixelFormats.Bgr32, null, 0);
        w = f.PixelWidth; h = f.PixelHeight;
        var px = new byte[w * h * 4];
        f.CopyPixels(px, w * 4, 0);
        return px;
    }

    private static void SavePng(string path, byte[] bgra, int w, int h)
    {
        var enc = new PngBitmapEncoder();
        enc.Frames.Add(BitmapFrame.Create(BitmapSource.Create(w, h, 96, 96, PixelFormats.Bgr32, null, bgra, w * 4)));
        using var s = File.Create(path);
        enc.Save(s);
    }
}
