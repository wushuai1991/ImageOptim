using System.Buffers.Binary;
using SkiaSharp;

namespace ImageOptim.Tests;

/// <summary>格式转换的像素级回归：旧实现按逻辑单位绘制，DPI≠96 的图会被放大裁切。</summary>
public sealed class JpegEncoderTests
{
    private static byte[] Chunk(string type, byte[] data)
    {
        var body = System.Text.Encoding.ASCII.GetBytes(type).Concat(data).ToArray();
        var length = new byte[4];
        BinaryPrimitives.WriteUInt32BigEndian(length, (uint)data.Length);
        uint crc = 0xFFFFFFFF;
        foreach (var b in body)
        {
            crc ^= b;
            for (int i = 0; i < 8; i++)
                crc = (crc >> 1) ^ (0xEDB88320 & (uint)-(int)(crc & 1));
        }
        var footer = new byte[4];
        BinaryPrimitives.WriteUInt32BigEndian(footer, ~crc);
        return length.Concat(body).Concat(footer).ToArray();
    }

    /// <summary>左半边全透明，右半边纯红；带 300 DPI 的 pHYs 块。</summary>
    private static byte[] CreatePng(int width, int height, ushort pixelsPerMeter = 11811)
    {
        using var bitmap = new SKBitmap(new SKImageInfo(width, height, SKColorType.Rgba8888, SKAlphaType.Unpremul));
        using (var canvas = new SKCanvas(bitmap))
        {
            canvas.Clear(SKColors.Transparent);
            using var paint = new SKPaint { Color = SKColors.Red };
            canvas.DrawRect(width / 2f, 0, width / 2f, height, paint);
        }
        using var image = SKImage.FromBitmap(bitmap);
        using var png = image.Encode(SKEncodedImageFormat.Png, 100);
        var bytes = png.ToArray();

        // 在 IEND 之前插入 pHYs（单位：像素/米，1 表示按 DPI 解释）
        var phys = new byte[9];
        BinaryPrimitives.WriteUInt32BigEndian(phys, pixelsPerMeter);
        BinaryPrimitives.WriteUInt32BigEndian(phys.AsSpan(4), pixelsPerMeter);
        phys[8] = 1;
        int iend = bytes.Length - 12;
        Assert.Equal("IEND", System.Text.Encoding.ASCII.GetString(bytes, iend + 4, 4));
        return bytes[..iend].Concat(Chunk("pHYs", phys)).Concat(bytes[iend..]).ToArray();
    }

    private static SKColor PixelAt(SKBitmap bitmap, int x, int y) => bitmap.GetPixel(x, y);

    [Theory]
    [InlineData(300)]
    [InlineData(144)]
    [InlineData(96)]
    [InlineData(72)]
    public void HighDpiPng_ConvertsAtOriginalPixelSize_WithWhiteBackground(ushort dpi)
    {
        int width = 48, height = 24;
        ushort ppm = (ushort)(dpi * 10000 / 254);
        var source = CreatePng(width, height, ppm);

        Assert.True(JpegEncoder.TryEncode(source, 90, out var jpeg));

        using var decoded = SKBitmap.Decode(jpeg);
        Assert.NotNull(decoded);
        Assert.Equal(width, decoded.Width);
        Assert.Equal(height, decoded.Height);

        // 透明区域铺白底（不会变成黑色），右半边保持红色且未被放大裁切
        var transparentCorner = PixelAt(decoded, 1, 1);
        Assert.True(transparentCorner.Red > 230 && transparentCorner.Green > 230 && transparentCorner.Blue > 230, transparentCorner.ToString());
        var rightCorner = PixelAt(decoded, width - 2, height - 2);
        Assert.True(rightCorner.Red > 200 && rightCorner.Green < 60 && rightCorner.Blue < 60, rightCorner.ToString());
    }

    [Fact]
    public void InvalidInput_ReturnsFalse()
    {
        Assert.False(JpegEncoder.TryEncode(new byte[] { 1, 2, 3 }, 80, out var jpeg));
        Assert.Empty(jpeg);
    }
}
