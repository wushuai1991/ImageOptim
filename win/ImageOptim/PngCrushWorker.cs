using System.IO;

namespace ImageOptim;

/// <summary>pngcrush：PNG 无损优化工具。</summary>
public sealed class PngCrushWorker : Worker
{
    private readonly bool _strip;
    private readonly bool _brute;
    private readonly bool _lossy;

    public PngCrushWorker(Job job, int level, Preferences prefs) : base(job)
    {
        _strip = prefs.PngOutRemoveChunks;
        _brute = level >= 6;
        _lossy = prefs.LossyEnabled;
    }

    public override int SettingsIdentifier => (_strip ? 1 : 0) + (_brute ? 2 : 0) + (_lossy ? 4 : 0);

    public override bool MakesNonOptimizingModifications => _strip;

    public override bool OptimizeFile(ImageFile file, string tempPath)
    {
        var exe = FindExecutable("pngcrush");
        if (exe == null) return false;

        var args = new List<string> { "-nofilecheck", "-bail", "-reduce", "-cc" };
        // -blacken 会改写全透明像素的颜色值，严格说不是无损
        if (_lossy)
            args.Add("-blacken");
        if (_strip)
        {
            args.Insert(0, "-rem");
            args.Insert(1, "alla");
        }
        if (file.IsSmall || (_brute && !file.IsLarge))
            args.Insert(0, "-brute");

        args.Add("--");
        args.Add(file.Path);
        args.Add(tempPath);

        int code = RunProcess(exe, args);
        if (code != 0)
            return false;

        if (!File.Exists(tempPath) || new FileInfo(tempPath).Length <= 70)
            return false;

        // pngcrush 会丢掉 eXIf 等块，保留元信息时从输入补回
        if (!_strip && !ImageMetadata.TryCopyToPng(file.Path, tempPath))
            return false;

        return Job.SetFileOptimized(tempPath, "Pngcrush");
    }
}
