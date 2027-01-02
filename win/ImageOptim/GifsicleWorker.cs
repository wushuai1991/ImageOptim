using System.IO;

namespace ImageOptim;

/// <summary>Gifsicle：GIF 优化工具。</summary>
public sealed class GifsicleWorker : Worker
{
    private readonly bool _interlace;
    private readonly int _quality;
    private readonly ResizeOptions? _resize;

    public GifsicleWorker(Job job, bool interlace, int quality, Preferences? prefs = null, bool resize = false) : base(job)
    {
        _interlace = interlace;
        _quality = quality;
        _resize = resize && prefs != null ? ResizeOptions.FromPreferences(prefs) : null;
    }

    public override int SettingsIdentifier => (_interlace ? 1 : 0) + 2 * _quality + (_resize?.SettingsIdentifier() ?? 0) * 13;

    public override bool OptimizeFile(ImageFile file, string tempPath)
    {
        var exe = FindExecutable("gifsicle");
        if (exe == null) return false;

        var args = new List<string>
        {
            "-o", tempPath,
            _interlace ? "--interlace" : "--no-interlace",
            "-O3", "--careful",
            "--same-delay", "--same-loopcount", "--no-warnings",
        };

        bool isLossy = _quality < 100;
        if (isLossy)
        {
            double loss = Math.Pow(100 - _quality, 1.8) / 5.0;
            if (file.IsSmall)
                loss = 1 + loss / 8;
            else if (!file.IsLarge)
                loss = 1 + loss / 2;
            args.Insert(0, $"--lossy={(int)loss}");
        }

        if (_resize is { } resize)
        {
            string factor = ((Math.Clamp(resize.Percent, 1, 10000) / 100.0)).ToString("0.####", System.Globalization.CultureInfo.InvariantCulture);
            switch (resize.Mode)
            {
                case ResizeMode.Percent when factor != "1":
                    if (!(resize.NoUpscale && resize.Percent > 100))
                        args.InsertRange(0, new[] { "--scale", factor });
                    break;
                case ResizeMode.LongEdge:
                    args.InsertRange(0, new[] { "--resize-fit", $"{Math.Max(1, resize.LongEdge)}x{Math.Max(1, resize.LongEdge)}" });
                    break;
                case ResizeMode.Width:
                    args.InsertRange(0, new[] { "--resize-width", Math.Max(1, resize.Width).ToString() });
                    break;
                case ResizeMode.Height:
                    args.InsertRange(0, new[] { "--resize-height", Math.Max(1, resize.Height).ToString() });
                    break;
                case ResizeMode.Box:
                    args.InsertRange(0, new[] { "--resize-fit", $"{Math.Max(1, resize.Width)}x{Math.Max(1, resize.Height)}" });
                    break;
            }
        }

        args.Add("--");
        args.Add(file.Path);

        int code = RunProcess(exe, args);
        if (code != 0)
            return false;

        if (!File.Exists(tempPath))
            return false;

        string toolName = isLossy ? "Giflossy" : (_resize != null ? "Gifsicle resize" : (_interlace ? "Gifsicle interlaced" : "Gifsicle"));

        if (isLossy)
        {
            long outSize = new FileInfo(tempPath).Length;
            bool significantlySmaller = outSize * (105 + (100 - _quality) / 2) / 100 < file.ByteSize;
            if (!significantlySmaller)
                return false;
        }

        return Job.SetFileOptimized(tempPath, toolName, force: _resize != null);
    }
}
