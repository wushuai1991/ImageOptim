
#import "ZopfliWorker.h"
#import "../Job.h"
#import "../TempFile.h"

@implementation ZopfliWorker

@synthesize alternativeStrategy;

- (instancetype)initWithLevel:(NSInteger)aLevel defaults:(NSUserDefaults *)defaults file:(Job *)aFile {
    if (self = [super initWithFile:aFile]) {
        iterations = 3 + 3 * aLevel;
        strip = [defaults boolForKey:@"PngOutRemoveChunks"];
        lossy = [defaults boolForKey:@"LossyEnabled"];
        timelimit = [self timelimitForLevel:aLevel];
    }
    return self;
}

- (NSInteger)settingsIdentifier {
    return iterations * 8 + lossy * 4 + strip * 2 + alternativeStrategy;
}

- (BOOL)optimizeFile:(File *)file toTempPath:(NSURL *)temp {
    NSMutableArray *args = [NSMutableArray arrayWithObjects:@"-y", /*@"--",*/ file.path, temp.path, nil];

    if (lossy) {
        // 会改写全透明像素的颜色值，严格说不是无损
        [args insertObject:@"--lossy_transparent" atIndex:0];
    }

    if (!strip) {
        // 刻意用白名单，而不是"把文件里出现的 chunk 全列出来"：
        // zopflipng 是原样拷贝这些 chunk 到重新编码后的 PNG，而 hIST 之类的内容依赖调色板/
        // 像素数据，重编码后原样拷过去会产出不一致的图片；白名单只放与像素数据无关的元数据。
        // 文件里不存在的名字是无操作，所以宁可多写几个也不必逐文件解析。
        // （原 FIXME 曾想改成列出文件实际 chunk，风险点就是上面这条，故保留现状。）
        [args insertObject:@"--keepchunks=tEXt,zTXt,iTXt,gAMA,sRGB,iCCP,bKGD,pHYs,sBIT,tIME,eXIf,oFFs,acTL,fcTL,fdAT,prVW,mkBF,mkTS,mkBS,mkBT" atIndex:0];
    }

    NSInteger actualIterations = iterations;

    NSString *filters = @"--filters=0pme";

    if ([file isLarge]) {
        actualIterations = 5 + actualIterations / 3; // use faster setting for large files
        filters = @"--filters=p";
    }

    if (alternativeStrategy) {
        timelimit *= 1.4;
        filters = @"--filters=bp";
    } else {
        timelimit *= 0.8;
    }

    [args insertObject:filters atIndex:0];

    if (actualIterations) {
        [args insertObject:[NSString stringWithFormat:@"--iterations=%d", (int)actualIterations] atIndex:0];
    }

    [args insertObject:[NSString stringWithFormat:@"--timelimit=%lu", timelimit] atIndex:0];

    if (![self taskForKey:@"Zopfli" bundleName:@"zopflipng" arguments:args]) {
        return NO;
    }

    NSPipe *commandPipe = [NSPipe pipe];
    NSFileHandle *commandHandle = [commandPipe fileHandleForReading];

    [task setStandardOutput:commandPipe];
    [task setStandardError:commandPipe];

    [self launchTask];

    [commandHandle readToEndOfFileInBackgroundAndNotify];
    BOOL ok = [self waitUntilTaskExit];

    [commandHandle closeFile];

    if (!ok) return NO;

    TempFile *output = [file tempCopyOfPath:temp];
    if (output && output.byteSize > 70) {
        return [job setFileOptimized:output toolName:@"Zopfli"];
    }
    return NO;
}

- (BOOL)isIdempotent {
    return NO;
}

- (BOOL)makesNonOptimizingModifications {
    return YES;
}

@end
