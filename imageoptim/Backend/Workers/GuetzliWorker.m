//
//  GuezilWorker.m
//  ImageOptim
//
//  Created by Peter Kovacs on 3/17/17.
//
//

#import "GuetzliWorker.h"
#import "../Job.h"
#import "../TempFile.h"
#import "../ImageMetadata.h"
#import "../../log.h"
#import <ImageIO/ImageIO.h>

@implementation GuetzliWorker

- (instancetype)initWithDefaults:(NSUserDefaults *)defaults serialQueue:(dispatch_queue_t)q file:(Job *)aFile {
    if (self = [super initWithFile:aFile]) {
        queue = q;
        // Guetzli 没有无损模式，契约要求 lossyEnabled 才会走到这里
        level = MAX(84, [defaults integerForKey:@"JpegOptimMaxQuality"]);
        strip = [defaults boolForKey:@"JpegTranStripAll"];
    }
    return self;
}

- (NSInteger)settingsIdentifier {
    return level * 2 + strip;
}

- (BOOL)makesNonOptimizingModifications {
    return YES;
}

/// Guetzli 官方说明单张图可能耗时到 30 分钟，使用同样量级的看门狗，避免被基类默认 5 分钟误杀。
- (NSTimeInterval)taskTimeout {
    return 30 * 60;
}

- (BOOL)optimizeFile:(File *)file toTempPath:(NSURL *)temp {
    BOOL smallFile = [file isSmall];

    // 只在确实带色彩配置或本身是 CMYK 时才转 sRGB（与 Windows PrepareSrgbPng 口径一致）；
    // 无 ICC 的普通 JPEG 按 sRGB 处理即可，不必为它多解码一次（大图很吃内存和时间）。
    NSURL *preparedInput = [self prepareSrgbInputForURL:file.path];
    NSURL *inputURL = preparedInput ?: file.path;

    NSMutableArray *args = [NSMutableArray arrayWithObjects:
                            @"--quality", [NSString stringWithFormat:@"%ld", (long)level],
                            @"--memlimit", smallFile ? @"2000" : @"6000",
                            inputURL.path,
                            temp.path,
                            nil];

    if (![self taskForKey:@"Guetzli" bundleName:@"guetzli" arguments:args]) {
        if (preparedInput) {
            [[NSFileManager defaultManager] removeItemAtURL:preparedInput error:nil];
        }
        return NO;
    }

    BOOL __block ok = NO;
    NSPipe *commandPipe = [NSPipe pipe];
    NSFileHandle *commandHandle = [commandPipe fileHandleForReading];

    void (^run)(void) = ^{
        [self->task setStandardOutput:commandPipe];
        [self->task setStandardError:commandPipe];

        [self launchTask];

        [commandHandle readToEndOfFileInBackgroundAndNotify];

        ok = [self waitUntilTaskExit];
    };
    if ([file isLarge]) {
        // Guetzli uses so much memory, that it's dangerous to run all images in parallel
        dispatch_sync(queue, run);
    } else {
        run();
    }

    [commandHandle closeFile];

    if (preparedInput) {
        [[NSFileManager defaultManager] removeItemAtURL:preparedInput error:nil];
    }

    if (!ok) return NO;

    // guetzli 不输出任何元信息。输入已转成 sRGB 时不能再套原图的色彩配置
    if (!strip && ![ImageMetadata copyFromURL:file.path toJPEG:temp includeICC:preparedInput == nil]) {
        return NO;
    }

    TempFile *output = [file tempCopyOfPath:temp];

    return [job setFileOptimized:output toolName:@"Guetzli"];
}

/// 把带非 sRGB 色彩信息的输入转成 sRGB PNG，供 guetzli 使用。
/// 返回 nil 表示不需要转换或转换失败，调用方回退原文件（不能因为预处理失败而放弃优化）。
- (nullable NSURL *)prepareSrgbInputForURL:(NSURL *)srcURL {
    NSURL *outURL = nil;
    @autoreleasepool {
        CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)srcURL, NULL);
        if (!source) {
            return nil;
        }
        NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
        CFRelease(source);

        NSString *colorModel = properties[(id)kCGImagePropertyColorModel];
        NSString *profileName = properties[(id)kCGImagePropertyProfileName];
        BOOL isCMYK = [colorModel isEqualToString:(id)kCGImagePropertyColorModelCMYK];
        BOOL hasProfile = profileName.length > 0;
        if (!isCMYK && !hasProfile) {
            return nil; // 当作 sRGB，直接用原文件
        }

        NSBitmapImageRep *inputRep = (NSBitmapImageRep *)[NSBitmapImageRep imageRepWithContentsOfURL:srcURL];
        if (!inputRep) {
            IOWarn("Can't decode %@ for Guetzli sRGB conversion, using original", srcURL.path);
            return nil;
        }
        NSBitmapImageRep *sRGBRep = [inputRep bitmapImageRepByConvertingToColorSpace:[NSColorSpace sRGBColorSpace] renderingIntent:NSColorRenderingIntentRelativeColorimetric];
        NSData *sRGBPNGData = [sRGBRep representationUsingType:NSBitmapImageFileTypePNG properties:@{}];
        if (!sRGBPNGData.length) {
            IOWarn("Can't convert %@ to sRGB PNG for Guetzli, using original", srcURL.path);
            return nil;
        }

        outURL = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:
                                      [NSString stringWithFormat:@"ImageOptim.guetzli.%@.png", [[NSUUID UUID] UUIDString]]]];
        NSError *writeError = nil;
        if (![sRGBPNGData writeToURL:outURL options:NSDataWritingAtomic error:&writeError]) {
            IOWarn("Can't write Guetzli sRGB input %@: %@", outURL.path, writeError);
            outURL = nil;
        }
    }
    return outURL;
}

@end
