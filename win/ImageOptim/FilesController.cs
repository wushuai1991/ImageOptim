using System.Collections.ObjectModel;
using System.IO;
using System.Windows;
using System.Windows.Threading;

namespace ImageOptim;

/// <summary>
/// 文件列表 ViewModel。对应 macOS 原版的 <c>FilesController</c>。
/// 管理待优化文件列表，处理添加、去重、停止、重试、清理、回退等操作。
/// </summary>
public sealed class FilesController
{
    private readonly JobQueue _queue;
    private readonly Preferences _prefs;
    private readonly HashSet<string> _seenPaths = new(StringComparer.OrdinalIgnoreCase);
    private readonly Dictionary<string, JobItem> _jobByPath = new(StringComparer.OrdinalIgnoreCase);
    // 状态栏增量统计：item -> 它当前的贡献值。所有访问都在 UI 线程。
    private readonly Dictionary<JobItem, StatusContribution> _contributions = new();
    private StatusTotals _statusTotals;

    public BulkObservableCollection<JobItem> Items { get; } = new();

    /// <summary>列表成员或任一条目状态发生变化，用于驱动状态栏按需刷新。</summary>
    public event Action? ItemsChanged;

    private bool _isStoppable;
    public bool IsStoppable
    {
        get => _isStoppable;
        set => _isStoppable = value;
    }

    public FilesController(JobQueue queue, Preferences prefs)
    {
        _queue = queue;
        _prefs = prefs;
        _queue.BusyStateChanged += () => Application.Current.Dispatcher.BeginInvoke(UpdateStoppableState);
        _queue.QueueFinished += () => Application.Current.Dispatcher.BeginInvoke(UpdateStoppableState);
        Items.CollectionChanged += (_, _) => ItemsChanged?.Invoke();
    }

    /// <summary>添加一批路径（文件或目录）。分类在后台线程完成，避免 UI 线程做文件系统 IO。</summary>
    public void AddPaths(IEnumerable<string> paths)
    {
        var pathList = paths.ToList();
        Task.Run(() =>
        {
            var filePaths = new List<string>();
            var dirPaths = new List<string>();

            foreach (var p in pathList)
            {
                if (Directory.Exists(p))
                    dirPaths.Add(p);
                else if (File.Exists(p))
                    filePaths.Add(p);
            }

            Application.Current.Dispatcher.BeginInvoke(() =>
            {
                AddFilePaths(filePaths);
                foreach (var dir in dirPaths)
                    AddDirectoryPath(dir);
            });
        });
    }

    /// <summary>添加一批已扫描好的文件路径（UI 线程调用；不再重复枚举目录）。</summary>
    public void AddScannedFiles(IReadOnlyList<string> filePaths) => AddFilePaths(filePaths);

    /// <summary>批量创建并添加文件条目（UI 线程调用）。</summary>
    private void AddFilePaths(IReadOnlyList<string> filePaths)
    {
        // 批量构建后一次性加入列表，避免逐个 Items.Add 反复刷新 DataGrid 导致 UI 卡死
        var newItems = new List<JobItem>();
        foreach (var path in filePaths)
        {
            var item = TryCreateItem(path);
            if (item != null)
                newItems.Add(item);
        }
        if (newItems.Count > 0)
        {
            Items.AddRange(newItems);
            UpdateStoppableState();
        }
    }

    /// <summary>添加一个目录（异步扫描，分批回调）。</summary>
    private void AddDirectoryPath(string dir)
    {
        _queue.AddDirectory(dir, foundFiles =>
        {
            var dispatcher = Application.Current?.Dispatcher;
            if (dispatcher == null)
                return Task.CompletedTask;
            // 用同步 Invoke 等 UI 线程真正把条目加入并 Job 入队后再结束扫描任务，
            // 否则扫描任务先 EndActive 会提前触发 QueueFinished / IsBusy=false。
            dispatcher.Invoke(() =>
            {
                var batch = new List<JobItem>();
                foreach (var f in foundFiles)
                {
                    var item = TryCreateItem(f);
                    if (item != null)
                        batch.Add(item);
                }
                Items.AddRange(batch);
                if (batch.Count > 0)
                    UpdateStoppableState();
            });
            return Task.CompletedTask;
        });
    }

    /// <summary>创建（或复用）单个文件的 JobItem；去重时返回 null。</summary>
    private JobItem? TryCreateItem(string path)
    {
        var full = System.IO.Path.GetFullPath(path);
        if (!_seenPaths.Add(full))
        {
            // 已存在且不忙，重新入队
            if (_jobByPath.TryGetValue(full, out var existing) && !existing.IsBusy)
                _queue.Requeue(existing.Job);
            return null;
        }

        var job = _queue.AddFile(full);
        var item = new JobItem(job);
        _contributions[item] = StatusContribution.From(item);
        StatusContribution.Apply(ref _statusTotals, _contributions[item], adding: true);
        // 条目状态变化（在 UI 线程触发）时更新增量统计并通知外部
        item.PropertyChanged += (_, _) => OnItemPropertyChanged(item);
        _jobByPath[full] = item;
        return item;
    }

    private void OnItemPropertyChanged(JobItem item)
    {
        if (_contributions.TryGetValue(item, out var previous))
        {
            var updated = StatusContribution.From(item);
            if (previous.Bytes != updated.Bytes ||
                previous.Optimized != updated.Optimized || previous.Counted != updated.Counted ||
                previous.Busy != updated.Busy)
            {
                StatusContribution.Apply(ref _statusTotals, previous, adding: false);
                StatusContribution.Apply(ref _statusTotals, updated, adding: true);
                _contributions[item] = updated;
            }
        }
        ItemsChanged?.Invoke();
    }

    private void UnregisterItem(JobItem item)
    {
        if (_contributions.TryGetValue(item, out var contribution))
        {
            StatusContribution.Apply(ref _statusTotals, contribution, adding: false);
            _contributions.Remove(item);
        }
    }

    /// <summary>状态栏读取的 O(1) 统计快照（仅最大值被移除时惰性重算一次）。</summary>
    public StatusTotals GetStatusTotals()
    {
        if (_statusTotals.MaxDirty)
        {
            double max = 0;
            foreach (var c in _contributions.Values)
            {
                if (c.Counted && c.Fraction > max)
                    max = c.Fraction;
            }
            _statusTotals.MaxOptimizedFraction = max;
            _statusTotals.MaxDirty = false;
        }
        return _statusTotals;
    }

    public void StopSelected(IEnumerable<JobItem> selected)
    {
        foreach (var item in selected)
            item.Job.Stop();
        UpdateStoppableState();
    }

    public void RevertSelected(IEnumerable<JobItem> selected)
    {
        foreach (var item in selected)
            item.Job.Revert();
    }

    public void StartAgain(IEnumerable<JobItem> selected, bool optimizedOnly)
    {
        bool any = false;
        foreach (var item in selected)
        {
            if (!item.IsBusy && (!optimizedOnly || item.IsOptimized))
            {
                _queue.Requeue(item.Job);
                any = true;
            }
        }
        if (!any)
            Console.Beep();
    }

    public void ClearComplete()
    {
        var toRemove = Items.Where(i => i.IsDone).ToList();
        foreach (var item in toRemove)
        {
            UnregisterItem(item);
            item.Detach();
            _seenPaths.Remove(item.FilePath);
            _jobByPath.Remove(item.FilePath);
        }
        Items.RemoveRange(toRemove);
    }

    public bool CanClearComplete => Items.Any(i => i.IsDone);

    public bool CanRevert(IEnumerable<JobItem> selected) => selected.Any(i => i.CanRevert);

    private void UpdateStoppableState()
    {
        IsStoppable = _queue.IsBusy;
    }

    public void Cleanup()
    {
        foreach (var item in Items)
        {
            // 先停止（取消外部进程/阻止排队中的任务继续执行），再清理资源
            item.Job.Stop();
            item.Detach();
            item.Job.Cleanup();
            _contributions.Remove(item);
        }
    }
}