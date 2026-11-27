//
//  Worker.m
//
//  Created by porneL on 30.wrz.07.
//

#import "Worker.h"
#import "Job.h"
#import "File.h"
#import "log.h"

@implementation Worker

@synthesize job, nextOperation;

- (NSInteger)settingsIdentifier {
    return 0;
}

- (instancetype)initWithFile:(Job *)aFile {
    if (self = [super init]) {
        assert([aFile isKindOfClass:[Job class]]);
        self.job = aFile;
    }
    return self;
}

- (BOOL)isRelatedTo:(Job *)f {
    return (f == job);
}

- (BOOL)canSkip {
    if (![self isIdempotent]) return NO;

    NSDictionary *resultsBySettings;
    NSUInteger currentSize;
    @synchronized(job) {
        // 与 markResultForSkipping 一样在 job 锁内读 wipInput，避免和别的 worker 的采纳并发
        resultsBySettings = (job.workersPreviousResults)[[self className]];
        currentSize = job.wipInput.byteSize;
    }
    if (!resultsBySettings) return NO;

    NSNumber *previousResult = resultsBySettings[@([self settingsIdentifier])];
    if (!previousResult) return NO;

    return currentSize == [previousResult integerValue];
}

/// size 必须由调用方在 run 结束时立刻（同一次 job 锁内）取好传进来。
/// 早期实现是这里直接读 job.wipInput，但 run 可能跑几十秒，期间别的 worker 完全可能
/// 已经采纳了更小的结果——那样记下来的就不是本 worker 的产物，下次会误判为可以跳过。
- (void)markResultForSkippingSize:(NSUInteger)size {
    @synchronized(job) {
        NSMutableDictionary *resultsBySettings = (job.workersPreviousResults)[[self className]];
        if (!resultsBySettings) {
            resultsBySettings = [NSMutableDictionary new];
            (job.workersPreviousResults)[[self className]] = resultsBySettings;
        }
        resultsBySettings[@([self settingsIdentifier])] = @(size);
    }
}

- (void)main {
    [job updateStatusOfWorker:self running:YES];

    @try {
        if (![self isCancelled]) {
            if (![self canSkip]) {
                NSUInteger inputSize;
                @synchronized(job) {
                    inputSize = job.wipInput.byteSize;
                }

                [self run];

                if (![self isCancelled] && !job.isFailed) {
                    // 运行后立刻在锁内取值，把竞态窗口从"整个 run 期间"压缩到一次锁边界；
                    // wipInput 只会越来越小，所以只接受不大于本次输入的值（并发的回退会让它变大）。
                    NSUInteger resultSize = inputSize;
                    @synchronized(job) {
                        const NSUInteger currentSize = job.wipInput.byteSize;
                        if (currentSize <= inputSize) {
                            resultSize = currentSize;
                        }
                    }
                    [self markResultForSkippingSize:resultSize];
                }
            } else {
                IODebug("Skipping %@, because it already optimized %@", [self className], job.fileName);
            }
        }
    }
    @finally {
        if (![self isCancelled]) {
            [nextOperation setQueuePriority:NSOperationQueuePriorityVeryHigh];
        }
        [job updateStatusOfWorker:self running:NO];
    }
}

- (void)run {
}

- (BOOL)isIdempotent {
    return YES;
}

- (BOOL)makesNonOptimizingModifications {
    return NO;
}

- (NSString *)description {
    return [NSString stringWithFormat:@"%@ %X ready %d, running %d, deleg %@",
                                      [self className], (unsigned int)[self hash], [self isReady], [self isExecuting], job];
}

@end
