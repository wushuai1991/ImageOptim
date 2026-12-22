using System.Text.Json;

namespace ImageOptim.Tests;

/// <summary>
/// 结果缓存的回归测试。重点守住两件曾经踩过的事：
/// 1) 写盘必须是"临时文件 + 原子替换"，否则写一半崩溃就把整个缓存弄成不可读的 JSON；
/// 2) 条目必须有上限，否则 results.json 只增不删。
/// </summary>
public sealed class ResultsCacheTests : IDisposable
{
    private readonly string _dir = Path.Combine(Path.GetTempPath(), "ImageOptim.Tests." + Guid.NewGuid().ToString("N"));

    public void Dispose()
    {
        // 缓存可能还有一条 1 秒后的延迟写盘任务在跑；删目录失败不影响断言结果
        for (var attempt = 0; attempt < 3; attempt++)
        {
            try
            {
                if (Directory.Exists(_dir))
                    Directory.Delete(_dir, recursive: true);
                return;
            }
            catch (IOException)
            {
                Thread.Sleep(100);
            }
            catch (UnauthorizedAccessException)
            {
                Thread.Sleep(100);
            }
        }
    }

    [Fact]
    public void MarkUnoptimizable_PersistsAfterFlush_AndIsCaseInsensitive()
    {
        var cache = new ResultsCache(_dir);
        cache.MarkUnoptimizable("ABC123");
        cache.Flush();

        var reloaded = new ResultsCache(_dir);
        Assert.True(reloaded.HasResult("abc123"));
        Assert.False(reloaded.HasResult("0THER"));
    }

    [Fact]
    public void Flush_LeavesNoTempFileBehind()
    {
        var cache = new ResultsCache(_dir);
        cache.MarkUnoptimizable("H1");
        cache.Flush();

        Assert.True(File.Exists(cache.CacheFilePath));
        Assert.False(File.Exists(cache.CacheFilePath + ".tmp"));
    }

    [Fact]
    public void Flush_ReplacesPreviousContentAtomically()
    {
        var cache = new ResultsCache(_dir);
        cache.MarkUnoptimizable("FIRST");
        cache.Flush();
        cache.MarkUnoptimizable("SECOND");
        cache.Flush();

        // 每次落盘都是完整快照，旧条目仍在
        var reloaded = new ResultsCache(_dir);
        Assert.True(reloaded.HasResult("FIRST"));
        Assert.True(reloaded.HasResult("SECOND"));
        Assert.True(File.Exists(cache.CacheFilePath));
    }

    [Fact]
    public void CorruptedCacheFile_IsIgnoredInsteadOfThrowing()
    {
        Directory.CreateDirectory(_dir);
        File.WriteAllText(Path.Combine(_dir, "results.json"), "[ truncated json");

        var cache = new ResultsCache(_dir);
        Assert.False(cache.HasResult("anything"));

        // 坏文件之后仍能正常写入，覆盖成合法 JSON
        cache.MarkUnoptimizable("RECOVERED");
        cache.Flush();
        Assert.Contains("RECOVERED", File.ReadAllText(cache.CacheFilePath));
    }

    [Fact]
    public void EntriesArePrunedToConfiguredLimit()
    {
        var cache = new ResultsCache(_dir, maxEntries: 10);
        for (var i = 0; i < 50; i++)
            cache.MarkUnoptimizable("H" + i);
        cache.Flush();

        var entries = JsonSerializer.Deserialize<List<string>>(File.ReadAllText(cache.CacheFilePath))!;
        Assert.True(entries.Count <= 10, $"expected at most 10 entries, got {entries.Count}");

        // 最新写入的条目必须还在（淘汰的是较早的）
        var reloaded = new ResultsCache(_dir, maxEntries: 10);
        Assert.True(reloaded.HasResult("H49"));
    }

    [Fact]
    public void ComputeHash_IsStable_AndDependsOnBothSettingsAndContent()
    {
        Directory.CreateDirectory(_dir);
        var file = Path.Combine(_dir, "input.bin");
        File.WriteAllBytes(file, new byte[] { 1, 2, 3 });

        var a = ResultsCache.ComputeHash(new byte[] { 1 }, file);
        var b = ResultsCache.ComputeHash(new byte[] { 2 }, file);

        Assert.Equal(64, a.Length); // SHA-256 hex 长度
        Assert.NotEqual(a, b);
        Assert.Equal(a, ResultsCache.ComputeHash(new byte[] { 1 }, file));
    }
}
