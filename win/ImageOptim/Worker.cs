using System.Diagnostics;
using System.IO;

namespace ImageOptim;

/// <summary>
/// 优化工具基类。每个具体工具（pngquant、oxipng 等）继承此类，
/// 实现 <see cref="OptimizeFile"/> 来调用外部命令行二进制，产出临时优化结果。
/// 对应 macOS 原版的 <c>Worker</c> / <c>CommandWorker</c>。
/// </summary>
public abstract class Worker
{
    protected Job Job { get; }

    /// <summary>是否会对文件做非优化性的修改（如剥离元数据、有损压缩）。</summary>
    public virtual bool MakesNonOptimizingModifications => false;

    /// <summary>是否幂等（重复运行不会产生新结果）。</summary>
    public virtual bool IsIdempotent => true;

    /// <summary>参与设置哈希计算的标识，用于结果缓存失效判定。</summary>
    public abstract int SettingsIdentifier { get; }

    protected Worker(Job job)
    {
        Job = job;
    }

    /// <summary>
    /// 执行优化，将结果写入临时文件，并告知 Job 是否采纳更小结果。
    /// </summary>
    /// <param name="file">输入文件</param>
    /// <param name="tempPath">输出临时文件路径</param>
    /// <returns>是否成功产出并采纳结果</returns>
    public abstract bool OptimizeFile(ImageFile file, string tempPath);

    /// <summary>工具可执行文件所在目录（构建产物 Tools 目录）。</summary>
    protected static string ToolDirectory()
    {
        // 优先使用应用目录下的 Tools 子目录
        var appDir = AppContext.BaseDirectory;
        var tools = System.IO.Path.Combine(appDir, "Tools");
        if (Directory.Exists(tools))
            return tools;
        return appDir;
    }

    /// <summary>查找工具可执行文件路径（Windows 下优先 .exe）。</summary>
    protected string? FindExecutable(string name)
    {
        var dir = ToolDirectory();
        var candidates = new[]
        {
            System.IO.Path.Combine(dir, name + ".exe"),
            System.IO.Path.Combine(dir, name),
            System.IO.Path.Combine(dir, name + ".cmd"),
            System.IO.Path.Combine(dir, name + ".bat"),
        };
        foreach (var c in candidates)
        {
            if (File.Exists(c))
                return c;
        }
        return null;
    }

    /// <summary>生成唯一的临时文件路径。</summary>
    public string NewTempPath()
    {
        return System.IO.Path.Combine(
            System.IO.Path.GetTempPath(),
            $"ImageOptim.{GetType().Name}.{Environment.TickCount64}.{Guid.NewGuid():N}.tmp");
    }

    /// <summary>
    /// 运行外部进程，返回退出码；-1 表示启动失败或超时。
    /// 未指定 timeoutMs 时默认使用 5 分钟兜底超时，避免个别工具遇到损坏文件时永久挂起。
    /// </summary>
    protected int RunProcess(string executable, IEnumerable<string> args, int timeoutMs = 0, Action<string>? onOutput = null, string? stdinData = null)
    {
        // 未指定超时时，使用 5 分钟兜底超时，防止个别工具在损坏文件上无限挂起
        int effectiveTimeoutMs = timeoutMs > 0 ? timeoutMs : 5 * 60 * 1000;

        var psi = new ProcessStartInfo
        {
            FileName = executable,
            UseShellExecute = false,
            CreateNoWindow = true,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            RedirectStandardInput = stdinData != null,
        };
        foreach (var a in args)
            psi.ArgumentList.Add(a);

        using var process = new Process { StartInfo = psi };
        try
        {
            if (!process.Start())
                return -1;
            if (Job.Prefs.RunLowPriority)
            {
                try
                {
                    process.PriorityClass = ProcessPriorityClass.BelowNormal;
                }
                catch (Exception ex)
                {
                    // 某些受保护/快速退出的进程不允许改优先级，不影响优化本身
                    Log.Info($"设置低优先级失败 pid={SafePid(process)}: {ex.Message}");
                }
            }
        }
        catch (Exception ex)
        {
            Log.Warn($"启动失败 {executable}: {ex.Message}");
            return -1;
        }

        // 监听取消：Job 被停止时立即杀掉工具进程，而不是等它自然结束
        // （Guetzli 的兜底超时是 30 分钟，不中断的话「停止」毫无意义）
        using var cancellationRegistration = Job.Cancellation.Register(static (object? state) =>
        {
            if (state is not Process target)
                return;

            try
            {
                if (!target.HasExited)
                    target.Kill(entireProcessTree: true);
            }
            catch (Exception ex)
            {
                // 进程可能已退出或被系统回收；记下来可区分"停止没生效"和"进程自己退出"
                Log.Info($"取消时终止进程失败 pid={target.Id}: {ex.Message}");
            }
        }, process);

        // 读取输出（异步避免阻塞管道）
        var stdout = process.StandardOutput.ReadToEndAsync();
        var stderr = process.StandardError.ReadToEndAsync();

        // stdin 也异步写：进程提前退出或管道缓冲写满时，同步 Write 会把当前线程卡在这里，
        // 连取消和超时判断都进不去（此时 stdout 的异步读还在跑，但主流程已被堵死）。
        var stdinWrite = Task.CompletedTask;
        if (stdinData != null)
        {
            stdinWrite = Task.Run(() =>
            {
                try
                {
                    process.StandardInput.Write(stdinData);
                    process.StandardInput.Close();
                }
                catch (Exception ex)
                {
                    // 若进程已退出，写 stdin 会失败；这本身不算错误，但能解释"工具没输出"
                    Log.Info($"写入 stdin 失败 pid={SafePid(process)}: {ex.Message}");
                }
            });
        }

        if (!process.WaitForExit(effectiveTimeoutMs))
        {
            Log.Warn($"工具超时 {executable}，已强制结束（{effectiveTimeoutMs}ms）");
            try { process.Kill(entireProcessTree: true); }
            catch (Exception ex) { Log.Info($"超时后终止进程失败 pid={SafePid(process)}: {ex.Message}"); }
            // 给流读取任务一小段时间收尾，避免永久阻塞
            try { Task.WaitAll(new Task[] { stdout, stderr }, 2000); }
            catch (Exception ex) { Log.Info($"等待输出流收尾失败: {ex.Message}"); }
            return -1;
        }

        // 等待流读取完成（有硬性上限，防止流永远不关闭时永久等待）
        try { Task.WaitAll(new Task[] { stdout, stderr }, 5000); }
        catch (Exception ex) { Log.Info($"等待输出流完成失败: {ex.Message}"); }

        // stdin 写入收尾：进程退出后管道关闭，写入会立即失败返回，这里只是避免提前 Dispose
        try { stdinWrite.Wait(2000); }
        catch (Exception ex) { Log.Info($"等待 stdin 写入收尾失败: {ex.Message}"); }

        string output = "";
        if (stdout.IsCompletedSuccessfully) output += stdout.Result;
        if (stderr.IsCompletedSuccessfully) output += "\n" + stderr.Result;
        onOutput?.Invoke(output);

        return process.ExitCode;
    }

    /// <summary>未启动或已释放的 Process 取 Id 会抛异常，日志里只做尽力而为。</summary>
    private static int SafePid(Process process)
    {
        try
        {
            return process.Id;
        }
        catch
        {
            return -1;
        }
    }

    /// <summary>根据优化级别计算时间上限（秒），与 macOS 版 timelimitForLevel 一致。</summary>
    protected int TimeLimitForLevel(int level, ImageFile file)
    {
        var timelimit = 10 + file.ByteSize / 1024;
        var maxTime = 8 + level * 13;
        return (int)Math.Min(maxTime, timelimit);
    }
}
