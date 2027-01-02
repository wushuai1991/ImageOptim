using System.Diagnostics;
using System.IO;
using System.Security.Cryptography;
using System.Text;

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
        var runId = BeginQueued();
        Run(processBudget, runId);
    }

    internal void StartForRun(SemaphoreSlim? processBudget, int runId)
    {
        Run(processBudget, runId);
    }

    /// <summary>同步执行整个优化流程。名字不带 Async：这里没有任何 await，调用方需自己安排线程。</summary>
    private void Run(SemaphoreSlim? processBudget, int runId)
    {
        var runCts = new CancellationTokenSource();
        bool stale;
        bool stoppedBeforeStart;
        lock (_lock)
        {
            stale = _runGeneration != runId;
            stoppedBeforeStart = !stale && _stopRequested;
            if (stoppedBeforeStart)
            {
                _isDone = true;
                _active = false;
                _workers.Clear();
            }
            else if (!stale)
            {
                _runCts = runCts;
                _currentRunId = runId;
            }
        }
        if (stale)
        {
            runCts.Dispose();
            return;
        }
        if (stoppedBeforeStart)
        {
            runCts.Dispose();
            SetStatus("wait", 1, "已停止");
            Publish();
            return;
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
                    _forcedOutput = false;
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
                    SetError("BMP/WebP 没有无损优化工具，请先在偏好设置中开启「启用有损压缩」和「将 PNG/BMP/WebP 转换为 JPEG」");
                else if (input.Type == FileType.Jpeg && !_prefs.LossyEnabled)
                    SetError("已关闭有损压缩，但没有启用无损的 JPEG 工具，请在偏好设置中勾选 MozJPEG 或 JpegOptim");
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
            string? fileHash = null;
            if (!_cache.IsEmpty)
            {
                fileHash = ResultsCache.ComputeHash(settingsHash, FilePath);
                if (_cache.HasResult(fileHash))
                {
                    if (IsStopping(runCts.Token))
                    {
                        if (IsRunCurrent(runId))
                        {
                            Cleanup();
                            lock (_lock) { _isDone = true; }
                            SetStatus("wait", 1, "已停止");
                        }
                        return;
                    }
                    SetStatus("noopt", 5, "文件无法进一步优化");
                    lock (_lock) { _isDone = true; _wipInput = null; }
                    Publish();
                    return;
                }
            }

            bool stopNow = false;
            lock (_lock)
            {
                if (_stopRequested || _runGeneration != runId)
                {
                    stopNow = true;
                }
                else
                {
                    _isDone = false;
                    _isFailed = false;
                    _stopping = false;
                    _workers.Clear();
                    _workers.AddRange(workers);
                }
            }
            if (stopNow)
            {
                if (IsRunCurrent(runId))
                {
                    Cleanup();
                    lock (_lock) { _isDone = true; }
                    SetStatus("wait", 1, "已停止");
                }
                return;
            }

            // 两阶段执行，与 macOS 的 runFirst / runLater 一致：
            // 阶段一：会产生「非优化性修改」的工具（有损压缩、剥离元数据）串行先跑，
            //         每个都基于"当前最优结果"，因此效果可叠加。
            // 阶段二：其余无损工具并行竞争，输入固定为阶段一结束时的最优结果。
            // 格式转换（PNG/BMP/WebP → JPEG）不参与这两阶段的竞争，单独摘出来最后跑。
            // 它始终从原图编码：契约在转换时不会再加入其它工具，避免先量化再编码的双重损失。
            var convertWorker = workers.OfType<JpegConvertWorker>().FirstOrDefault();
            var optimizingWorkers = convertWorker == null
                ? workers
                : workers.Where(w => w is not JpegConvertWorker).ToList();

            var firstRun = optimizingWorkers.Where(w => w.MakesNonOptimizingModifications).ToList();
            var runLater = optimizingWorkers.Where(w => !w.MakesNonOptimizingModifications).ToList();

            foreach (var w in firstRun)
            {
                if (IsStopping(runCts.Token))
                    break;
                RunWorkerSerially(w, CurrentBestInput(input), processBudget, runCts.Token);
            }

            // 阶段二的输入只取一次：避免同阶段内的工人互相看到对方结果，
            // 让结果只取决于工具集合而不取决于调度顺序。
            var chainedInput = CurrentBestInput(input);

            var running = new List<Task>(runLater.Count);
            foreach (var w in runLater)
            {
                if (IsStopping(runCts.Token))
                    break;

                var worker = w;
                running.Add(Task.Run(async () =>
                {
                    // 等预算用异步，避免一堆排队任务各占一个线程池线程
                    if (processBudget != null)
                        await processBudget.WaitAsync().ConfigureAwait(false);
                    try
                    {
                        RunOneWorker(worker, chainedInput, runCts.Token);
                    }
                    finally
                    {
                        processBudget?.Release();
                    }
                }));
            }
            Task.WaitAll(running.ToArray());

            // 最后一步：从原图转成 JPEG
            if (convertWorker != null && !IsStopping(runCts.Token))
            {
                RunWorkerSerially(convertWorker, input, processBudget, runCts.Token);
            }

            lock (_lock)
            {
                _workers.Clear();
            }

            if (IsStopping(runCts.Token))
            {
                // 被停止时不保存，并清理已采纳的临时文件，避免 %TEMP% 堆积
                if (IsRunCurrent(runId))
                {
                    Cleanup();
                    lock (_lock) { _isDone = true; }
                    SetStatus("wait", 1, "已停止");
                }
                return;
            }

            SaveResultAndUpdateStatus(settingsHash, fileHash);
        }
        catch (Exception ex)
        {
            if (IsRunCurrent(runId))
                SetError("内部错误：" + ex.Message);
            Log.Warn($"任务内部错误 {FilePath}: {ex}");
        }
        finally
        {
            bool current;
            lock (_lock)
            {
                if (_runCts == runCts)
                    _runCts = null;
                current = _runGeneration == runId;
                if (current)
                {
                    _currentRunId = 0;
                    _active = false;
                }
            }
            runCts.Dispose();
            if (current)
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
    private void RunWorkerSerially(Worker worker, ImageFile input, SemaphoreSlim? processBudget, CancellationToken token)
    {
        // 这里调用方本身跑在专职线程上，同步等预算是可以接受的
        if (processBudget != null)
            processBudget.Wait();
        try
        {
            RunOneWorker(worker, input, token);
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
    private void RunOneWorker(Worker worker, ImageFile input, CancellationToken token)
    {
        if (IsStopping(token))
            return;

        var name = worker.GetType().Name.Replace("Worker", "");
        SetStatus("progress", 4, $"开始 {name}");

        string tempPath = worker.NewTempPath(System.IO.Path.GetDirectoryName(input.Path));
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
        // 与 macOS 版对齐：SHA-256 + 版本字节 6（工具参数变化时两端一起升）。
        // 必须把 Worker 类型名也哈希进去：不同工具的 SettingsIdentifier 可能撞值
        // （如 svgo/svgcleaner 同为 5/6、pngquant 质量 62 与 zopfli level 4 同为 62），
        // 只哈希整数会在切换工具后误命中旧缓存。版本号升位让旧缓存自然失效。
        using var sha256 = SHA256.Create();
        using var ms = new MemoryStream();
        ms.WriteByte(6);
        foreach (var w in workers)
        {
            var typeBytes = Encoding.UTF8.GetBytes(w.GetType().Name);
            ms.Write(BitConverter.GetBytes(typeBytes.Length));
            ms.Write(typeBytes, 0, typeBytes.Length);
            var id = BitConverter.GetBytes(w.SettingsIdentifier);
            ms.Write(id, 0, id.Length);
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

            if (force)
                _forcedOutput = true;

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
