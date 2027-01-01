namespace Scena.Windows.Services;

public enum MpvRenderMode
{
    Video = 0,
    AudioOnly = 1,
}

public sealed class MpvFrameEventArgs : EventArgs
{
    public int Width { get; }
    public int Height { get; }
    public int Stride { get; }
    public byte[] BgraPixels { get; }

    public MpvFrameEventArgs(int width, int height, int stride, byte[] bgraPixels)
    {
        Width = width;
        Height = height;
        Stride = stride;
        BgraPixels = bgraPixels;
    }
}

public sealed class VideoDisplaySizeEventArgs : EventArgs
{
    public int Width { get; }
    public int Height { get; }

    public VideoDisplaySizeEventArgs(int width, int height)
    {
        Width = width;
        Height = height;
    }
}

public sealed class MpvStateSnapshot
{
    public bool IsLoaded { get; init; }
    public bool IsPlaying { get; init; }
    public bool IsPaused { get; init; }
    public double PositionSeconds { get; init; }
    public double DurationSeconds { get; init; }
    public double VolumePercent { get; init; } = 100.0;
    public double Speed { get; init; } = 1.0;
    public bool IsMuted { get; init; }
    public bool IsLooping { get; init; }
    public int VideoWidth { get; init; }
    public int VideoHeight { get; init; }
    public string HwdecCurrent { get; init; } = "auto";
    public string? VideoCodec { get; init; }
    public string? AudioCodec { get; init; }
    public string? MediaTitle { get; init; }
    public string? CurrentSource { get; init; }
    public bool IsBuffering { get; init; }
    public int BufferPercent { get; init; }
    public double CacheSpeedBps { get; init; }
}
