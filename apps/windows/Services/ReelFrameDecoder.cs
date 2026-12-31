using System.Text;

namespace Scena.Windows.Services;

/// <summary>
/// Pure C# PNG decoder and frame renderer for Scena's 24-frame horizontal reel sprite sheet.
/// Uses built-in <see cref="System.IO.Compression.ZLibStream"/> with zero extra NuGet dependencies.
/// </summary>
public static class ReelFrameDecoder
{
    public const int FrameCount = 24;
    private static readonly byte[] PngSignature = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];

    public static List<byte[]> DecodeMaskFrames(byte[] pngBytes, int targetSize)
    {
        if (pngBytes is null || pngBytes.Length < 33 || targetSize <= 0)
        {
            return [];
        }
        for (int i = 0; i < PngSignature.Length; i++)
        {
            if (pngBytes[i] != PngSignature[i])
            {
                return [];
            }
        }

        int width = 0;
        int height = 0;
        byte bitDepth = 0;
        byte colorType = 0;
        byte interlace = 0;
        using var idat = new MemoryStream();

        int pos = 8;
        while (pos + 8 <= pngBytes.Length)
        {
            int len = System.Buffers.Binary.BinaryPrimitives.ReadInt32BigEndian(pngBytes.AsSpan(pos, 4));
            if (len < 0 || pos + 12L + len > pngBytes.Length)
            {
                break;
            }
            string type = Encoding.ASCII.GetString(pngBytes, pos + 4, 4);
            int dataStart = pos + 8;
            if (type == "IHDR" && len >= 13)
            {
                width = System.Buffers.Binary.BinaryPrimitives.ReadInt32BigEndian(pngBytes.AsSpan(dataStart, 4));
                height = System.Buffers.Binary.BinaryPrimitives.ReadInt32BigEndian(pngBytes.AsSpan(dataStart + 4, 4));
                bitDepth = pngBytes[dataStart + 8];
                colorType = pngBytes[dataStart + 9];
                interlace = pngBytes[dataStart + 12];
            }
            else if (type == "IDAT")
            {
                idat.Write(pngBytes, dataStart, len);
            }
            else if (type == "IEND")
            {
                break;
            }
            pos = dataStart + len + 4;
        }

        int bytesPerPixel = colorType switch
        {
            6 => 4, // RGBA
            4 => 2, // GrayA
            2 => 3, // RGB
            _ => 0,
        };
        if (height <= 0 || width != height * FrameCount || bitDepth != 8 || bytesPerPixel == 0 || interlace != 0 || idat.Length == 0)
        {
            return [];
        }

        idat.Position = 0;
        int stride = width * bytesPerPixel;
        byte[] rawScanlines = new byte[height * (stride + 1)];
        using (var zlib = new System.IO.Compression.ZLibStream(idat, System.IO.Compression.CompressionMode.Decompress))
        {
            int totalRead = 0;
            while (totalRead < rawScanlines.Length)
            {
                int n = zlib.Read(rawScanlines, totalRead, rawScanlines.Length - totalRead);
                if (n <= 0)
                {
                    return [];
                }
                totalRead += n;
            }
        }

        // Reconstruct PNG scanlines across all 5 filter types (0 None, 1 Sub, 2 Up, 3 Average, 4 Paeth).
        byte[] pixels = new byte[height * stride];
        for (int y = 0; y < height; y++)
        {
            int srcRow = y * (stride + 1);
            byte filter = rawScanlines[srcRow];
            int dstRow = y * stride;
            int prevRow = (y - 1) * stride;
            for (int x = 0; x < stride; x++)
            {
                int rawVal = rawScanlines[srcRow + 1 + x];
                int left = x >= bytesPerPixel ? pixels[dstRow + x - bytesPerPixel] : 0;
                int up = y > 0 ? pixels[prevRow + x] : 0;
                int upLeft = (y > 0 && x >= bytesPerPixel) ? pixels[prevRow + x - bytesPerPixel] : 0;
                int recon = filter switch
                {
                    0 => rawVal,
                    1 => rawVal + left,
                    2 => rawVal + up,
                    3 => rawVal + ((left + up) >> 1),
                    4 => rawVal + PaethPredictor(left, up, upLeft),
                    _ => rawVal,
                };
                pixels[dstRow + x] = (byte)(recon & 0xFF);
            }
        }

        var frames = new List<byte[]>(FrameCount);
        double scale = (double)height / targetSize;
        for (int f = 0; f < FrameCount; f++)
        {
            int frameX0 = f * height;
            byte[] mask = new byte[targetSize * targetSize];
            for (int y = 0; y < targetSize; y++)
            {
                int sy0 = (int)Math.Floor(y * scale);
                int sy1 = Math.Min(height, Math.Max(sy0 + 1, (int)Math.Ceiling((y + 1) * scale)));
                for (int x = 0; x < targetSize; x++)
                {
                    int sx0 = (int)Math.Floor(x * scale);
                    int sx1 = Math.Min(height, Math.Max(sx0 + 1, (int)Math.Ceiling((x + 1) * scale)));
                    double sum = 0;
                    int count = 0;
                    for (int sy = sy0; sy < sy1; sy++)
                    {
                        int rowBase = sy * stride;
                        for (int sx = sx0; sx < sx1; sx++)
                        {
                            int off = rowBase + (frameX0 + sx) * bytesPerPixel;
                            byte a = bytesPerPixel switch
                            {
                                4 => pixels[off + 3],
                                2 => pixels[off + 1],
                                _ => (byte)((pixels[off] + pixels[off + 1] + pixels[off + 2]) / 3),
                            };
                            sum += a;
                            count++;
                        }
                    }
                    double avg = count > 0 ? Math.Clamp((sum / count) * 1.15, 0.0, 255.0) : 0.0;
                    mask[y * targetSize + x] = (byte)Math.Round(avg);
                }
            }
            frames.Add(mask);
        }
        return frames;
    }

    public static byte[] RenderTrayBgra(byte[] mask, int size, bool isDarkTheme)
    {
        byte[] bgra = new byte[size * size * 4];
        byte fgR = isDarkTheme ? (byte)245 : (byte)28;
        byte fgG = isDarkTheme ? (byte)245 : (byte)28;
        byte fgB = isDarkTheme ? (byte)248 : (byte)34;
        for (int i = 0; i < mask.Length && i < size * size; i++)
        {
            byte a = mask[i];
            if (a == 0) continue;
            int off = i * 4;
            bgra[off] = fgB;
            bgra[off + 1] = fgG;
            bgra[off + 2] = fgR;
            bgra[off + 3] = a;
        }
        return bgra;
    }

    public static byte[] RenderTaskbarBgra(byte[] mask, int size)
    {
        byte[] bgra = new byte[size * size * 4];
        double half = size / 2.0;
        double innerR = size * 0.44;
        double cornerR = size * 0.22;
        for (int y = 0; y < size; y++)
        {
            double t = size > 1 ? (double)y / (size - 1) : 0.0;
            double bgR = 0x1E + (0x12 - 0x1E) * t;
            double bgG = 0x24 + (0x16 - 0x24) * t;
            double bgB = 0x59 + (0x38 - 0x59) * t;
            for (int x = 0; x < size; x++)
            {
                double dx = Math.Abs(x + 0.5 - half) - (innerR - cornerR);
                double dy = Math.Abs(y + 0.5 - half) - (innerR - cornerR);
                double qx = Math.Max(dx, 0.0);
                double qy = Math.Max(dy, 0.0);
                double dist = Math.Sqrt(qx * qx + qy * qy) + Math.Min(Math.Max(dx, dy), 0.0) - cornerR;
                double plateA = Math.Clamp(0.5 - dist, 0.0, 1.0);
                if (plateA <= 0.004) continue;

                double maskA = mask[y * size + x] / 255.0;
                double r = bgR * (1.0 - maskA) + 250.0 * maskA;
                double g = bgG * (1.0 - maskA) + 251.0 * maskA;
                double b = bgB * (1.0 - maskA) + 255.0 * maskA;
                int off = (y * size + x) * 4;
                bgra[off] = (byte)Math.Round(Math.Clamp(b, 0.0, 255.0));
                bgra[off + 1] = (byte)Math.Round(Math.Clamp(g, 0.0, 255.0));
                bgra[off + 2] = (byte)Math.Round(Math.Clamp(r, 0.0, 255.0));
                bgra[off + 3] = (byte)Math.Round(plateA * 255.0);
            }
        }
        return bgra;
    }

    private static int PaethPredictor(int a, int b, int c)
    {
        int p = a + b - c;
        int pa = Math.Abs(p - a);
        int pb = Math.Abs(p - b);
        int pc = Math.Abs(p - c);
        if (pa <= pb && pa <= pc) return a;
        if (pb <= pc) return b;
        return c;
    }
}
