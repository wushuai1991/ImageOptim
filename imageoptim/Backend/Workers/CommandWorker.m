//
//  Worker.m
//
//  Created by porneL on 23.wrz.07.
//

#import "CommandWorker.h"
#include <unistd.h>
#include <signal.h>
#include <stdatomic.h>
#import "../Job.h"
#import "../File.h"
#import "../../log.h"

@interface CommandWorker () {
    dispatch_block_t watchdogBlock;
}
- (void)startWatchdog;
@end

@implementation CommandWorker {
}

- (BOOL)parseLine:(NSString *)line {
    /* stub */
    return NO;
}

- (void)parseLinesFromHandle:(NSFileHandle *)commandHandle {
    NSData *temp;
    char inputBuffer[4096];
    NSInteger inputBufferPos = 0;
    while ((temp = [commandHandle availableData]) && [temp length]) {
        const char *tempBytes = [temp bytes];
        NSInteger bytesPos = 0, bytesLength = [temp length];

        while (bytesPos < bytesLength) {
            if (tempBytes[bytesPos] == '\n' || tempBytes[bytesPos] == '\r' || inputBufferPos == sizeof(inputBuffer) - 1) {
                inputBuffer[inputBufferPos] = '\0';
                if ([self parseLine:@(inputBuffer)]) {
                    [commandHandle readDataToEndOfFile];
                    return;
                }
                inputBufferPos = 0;
                bytesPos++;
            } else {
                inputBuffer[inputBufferPos++] = tempBytes[bytesPos++];
            }
        }
    }
}

- (void)taskWithPath:(NSString *)path arguments:(NSArray *)arguments;
{
    task = [NSTask new];

    if ([task respondsToSelector:@selector(setQualityOfService:)]) {
        task.qualityOfService = NSQualityOfServiceUtility;
    }

    IODebug("Launching %@ %@", path, [arguments componentsJoinedByString:@" "]);

    [task setLaunchPath:path];
    [task setArguments:arguments];

    // clone the current environment
    NSMutableDictionary *
    environment =[NSMutableDictionary dictionaryWithDictionary: [[NSProcessInfo processInfo] environment]];

    // set up for unbuffered I/O
    environment[@"NSUnbufferedIO"] = @"YES";

    [task setEnvironment:environment];
}

- (void)run {
    NSURL *tempPath = [self tempPath];
    @try {
        BOOL keptFile = [self optimizeFile:job.wipInput toTempPath:tempPath];
        if (keptFile && ![self isCancelled]) {
            tempPath = nil;
        }
    }
    @catch (NSException *e) {
        IOWarn(@"%@ failed: %@: %@", [self className], [e name], e);
        [job setError:[NSString stringWithFormat:@"Internal Error: %@ %@", [e name], [e reason]]];
    }
    @finally {
        if (tempPath) {
            [[NSFileManager defaultManager] removeItemAtURL:tempPath error:nil];
        }
    }
}

- (NSTimeInterval)taskTimeout {
    return 5 * 60;
}

- (void)startWatchdog {
    [self cancelWatchdog];
    NSTimeInterval timeout = [self taskTimeout];
    if (timeout <= 0) {
        return;
    }

    dispatch_queue_t timerQueue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    __weak NSTask *weakTask = task;
    NSString *workerName = [self className];
    watchdogBlock = dispatch_block_create(0, ^{
        NSTask *strongTask = weakTask;
        if (!strongTask.isRunning) {
            return;
        }
        IOWarn("%@ exceeded %.0fs, interrupting pid %d", workerName, timeout, strongTask.processIdentifier);
        @try {
            [strongTask interrupt];
        } @catch (NSException *e) {
            IOWarn("Interrupting %@ failed: %@", workerName, e);
        }
        // 宽限期后仍不退就强杀，避免 waitUntilExit 永久阻塞
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), timerQueue, ^{
            NSTask *delayedTask = weakTask;
            if (!delayedTask.isRunning) {
                return;
            }
            IOWarn("%@ did not exit after interrupt, killing pid %d", workerName, delayedTask.processIdentifier);
            kill(delayedTask.processIdentifier, SIGKILL);
        });
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC)), timerQueue, watchdogBlock);
}

- (void)cancelWatchdog {
    if (watchdogBlock) {
        dispatch_block_cancel(watchdogBlock);
        watchdogBlock = nil;
    }
}

- (void)launchTask {
    @try {
        BOOL supportsQoS = [task respondsToSelector:@selector(setQualityOfService:)];

        if (supportsQoS) {
            task.qualityOfService = self.qualityOfService;
        }
        [task launch];

        // On Apple Silicon, setpriority causes scheduler to pin to E-cores.
        // Only deprioritize when RunLowPriority is explicitly enabled.
        if (self.qualityOfService == NSQualityOfServiceUtility) {
            int pid = [task processIdentifier];
            if (pid > 1) setpriority(PRIO_PROCESS, pid, PRIO_MAX / 2);
        }

        [self startWatchdog];
    }
    @catch (NSException *e) {
        IOWarn("Failed to launch %@ - %@", [self className], e);
    }
}

- (BOOL)waitUntilTaskExit {
    [task waitUntilExit];
    [self cancelWatchdog];
    int status = [task terminationStatus];
    if (status) {
        NSLog(@"Task %@ failed with status %d", [self className], status);
        return NO;
    }
    return YES;
}

- (long)readNumberAfter:(NSString *)str inLine:(NSString *)line {
    NSRange substr = [line rangeOfString:str];

    if (substr.length && [line length] > substr.location + [str length]) {
        NSScanner *scan = [NSScanner scannerWithString:line];
        [scan setScanLocation:substr.location + [str length]];

        int res;
        if ([scan scanInt:&res]) {
            return res;
        }
    }
    return 0;
}

- (void)cancel {
    @try {
        [task terminate];
    } @catch (NSException *e) {
        /* ignore */
    }
    [super cancel];
}

- (BOOL)taskForKey:(NSString *)key bundleName:(NSString *)resourceName arguments:(NSArray *)args {
    NSString *executable = [self executablePathForKey:key bundleName:resourceName];
    if (!executable) {
        IOWarn("Cannot launch %@", resourceName);
        [job setError:[NSString stringWithFormat:NSLocalizedString(@"%@ failed to start", @"tooltip"), key]];
        return NO;
    }
    [self taskWithPath:executable arguments:args];
    return YES;
}

- (NSString *)pathForExecutableName:(NSString *)resourceName {
    NSBundle *bundle = [NSBundle bundleForClass:[self class]];

    NSString *path = [bundle pathForAuxiliaryExecutable:resourceName];
    if (!path) {
        path = [bundle pathForResource:resourceName ofType:@""];
    }

    if (path) {
        if (![[NSFileManager defaultManager] isExecutableFileAtPath:path]) {
            IOWarn("File %@ for %@ is not executable", path, resourceName);
            return nil;
        }
    }
    return path;
}

- (NSString *)executablePathForKey:(NSString *)prefsName bundleName:(NSString *)resourceName {
    NSString *path = [self pathForExecutableName:resourceName];

    if (!path) {
        IOWarn("Can't find working executable for %@ - disabling", prefsName);
        NSBeep();
    }
    return path;
}

- (NSURL *)tempPath {
    static _Atomic int uid = 0;
    if (atomic_load(&uid) == 0) {
        int expected = 0;
        atomic_compare_exchange_strong(&uid, &expected, getpid() << 12);
    }
    int counter = atomic_fetch_add(&uid, 1);
    NSString *filename = [NSString stringWithFormat:@"ImageOptim.%@.%x.%x.temp", [self className], (unsigned int)([Job hash] ^ [self hash]), (unsigned int)counter];
    return [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:filename]];
}

- (BOOL)optimizeFile:(File *)file toTempPath:(NSURL *)tempPath {
    return NO; /*abstract*/
}

- (NSInteger)timelimitForLevel:(NSInteger)level {
    const NSInteger timelimit = 10 + [job.wipInput byteSize] / 1024;
    const NSInteger maxTime = 8 + level * 13;
    return MIN(maxTime, timelimit);
}

@end
