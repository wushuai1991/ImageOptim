//
//  PngCrushWorker.m
//
//  Created by porneL on 1.paź.07.
//

#import "PngCrushWorker.h"
#import "../Job.h"
#import "../TempFile.h"
#import "../ImageMetadata.h"

@implementation PngCrushWorker
- (instancetype)initWithLevel:(NSInteger)level defaults:(NSUserDefaults *)defaults file:(Job *)aFile {
    if ((self = [super initWithFile:aFile])) {
        strip = [defaults boolForKey:@"PngOutRemoveChunks"];
        brute = level >= 6;
        lossy = [defaults boolForKey:@"LossyEnabled"];
    }
    return self;
}

- (NSInteger)settingsIdentifier {
    return (strip ? 1 : 0) + (brute ? 2 : 0) + (lossy ? 4 : 0);
}

- (BOOL)optimizeFile:(File *)file toTempPath:(NSURL *)temp {
    NSMutableArray *args = [NSMutableArray arrayWithObjects:@"-nofilecheck", @"-bail", @"-reduce", @"-cc", @"--", file.path, temp.path, nil];

    if (lossy) {
        // -blacken 会改写全透明像素的颜色值，严格说不是无损
        [args insertObject:@"-blacken" atIndex:0];
    }

    // Reusing PngOut config here
    if (strip) {
        [args insertObject:@"-rem" atIndex:0];
        [args insertObject:@"alla" atIndex:1];
    }

    if ([file isSmall] || (brute && ![file isLarge])) {
        [args insertObject:@"-brute" atIndex:0];
    }

    if (![self taskForKey:@"PngCrush" bundleName:@"pngcrush" arguments:args]) {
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

    // libpng 1.6 下 pngcrush 1.8.10 会丢掉 eXIf 等块，保留元信息时从输入补回
    if (!strip && [File byteSize:temp] > 70 && ![ImageMetadata copyFromURL:file.path toPNG:temp]) {
        return NO;
    }

    TempFile *output = [file tempCopyOfPath:temp];
    // pngcrush sometimes writes only PNG header (70 bytes)!
    if (output && output.byteSize > 70) {
        return [job setFileOptimized:output toolName:@"Pngcrush"];
    }
    return NO;
}

- (BOOL)makesNonOptimizingModifications {
    return strip;
}

@end
