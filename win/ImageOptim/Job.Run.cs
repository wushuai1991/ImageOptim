using System.Diagnostics;
using System.IO;
using System.Security.Cryptography;

namespace ImageOptim;

// Job 的拆分之一：工具链构建 + 执行流水线（构建 worker 列表、两阶段执行、结果采纳、设置哈希）。
// 拆文件用 partial 而不是拆成独立类：这几块共享同一批字段与同一把锁，拆类会引入
// 字段可见性、初始化顺序和加锁顺序的额外风险，收益不足以抵消。
public sealed partial class Job
{
    /// <summary>
    /// 启动优化：读取文件、构建工具链并执行（同步，由 JobQueue 负责并发调度）。
    /// </summary>
    /// <param name="processBudget">
    /// 全局外部进程预算。非 null 时本文件内各工具并发执行但共享这份额度；
    /// 为 null 时退化为不限制（仅测试用）。
    /// </param>
    public void Start(SemaphoreSlim? processBudget = null)
    {
        Run(processBudget);
    }

    /// <summary>同步执行整个优化流程。名字不带 Async：这里没有任何 await，调用方需自己安排线程。</summary>
    private void Run(SemaphoreSlim? processBudget)
    {
        var runCts = new CancellationTokenSource();
        lock (_lock)
        {
            _runCts = runCts;
        }

        try
        {
            SetStatus("progress", 3, "检查文件");

            var input = ImageFile.FromPath(FilePath);
            if (input.Type == FileType.Unknown || input.ByteSize == 0)
            {
                _initialInput = null;
                SetError("无法打开文件");
                return;
            }

            lock (_lock)
            {
                bool hasChangedSinceLastSave = _savedOutput != null && _savedOutput.ByteSize != input.ByteSize;
                bool hasBeenRunBefore = _initialInput != null && !hasChangedSinceLastSave;

                if (!hasBeenRunBefore || hasChangedSinceLastSave)
                {
                    _initialInput = input;
                    _unoptimizedInput = input;
                    _revertFile = null;
                    _savedOutput = null;
                    _bestToolName = null;
                    _lossyConverted = false;
                    _bestTools.Clear();
                }
                else
                {
                    _unoptimizedInput = input;
                }
                _wipInput = input;
            }

            // 构建工具链（基于当前设置与文件类型）
            var workers = BuildWorkers(input);
            if (workers.Count == 0)
            {
                lock (_lock) { _isDone = true; }
                if (input.Type == FileType.Bmp || input.Type == FileType.Webp)
                    SetError("BMP/WebP 没有无损优化工具，请先在偏好设置中开启「将 PNG/BMP/WebP 转换为 JPEG」");
                else if (input.Type == FileType.Jpeg &&
                         _prefs.JpegToolMode == JpegToolMode.Guetzli && _prefs.JpegOptimMaxQuality < 80)
                    // 契约要求 Guetzli 的 JpegOptimMaxQuality >= 80，否则这条 when 不成立 → 空工具链。
                    // 只说"工具都已被禁用"会让人去翻工具列表，实际要改的是有损压缩里的 JPEG 质量。
                    SetError("已选择「仅使用 Guetzli」，但它要求 JPEG 质量不低于 80，请在有损压缩设置中提高质量");
                else
                    SetError("所有必要的工具都已在偏好设置中禁用");
                Cleanup();
                return;
            }

            // 检查结果缓存（基于工具链的设置哈希）
            var settingsHash = ComputeSettingsHash(workers);
            var fileHash = ResultsCache.ComputeHash(settingsHash, FilePath);
            if (_cache.HasResult(fileHash))
            {
                SetStatus("noopt", 5, "文件无法进一步优化");
                lock (_lock) { _isDone = true; _wipInput = null; }
                Publish();
                return;
            }

            lock (_lock)
            {
                _isDone = false;
                _isFailed = false;
                _stopping = false;
                _workers.Clear();
                _workers.AddRange(workers);
            }

            // 两阶段执行，与 macOS 的 runFirst / runLater 一致：
            // 阶段一：会产生「非优化性修改」的工具（有损压缩、剥离元数据）串行先跑，
            //         每个都基于"当前最优结果"，因此效果可叠加。
            // 阶段二：其余无损工具并行竞争，输入固定为阶段一结束时的最优结果。
            // 格式转换（PNG/BMP → JPEG）不参与这两阶段的竞争：它必须以所有无损工具的最优结果为输入，
            // 所以单独摘出来，在两阶段都结束后再跑（与 macOS 的 convertWorker 依赖关系等价）。
            var convertWorker = workers.OfType<JpegConvertWorker>().FirstOrDefault();
            var optimizingWorkers = convertWorker == null
                ? workers
                : workers.Where(w => w is not JpegConvertWorker).ToList();

            var firstRun = optimizingWorkers.Where(w => w.MakesNonOptimizingModifications).ToList();
            var runLater = optimizingWorkers.Where(w => !w.MakesNonOptimizingModifications).ToList();

            foreach (var w in firstRun)
            {
                if (IsStopping())
                    break;
                RunWorkerSerially(w, CurrentBestInput(input), processBudget);
            }

            // 阶段二的输入只取一次：避免同阶段内的工人互相看到对方结果，
            // 让结果只取决于工具集合而不取决于调度顺序。
            var chainedInput = CurrentBestInput(input);

            var running = new List<Task>(runLater.Count);
            foreach (var w in runLater)
            {
                if (IsStopping())
                    break;

                var worker = w;
                running.Add(Task.Run(async () =>
                {
                    // 等预算用异步，避免一堆排队任务各占一个线程池线程
                    if (processBudget != null)
                        await processBudget.WaitAsync().ConfigureAwait(false);
                    try
                    {
                        RunOneWorker(worker, chainedInput);
                    }
                    finally
                    {
                        processBudget?.Release();
                    }
                }));
            }
            Task.WaitAll(running.ToArray());

            // 最后一步：以最优无损结果为输入转成 JPEG
            if (convertWorker != null && !IsStopping())
            {
                RunWorkerSerially(convertWorker, CurrentBestInput(input), processBudget);
            }

            lock (_lock)
            {
                _workers.Clear();
            }

            if (IsStopping())
            {
                // 被停止时不保存，并清理已采纳的临时文件，避免 %TEMP% 堆积
                Cleanup();
                SetStatus("wait", 1, "已停止");
                return;
            }

            SaveResultAndUpdateStatus(settingsHash, input);
        }
        catch (Exception ex)
        {
            SetError("内部错误：" + ex.Message);
        }
        finally
        {
            lock (_lock)
            {
                _runCts = null;
            }
            Publish();
        }
    }

    /// <summary>当前最优输入（可能已被前一个工具采纳为更小的结果）。</summary>
    private ImageFile CurrentBestInput(ImageFile fallback)
    {
        lock (_lock)
        {
            return _wipInput ?? fallback;
        }
    }

    /// <summary>
    /// 串行跑一个"会产生非优化性修改"的工具（阶段一）。
    /// 这类工具有副作用（有损压缩 / 剥离元数据），必须一个接一个跑，
    /// 后者才能基于前者的结果继续压缩。
    /// </summary>
    private void RunWorkerSerially(Worker worker, ImageFile input, SemaphoreSlim? processBudget)
    {
        // 这里调用方本身跑在专职线程上，同步等预算是可以接受的
        if (processBudget != null)
            processBudget.Wait();
        try
        {
            RunOneWorker(worker, input);
        }
        finally
        {
            processBudget?.Release();
        }
    }

    /// <summary>
    /// 跑单个工具并把结果交给 Job 比较采纳。
    /// 注意：不能无脑删除 tempPath——如果这次产出被 SetFileOptimized 采纳，
    /// _wipInput.Path 就指向 tempPath，删了会导致后续 SaveResultLocked 读不到文件。
    /// 被后续更小结果顶替时，SetFileOptimized 会删掉旧的；未被采纳的由此处兜底删除。
    /// </summary>
    private void RunOneWorker(Worker worker, ImageFile input)
    {
        if (IsStopping())
            return;

        var name = worker.GetType().Name.Replace("Worker", "");
        SetStatus("progress", 4, $"开始 {name}");

        string tempPath = worker.NewTempPath();
        try
        {
            worker.OptimizeFile(input, tempPath);
        }
        catch (Exception ex)
        {
            Log.Warn($"{name} 失败: {ex.Message}");
        }
        finally
        {
            // 仅当此次临时文件未被采纳（即不是当前最优结果）时才删除
            bool adopted;
            lock (_lock)
            {
                adopted = _wipInput != null &&
                          string.Equals(_wipInput.Path, tempPath, StringComparison.OrdinalIgnoreCase);
            }
            if (!adopted)
                TryDelete(tempPath);
        }
    }

    private byte[] ComputeSettingsHash(List<Worker> workers)
    {
        // 与 macOS 版对齐：SHA-256 + 版本字节 4（macOS 的 settingsHash 前缀也从 "3" 升到了 "4"）。
        // 版本号随算法一起提升，旧缓存（MD5 / 版本 3）自然全部失效，不需要迁移逻辑。
        using var sha256 = SHA256.Create();
        using var ms = new MemoryStream();
        ms.WriteByte(4);
        foreach (var w in workers)
        {
            var id = BitConverter.GetBytes(w.SettingsIdentifier);
            ms.Write(id);
        }
        return sha256.ComputeHash(ms.ToArray());
    }

    /// <summary>
    /// 根据文件类型与偏好设置构建工具列表。
    /// 规则本身在 shared/toolchain.json（双端契约，以 Windows 为基准），这里不再硬编码。
    /// </summary>
    private List<Worker> BuildWorkers(ImageFile input)
    {
        return Toolchain.Build(input.Type, this, _prefs, ref _lossyConverted);
    }

    /// <summary>
    /// 比较并采纳工具产出的更小结果。
    /// </summary>
    /// <param name="overrideType">
    /// 产物类型与输入不同时（格式转换 PNG/BMP → JPEG）需要显式指定，
    /// 否则保存逻辑无法识别这是一次格式转换。
    /// </param>
    public bool SetFileOptimized(string tempPath, string toolName, FileType? overrideType = null, bool force = false)
    {
        if (!File.Exists(tempPath))
            return false;

        long newSize = new FileInfo(tempPath).Length;
        if (newSize == 0)
            return false;

        string? prevTempToDelete = null;
        lock (_lock)
        {
            var oldFile = _wipInput;
            if (oldFile == null)
                return false;
            long oldSize = oldFile.ByteSize;

            // force：格式转换（WebP/BMP→JPEG）即使体积变大也要采纳
            bool isSmaller = force || newSize < oldSize;
            Debug.WriteLine($"{toolName} {(isSmaller ? "优化了" : "未优化")} 文件: {oldSize} -> {newSize}");

            if (!isSmaller)
                return false;

            // 若上一个 _wipInput 也是临时文件（非原始输入），需在采纳后删除，避免临时文件堆积
            if (_initialInput != null &&
                !string.Equals(oldFile.Path, _initialInput.Path, StringComparison.OrdinalIgnoreCase))
            {
                prevTempToDelete = oldFile.Path;
            }

            var newFile = new ImageFile(tempPath, newSize, overrideType ?? oldFile.Type);
            _wipInput = newFile;

            _bestTools[toolName] = (newSize, (double)oldSize / newSize);
            UpdateBestToolName();
        }

        if (prevTempToDelete != null)
            TryDelete(prevTempToDelete);

        Publish();
        return true;
    }

    private void UpdateBestToolName()
    {
        string? smallestTool = null;
        long smallestSize = _unoptimizedInput?.ByteSize ?? long.MaxValue;
        string? bestRatioTool = null;
        double bestRatio = 0;

        foreach (var (name, (fileSize, ratio)) in _bestTools)
        {
            if (ratio > bestRatio) { bestRatioTool = name; bestRatio = ratio; }
            if (fileSize < smallestSize) { smallestTool = name; smallestSize = fileSize; }
        }

        string? newBest;
        if (smallestTool != null && bestRatioTool != null && smallestTool != bestRatioTool)
            newBest = $"{bestRatioTool}+{smallestTool}";
        else
            newBest = smallestTool ?? bestRatioTool;

        if (newBest != _bestToolName)
            _bestToolName = newBest;
    }

}
