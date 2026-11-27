using System.Diagnostics;
using System.IO;
using System.Security.Cryptography;

namespace ImageOptim;

/// <summary>
/// 单个文件优化任务的 UI 快照（不可变，线程安全发布）。
/// 对应 macOS 原版的 <c>JobProxy</c> 所代理的属性集合。
/// </summary>
public sealed record JobSnapshot(
    string FilePath,
    string DisplayName,
    string? BestToolName,
    string StatusImage,
    string StatusText,
    bool IsBusy,
    bool IsDone,
    bool IsFailed,
    bool IsOptimized,
    long? ByteSizeOriginal,
    long? ByteSizeOptimized,
    double? PercentOptimized,
    bool CanRevert);

/// <summary>
/// 单个文件的优化任务。核心逻辑与 macOS 原版 <c>Job.m</c> 一致：
/// 1. 根据文件类型选择一组优化工具；
/// 2. 各工具产出临时结果，持续比较并保留体积最小者；
/// 3. 全部完成后若结果更小则替换原文件，并保留可回退备份。
/// </summary>
// Job 按职责拆成 4 个 partial 文件：
//   Job.cs        核心状态 / 快照发布 / 生命周期（Start 之外的模式切换与状态文案）
//   Job.Run.cs    工具链构建与执行流水线
//   Job.Save.cs   保存与格式转换落盘
//   Job.Revert.cs 回退到优化前
public sealed partial class Job
{
    private readonly object _lock = new();

    public string FilePath { get; }
    public string DisplayName { get; }

    private ImageFile? _initialInput;
    private ImageFile? _unoptimizedInput;
    private ImageFile? _wipInput;
    private ImageFile? _savedOutput;
    private ImageFile? _revertFile;

    private string? _bestToolName;
    private string _statusImage = "wait";
    private string _statusText = "等待优化";
    private int _statusOrder;
    private bool _isDone;
    private bool _isFailed;
    private bool _stopping;

    private readonly List<Worker> _workers = new();
    private readonly Dictionary<string, (long fileSize, double ratio)> _bestTools = new();

    // 输出目录缓存：不剔除原文件时，同一源目录下的文件输出到同一文件夹，避免每个文件各自新建
    private static readonly object _outputDirLock = new();
    private static readonly Dictionary<string, string> _outputDirCache = new(StringComparer.OrdinalIgnoreCase);

    private volatile JobSnapshot _snapshot = null!;
    private readonly ResultsCache _cache;
    private readonly Preferences _prefs;
    private bool _lossyConverted;

    // 本次运行的取消源。每次 Start 新建一个，供 Worker 在 Stop 时立刻杀掉外部进程。
    private CancellationTokenSource? _runCts;

    public event Action? StateChanged;

    public JobSnapshot Snapshot => _snapshot;

    /// <summary>当前运行的取消令牌；未在运行时返回 <see cref="CancellationToken.None"/>。</summary>
    public CancellationToken Cancellation
    {
        get
        {
            lock (_lock)
                return _runCts?.Token ?? CancellationToken.None;
        }
    }

    public Job(string filePath, ResultsCache cache, Preferences prefs)
    {
        FilePath = filePath;
        DisplayName = System.IO.Path.GetFileName(filePath);
        _cache = cache;
        _prefs = prefs;
        SetStatus("wait", 0, "等待优化");
    }

    private void Publish()
    {
        _snapshot = BuildSnapshot();
        StateChanged?.Invoke();
    }

    private JobSnapshot BuildSnapshot()
    {
        lock (_lock)
        {
            var optimizedFile = _wipInput;
            if (optimizedFile == null) optimizedFile = _savedOutput;
            var byteSizeOptimized = optimizedFile?.ByteSize;
            if (byteSizeOptimized == null)
            {
                optimizedFile = _unoptimizedInput;
                byteSizeOptimized = optimizedFile?.ByteSize;
            }

            var percent = ComputePercent();
            var isOptimized = IsOptimizedLocked();

            return new JobSnapshot(
                FilePath,
                DisplayName,
                _bestToolName,
                _statusImage,
                _statusText,
                IsBusyLocked(),
                _isDone,
                _isFailed,
                isOptimized,
                _initialInput?.ByteSize,
                byteSizeOptimized,
                percent,
                CanRevertLocked());
        }
    }

    private double? ComputePercent()
    {
        var optimizedFile = _wipInput;
        if (optimizedFile == _unoptimizedInput && _savedOutput == null)
            return null;

        optimizedFile = _wipInput ?? _savedOutput;
        if (optimizedFile == null && _isDone && !_isFailed)
            return 0;

        var byteSizeOptimized = (optimizedFile ?? _unoptimizedInput)?.ByteSize;
        var byteSizeOriginal = _initialInput?.ByteSize;
        if (byteSizeOptimized == null || byteSizeOriginal == null || byteSizeOriginal == 0)
            return null;

        double p = 100.0 - 100.0 * byteSizeOptimized.Value / byteSizeOriginal.Value;
        if (p < 0) return 0;
        return p;
    }

    private bool IsOptimizedLocked()
    {
        var optimizedFile = _wipInput ?? _savedOutput;
        if (optimizedFile == null || _unoptimizedInput == null || _unoptimizedInput == optimizedFile)
            return false;
        return optimizedFile.ByteSize < _unoptimizedInput.ByteSize;
    }

    /// <summary>当前产物与原图格式不同（正在做格式转换）。</summary>
    private bool IsConversionLocked()
    {
        var optimized = _wipInput ?? _savedOutput;
        return optimized != null && _unoptimizedInput != null && optimized.Type != _unoptimizedInput.Type;
    }

    private bool CanRevertLocked() => _revertFile != null && _isDone && !_stopping;

    private bool IsBusyLocked() => _workers.Count > 0;

    public bool IsBusy { get { lock (_lock) return IsBusyLocked(); } }

    private bool IsStopping() { lock (_lock) return _stopping; }

    public bool Stop()
    {
        CancellationTokenSource? cts;
        lock (_lock)
        {
            if (_isDone || _workers.Count == 0)
                return false;

            _stopping = true;
            _workers.Clear();
            cts = _runCts;
        }

        // 取消必须放在锁外：Cancel 会同步执行已注册的回调（杀掉外部进程），
        // 持锁调用会让 Stop() 阻塞到进程被杀死为止。
        try
        {
            cts?.Cancel();
        }
        catch (ObjectDisposedException)
        {
            // 运行已结束
        }

        Publish();
        return true;
    }

    public void Cleanup()
    {
        string? tempToCleanup = null;
        lock (_lock)
        {
            _workers.Clear();
            if (_wipInput != null && _initialInput != null &&
                !string.Equals(_wipInput.Path, _initialInput.Path, StringComparison.OrdinalIgnoreCase))
            {
                tempToCleanup = _wipInput.Path;
            }
            _wipInput = null;
        }
        if (tempToCleanup != null)
            TryDelete(tempToCleanup);
    }

    public void SetStatus(string image, int order, string text)
    {
        lock (_lock)
        {
            if (_isFailed && image != "ok" && image != "err")
                return;
            _statusOrder = order;
            _statusText = text;
            _statusImage = image;
        }
        Publish();
    }

    public void SetError(string text)
    {
        lock (_lock)
        {
            _isFailed = true;
            _statusOrder = 9;
            _statusText = text;
            _statusImage = "err";
        }
        Publish();
    }

    private static void TryDelete(string path)
    {
        try
        {
            if (File.Exists(path))
                File.Delete(path);
        }
        catch (Exception ex)
        {
            // 临时文件删不掉会在 %TEMP% 里堆积，值得记一笔
            Log.Warn($"删除临时文件失败 {path}: {ex.Message}");
        }
    }
}
