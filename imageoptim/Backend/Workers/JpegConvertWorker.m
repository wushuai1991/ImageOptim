//
//  JpegConvertWorker.m
//  ImageOptim
//

#import "JpegConvertWorker.h"
#import "Job.h"
#import "File.h"
#import "TempFile.h"
#import "../ImageMetadata.h"
#import "../../log.h"
#import <ImageIO/ImageIO.h>
#import <CoreGraphics/CoreGraphics.h>
#include <unistd.h>
#include <signal.h>
#include <stdatomic.h>

@implementation JpegConvertWorker {
    BOOL _strip;
    BOOL _resizeEnabled;
    NSString *_resizeMode;
    NSInteger _resizePercent, _resizeLongEdge, _resizeWidth, _resizeHeight, _resizeQuality;
    BOOL _resizeNoUpscale;
    NSString *_resizeFilter;
}

- (instancetype)initWithQuality:(NSInteger)quality stripMetadata:(BOOL)strip defaults:(NSUserDefaults *)defaults file:(Job *)aJob {
    if (self = [super initWithFile:aJob]) {
        _quality = MAX(1, MIN(100, quality));
        _strip = strip;
        _resizeEnabled = [defaults boolForKey:@"ResizeEnabled"];
        _resizeMode = [defaults stringForKey:@"ResizeMode"] ?: @"Percent";
        _resizePercent = MAX(1, [defaults integerForKey:@"ResizePercent"]);
        _resizeLongEdge = MAX(1, [defaults integerForKey:@"ResizeLongEdge"]);
        _resizeWidth = MAX(1, [defaults integerForKey:@"ResizeWidth"]);
        _resizeHeight = MAX(1, [defaults integerForKey:@"ResizeHeight"]);
        _resizeNoUpscale = [defaults boolForKey:@"ResizeNoUpscale"];
        _resizeFilter = [defaults stringForKey:@"ResizeFilter"] ?: @"Mitchell";
        _resizeQuality = [defaults integerForKey:@"ResizeQuality"];
    }
    return self;
}

/// 与 ResizeWorker 中的 ComputeTargetSize 保持一致
static void ConvertComputeTarget(NSInteger srcW, NSInteger srcH, NSString *mode, NSInteger percent, NSInteger longEdge,
                                 NSInteger width, NSInteger height, BOOL noUpscale, BOOL swapped,
                                 NSInteger *outW, NSInteger *outH) {
    *outW = srcW; *outH = srcH;
    if (srcW <= 0 || srcH <= 0) return;
    CGFloat displayW = swapped ? (CGFloat)srcH : (CGFloat)srcW;
    CGFloat displayH = swapped ? (CGFloat)srcW : (CGFloat)srcH;
    CGFloat scale = 1.0;
    if ([mode isEqualToString:@"Percent"]) scale = MAX(1, percent) / 100.0;
    else if ([mode isEqualToString:@"LongEdge"]) scale = MAX(1, longEdge) / MAX(displayW, displayH);
    else if ([mode isEqualToString:@"Width"]) scale = MAX(1, width) / displayW;
    else if ([mode isEqualToString:@"Height"]) scale = MAX(1, height) / displayH;
    else if ([mode isEqualToString:@"Box"]) scale = MIN(MAX(1, width) / displayW, MAX(1, height) / displayH);
    if (noUpscale && scale > 1.0) scale = 1.0;
    scale = MIN(MAX(scale, 0.0001), 16.0);
    NSInteger tw = MAX(1, (NSInteger)llround(displayW * scale));
    NSInteger th = MAX(1, (NSInteger)llround(displayH * scale));
    *outW = swapped ? th : tw;
    *outH = swapped ? tw : th;
}

- (NSInteger)settingsIdentifier {
    return 9000 + _quality * 2 + _strip + (_resizeEnabled ? (_resizePercent * 7 + _resizeLongEdge * 13 + _resizeWidth * 17 + _resizeHeight * 19 + (NSInteger)[_resizeMode hash] + (NSInteger)[_resizeFilter hash] + _resizeQuality * 23) : 0);
}

// 同样的输入每次都会得到同样的结果，但「转换」不是原地优化：
// 不能靠 wipInput 体积与上次相同就跳过，否则重跑时会误判为无需处理。
- (BOOL)isIdempotent {
    return NO;
}

- (NSString *)toolName {
    switch (self.job.unoptimizedInput->fileType) {
        case FILETYPE_BMP: return @"BMP→JPEG";
        case FILETYPE_WEBP: return @"WebP→JPEG";
        default: return @"PNG→JPEG";
    }
}

- (NSURL *)tempPath {
    static _Atomic int uid = 0;
    if (atomic_load(&uid) == 0) {
        int expected = 0;
        atomic_compare_exchange_strong(&uid, &expected, getpid() << 12);
    }
    int counter = atomic_fetch_add(&uid, 1);
    NSString *filename = [NSString stringWithFormat:@"ImageOptim.%@.%x.%x.jpg",
                          [self className], (unsigned int)([Job hash] ^ [self hash]), (unsigned int)counter];
    return [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:filename]];
}

- (void)run {
    // 始终从原图编码，避免先量化再编码的双重损失
    File *input = self.job.unoptimizedInput;
    if (!input || [self isCancelled]) {
        return;
    }

    // 动画 WebP 转成静态 JPEG 会静默丢掉动效，直接跳过并说明原因
    if (input->fileType == FILETYPE_WEBP && [File isAnimatedWebPAtPath:input.path.path]) {
        [self.job setError:NSLocalizedString(@"Animated WebP is not supported", @"tooltip")];
        return;
    }

    NSURL *tempPath = [self tempPath];
    BOOL converted = NO;
    @try {
        converted = [self convertURL:input.path toURL:tempPath];
    } @catch (NSException *e) {
        IOWarn(@"%@ failed: %@: %@", [self className], [e name], e);
    }

    // 色彩配置由 ImageIO 按绘制所用的色彩空间写入，这里只补 EXIF / XMP / 文本
    if (converted && !_strip) {
        converted = [ImageMetadata copyFromURL:input.path toJPEG:tempPath includeICC:NO];
    }

    if (!converted || [self isCancelled]) {
        [[NSFileManager defaultManager] removeItemAtURL:tempPath error:nil];
        return;
    }

    NSUInteger size = [File byteSize:tempPath];
    TempFile *output = [[TempFile alloc] initWithType:FILETYPE_JPEG size:size fromPath:tempPath];
    if (!output) {
        [[NSFileManager defaultManager] removeItemAtURL:tempPath error:nil];
        return;
    }

    // 转换结果一律采纳：WebP/BMP 换成 JPEG 后体积变大也正常（换格式才是目的）
    [self.job setConversionOutput:output toolName:[self toolName]];
}

/// PNG/BMP/WebP → JPEG。系统解码器（ImageIO）打不开时退到 dwebp。
- (BOOL)convertURL:(NSURL *)srcURL toURL:(NSURL *)dstURL {
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)srcURL, NULL);
    if (source) {
        BOOL ok = [self encodeSource:source toURL:dstURL];
        CFRelease(source);
        if (ok) {
            return YES;
        }
    } else {
        IOWarn(@"System decoder can't open %@ (WebP needs macOS 11+, or the file is malformed)", srcURL.path);
    }

    NSURL *decodedPNG = [self decodeWithDwebp:srcURL];
    if (!decodedPNG) {
        return NO;
    }

    BOOL ok = NO;
    CGImageSourceRef pngSource = CGImageSourceCreateWithURL((__bridge CFURLRef)decodedPNG, NULL);
    if (pngSource) {
        ok = [self encodeSource:pngSource toURL:dstURL];
        CFRelease(pngSource);
    } else {
        IOWarn(@"Can't reopen dwebp output %@", decodedPNG.path);
    }

    [[NSFileManager defaultManager] removeItemAtURL:decodedPNG error:nil];
    return ok;
}

/// 保留元信息时沿用原图的 RGB 色彩空间（ImageIO 会写入对应配置），其余情况转成 sRGB。
- (CGColorSpaceRef)copyOutputColorSpaceForImage:(CGImageRef)image CF_RETURNS_RETAINED {
    CGColorSpaceRef space = CGImageGetColorSpace(image);
    if (space && CGColorSpaceGetModel(space) == kCGColorSpaceModelIndexed) {
        space = CGColorSpaceGetBaseColorSpace(space);
    }
    if (!_strip && space && CGColorSpaceGetModel(space) == kCGColorSpaceModelRGB && CGColorSpaceSupportsOutput(space)) {
        return CGColorSpaceRetain(space);
    }
    return CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
}

/// JPEG 没有透明通道，先把图画到白底上，避免透明区域变成黑色。
- (BOOL)encodeSource:(CGImageSourceRef)source toURL:(NSURL *)dstURL {
    CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
    if (!image) {
        IOWarn(@"Can't decode image data for %@", dstURL.path);
        return NO;
    }

    CFDictionaryRef properties = CGImageSourceCopyPropertiesAtIndex(source, 0, NULL);

    size_t width = CGImageGetWidth(image);
    size_t height = CGImageGetHeight(image);

    if (_resizeEnabled) {
        NSNumber *orientation = properties ? (__bridge NSNumber *)CFDictionaryGetValue(properties, kCGImagePropertyOrientation) : nil;
        BOOL swapped = orientation && orientation.integerValue >= 5 && orientation.integerValue <= 8;
        NSInteger tw = 0, th = 0;
        ConvertComputeTarget((NSInteger)width, (NSInteger)height, _resizeMode, _resizePercent, _resizeLongEdge,
                             _resizeWidth, _resizeHeight, _resizeNoUpscale, swapped, &tw, &th);
        width = (size_t)tw;
        height = (size_t)th;
    }

    CGInterpolationQuality interpolation = kCGInterpolationHigh;
    if (_resizeEnabled) {
        if ([_resizeFilter isEqualToString:@"Nearest"]) interpolation = kCGInterpolationNone;
        else if ([_resizeFilter isEqualToString:@"Linear"]) interpolation = kCGInterpolationMedium;
    }

    CGImageRef flattened = NULL;
    CGColorSpaceRef colorSpace = [self copyOutputColorSpaceForImage:image];
    CGContextRef context = NULL;
    if (width && height && colorSpace) {
        // 两个枚举分属 CGImageAlphaInfo 与 CGBitmapInfo，clang 21 起对混用报 -Wenum-enum-conversion，需显式转换
        context = CGBitmapContextCreate(NULL, width, height, 8, 0, colorSpace,
                                        (CGBitmapInfo)kCGImageAlphaNoneSkipLast | kCGBitmapByteOrderDefault);
    }

    if (context) {
        CGContextSetRGBFillColor(context, 1.0, 1.0, 1.0, 1.0);
        CGContextFillRect(context, CGRectMake(0, 0, width, height));
        CGContextSetInterpolationQuality(context, interpolation);
        CGContextDrawImage(context, CGRectMake(0, 0, width, height), image);
        flattened = CGBitmapContextCreateImage(context);
        CGContextRelease(context);
    }

    if (colorSpace) {
        CGColorSpaceRelease(colorSpace);
    }

    BOOL ok = NO;
    CGImageDestinationRef destination = NULL;
    if (flattened) {
        destination = CGImageDestinationCreateWithURL((__bridge CFURLRef)dstURL, CFSTR("public.jpeg"), 1, NULL);
    }

    if (destination) {
        CFMutableDictionaryRef options = CFDictionaryCreateMutable(NULL, 0,
                                                                  &kCFTypeDictionaryKeyCallBacks,
                                                                  &kCFTypeDictionaryValueCallBacks);
        NSInteger encodeQuality = (_resizeEnabled && _resizeQuality > 0) ? _resizeQuality : _quality;
        double quality = (double)encodeQuality / 100.0;
        CFNumberRef qualityNumber = CFNumberCreate(NULL, kCFNumberDoubleType, &quality);
        CFDictionarySetValue(options, kCGImageDestinationLossyCompressionQuality, qualityNumber);
        CFRelease(qualityNumber);

        // 这里只写 DPI；EXIF（含方向）、XMP、文本由 ImageMetadata 从原图逐字节搬运
        if (properties) {
            CFTypeRef dpiWidth = CFDictionaryGetValue(properties, kCGImagePropertyDPIWidth);
            CFTypeRef dpiHeight = CFDictionaryGetValue(properties, kCGImagePropertyDPIHeight);
            if (dpiWidth) {
                CFDictionarySetValue(options, kCGImagePropertyDPIWidth, dpiWidth);
            }
            if (dpiHeight) {
                CFDictionarySetValue(options, kCGImagePropertyDPIHeight, dpiHeight);
            }
        }

        CGImageDestinationAddImage(destination, flattened, options);
        ok = CGImageDestinationFinalize(destination);
        if (!ok) {
            IOWarn(@"Failed to encode JPEG at %@", dstURL.path);
        }
        CFRelease(options);
        CFRelease(destination);
    }

    if (flattened) {
        CGImageRelease(flattened);
    }
    if (properties) {
        CFRelease(properties);
    }
    CGImageRelease(image);

    return ok;
}

/// 系统解码器不可用时的兜底：调 libwebp 的 dwebp 解成 PNG，再交给 ImageIO 编码。
- (nullable NSURL *)decodeWithDwebp:(NSURL *)srcURL {
    NSString *executable = [self dwebpPath];
    if (!executable) {
        IOWarn(@"Can't decode %@: no WebP support in this macOS version and dwebp is not installed", srcURL.path);
        return nil;
    }

    NSString *name = [NSString stringWithFormat:@"ImageOptim.dwebp.%@.png", [[NSUUID UUID] UUIDString]];
    NSURL *outURL = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:name]];

    NSTask *task = [NSTask new];
    task.launchPath = executable;
    task.arguments = @[ srcURL.path, @"-o", outURL.path ];

    NSPipe *pipe = [NSPipe pipe];
    task.standardOutput = pipe;
    task.standardError = pipe;

    dispatch_queue_t timerQueue = dispatch_get_global_queue(QOS_CLASS_UTILITY, 0);
    __weak NSTask *weakTask = task;
    dispatch_block_t watchdog = dispatch_block_create(0, ^{
        NSTask *strongTask = weakTask;
        if (!strongTask.isRunning) {
            return;
        }
        IOWarn(@"dwebp exceeded 120s for %@, terminating pid %d", srcURL.path, strongTask.processIdentifier);
        @try {
            [strongTask terminate];
        } @catch (NSException *e) {
            IOWarn(@"Terminating dwebp failed: %@", e);
        }
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 5 * NSEC_PER_SEC), timerQueue, ^{
            NSTask *delayedTask = weakTask;
            if (!delayedTask.isRunning) {
                return;
            }
            kill(delayedTask.processIdentifier, SIGKILL);
        });
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 120 * NSEC_PER_SEC), timerQueue, watchdog);

    @try {
        [task launch];
        [task waitUntilExit];
    } @catch (NSException *e) {
        IOWarn(@"dwebp failed to start for %@: %@", srcURL.path, e);
        dispatch_block_cancel(watchdog);
        return nil;
    }
    dispatch_block_cancel(watchdog);

    if (task.terminationStatus != 0 || [File byteSize:outURL] == 0) {
        IOWarn(@"dwebp exited with %d for %@", task.terminationStatus, srcURL.path);
        [[NSFileManager defaultManager] removeItemAtURL:outURL error:nil];
        return nil;
    }

    return outURL;
}

- (nullable NSString *)dwebpPath {
    NSFileManager *fm = [NSFileManager defaultManager];

    NSString *bundled = [[NSBundle bundleForClass:[self class]] pathForAuxiliaryExecutable:@"dwebp"];
    if (bundled && [fm isExecutableFileAtPath:bundled]) {
        return bundled;
    }

    for (NSString *candidate in @[ @"/opt/homebrew/bin/dwebp", @"/usr/local/bin/dwebp" ]) {
        if ([fm isExecutableFileAtPath:candidate]) {
            return candidate;
        }
    }

    return nil;
}

@end
