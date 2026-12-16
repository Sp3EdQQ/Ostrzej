using System.Windows;
using System.Windows.Interop;
using Ostrzej.Engine;
using Ostrzej.UI;
using Forms = System.Windows.Forms;

namespace Ostrzej;

public partial class App : System.Windows.Application
{
    private const string InstanceName = "Ostrzej-5b1f0c1e";

    private UpscaleEngine? _engine;
    private MainWindow? _window;
    private Forms.NotifyIcon? _tray;
    private EventWaitHandle? _showSignal;

    protected override void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);
        bool background = e.Args.Contains("--w-tle");
        if (e.Args.Length > 0 && !background) { Shutdown(Cli.Run(e.Args)); return; }

        // Drugie uruchomienie tylko pokazuje okno już działającego programu.
        _showSignal = new EventWaitHandle(false, EventResetMode.AutoReset, InstanceName, out bool first);
        if (!first) { _showSignal.Set(); Shutdown(); return; }

        Settings settings = Settings.Load();
        _engine = new UpscaleEngine(settings);
        _window = new MainWindow(settings, _engine);
        new WindowInteropHelper(_window).EnsureHandle(); // skróty działają także przy starcie w tle
        CreateTray();
        _engine.Start();
        if (!background) _window.Show();

        ThreadPool.RegisterWaitForSingleObject(_showSignal, (_, _) => Dispatcher.BeginInvoke(ShowWindow), null, -1, false);
    }

    private void ShowWindow()
    {
        _window!.Show();
        if (_window.WindowState == WindowState.Minimized) _window.WindowState = WindowState.Normal;
        _window.Activate();
    }

    private void CreateTray()
    {
        using var icon = GetResourceStream(new Uri("/ikona.ico", UriKind.Relative)).Stream;
        _tray = new Forms.NotifyIcon
        {
            Icon = new System.Drawing.Icon(icon, Forms.SystemInformation.SmallIconSize), Text = "Ostrzej", Visible = true,
            ContextMenuStrip = new Forms.ContextMenuStrip(),
        };
        _tray.ContextMenuStrip.Items.Add("Pokaż okno", null, (_, _) => ShowWindow());
        _tray.ContextMenuStrip.Items.Add("Zakończ Ostrzej", null, (_, _) => Quit());
        _tray.MouseClick += (_, a) => { if (a.Button == Forms.MouseButtons.Left) ShowWindow(); };

        bool told = false;
        _window!.HiddenToTray += () =>
        {
            if (told) return;
            told = true;
            _tray.ShowBalloonTip(4000, "Ostrzej działa dalej", "Czeka na film w zasobniku obok zegara.", Forms.ToolTipIcon.None);
        };
    }

    private void Quit()
    {
        _window!.ReallyClose = true;
        _window.Close();
        Shutdown();
    }

    protected override void OnExit(ExitEventArgs e)
    {
        _engine?.Dispose();
        _tray?.Dispose();
        base.OnExit(e);
    }
}
