using System.IO;

namespace ImageOptim;

/// <summary>
/// 像素尺寸缩放（有损预处理）：解码原图、按比例/长边/宽高缩放后同格式重新编码，后续工具基于缩放结果继续优化。
/// 与 macOS 的 ResizeWorker 对应；转 JPEG 时由 JpegConvertWorker 一步完成缩放+转换。
/// </summary>
public sealed class ResizeWorker : Worker
{
    private readonly ResizeOptions _options;
    private readonly int _fallbackQuality;
    private readonly bool _strip;

    public ResizeWorker(Job job, Preferences prefs) : base(job)
    {
        _options = ResizeOptions.FromPreferences(prefs);
        _fallbackQuality = prefs.JpegOptimMaxQuality;
        _strip = prefs.JpegTranStripAll;
    }

    public override int SettingsIdentifier => 9500 + _options.SettingsIdentifier();

    public override bool MakesNonOptimizingModifications => true;

    public override bool IsIdempotent => false;

    public override bool OptimizeFile(ImageFile file, string tempPath)
    {
        if (Job.Cancellation.IsCancellationRequested)
            return false;

        byte[] input;
        try
        {
            input = File.ReadAllBytes(file.Path);
        }
        catch (Exception ex)
        {
            Log.Warn($"读取 {file.Path} 失败: {ex.Message}");
            return false;
        }

        var result = ImageResizer.TryResize(input, file.Type, file.Type, _options, _fallbackQuality, out var output);
        if (result != ImageResizer.ResizeResult.Resized)
            return false;

        File.WriteAllBytes(tempPath, output);

        if (!_strip)
        {
            if (file.Type == FileType.Jpeg)
                ImageMetadata.CopyToJpeg(file.Path, tempPath, includeIcc: true);
            else if (file.Type == FileType.Png && !ImageMetadata.TryCopyToPng(file.Path, tempPath))
                return false;
        }

        // 缩小尺寸是目的，即使字节数没有更小也要采纳
        return Job.SetFileOptimized(tempPath, _options.Describe(), force: true);
    }
}
