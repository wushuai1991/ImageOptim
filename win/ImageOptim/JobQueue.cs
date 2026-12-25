using System.IO;

namespace ImageOptim;

/// <summary>
/// 任务队列：限制并发优化文件数与目录扫描数，并追踪整体忙碌状态。
/// 对应 macOS 原版的 <c>JobQueue</c>。
/// </summary>
public sealed class JobQueue
{
    private readonly SemaphoreSlim _fileSemaphore;
    private readonly SemaphoreSlim _dirSemaphore;
    private readonly Preferences _prefs;
    private readonly ResultsCache _cache;

    // 全局外部进程预算：整个应用同一时刻最多跑这么多外部优化进程。
    // 单个文件内的多个工具可以并行，但共享这份额度，所以进程总数不会爆炸。
    private readonly SemaphoreSlim _processBudget;

    private readonly object _lock = new();
    private int _activeCount;
    private bool _isBusy;

    public event Action? BusyStateChanged;
    public event Action? QueueFinished;

    public bool IsBusy { get { lock (_lock) return _isBusy; } }

    public JobQueue(Preferences prefs, ResultsCache cache)
    {
        _prefs = prefs;
        _cache = cache;
        _fileSemaphore = new SemaphoreSlim(Math.Max(1, prefs.RunConcurrentFiles));
        _dirSemaphore = new SemaphoreSlim(Math.Max(1, prefs.RunConcurrentDirscans));
        // 与文件并发数同口径：单文件时能吃满这些额度并行跑工具，
        // 多文件时总额度不变，进程数上限与旧实现（文件并发 × 1 个工具）一致。
        _processBudget = new SemaphoreSlim(Math.Max(1, prefs.RunConcurrentFiles));
    }

    /// <summary>添加一个文件优化任务。</summary>
    public Job AddFile(string path)
    {
        var job = new Job(path, _cache, _prefs);
        job.StateChanged += OnJobStateChanged;
        Requeue(job);
        return job;
    }

    /// <summary>将已存在的 Job 重新入队执行（用于「重新优化」）。</summary>
    public void Requeue(Job job)
    {
        var runId = job.BeginQueued();
        Task.Run(async () =>
        {
            BeginActive();
            // 等信号量是异步的，不占线程
            await _fileSemaphore.WaitAsync().ConfigureAwait(false);
            try
            {
                // 等待期间可能已被停止或被新一次入队替代，旧任务直接退出
                if (!job.IsRunCurrent(runId))
                    return;

                // job.Start() 是长时间同步阻塞（内部会跑多个外部进程，彼此并行但受
                // _processBudget 约束）。直接在当前线程池线程上跑，并发数一调大就会把池子占满、
                // 饿死其他排队任务；用 LongRunning 让它跑在专用线程上。
                var budget = _processBudget;
                await Task.Factory.StartNew(() => job.StartForRun(budget, runId), CancellationToken.None,
                                            TaskCreationOptions.LongRunning, TaskScheduler.Default)
                          .ConfigureAwait(false);
            }
            finally
            {
                _fileSemaphore.Release();
                EndActive();
            }
        });
    }

    /// <summary>
    /// 添加一个目录扫描任务。回调需要等文件真正加入队列后再完成，
    /// 否则 EndActive 会早于文件入队触发「队列完成」。
    /// </summary>
    public void AddDirectory(string path, Func<IReadOnlyList<string>, Task> onFilesFound)
    {
        Task.Run(async () =>
        {
            BeginActive();
            await _dirSemaphore.WaitAsync();
            try
            {
                var files = ScanDirectory(path);
                try
                {
                    await onFilesFound(files).ConfigureAwait(false);
                }
                catch (Exception ex)
                {
                    Log.Warn($"处理扫描结果失败 {path}: {ex.Message}");
                }
            }
            finally
            {
                _dirSemaphore.Release();
                EndActive();
            }
        });
    }

    /// <summary>
    /// 一次扫描的结果。<paramref name="Truncated"/> 为 true 表示列表不可信
    /// （超过上限提前停止，或某个子目录访问异常），调用方不应复用它。
    /// </summary>
    public sealed record ScanResult(List<string> Files, bool Truncated);

    /// <summary>
    /// 扫描路径（文件或目录），最多收集 stopAt+1 个文件即可判断是否超阈值。
    /// 旧实现是"先完整统计一遍再正式扫一遍"，同一个目录被枚举两次；
    /// 现在把结果直接返回，未截断时调用方可直接复用，只有大目录才需要二次扫描。
    /// </summary>
    public ScanResult Scan(IEnumerable<string> paths, int stopAt)
    {
        var extensions = _prefs.EnabledExtensions();
        var result = new List<string>();
        bool truncated = false;

        foreach (var p in paths)
        {
            if (truncated)
                break;

            if (Directory.Exists(p))
            {
                try
                {
                    ScanDirectoryInto(p, extensions, result, stopAt, ref truncated);
                }
                catch (Exception ex)
                {
                    // 目录不可访问：已有结果不完整，标记为不可复用
                    Log.Info($"扫描目录失败 {p}: {ex.Message}");
                    truncated = true;
                }
            }
            else if (File.Exists(p))
            {
                if (extensions.Contains(ExtensionOf(p)))
                {
                    result.Add(p);
                    if (result.Count > stopAt)
                        truncated = true;
                }
            }
        }

        return new ScanResult(result, truncated);
    }

    private static void ScanDirectoryInto(string path, HashSet<string> extensions, List<string> result, int stopAt, ref bool truncated)
    {
        foreach (var file in Directory.EnumerateFiles(path, "*", SearchOption.TopDirectoryOnly))
        {
            if (extensions.Contains(ExtensionOf(file)))
            {
                result.Add(file);
                if (result.Count > stopAt)
                {
                    truncated = true;
                    return;
                }
            }
        }

        foreach (var dir in Directory.EnumerateDirectories(path, "*", SearchOption.TopDirectoryOnly))
        {
            if (truncated)
                return;
            if (SkipDirectories.Contains(System.IO.Path.GetFileName(dir)))
                continue;
            try
            {
                // 跳过符号链接/junction，避免指向父目录时无限递归或重复扫描
                if ((File.GetAttributes(dir) & FileAttributes.ReparsePoint) != 0)
                    continue;
                ScanDirectoryInto(dir, extensions, result, stopAt, ref truncated);
            }
            catch (Exception ex)
            {
                // 单个子目录不可访问：跳过，但要把结果标记为不完整
                Log.Info($"扫描子目录失败 {dir}: {ex.Message}");
                truncated = true;
            }
        }
    }

    private static string ExtensionOf(string path) => System.IO.Path.GetExtension(path).TrimStart('.');

    // 跳过版本控制/依赖目录（几乎不可能包含用户要优化的图片，且文件量可能极大），
    // 以及本程序自己的输出目录：再次扫描同一文件夹时不能把上次的输出当成新输入重复压缩。
    // 不再跳过 build/dist/bin/obj/Tools 等目录，保证「文件夹中所有图片」语义。
    private static readonly HashSet<string> SkipDirectories = new(StringComparer.OrdinalIgnoreCase)
    {
        ".git", ".svn", ".hg", "node_modules",
        "ImageOptim",   // 「不剔除原文件」模式的输出目录（见 Job.Save.cs GetOutputDirectory）
        "jpg-tran",     // 格式转换输出子目录（见 Job.Save.cs SaveConvertedFile）
    };

    private List<string> ScanDirectory(string path)
    {
        var extensions = _prefs.EnabledExtensions();
        var result = new List<string>();
        bool truncated = false;
        try
        {
            // 不限量（stopAt = MaxValue）复用同一套遍历逻辑，避免两份递归实现漂移
            ScanDirectoryInto(path, extensions, result, int.MaxValue, ref truncated);
        }
        catch (Exception ex)
        {
            Log.Info($"扫描目录中断 {path}: {ex.Message}");
        }
        return result;
    }

    private void OnJobStateChanged()
    {
        // Job 完成时不再影响队列忙碌计数（由 Begin/End 维护）
    }

    private void BeginActive()
    {
        bool shouldNotify;
        lock (_lock)
        {
            _activeCount++;
            shouldNotify = !_isBusy;
            if (shouldNotify)
                _isBusy = true;
        }
        if (shouldNotify)
            BusyStateChanged?.Invoke();
    }

    private void EndActive()
    {
        bool shouldNotify;
        lock (_lock)
        {
            _activeCount--;
            shouldNotify = _activeCount <= 0;
            if (shouldNotify)
                _isBusy = false;
        }
        if (shouldNotify)
        {
            BusyStateChanged?.Invoke();
            QueueFinished?.Invoke();
        }
    }
}
