namespace ImageOptim;

/// <summary>MozJPEG（jpegtran）：JPEG 无损优化工具。</summary>
public sealed class JpegtranWorker : Worker
{
    private readonly bool _strip;
    private readonly bool _progressive;

    public JpegtranWorker(Job job, Preferences prefs, bool progressive = false) : base(job)
    {
        _strip = prefs.JpegTranStripAll;
        _progressive = progressive;
    }

    public override int SettingsIdentifier => (_strip ? 2 : 0) + (_progressive ? 1 : 0);

    public override bool OptimizeFile(ImageFile file, string tempPath)
    {
        var exe = FindExecutable("jpegtran");
        if (exe == null) return false;

        var args = new List<string> { "-optimize" };
        if (_progressive)
        {
            // 只改熵编码与扫描组织方式，不碰 DCT 系数，仍然是无损
            args.Add("-progressive");
        }
        args.AddRange(new[] { "-copy", _strip ? "none" : "all", "-outfile", tempPath, file.Path });

        int code = RunProcess(exe, args);
        if (code != 0)
            return false;

        return Job.SetFileOptimized(tempPath, _progressive ? "MozJPEG progressive" : "MozJPEG");
    }
}
