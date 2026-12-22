using System.Collections.Specialized;

namespace ImageOptim.Tests;

/// <summary>
/// 守住"批量通知语义"这个曾经导致窗口消失的回归点：
/// WPF 的 CollectionView 只接受单元素变更通知，多元素 Add 通知会抛
/// NotSupportedException（现象是拖入多个文件后进程直接退出）。
/// </summary>
public sealed class BulkObservableCollectionTests
{
    private static List<NotifyCollectionChangedEventArgs> RecordEvents(BulkObservableCollection<int> collection)
    {
        var events = new List<NotifyCollectionChangedEventArgs>();
        collection.CollectionChanged += (_, e) => events.Add(e);
        return events;
    }

    [Fact]
    public void AddRange_WithMultipleItems_EmitsSingleReset()
    {
        var collection = new BulkObservableCollection<int>();
        var events = RecordEvents(collection);

        collection.AddRange(new[] { 1, 2, 3 });

        Assert.Equal(3, collection.Count);
        var e = Assert.Single(events);
        Assert.Equal(NotifyCollectionChangedAction.Reset, e.Action);
    }

    [Fact]
    public void AddRange_WithSingleItem_UsesPlainAddNotification()
    {
        var collection = new BulkObservableCollection<int>();
        var events = RecordEvents(collection);

        collection.AddRange(new[] { 42 });

        Assert.Equal(42, collection[0]);
        var e = Assert.Single(events);
        Assert.Equal(NotifyCollectionChangedAction.Add, e.Action);
    }

    [Fact]
    public void AddRange_WithEmptySequence_DoesNotNotify()
    {
        var collection = new BulkObservableCollection<int>();
        var events = RecordEvents(collection);

        collection.AddRange(Array.Empty<int>());

        Assert.Empty(collection);
        Assert.Empty(events);
    }

    [Fact]
    public void RemoveRange_EmitsSingleResetAndKeepsRemainingOrder()
    {
        var collection = new BulkObservableCollection<int>();
        collection.AddRange(new[] { 1, 2, 3, 4, 5 });
        var events = RecordEvents(collection);

        collection.RemoveRange(new[] { 2, 4 });

        Assert.Equal(new[] { 1, 3, 5 }, collection);
        var e = Assert.Single(events);
        Assert.Equal(NotifyCollectionChangedAction.Reset, e.Action);
    }

    [Fact]
    public void RemoveRange_WithEmptySequence_DoesNotNotify()
    {
        var collection = new BulkObservableCollection<int>();
        collection.AddRange(new[] { 1 });
        var events = RecordEvents(collection);

        collection.RemoveRange(Array.Empty<int>());

        Assert.Single(collection);
        Assert.Empty(events);
    }
}
