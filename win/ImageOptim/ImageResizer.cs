using SkiaSharp;

namespace ImageOptim;

public enum ResizeMode
{
    Percent = 0,
    LongEdge = 1,
    Width = 2,
    Height = 3,
    Box = 4,
}

/// <summary>
/// 像素尺寸缩放选项（与 macOS 的 ResizeGeometry 保持一致）。
/// 只改尺寸、保持宽高比；NoUpscale 为 true 时不放大。
/// </summary>
internal readonly record struct ResizeOptions(
    ResizeMode Mode,
    int Percent,
    int LongEdge,
    int Width,
    int Height,
    bool NoUpscale,
    string Filter,
    int Quality)
{
    public static ResizeOptions FromPreferences(Preferences prefs) => new(
        prefs.ResizeMode,
        prefs.ResizePercent,
        prefs.ResizeLongEdge,
        prefs.ResizeWidth,
        prefs.ResizeHeight,
        prefs.ResizeNoUpscale,
        prefs.ResizeFilter,
        prefs.ResizeQuality);

    /// <summary>计算缩放后的存储像素尺寸；orientationSwapped 表示 EXIF 方向使显示宽高与存储相反。</summary>
    public (int Width, int Height) ComputeTarget(int srcWidth, int srcHeight, bool orientationSwapped = false)
    {
        if (srcWidth <= 0 || srcHeight <= 0)
            return (srcWidth, srcHeight);

        // Width/Height 指显示方向上的宽高；旋转 90° 的图要换回来再算
        int displayWidth = orientationSwapped ? srcHeight : srcWidth;
        int displayHeight = orientationSwapped ? srcWidth : srcHeight;

        double scale;
        switch (Mode)
        {
            case ResizeMode.Percent:
                scale = Math.Max(1, Percent) / 100.0;
                break;
            case ResizeMode.LongEdge:
                scale = LongEdge > 0 ? (double)Math.Max(1, LongEdge) / Math.Max(displayWidth, displayHeight) : 1.0;
                break;
            case ResizeMode.Width:
                scale = Width > 0 ? (double)Width / displayWidth : 1.0;
                break;
            case ResizeMode.Height:
                scale = Height > 0 ? (double)Height / displayHeight : 1.0;
                break;
            case ResizeMode.Box:
                scale = Width > 0 && Height > 0
                    ? Math.Min((double)Width / displayWidth, (double)Height / displayHeight)
                    : 1.0;
                break;
            default:
                scale = 1.0;
                break;
        }

        if (NoUpscale && scale > 1.0)
            scale = 1.0;
        scale = Math.Clamp(scale, 0.0001, 16.0);

        int targetDisplayWidth = Math.Max(1, (int)Math.Round(displayWidth * scale, MidpointRounding.AwayFromZero));
        int targetDisplayHeight = Math.Max(1, (int)Math.Round(displayHeight * scale, MidpointRounding.AwayFromZero));
        return orientationSwapped ? (targetDisplayHeight, targetDisplayWidth) : (targetDisplayWidth, targetDisplayHeight);
    }

    public int SettingsIdentifier()
    {
        unchecked
        {
            int hash = (int)Mode;
            hash = hash * 31 + Percent;
            hash = hash * 31 + LongEdge;
            hash = hash * 31 + Width;
            hash = hash * 31 + Height;
            hash = hash * 31 + (NoUpscale ? 1 : 0);
            hash = hash * 31 + Filter.GetHashCode(StringComparison.OrdinalIgnoreCase);
            hash = hash * 31 + Quality;
            return hash;
        }
    }

    public string Describe()
    {
        string core = Mode switch
        {
            ResizeMode.Percent => $"{Percent}%",
            ResizeMode.LongEdge => $"long {LongEdge}px",
            ResizeMode.Width => $"{Width}px wide",
            ResizeMode.Height => $"{Height}px high",
            ResizeMode.Box => $"fit {Width}x{Height}",
            _ => "",
        };
        return $"Resize {core}";
    }
}

/// <summary>
/// 用 SkiaSharp 按像素缩放并编码。缩放始终保持宽高比；透明背景仅在输出 JPEG 时铺白。
/// </summary>
internal static class ImageResizer
{
    public enum ResizeResult
    {
        Failed,
        Unchanged,
        Resized,
    }

    /// <summary>解码 input 并按选项缩放到同格式（PNG/JPEG）或指定目标格式，返回编码后的字节。</summary>
    public static ResizeResult TryResize(byte[] input, FileType sourceType, FileType outputType, ResizeOptions options, int fallbackQuality, out byte[] output)
    {
        output = Array.Empty<byte>();
        try
        {
            using var data = SKData.CreateCopy(input);
            using var codec = SKCodec.Create(data);
            if (codec == null)
                return ResizeResult.Failed;

            bool swapped = IsOrientationSwapped(codec.EncodedOrigin);
            var (targetWidth, targetHeight) = options.ComputeTarget(codec.Info.Width, codec.Info.Height, swapped);
            if (targetWidth == codec.Info.Width && targetHeight == codec.Info.Height)
                return ResizeResult.Unchanged;

            using var source = SKBitmap.Decode(codec);
            if (source == null)
                return ResizeResult.Failed;

            using var resized = ResizeBitmap(source, targetWidth, targetHeight, options.Filter);
            if (resized == null)
                return ResizeResult.Failed;

            int quality = options.Quality > 0 ? options.Quality : fallbackQuality;
            using var image = SKImage.FromBitmap(resized);

            if (outputType == FileType.Jpeg)
                return EncodeJpeg(image, quality, out output) ? ResizeResult.Resized : ResizeResult.Failed;

            using var encoded = image.Encode(SKEncodedImageFormat.Png, 100);
            if (encoded == null || encoded.Size == 0)
                return ResizeResult.Failed;
            output = encoded.ToArray();
            return ResizeResult.Resized;
        }
        catch (Exception)
        {
            return ResizeResult.Failed;
        }
    }

    private static bool IsOrientationSwapped(SKEncodedOrigin origin)
        => origin is SKEncodedOrigin.LeftTop or SKEncodedOrigin.RightTop or SKEncodedOrigin.RightBottom or SKEncodedOrigin.LeftBottom;

    private static SKBitmap? ResizeBitmap(SKBitmap source, int width, int height, string filter)
    {
        var info = new SKImageInfo(width, height, SKColorType.Rgba8888, source.AlphaType);
        var sampling = filter.ToLowerInvariant() switch
        {
            "nearest" => new SKSamplingOptions(SKFilterMode.Nearest, SKMipmapMode.None),
            "linear" => new SKSamplingOptions(SKFilterMode.Linear, SKMipmapMode.None),
            "catmullrom" => new SKSamplingOptions(SKCubicResampler.CatmullRom),
            _ => new SKSamplingOptions(SKCubicResampler.Mitchell),
        };
        return source.Resize(info, sampling);
    }

    private static bool EncodeJpeg(SKImage image, int quality, out byte[] jpeg)
    {
        jpeg = Array.Empty<byte>();
        int width = image.Width;
        int height = image.Height;
        var info = new SKImageInfo(width, height, SKColorType.Rgba8888, SKAlphaType.Opaque);
        using var flattened = new SKBitmap(info);
        using (var canvas = new SKCanvas(flattened))
        {
            canvas.Clear(SKColors.White);
            canvas.DrawImage(image, 0, 0, new SKSamplingOptions(SKFilterMode.Nearest, SKMipmapMode.None));
            canvas.Flush();
        }
        using var flatImage = SKImage.FromBitmap(flattened);
        using var data = flatImage.Encode(SKEncodedImageFormat.Jpeg, Math.Clamp(quality, 1, 100));
        if (data == null || data.Size == 0)
            return false;
        jpeg = data.ToArray();
        return true;
    }
}
