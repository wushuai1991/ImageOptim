using System.Collections.ObjectModel;
using System.Collections.Specialized;
using System.ComponentModel;

namespace ImageOptim;

/// <summary>
/// 支持批量增删的 <see cref="ObservableCollection{T}"/>。
/// WPF 的 ObservableCollection 没有 AddRange，逐条 Add 会让 DataGrid 每条都重排一次，
/// 添加 1 万个文件时基本卡死。这里先改底层列表，最后只发一次集合变更通知。
/// </summary>
public sealed class BulkObservableCollection<T> : ObservableCollection<T>
{
    private bool _suppressNotification;

    /// <summary>
    /// 批量添加。
    /// 注意：**不能**发"多元素 Add"通知。WPF 的 CollectionView（ListCollectionView /
    /// BindingListCollectionView）只支持单元素变更通知，多元素 Add 会抛
    /// <c>NotSupportedException("不支持范围操作")</c>；异常发生在 UI 线程的集合变更回调里，
    /// 无人捕获 → 进程直接崩溃（现象就是"拖入多个文件后窗口消失"）。
    /// 因此这里：单个元素走原生单元素通知；多个元素先静默补齐底层列表，再发一次 Reset
    /// （与 RemoveRange 一致，DataGrid 会重建视图，代价是一次 O(n) 的列表同步，
    /// 但不会崩溃，也不会像逐条 Add 那样做 N 次容器生成）。
    /// </summary>
    public void AddRange(IEnumerable<T> items)
    {
        var added = items as IList<T> ?? items.ToList();
        if (added.Count == 0)
            return;

        if (added.Count == 1)
        {
            Add(added[0]);
            return;
        }

        _suppressNotification = true;
        try
        {
            foreach (var item in added)
                Items.Add(item);
        }
        finally
        {
            _suppressNotification = false;
        }

        OnPropertyChanged(new PropertyChangedEventArgs(nameof(Count)));
        OnPropertyChanged(new PropertyChangedEventArgs("Item[]"));
        OnCollectionChanged(new NotifyCollectionChangedEventArgs(NotifyCollectionChangedAction.Reset));
    }

    /// <summary>批量删除：被删项通常不连续，统一发一次 Reset。</summary>
    public void RemoveRange(IEnumerable<T> items)
    {
        var removed = items as IList<T> ?? items.ToList();
        if (removed.Count == 0)
            return;

        _suppressNotification = true;
        try
        {
            foreach (var item in removed)
                Items.Remove(item);
        }
        finally
        {
            _suppressNotification = false;
        }

        OnPropertyChanged(new PropertyChangedEventArgs(nameof(Count)));
        OnPropertyChanged(new PropertyChangedEventArgs("Item[]"));
        OnCollectionChanged(new NotifyCollectionChangedEventArgs(NotifyCollectionChangedAction.Reset));
    }

    protected override void OnCollectionChanged(NotifyCollectionChangedEventArgs e)
    {
        if (!_suppressNotification)
            base.OnCollectionChanged(e);
    }

    protected override void OnPropertyChanged(PropertyChangedEventArgs e)
    {
        if (!_suppressNotification)
            base.OnPropertyChanged(e);
    }
}
