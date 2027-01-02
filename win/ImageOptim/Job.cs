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
    private bool _stopRequested;
    // 每次入队递增。停止排队中的任务后重新入队时，旧任务凭 generation 识别自己已过期，
    // 避免旧任务在重置 _stopRequested 后继续跑一遍。
    private int _runGeneration;
    private int _currentRunId;
    private bool _active;

    private readonly List<Worker> _workers = new();
    private readonly Dictionary<string, (long fileSize, double ratio)> _bestTools = new();

    // 输出目录缓存：不剔除原文件时，同一源目录下的文件输出到同一文件夹，避免每个文件各自新建
    private static readonly object _outputDirLock = new();
    private static readonly Dictionary<string, string> _outputDirCache = new(StringComparer.OrdinalIgnoreCase);

    private volatile JobSnapshot _snapshot = null!;
    private readonly ResultsCache _cache;
    private readonly Preferences _prefs;
    private bool _lossyConverted;
    /// <summary>缩放/格式转换等强制采纳的产物：即使字节数没变小也要保存。</summary>
    private bool _forcedOutput;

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

    private bool IsStopping(CancellationToken token = default)
    {
        lock (_lock)
            return token.IsCancellationRequested || _stopping || _stopRequested ||
                   (_currentRunId != 0 && _currentRunId != _runGeneration);
    }

    /// <summary>排入队列（等待信号量前）调用：登记新一轮运行，返回其 generation。</summary>
    internal int BeginQueued()
    {
        CancellationTokenSource? previousCts;
        int runId;
        lock (_lock)
        {
            previousCts = _runCts;
            _runCts = null;
            _stopRequested = false;
            _stopping = false;
            _isDone = false;
            _isFailed = false;
            _active = true;
            runId = ++_runGeneration;
        }
        if (previousCts != null)
        {
            try { previousCts.Cancel(); }
            catch (ObjectDisposedException) { }
        }
        return runId;
    }

    /// <summary>当前 generation 是否仍是这个 runId（等待信号量期间可能已被重新入队或停止）。</summary>
    internal bool IsRunCurrent(int runId)
    {
        lock (_lock)
            return _runGeneration == runId;
    }

    public bool Stop()
    {
        CancellationTokenSource? cts;
        lock (_lock)
        {
            // 排队等待信号量期间也算可停止（以前这里要求 _workers.Count > 0，
            // 导致批量添加时点「停止」对排队中的文件完全无效）
            if (_isDone || !_active)
                return false;

            _stopping = true;
            _stopRequested = true;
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

    internal Preferences Prefs => _prefs;

    /// <summary>当前待处理输入文件的字节数（工具构建阶段读取，用于与 macOS 的 timelimit 位对齐）。</summary>
    internal long CurrentInputByteSize
    {
        get
        {
            lock (_lock)
                return (_wipInput ?? _initialInput)?.ByteSize ?? 0;
        }
    }
}
