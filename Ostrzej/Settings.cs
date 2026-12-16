using System.IO;
using System.Text.Json;
using System.Text.Json.Serialization;
using Ostrzej.Engine;

namespace Ostrzej;

/// <summary>Ustawienia zapisywane obok programu w pliku ustawienia.json.</summary>
public sealed class Settings
{
    public bool Auto { get; set; } = true;
    public Mode Mode { get; set; } = Mode.Anime;
    public Quality Quality { get; set; } = Quality.High;
    public int Sharpen { get; set; } = 30;
    /// <summary>0 = wykrywaj automatycznie, inaczej wysokość filmu (np. 1080).</summary>
    public int SourceHeight { get; set; }
    public string[] Programs { get; set; } =
    [
        "chrome", "msedge", "firefox", "opera", "brave", "vivaldi", "zen", "librewolf",
        "vlc", "mpv", "mpvnet", "mpc-hc64", "mpc-hc", "mpc-be64", "PotPlayerMini64", "Microsoft.Media.Player",
        "ApplicationFrameHost", "Plex", "Plex HTPC", "stremio", "stremio-shell-ng", "kodi", "JellyfinMediaPlayer",
    ];

    private static readonly string FilePath = Path.Combine(AppContext.BaseDirectory, "ustawienia.json");
    private static readonly JsonSerializerOptions Json = new() { WriteIndented = true, Converters = { new JsonStringEnumConverter() } };

    public static Settings Load()
    {
        try { return JsonSerializer.Deserialize<Settings>(File.ReadAllText(FilePath), Json) ?? new(); }
        catch (Exception e) when (e is IOException or JsonException or UnauthorizedAccessException) { return new(); }
    }

    public void Save()
    {
        try { File.WriteAllText(FilePath, JsonSerializer.Serialize(this, Json)); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
    }
}
