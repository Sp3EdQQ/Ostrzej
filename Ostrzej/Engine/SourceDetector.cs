namespace Ostrzej.Engine;

/// <summary>Wynik wykrywania: rozdzielczość filmu, jego położenie na ekranie i filtr, którym go rozciągnięto.</summary>
public sealed record Detected(int Width, int Height, Kernel Kernel, double Scale, double ShiftY, double Confidence)
{
    public bool SameAs(Detected? o) => o != null && Height == o.Height && Kernel == o.Kernel && Scale == o.Scale && ShiftY == o.ShiftY;
}

/// <summary>
/// Rozpoznaje, z jakiej rozdzielczości film został rozciągnięty do ekranu. Dla każdej możliwej wysokości
/// odwraca skalowanie i powtarza je: przy właściwej wysokości błąd gwałtownie spada prawie do zera.
/// </summary>
internal static class SourceDetector
{
    private static readonly int[] Heights = [1440, 1080, 900, 720, 576, 540, 480, 360];
    private static readonly int[] Widths = [1920, 1600, 1440, 1280, 1024, 960, 854, 852, 848, 720, 640];
    private static readonly Dictionary<(int, int, Kernel), (int[], double[][], BandSolver)> Cache = [];

    private const int Segment = 48, MinSegments = 12;

    /// <param name="columns">Pionowe paski jasności: columns[kolumna][wiersz], zakres 0–255.</param>
    /// <param name="conclusive">Fałsz, gdy scena jest zbyt gładka, żeby cokolwiek o niej powiedzieć.</param>
    public static Detected? Run(double[][] columns, int screenW, out bool conclusive, Action<string>? log = null)
    {
        conclusive = Useful(columns).Length >= 6;
        int screenH = columns[0].Length;
        if (Best(columns, Heights, log) is { } full)
        {
            double scale = (double)screenH / full.Height;
            return new Detected((int)Math.Round(screenW / scale), full.Height, full.Kernel, scale, 0, full.Score);
        }

        // Film nie wypełnia całej wysokości: czarne pasy albo format w rodzaju 854×480, któremu brakuje jednego wiersza.
        int top = 0, bottom = screenH;
        while (top < screenH && columns.All(c => c[top] < 3)) top++;
        while (bottom > top && columns.All(c => c[bottom - 1] < 3)) bottom--;
        int content = bottom - top;
        if (content == screenH || content < screenH * 0.4) return null;
        double[][] cut = [.. columns.Select(c => c[top..bottom])];
        int[] heights = [.. Widths.Select(w => (int)Math.Round((double)content * w / screenW / 2) * 2).Distinct()];
        if (Best(cut, heights, log) is not { } part) return null;
        double s = (double)content / part.Height;
        return new Detected((int)Math.Round(screenW / s), part.Height, part.Kernel, s, top + content / 2.0 - screenH / 2.0, part.Score);
    }

    /// <summary>Kolumny bez szczegółów (czarne pasy, niebo) nic nie mówią o skalowaniu.</summary>
    private static double[][] Useful(double[][] columns) =>
        [.. columns.Select(c => (c, d: Detail(c))).Where(p => p.d > 0.25).OrderByDescending(p => p.d).Take(48).Select(p => p.c)];

    private static (int Height, Kernel Kernel, double Score)? Best(double[][] columns, int[] heights, Action<string>? log)
    {
        double[][] useful = Useful(columns);
        if (useful.Length < 6) { log?.Invoke($"za mało szczegółów ({useful.Length})"); return null; }

        (int Height, double Score)? best = null;
        foreach (Kernel k in Enum.GetValues<Kernel>())
            foreach (int h in heights)
            {
                if (h > columns[0].Length * 0.95) continue;
                double score = Score(Errors(useful, h, k), Errors(useful, h - 6, k), Errors(useful, h + 6, k));
                log?.Invoke($"{k,-10} {h,5}/{columns[0].Length}: wynik {score:F2}");
                if (score > 1.6 && (best == null || score > best.Value.Score)) best = (h, score);
            }
        if (best is not { } b) return null;
        // Wysokość wskazuje najwyraźniejszy spadek błędu, a filtr ten, który przy tej wysokości myli się najmniej.
        // Przeglądarki używają dwuliniowego, więc inny musi być wyraźnie lepszy.
        Kernel kernel = Kernel.Bilinear;
        double lowest = Trimmed(Errors(useful, b.Height, kernel)) * 0.9;
        log?.Invoke($"błąd Bilinear: {lowest / 0.9:F4}");
        foreach (Kernel k in Enum.GetValues<Kernel>().Skip(1))
        {
            double e = Trimmed(Errors(useful, b.Height, k));
            log?.Invoke($"błąd {k}: {e:F4}");
            if (e < lowest) (lowest, kernel) = (e, k);
        }
        return (b.Height, kernel, b.Score);
    }

    /// <summary>Średnia bez najgorszej ćwiartki odcinków (tam zwykle leżą napisy).</summary>
    private static double Trimmed(double[] errors) => errors.Order().Take(errors.Length * 3 / 4).Average();

    /// <summary>
    /// Ile razy mniejszy jest błąd przy tej wysokości niż tuż obok. Mediana z krótkich odcinków sprawia, że napisy
    /// i przyciski dorysowane przez stronę w pełnej rozdzielczości nie psują wyniku.
    /// </summary>
    private static double Score(double[] here, double[] below, double[] above)
    {
        var ratios = new List<double>();
        for (int i = 0; i < here.Length; i++)
        {
            double around = Math.Min(below[i], above[i]);
            if (around > 0.12) ratios.Add(around / Math.Max(here[i], 0.02));
        }
        if (ratios.Count < MinSegments) return 0;
        ratios.Sort();
        return ratios[ratios.Count / 2];
    }

    private static double Detail(double[] c)
    {
        double s = 0;
        for (int i = 1; i < c.Length - 1; i++) s += Math.Abs(c[i - 1] - 2 * c[i] + c[i + 1]);
        return s / c.Length;
    }

    /// <summary>Średni błąd odtworzenia osobno dla każdego odcinka każdej kolumny.</summary>
    private static double[] Errors(double[][] columns, int small, Kernel kernel)
    {
        int big = columns[0].Length;
        (int[] start, double[][] rows, BandSolver solver) m;
        lock (Cache)
            if (!Cache.TryGetValue((big, small, kernel), out m))
            {
                var (s, r) = Kernels.UpscaleRows(Axis.Full(big, small), kernel);
                if (Cache.Count > 400) Cache.Clear();
                Cache[(big, small, kernel)] = m = (s, r, new BandSolver(small, s, r));
            }
        int segments = big / Segment;
        var result = new double[columns.Length * segments];
        var x = new double[small];
        for (int c = 0; c < columns.Length; c++)
        {
            double[] y = columns[c];
            Array.Clear(x);
            for (int i = 0; i < big; i++)
                for (int k = 0; k < m.rows[i].Length; k++) x[m.start[i] + k] += m.rows[i][k] * y[i];
            m.solver.Solve(x);
            for (int i = 0; i < segments * Segment; i++)
            {
                double v = 0;
                for (int k = 0; k < m.rows[i].Length; k++) v += m.rows[i][k] * x[m.start[i] + k];
                result[c * segments + i / Segment] += Math.Abs(v - y[i]) / Segment;
            }
        }
        return result;
    }
}
