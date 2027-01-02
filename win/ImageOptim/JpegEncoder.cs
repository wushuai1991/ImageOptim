using SkiaSharp;

namespace ImageOptim;

/// <summary>
/// 用 SkiaSharp 按像素坐标把图片编码成 JPEG，替代 WPF 的 RenderTargetBitmap 路径：
/// 后者按逻辑单位绘制，源图 DPI 不是 96 时会被放大裁切。
/// 与 macOS 的 JpegConvertWorker 对齐：不做色彩空间转换，透明区域铺白底。
/// </summary>
internal static class JpegEncoder
{
    /// <summary>解码 <paramref name="input"/> 并编码为 JPEG，失败返回 false。</summary>
    public static bool TryEncode(byte[] input, int quality, out byte[] jpeg)
    {
        jpeg = Array.Empty<byte>();
        try
        {
            using var source = SKBitmap.Decode(input);
            return source != null && TryEncode(source, quality, out jpeg);
        }
        catch (Exception)
        {
            // 输入不是可识别的图片或已损坏：SkiaSharp 对部分坏数据直接抛异常
            return false;
        }
    }

    public static bool TryEncode(SKBitmap source, int quality, out byte[] jpeg)
    {
        jpeg = Array.Empty<byte>();
        int width = source.Width;
        int height = source.Height;
        if (width <= 0 || height <= 0)
            return false;

        // JPEG 没有透明通道：先铺白底再按 1:1 像素绘制，避免透明区域变成黑色
        var info = new SKImageInfo(width, height, SKColorType.Rgba8888, SKAlphaType.Opaque);
        using var flattened = new SKBitmap(info);
        using (var canvas = new SKCanvas(flattened))
        {
            canvas.Clear(SKColors.White);
            // 1:1 像素拷贝，不需要任何采样缩放
            canvas.DrawBitmap(source, 0, 0, new SKSamplingOptions(SKFilterMode.Nearest, SKMipmapMode.None));
            canvas.Flush();
        }

        using var image = SKImage.FromBitmap(flattened);
        using var data = image.Encode(SKEncodedImageFormat.Jpeg, Math.Clamp(quality, 1, 100));
        if (data == null || data.Size == 0)
            return false;

        jpeg = data.ToArray();
        return true;
    }
}
