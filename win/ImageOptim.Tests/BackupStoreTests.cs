namespace ImageOptim.Tests;

/// <summary>
/// 回退备份仓库的回归测试。守的是 OPT-04 的两个承诺：
/// 备份不再落在用户图片目录，且过期备份会被回收（不会无限增长）。
/// </summary>
public sealed class BackupStoreTests : IDisposable
{
    private readonly string _dir = Path.Combine(Path.GetTempPath(), "ImageOptim.BackupTests." + Guid.NewGuid().ToString("N"));

    public void Dispose()
    {
        try
        {
            if (Directory.Exists(_dir))
                Directory.Delete(_dir, recursive: true);
        }
        catch (IOException)
        {
            // 临时目录删不掉不影响测试结论
        }
    }

    [Fact]
    public void NewBackupPath_CreatesDirectory_AndKeepsExtension()
    {
        var store = new BackupStore(_dir);

        var path = store.NewBackupPath(@"C:\pics\photo.JPG");

        Assert.True(Directory.Exists(_dir));
        Assert.Equal(".JPG", Path.GetExtension(path));
        Assert.Equal(_dir, Path.GetDirectoryName(path));
        Assert.NotEqual(@"C:\pics\photo.JPG", path);
    }

    [Fact]
    public void NewBackupPath_ReturnsUniquePaths()
    {
        var store = new BackupStore(_dir);

        var paths = Enumerable.Range(0, 50).Select(i => store.NewBackupPath($"file{i}.png")).ToList();

        Assert.Equal(paths.Count, paths.Distinct(StringComparer.OrdinalIgnoreCase).Count());
    }

    [Fact]
    public void Remove_DeletesFile_AndIsIdempotent()
    {
        var store = new BackupStore(_dir);
        var path = store.NewBackupPath("a.png");
        File.WriteAllBytes(path, new byte[] { 1, 2, 3 });

        store.Remove(path);
        Assert.False(File.Exists(path));

        // 再删一次不能抛（回退链路里可能重复调用）
        store.Remove(path);
        store.Remove(Path.Combine(_dir, "not-there.png"));
    }

    [Fact]
    public void CleanupExpired_DeletesOnlyFilesOlderThanRetention()
    {
        var store = new BackupStore(_dir, retention: TimeSpan.FromDays(1));
        var fresh = store.NewBackupPath("fresh.png");
        var stale = store.NewBackupPath("stale.png");
        File.WriteAllBytes(fresh, new byte[] { 1 });
        File.WriteAllBytes(stale, new byte[] { 1 });
        File.SetLastWriteTimeUtc(stale, DateTime.UtcNow - TimeSpan.FromDays(3));

        store.CleanupExpired();

        Assert.True(File.Exists(fresh), "未过期的备份不能删");
        Assert.False(File.Exists(stale), "过期备份应被清理");
    }

    [Fact]
    public void CleanupExpired_MissingDirectory_DoesNotThrow()
    {
        var store = new BackupStore(Path.Combine(_dir, "never-created"));
        store.CleanupExpired();
    }
}
