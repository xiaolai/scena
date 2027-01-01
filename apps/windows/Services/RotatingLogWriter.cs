using System.Text;
using System.Text.RegularExpressions;

namespace Scena.Windows.Services;

/// <summary>
/// Thread-safe bounded rotating log file writer (max 1 MiB active + 1 backup file)
/// plus redacted tail extraction for CLI <c>diagnostics export</c>.
/// </summary>
public static partial class RotatingLogWriter
{
    public const long DefaultMaxBytes = 1024 * 1024;
    private static readonly object WriteLock = new();

    public static string GetDefaultLogPath()
    {
        string logDir = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Scena");
        return Path.Combine(logDir, "startup-error.log");
    }

    public static void AppendLine(string message, string? logPath = null, long maxBytes = DefaultMaxBytes)
    {
        if (string.IsNullOrWhiteSpace(message)) return;
        string path = string.IsNullOrWhiteSpace(logPath) ? GetDefaultLogPath() : logPath;
        long limit = Math.Max(256, maxBytes);
        try
        {
            lock (WriteLock)
            {
                string? dir = Path.GetDirectoryName(path);
                if (!string.IsNullOrEmpty(dir))
                {
                    Directory.CreateDirectory(dir);
                }
                string line = $"[{DateTimeOffset.Now:O}] {message}{Environment.NewLine}";
                long incomingBytes = Encoding.UTF8.GetByteCount(line);
                if (File.Exists(path))
                {
                    var info = new FileInfo(path);
                    if (info.Length + incomingBytes > limit)
                    {
                        string backupPath = path + ".1";
                        File.Move(path, backupPath, overwrite: true);
                    }
                }
                File.AppendAllText(path, line, Encoding.UTF8);
            }
        }
        catch
        {
            // Logging must never throw or disrupt app execution.
        }
    }

    public static IReadOnlyList<string> ReadRedactedTail(
        string? logPath = null,
        int maxLines = 50,
        int maxCharsPerLine = 400)
    {
        string path = string.IsNullOrWhiteSpace(logPath) ? GetDefaultLogPath() : logPath;
        if (maxLines <= 0 || !File.Exists(path)) return [];
        try
        {
            string[] lines;
            lock (WriteLock)
            {
                lines = File.ReadAllLines(path, Encoding.UTF8);
            }
            int start = Math.Max(0, lines.Length - maxLines);
            var result = new List<string>(lines.Length - start);
            for (int i = start; i < lines.Length; i++)
            {
                string redacted = RedactSensitiveText(lines[i]);
                if (redacted.Length > maxCharsPerLine)
                {
                    redacted = redacted[..maxCharsPerLine] + "...";
                }
                result.Add(redacted);
            }
            return result;
        }
        catch
        {
            return [];
        }
    }

    public static string RedactSensitiveText(string raw)
    {
        if (string.IsNullOrEmpty(raw)) return string.Empty;
        string s = raw;
        string userProfile = Environment.GetFolderPath(Environment.SpecialFolder.UserProfile);
        if (!string.IsNullOrWhiteSpace(userProfile))
        {
            s = s.Replace(userProfile, "<USER_HOME>", StringComparison.OrdinalIgnoreCase);
            s = s.Replace(userProfile.Replace('\\', '/'), "<USER_HOME>", StringComparison.OrdinalIgnoreCase);
        }
        string localAppData = Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData);
        if (!string.IsNullOrWhiteSpace(localAppData))
        {
            s = s.Replace(localAppData, "<LOCAL_APP_DATA>", StringComparison.OrdinalIgnoreCase);
            s = s.Replace(localAppData.Replace('\\', '/'), "<LOCAL_APP_DATA>", StringComparison.OrdinalIgnoreCase);
        }
        s = SecretAssignmentRegex().Replace(s, "$1=<REDACTED>");
        s = BearerTokenRegex().Replace(s, "Bearer <REDACTED>");
        return s;
    }

    [GeneratedRegex(@"Bearer\s+[A-Za-z0-9\-._~+/]+=*", RegexOptions.IgnoreCase)]
    private static partial Regex BearerTokenRegex();

    [GeneratedRegex(@"(?i)(token|api[_-]?key|password|secret|authorization)\s*[:=]\s*(?!Bearer\s)[^\s,;""']+")]
    private static partial Regex SecretAssignmentRegex();
}
