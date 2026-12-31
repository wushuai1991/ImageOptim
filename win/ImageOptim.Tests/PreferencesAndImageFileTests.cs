namespace ImageOptim.Tests;

/// <summary>
/// 偏好副本（取消不污染运行中设置）与短文件类型识别的回归测试。
/// </summary>
public sealed class PreferencesAndImageFileTests : IDisposable
{
    private readonly string _dir = Path.Combine(Path.GetTempPath(), "ImageOptim.SettingsTests." + Guid.NewGuid().ToString("N"));

    public PreferencesAndImageFileTests()
    {
        Directory.CreateDirectory(_dir);
    }

    public void Dispose()
    {
        try
        {
            if (Directory.Exists(_dir))
                Directory.Delete(_dir, recursive: true);
        }
        catch (IOException)
        {
        }
    }

    [Fact]
    public void Clone_IsIndependent_AndCopyFromCopiesAllValues()
    {
        var original = new Preferences { LossyEnabled = false, JpegOptimMaxQuality = 80, ConvertToJpegEnabled = false };
        var edited = original.Clone();

        edited.LossyEnabled = true;
        edited.JpegOptimMaxQuality = 95;
        edited.ConvertToJpegEnabled = true;

        Assert.False(original.LossyEnabled, "修改副本不能影响原对象");
        Assert.Equal(80, original.JpegOptimMaxQuality);
        Assert.False(original.ConvertToJpegEnabled);

        original.CopyFrom(edited);

        Assert.True(original.LossyEnabled);
        Assert.Equal(95, original.JpegOptimMaxQuality);
        Assert.True(original.ConvertToJpegEnabled);
    }

    [Fact]
    public void FromPath_DetectsShortSvgWithoutTwelveByteHeader()
    {
        var path = Path.Combine(_dir, "tiny.svg");
        File.WriteAllText(path, "<svg/>");

        var file = ImageFile.FromPath(path);

        Assert.Equal(FileType.Svg, file.Type);
        Assert.Equal(6, file.ByteSize);
    }

    [Fact]
    public void FromPath_DetectsShortBmp()
    {
        var path = Path.Combine(_dir, "tiny.bmp");
        File.WriteAllBytes(path, new byte[] { (byte)'B', (byte)'M', 0, 0, 0, 0 });

        var file = ImageFile.FromPath(path);

        Assert.Equal(FileType.Bmp, file.Type);
    }

    [Fact]
    public void FromPath_TooShortIsUnknown()
    {
        var path = Path.Combine(_dir, "tiny.bin");
        File.WriteAllBytes(path, new byte[] { 1, 2, 3 });

        var file = ImageFile.FromPath(path);

        Assert.Equal(FileType.Unknown, file.Type);
    }

    [Fact]
    public void Defaults_EnableLossyAndJpegConvertToSubdirAndRemoveOriginal()
    {
        var prefs = new Preferences();

        Assert.True(prefs.LossyEnabled);
        Assert.Equal(JpegToolMode.Jpegli, prefs.JpegToolMode);
        Assert.True(prefs.ConvertToJpegEnabled);
        Assert.True(prefs.ConvertToJpegRemoveOriginal);
        Assert.True(prefs.ConvertToJpegOutputDir);
    }

    [Fact]
    public void Defaults_KeepMetadata()
    {
        var prefs = new Preferences();

        Assert.False(prefs.JpegTranStripAll);
        Assert.False(prefs.PngOutRemoveChunks);
    }

    [Fact]
    public void Migrate_ResetsOldStripDefaultsOnce_ThenRespectsUserChoice()
    {
        var prefs = new Preferences { JpegTranStripAll = true, PngOutRemoveChunks = true };
        prefs.Migrate();
        Assert.False(prefs.JpegTranStripAll);
        Assert.False(prefs.PngOutRemoveChunks);

        prefs.JpegTranStripAll = true;
        prefs.Migrate();
        Assert.True(prefs.JpegTranStripAll);
    }

    [Fact]
    public void EnabledExtensions_ConversionRequiresLossy()
    {
        var prefs = new Preferences { ConvertToJpegEnabled = true, LossyEnabled = false };
        Assert.DoesNotContain("bmp", prefs.EnabledExtensions());
        Assert.DoesNotContain("webp", prefs.EnabledExtensions());

        prefs.LossyEnabled = true;
        Assert.Contains("bmp", prefs.EnabledExtensions());
    }

    [Fact]
    public void StatusContribution_ApplyAddsSubtracts_AndMarksMaxDirty()
    {
        var totals = new StatusTotals();
        var a = new StatusContribution(100, 50, counted: true, busy: true);
        var b = new StatusContribution(100, 20, counted: true, busy: false);

        StatusContribution.Apply(ref totals, a, adding: true);
        Assert.Equal(100, totals.BytesTotal);
        Assert.Equal(50, totals.OptimizedTotal);
        Assert.Equal(1, totals.OptimizedFileCount);
        Assert.Equal(1, totals.BusyFileCount);
        Assert.Equal(0.5, totals.MaxOptimizedFraction, 6);

        StatusContribution.Apply(ref totals, b, adding: true);
        Assert.Equal(2, totals.OptimizedFileCount);
        Assert.Equal(0.8, totals.MaxOptimizedFraction, 6);

        StatusContribution.Apply(ref totals, b, adding: false);
        Assert.Equal(1, totals.OptimizedFileCount);
        Assert.True(totals.MaxDirty, "移除最大值后应标记脏，由读取方重算");
    }

    [Fact]
    public void Job_BeginQueued_InvalidatesPreviousGeneration_AndAllowsStopBeforeStart()
    {
        var cache = new ResultsCache(_dir);
        var job = new Job(Path.Combine(_dir, "photo.png"), cache, new Preferences());

        var first = job.BeginQueued();
        Assert.True(job.IsRunCurrent(first));

        var second = job.BeginQueued();
        Assert.False(job.IsRunCurrent(first), "重新入队后旧 generation 应失效");
        Assert.True(job.IsRunCurrent(second));
        Assert.True(job.Stop(), "排队等待阶段也必须可以停止");
    }
}
