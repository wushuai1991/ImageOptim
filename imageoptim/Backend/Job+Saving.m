//
//  Job+Saving.m
//
//  Job 的拆分之一：保存与落盘（结果保存、格式转换输出、原子替换、权限/时间戳、
//  写结果缓存）。这部分是全项目最"碰用户数据"的代码，拆分时逐行搬移、零逻辑改动。
//

#import "Job.h"
#import "JobPrivate.h"
#import "File.h"
#import "TempFile.h"
#import "ResultsDb.h"
#import "log.h"
#import <sys/xattr.h>
#include <errno.h>
#include <fcntl.h>
#include <string.h>
#include <unistd.h>

@implementation Job (Saving)

- (BOOL)saveResult {
    File *fileToSave = self.wipInput;
    if (!fileToSave) {
        return NO;
    }

    // 产物类型与原图不同 → 这是一次格式转换（PNG/BMP → JPEG），必须另存新文件
    File *original = self.unoptimizedInput;
    if (original && fileToSave->fileType != original->fileType) {
        return [self saveConvertedFile:fileToSave];
    }

    @try {
        NSFileManager *fm = [NSFileManager defaultManager];

        NSError *error = nil;
        NSURL *moveFromPath = fileToSave.path;
        NSURL *enclosingDir = [filePath URLByDeletingLastPathComponent];
        NSURL *preserveTempURL = nil;

        // Dropbox is super buggy and actually loses files when they're moved/trashed quickly
        BOOL isDropboxFolder = [fm fileExistsAtPath:[enclosingDir URLByAppendingPathComponent:@".dropbox"].path] || [filePath.path containsString: @"/Dropbox/"];
        if (isDropboxFolder) {
            IOWarn("Detected path %@ is inside Dropbox. Will try to avoid Dropbox's bugs.", filePath);
        }

        if (![fm isWritableFileAtPath:enclosingDir.path]) {
            IOWarn("The file %@ is in non-writeable directory %@", filePath.path, enclosingDir.path);
            return NO;
        }

        if (!isDropboxFolder && preservePermissions) {
            NSString *writeToFilename = [[NSString stringWithFormat:@".%@~imageoptim", [filePath.lastPathComponent stringByDeletingPathExtension]] stringByAppendingPathExtension:filePath.pathExtension];
            NSURL *writeToURL = [enclosingDir URLByAppendingPathComponent:writeToFilename];
            NSString *writeToPath = writeToURL.path;
            preserveTempURL = writeToURL;

            __block BOOL hiddenFileHasOriginal = NO;
            __block BOOL hiddenFileOverwritten = NO;

            // 失败回滚，避免原文件只剩在隐藏临时文件里（甚至丢失）：
            // - 还没开始覆盖隐藏文件时，隐藏文件本身就是原图（含原始元数据），直接换回 filePath；
            // - 已经开始覆盖后，filePath 上保留的原图副本才是安全的，清掉可能写坏的隐藏文件。
            void (^rollbackPreservePermissions)(void) = ^{
                if (!hiddenFileHasOriginal) {
                    return;
                }
                NSError *rollbackError = nil;
                if (!hiddenFileOverwritten) {
                    if ([fm fileExistsAtPath:self->filePath.path]) {
                        if (![fm replaceItemAtURL:self->filePath withItemAtURL:writeToURL backupItemName:nil options:0 resultingItemURL:nil error:&rollbackError]) {
                            IOWarn("Rollback: can't restore original %@: %@", self->filePath.path, rollbackError);
                        }
                    } else if (![fm moveItemAtURL:writeToURL toURL:self->filePath error:&rollbackError]) {
                        IOWarn("Rollback: can't move original back to %@: %@", self->filePath.path, rollbackError);
                    }
                } else {
                    [fm removeItemAtURL:writeToURL error:nil];
                }
                hiddenFileHasOriginal = NO;
            };

            if ([fm fileExistsAtPath:writeToPath]) {
                if ([self trashFileAtURL:writeToURL resultingItemURL:nil error:&error]) {
                } else {
                    IOWarn("%@", error);
                    error = nil;
                    if (![fm removeItemAtURL:writeToURL error:&error]) {
                        IOWarn("%@", error);
                        return NO;
                    }
                }
            }

            // move destination to temporary location that will be overwritten
            if (![fm moveItemAtURL:filePath toURL:writeToURL error:&error]) {
                IOWarn("Can't move to %@ %@", writeToPath, error);
                return NO;
            }
            hiddenFileHasOriginal = YES;

            // copy original data for trashing under original file name
            if (![fm copyItemAtURL:writeToURL toURL:filePath error:&error]) {
                IOWarn("Can't write to %@ %@", filePath.path, error);
                rollbackPreservePermissions();
                return NO;
            }

            // 先按元数据校验，保持"出错就早退"的语义——不必把整个文件读进来才知道大小
            NSUInteger sourceSize = [File byteSize:fileToSave.path];
            if (sourceSize != fileToSave.byteSize) {
                IOWarn("Temp file size %u does not match expected %u in %@ for %@", (unsigned int)sourceSize, (unsigned int)fileToSave.byteSize, fileToSave.path, filePath.path);
                rollbackPreservePermissions();
                return NO;
            }

            if (sourceSize < 8) {
                IOWarn("File %@ is suspiciously small, could be truncated", fileToSave.path);
                rollbackPreservePermissions();
                return NO;
            }

            NSFileHandle *readhandle = [NSFileHandle fileHandleForReadingAtPath:fileToSave.path.path];
            if (!readhandle) {
                IOWarn("Unable to read %@", fileToSave.path);
                rollbackPreservePermissions();
                return NO;
            }

            // 从这里开始会改写隐藏文件（原图内容），一旦失败只能保留 filePath 上的原图副本
            hiddenFileOverwritten = YES;

            // overwrite old file that is under temporary name (so only content is replaced, not file metadata)
            NSFileHandle *writehandle = [NSFileHandle fileHandleForWritingToURL:writeToURL error:nil];
            if (!writehandle) {
                IOWarn("Unable to open %@ for writing. Check file permissions.", filePath.path);
                [readhandle closeFile];
                rollbackPreservePermissions();
                return NO;
            }

            // 分块搬运。原来用 NSData dataWithContentsOfURL: 把整个优化结果读进内存，
            // 几百 MB 的图会瞬间吃掉同量级内存；改为 1MB 分块 + 自动释放池。
            const NSUInteger chunkSize = 1024 * 1024;
            NSUInteger totalWritten = 0;
            BOOL writeFailed = NO;
            @try {
                for (;;) {
                    @autoreleasepool {
                        NSData *chunk = [readhandle readDataOfLength:chunkSize];
                        if (!chunk.length) {
                            break;
                        }
                        [writehandle writeData:chunk]; // this throws on failure
                        totalWritten += chunk.length;
                    }
                }
                [writehandle truncateFileAtOffset:totalWritten];
            } @catch (NSException *e) {
                writeFailed = YES;
                IOWarn("Exception while writing %@: %@", writeToPath, e);
            } @finally {
                [readhandle closeFile];
                [writehandle closeFile];
            }

            if (writeFailed || totalWritten != sourceSize) {
                IOWarn("Wrote %u bytes but expected %u in %@ for %@", (unsigned int)totalWritten, (unsigned int)sourceSize, fileToSave.path, filePath.path);
                rollbackPreservePermissions();
                return NO;
            }

            moveFromPath = writeToURL;
        }

        if (preserveDates) {
            NSDictionary *originalAttributes = [fm attributesOfItemAtPath:filePath.path error:&error];
            if (error != NULL) {
                IOWarn("Can't get attributes for %@ %@", filePath.path, error);
                if (preserveTempURL) {
                    [fm removeItemAtURL:preserveTempURL error:nil];
                }
                return NO;
            }

            NSDictionary *attributesToTransfer = [NSDictionary dictionaryWithObjectsAndKeys:[originalAttributes fileCreationDate], NSFileCreationDate, [originalAttributes fileModificationDate], NSFileModificationDate, NULL];
            [fm setAttributes:attributesToTransfer ofItemAtPath:moveFromPath.path error:&error];
            if (error != NULL) {
                IOWarn("Could not set creation and modification date for %@ %@", filePath.path, error);
                if (preserveTempURL) {
                    [fm removeItemAtURL:preserveTempURL error:nil];
                }
                return NO;
            }
        }

        NSURL *revertPathTmp;
        if (!isDropboxFolder && [self trashFileAtURL:filePath resultingItemURL:&revertPathTmp error:&error]) {
            if (!self.revertFile) {
                File *previous = self.unoptimizedInput;
                self.revertFile = [previous copyOfPath:revertPathTmp size:previous.byteSize];
            }
        } else {
            IOWarn("Can't trash %@ %@", filePath.path, error);
            NSString *backupFileName = [[[filePath lastPathComponent] stringByAppendingString:@"~bak"] stringByAppendingPathExtension:[filePath pathExtension]];
            NSURL *backupPath = [enclosingDir URLByAppendingPathComponent:backupFileName];

            BOOL moved = [fm moveItemAtURL:filePath toURL:backupPath error:&error];
            if (!moved) {
                [fm removeItemAtURL:backupPath error:nil];
                moved = [fm moveItemAtURL:filePath toURL:backupPath error:&error];
            }

            if (moved) {
                if (isDropboxFolder) {
                    sleep(1); // give the buggy thing time to sync
                }
                NSURL *trashedPath = nil;
                if ([fm trashItemAtURL:backupPath resultingItemURL:&trashedPath error:nil]) {
                    backupPath = trashedPath;
                }

                if (!self.revertFile && backupPath) {
                    self.revertFile = [self.unoptimizedInput copyOfPath:backupPath];
                }
            } else {
                IOWarn("Can't move to %@ %@", backupPath, error);
                if (preserveTempURL) {
                    [fm removeItemAtURL:preserveTempURL error:nil];
                }
                return NO;
            }
        }

        if (![fm moveItemAtURL:moveFromPath toURL:filePath error:&error]) {
            IOWarn("Failed to move from %@ to %@; %@", moveFromPath.path, filePath.path, error);

            // 原文件已经被移入废纸篓，但新文件没搬过来：把原文件从废纸篓还原，避免原路径上文件消失
            if (![fm fileExistsAtPath:filePath.path] && self.revertFile) {
                NSURL *restoreSource = self.revertFile.path;
                if (restoreSource && [fm fileExistsAtPath:restoreSource.path]) {
                    NSError *restoreError = nil;
                    if ([fm moveItemAtURL:restoreSource toURL:filePath error:&restoreError]) {
                        self.revertFile = nil;
                        IOWarn("Restored original %@ from trash after failed save", filePath.path);
                    } else {
                        IOWarn("Can't restore original %@ from %@: %@", filePath.path, restoreSource.path, restoreError);
                    }
                }
            }
            if (preserveTempURL) {
                [fm removeItemAtURL:preserveTempURL error:nil];
            }
            return NO;
        }

        [filePath removeAllCachedResourceValues];
        self.savedOutput = [fileToSave copyOfPath:filePath size:fileToSave.byteSize];
        [self setFileOptimized:nil];
        if (isDropboxFolder) {
            sleep(1); // give the buggy thing time to sync
        }
        [self removeExtendedAttrAtURL:filePath];
    }
    @catch (NSException *e) {
        IOWarn("Exception thrown %@ while saving %@", e, filePath.path);
        return NO;
    }

    return YES;
}

/// 格式转换（PNG/BMP → JPEG）的落盘：写入新的 .jpg 文件，原文件按设置保留或移入废纸篓。
- (BOOL)saveConvertedFile:(File *)convertedFile {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSError *error = nil;

    NSURL *directory = [filePath URLByDeletingLastPathComponent];
    if (convertIntoSubdir) {
        directory = [directory URLByAppendingPathComponent:@"jpg-tran" isDirectory:YES];
        if (![fm createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:&error]) {
            IOWarn(@"Can't create %@: %@", directory.path, error);
            return NO;
        }
    }

    if (![fm isWritableFileAtPath:directory.path]) {
        IOWarn(@"The directory %@ is not writable", directory.path);
        return NO;
    }

    NSURL *targetURL = [self availableJpegURLInDirectory:directory];
    if (!targetURL) {
        return NO;
    }

    // 目标名已用 O_EXCL 占位，这里用 rename 原子覆盖占位文件（同卷一步完成）
    BOOL written = NO;
    if (rename([convertedFile.path.path fileSystemRepresentation], [targetURL.path fileSystemRepresentation]) == 0) {
        written = YES;
    } else {
        // 临时文件通常与目标不同卷，rename 失败时退化为：复制到目标目录的临时中转文件，
        // 再 rename 原子替换占位文件（不能直接 copy 覆盖，否则会绕过 O_EXCL 占位重新引入并发覆盖）
        IOWarn(@"Can't move %@ to %@: %s", convertedFile.path.path, targetURL.path, strerror(errno));
        NSString *stagingName = [NSString stringWithFormat:@".imageoptim-%@.tmp", [[NSUUID UUID] UUIDString]];
        NSURL *stagingURL = [directory URLByAppendingPathComponent:stagingName];
        error = nil;
        if ([fm copyItemAtURL:convertedFile.path toURL:stagingURL error:&error]) {
            if (rename([stagingURL.path fileSystemRepresentation], [targetURL.path fileSystemRepresentation]) == 0) {
                written = YES;
                [fm removeItemAtURL:convertedFile.path error:nil];
            } else {
                IOWarn(@"Can't replace %@: %s", targetURL.path, strerror(errno));
                [fm removeItemAtURL:stagingURL error:nil];
            }
        } else {
            IOWarn(@"Can't write %@: %@", targetURL.path, error);
        }
    }
    if (!written) {
        // 删除自己占位的空文件，避免留下 0 字节的 .jpg
        [fm removeItemAtURL:targetURL error:nil];
        return NO;
    }

    if (convertRemoveOriginal) {
        NSError *removeError = nil;
        if (![self trashFileAtURL:filePath resultingItemURL:nil error:&removeError]) {
            IOWarn(@"Can't remove original %@: %@", filePath.path, removeError);
        }
    }

    self.savedOutput = [[File alloc] initWithType:convertedFile->fileType size:convertedFile.byteSize fromPath:targetURL];
    [self setFileOptimized:nil];

    // 记入结果缓存：同一原图 + 同一套设置不必再转换一次，否则重复运行会不断生成 "xxx 2.jpg"
    if (self.savedOutput && db) {
        [db setUnoptimizableFileHash:inputFileHash size:self.unoptimizedInput.byteSize];
    }

    return self.savedOutput != nil;
}

/// 与原文件同名的 .jpg；已被占用时追加 " 2"、" 3"…
/// 用 open(O_CREAT|O_EXCL) 原子占位，避免多个并发转换任务选中同一个名字后互相覆盖。
/// 全部候选都被占用时返回 nil（调用方报错），不再退回随机文件名——
/// 随机名会把"重名"变成"静默生成一个不可预测的文件名"，且下一次转换仍会撞名。
- (NSURL *)availableJpegURLInDirectory:(NSURL *)directory {
    NSString *baseName = [[filePath lastPathComponent] stringByDeletingPathExtension];

    static const NSInteger maxAttempts = 100000;
    for (NSInteger i = 1; i < maxAttempts; i++) {
        NSString *name = i == 1
            ? [baseName stringByAppendingPathExtension:@"jpg"]
            : [[NSString stringWithFormat:@"%@ %ld", baseName, (long)i] stringByAppendingPathExtension:@"jpg"];
        NSURL *candidate = [directory URLByAppendingPathComponent:name];
        int fd = open([candidate.path fileSystemRepresentation], O_CREAT | O_EXCL | O_WRONLY, 0644);
        if (fd >= 0) {
            close(fd);
            return candidate;
        }
        if (errno == EEXIST) {
            continue;
        }
        IOWarn(@"Can't reserve %@: %s", candidate.path, strerror(errno));
        return nil;
    }

    IOWarn(@"Gave up finding a free .jpg name for %@ in %@ after %ld attempts", baseName, directory.path, (long)maxAttempts);
    return nil;
}

- (void)setNooptStatus {
    [self setFileOptimized:nil]; // Needed to update 0% optimized display
    [self setStatus:@"noopt" order:5 text:NSLocalizedString(@"File cannot be optimized any further", @"tooltip")];
    self.isDone = YES;
    [self stopAllWorkers];
}

- (void)saveResultAndUpdateStatus {
    assert([self isBusy]);
    // 用户已点停止：不落盘、不写缓存（与 Windows 端行为一致）
    if (stopping) {
        self.isDone = YES;
        [self setStatus:@"wait" order:1 text:NSLocalizedString(@"Stopped", @"tooltip")];
        [self cleanup];
        return;
    }
    // 格式转换即使体积变大也要落盘（换格式本身是目的）
    if ([self isOptimized] || [self isFormatConversion] || forcedOutput) {
        BOOL saved = [self saveResult];
        self.isDone = YES;
        [self stopAllWorkers];
        if (saved) {
            [self setStatus:@"ok" order:7 text:[NSString stringWithFormat:NSLocalizedString(@"Optimized successfully with %@", @"tooltip"), bestToolName]];
        } else {
            [self setError:NSLocalizedString(@"Optimized file could not be saved", @"tooltip")];
        }
    } else {
        [self setNooptStatus];
        if (!stopping && !self.isFailed) {
            [db setUnoptimizableFileHash:inputFileHash size:self.unoptimizedInput.byteSize];
        }
    }
}

@end
