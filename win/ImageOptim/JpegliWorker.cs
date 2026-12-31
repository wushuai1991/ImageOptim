using System.IO;

namespace ImageOptim;

/// <summary>
/// jpegli：Google/libjxl 项目的现代 JPEG 编码器。
/// 在视觉质量下可比 MozJPEG 提供更高压缩率，作为 JPEG 有损压缩的首选工具。
/// 它总是重新编码像素，没有无损模式，因此契约要求 lossyEnabled 才会加入工具链。
///
/// 命令行工具名：cjpegli.exe（来自 libjxl 官方 Windows 静态构建）
/// </summary>
public sealed class JpegliWorker : Worker
{
    private readonly int _quality;
    private readonly bool _strip;

    public JpegliWorker(Job job, Preferences prefs) : base(job)
    {
        _quality = prefs.JpegOptimMaxQuality;
        _strip = prefs.JpegTranStripAll;
    }

    public override int SettingsIdentifier => _quality * 2 + (_strip ? 1 : 0);

    /// <summary>jpegli 重新编码 JPEG，像素会变化。</summary>
    public override bool MakesNonOptimizingModifications => true;

    public override bool OptimizeFile(ImageFile file, string tempPath)
    {
        var exe = FindExecutable("cjpegli");
        if (exe == null) return false;

        // cjpegli 用法：cjpegli <input> <output> [-q <quality>] [--chroma_subsampling=<value>]
        // 参考：https://github.com/libjxl/libjxl/blob/main/tools/cjpegli.cc
        var args = new List<string>
        {
            file.Path,
            tempPath,
            "-q", _quality.ToString(),
        };

        // 高质量段（>=90）建议保持 4:4:4 子采样以最大化保真；低质量段允许默认 4:2:0
        if (_quality >= 90)
        {
            args.Add("--chroma_subsampling=444");
        }

        int code = RunProcess(exe, args);
        if (code != 0)
            return false;

        if (!File.Exists(tempPath) || new FileInfo(tempPath).Length == 0)
            return false;

        // cjpegli 只写 ICC，会丢掉 EXIF（含拍摄方向）、XMP、IPTC 等，需从输入补回
        if (!_strip)
            ImageMetadata.CopyToJpeg(file.Path, tempPath, includeIcc: true);

        return Job.SetFileOptimized(tempPath, "jpegli");
    }
}
