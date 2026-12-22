//
//  FilesController.h
//
//  Created by porneL on 23.wrz.07.
//

@import Cocoa;

@class File, ResultsDb, JobProxy;
extern NSString *const kJobQueueFinished;

/// 状态栏统计快照。由 FilesController 在 JobProxy 属性变化时做加/减法增量维护，
/// 读取是 O(1)（唯一例外：maxOptimizedFraction 在"被减掉的值正好是当前最大值"时惰性重算）。
typedef struct {
    long long bytesTotal;
    long long optimizedTotal;
    double optimizedFractionTotal;
    double maxOptimizedFraction;
    long long optimizedFileCount;
    long long busyFileCount;

    /// 内部标记：最大值可能是被移除的那一项，需要下次读取时重算。调用方不用关心。
    BOOL maxDirty;
} IMStatusTotals;

@protocol IMStatusTotalsObserver <NSObject>

/// 统计口径发生变化（文件增删、体积或状态变化），在主线程回调。
- (void)statusTotalsDidChange;

@end

@interface FilesController : NSArrayController<NSTableViewDelegate, NSTableViewDataSource>

/// 统计变化通知对象（弱引用，通常是 ImageOptimController）。设置后状态栏不再需要
/// 观察 arrangedObjects 的集合运算符（那会在每次属性变化时对全部对象求和）。
@property (weak) id<IMStatusTotalsObserver> statusTotalsObserver;

/// 当前统计快照。可在任意线程调用（内部加锁），开销与文件数无关。
- (IMStatusTotals)statusTotalsSnapshot;

- (void)configureWithTableView:(NSTableView *)a;

- (NSString *)tableView:(NSTableView *)aTableView toolTipForCell:(NSCell *)aCell rect:(NSRectPointer)rect tableColumn:(NSTableColumn *)aTableColumn row:(int)row mouseLocation:(NSPoint)mouseLocation;
- (void)addURLsBelowSelection:(NSArray<NSURL *> *)paths;
- (BOOL)addURLs:(NSArray<NSURL *> *)paths;
- (BOOL)addPaths:(NSArray<NSString *> *)paths;
- (BOOL)addURLs:(NSArray<NSURL *> *)paths filesOnly:(BOOL)t;

/// 后台批量添加（GCD + autorelease pool），供拖放 / Finder 服务 / 粘贴菜单共用
- (void)addURLsInBackground:(NSArray<NSURL *> *)urls;

- (void)moveObjectsInArrangedObjectsFromIndexes:(NSIndexSet *)indexSet
                                        toIndex:(NSUInteger)insertIndex;
- (NSUInteger)rowsAboveRow:(NSUInteger)row inIndexSet:(NSIndexSet *)indexSet;
- (NSUInteger)numberOfRowsInTableView:(NSTableView *)tableview;

- (void)startAgainOptimized:(BOOL)optimized;
- (BOOL)canStartAgainOptimized:(BOOL)optimized;
- (void)clearComplete;
@property (readonly) BOOL canClearComplete;
- (void)revert;
@property (readonly) BOOL canRevert;
- (void)cleanup;
- (void)setRow:(NSInteger)row;

- (void)stopSelected;
- (void)updateStoppableState;
- (NSNumber *)queueCount;

@property (readonly, copy) NSArray *fileTypes;
@property (readonly) BOOL isBusy, isStoppable;

@end
