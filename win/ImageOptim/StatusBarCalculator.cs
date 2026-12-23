namespace ImageOptim;

/// <summary>状态栏统计的增量快照。由 FilesController 在条目增删/状态变化时维护，读取 O(1)。</summary>
public struct StatusTotals
{
    public long BytesTotal;
    public long OptimizedTotal;
    public double OptimizedFractionTotal;
    public double MaxOptimizedFraction;
    public int OptimizedFileCount;
    public int BusyFileCount;
    public bool MaxDirty;
}

/// <summary>单个条目对状态栏统计的贡献。</summary>
public readonly struct StatusContribution
{
    public long Bytes { get; }
    public long Optimized { get; }
    public bool Counted { get; }
    public bool Busy { get; }

    public StatusContribution(long bytes, long optimized, bool counted, bool busy)
    {
        Bytes = bytes;
        Optimized = optimized;
        Counted = counted;
        Busy = busy;
    }

    public double Fraction => Bytes > 0 ? 1.0 - (double)Optimized / (double)Bytes : 0;

    /// <summary>与旧的全量扫描口径保持一致：有原始/优化后体积，且"确实变小了"或"已经处理完"。</summary>
    public static StatusContribution From(JobItem item)
    {
        var snapshot = item.Snapshot;
        long bytes = snapshot.ByteSizeOriginal ?? 0;
        long optimized = snapshot.ByteSizeOptimized ?? 0;
        bool counted = bytes > 0 && optimized > 0 && (bytes != optimized || snapshot.IsDone);
        return new StatusContribution(bytes, optimized, counted, snapshot.IsBusy);
    }

    public static void Apply(ref StatusTotals totals, StatusContribution c, bool adding)
    {
        if (c.Busy)
            totals.BusyFileCount += adding ? 1 : -1;
        if (!c.Counted)
            return;

        double fraction = c.Fraction;
        if (adding)
        {
            totals.BytesTotal += c.Bytes;
            totals.OptimizedTotal += c.Optimized;
            totals.OptimizedFractionTotal += fraction;
            totals.OptimizedFileCount++;
            if (fraction > totals.MaxOptimizedFraction)
                totals.MaxOptimizedFraction = fraction;
        }
        else
        {
            totals.BytesTotal -= c.Bytes;
            totals.OptimizedTotal -= c.Optimized;
            totals.OptimizedFractionTotal -= fraction;
            totals.OptimizedFileCount--;
            if (fraction >= totals.MaxOptimizedFraction)
            {
                // 被减掉的可能就是最大值，无法用减法维护，标记脏，等读取时惰性重算
                totals.MaxDirty = true;
            }
        }
    }
}

/// <summary>
/// 状态栏文本计算器。对应 macOS 原版 <c>ImageOptimController.initStatusbarWithDefaults</c> 中的统计逻辑。
/// 读取由 FilesController 增量维护的 StatusTotals（不再每 500ms 遍历全部文件）。
/// </summary>
public sealed class StatusBarCalculator
{
    private bool _overallAvg;

    public string Calculate(StatusTotals totals, Preferences prefs, bool quitWhenDone)
    {
        if (quitWhenDone)
            return "优化完成后 ImageOptim 将退出";

        if (totals.OptimizedFileCount > 1 && totals.BytesTotal > 0)
        {
            double savedTotal = 1.0 - (double)totals.OptimizedTotal / totals.BytesTotal;
            double savedAvg = totals.OptimizedFractionTotal / totals.OptimizedFileCount;
            if (savedTotal > 0.001)
            {
                if (savedTotal * 0.8 > savedAvg)
                    _overallAvg = true;
                else if (savedAvg * 0.8 > savedTotal)
                    _overallAvg = false;

                double avgNum = _overallAvg ? savedTotal : savedAvg;
                long bytesSaved = totals.BytesTotal - totals.OptimizedTotal;

                string fmt = _overallAvg
                    ? "已节省 {0}（共 {1}）。总体 {2:0.0}%（单文件最高 {3:0.0}%）"
                    : "已节省 {0}（共 {1}）。平均每文件 {2:0.0}%（最高 {3:0.0}%）";

                return string.Format(fmt,
                    JobItem.BytesToString(bytesSaved),
                    JobItem.BytesToString(totals.BytesTotal),
                    avgNum * 100,
                    totals.MaxOptimizedFraction * 100);
            }
        }

        if (prefs.GuetzliEnabled)
            return "警告：已启用 Guetzli 工具，优化可能非常耗时。";

        if (prefs.LossyEnabled)
        {
            var parts = new List<string>();
            if (prefs.JpegOptimMaxQuality < 100 && prefs.JpegOptimMaxQuality > 0)
                parts.Add($"JPEG {prefs.JpegOptimMaxQuality}%");
            if (prefs.PngMinQuality < 100 && prefs.PngMinQuality > 0)
                parts.Add($"PNG {prefs.PngMinQuality}%");
            if (prefs.GifQuality < 100 && prefs.GifQuality > 0)
                parts.Add($"GIF {prefs.GifQuality}%");
            if (parts.Count > 0)
                return $"已启用有损压缩（{string.Join("、", parts)}）";
        }

        if (totals.BusyFileCount > 0)
            return "";

        return "";
    }
}
