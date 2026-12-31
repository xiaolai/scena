namespace Scena.Windows.Services;

public enum QuitProtectionAction
{
    HideToTrayAndArm,
    QuitNow,
}

/// <summary>
/// Pure policy guarding <c>Ctrl+Q</c> against accidental app termination while keeping explicit menu quits immediate.
/// </summary>
public sealed class QuitProtectionPolicy
{
    public static readonly TimeSpan DefaultDoublePressWindow = TimeSpan.FromMilliseconds(1500);
    private readonly TimeSpan _window;
    private readonly Func<TimeSpan> _clock;
    private TimeSpan? _armedUntil;

    public QuitProtectionPolicy(TimeSpan? window = null, Func<TimeSpan>? clock = null)
    {
        _window = window is { } w && w > TimeSpan.Zero ? w : DefaultDoublePressWindow;
        _clock = clock ?? MonotonicNow;
    }

    private static TimeSpan MonotonicNow() =>
        TimeSpan.FromSeconds((double)System.Diagnostics.Stopwatch.GetTimestamp() / System.Diagnostics.Stopwatch.Frequency);

    public bool IsArmed
    {
        get
        {
            if (_armedUntil is not { } until) return false;
            return _clock() <= until;
        }
    }

    public QuitProtectionAction HandleKeyboardQuit()
    {
        var now = _clock();
        if (_armedUntil is { } until && now <= until)
        {
            _armedUntil = null;
            return QuitProtectionAction.QuitNow;
        }
        _armedUntil = now + _window;
        return QuitProtectionAction.HideToTrayAndArm;
    }

    public QuitProtectionAction HandleMenuQuit()
    {
        _armedUntil = null;
        return QuitProtectionAction.QuitNow;
    }

    public void Reset()
    {
        _armedUntil = null;
    }
}
