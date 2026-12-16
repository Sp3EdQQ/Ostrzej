using System.ComponentModel;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Interop;
using System.Windows.Media;
using Microsoft.Win32;
using Ostrzej.Engine;
using Ostrzej.Native;

namespace Ostrzej.UI;

public partial class MainWindow : Window
{
    private sealed record ModeInfo(Mode Mode, string Name, string Description)
    {
        public override string ToString() => Name;
    }

    private static readonly ModeInfo[] Modes =
    [
        new(Mode.Anime, "Anime", "Odtwarza i wyostrza linie. Najlepsze do większości anime w FHD."),
        new(Mode.AnimeSoft, "Anime, łagodnie", "To samo, ale delikatniej. Wybierz, gdy linie wydają się za mocne."),
        new(Mode.AnimeDenoise, "Stare anime z szumem", "Usuwa ziarno i ślady kompresji, potem powiększa."),
        new(Mode.Nvidia, "Film i serial (NVIDIA RTX)", "Sieć ze sterownika karty. Wymaga włączenia RTX Video w NVIDIA App."),
        new(Mode.NoAi, "Bez sieci neuronowej", "Tylko dokładniejsze skalowanie i wyostrzanie."),
    ];

    private const string RunKey = @"Software\Microsoft\Windows\CurrentVersion\Run";
    private static readonly uint[] HotkeyCodes = [0x79, 0x7A, 0x7B]; // F10, F11, F12

    private readonly Settings _settings;
    private readonly UpscaleEngine _engine;
    private readonly bool _loading = true;
    private nint _hwnd;

    internal bool ReallyClose { get; set; }
    internal event Action? HiddenToTray;

    internal MainWindow(Settings settings, UpscaleEngine engine)
    {
        _settings = settings;
        _engine = engine;
        InitializeComponent();

        Tryb.ItemsSource = Modes;
        Tryb.SelectedItem = Modes.First(m => m.Mode == settings.Mode);
        TrybOpis.Text = ((ModeInfo)Tryb.SelectedItem).Description;
        Select(Jakosc, settings.Quality.ToString());
        Select(Zrodlo, settings.SourceHeight.ToString());
        Ostrosc.Value = settings.Sharpen;
        OstroscTekst.Text = settings.Sharpen + "%";
        Auto.IsChecked = settings.Auto;
        Autostart.IsChecked = AutostartEnabled();

        Tryb.SelectionChanged += (_, _) => Change();
        Ostrosc.ValueChanged += (_, _) => Change();
        Auto.Click += (_, _) => Change();
        Autostart.Click += (_, _) => SetAutostart(Autostart.IsChecked == true);
        foreach (RadioButton r in Jakosc.Children.OfType<RadioButton>().Concat(Zrodlo.Children.OfType<RadioButton>())) r.Click += (_, _) => Change();
        _loading = false;

        engine.StatusChanged += s => Dispatcher.BeginInvoke(() => Show(s));
        Show(engine.Status);
    }

    private static void Select(Panel panel, string tag)
    {
        var all = panel.Children.OfType<RadioButton>().ToList();
        (all.FirstOrDefault(r => (string)r.Tag == tag) ?? all[0]).IsChecked = true;
    }

    private static string Selected(Panel panel) =>
        (string)panel.Children.OfType<RadioButton>().First(r => r.IsChecked == true).Tag;

    private void Change()
    {
        if (_loading) return;
        var mode = (ModeInfo)Tryb.SelectedItem;
        _settings.Mode = mode.Mode;
        _settings.Quality = Enum.Parse<Quality>(Selected(Jakosc));
        _settings.SourceHeight = int.Parse(Selected(Zrodlo));
        _settings.Sharpen = (int)Ostrosc.Value;
        _settings.Auto = Auto.IsChecked == true;
        TrybOpis.Text = mode.Description;
        OstroscTekst.Text = _settings.Sharpen + "%";
        _settings.Save();
        _engine.Reconfigure();
        Show(_engine.Status);
    }

    // ---------------------------------------------------------------- stan

    private void Show(EngineStatus s)
    {
        bool ai = _settings.Mode is not (Mode.Nvidia or Mode.NoAi);
        Jakosc.IsEnabled = ai;
        (string title, string detail, Color color) = s.State switch
        {
            EngineState.Running => ("Wyostrzam obraz", RunningDetail(s), Colors.MediumSeaGreen),
            EngineState.Preparing => ("Przygotowuję sieć neuronową", "Za pierwszym razem trwa to kilka sekund.", Colors.Goldenrod),
            EngineState.Protected => ("Ten film jest chroniony", $"{Nice(s.Program)} oddaje czarny obraz (DRM), więc nie mogę go poprawić. Oglądasz oryginał.", Colors.Goldenrod),
            EngineState.Paused => ("Wyłączone", _settings.Auto ? "Ctrl + Shift + F10 włącza z powrotem." : "Włącz film na pełnym ekranie i naciśnij Ctrl + Shift + F10.", Colors.Gray),
            EngineState.Error => ("Coś poszło nie tak", s.Message + " Próbuję ponownie.", Colors.IndianRed),
            EngineState.Starting => ("Uruchamiam", "", Colors.Goldenrod),
            _ => ("Czekam na film", "Włącz film na pełnym ekranie w przeglądarce lub odtwarzaczu.", Colors.SteelBlue),
        };
        Stan.Text = title;
        Szczegoly.Text = detail;
        Szczegoly.Visibility = detail == "" ? Visibility.Collapsed : Visibility.Visible;
        Lampka.Fill = new SolidColorBrush(color);
    }

    private static string RunningDetail(EngineStatus s)
    {
        string src = s.SrcH == s.OutH ? $"{Nice(s.Program)}: film w rozdzielczości ekranu, {s.OutW}×{s.OutH}"
            : $"{Nice(s.Program)}: {s.SrcW}×{s.SrcH}{(s.Detected ? "" : " (założone)")} → {s.OutW}×{s.OutH}";
        string text = $"{src}\n{s.GpuMs:0.0} ms na klatkę, {s.Fps:0} kl./s";
        if (s.RtxOff) text += "\nRTX Video jest wyłączone. W NVIDIA App wejdź w System › Wideo i włącz Super Resolution.";
        return text;
    }

    private static string Nice(string program) => program.ToLowerInvariant() switch
    {
        "" => "Program", "chrome" => "Chrome", "msedge" => "Edge", "firefox" => "Firefox", "vlc" => "VLC", _ => program,
    };

    // ---------------------------------------------------------------- skróty klawiszowe

    protected override void OnSourceInitialized(EventArgs e)
    {
        base.OnSourceInitialized(e);
        _hwnd = new WindowInteropHelper(this).Handle;
        HwndSource.FromHwnd(_hwnd)!.AddHook(Hook);
        var taken = new List<string>();
        for (int i = 0; i < HotkeyCodes.Length; i++)
            if (!Win32.RegisterHotKey(_hwnd, i + 1, 0x4000 | 0x2 | 0x4, HotkeyCodes[i])) taken.Add("F" + (10 + i));
        if (taken.Count == 0) return;
        SkrotyBlad.Text = $"Inny program zajmuje skrót Ctrl + Shift + {string.Join(", ", taken)}, więc tu nie zadziała.";
        SkrotyBlad.Visibility = Visibility.Visible;
    }

    private nint Hook(nint hwnd, int msg, nint w, nint l, ref bool handled)
    {
        if (msg != 0x312) return 0;
        handled = true;
        switch (w)
        {
            case 1: _engine.Toggle(); break;
            case 2: _engine.Compare = !_engine.Compare; break;
            case 3: Tryb.SelectedIndex = (Tryb.SelectedIndex + 1) % Modes.Length; break;
        }
        return 0;
    }

    protected override void OnClosing(CancelEventArgs e)
    {
        if (!ReallyClose)
        {
            e.Cancel = true;
            Hide();
            HiddenToTray?.Invoke();
            return;
        }
        for (int i = 0; i < HotkeyCodes.Length; i++) Win32.UnregisterHotKey(_hwnd, i + 1);
        base.OnClosing(e);
    }

    // ---------------------------------------------------------------- start z Windowsem

    private static bool AutostartEnabled()
    {
        using RegistryKey? k = Registry.CurrentUser.OpenSubKey(RunKey);
        return k?.GetValue("Ostrzej") is string v && v.Contains(Environment.ProcessPath!, StringComparison.OrdinalIgnoreCase);
    }

    private static void SetAutostart(bool on)
    {
        using RegistryKey k = Registry.CurrentUser.CreateSubKey(RunKey);
        if (on) k.SetValue("Ostrzej", $"\"{Environment.ProcessPath}\" --w-tle");
        else k.DeleteValue("Ostrzej", false);
    }
}
