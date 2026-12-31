using System.IO;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace ImageOptim;

/// <summary>
/// 结果缓存：记录「无法进一步优化」的文件哈希，避免重复劳动。
/// 对应 macOS 原版的 <c>ResultsDb</c>（SQLite），此处用 JSON 文件简化实现。
/// </summary>
public sealed class ResultsCache
{
    /// <summary>条目上限，与 macOS 侧 ResultsDb 的修剪目标一致。</summary>
    public const int DefaultMaxEntries = 20000;

    private static readonly string DefaultCacheDir = System.IO.Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "ImageOptim");

    private readonly object _lock = new();
    private readonly HashSet<string> _unoptimizable = new(StringComparer.OrdinalIgnoreCase);
    /// <summary>写入顺序，用于 FIFO 淘汰；与 <see cref="_unoptimizable"/> 保持一一对应。</summary>
    private readonly Queue<string> _insertionOrder = new();
    private readonly int _maxEntries;
    private readonly string _cacheDir;
    private readonly string _cachePath;
    private bool _loaded;

    /// <summary>
    /// <paramref name="cacheDirectory"/> 与 <paramref name="maxEntries"/> 可注入，供测试在临时目录里
    /// 验证原子写与修剪，不去碰用户真实的 %LOCALAPPDATA%。
    /// </summary>
    public ResultsCache(string? cacheDirectory = null, int maxEntries = DefaultMaxEntries)
    {
        _cacheDir = cacheDirectory ?? DefaultCacheDir;
        _cachePath = System.IO.Path.Combine(_cacheDir, "results.json");
        _maxEntries = maxEntries > 0 ? maxEntries : DefaultMaxEntries;
        Load();
    }

    /// <summary>缓存文件完整路径（诊断用）。</summary>
    public string CacheFilePath => _cachePath;

    private void Load()
    {
        lock (_lock)
        {
            if (_loaded) return;
            _loaded = true;
            try
            {
                if (File.Exists(_cachePath))
                {
                    var json = File.ReadAllText(_cachePath);
                    var hashes = JsonSerializer.Deserialize<List<string>>(json);
                    if (hashes != null)
                        foreach (var h in hashes)
                            if (_unoptimizable.Add(h))
                                _insertionOrder.Enqueue(h);
                    PruneLocked();
                }
            }
            catch (Exception ex)
            {
                // 加载失败就是"缓存静默失效"：功能还能用，但会重复做无谓优化，必须留痕
                Log.Warn($"读取结果缓存失败 {_cachePath}: {ex.Message}");
            }
        }
    }

    /// <summary>计算输入文件哈希（SHA-256，与 macOS 版一致；原实现用 MD5）。流式读取，避免大文件整体载入内存。</summary>
    public static string ComputeHash(byte[] settingsHash, string filePath)
    {
        using var sha256 = SHA256.Create();
        sha256.TransformBlock(settingsHash, 0, settingsHash.Length, null, 0);

        using (var fs = File.OpenRead(filePath))
        {
            var buffer = new byte[81920];
            int read;
            while ((read = fs.Read(buffer, 0, buffer.Length)) > 0)
                sha256.TransformBlock(buffer, 0, read, null, 0);
        }

        sha256.TransformFinalBlock(Array.Empty<byte>(), 0, 0);
        return Convert.ToHexString(sha256.Hash!);
    }

    public bool HasResult(string hash)
    {
        lock (_lock)
            return _unoptimizable.Contains(hash);
    }

    /// <summary>缓存是否为空。空缓存无需计算文件哈希即可直接跳过查询（新装或清空后省一次整文件读取）。</summary>
    public bool IsEmpty
    {
        get { lock (_lock) return _unoptimizable.Count == 0; }
    }

    /// <summary>标记一个哈希为"无法进一步优化"。异步节流写盘，避免同步 IO 阻塞调用方。</summary>
    public void MarkUnoptimizable(string hash)
    {
        bool added;
        lock (_lock)
        {
            added = _unoptimizable.Add(hash);
            if (added)
            {
                _insertionOrder.Enqueue(hash);
                PruneLocked();
            }
        }
        if (added)
            ScheduleSave();
    }

    /// <summary>
    /// FIFO 淘汰到上限，防止 results.json 无限膨胀（macOS 侧已有同等修剪）。
    /// 用单独的队列记录写入顺序，而不是依赖 HashSet 的枚举顺序——后者不保证任何顺序，
    /// 会让"淘汰最旧条目"变成随机淘汰，也无法测试。
    /// </summary>
    private void PruneLocked()
    {
        while (_unoptimizable.Count > _maxEntries && _insertionOrder.Count > 0)
        {
            var oldest = _insertionOrder.Dequeue();
            _unoptimizable.Remove(oldest);
        }
    }

    // 节流：不管入队多少次，1 秒内只写盘一次
    private readonly object _saveLock = new();
    private bool _savePending;

    private void ScheduleSave()
    {
        lock (_saveLock)
        {
            if (_savePending) return;
            _savePending = true;
        }
        Task.Run(async () =>
        {
            await Task.Delay(1000);
            lock (_saveLock) { _savePending = false; }
            SaveSnapshot();
        });
    }

    /// <summary>立即将缓存快照写入磁盘（用于程序退出前刷盘）。</summary>
    public void Flush() => SaveSnapshot();

    /// <summary>
    /// 原子落盘：先写同目录临时文件并刷到磁盘，再 <c>File.Move(overwrite)</c> 替换。
    /// 直接覆盖原文件时，写一半崩溃/断电会留下截断的 JSON，下次启动加载失败等于整个缓存丢失。
    /// 写盘本身走 <c>_saveLock</c> 串行化：<see cref="Flush"/> 与节流任务可能并发调用。
    /// </summary>
    private void SaveSnapshot()
    {
        lock (_saveLock)
        {
            string[] snapshot;
            lock (_lock)
            {
                PruneLocked();
                // 按写入顺序落盘：下次 Load 时的淘汰顺序才是确定的
                snapshot = _insertionOrder.ToArray();
            }

            var tempPath = _cachePath + ".tmp";
            try
            {
                Directory.CreateDirectory(_cacheDir);
                var json = JsonSerializer.Serialize(snapshot);
                var bytes = Encoding.UTF8.GetBytes(json);

                using (var fs = new FileStream(tempPath, FileMode.Create, FileAccess.Write, FileShare.None))
                {
                    fs.Write(bytes, 0, bytes.Length);
                    fs.Flush(flushToDisk: true);
                }

                File.Move(tempPath, _cachePath, overwrite: true);
            }
            catch (Exception ex)
            {
                Log.Warn($"写入结果缓存失败 {_cachePath}: {ex.Message}");
                try
                {
                    if (File.Exists(tempPath))
                        File.Delete(tempPath);
                }
                catch (Exception cleanupEx)
                {
                    // 残留临时文件无害（下次会被覆盖），只是别让清理失败再抛出去
                    Log.Info($"清理结果缓存临时文件失败 {tempPath}: {cleanupEx.Message}");
                }
            }
        }
    }
}
