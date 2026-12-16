namespace Ostrzej.Engine;

/// <summary>Filtr, którym przeglądarka albo odtwarzacz rozciągnęły film do rozmiaru ekranu.</summary>
public enum Kernel { Bilinear, CatmullRom, Mitchell, Lanczos3 }

/// <summary>Tabela wag filtra 1D: dla każdego piksela wyniku początek okna i <see cref="Taps"/> wag.</summary>
internal sealed record Weights(int InSize, int OutSize, int Taps, int[] Start, float[] W);

/// <summary>
/// Położenie filmu na ekranie w jednej osi: <paramref name="Scale"/> pikseli ekranu na piksel filmu, środek filmu
/// przesunięty o <paramref name="Shift"/> pikseli względem środka ekranu (przeglądarki zaokrąglają ramkę filmu).
/// </summary>
internal readonly record struct Axis(int Big, int Small, double Scale, double Shift = 0)
{
    public static Axis Full(int big, int small) => new(big, small, (double)big / small);

    /// <summary>Współrzędna w filmie powiększonym <paramref name="zoom"/> razy dla piksela ekranu.</summary>
    public double ToSource(int screenPixel, int zoom = 1) =>
        ((screenPixel + 0.5 - Big / 2.0 - Shift) / Scale + Small / 2.0) * zoom - 0.5;

    public double ToScreen(int sourcePixel) => (sourcePixel + 0.5 - Small / 2.0) * Scale + Big / 2.0 + Shift - 0.5;
}

internal static class Kernels
{
    private static double Support(Kernel k) => k switch { Kernel.Bilinear => 1, Kernel.Lanczos3 => 3, _ => 2 };

    private static double Eval(Kernel k, double x)
    {
        x = Math.Abs(x);
        switch (k)
        {
            case Kernel.Bilinear: return Math.Max(0, 1 - x);
            case Kernel.Lanczos3:
                if (x < 1e-9) return 1;
                if (x >= 3) return 0;
                double a = Math.PI * x;
                return 3 * Math.Sin(a) * Math.Sin(a / 3) / (a * a);
            default:
                double b = k == Kernel.Mitchell ? 1.0 / 3 : 0, c = k == Kernel.Mitchell ? 1.0 / 3 : 0.5;
                if (x < 1) return ((12 - 9 * b - 6 * c) * x * x * x + (-18 + 12 * b + 6 * c) * x * x + 6 - 2 * b) / 6;
                if (x < 2) return ((-b - 6 * c) * x * x * x + (6 * b + 30 * c) * x * x + (-12 * b - 48 * c) * x + 8 * b + 24 * c) / 6;
                return 0;
        }
    }

    /// <summary>
    /// Rysuje film (już powiększony <paramref name="zoom"/> razy) z powrotem dokładnie tam, gdzie był na ekranie.
    /// Przy zmniejszaniu okno filtra rośnie, żeby nie powstawały „schodki”.
    /// </summary>
    public static Weights Resample(Axis axis, int zoom, Kernel kernel)
    {
        int outSize = axis.Big;
        double stretch = Math.Max(1, zoom / axis.Scale), support = Support(kernel) * stretch;
        int taps = (int)Math.Ceiling(support * 2) + 1;
        var start = new int[outSize];
        var w = new float[outSize * taps];
        var row = new double[taps];
        for (int i = 0; i < outSize; i++)
        {
            double center = axis.ToSource(i, zoom), sum = 0;
            start[i] = (int)Math.Ceiling(center - support);
            for (int t = 0; t < taps; t++) sum += row[t] = Eval(kernel, (start[i] + t - center) / stretch);
            for (int t = 0; t < taps; t++) w[i * taps + t] = (float)(row[t] / sum);
        }
        return new Weights(axis.Small * zoom, outSize, taps, start, w);
    }

    /// <summary>Macierz powiększania film → ekran jako wiersze (początek, wagi) z powielaniem brzegu.</summary>
    internal static (int[] start, double[][] rows) UpscaleRows(Axis axis, Kernel kernel)
    {
        double support = Support(kernel);
        var start = new int[axis.Big];
        var rows = new double[axis.Big][];
        for (int i = 0; i < axis.Big; i++)
        {
            double center = axis.ToSource(i), sum = 0;
            int lo = (int)Math.Ceiling(center - support), hi = (int)Math.Floor(center + support);
            int clo = Math.Clamp(lo, 0, axis.Small - 1), chi = Math.Clamp(hi, 0, axis.Small - 1);
            var r = new double[chi - clo + 1];
            for (int j = lo; j <= hi; j++)
            {
                double v = Eval(kernel, j - center);
                r[Math.Clamp(j, 0, axis.Small - 1) - clo] += v;
                sum += v;
            }
            for (int j = 0; j < r.Length; j++) r[j] /= sum;
            start[i] = clo; rows[i] = r;
        }
        return (start, rows);
    }

    /// <summary>
    /// Odwraca powiększenie („descale”): szuka obrazu źródłowego, który po rozciągnięciu tym samym filtrem
    /// daje dokładnie to, co widać na ekranie (najmniejsze kwadraty, rozwiązywane rozkładem Cholesky'ego).
    /// </summary>
    public static Weights Descale(Axis axis, Kernel kernel)
    {
        var (start, rows) = UpscaleRows(axis, kernel);
        var solver = new BandSolver(axis.Small, start, rows);

        // Wiersz j macierzy odwrotnej = A · G⁻¹ · e_j. Wagi gasną wykładniczo, więc wystarcza krótkie okno.
        int taps = Math.Min(axis.Big, 2 * (int)Math.Ceiling(16 * Math.Max(1, axis.Scale / 1.5)));
        var outStart = new int[axis.Small];
        var w = new float[axis.Small * taps];
        var x = new double[axis.Small];
        var line = new double[taps];
        for (int j = 0; j < axis.Small; j++)
        {
            Array.Clear(x);
            x[j] = 1;
            solver.Solve(x);
            int center = (int)Math.Round(axis.ToScreen(j)), s = Math.Clamp(center - taps / 2, 0, axis.Big - taps);
            double sum = 0;
            for (int t = 0; t < taps; t++)
            {
                double v = 0;
                double[] r = rows[s + t];
                for (int k = 0; k < r.Length; k++) v += r[k] * x[start[s + t] + k];
                sum += line[t] = v;
            }
            outStart[j] = s;
            if (sum > 0.5) for (int t = 0; t < taps; t++) w[j * taps + t] = (float)(line[t] / sum);
            else w[j * taps + Math.Clamp(center - s, 0, taps - 1)] = 1; // piksel filmu leżący poza ekranem
        }
        return new Weights(axis.Big, axis.Small, taps, outStart, w);
    }
}

/// <summary>Układ równań normalnych AᵀA z macierzą pasmową.</summary>
internal sealed class BandSolver
{
    private readonly int _n, _b;
    private readonly double[] _l; // dolny trójkąt: _l[i*(b+1) + (i-j)]

    public BandSolver(int n, int[] start, double[][] rows)
    {
        _n = n;
        _b = rows.Max(r => r.Length) - 1;
        int s = _b + 1;
        _l = new double[n * s];
        for (int i = 0; i < rows.Length; i++)
            for (int p = 0; p < rows[i].Length; p++)
                for (int q = 0; q <= p; q++)
                    _l[(start[i] + p) * s + p - q] += rows[i][p] * rows[i][q];
        for (int i = 0; i < n; i++) _l[i * s] += 1e-5; // drobna regularyzacja: szum 8-bitowy nie rośnie

        for (int i = 0; i < n; i++)
            for (int j = Math.Max(0, i - _b); j <= i; j++)
            {
                double v = _l[i * s + i - j];
                for (int k = Math.Max(0, i - _b); k < j; k++)
                    if (j - k <= _b) v -= _l[i * s + i - k] * _l[j * s + j - k];
                _l[i * s + i - j] = i == j ? Math.Sqrt(Math.Max(v, 1e-12)) : v / _l[j * s];
            }
    }

    public void Solve(double[] x)
    {
        int s = _b + 1;
        for (int i = 0; i < _n; i++)
        {
            double v = x[i];
            for (int k = Math.Max(0, i - _b); k < i; k++) v -= _l[i * s + i - k] * x[k];
            x[i] = v / _l[i * s];
        }
        for (int i = _n - 1; i >= 0; i--)
        {
            double v = x[i];
            for (int k = Math.Min(_n - 1, i + _b); k > i; k--) v -= _l[k * s + k - i] * x[k];
            x[i] = v / _l[i * s];
        }
    }
}
