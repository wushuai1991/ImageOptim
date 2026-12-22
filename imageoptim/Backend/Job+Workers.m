//
//  Job+Workers.m
//
//  Job 的拆分之一：按偏好构建工具链并投递到 NSOperationQueue。
//  这是全项目最长的一段分支逻辑（每个工具的开关、级别、依赖顺序），
//  单独成文方便与 shared/toolchain.json 的双端契约对照（见 OPT-19）。
//

#import "Job.h"
#import "JobPrivate.h"
#import "TempFile.h"
#import "ResultsDb.h"
#import "Workers/Save.h"
#import "Workers/AdvCompWorker.h"
#import "Workers/PngquantWorker.h"
#import "Workers/PngoutWorker.h"
#import "Workers/OxiPngWorker.h"
#import "Workers/PngCrushWorker.h"
#import "Workers/ZopfliWorker.h"
#import "Workers/JpegoptimWorker.h"
#import "Workers/JpegtranWorker.h"
#import "Workers/GifsicleWorker.h"
#import "Workers/SvgoWorker.h"
#import "Workers/SvgcleanerWorker.h"
#import "Workers/GuetzliWorker.h"
#import "Workers/JpegConvertWorker.h"
#import "log.h"
#include <CommonCrypto/CommonDigest.h>

@implementation Job (Workers)

- (void)enqueueWorkersInCPUQueue:(nonnull NSOperationQueue *)queue fileIOQueue:(nonnull NSOperationQueue *)aFileIOQueue serialQueue:(dispatch_queue_t)serialQueue defaults:(nonnull NSUserDefaults *)defaults {
    [self willChangeValueForKey:@"isBusy"];
    NSOperation *actualEnqueue = [NSBlockOperation blockOperationWithBlock:^{
        @synchronized(self) {
            [self doEnqueueWorkersInCPUQueue:queue serialQueue:serialQueue defaults:defaults];
        }
    }];
    @synchronized(self) {
        self.isDone = NO;
        self.isFailed = NO;
        stopping = NO;
        fileIOQueue = aFileIOQueue; // will be used for saving
        workers = [[NSMutableArray alloc] initWithCapacity:10];
        preservePermissions = [defaults boolForKey:@"PreservePermissions"];
        preserveDates = [defaults boolForKey:@"PreserveDates"];
        convertRemoveOriginal = [defaults boolForKey:@"ConvertToJpegRemoveOriginal"];
        convertIntoSubdir = [defaults boolForKey:@"ConvertToJpegOutputDir"];

        BOOL isQueueUnderUtilized = queue.operationCount < queue.maxConcurrentOperationCount;
        if (isQueueUnderUtilized) {
            actualEnqueue.queuePriority = NSOperationQueuePriorityVeryHigh;
        }

        [workers addObject:actualEnqueue];
        [fileIOQueue addOperation:actualEnqueue];
    }
    [self didChangeValueForKey:@"isBusy"];
}
- (void)setSettingsHash:(NSArray *)allWorkers {
    // 用 SHA-256 而非已被弃用的 CC_MD5（缓存键，非安全用途，但能顺带去掉 -Wdeprecated 压制）
    CC_SHA256_CTX sha256ctx = {};
    CC_SHA256_Init(&sha256ctx);
    CC_SHA256_Update(&sha256ctx, "4", 1); // to update when programs change（"3"→"4" 同时作废旧缓存）
    for (Worker *w in allWorkers) {
        NSInteger tmp = [w settingsIdentifier];
        CC_SHA256_Update(&sha256ctx, &tmp, sizeof(tmp));
    }
    CC_SHA256_Final((unsigned char *)settingsHash, &sha256ctx);
}

- (void)doEnqueueWorkersInCPUQueue:(nonnull NSOperationQueue *)queue serialQueue:(dispatch_queue_t)serialQueue defaults:(nonnull NSUserDefaults *)defs {
    [self setStatus:@"progress" order:3 text:NSLocalizedString(@"Inspecting file", @"tooltip")];

    NSError *err = nil;
    NSData *fileData = [NSData dataWithContentsOfURL:filePath options:NSDataReadingMappedIfSafe error:&err];
    NSUInteger length = [fileData length];

    File *input = [[File alloc] initWithData:fileData fromPath:filePath];

    if (!input || !length) {
        IOWarn(@"Can't open the file %@ %@", filePath.path, err);
        [self setNewFileInitial:nil];
        [self setError:NSLocalizedString(@"Can't open the file", @"tooltip, generic loading error")];
        return;
    }

    BOOL hasChangedSinceLastSave = self.savedOutput && self.savedOutput.byteSize != input.byteSize;
    BOOL hasBeenRunBefore = self.initialInput && !hasChangedSinceLastSave;

    // if file hasn't changed since last optimization, keep previous byteSizeOriginal, etc.
    if (!hasBeenRunBefore || hasChangedSinceLastSave) {
        [self setNewFileInitial:input];
    } else {
        self.unoptimizedInput = input;
        [self setFileOptimized:input];
    }

    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm isWritableFileAtPath:filePath.path]) {
        [self setError:NSLocalizedString(@"Optimized file could not be saved", @"tooltip")];
        return;
    }

    NSMutableArray *runFirst = [NSMutableArray new];
    NSMutableArray *runLater = [NSMutableArray new];

    NSMutableArray *worker_list = [NSMutableArray new];
    // 格式转换（PNG/BMP → JPEG）不是普通优化工具：它必须在所有无损工具跑完之后，
    // 以「当前最优结果」为输入，因此单独持有、单独排队。
    Worker *convertWorker = nil;
    NSInteger level = [defs integerForKey:@"AdvPngLevel"]; // AdvPNG setting is reused for all tools now
    BOOL lossyEnabled = [defs boolForKey:@"LossyEnabled"];
    BOOL convertToJpeg = [defs boolForKey:@"ConvertToJpegEnabled"];
    if (lossyEnabled) {
        dispatch_async(dispatch_get_main_queue(), ^() {
            [defs setBool:YES forKey:@"LossyUsed"];
        });
    }

    switch (input->fileType) {
    case FILETYPE_PNG:
        if (hasBeenRunBefore) {
            level++;
        }

        if (lossyEnabled) {
            NSInteger pngQuality = [defs integerForKey:@"PngMinQuality"];
            if (!lossyConverted && pngQuality < 100 && pngQuality > 30) {
                Worker *w = [[PngquantWorker alloc] initWithLevel:level minQuality:pngQuality file:self];
                [runFirst addObject:w];
                lossyConverted = YES;
            }
        }

        BOOL pngcrushEnabled = [defs boolForKey:@"PngCrush2Enabled"];
        BOOL oxipngEnabled = [defs boolForKey:@"OptiPngEnabled"];
        BOOL pngoutEnabled = [defs boolForKey:@"PngOutEnabled"];
        BOOL zopfliEnabled = [defs boolForKey:@"ZopfliEnabled"];
        BOOL advpngEnabled = [defs boolForKey:@"AdvPngEnabled"];
        BOOL removePNGChunks = [defs boolForKey:@"PngOutRemoveChunks"];

        if (level < 4 && zopfliEnabled) {
            pngoutEnabled = NO;
        }

        if (level < 2 && oxipngEnabled) {
            pngcrushEnabled = NO;
        }

        if (pngcrushEnabled) [worker_list addObject:[[PngCrushWorker alloc] initWithLevel:level defaults:defs file:self]];
        if (oxipngEnabled) [worker_list addObject:[[OxiPngWorker alloc] initWithLevel:level stripMetadata:removePNGChunks file:self]];
        if (pngoutEnabled) [worker_list addObject:[[PngoutWorker alloc] initWithLevel:level defaults:defs file:self]];
        if (advpngEnabled && removePNGChunks) {
            [worker_list addObject:[[AdvCompWorker alloc] initWithLevel:level file:self]];
        }
        if (zopfliEnabled) {
            ZopfliWorker *zw = [[ZopfliWorker alloc] initWithLevel:level defaults:defs file:self];
            zw.alternativeStrategy = hasBeenRunBefore;
            [worker_list addObject:zw];
        }
        if (convertToJpeg) {
            convertWorker = [[JpegConvertWorker alloc] initWithQuality:[defs integerForKey:@"JpegOptimMaxQuality"] file:self];
        }
        break;
    case FILETYPE_BMP:
    case FILETYPE_WEBP:
        // BMP / WebP 没有可用的无损优化工具，转成 JPEG 才有意义
        if (convertToJpeg) {
            convertWorker = [[JpegConvertWorker alloc] initWithQuality:[defs integerForKey:@"JpegOptimMaxQuality"] file:self];
        } else {
            [self setError:NSLocalizedString(@"Enable \"Convert PNG/BMP/WebP to JPEG\" in Preferences to process BMP or WebP files", @"tooltip")];
            [self cleanup];
            return;
        }
        break;
    case FILETYPE_JPEG:
        if (!lossyConverted && !hasBeenRunBefore && [defs boolForKey:@"GuetzliEnabled"] && [defs integerForKey:@"JpegOptimMaxQuality"] >= 80) {
            [worker_list addObject:[[GuetzliWorker alloc] initWithDefaults:defs serialQueue:serialQueue file:self]];
            lossyConverted = YES;
        }
        if ([defs boolForKey:@"JpegOptimEnabled"]) [worker_list addObject:[[JpegoptimWorker alloc] initWithDefaults:defs file:self]];
        if ([defs boolForKey:@"JpegTranEnabled"]) {
            // baseline 与 progressive 两个无损变体并行竞争：大图上 progressive 通常再省 2~8%，
            // 小图上它可能略大，但采纳规则是"谁小谁赢"，所以不会比单跑 baseline 更差。
            [worker_list addObject:[[JpegtranWorker alloc] initWithDefaults:defs file:self]];
            [worker_list addObject:[[JpegtranWorker alloc] initWithDefaults:defs progressive:YES file:self]];
        }
        break;
    case FILETYPE_GIF:
        if ([defs boolForKey:@"GifsicleEnabled"]) {
            NSInteger gifQuality = [defs integerForKey:@"GifQuality"];
            if (lossyEnabled && !lossyConverted && gifQuality < 100 && gifQuality > 30) {
                Worker *w = [[GifsicleWorker alloc] initWithInterlace:NO quality:gifQuality file:self];
                [runFirst addObject:w];
                lossyConverted = YES;
            } else {
                [worker_list addObject:[[GifsicleWorker alloc] initWithInterlace:NO quality:100 file:self]];
                if (level > 1) {
                    [worker_list addObject:[[GifsicleWorker alloc] initWithInterlace:YES quality:100 file:self]];
                }
            }
        }
        break;
        case FILETYPE_SVG:
            if ([defs boolForKey:@"SvgoEnabled"]) {
                [worker_list addObject:[[SvgoWorker alloc] initWithLossy:lossyEnabled job:self]];
            }
            if ([defs boolForKey:@"SvgcleanerEnabled"]) {
                [worker_list addObject:[[SvgcleanerWorker alloc] initWithLossy:lossyEnabled job:self]];
            }
            break;
        default:
            [self setError:NSLocalizedString(@"File is neither PNG, GIF nor JPEG", @"tooltip")];
            [self cleanup];
            return;
    }

    BOOL isQueueUnderUtilized = queue.operationCount < queue.maxConcurrentOperationCount;

    for (Worker *w in worker_list) {
        // generally optimizers that have side effects should always be run first, one at a time
        // unfortunately that makes whole process single-core serial when there are very few files
        // so for small queues rely on nextOperation to give some order when possible
        if ([w makesNonOptimizingModifications]) {
            if (!isQueueUnderUtilized || [input isSmall]) {
                [runFirst addObject:w];
            } else {
                [w setQueuePriority:[runLater count] ? NSOperationQueuePriorityHigh : NSOperationQueuePriorityVeryHigh];
                [runLater addObject:w];
            }
        } else {
            [runLater addObject:w];
        }
    }

    // Create a hash that includes all optimization settings to invalidate file caches on settings changes
    NSMutableArray *allWorkers = [[runFirst arrayByAddingObjectsFromArray:runLater] mutableCopy];
    if (convertWorker) {
        [allWorkers addObject:convertWorker];
    }
    [self setSettingsHash:allWorkers];

    // Can't check only file size, because then hash won't be available on save!
    CC_SHA256_CTX sha256ctx = {};
    CC_SHA256_Init(&sha256ctx);
    CC_SHA256_Update(&sha256ctx, settingsHash, (CC_LONG)sizeof(settingsHash));
    CC_SHA256_Update(&sha256ctx, [fileData bytes], (CC_LONG)[fileData length]);
    CC_SHA256_Final((unsigned char *)inputFileHash, &sha256ctx);
    // 缓存键里已经包含本次实际建出来的全部 worker 的 settingsIdentifier（含各工具的质量/级别），
    // 所以"只开无损时判定为无法优化"和"开了有损再跑"得到的是不同 hash，不会误跳过。
    // 原 FIXME: check for lossy 经复核不需要额外判断——真要再加一层开关判断，反而会让
    // 用户改设置后必须手动清缓存。
    if ([db getResultWithHash:inputFileHash]) {
        IODebug(@"Skipping %@, because it has been optimized before", filePath.path);
        [self setNooptStatus];
        return;
    }
    NSOperation *saveOp = [[Save alloc] initWithTarget:self selector:@selector(saveResultAndUpdateStatus) object:nil];

    Worker *previousWorker = nil;
    for (Worker *w in runFirst) {
        if (previousWorker) {
            [w addDependency:previousWorker];
            previousWorker.nextOperation = w;
        } else if ([input isSmall]) {
            [w setQueuePriority:NSOperationQueuePriorityVeryLow];
        } else if (![input isLarge]) {
            [w setQueuePriority:NSOperationQueuePriorityLow];
        }
        [saveOp addDependency:w];
        [queue addOperation:w];
        previousWorker = w;
    }

    Worker *runFirstDependency = previousWorker;
    for (Worker *w in runLater) {
        if (runFirstDependency) {
            [w addDependency:runFirstDependency];
        }
        if (previousWorker) {
            previousWorker.nextOperation = w;
        }
        [saveOp addDependency:w];
        [queue addOperation:w];
        previousWorker = w;
    }

    if (convertWorker) {
        // 转换排在最后：依赖全部无损工具，输入必然是当前最优的无损结果
        for (Worker *w in runLater) {
            [convertWorker addDependency:w];
        }
        if (![runLater count] && runFirstDependency) {
            [convertWorker addDependency:runFirstDependency];
        }
        [saveOp addDependency:convertWorker];
        [queue addOperation:convertWorker];
    }

    [self willChangeValueForKey:@"isBusy"];
    [workers addObjectsFromArray:runFirst];
    [workers addObjectsFromArray:runLater];
    if (convertWorker) {
        [workers addObject:convertWorker];
    }
    [self didChangeValueForKey:@"isBusy"];

    if (![workers count]) {
        self.isDone = YES;
        [self setError:NSLocalizedString(@"All neccessary tools have been disabled in Preferences", @"tooltip")];
        [self cleanup];
    } else {
        [self updateStatusOfWorker:nil running:NO];
        [workers addObject:saveOp];
        [fileIOQueue addOperation:saveOp];
    }
}

@end
