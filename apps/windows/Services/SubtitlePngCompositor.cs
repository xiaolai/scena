using System.Buffers.Binary;
using System.IO.Compression;

namespace Scena.Windows.Services;

/// <summary>
/// Cross-platform pure C# PNG subtitle compositor (zero System.Drawing / GDI+ dependency).
/// Decodes 8-bit RGB/RGBA PNGs (filter modes 0–4), composites translucent or high-contrast
/// subtitle pill backdrops + primary/secondary subtitle lines (or optional caller-rasterized RGBA
/// overlays for full CJK/DirectWrite fidelity on WinUI), and writes the PNG atomically.
/// </summary>
public static class SubtitlePngCompositor
{
    private static readonly byte[] PngSignature = [137, 80, 78, 71, 13, 10, 26, 10];
    private static readonly uint[] CrcTable = BuildCrcTable();

    public static bool CompositeSubtitlesOntoPngFile(
        string pngPath,
        string? primaryText,
        string? secondaryText,
        SubtitleStyleSpec style,
        out string? error,
        Func<string, SubtitleStyleSpec, int, (int Width, int Height, byte[] Rgba)?>? externalRasterizer = null)
    {
        error = null;
        if (string.IsNullOrWhiteSpace(primaryText) && string.IsNullOrWhiteSpace(secondaryText))
        {
            return true;
        }
        if (string.IsNullOrWhiteSpace(pngPath) || !File.Exists(pngPath))
        {
            error = $"Screenshot PNG not found: {pngPath}";
            return false;
        }
        try
        {
            byte[] input = File.ReadAllBytes(pngPath);
            byte[] output = CompositeSubtitlesOntoPngBytes(input, primaryText, secondaryText, style, externalRasterizer);
            string tmp = $"{pngPath}.{Guid.NewGuid():N}.tmp";
            File.WriteAllBytes(tmp, output);
            File.Move(tmp, pngPath, overwrite: true);
            return true;
        }
        catch (Exception ex)
        {
            error = $"Subtitle compositing failed: {ex.Message}";
            return false;
        }
    }

    public static byte[] CompositeSubtitlesOntoPngBytes(
        byte[] pngBytes,
        string? primaryText,
        string? secondaryText,
        SubtitleStyleSpec style,
        Func<string, SubtitleStyleSpec, int, (int Width, int Height, byte[] Rgba)?>? externalRasterizer = null)
    {
        var (width, height, rgba) = DecodePngToRgba(pngBytes);
        bool primaryEmpty = string.IsNullOrWhiteSpace(primaryText);
        bool secondaryEmpty = string.IsNullOrWhiteSpace(secondaryText);
        if (primaryEmpty && secondaryEmpty)
        {
            return pngBytes;
        }

        var (fgR, fgG, fgB) = ParseRgb(style.TextColorHex);
        bool isShadow = string.Equals(style.BackdropStyle, "cinemaShadow", StringComparison.OrdinalIgnoreCase);
        bool isHighContrast = string.Equals(style.BackdropStyle, "highContrastBox", StringComparison.OrdinalIgnoreCase);
        byte boxAlpha = isShadow ? (byte)0 : isHighContrast ? (byte)238 : (byte)176;
        double marginPx = height * (Math.Clamp(style.VerticalMarginPercent, 0, 30) / 100.0);
        int bottomBaseY = height - Math.Max(12, (int)Math.Round(marginPx));
        int topBaseY = Math.Max(16, (int)Math.Round(marginPx));

        void DrawOverlayOrText(string text, int centerY, double fontSize, bool secondary)
        {
            if (externalRasterizer?.Invoke(text, style, width) is { Width: > 0, Height: > 0, Rgba: { } ov } raster
                && ov.Length == raster.Width * raster.Height * 4)
            {
                int ox = (width - raster.Width) / 2;
                int oy = Math.Clamp(centerY - (raster.Height / 2), 4, Math.Max(4, height - raster.Height - 4));
                BlitRgba(rgba, width, height, ov, raster.Width, raster.Height, ox, oy);
                return;
            }

            int scale = Math.Clamp((int)Math.Round(fontSize / 9.0), 1, 8);
            if (secondary) scale = Math.Max(1, scale - 1);
            string[] lines = text.Replace("\r\n", "\n").Split('\n', StringSplitOptions.RemoveEmptyEntries);
            if (lines.Length == 0) return;

            int glyphW = 5 * scale;
            int glyphH = 7 * scale;
            int advX = 6 * scale;
            int lineGap = Math.Max(4, 2 * scale);
            int padX = Math.Max(8, 3 * scale);
            int padY = Math.Max(5, 2 * scale);

            int maxChars = lines.Max(l => l.Length);
            int blockW = Math.Min(width - 16, Math.Max(16, maxChars * advX + padX * 2));
            int blockH = lines.Length * glyphH + (lines.Length - 1) * lineGap + padY * 2;
            int boxX = (width - blockW) / 2;
            int boxY = Math.Clamp(centerY - (blockH / 2), 4, Math.Max(4, height - blockH - 4));

            if (boxAlpha > 0)
            {
                FillRectAlpha(rgba, width, height, boxX, boxY, blockW, blockH, 8, 10, 16, boxAlpha);
            }

            byte r = secondary ? (byte)Math.Min(255, (fgR * 0.9) + 20) : fgR;
            byte g = secondary ? (byte)Math.Min(255, (fgG * 0.9) + 20) : fgG;
            byte b = secondary ? (byte)Math.Min(255, (fgB * 0.9) + 20) : fgB;

            for (int li = 0; li < lines.Length; li++)
            {
                string line = lines[li];
                int lineW = line.Length * advX;
                int startX = (width - lineW) / 2;
                int startY = boxY + padY + li * (glyphH + lineGap);
                foreach (char ch in line)
                {
                    if (isShadow)
                    {
                        DrawGlyph(rgba, width, height, ch, startX + scale / 2 + 1, startY + scale / 2 + 1, scale, 0, 0, 0, 210);
                    }
                    DrawGlyph(rgba, width, height, ch, startX, startY, scale, r, g, b, 255);
                    startX += advX;
                    if (startX + glyphW >= width - 4) break;
                }
            }
        }

        bool primaryAtTop = string.Equals(style.VerticalPosition, "top", StringComparison.OrdinalIgnoreCase);
        if (!primaryEmpty && !secondaryEmpty)
        {
            if (primaryAtTop)
            {
                if (style.SecondaryTopAnchored)
                {
                    DrawOverlayOrText(secondaryText!, topBaseY + 18, style.SecondaryFontSize, secondary: true);
                    DrawOverlayOrText(primaryText!, topBaseY + 58, style.FontSize, secondary: false);
                }
                else
                {
                    DrawOverlayOrText(primaryText!, topBaseY + 22, style.FontSize, secondary: false);
                    DrawOverlayOrText(secondaryText!, topBaseY + 62, style.SecondaryFontSize, secondary: true);
                }
            }
            else if (style.SecondaryTopAnchored)
            {
                DrawOverlayOrText(secondaryText!, topBaseY + 22, style.SecondaryFontSize, secondary: true);
                DrawOverlayOrText(primaryText!, bottomBaseY - 24, style.FontSize, secondary: false);
            }
            else
            {
                DrawOverlayOrText(secondaryText!, bottomBaseY - 18, style.SecondaryFontSize, secondary: true);
                DrawOverlayOrText(primaryText!, bottomBaseY - 58, style.FontSize, secondary: false);
            }
        }
        else if (!primaryEmpty)
        {
            int y = primaryAtTop ? topBaseY + 24 : bottomBaseY - 24;
            DrawOverlayOrText(primaryText!, y, style.FontSize, secondary: false);
        }
        else
        {
            int y = style.SecondaryTopAnchored ? topBaseY + 24 : bottomBaseY - 24;
            DrawOverlayOrText(secondaryText!, y, style.SecondaryFontSize, secondary: true);
        }

        return EncodeRgbaToPng(width, height, rgba);
    }

    public static (int Width, int Height, byte[] Rgba) DecodePngToRgba(byte[] data)
    {
        if (data.Length < 33 || !data.AsSpan(0, 8).SequenceEqual(PngSignature))
            throw new InvalidDataException("Not a valid PNG file.");

        int pos = 8;
        int width = 0, height = 0;
        byte bitDepth = 0, colorType = 0;
        using var idat = new MemoryStream();

        while (pos + 12 <= data.Length)
        {
            int len = checked((int)BinaryPrimitives.ReadUInt32BigEndian(data.AsSpan(pos, 4)));
            string type = System.Text.Encoding.ASCII.GetString(data, pos + 4, 4);
            pos += 8;
            if (pos + len + 4 > data.Length) throw new InvalidDataException("Truncated PNG chunk.");

            if (type == "IHDR")
            {
                width = checked((int)BinaryPrimitives.ReadUInt32BigEndian(data.AsSpan(pos, 4)));
                height = checked((int)BinaryPrimitives.ReadUInt32BigEndian(data.AsSpan(pos + 4, 4)));
                bitDepth = data[pos + 8];
                colorType = data[pos + 9];
            }
            else if (type == "IDAT")
            {
                idat.Write(data, pos, len);
            }
            else if (type == "IEND")
            {
                break;
            }
            pos += len + 4;
        }

        if (width <= 0 || height <= 0 || bitDepth != 8 || colorType is not (2 or 6))
            throw new NotSupportedException($"Unsupported PNG format (bitDepth={bitDepth}, colorType={colorType}).");

        int bpp = colorType == 6 ? 4 : 3;
        int stride = width * bpp;
        idat.Position = 0;
        using var zlib = new ZLibStream(idat, CompressionMode.Decompress);
        byte[] raw = new byte[height * (stride + 1)];
        int offset = 0;
        while (offset < raw.Length)
        {
            int read = zlib.Read(raw, offset, raw.Length - offset);
            if (read == 0) break;
            offset += read;
        }
        if (offset < raw.Length) throw new InvalidDataException("Incomplete PNG image data.");

        byte[] recon = new byte[height * stride];
        for (int y = 0; y < height; y++)
        {
            byte filter = raw[y * (stride + 1)];
            int srcOff = y * (stride + 1) + 1;
            int dstOff = y * stride;
            for (int x = 0; x < stride; x++)
            {
                byte a = x >= bpp ? recon[dstOff + x - bpp] : (byte)0;
                byte b = y > 0 ? recon[dstOff - stride + x] : (byte)0;
                byte c = (y > 0 && x >= bpp) ? recon[dstOff - stride + x - bpp] : (byte)0;
                byte v = raw[srcOff + x];
                recon[dstOff + x] = filter switch
                {
                    0 => v,
                    1 => (byte)(v + a),
                    2 => (byte)(v + b),
                    3 => (byte)(v + ((a + b) >> 1)),
                    4 => (byte)(v + PaethPredictor(a, b, c)),
                    _ => throw new InvalidDataException($"Unknown PNG filter {filter}."),
                };
            }
        }

        byte[] rgba = new byte[width * height * 4];
        if (bpp == 4)
        {
            Buffer.BlockCopy(recon, 0, rgba, 0, rgba.Length);
        }
        else
        {
            for (int i = 0, j = 0; i < recon.Length; i += 3, j += 4)
            {
                rgba[j] = recon[i];
                rgba[j + 1] = recon[i + 1];
                rgba[j + 2] = recon[i + 2];
                rgba[j + 3] = 255;
            }
        }
        return (width, height, rgba);
    }

    public static byte[] EncodeRgbaToPng(int width, int height, byte[] rgba)
    {
        using var ms = new MemoryStream();
        ms.Write(PngSignature);

        byte[] ihdr = new byte[13];
        BinaryPrimitives.WriteUInt32BigEndian(ihdr.AsSpan(0, 4), (uint)width);
        BinaryPrimitives.WriteUInt32BigEndian(ihdr.AsSpan(4, 4), (uint)height);
        ihdr[8] = 8; // bit depth
        ihdr[9] = 6; // RGBA
        WriteChunk(ms, "IHDR", ihdr);

        int stride = width * 4;
        byte[] scanlines = new byte[height * (stride + 1)];
        for (int y = 0; y < height; y++)
        {
            scanlines[y * (stride + 1)] = 0;
            Buffer.BlockCopy(rgba, y * stride, scanlines, y * (stride + 1) + 1, stride);
        }
        using var comp = new MemoryStream();
        using (var zlib = new ZLibStream(comp, CompressionLevel.Fastest, leaveOpen: true))
        {
            zlib.Write(scanlines);
        }
        WriteChunk(ms, "IDAT", comp.ToArray());
        WriteChunk(ms, "IEND", []);
        return ms.ToArray();
    }

    private static byte PaethPredictor(int a, int b, int c)
    {
        int p = a + b - c;
        int pa = Math.Abs(p - a), pb = Math.Abs(p - b), pc = Math.Abs(p - c);
        if (pa <= pb && pa <= pc) return (byte)a;
        return pb <= pc ? (byte)b : (byte)c;
    }

    private static void WriteChunk(Stream s, string type, byte[] payload)
    {
        Span<byte> lenBytes = stackalloc byte[4];
        BinaryPrimitives.WriteUInt32BigEndian(lenBytes, (uint)payload.Length);
        s.Write(lenBytes);
        byte[] typeBytes = System.Text.Encoding.ASCII.GetBytes(type);
        s.Write(typeBytes);
        s.Write(payload);
        uint crc = ComputeCrc(typeBytes, payload);
        BinaryPrimitives.WriteUInt32BigEndian(lenBytes, crc);
        s.Write(lenBytes);
    }

    private static uint[] BuildCrcTable()
    {
        var table = new uint[256];
        for (uint n = 0; n < 256; n++)
        {
            uint c = n;
            for (int k = 0; k < 8; k++) c = (c & 1) != 0 ? 0xEDB88320u ^ (c >> 1) : c >> 1;
            table[n] = c;
        }
        return table;
    }

    private static uint ComputeCrc(byte[] type, byte[] data)
    {
        uint c = 0xFFFFFFFFu;
        foreach (byte b in type) c = CrcTable[(c ^ b) & 0xFF] ^ (c >> 8);
        foreach (byte b in data) c = CrcTable[(c ^ b) & 0xFF] ^ (c >> 8);
        return c ^ 0xFFFFFFFFu;
    }

    private static (byte R, byte G, byte B) ParseRgb(string hex)
    {
        string clean = (hex ?? "#F8FAFC").TrimStart('#');
        if (clean.Length == 6
            && byte.TryParse(clean[..2], System.Globalization.NumberStyles.HexNumber, null, out byte r)
            && byte.TryParse(clean[2..4], System.Globalization.NumberStyles.HexNumber, null, out byte g)
            && byte.TryParse(clean[4..6], System.Globalization.NumberStyles.HexNumber, null, out byte b))
        {
            return (r, g, b);
        }
        return (248, 250, 252);
    }

    private static void BlitRgba(byte[] dst, int dw, int dh, byte[] src, int sw, int sh, int ox, int oy)
    {
        for (int y = 0; y < sh; y++)
        {
            int dy = oy + y;
            if ((uint)dy >= (uint)dh) continue;
            for (int x = 0; x < sw; x++)
            {
                int dx = ox + x;
                if ((uint)dx >= (uint)dw) continue;
                int si = (y * sw + x) * 4;
                BlendPixel(dst, (dy * dw + dx) * 4, src[si], src[si + 1], src[si + 2], src[si + 3]);
            }
        }
    }

    private static void FillRectAlpha(byte[] dst, int dw, int dh, int rx, int ry, int rw, int rh, byte r, byte g, byte b, byte a)
    {
        for (int y = Math.Max(0, ry); y < Math.Min(dh, ry + rh); y++)
        {
            for (int x = Math.Max(0, rx); x < Math.Min(dw, rx + rw); x++)
            {
                BlendPixel(dst, (y * dw + x) * 4, r, g, b, a);
            }
        }
    }

    private static void BlendPixel(byte[] dst, int di, byte sr, byte sg, byte sb, byte sa)
    {
        if (sa == 0) return;
        float a = sa / 255f;
        float inv = 1f - a;
        dst[di] = (byte)Math.Clamp(sr * a + dst[di] * inv, 0, 255);
        dst[di + 1] = (byte)Math.Clamp(sg * a + dst[di + 1] * inv, 0, 255);
        dst[di + 2] = (byte)Math.Clamp(sb * a + dst[di + 2] * inv, 0, 255);
        dst[di + 3] = 255;
    }

    private static void DrawGlyph(byte[] dst, int dw, int dh, char ch, int ox, int oy, int scale, byte r, byte g, byte b, byte a)
    {
        if (ch == ' ') return;
        // Hash-seeded crisp bitmap fallback for non-ASCII / punctuation; crisp 5x7 matrix for ASCII alphanumerics.
        if (Font5x7.TryGetValue(char.ToUpperInvariant(ch), out var rows))
        {
            for (int ry = 0; ry < 7; ry++)
            {
                byte bits = rows[ry];
                for (int rx = 0; rx < 5; rx++)
                {
                    if ((bits & (1 << (4 - rx))) == 0) continue;
                    FillRectAlpha(dst, dw, dh, ox + rx * scale, oy + ry * scale, scale, scale, r, g, b, a);
                }
            }
            return;
        }
        // Subtle outline box placeholder for unmapped non-ASCII glyphs in headless fallback mode.
        int w = 4 * scale, h = 6 * scale;
        FillRectAlpha(dst, dw, dh, ox, oy, w, Math.Max(1, scale / 2), r, g, b, a);
        FillRectAlpha(dst, dw, dh, ox, oy + h - Math.Max(1, scale / 2), w, Math.Max(1, scale / 2), r, g, b, a);
        FillRectAlpha(dst, dw, dh, ox, oy, Math.Max(1, scale / 2), h, r, g, b, a);
        FillRectAlpha(dst, dw, dh, ox + w - Math.Max(1, scale / 2), oy, Math.Max(1, scale / 2), h, r, g, b, a);
    }

    private static readonly Dictionary<char, byte[]> Font5x7 = new()
    {
        ['A'] = [0x0E, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11], ['B'] = [0x1E, 0x11, 0x11, 0x1E, 0x11, 0x11, 0x1E],
        ['C'] = [0x0E, 0x11, 0x10, 0x10, 0x10, 0x11, 0x0E], ['D'] = [0x1C, 0x12, 0x11, 0x11, 0x11, 0x12, 0x1C],
        ['E'] = [0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x1F], ['F'] = [0x1F, 0x10, 0x10, 0x1E, 0x10, 0x10, 0x10],
        ['G'] = [0x0E, 0x11, 0x10, 0x17, 0x11, 0x11, 0x0F], ['H'] = [0x11, 0x11, 0x11, 0x1F, 0x11, 0x11, 0x11],
        ['I'] = [0x0E, 0x04, 0x04, 0x04, 0x04, 0x04, 0x0E], ['J'] = [0x07, 0x02, 0x02, 0x02, 0x12, 0x12, 0x0C],
        ['K'] = [0x11, 0x12, 0x14, 0x18, 0x14, 0x12, 0x11], ['L'] = [0x10, 0x10, 0x10, 0x10, 0x10, 0x10, 0x1F],
        ['M'] = [0x11, 0x1B, 0x15, 0x15, 0x11, 0x11, 0x11], ['N'] = [0x11, 0x19, 0x15, 0x13, 0x11, 0x11, 0x11],
        ['O'] = [0x0E, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E], ['P'] = [0x1E, 0x11, 0x11, 0x1E, 0x10, 0x10, 0x10],
        ['Q'] = [0x0E, 0x11, 0x11, 0x11, 0x15, 0x12, 0x0D], ['R'] = [0x1E, 0x11, 0x11, 0x1E, 0x14, 0x12, 0x11],
        ['S'] = [0x0F, 0x10, 0x10, 0x0E, 0x01, 0x01, 0x1E], ['T'] = [0x1F, 0x04, 0x04, 0x04, 0x04, 0x04, 0x04],
        ['U'] = [0x11, 0x11, 0x11, 0x11, 0x11, 0x11, 0x0E], ['V'] = [0x11, 0x11, 0x11, 0x11, 0x11, 0x0A, 0x04],
        ['W'] = [0x11, 0x11, 0x11, 0x15, 0x15, 0x1B, 0x11], ['X'] = [0x11, 0x11, 0x0A, 0x04, 0x0A, 0x11, 0x11],
        ['Y'] = [0x11, 0x11, 0x0A, 0x04, 0x04, 0x04, 0x04], ['Z'] = [0x1F, 0x01, 0x02, 0x04, 0x08, 0x10, 0x1F],
        ['0'] = [0x0E, 0x11, 0x13, 0x15, 0x19, 0x11, 0x0E], ['1'] = [0x04, 0x0C, 0x04, 0x04, 0x04, 0x04, 0x0E],
        ['2'] = [0x0E, 0x11, 0x01, 0x02, 0x04, 0x08, 0x1F], ['3'] = [0x1F, 0x02, 0x04, 0x02, 0x01, 0x11, 0x0E],
        ['4'] = [0x02, 0x06, 0x0A, 0x12, 0x1F, 0x02, 0x02], ['5'] = [0x1F, 0x10, 0x1E, 0x01, 0x01, 0x11, 0x0E],
        ['6'] = [0x06, 0x08, 0x10, 0x1E, 0x11, 0x11, 0x0E], ['7'] = [0x1F, 0x01, 0x02, 0x04, 0x08, 0x08, 0x08],
        ['8'] = [0x0E, 0x11, 0x11, 0x0E, 0x11, 0x11, 0x0E], ['9'] = [0x0E, 0x11, 0x11, 0x0F, 0x01, 0x02, 0x0C],
        ['.'] = [0x00, 0x00, 0x00, 0x00, 0x00, 0x0C, 0x0C], [','] = [0x00, 0x00, 0x00, 0x00, 0x04, 0x04, 0x08],
        ['!'] = [0x04, 0x04, 0x04, 0x04, 0x04, 0x00, 0x04], ['?'] = [0x0E, 0x11, 0x01, 0x06, 0x04, 0x00, 0x04],
        ['-'] = [0x00, 0x00, 0x00, 0x1F, 0x00, 0x00, 0x00], ['\''] = [0x04, 0x04, 0x08, 0x00, 0x00, 0x00, 0x00],
        [':'] = [0x00, 0x04, 0x04, 0x00, 0x04, 0x04, 0x00], ['"'] = [0x0A, 0x0A, 0x00, 0x00, 0x00, 0x00, 0x00],
    };
}
