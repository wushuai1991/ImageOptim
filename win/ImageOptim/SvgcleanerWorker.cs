namespace ImageOptim;

/// <summary>Svgcleaner：SVG 优化工具。</summary>
public sealed class SvgcleanerWorker : Worker
{
    private readonly bool _lossy;

    // 参数与 macOS 的 SvgcleanerWorker.m 保持一致。

    /// <summary>默认清理会裁剪坐标精度；标题、描述、版权、注释与编辑器信息属于元信息，不删。</summary>
    private static readonly string[] LossyArgs =
    {
        "--allow-bigger-file",
        "--remove-comments=no", "--remove-title=no", "--remove-desc=no", "--remove-metadata=no",
        "--remove-nonsvg-elements=no", "--remove-nonsvg-attributes=no",
    };

    /// <summary>只做不改变几何与颜色的结构清理，并把数值精度开到最大。</summary>
    private static readonly string[] LosslessArgs =
    {
        "--no-defaults",
        "--coordinates-precision=12", "--properties-precision=12",
        "--transforms-precision=12", "--paths-coordinates-precision=12",
        "--remove-declarations=yes", "--remove-unused-defs=yes", "--ungroup-groups=yes",
        "--remove-default-attributes=yes", "--remove-needless-attributes=yes", "--remove-xmlns-xlink-attribute=yes",
        "--trim-colors=yes", "--trim-paths=yes", "--use-implicit-cmds=yes", "--remove-dupl-cmd-in-paths=yes",
    };

    public SvgcleanerWorker(Job job, bool lossy) : base(job)
    {
        _lossy = lossy;
    }

    public override int SettingsIdentifier => _lossy ? 5 : 6;

    public override bool OptimizeFile(ImageFile file, string tempPath)
    {
        var exe = FindExecutable("svgcleaner");
        if (exe == null) return false;

        var args = new List<string>(_lossy ? LossyArgs : LosslessArgs) { file.Path, tempPath };

        int code = RunProcess(exe, args);
        if (code != 0)
            return false;

        return Job.SetFileOptimized(tempPath, "Svgcleaner");
    }
}
