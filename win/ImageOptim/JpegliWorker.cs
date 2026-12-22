using System.IO;

namespace ImageOptim;

/// <summary>
/// jpegli：Google/libjxl 项目的现代 JPEG 编码器。
/// 在视觉质量下可比 MozJPEG 提供更高压缩率，作为 JPEG 优化的首选工具。
///
/// 命令行工具名：cjpegli.exe（来自 libjxl 官方 Windows 静态构建）
/// </summary>
public sealed class JpegliWorker : Worker
{
    private readonly int _quality;

    public JpegliWorker(Job job, Preferences prefs) : base(job)
    {
        // 与 JpegOptim 保持一致：启用有损时使用用户设定的最大质量；否则用较高质量（92）近视觉无损
        _quality = prefs.LossyEnabled ? prefs.JpegOptimMaxQuality : 92;
    }

    /// <summary>
    /// 只跟质量有关。原实现在键里塞了 strip 位，但 cjpegli 没有剥离元数据的开关（见下），
    /// 那一位会把"改剥离设置"错误地算成换了一套工具链，白丢一次缓存。
    /// </summary>
    public override int SettingsIdentifier => _quality;

    /// <summary>jpegli 重新编码 JPEG，属于视觉近无损但字节层面有变化。</summary>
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

        // cjpegli 没有剥离元数据的开关，它会按内置策略处理 EXIF/ICC（默认保留 ICC）。
        // "剥离元数据"由阶段二的无损工具兜底：jpegtran 用 -copy none 从 jpegli 的产物里清一遍
        // （体积通常还会再小一点）。若用户关掉了 jpegtran，元数据会随 jpegli 的产物保留。

        int code = RunProcess(exe, args);
        if (code != 0)
            return false;

        if (!File.Exists(tempPath) || new FileInfo(tempPath).Length == 0)
            return false;

        return Job.SetFileOptimized(tempPath, "jpegli");
    }
}
