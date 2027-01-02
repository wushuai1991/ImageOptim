//
//  Created by porneL on 8.wrz.07.
//

#import "Job.h"
#import "JobPrivate.h"
#import "TempFile.h"
#import "ImageOptimController.h"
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
#import <sys/xattr.h>
#import "log.h"
#include "ResultsDb.h"
#include <CommonCrypto/CommonDigest.h>

@interface ToolStats : NSObject {
@public
    NSString *name;
    NSUInteger fileSize;
    double ratio;
}
@end

@implementation ToolStats
- (instancetype)initWithName:(NSString *)aName oldSize:(NSUInteger)oldSize newSize:(NSUInteger)size {
    if ((self = [super init])) {
        name = aName;
        fileSize = size;
        ratio = (double)oldSize / (double)size;
    }
    return self;
}
@end

// 核心状态 / 快照 / 生命周期。工具链构建、保存、回退分别在
// Job+Workers.m、Job+Saving.m、Job+Revert.m 里。
@implementation Job

@synthesize workersPreviousResults, filePath, displayName, statusText, statusOrder, statusImageName, bestToolName, isFailed, isDone;

- (instancetype)initWithFilePath:(nonnull NSURL *)aPath resultsDatabase:(nullable ResultsDb *)aDb {
    if (self = [self init]) {
        workersPreviousResults = [NSMutableDictionary new];
        bestTools = [NSMutableDictionary new];
        filePath = aPath;
        db = aDb;
        self.displayName = [[NSFileManager defaultManager] displayNameAtPath:filePath.path];
        [self setStatus:@"wait" order:0 text:NSLocalizedString(@"Waiting to be optimized", @"tooltip")];
    }
    return self;
}

- (nonnull NSString *)fileName {
    if (displayName) return displayName;
    return [filePath lastPathComponent];
}

- (nullable File *)optimizedFileWithFallback:(BOOL)fallback {
    File *optimizedFile = self.wipInput;
    if (optimizedFile) {
        return optimizedFile;
    }
    optimizedFile = self.savedOutput;
    if (optimizedFile) {
        return optimizedFile;
    }
    if (fallback) {
        return self.unoptimizedInput;
    } else {
        return nil;
    }
}

- (NSNumber *)percentOptimized {
    File *optimizedFile = self.wipInput;
    if (optimizedFile == self.unoptimizedInput && !self.savedOutput) {
        return nil; // early work in progress, don't display anything
    }

    optimizedFile = [self optimizedFileWithFallback:false];
    if (!optimizedFile && self.isDone && !self.isFailed) {
        return [NSNumber numberWithInteger:0];
    }

    NSUInteger byteSizeOptimized = [self optimizedFileWithFallback:false].byteSize;
    NSUInteger byteSizeOriginal = self.initialInput.byteSize;

    if (!byteSizeOptimized) {
        return nil;
    }
    double p = 100.0 - 100.0 * (double)byteSizeOptimized / (double)byteSizeOriginal;
    if (p < 0) return [NSNumber numberWithInteger:0];
    return [NSNumber numberWithDouble:p];
}

- (BOOL)isOptimized {
    File *unoptimizedInput = self.unoptimizedInput;
    File *optimizedFile = [self optimizedFileWithFallback:false];

    if (!optimizedFile || unoptimizedInput == optimizedFile) {
        return NO;
    }

    return optimizedFile.byteSize < unoptimizedInput.byteSize;
}

- (NSNumber *)byteSizeOptimized {
    File *input = [self optimizedFileWithFallback:true];

    return [NSNumber numberWithUnsignedInteger:input.byteSize];
}

- (NSNumber *)byteSizeOriginal {
    File *input = self.initialInput;
    if (!input) {
        return nil;
    }
    return [NSNumber numberWithUnsignedInteger:input.byteSize];
}

- (void)updateBestToolName:(ToolStats *)newTool {
    bestTools[newTool->name] = newTool;

    NSString *smallestFileToolName = nil;
    NSUInteger smallestFile = self.unoptimizedInput.byteSize;
    NSString *bestRatioToolName = nil; float bestRatio = 0;
    for (NSString *name in bestTools) {
        ToolStats *t = bestTools[name];
        if (t->ratio > bestRatio) {bestRatioToolName = name; bestRatio = t->ratio;}
        if (t->fileSize < smallestFile) {smallestFileToolName = name; smallestFile = t->fileSize;}
    }
    NSString *newBestToolName;
    if (smallestFileToolName && bestRatioToolName && ![bestRatioToolName isEqualToString:smallestFileToolName]) {
        newBestToolName = [NSString stringWithFormat:NSLocalizedString(@"%@+%@", "toolname+toolname in Best Tool column"), bestRatioToolName, smallestFileToolName];
    } else {
        newBestToolName = smallestFileToolName ? smallestFileToolName : bestRatioToolName;
    }
    if (![newBestToolName isEqualToString:self.bestToolName]) {
        self.bestToolName = newBestToolName;
    }
}

- (void)setNewFileInitial:(nullable File *)initial {
    @synchronized(self) {
        [self willChangeValueForKey:@"byteSizeOriginal"];
        self.initialInput = initial;
        self.unoptimizedInput = initial;
        self.revertFile = nil;
        self.savedOutput = nil;
        self.bestToolName = nil;
        [self didChangeValueForKey:@"byteSizeOriginal"];
        lossyConverted = NO;
        forcedOutput = NO;
        [bestTools removeAllObjects];
    }
    [self setFileOptimized:initial];
}

- (void)setFileOptimized:(nullable File *)newFile {
    [self willChangeValueForKey:@"byteSizeOptimized"];
    [self willChangeValueForKey:@"percentOptimized"];
    self.wipInput = newFile;
    [self didChangeValueForKey:@"percentOptimized"];
    [self didChangeValueForKey:@"byteSizeOptimized"];
}

- (BOOL)isFormatConversion {
    File *optimized = self.wipInput ?: self.savedOutput;
    File *original = self.unoptimizedInput;
    return optimized && original && optimized->fileType != original->fileType;
}

- (BOOL)setConversionOutput:(TempFile *)newFile toolName:(NSString *)toolname {
    if (!newFile) {
        return NO;
    }

    @synchronized(self) {
        IODebug("%@ converted file %@ from %lu to %lu bytes in %@",
                toolname, _unoptimizedInput.path.path,
                (unsigned long)self.unoptimizedInput.byteSize, (unsigned long)newFile.byteSize,
                newFile.path.path);

        forcedOutput = YES;
        [self setFileOptimized:newFile];
        // 转换/缩放是最后一步，直接用它作为"最佳工具"名字，避免体积变大时被 updateBestToolName 判为无收益
        dispatch_async(dispatch_get_main_queue(), ^{
            [self setBestToolName:toolname];
        });
    }
    return YES;
}

- (BOOL)setFileOptimized:(TempFile *)newFile toolName:(NSString *)toolname {
    if (!newFile) {
        return NO;
    }

    NSUInteger newSize = newFile.byteSize;
    BOOL changed = NO;
    @synchronized(self) {
        File *oldFile = self.wipInput;
        NSUInteger oldSize = oldFile.byteSize;

        BOOL isSmaller = newSize && newSize < oldSize;
        IODebug("%@ %@ file %@ from %lu to %lu in %@",
                toolname,
                isSmaller ? @"optimized" : @"did not optimize",
                _unoptimizedInput.path.path,
                (unsigned long)oldSize, (unsigned long)newSize,
                newFile.path.path);
        if (isSmaller) {
            [self setFileOptimized:newFile];
            ToolStats *stats = [[ToolStats alloc] initWithName:toolname oldSize:oldSize newSize:newSize];
            dispatch_async(dispatch_get_main_queue(), ^{
                [self updateBestToolName:stats];
            });
            changed = YES;
        }
    }
    return changed;
}

-(BOOL)removeExtendedAttrAtURL:(NSURL *)path
{
    NSDictionary *extAttrToRemove = @{ @"com.apple.FinderInfo"  : @1,
                                       @"com.apple.ResourceFork": @1,
                                       @"com.apple.quarantine"  : @1,
                                       @"com.apple.metadata:kMDItemWhereFroms": @1,
                                    };

    const char *fileSystemPath = [path.path fileSystemRepresentation];

    // call with NULL for the char *namebuf param first
    // in this case the method returns the size of the attributes buffer
    ssize_t size = listxattr(fileSystemPath, NULL, 0, 0);

    if (size <= 0) {
        return YES; // no attributes to remove
    }

    char *nameBuf = malloc((size_t)size);
    if (!nameBuf) {
        IOWarn("Out of memory reading extended attrs of %@", path.path);
        return NO;
    }

    size = listxattr(fileSystemPath, nameBuf, (size_t)size, 0);
    if (size <= 0) {
        free(nameBuf);
        return NO; // failed to read promised attrs
    }

    ssize_t i = 0;
    while (i < size) {
        char *utf8name = &nameBuf[i];
        size_t nameLen = strlen(utf8name);
        if (nameLen == 0) {
            break;
        }
        i += (ssize_t)nameLen + 1; // attrs are 0-terminated one after another

        NSString *name = @(utf8name);
        if (extAttrToRemove[name]) {
            if (removexattr(fileSystemPath, utf8name, 0) == 0) {
                IODebug("Removed %s from %@", utf8name, path.path);
            } else {
                IOWarn("Can't remove %s from %@", utf8name, path.path);
                free(nameBuf);
                return NO;
            }
        }
    }

    free(nameBuf);
    return YES;
}

- (BOOL)trashFileAtURL:(NSURL *)path resultingItemURL:(NSURL **)returning error:(NSError **)err {
    NSFileManager *fm = [NSFileManager defaultManager];
    if (returning) *returning = nil;

    if ([fm trashItemAtURL:path resultingItemURL:returning error:err]) {
        return YES;
    }
    if (err) {
        IOWarn("Recovering trashing error %@", *err); // may fail on network drives
    }
    sleep(1); // network drives lag?

    if (![fm fileExistsAtPath:path.path]) {
        // the file got deleted anyway?
        return YES;
    }

    // 兜底直接放到 ~/.Trash，但不能覆盖/删除里面已有的同名文件（那会永久销毁用户之前丢弃的文件）。
    // 同名时追加 " 2"、" 3"… 找一个空位。
    NSURL *trashDir = [[NSURL fileURLWithPath:NSHomeDirectory() isDirectory:YES] URLByAppendingPathComponent:@".Trash" isDirectory:YES];
    NSString *baseName = [path lastPathComponent];
    for (NSUInteger i = 0; i < 10000; i++) {
        NSString *candidateName = i == 0 ? baseName : [NSString stringWithFormat:@"%@ %lu", baseName, (unsigned long)(i + 1)];
        NSURL *trashedPath = [trashDir URLByAppendingPathComponent:candidateName];
        if ([fm fileExistsAtPath:trashedPath.path]) {
            continue;
        }

        if ([fm moveItemAtURL:path toURL:trashedPath error:err]) {
            if (returning) *returning = trashedPath;
            return YES;
        }
        IOWarn("Can't move %@ to %@: %@", path.path, trashedPath.path, err ? *err : nil);
        return NO;
    }
    IOWarn("Gave up finding a free name in Trash for %@", path.path);
    return NO;
}

- (void)stopAllWorkers {
    @synchronized(self) {
        [self willChangeValueForKey:@"isBusy"];
        [workers makeObjectsPerformSelector:@selector(cancel)];
        [workers removeAllObjects];
        [self didChangeValueForKey:@"isBusy"];
        stopping = NO;
    }
}

- (void)cleanup {
    [self stopAllWorkers];
    [self setFileOptimized:nil];
}

- (BOOL)isBusy {
    return [workers count] > 0;
}

- (BOOL)stop {
    if (![self isStoppable]) {
        return NO;
    }
    @synchronized(self) {
        if (!self.isDone) {
            stopping = YES;
            [self willChangeValueForKey:@"isBusy"];
            for (Worker *w in workers) {
                if (![w isKindOfClass:[Save class]]) {
                    [w cancel];
                }
            }
            [self didChangeValueForKey:@"isBusy"];
        }
    }
    return YES;
}

- (BOOL)isStoppable {
    return stopping || (!self.isDone && [self isBusy]);
}

- (void)updateStatusOfWorker:(nullable Worker *)currentWorker running:(BOOL)started {
    NSOperation *running = nil;

    [self willChangeValueForKey:@"isBusy"];
    @synchronized(self) {
        if (currentWorker && started) {
            running = currentWorker;
        } else {
            // technically I should pause all queues before that loop, but I'm going to allow some false "wait" icons instead
            for (NSOperation *op in workers) {
                // worker sets started:NO when it's ending, but isExecuting still shows true for it
                // Worker class is limited to user-visible workers (there are other for enqueuing, saving, etc.)
                if (op != currentWorker && [op isExecuting] && [op isKindOfClass:[Worker class]]) {
                    running = op;
                    break;
                }
            }
        }
    }
    [self didChangeValueForKey:@"isBusy"];

    if (running) {
        NSString *name = [[running className] stringByReplacingOccurrencesOfString:@"Worker" withString:@""];
        [self setStatus:@"progress" order:4 text:[NSString stringWithFormat:NSLocalizedString(@"Started %@", @"command name, tooltip"), name]];
    } else {
        [self setStatus:@"wait" order:1 text:NSLocalizedString(@"Waiting to be optimized", @"tooltip")];
    }
}

- (void)setError:(nonnull NSString *)text {
    self.isFailed = YES;
    [self setStatus:@"err" order:9 text:text];
}

- (void)setStatus:(nonnull NSString *)imageName order:(NSInteger)order text:(nonnull NSString *)text {
    // Keep failed status visible instead of replacing with progress/noopt/etc
    if (self.isFailed && ![imageName isEqualToString:@"ok"] && ![imageName isEqualToString:@"err"]) {
        return;
    }

    self->statusOrder = order;
    self.statusText = text;
    self.statusImageName = imageName;
}

- (nonnull NSString *)description {
    return [NSString stringWithFormat:@"%@ %ld/%ld/%ld (workers %ld) s=%d d=%d/%d %@", self.filePath,
            [self.byteSizeOriginal longValue],(long)self.wipInput.byteSize,(long)self.savedOutput.byteSize,
            [workers count], stopping, isDone, isFailed, self.statusText];
}

#pragma mark QL

- (NSURL *)previewItemURL {
    return [self optimizedFileWithFallback:true].path;
}

- (NSString *)previewItemTitle {
    return displayName;
}

// 回退链路：只有三十行，且与核心状态（isDone / revertFile）耦合紧，留在主文件里
- (BOOL)canRevert {
    return self.revertFile && self.isDone && !stopping;
}

- (BOOL)revert {
    if (![self canRevert]) {
        return NO;
    }
    [self cleanup];

    File *revertFile = self.revertFile;

    NSUInteger byteSizeOriginal = revertFile.byteSize;
    if (byteSizeOriginal != [File byteSize:revertFile.path]) {
        IOWarn(@"Revert path '%@' has wrong size, %ld expected", revertFile.path, (long)byteSizeOriginal);
        return NO;
    }

    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *err = nil;
    NSURL *newFilePath = nil;
    if (![fm replaceItemAtURL:filePath withItemAtURL:revertFile.path backupItemName:nil options:NSFileManagerItemReplacementUsingNewMetadataOnly resultingItemURL:&newFilePath error:&err]) {
        IOWarn(@"Can't revert: %@ due to %@", revertFile.path, err);
        return NO;
    }

    if (newFilePath) {
        filePath = [newFilePath copy];
    }
    [filePath removeAllCachedResourceValues];
    [self setNewFileInitial:[self.revertFile copyOfPath:filePath]];
    [self setStatus:@"noopt" order:6 text:NSLocalizedString(@"Reverted to original", @"tooltip")];
    return YES;
}

@end
