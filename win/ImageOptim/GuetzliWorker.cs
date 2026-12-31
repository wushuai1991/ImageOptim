using System.IO;
using System.Windows.Media;
using System.Windows.Media.Imaging;

namespace ImageOptim;

/// <summary>Guetzli：JPEG 有损优化工具（极慢）。</summary>
public sealed class GuetzliWorker : Worker
{
    private readonly int _quality;
    private readonly bool _strip;

    public GuetzliWorker(Job job, Preferences prefs) : base(job)
    {
        // Guetzli 没有无损模式，契约要求 lossyEnabled 才会走到这里
        _quality = Math.Max(84, prefs.JpegOptimMaxQuality);
        _strip = prefs.JpegTranStripAll;
    }

    public override int SettingsIdentifier => _quality * 2 + (_strip ? 1 : 0);

    public override bool MakesNonOptimizingModifications => true;

    public override bool OptimizeFile(ImageFile file, string tempPath)
    {
        var exe = FindExecutable("guetzli");
        if (exe == null) return false;

        bool smallFile = file.IsSmall;

        // Guetzli 按 sRGB 理解输入：带 ICC 的 JPEG（AdobeRGB、CMYK 等）直接喂进去会偏色，
        // CMYK 甚至直接报错。macOS 版用 NSBitmapImageRep 先转 sRGB，这里用 WPF/WIC 做等价处理。
        string? preparedInput = PrepareSrgbPng(file.Path);
        string inputPath = preparedInput ?? file.Path;

        try
        {
            var args = new List<string>
            {
                "--quality", _quality.ToString(),
                "--memlimit", smallFile ? "2000" : "6000",
                inputPath, tempPath,
            };

            // Guetzli 极慢且耗内存，使用较长超时
            int code = RunProcess(exe, args, timeoutMs: 30 * 60 * 1000);
            if (code != 0)
                return false;

            // guetzli 不输出任何元信息。输入已转成 sRGB 时不能再套原图的色彩配置
            if (!_strip)
                ImageMetadata.CopyToJpeg(file.Path, tempPath, includeIcc: preparedInput == null);

            return Job.SetFileOptimized(tempPath, "Guetzli");
        }
        finally
        {
            if (preparedInput != null)
            {
                try { File.Delete(preparedInput); }
                catch (Exception ex) { Log.Info($"清理 Guetzli 预处理临时文件失败 {preparedInput}: {ex.Message}"); }
            }
        }
    }

    /// <summary>
    /// 把输入解码后转成 sRGB 再存成临时 PNG，供 guetzli 使用。
    /// 只在"确实带色彩信息"或"本身就是 CMYK"时才转：无 ICC 的普通 JPEG 按 sRGB 处理即可，
    /// 不必为它多解码一次（大图解码很吃内存和时间）。
    /// 返回 null 表示不需要/无法预处理，调用方回退原文件。
    /// </summary>
    private static string? PrepareSrgbPng(string sourcePath)
    {
        string? pngPath = null;
        try
        {
            using var input = File.OpenRead(sourcePath);
            var decoder = BitmapDecoder.Create(input, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);
            var frame = decoder.Frames[0];

            bool isCmyk = frame.Format == PixelFormats.Cmyk32;
            var sourceContext = frame.ColorContexts?.FirstOrDefault();
            if (!isCmyk && sourceContext == null)
                return null; // 当作 sRGB，直接用原文件

            // ColorContext(PixelFormats.Bgra32) 就是 sRGB 目标配置
            var destinationContext = new ColorContext(PixelFormats.Bgra32);
            BitmapSource converted = new ColorConvertedBitmap(
                frame,
                sourceContext ?? destinationContext,
                destinationContext,
                PixelFormats.Bgra32);

            pngPath = Path.Combine(Path.GetTempPath(), $"ImageOptim.guetzli.{Guid.NewGuid():N}.png");
            var encoder = new PngBitmapEncoder();
            encoder.Frames.Add(BitmapFrame.Create(converted));
            using (var output = File.Create(pngPath))
                encoder.Save(output);

            return pngPath;
        }
        catch (Exception ex)
        {
            // 预处理是"锦上添花"：失败就回退原文件，不能因此让整个文件判为优化失败
            Log.Warn($"Guetzli 输入转 sRGB 失败，回退原文件 {sourcePath}: {ex.Message}");
            if (pngPath != null)
            {
                try { File.Delete(pngPath); }
                catch (Exception cleanupEx) { Log.Info($"清理 Guetzli 临时文件失败 {pngPath}: {cleanupEx.Message}"); }
            }
            return null;
        }
    }
}
