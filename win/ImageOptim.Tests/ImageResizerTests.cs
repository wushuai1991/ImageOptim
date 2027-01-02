using SkiaSharp;

namespace ImageOptim.Tests;

public sealed class ImageResizerTests
{
    [Theory]
    [InlineData(ResizeMode.Percent, 80, 1920, 1920, 1920, true, 2000, 1000, 1600, 800)]
    [InlineData(ResizeMode.Percent, 200, 1920, 1920, 1920, true, 2000, 1000, 2000, 1000)]
    [InlineData(ResizeMode.Percent, 200, 1920, 1920, 1920, false, 2000, 1000, 4000, 2000)]
    [InlineData(ResizeMode.LongEdge, 80, 800, 1920, 1920, true, 2000, 1000, 800, 400)]
    [InlineData(ResizeMode.LongEdge, 80, 800, 1920, 1920, true, 400, 300, 400, 300)]
    [InlineData(ResizeMode.Width, 80, 1920, 300, 1920, true, 1200, 900, 300, 225)]
    [InlineData(ResizeMode.Height, 80, 1920, 1920, 300, true, 1200, 900, 400, 300)]
    [InlineData(ResizeMode.Box, 80, 1920, 500, 500, true, 2000, 1000, 500, 250)]
    [InlineData(ResizeMode.Box, 80, 1920, 400, 800, true, 2000, 1000, 400, 200)]
    public void ComputeTarget_HandlesModes(ResizeMode mode, int percent, int longEdge, int width, int height, bool noUpscale,
        int srcW, int srcH, int expectedW, int expectedH)
    {
        var options = new ResizeOptions(mode, percent, longEdge, width, height, noUpscale, "Mitchell", 0);
        Assert.Equal((expectedW, expectedH), options.ComputeTarget(srcW, srcH));
    }

    [Fact]
    public void ComputeTarget_RespectsOrientationSwapForWidthMode()
    {
        // 存储 1000x500、EXIF 旋转 90°：显示尺寸是 500x1000，Width=800 应得到显示 800x1600，存储 1600x800
        var options = new ResizeOptions(ResizeMode.Width, 80, 1920, 800, 1920, false, "Mitchell", 0);
        Assert.Equal((1600, 800), options.ComputeTarget(1000, 500, orientationSwapped: true));
    }

    private static byte[] CreatePng(int width, int height)
    {
        using var bitmap = new SKBitmap(new SKImageInfo(width, height, SKColorType.Rgba8888, SKAlphaType.Unpremul));
        using (var canvas = new SKCanvas(bitmap))
        {
            canvas.Clear(SKColors.Transparent);
            using var paint = new SKPaint { Color = SKColors.Red };
            canvas.DrawRect(width / 2f, 0, width / 2f, height, paint);
        }
        using var image = SKImage.FromBitmap(bitmap);
        using var encoded = image.Encode(SKEncodedImageFormat.Png, 100);
        return encoded.ToArray();
    }

    [Fact]
    public void TryResize_PngPercent_ScalesAndKeepsAlpha()
    {
        var input = CreatePng(200, 100);
        var options = new ResizeOptions(ResizeMode.Percent, 50, 1920, 1920, 1920, true, "Mitchell", 0);

        var result = ImageResizer.TryResize(input, FileType.Png, FileType.Png, options, 80, out var output);

        Assert.Equal(ImageResizer.ResizeResult.Resized, result);
        using var decoded = SKBitmap.Decode(output);
        Assert.Equal(100, decoded.Width);
        Assert.Equal(50, decoded.Height);
        // 左半边仍透明，右半边仍是红色
        Assert.True(decoded.GetPixel(2, 2).Alpha < 20);
        var red = decoded.GetPixel(96, 45);
        Assert.True(red.Red > 200 && red.Green < 60 && red.Alpha > 230);
    }

    [Fact]
    public void TryResize_ToJpeg_FlattensAlphaOnWhite()
    {
        var input = CreatePng(200, 100);
        var options = new ResizeOptions(ResizeMode.LongEdge, 80, 50, 1920, 1920, true, "Mitchell", 85);

        var result = ImageResizer.TryResize(input, FileType.Png, FileType.Jpeg, options, 80, out var output);

        Assert.Equal(ImageResizer.ResizeResult.Resized, result);
        using var decoded = SKBitmap.Decode(output);
        Assert.Equal(50, decoded.Width);
        Assert.Equal(25, decoded.Height);
        var white = decoded.GetPixel(2, 2);
        Assert.True(white.Red > 220 && white.Green > 220 && white.Blue > 220);
    }

    [Fact]
    public void TryResize_NoUpscale_ReturnsUnchanged()
    {
        var input = CreatePng(100, 50);
        var options = new ResizeOptions(ResizeMode.Percent, 200, 1920, 1920, 1920, true, "Mitchell", 0);
        Assert.Equal(ImageResizer.ResizeResult.Unchanged, ImageResizer.TryResize(input, FileType.Png, FileType.Png, options, 80, out _));
    }

    [Fact]
    public void TryResize_InvalidInput_ReturnsFailed()
    {
        var options = new ResizeOptions(ResizeMode.Percent, 50, 1920, 1920, 1920, true, "Mitchell", 0);
        Assert.Equal(ImageResizer.ResizeResult.Failed, ImageResizer.TryResize(new byte[] { 1, 2, 3 }, FileType.Png, FileType.Png, options, 80, out _));
    }
}
