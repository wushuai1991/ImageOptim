//
//  PngoutWorker.m
//  ImageOptim
//
//  Created by porneL on 29.wrz.07.
//  Copyright 2007 __MyCompanyName__. All rights reserved.
//

#import "PngoutWorker.h"
#import "../Job.h"
#import "../TempFile.h"
#import "../../log.h"
#include <signal.h>
#include <stdatomic.h>

@implementation PngoutWorker {
    /// 看门狗是否真的触发过（用于区分"超时被杀"与"工具自己失败"）
    atomic_bool timedOut;
}

- (instancetype)initWithLevel:(NSInteger)aLevel defaults:(NSUserDefaults *)defaults file:(Job *)aFile {
    if (self = [super initWithFile:aFile]) {
        level = !aLevel ? 2 : (aLevel >= 4 ? 0 : 1);
        removechunks = [defaults boolForKey:@"PngOutRemoveChunks"];
        timelimit = [self timelimitForLevel:aLevel];
    }
    return self;
}

- (NSInteger)settingsIdentifier {
    return level * 4 + removechunks * 2 + (timelimit < 60 ? 1 : 0);
}

/// Pngout 有自己的超时看门狗（timelimit 由文件大小/级别决定），不再叠加默认 5 分钟超时。
- (NSTimeInterval)taskTimeout {
    return 0;
}

- (BOOL)optimizeFile:(File *)file toTempPath:(NSURL *)temp {
    // uses stdout for file to force progress output to unbufferred stderr
    NSMutableArray *args = [NSMutableArray arrayWithObjects:@"-v", /*@"--",*/ file.path, @"-", nil];

    [args insertObject:@"-r" atIndex:0];

    NSInteger actualLevel = level;
    if ([file isLarge] && level < 2) {
        actualLevel++; // use faster setting for large files
    }

    if (actualLevel) { // s0 is default
        [args insertObject:[NSString stringWithFormat:@"-s%d", (int)actualLevel] atIndex:0];
    }

    if (!removechunks) { // -k0 (remove) is default
        [args insertObject:@"-k1" atIndex:0];
    }

    if (![self taskForKey:@"PngOut" bundleName:@"pngout" arguments:args]) {
        return NO;
    }

    NSError *err = nil;
    [[NSData new] writeToURL:temp atomically:NO];
    NSFileHandle *fileOutputHandle = [NSFileHandle fileHandleForWritingToURL:temp error:&err];

    if (!fileOutputHandle) {
        IOWarn("Can't create %@ %@", temp.path, err);
        return NO;
    }

    NSPipe *commandPipe = [NSPipe pipe];
    NSFileHandle *commandHandle = [commandPipe fileHandleForReading];

    [task setStandardOutput:fileOutputHandle];
    [task setStandardError:commandPipe];

    atomic_store(&timedOut, false);

    [self launchTask];

    // 超时必须独立于 RunLoop：worker 跑在 GCD 队列线程上，performSelector:afterDelay:
    // 依赖当前线程 RunLoop，而这些线程在等待管道输出时不会 spin，定时器等于永不触发。
    // 另外 pngout 卡死时通常**没有任何输出**，parseLine 里的 runloop 轮询也救不回来。
    dispatch_queue_t timerQueue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    __weak NSTask *weakTask = task;
    dispatch_block_t watchdog = dispatch_block_create(0, ^{
        NSTask *strongTask = weakTask;
        if (!strongTask.isRunning) {
            return;
        }
        atomic_store(&self->timedOut, true);
        IOWarn("PNGOUT exceeded %lds, interrupting pid %d", (long)self->timelimit, strongTask.processIdentifier);
        @try {
            [strongTask interrupt];
        } @catch (NSException *e) {
            IOWarn("Interrupting PNGOUT failed: %@", e);
        }
        // 宽限期：pngout 收到 SIGINT 会 flush 已产出的数据并以状态 2 退出（是合法结果）。
        // 宽限期后仍不退就强杀，避免 waitUntilExit 永久阻塞。
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), timerQueue, ^{
            NSTask *delayedTask = weakTask;
            if (!delayedTask.isRunning) {
                return;
            }
            IOWarn("PNGOUT did not exit after interrupt, killing pid %d", delayedTask.processIdentifier);
            kill(delayedTask.processIdentifier, SIGKILL);
        });
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timelimit * NSEC_PER_SEC)), timerQueue, watchdog);

    [self parseLinesFromHandle:commandHandle];

    dispatch_block_cancel(watchdog);

    [task waitUntilExit];
    [self cancelWatchdog];
    [commandHandle closeFile];
    [fileOutputHandle closeFile];

    int status = [task terminationStatus]; // status = 2 early exit
    if (atomic_load(&timedOut)) {
        // 超时被迫中断：状态 2 + 已有产出仍然可用（pngout 会 flush 后自退），否则本次作废
        IOWarn("PNGOUT hit %lds limit (status %d, partial size %ld)", (long)timelimit, status, (long)fileSizeOptimized);
    }
    if (status && (status != 2 || !fileSizeOptimized)) {
        return NO;
    }

    if (fileSizeOptimized) {
        return [job setFileOptimized:[file tempCopyOfPath:temp] toolName:@"PNGOUT"];
    }
    return NO;
}

- (BOOL)makesNonOptimizingModifications {
    return removechunks;
}

- (BOOL)parseLine:(NSString *)line {
    // 原实现在这里 poke 一次 RunLoop 让 afterDelay 定时器有机会触发；看门狗改到
    // dispatch_after 之后不再需要，且这个调用在无 RunLoop 线程上本身就是空转。
    NSScanner *scan = [NSScanner scannerWithString:line];

    if ([line length] > 4 && [[line substringToIndex:4] isEqual:@"Out:"]) {
        [scan setScanLocation:4];
        int byteSize = 0;
        if ([scan scanInt:&byteSize] && byteSize) {
            fileSizeOptimized = byteSize;
        }
    } else if ([line length] >= 3 && [line characterAtIndex:2] == '%') {
    } else if ([line length] >= 4 && [[line substringToIndex:4] isEqual:@"Took"]) {
        return YES;
    }
    return NO;
}

@end
