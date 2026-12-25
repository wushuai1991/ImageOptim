namespace ImageOptim.Tests;

/// <summary>
/// 覆盖保存链路的原子替换（OPT-03）。这里只断言"结果正确、不残留临时文件"，
/// 原子性本身无法在单测里模拟断电，靠实现路径（Move / 同目录中转后 Move）保证。
/// </summary>
public sealed class ReplaceFileTests : IDisposable
{
    private readonly string _dir = Path.Combine(Path.GetTempPath(), "ImageOptim.ReplaceTests." + Guid.NewGuid().ToString("N"));

    public ReplaceFileTests()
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

    private string NewFile(string name, byte[] content)
    {
        var path = Path.Combine(_dir, name);
        File.WriteAllBytes(path, content);
        return path;
    }

    [Fact]
    public void ReplaceFile_OverwritesDestination_AndRemovesSource()
    {
        var source = NewFile("optimized.tmp", new byte[] { 9, 9, 9 });
        var destination = NewFile("photo.png", new byte[] { 1, 2, 3, 4 });

        Job.ReplaceFile(source, destination);

        Assert.Equal(new byte[] { 9, 9, 9 }, File.ReadAllBytes(destination));
        Assert.False(File.Exists(source), "源临时文件应被移走/删除");
    }

    [Fact]
    public void ReplaceFile_CreatesDestinationWhenMissing()
    {
        var source = NewFile("optimized.tmp", new byte[] { 7 });
        var destination = Path.Combine(_dir, "new-file.png");

        Job.ReplaceFile(source, destination);

        Assert.True(File.Exists(destination));
        Assert.Equal(new byte[] { 7 }, File.ReadAllBytes(destination));
    }

    [Fact]
    public void ReplaceFile_LeavesNoStagingFileBehind()
    {
        var source = NewFile("optimized.tmp", new byte[] { 5 });
        var destination = NewFile("photo.jpg", new byte[] { 1 });

        Job.ReplaceFile(source, destination);

        Assert.False(File.Exists(destination + ".imageoptim.tmp"), "中转文件必须清理干净");
        Assert.Equal(new byte[] { 5 }, File.ReadAllBytes(destination));
    }

    [Fact]
    public void ReplaceFile_CalledTwiceWithSameDestination_KeepsLatestContent()
    {
        var first = NewFile("first.tmp", new byte[] { 1 });
        var second = NewFile("second.tmp", new byte[] { 2 });
        var destination = Path.Combine(_dir, "target.png");

        Job.ReplaceFile(first, destination);
        Job.ReplaceFile(second, destination);

        Assert.Equal(new byte[] { 2 }, File.ReadAllBytes(destination));
        Assert.False(File.Exists(first));
        Assert.False(File.Exists(second));
    }

    [Fact]
    public void ReserveUniqueJpegPath_SkipsExistingFilesAndDirectories()
    {
        var first = Job.ReserveUniqueJpegPath(_dir, "photo");
        Assert.Equal(Path.Combine(_dir, "photo.jpg"), first);
        Assert.True(File.Exists(first), "占位文件应被创建，防止并发重名");

        var second = Job.ReserveUniqueJpegPath(_dir, "photo");
        Assert.Equal(Path.Combine(_dir, "photo 2.jpg"), second);

        Directory.CreateDirectory(Path.Combine(_dir, "photo 3.jpg"));
        var third = Job.ReserveUniqueJpegPath(_dir, "photo");
        Assert.Equal(Path.Combine(_dir, "photo 4.jpg"), third);
    }

    [Fact]
    public void ReserveUniqueJpegPath_ConcurrentCalls_GetDistinctPaths()
    {
        var paths = new System.Collections.Concurrent.ConcurrentBag<string>();
        Parallel.For(0, 16, _ =>
        {
            var path = Job.ReserveUniqueJpegPath(_dir, "same");
            Assert.NotNull(path);
            paths.Add(path!);
        });

        Assert.Equal(16, paths.Distinct().Count());
        Assert.All(paths, p => Assert.True(File.Exists(p)));
    }
}
