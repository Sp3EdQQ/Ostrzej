using System.IO;

namespace Ostrzej;

/// <summary>Krótki dziennik obok programu (dziennik.txt), zaczynany od nowa przy każdym starcie.</summary>
internal static class Log
{
    private static readonly string FilePath = Path.Combine(AppContext.BaseDirectory, "dziennik.txt");
    private static readonly Lock Gate = new();
    private static bool _started;

    public static void Write(string text)
    {
        lock (Gate)
        {
            try
            {
                string line = $"{DateTime.Now:HH:mm:ss.fff}  {text}{Environment.NewLine}";
                if (_started) File.AppendAllText(FilePath, line); else File.WriteAllText(FilePath, line);
                _started = true;
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        }
    }
}
