//
//  FilesController.m
//
//  Created by porneL on 23.wrz.07.
//
#import "Backend/Job.h"
#import "FilesController.h"
#import "log.h"
#import "Backend/DirScanner.h"
#import "RevealButtonCell.h"
#import "ResultsDb.h"
#import "JobQueue.h"
#import "JobProxy.h"

@interface FilesController ()

@property (readonly, copy) NSArray *extensions;
@property (assign) BOOL isStoppable;
- (void)updateBusyState;
@end

NSString *const kJobQueueFinished = @"JobQueueFinished";
static NSString *kIMDraggedRowIndexesPboardType = @"com.imageoptim.rows";

// 状态栏增量统计用的 KVO context，用来把"JobProxy 的统计属性变化"和
// FilesController 对 jobQueue.isBusy 的观察区分开。
static void *kIMStatusContributionContext = &kIMStatusContributionContext;

/// 单个 JobProxy 对状态栏统计的贡献。变化时先减旧值再加新值，状态栏读取 O(1)。
typedef struct {
    unsigned long long bytes;
    unsigned long long optimized;
    BOOL counted;
    BOOL busy;
} IMStatusContribution;

static IMStatusContribution IMStatusContributionForProxy(JobProxy *f) {
    IMStatusContribution c = {0, 0, NO, [f isBusy]};

    const unsigned long long bytes = [f.byteSizeOriginal unsignedLongLongValue];
    const unsigned long long optimized = [f.byteSizeOptimized unsignedLongLongValue];
    // 与旧的全量扫描口径保持一致：有原始/优化后体积，且"确实变小了"或"已经处理完"
    if (bytes && optimized && (bytes != optimized || [f isDone])) {
        c.bytes = bytes;
        c.optimized = optimized;
        c.counted = YES;
    }
    return c;
}

static double IMStatusContributionFraction(IMStatusContribution c) {
    return 1.0 - (double)c.optimized / (double)c.bytes;
}

static void IMStatusTotalsApply(IMStatusTotals *totals, IMStatusContribution c, BOOL adding) {
    if (c.busy) {
        totals->busyFileCount += adding ? 1 : -1;
    }
    if (!c.counted) {
        return;
    }

    const double fraction = IMStatusContributionFraction(c);
    if (adding) {
        totals->bytesTotal += (long long)c.bytes;
        totals->optimizedTotal += (long long)c.optimized;
        totals->optimizedFractionTotal += fraction;
        totals->optimizedFileCount++;
        if (fraction > totals->maxOptimizedFraction) {
            totals->maxOptimizedFraction = fraction;
        }
    } else {
        totals->bytesTotal -= (long long)c.bytes;
        totals->optimizedTotal -= (long long)c.optimized;
        totals->optimizedFractionTotal -= fraction;
        totals->optimizedFileCount--;
        if (fraction >= totals->maxOptimizedFraction) {
            // 被减掉的可能就是最大值，无法用减法维护，标记脏，等读取时惰性重算
            totals->maxDirty = YES;
        }
    }
}

static NSArray<NSString *> *IMStatusObservedKeys(void) {
    static NSArray<NSString *> *keys;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keys = @[ @"byteSizeOriginal", @"byteSizeOptimized", @"isDone", @"isBusy" ];
    });
    return keys;
}

@implementation FilesController {
    JobQueue *jobQueue;
    NSLock *queueWaitingLock;

    NSTableView *tableView;
    BOOL isEnabled, isBusy, isStoppable;
    NSInteger nextInsertRow;

    NSMutableDictionary<NSString *, JobProxy *> *jobsByPath;
    ResultsDb *db;

    // 状态栏增量统计：proxy -> 它当前的贡献值（强引用，注销时才释放）。
    // 强引用是刻意为之：KVO 的 observed 对象在仍被观察时释放会直接崩，这里借引用把它钉住。
    NSMutableDictionary<JobProxy *, NSValue *> *statusContributions;
    IMStatusTotals statusTotals;
}

@synthesize isBusy, isStoppable;

- (void)configureWithTableView:(NSTableView *)inTableView {
    tableView = inTableView;
    jobsByPath = [NSMutableDictionary new];
    statusContributions = [NSMutableDictionary new];
    db = [ResultsDb new];

    queueWaitingLock = [NSLock new];

    NSUserDefaults *defs = [NSUserDefaults standardUserDefaults];

    jobQueue = [[JobQueue alloc] initWithCPUs:[defs integerForKey:@"RunConcurrentFiles"]
                                         dirs:[defs integerForKey:@"RunConcurrentDirscans"]
                                        files:[defs integerForKey:@"RunConcurrentFileops"]
                                     defaults:defs];

    [jobQueue addObserver:self forKeyPath:@"isBusy" options:0 context:NULL];

    [tableView registerForDraggedTypes:@[ NSPasteboardTypeFileURL, kIMDraggedRowIndexesPboardType ]];

    [self setSelectsInsertedObjects:NO];

    isEnabled = YES;
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object
                        change:(NSDictionary *)change
                       context:(void *)context {
    if (context == kIMStatusContributionContext) {
        [self refreshStatusContributionOfProxy:(JobProxy *)object];
        return;
    }

    if ([keyPath isEqualToString:@"isBusy"]) {
        [self updateBusyState];
    }
}

#pragma mark - 状态栏增量统计

- (void)registerStatusContributionOfProxy:(JobProxy *)proxy {
    if (![proxy isKindOfClass:[JobProxy class]]) {
        return;
    }

    @synchronized(self) {
        if (statusContributions[proxy]) {
            return;
        }

        IMStatusContribution c = IMStatusContributionForProxy(proxy);
        statusContributions[proxy] = [NSValue valueWithBytes:&c objCType:@encode(IMStatusContribution)];
        IMStatusTotalsApply(&statusTotals, c, YES);

        for (NSString *key in IMStatusObservedKeys()) {
            [proxy addObserver:self forKeyPath:key options:0 context:kIMStatusContributionContext];
        }
    }

    [self.statusTotalsObserver statusTotalsDidChange];
}

- (void)unregisterStatusContributionOfProxy:(JobProxy *)proxy {
    if (![proxy isKindOfClass:[JobProxy class]]) {
        return;
    }

    BOOL wasRegistered = NO;
    @synchronized(self) {
        NSValue *boxed = statusContributions[proxy];
        if (boxed) {
            IMStatusContribution c;
            [boxed getValue:&c];
            IMStatusTotalsApply(&statusTotals, c, NO);
            [statusContributions removeObjectForKey:proxy];
            wasRegistered = YES;
        }
    }

    // 只有确实登记过才注销，保证 add/remove 严格配对（不对称会直接崩）
    if (!wasRegistered) {
        return;
    }

    for (NSString *key in IMStatusObservedKeys()) {
        [proxy removeObserver:self forKeyPath:key context:kIMStatusContributionContext];
    }
    [self.statusTotalsObserver statusTotalsDidChange];
}

- (void)refreshStatusContributionOfProxy:(JobProxy *)proxy {
    IMStatusContribution updated = IMStatusContributionForProxy(proxy);

    @synchronized(self) {
        NSValue *boxed = proxy ? statusContributions[proxy] : nil;
        if (!boxed) {
            return;
        }

        IMStatusContribution previous;
        [boxed getValue:&previous];
        if (previous.bytes == updated.bytes &&
            previous.optimized == updated.optimized &&
            previous.counted == updated.counted &&
            previous.busy == updated.busy) {
            return;
        }

        IMStatusTotalsApply(&statusTotals, previous, NO);
        IMStatusTotalsApply(&statusTotals, updated, YES);
        statusContributions[proxy] = [NSValue valueWithBytes:&updated objCType:@encode(IMStatusContribution)];
    }

    [self.statusTotalsObserver statusTotalsDidChange];
}

- (IMStatusTotals)statusTotalsSnapshot {
    @synchronized(self) {
        if (statusTotals.maxDirty) {
            double max = 0;
            for (NSValue *boxed in statusContributions.objectEnumerator) {
                IMStatusContribution c;
                [boxed getValue:&c];
                if (!c.counted) {
                    continue;
                }
                const double fraction = IMStatusContributionFraction(c);
                if (fraction > max) {
                    max = fraction;
                }
            }
            statusTotals.maxOptimizedFraction = max;
            statusTotals.maxDirty = NO;
        }
        return statusTotals;
    }
}

- (void)setRow:(NSInteger)row {
    // nextInsertRow 只在主线程读写（setRow: / 拖放 / 粘贴 / addJobObjects:），
    // 断言把这条约定固化下来，避免以后有人在后台线程调进来。
    NSAssert([NSThread isMainThread], @"setRow: must be called on the main thread");
    nextInsertRow = row;
}

- (void)cleanup {
    isEnabled = NO;

    [jobQueue cleanup];

    NSArray *content = [self content];
    [content makeObjectsPerformSelector:@selector(cleanup)];
}

- (NSDragOperation)tableView:(NSTableView *)atableView
                validateDrop:(id<NSDraggingInfo>)info
                 proposedRow:(NSInteger)row
       proposedDropOperation:(NSTableViewDropOperation)operation {
    if (!isEnabled) {
        return NSDragOperationNone;
    }

    NSDragOperation dragOp = ([info draggingSource] == tableView) ? NSDragOperationMove : NSDragOperationCopy;
    [atableView setDropRow:row dropOperation:NSTableViewDropAbove];

    return dragOp;
}

- (BOOL)tableView:(NSTableView *)aTableView writeRowsWithIndexes:(NSIndexSet *)rowIndexes toPasteboard:(NSPasteboard *)pboard {
    if (!isEnabled) return NO;

    NSArray<NSURL *> *fileUrls = [[[self arrangedObjects] objectsAtIndexes:rowIndexes] valueForKey:@"filePath"];

    if (![fileUrls count]) {
        return NO;
    }

    [pboard clearContents];

    // NSURL 自己按 public.file-url 写入，不再塞已废弃的 NSFilenamesPboardType 路径列表
    BOOL wroteURLs = [pboard writeObjects:fileUrls];
    if ([fileUrls count] == 1) {
        [pboard addTypes:@[ NSPasteboardTypeURL ] owner:nil];
        [pboard setString:[[fileUrls firstObject] absoluteString] forType:NSPasteboardTypeURL];
    }

    NSData *indexesData = [NSKeyedArchiver archivedDataWithRootObject:rowIndexes
                                                requiringSecureCoding:YES
                                                                error:NULL];
    if (indexesData) {
        [pboard addTypes:@[ kIMDraggedRowIndexesPboardType ] owner:nil];
        [pboard setData:indexesData forType:kIMDraggedRowIndexesPboardType];
    }

    return wroteURLs && indexesData != nil;
}

- (void)removeObjects:(NSArray *)objects {
    // 索引持有 JobProxy 强引用，移除时必须同步摘掉，否则路径会一直被判定为"已添加"
    @synchronized(self) {
        for (JobProxy *f in objects) {
            NSString *pathString = f.filePath.path;
            if (pathString && jobsByPath[pathString] == f) {
                [jobsByPath removeObjectForKey:pathString];
            }
        }
    }

    // 先撤掉统计与 KVO（配对的注销），再让列表真正移除
    for (JobProxy *f in objects) {
        [self unregisterStatusContributionOfProxy:f];
    }

    [super removeObjects:objects];
    [objects makeObjectsPerformSelector:@selector(cleanup)];
}

- (NSString *)tableView:(NSTableView *)aTableView toolTipForCell:(NSCell *)aCell rect:(NSRectPointer)rect tableColumn:(NSTableColumn *)aTableColumn row:(int)row mouseLocation:(NSPoint)mouseLocation {
    NSArray *objs = [self arrangedObjects];
    if (row < (signed)[objs count]) {
        JobProxy *f = objs[row];
        assert([f isKindOfClass:[JobProxy class]]);

        if ([aCell isKindOfClass:[RevealButtonCell class]]) {
            NSRect infoButtonRect = [((RevealButtonCell *)aCell) infoButtonRectForBounds:*rect];

            BOOL mouseIsInside = NSMouseInRect(mouseLocation, infoButtonRect, [aTableView isFlipped]);
            if (mouseIsInside) {
                return f.filePath.path;
            }
        }

        return [f statusText];
    }
    return nil;
}

// Better in NSArrayController class
- (NSUInteger)rowsAboveRow:(NSUInteger)row inIndexSet:(NSIndexSet *)indexSet {
    NSUInteger currentIndex = [indexSet firstIndex];
    NSUInteger i = 0;
    while (currentIndex != NSNotFound) {
        if (currentIndex < row) {
            i++;
        }
        currentIndex = [indexSet indexGreaterThanIndex:currentIndex];
    }
    return i;
}
- (NSUInteger)numberOfRowsInTableView:(NSTableView *)tableview {
    return [[self arrangedObjects] count];
}

- (void)moveObjectsInArrangedObjectsFromIndexes:(NSIndexSet *)indexSet
                                        toIndex:(NSUInteger)insertIndex {
    NSArray *objects = [self arrangedObjects];
    NSUInteger idx = [indexSet lastIndex];

    NSUInteger aboveInsertIndexCount = 0;
    id object;
    NSUInteger removeIndex;

    while (NSNotFound != idx) {
        if (idx >= insertIndex) {
            removeIndex = idx + aboveInsertIndexCount;
            aboveInsertIndexCount += 1;
        } else {
            removeIndex = idx;
            insertIndex -= 1;
        }
        object = objects[removeIndex];
        [self removeObjectAtArrangedObjectIndex:removeIndex];
        [self insertObject:object atArrangedObjectIndex:insertIndex];

        idx = [indexSet indexLessThanIndex:idx];
    }
}

- (BOOL)tableView:(NSTableView *)aTableView acceptDrop:(id<NSDraggingInfo>)info row:(NSInteger)row dropOperation:(NSTableViewDropOperation)operation {
    NSPasteboard *pboard = [info draggingPasteboard];
    NSData *indexesArchived;

    if ([info draggingSource] == aTableView && (indexesArchived = [pboard dataForType:kIMDraggedRowIndexesPboardType])) {
        NSError *unarchiveError = nil;
        NSIndexSet *indexSet = [NSKeyedUnarchiver unarchivedObjectOfClass:[NSIndexSet class]
                                                                 fromData:indexesArchived
                                                                    error:&unarchiveError];
        if (!indexSet) {
            IOWarn("Can't unarchive dragged row indexes: %@", unarchiveError);
            return NO;
        }

        NSIndexSet *selection = [self selectionIndexes];
        BOOL containsSelection = [selection containsIndexes:indexSet];

        [self moveObjectsInArrangedObjectsFromIndexes:indexSet toIndex:row];

        if (containsSelection) {
            NSUInteger rowsAbove = [self rowsAboveRow:row inIndexSet:indexSet];

            NSRange range = NSMakeRange(row - rowsAbove, [indexSet count]);
            indexSet = [NSIndexSet indexSetWithIndexesInRange:range];
            [self setSelectionIndexes:indexSet];
        } else if (![selection count]) {
            // non-empty selection seems to be preserved, but if there was no selection
            // then tableview selects a row
            [self setSelectedObjects:@[]];
        }

        return YES;
    } else {
        NSArray<NSURL *> *urls = [pboard readObjectsForClasses:@[ [NSURL class] ]
                                                       options:@{ NSPasteboardURLReadingFileURLsOnlyKey: @YES }];
        [self setRow:row];
        if ([urls count]) {
            [self addURLsInBackground:urls];
        }
    }

    [[aTableView window] makeKeyAndOrderFront:aTableView];

    return YES;
}

/** 按路径索引查已添加的文件，O(1)。
    早先用 NSHashTable 做存在性判断再线性扫描 content，批量添加时是 O(n²)。
 */
- (JobProxy *)findFileByPath:(NSURL *)path {
    NSString *pathString = path.path;
    if (!pathString) {
        return nil;
    }

    @synchronized(self) {
        return jobsByPath[pathString];
    }
}

- (void)addJobObjects:(NSArray<JobProxy *> *)files {
    // 空批次直接返回：否则会白注册一条 undo，还会动一次列表
    if (![files count]) {
        return;
    }

    NSAssert([NSThread isMainThread], @"addJobObjects: must be called on the main thread");

    [[tableView undoManager] registerUndoWithTarget:self selector:@selector(removeObjects:) object:files];
    [[tableView undoManager] setActionName:NSLocalizedString(@"Add", @"undo command name")];

    @synchronized(self) {
        NSInteger count = (NSInteger)[[self arrangedObjects] count];

        if (nextInsertRow < 0 || nextInsertRow >= count) {
            [self addObjects:files];
            // 追加后把插入位置同步到队尾，避免留下一个越界的旧值
            nextInsertRow = (NSInteger)[[self arrangedObjects] count];
        } else {
            NSIndexSet *set = [NSIndexSet indexSetWithIndexesInRange:NSMakeRange((NSUInteger)nextInsertRow, [files count])];
            [self insertObjects:files atArrangedObjectIndexes:set];
            nextInsertRow += (NSInteger)[files count];
        }
    }

    // 登记进状态栏统计（放锁外，避免持锁回调观察者）
    for (JobProxy *f in files) {
        [self registerStatusContributionOfProxy:f];
    }
}

- (void)addURLsBelowSelection:(NSArray<NSURL *> *)paths {
    [self setRow:[self selectionIndex]];
    [self addURLsInBackground:paths];
}

/// 统一的"后台批量添加"入口：GCD + 显式 autorelease pool。
/// 原来三处直接 performSelectorInBackground:，既无编译期检查也无自动释放池，大目录拖入时内存峰值偏高。
- (void)addURLsInBackground:(NSArray<NSURL *> *)urls {
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        @autoreleasepool {
            [self addURLs:urls];
        }
    });
}

- (BOOL)addPaths:(NSArray<NSString *> *)paths {
    NSMutableArray *urls = [NSMutableArray arrayWithCapacity:[paths count]];
    for (NSString *path in paths) {
        [urls addObject:[NSURL fileURLWithPath:path]];
    }

    return [self addURLs:urls filesOnly:NO];
}

- (BOOL)addURLs:(NSArray<NSURL *> *)paths {
    return [self addURLs:paths filesOnly:NO];
}

/** filesOnly indicates that paths do not contain any directories or symlinks */
- (BOOL)addURLs:(NSArray<NSURL *> *)paths filesOnly:(BOOL)filesOnly {
    if (!isEnabled || !paths) {
        return NO;
    }
    if (![paths isKindOfClass:[NSArray class]]) {
        IOWarn("bad paths obj %@", paths);
        return NO;
    }

    NSMutableArray<JobProxy *> *toAdd = [NSMutableArray arrayWithCapacity:[paths count]];

    BOOL allOK = YES;
    NSFileManager *fm = filesOnly ? nil : [NSFileManager defaultManager];

    for (NSURL *relpath in paths) {
        NSURL *path;
        BOOL isDir = NO;

        if (!fm) {
            path = relpath;
        } else {
            path = [relpath URLByResolvingSymlinksInPath];

            if (![fm fileExistsAtPath:path.path isDirectory:&isDir]) {
                IOWarn("%@ doesn't exist", path.path);
                allOK = NO;
                continue;
            }
        }

        if (!isDir) {
            // 查重与登记必须原子完成，否则并发添加同一路径会建出两个 Job
            @synchronized(self) {
                NSString *pathString = path.path;
                JobProxy *old = pathString ? jobsByPath[pathString] : nil;
                if (old) {
                    if (![old isBusy]) {
                        [jobQueue addJob:old.job];
                    }
                } else {
                    Job *f = [[Job alloc] initWithFilePath:path resultsDatabase:db];
                    JobProxy *jobProxy = [[JobProxy alloc] initWithJob:f];
                    if (pathString) {
                        jobsByPath[pathString] = jobProxy;
                    }
                    [toAdd addObject:jobProxy];
                    [jobQueue addJob:f];
                }
            }
        } else {
            DirScanner *w = [[DirScanner alloc] initWithPath:path filesController:self extensions:[self extensions]];
            [jobQueue addDirScanner:w];
        }
    }

    // 回到主线程批量插入（等价于 performSelectorOnMainThread:waitUntilDone:NO，但可编译期检查）
    dispatch_async(dispatch_get_main_queue(), ^{
        [self addJobObjects:toAdd];
    });

    return allOK;
}

- (NSNumber *)queueCount {
    return [jobQueue queueCount];
}

- (void)stopSelected {
    for (JobProxy *f in self.selectedObjects) {
        [f stop];
    }
    [self updateStoppableState];
}

- (void)revert {
    BOOL beep = NO;
    NSArray *array = [self selectedObjects];
    for (JobProxy *f in array) {
        if (![f revert]) {
            beep = YES;
        }
    }
    if (beep) {
        NSBeep();
    }
}

- (BOOL)canRevert {
    NSArray *array = [self selectedObjects];
    for (JobProxy *f in array) {
        if ([f canRevert]) {
            return YES;
        }
    }
    return NO;
}

- (BOOL)canClearComplete {
    for (JobProxy *f in [self arrangedObjects]) {
        if (f.isDone) {
            return YES;
        }
    }
    return NO;
}

- (void)clearComplete {
    @synchronized(self) {
        // 走 removeObjects: 统一出口，保证 jobsByPath 索引同步清理
        NSMutableArray *done = [NSMutableArray new];
        for (JobProxy *f in [self arrangedObjects]) {
            if (f.isDone) {
                [done addObject:f];
            }
        }
        if ([done count]) {
            [self removeObjects:done];
        }
    }
    [self setRow:-1];
}

- (BOOL)canStartAgainOptimized:(BOOL)optimized {
    NSArray *array = [self selectedObjects];
    if (![array count]) {
        array = [self content];
    }

    for (JobProxy *f in array) {
        if (!f.isBusy && (!optimized || f.isOptimized)) {
            return YES;
        }
    }
    return NO;
}

- (void)startAgainOptimized:(BOOL)optimized {
    BOOL anyStarted = NO;
    @synchronized(self) {
        NSArray<JobProxy *> *jobs = [self selectedObjects];
        NSInteger selectionCount = [jobs count];

        // UI doesn't give a way to deselect all, so here's a substitute
        // when selecting "again" on file that doesn't need it, deselect
        if (1 == selectionCount) {
            JobProxy *job = jobs[0];
            if (job.isBusy || !job.isOptimized) {
                jobs = [jobs copy];
                [self setSelectedObjects:@[]];
            }
        } else if (!selectionCount) {
            jobs = [self content];
        }

        for (JobProxy *f in jobs) {
            if (!f.isBusy && (!optimized || f.isOptimized)) {
                [jobQueue addJob:f.job];
                anyStarted = YES;
            }
        }
    }

    if (!anyStarted) NSBeep();
}

- (void)updateBusyState {
    BOOL wasBusy = isBusy;
    BOOL currentlyBusy = [jobQueue isBusy];

    if (wasBusy != currentlyBusy) {
        [self willChangeValueForKey:@"isBusy"];
        isBusy = currentlyBusy;
        [self didChangeValueForKey:@"isBusy"];

        [self updateStoppableState];
    }

    // 只在 busy → idle 的边沿发一次完成通知，避免重复触发 Dock 弹跳/自动退出检查
    if (wasBusy && !currentlyBusy) {
        [[NSNotificationCenter defaultCenter] postNotificationName:kJobQueueFinished object:self];
    }
}

- (void)updateStoppableState {
    if (isBusy) {
        NSArray *array = [self selectedObjects];
        for (JobProxy *f in array) {
            if ([f isStoppable]) {
                self.isStoppable = YES;
                return;
            }
        }
    }
    self.isStoppable = NO;
}

#define PNG_ENABLED 1
#define JPEG_ENABLED 2
#define GIF_ENABLED 4
#define SVG_ENABLED 8
#define BMP_ENABLED 16
#define WEBP_ENABLED 32

- (int)typesEnabled {
    int types = 0;
    NSUserDefaults *defs = [NSUserDefaults standardUserDefaults];

    if ([defs boolForKey:@"PngCrush2Enabled"] || [defs boolForKey:@"PngOutEnabled"] ||
        [defs boolForKey:@"OptiPngEnabled"] || [defs boolForKey:@"AdvPngEnabled"] || [defs boolForKey:@"ZopfliEnabled"]) {
        types |= PNG_ENABLED;
    }

    // 格式转换开启后：BMP/WebP 可以处理，PNG 即使所有无损工具都关掉也应允许加入（转成 JPEG 就是它的"优化"）
    // 转 JPEG 是有损操作，关闭有损压缩时不执行
    if ([defs boolForKey:@"ConvertToJpegEnabled"] && [defs boolForKey:@"LossyEnabled"]) {
        types |= PNG_ENABLED | BMP_ENABLED | WEBP_ENABLED;
    }

    if ([defs boolForKey:@"JpegOptimEnabled"] || [defs boolForKey:@"JpegTranEnabled"]) {
        types |= JPEG_ENABLED;
    }

    if ([defs boolForKey:@"GifsicleEnabled"]) {
        types |= GIF_ENABLED;
    }

    if ([defs boolForKey:@"SvgoEnabled"] || [defs boolForKey:@"SvgcleanerEnabled"]) {
        types |= SVG_ENABLED;
    }

    if (!types) types = PNG_ENABLED; // will show error in the list
    return types;
}

- (NSArray *)extensions {
    int types = [self typesEnabled];
    NSMutableArray *extensions = [NSMutableArray array];

    if (types & PNG_ENABLED) {
        [extensions addObject:@"png"];
        [extensions addObject:@"PNG"];
    }
    if (types & JPEG_ENABLED) {
        [extensions addObjectsFromArray:@[ @"jpg", @"JPG", @"jpeg", @"JPEG" ]];
    }
    if (types & GIF_ENABLED) {
        [extensions addObject:@"gif"];
        [extensions addObject:@"GIF"];
    }
    if (types & SVG_ENABLED) {
        [extensions addObject:@"svg"];
        [extensions addObject:@"SVG"];
    }
    if (types & BMP_ENABLED) {
        [extensions addObject:@"bmp"];
        [extensions addObject:@"BMP"];
    }
    if (types & WEBP_ENABLED) {
        [extensions addObject:@"webp"];
        [extensions addObject:@"WEBP"];
    }

    return extensions;
}

- (NSArray *)fileTypes {
    int types = [self typesEnabled];

    NSMutableArray *fileTypes = [NSMutableArray array];

    if (types & PNG_ENABLED) {
        [fileTypes addObjectsFromArray:@[ @"png", @"PNG", NSFileTypeForHFSTypeCode('PNGf'), @"public.png", @"image/png" ]];
    }
    if (types & JPEG_ENABLED) {
        [fileTypes addObjectsFromArray:@[ @"jpg", @"jpeg", @"JPG", @"JPEG", NSFileTypeForHFSTypeCode('JPEG'), @"public.jpeg", @"image/jpeg" ]];
    }
    if (types & GIF_ENABLED) {
        [fileTypes addObjectsFromArray:@[ @"gif", @"GIF", NSFileTypeForHFSTypeCode('GIFf'), @"public.gif", @"image/gif" ]];
    }
    if (types & SVG_ENABLED) {
        [fileTypes addObjectsFromArray:@[ @"svg", @"SVG", @"public.svg-image", @"image/svg" ]];
    }
    if (types & BMP_ENABLED) {
        [fileTypes addObjectsFromArray:@[ @"bmp", @"BMP", NSFileTypeForHFSTypeCode('BMP '), @"public.bmp", @"com.microsoft.bmp", @"image/bmp" ]];
    }
    if (types & WEBP_ENABLED) {
        [fileTypes addObjectsFromArray:@[ @"webp", @"WEBP", @"org.webmproject.webp", @"public.webp", @"image/webp" ]];
    }
    return fileTypes;
}

@end
