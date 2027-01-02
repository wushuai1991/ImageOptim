//
//  JobPrivate.h
//
//  Job 的"内部接口"：把只在 Backend 内部使用、但需要被 Job 的多个实现文件共享的
//  声明集中在这里。拆成多个 .m 之后，凡是跨文件调用的私有方法都必须在此声明，
//  否则 clang 会给 "instance method not found" 警告（本项目 CI 是 warnings-as-errors）。
//

#import "Job.h"

@class File, TempFile;

NS_ASSUME_NONNULL_BEGIN

@interface Job () {
    // 解析偏好后缓存下来的开关。原先放在 @implementation 的 ivar 块里，
    // 拆分实现文件后必须挪到类扩展，否则 Job+Saving.m 看不到。
    BOOL preservePermissions;
    BOOL preserveDates;
    BOOL convertRemoveOriginal;
    BOOL convertIntoSubdir;
    BOOL forcedOutput;
}

@property (assign) BOOL isDone;
@property (assign) BOOL isFailed;
@property (readwrite, nullable) File *initialInput, *unoptimizedInput, *wipInput, *savedOutput, *revertFile;

// ---- 仍留在 Job.m，但被拆分出去的文件调用 ----
- (void)setNewFileInitial:(nullable File *)initial;
- (void)setFileOptimized:(nullable File *)newFile;
- (BOOL)removeExtendedAttrAtURL:(NSURL *)path;
- (BOOL)trashFileAtURL:(NSURL *)path resultingItemURL:(NSURL *_Nullable *_Nullable)returning error:(NSError *_Nullable *_Nullable)err;
- (void)stopAllWorkers;

@end

// 分类里的方法必须声明在"同名分类"上，不能塞进上面的类扩展——
// 否则 clang 会报 category is implementing a method which will also be
// implemented by its primary class（本项目 CI 是 warnings-as-errors）。
@interface Job (Saving)
- (BOOL)saveResult;
- (void)saveResultAndUpdateStatus;
- (BOOL)saveConvertedFile:(File *)convertedFile;
- (NSURL *)availableJpegURLInDirectory:(NSURL *)directory;
- (void)setNooptStatus;
@end

@interface Job (Workers)
- (void)setSettingsHash:(NSArray *)allWorkers;
// 这两个方法原先声明在 Job.h，实现拆到 Job+Workers.m 后必须跟着声明走，
// 否则主实现的 -Wincomplete-implementation 与分类的 -Wobjc-protocol-method-implementation 都会报警。
- (void)enqueueWorkersInCPUQueue:(NSOperationQueue *)queue fileIOQueue:(NSOperationQueue *)fileIOQueue serialQueue:(dispatch_queue_t)serialQueue defaults:(NSUserDefaults *)defaults;
- (void)doEnqueueWorkersInCPUQueue:(NSOperationQueue *)queue serialQueue:(dispatch_queue_t)serialQueue defaults:(NSUserDefaults *)defaults;
/// actualEnqueue 在真正执行前被取消（停止排队中的文件）时收尾，避免 isBusy 永久为 YES。
- (void)enqueueCancelled:(NSOperation *)op;
@end

NS_ASSUME_NONNULL_END
