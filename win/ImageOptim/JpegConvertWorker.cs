using System.IO;

namespace ImageOptim;

/// <summary>
/// 把 PNG / BMP / WebP 转成 JPEG（SkiaSharp 编码，进程内完成，按像素 1:1 输出，不受图片 DPI 影响）。
/// SkiaSharp 无法解码时退到 Tools\dwebp.exe 解码成 PNG 再继续。
/// 与 macOS 的 JpegConvertWorker 对应：产物类型是 JPEG，
/// Job 保存时会因为「产物类型 ≠ 原图类型」改走「另存 .jpg」分支。
/// </summary>
public sealed class JpegConvertWorker : Worker
{
    private readonly int _quality;
    private readonly bool _strip;
    private readonly ResizeOptions? _resize;

    public JpegConvertWorker(Job job, Preferences prefs) : base(job)
    {
        // 与 macOS 版一致：复用「JPEG 质量」设置，不额外引入一个质量参数
        _quality = Math.Clamp(prefs.JpegOptimMaxQuality, 1, 100);
        _strip = prefs.JpegTranStripAll;
        _resize = prefs.ResizeEnabled ? ResizeOptions.FromPreferences(prefs) : null;
    }

    public override int SettingsIdentifier => 9000 + _quality * 2 + (_strip ? 1 : 0) + (_resize?.SettingsIdentifier() ?? 0) * 7;

    /// <summary>转换不是幂等优化：不能因为产物体积与上次相同就跳过。</summary>
    public override bool IsIdempotent => false;

    public override bool OptimizeFile(ImageFile file, string tempPath)
    {
        if (Job.Cancellation.IsCancellationRequested)
            return false;

        // 动画 WebP 转成静态 JPEG 会静默丢掉动效，直接跳过并说明原因
        if (file.Type == FileType.Webp && ImageFile.IsAnimatedWebP(file.Path))
        {
            Job.SetError("动画 WebP 不支持转换（会丢失动效）");
            return false;
        }

        var jpeg = EncodeFile(file.Path, file.Type, _quality);
        if (jpeg == null)
        {
            // SkiaSharp 解不了时退到 dwebp（例如损坏的系统解码器场景）
            var decoded = DecodeWithDwebp(file.Path);
            if (decoded != null)
            {
                try
                {
                    jpeg = EncodeFile(decoded, FileType.Png, _quality);
                }
                finally
                {
                    TryDelete(decoded);
                }
            }
        }

        if (jpeg == null)
        {
            Job.SetError("当前系统无法解码该 WebP（未安装 dwebp，或文件已损坏）");
            return false;
        }

        File.WriteAllBytes(tempPath, jpeg);

        if (!File.Exists(tempPath) || new FileInfo(tempPath).Length == 0)
            return false;

        if (!_strip)
            ImageMetadata.CopyToJpeg(file.Path, tempPath, includeIcc: true);

        var toolName = file.Type switch
        {
            FileType.Bmp => "BMP→JPEG",
            FileType.Webp => "WebP→JPEG",
            _ => "PNG→JPEG",
        };
        // force：转换为 JPEG 后体积变大也照常采纳（换格式才是目的）
        return Job.SetFileOptimized(tempPath, toolName, FileType.Jpeg, force: true);
    }

    private byte[]? EncodeFile(string path, FileType sourceType, int quality)
    {
        try
        {
            var input = File.ReadAllBytes(path);
            if (_resize != null)
            {
                // 缩放与格式转换合并为一次解码/编码，避免二次有损
                var result = ImageResizer.TryResize(input, sourceType, FileType.Jpeg, _resize.Value, quality, out var resized);
                if (result == ImageResizer.ResizeResult.Resized)
                    return resized;
                if (result == ImageResizer.ResizeResult.Failed)
                    return null;
            }
            return JpegEncoder.TryEncode(input, quality, out var jpeg) ? jpeg : null;
        }
        catch (Exception ex)
        {
            Log.Warn($"解码 {path} 失败: {ex.Message}");
            return null;
        }
    }

    /// <summary>SkiaSharp 解码失败时的兜底：调 libwebp 的 dwebp 解成 PNG。</summary>
    private string? DecodeWithDwebp(string sourcePath)
    {
        var exe = FindExecutable("dwebp");
        if (exe == null)
        {
            Log.Warn("系统缺少 WebP 解码器，且 Tools 目录下没有 dwebp.exe");
            return null;
        }

        var output = System.IO.Path.Combine(System.IO.Path.GetTempPath(), $"ImageOptim.dwebp.{Guid.NewGuid():N}.png");
        int code = RunProcess(exe, new[] { sourcePath, "-o", output });
        if (code != 0 || !File.Exists(output) || new FileInfo(output).Length == 0)
        {
            Log.Warn($"dwebp 失败（exit={code}）: {sourcePath}");
            TryDelete(output);
            return null;
        }

        return output;
    }

    private static void TryDelete(string path)
    {
        try
        {
            if (File.Exists(path))
                File.Delete(path);
        }
        catch (Exception ex)
        {
            // 临时文件清理失败不影响结果
            Log.Info($"删除临时文件失败 {path}: {ex.Message}");
        }
    }
}
