//
//  Worker.h
//
//  Created by porneL on 23.wrz.07.
//

@import Cocoa;
#import "Worker.h"

@class Job, File;

@interface CommandWorker : Worker {
    NSTask *task;
}

- (BOOL)parseLine:(NSString *)line;
- (void)parseLinesFromHandle:(NSFileHandle *)commandHandle;

// initialises field task with path and arguments
- (void)taskWithPath:(NSString *)path arguments:(NSArray *)arguments;

- (long)readNumberAfter:(NSString *)str inLine:(NSString *)line;

- (void)launchTask;
- (BOOL)waitUntilTaskExit;

/// 外部工具的执行超时（秒）。默认 5 分钟兜底，<= 0 表示由子类自行管理看门狗。
- (NSTimeInterval)taskTimeout;
/// 取消 launchTask 时启动的超时看门狗（工具正常退出后调用）。
- (void)cancelWatchdog;

// gets the path of the executable
- (NSString *)executablePathForKey:(NSString *)prefsName bundleName:(NSString *)resourceName;

- (BOOL)taskForKey:(NSString *)key bundleName:(NSString *)resourceName arguments:(NSArray *)args;

- (BOOL)optimizeFile:(File *)file toTempPath:(NSURL *)temp;
- (NSString *)pathForExecutableName:(NSString *)resourceName;

- (NSInteger)timelimitForLevel:(NSInteger)level;
@end
