
#import "PngquantWorker.h"
#import "../Job.h"
#import "../TempFile.h"
#import "../ImageMetadata.h"
#import "../../log.h"

@implementation PngquantWorker

- (id)initWithLevel:(NSInteger)level minQuality:(NSUInteger)aMinQ stripMetadata:(BOOL)aStrip file:(Job *)f {
    if (self = [super initWithFile:f]) {
        minQuality = aMinQ;
        strip = aStrip;
        speed = MIN(3, 7 - level);
    }
    return self;
}

- (NSInteger)settingsIdentifier {
    return minQuality * 2 + strip;
}

-(BOOL)optimizeFile:(File *)file toTempPath:(NSURL *)temp {

    NSUInteger maxQuality = MIN(100, minQuality+20);
    NSArray *args = @[@"256",@"--skip-if-larger",
                      [NSString stringWithFormat:@"-s%d", (int)speed],
                      @"--quality", [NSString stringWithFormat:@"%d-%d", (int)minQuality, (int)maxQuality],
                      @"-"];
    if (![self taskForKey:@"PngQuant" bundleName:@"pngquant" arguments:args]) {
        return NO;
    }

    NSError *err = nil;
    NSFileHandle *fileInputHandle = [NSFileHandle fileHandleForReadingFromURL:file.path error:&err];
    if (!fileInputHandle) {
        IOWarn("Can't read %@ %@", file.path, err);
        return NO;
    }

    [[NSData new] writeToURL:temp atomically:NO];
    NSFileHandle *fileOutputHandle = [NSFileHandle fileHandleForWritingToURL:temp error:&err];

    if (!fileOutputHandle) {
        IOWarn("Can't create %@ %@", temp.path, err);
        return NO;
    }

    NSPipe *commandPipe = [NSPipe pipe];
    NSFileHandle *commandHandle = [commandPipe fileHandleForReading];

    [task setStandardInput:fileInputHandle];
    [task setStandardOutput:fileOutputHandle];
    [task setStandardError:commandPipe];

    [self launchTask];
    [commandHandle readToEndOfFileInBackgroundAndNotify];

    [task waitUntilExit];
    [self cancelWatchdog];
    [commandHandle closeFile];
    [fileOutputHandle closeFile];

    int status = [task terminationStatus];
    // 98/99 == written 24-bit instead (which is fine too, because it applies color profiles)
    if (status == 99) {
        IODebug(@"pngquant skipped image due to low quality");
    } else if (status == 98) {
        IODebug(@"pngquant skipped image due to poor compression");
    } else if (status) {
        IODebug(@"pngquant error %d", status);
        return NO;
    }

    // pngquant 不输出 EXIF / 文本等信息，从输入补回（98/99 且没有产物时文件为空）
    if (!strip && [File byteSize:temp] > 0 && ![ImageMetadata copyFromURL:file.path toPNG:temp]) {
        return NO;
    }

    return [job setFileOptimized:[file tempCopyOfPath:temp] toolName:@"pngquant"];
}

- (BOOL)makesNonOptimizingModifications {
    return minQuality < 100;
}

@end
