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
#import "Workers/ResizeWorker.h"
#import "log.h"
#include <CommonCrypto/CommonDigest.h>
#include <stdatomic.h>

#pragma mark - Toolchain contract (shared/toolchain.json)

static NSDictionary *IOContractLoadSpec(void) {
    static NSDictionary *spec;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *path = [[NSBundle bundleForClass:[Job class]] pathForResource:@"toolchain" ofType:@"json"];
        if (!path) {
            path = [[NSBundle mainBundle] pathForResource:@"toolchain" ofType:@"json"];
        }
        if (!path) {
            // 开发/测试环境兜底：从源码目录读仓库根部的 shared/toolchain.json
            NSString *sourceDir = [[[NSString stringWithUTF8String:__FILE__] stringByDeletingLastPathComponent] stringByDeletingLastPathComponent];
            path = [[sourceDir stringByAppendingPathComponent:@"../shared/toolchain.json"] stringByStandardizingPath];
        }
        NSData *data = path ? [NSData dataWithContentsOfFile:path] : nil;
        if (!data) {
            IOWarn("Can't read toolchain contract at %@", path);
            return;
        }
        NSError *error = nil;
        id obj = [NSJSONSerialization JSONObjectWithData:data options:0 error:&error];
        if ([obj isKindOfClass:[NSDictionary class]]) {
            spec = obj;
        } else {
            IOWarn("Can't parse toolchain contract at %@: %@", path, error);
        }
    });
    return spec;
}

static BOOL IOContractConditionMatches(NSDictionary *cond, NSUserDefaults *defs, BOOL lossyEnabled, BOOL noLossyYet, NSString *jpegMode) {
    if (![cond isKindOfClass:[NSDictionary class]]) {
        return NO;
    }
    NSString *flag = cond[@"flag"];
    if ([flag isKindOfClass:[NSString class]]) {
        if ([flag isEqualToString:@"lossyEnabled"]) return lossyEnabled;
        if ([flag isEqualToString:@"noLossyYet"]) return noLossyYet;
        IOWarn("Unknown toolchain flag %@", flag);
        return NO;
    }
    NSString *mode = cond[@"mode"];
    if ([mode isKindOfClass:[NSString class]]) {
        return [jpegMode caseInsensitiveCompare:mode] == NSOrderedSame;
    }
    NSString *pref = cond[@"pref"];
    if (![pref isKindOfClass:[NSString class]]) {
        return NO;
    }
    BOOL numeric = cond[@"gt"] || cond[@"lt"] || cond[@"gte"] || cond[@"lte"];
    if (!numeric) {
        BOOL expected = cond[@"value"] ? [cond[@"value"] boolValue] : YES;
        return [defs boolForKey:pref] == expected;
    }
    double value = [defs doubleForKey:pref];
    if (cond[@"gt"] && !(value > [cond[@"gt"] doubleValue])) return NO;
    if (cond[@"lt"] && !(value < [cond[@"lt"] doubleValue])) return NO;
    if (cond[@"gte"] && !(value >= [cond[@"gte"] doubleValue])) return NO;
    if (cond[@"lte"] && !(value <= [cond[@"lte"] doubleValue])) return NO;
    return YES;
}

static BOOL IOContractConditionsMatch(NSArray *conditions, NSUserDefaults *defs, BOOL lossyEnabled, BOOL noLossyYet, NSString *jpegMode) {
    if (![conditions isKindOfClass:[NSArray class]]) {
        return YES;
    }
    for (id cond in conditions) {
        if (!IOContractConditionMatches(cond, defs, lossyEnabled, noLossyYet, jpegMode)) {
            return NO;
        }
    }
    return YES;
}

static NSArray<NSString *> *GifResizeArgumentsFromDefaults(NSUserDefaults *defs) {
    NSString *mode = [defs stringForKey:@"ResizeMode"] ?: @"Percent";
    NSInteger percent = MAX(1, [defs integerForKey:@"ResizePercent"]);
    NSInteger longEdge = MAX(1, [defs integerForKey:@"ResizeLongEdge"]);
    NSInteger width = MAX(1, [defs integerForKey:@"ResizeWidth"]);
    NSInteger height = MAX(1, [defs integerForKey:@"ResizeHeight"]);
    BOOL noUpscale = [defs boolForKey:@"ResizeNoUpscale"];
    if ([mode isEqualToString:@"Percent"]) {
        if (noUpscale && percent > 100) percent = 100;
        if (percent != 100) return @[ @"--scale", [NSString stringWithFormat:@"%.4f", (double)percent / 100.0] ];
    } else if ([mode isEqualToString:@"LongEdge"]) {
        return @[ @"--resize-fit", [NSString stringWithFormat:@"%ldx%ld", (long)longEdge, (long)longEdge] ];
    } else if ([mode isEqualToString:@"Width"]) {
        return @[ @"--resize-width", [NSString stringWithFormat:@"%ld", (long)width] ];
    } else if ([mode isEqualToString:@"Height"]) {
        return @[ @"--resize-height", [NSString stringWithFormat:@"%ld", (long)height] ];
    } else if ([mode isEqualToString:@"Box"]) {
        return @[ @"--resize-fit", [NSString stringWithFormat:@"%ldx%ld", (long)width, (long)height] ];
    }
    return @[];
}

static Worker *IOContractWorkerForTool(NSString *toolId, NSUserDefaults *defs, NSInteger level, BOOL lossyEnabled, BOOL hasBeenRunBefore, dispatch_queue_t serialQueue, Job *job) {
    if ([toolId isEqualToString:@"resize"]) {
        return [[ResizeWorker alloc] initWithDefaults:defs file:job];
    }
    if ([toolId isEqualToString:@"pngquant"]) {
        return [[PngquantWorker alloc] initWithLevel:level minQuality:(NSUInteger)MAX(0, [defs integerForKey:@"PngMinQuality"]) stripMetadata:[defs boolForKey:@"PngOutRemoveChunks"] file:job];
    }
    if ([toolId isEqualToString:@"pngcrush"]) {
        return [[PngCrushWorker alloc] initWithLevel:level defaults:defs file:job];
    }
    if ([toolId isEqualToString:@"oxipng"]) {
        return [[OxiPngWorker alloc] initWithLevel:level stripMetadata:[defs boolForKey:@"PngOutRemoveChunks"] lossy:lossyEnabled file:job];
    }
    if ([toolId isEqualToString:@"pngout"]) {
        return [[PngoutWorker alloc] initWithLevel:level defaults:defs file:job];
    }
    if ([toolId isEqualToString:@"advpng"]) {
        return [[AdvCompWorker alloc] initWithLevel:level file:job];
    }
    if ([toolId isEqualToString:@"zopfli"]) {
        ZopfliWorker *worker = [[ZopfliWorker alloc] initWithLevel:level defaults:defs file:job];
        worker.alternativeStrategy = hasBeenRunBefore;
        return worker;
    }
    if ([toolId isEqualToString:@"jpegtran"]) {
        return [[JpegtranWorker alloc] initWithDefaults:defs file:job];
    }
    if ([toolId isEqualToString:@"jpegtran_progressive"]) {
        return [[JpegtranWorker alloc] initWithDefaults:defs progressive:YES file:job];
    }
    if ([toolId isEqualToString:@"jpegoptim"]) {
        return [[JpegoptimWorker alloc] initWithDefaults:defs file:job];
    }
    if ([toolId isEqualToString:@"guetzli"]) {
        return [[GuetzliWorker alloc] initWithDefaults:defs serialQueue:serialQueue file:job];
    }
    if ([toolId isEqualToString:@"gifsicle"]) {
        return [[GifsicleWorker alloc] initWithInterlace:NO quality:100 file:job];
    }
    if ([toolId isEqualToString:@"gifsicle_interlaced"]) {
        return [[GifsicleWorker alloc] initWithInterlace:YES quality:100 file:job];
    }
    if ([toolId isEqualToString:@"gifsicle_lossy"]) {
        return [[GifsicleWorker alloc] initWithInterlace:NO quality:(NSUInteger)MAX(0, [defs integerForKey:@"GifQuality"]) file:job];
    }
    if ([toolId isEqualToString:@"svgo"]) {
        return [[SvgoWorker alloc] initWithLossy:lossyEnabled job:job];
    }
    if ([toolId isEqualToString:@"svgcleaner"]) {
        return [[SvgcleanerWorker alloc] initWithLossy:lossyEnabled job:job];
    }
    if ([toolId isEqualToString:@"jpegconvert"]) {
        return [[JpegConvertWorker alloc] initWithQuality:[defs integerForKey:@"JpegOptimMaxQuality"] stripMetadata:[defs boolForKey:@"JpegTranStripAll"] defaults:defs file:job];
    }
    if ([toolId isEqualToString:@"gifresize"]) {
        GifsicleWorker *worker = [[GifsicleWorker alloc] initWithInterlace:NO quality:100 file:job];
        worker.resizeArguments = GifResizeArgumentsFromDefaults(defs);
        return worker;
    }
    // jpegli 为 Windows 专有（契约 platforms: ["windows"]），macOS 不会走到这里
    return nil;
}

@implementation Job (Workers)

- (void)enqueueWorkersInCPUQueue:(nonnull NSOperationQueue *)queue fileIOQueue:(nonnull NSOperationQueue *)aFileIOQueue serialQueue:(dispatch_queue_t)serialQueue defaults:(nonnull NSUserDefaults *)defaults {
    [self willChangeValueForKey:@"isBusy"];
    __block atomic_bool didEnqueue = false;
    NSBlockOperation *actualEnqueue = [NSBlockOperation blockOperationWithBlock:^{
        atomic_store(&didEnqueue, true);
        @synchronized(self) {
            [self doEnqueueWorkersInCPUQueue:queue serialQueue:serialQueue defaults:defaults];
        }
    }];
    __weak NSOperation *weakEnqueue = actualEnqueue;
    actualEnqueue.completionBlock = ^{
        // NSBlockOperation 在取消后不会执行 block；若被取消且没真正入队，通知 Job 收尾
        if (!atomic_load(&didEnqueue)) {
            NSOperation *op = weakEnqueue;
            if (op) {
                [self enqueueCancelled:op];
            }
        }
    };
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

- (void)enqueueCancelled:(NSOperation *)op {
    @synchronized(self) {
        // 只处理当前这一轮入队；旧一轮的 completion 可能迟到，不能误清新一轮的 workers
        if (![workers containsObject:op]) {
            return;
        }
        [self willChangeValueForKey:@"isBusy"];
        [workers removeAllObjects];
        [self didChangeValueForKey:@"isBusy"];
        self.isDone = YES;
        [self setStatus:@"wait" order:1 text:NSLocalizedString(@"Stopped", @"tooltip")];
    }
}
- (void)setSettingsHash:(NSArray *)allWorkers {
    // 用 SHA-256 而非已被弃用的 CC_MD5（缓存键，非安全用途，但能顺带去掉 -Wdeprecated 压制）
    // 键里必须同时包含 Worker 类型：不同工具的 settingsIdentifier 可能撞值（例如 svgo 与
    // svgcleaner 都是 5/6，pngquant 质量 62 与 zopfli level 4 也是 62），只哈希整数会让
    // 切换工具后误命中旧缓存。工具参数变化时两端一起升版本前缀，作废旧缓存。
    CC_SHA256_CTX sha256ctx = {};
    CC_SHA256_Init(&sha256ctx);
    CC_SHA256_Update(&sha256ctx, "6", 1); // to update when programs change
    for (Worker *w in allWorkers) {
        NSData *className = [NSStringFromClass([w class]) dataUsingEncoding:NSUTF8StringEncoding];
        uint32_t nameLength = (uint32_t)className.length;
        CC_SHA256_Update(&sha256ctx, &nameLength, sizeof(nameLength));
        CC_SHA256_Update(&sha256ctx, className.bytes, (CC_LONG)className.length);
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
    // 格式转换（PNG/BMP/WebP → JPEG）不是普通优化工具，单独持有、单独排队。
    // 它始终从原图编码：契约在转换时不会再加入其它工具，避免先量化再编码的双重损失。
    Worker *convertWorker = nil;
    NSInteger level = [defs integerForKey:@"AdvPngLevel"]; // AdvPNG setting is reused for all tools now
    BOOL lossyEnabled = [defs boolForKey:@"LossyEnabled"];
    if (lossyEnabled) {
        dispatch_async(dispatch_get_main_queue(), ^() {
            [defs setBool:YES forKey:@"LossyUsed"];
        });
    }

    // 工具链由共享契约 shared/toolchain.json 驱动（与 Windows 同一份规则），
    // macOS 的已知差异（level 递增/抑制、Guetzli 要求 !hasBeenRunBefore、Zopfli 替代策略、
    // 有损工具进 runFirst、没有 jpegli）在下方以 platformDeviations 的形式叠加。
    NSString *typeKey = nil;
    switch (input->fileType) {
        case FILETYPE_PNG: typeKey = @"png"; break;
        case FILETYPE_JPEG: typeKey = @"jpeg"; break;
        case FILETYPE_GIF: typeKey = @"gif"; break;
        case FILETYPE_SVG: typeKey = @"svg"; break;
        case FILETYPE_BMP: typeKey = @"bmp"; break;
        case FILETYPE_WEBP: typeKey = @"webp"; break;
        default:
            [self setError:NSLocalizedString(@"File is neither PNG, GIF nor JPEG", @"tooltip")];
            [self cleanup];
            return;
    }

    if (input->fileType == FILETYPE_PNG && hasBeenRunBefore) {
        level++;
    }

    NSDictionary *spec = IOContractLoadSpec();
    NSArray *tools = nil;
    id types = spec[@"types"];
    if ([types isKindOfClass:[NSDictionary class]]) {
        id list = types[typeKey];
        if ([list isKindOfClass:[NSArray class]]) {
            tools = list;
        }
    }
    if (!tools) {
        IOWarn("Toolchain contract has no tools for type %@", typeKey);
    }

    // macOS 端没有 jpegli（Windows 专有），默认只使用 jpegoptim
    NSString *jpegMode = [defs stringForKey:@"JpegToolMode"] ?: @"JpegOptim";
    BOOL lossy = lossyConverted;
    BOOL entryLossy = lossyConverted;

    for (NSDictionary *tool in tools) {
        if (![tool isKindOfClass:[NSDictionary class]]) {
            continue;
        }
        NSArray *platforms = tool[@"platforms"];
        if ([platforms isKindOfClass:[NSArray class]] && ![platforms containsObject:@"macos"]) {
            continue;
        }
        NSString *toolId = tool[@"id"];
        if (![toolId isKindOfClass:[NSString class]]) {
            continue;
        }

        // ---- macOS platformDeviations（与 shared/toolchain.json 中记录一致）----
        // level 递增后的工具抑制：level < 4 且启用 zopfli 时跳过 pngout；level < 2 且启用 oxipng 时跳过 pngcrush
        if ([toolId isEqualToString:@"pngout"] && level < 4 && [defs boolForKey:@"ZopfliEnabled"]) {
            continue;
        }
        if ([toolId isEqualToString:@"pngcrush"] && level < 2 && [defs boolForKey:@"OptiPngEnabled"]) {
            continue;
        }
        // Guetzli 额外要求 !hasBeenRunBefore
        if ([toolId isEqualToString:@"guetzli"] && hasBeenRunBefore) {
            continue;
        }

        if (!IOContractConditionsMatch(tool[@"when"], defs, lossyEnabled, !lossy, jpegMode)) {
            continue;
        }
        NSArray *unless = tool[@"unless"];
        if ([unless isKindOfClass:[NSArray class]] && unless.count &&
            IOContractConditionsMatch(unless, defs, lossyEnabled, !entryLossy, jpegMode)) {
            continue;
        }

        Worker *worker = IOContractWorkerForTool(toolId, defs, level, lossyEnabled, hasBeenRunBefore, serialQueue, self);
        if (!worker) {
            IODebug("Unknown tool id in toolchain contract: %@", toolId);
            continue;
        }

        NSArray *setFlags = tool[@"setFlags"];
        BOOL setsLossyConverted = [setFlags isKindOfClass:[NSArray class]] && [setFlags containsObject:@"lossyConverted"];

        if ([toolId isEqualToString:@"jpegconvert"]) {
            convertWorker = worker;
        } else if ([toolId isEqualToString:@"pngquant"] || [toolId isEqualToString:@"gifsicle_lossy"]) {
            // macOS 上这两类有损工具直接进 runFirst 串行队列
            [runFirst addObject:worker];
        } else {
            [worker_list addObject:worker];
        }

        if (setsLossyConverted) {
            lossy = YES;
        }
    }
    lossyConverted = lossy;

    if (!convertWorker && (input->fileType == FILETYPE_BMP || input->fileType == FILETYPE_WEBP)) {
        // BMP / WebP 没有可用的无损优化工具，转成 JPEG（有损）才有意义
        [self setError:NSLocalizedString(@"Enable lossy minification and \"Convert PNG/BMP/WebP to JPEG\" in Preferences to process BMP or WebP files", @"tooltip")];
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
        // 转换排在最后，等其它工具（如果有）全部结束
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
