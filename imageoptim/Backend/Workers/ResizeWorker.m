//
//  ResizeWorker.m
//  ImageOptim
//

#import "ResizeWorker.h"
#import "Job.h"
#import "../File.h"
#import "../TempFile.h"
#import "../ImageMetadata.h"
#import "../../log.h"
#import <ImageIO/ImageIO.h>
#import <CoreGraphics/CoreGraphics.h>
#include <math.h>

@implementation ResizeWorker {
    NSString *mode;
    NSInteger percent;
    NSInteger longEdge;
    NSInteger width;
    NSInteger height;
    BOOL noUpscale;
    NSString *filter;
    NSInteger quality;
    NSInteger fallbackQuality;
}

- (instancetype)initWithDefaults:(NSUserDefaults *)defaults file:(Job *)aJob {
    if (self = [super initWithFile:aJob]) {
        mode = [defaults stringForKey:@"ResizeMode"] ?: @"Percent";
        percent = [defaults integerForKey:@"ResizePercent"];
        longEdge = [defaults integerForKey:@"ResizeLongEdge"];
        width = [defaults integerForKey:@"ResizeWidth"];
        height = [defaults integerForKey:@"ResizeHeight"];
        noUpscale = [defaults boolForKey:@"ResizeNoUpscale"];
        filter = [defaults stringForKey:@"ResizeFilter"] ?: @"Mitchell";
        quality = [defaults integerForKey:@"ResizeQuality"];
        fallbackQuality = [defaults integerForKey:@"JpegOptimMaxQuality"];
        if (fallbackQuality <= 0) fallbackQuality = 80;
        if (percent <= 0) percent = 80;
        if (longEdge <= 0) longEdge = 1920;
        if (width <= 0) width = 1920;
        if (height <= 0) height = 1920;
    }
    return self;
}

- (NSInteger)settingsIdentifier {
    NSUInteger hash = (NSUInteger)[mode hash];
    hash = hash * 31 + (NSUInteger)percent;
    hash = hash * 31 + (NSUInteger)longEdge;
    hash = hash * 31 + (NSUInteger)width;
    hash = hash * 31 + (NSUInteger)height;
    hash = hash * 31 + (noUpscale ? 1 : 0);
    hash = hash * 31 + (NSUInteger)[filter hash];
    hash = hash * 31 + (NSUInteger)quality;
    return (NSInteger)(hash & 0x7FFFFFFF);
}

- (BOOL)makesNonOptimizingModifications {
    return YES;
}

- (BOOL)isIdempotent {
    return NO;
}

/// 与 Windows ImageResizer.ComputeTarget 一致。orientationSwapped：EXIF 旋转导致显示宽高与存储宽高互换。
static void ComputeTargetSize(NSInteger srcW, NSInteger srcH, NSString *mode, NSInteger percent, NSInteger longEdge,
                              NSInteger width, NSInteger height, BOOL noUpscale, BOOL orientationSwapped,
                              NSInteger *outW, NSInteger *outH) {
    *outW = srcW;
    *outH = srcH;
    if (srcW <= 0 || srcH <= 0) return;

    CGFloat displayW = orientationSwapped ? (CGFloat)srcH : (CGFloat)srcW;
    CGFloat displayH = orientationSwapped ? (CGFloat)srcW : (CGFloat)srcH;
    CGFloat scale = 1.0;
    if ([mode isEqualToString:@"Percent"]) {
        scale = MAX(1, percent) / 100.0;
    } else if ([mode isEqualToString:@"LongEdge"]) {
        scale = MAX(1, longEdge) / MAX(displayW, displayH);
    } else if ([mode isEqualToString:@"Width"]) {
        scale = MAX(1, width) / displayW;
    } else if ([mode isEqualToString:@"Height"]) {
        scale = MAX(1, height) / displayH;
    } else if ([mode isEqualToString:@"Box"]) {
        scale = MIN(MAX(1, width) / displayW, MAX(1, height) / displayH);
    }
    if (noUpscale && scale > 1.0) scale = 1.0;
    scale = MIN(MAX(scale, 0.0001), 16.0);
    NSInteger targetDisplayW = MAX(1, (NSInteger)llround(displayW * scale));
    NSInteger targetDisplayH = MAX(1, (NSInteger)llround(displayH * scale));
    *outW = orientationSwapped ? targetDisplayH : targetDisplayW;
    *outH = orientationSwapped ? targetDisplayW : targetDisplayH;
}

- (NSString *)toolNameForWidth:(NSInteger)w height:(NSInteger)h {
    if ([mode isEqualToString:@"Percent"]) return [NSString stringWithFormat:@"Resize %ld%%", (long)percent];
    if ([mode isEqualToString:@"LongEdge"]) return [NSString stringWithFormat:@"Resize long %ldpx", (long)longEdge];
    if ([mode isEqualToString:@"Width"]) return [NSString stringWithFormat:@"Resize %ldpx wide", (long)width];
    if ([mode isEqualToString:@"Height"]) return [NSString stringWithFormat:@"Resize %ldpx high", (long)height];
    return [NSString stringWithFormat:@"Resize fit %ldx%ld", (long)width, (long)height];
}

- (BOOL)optimizeFile:(File *)file toTempPath:(NSURL *)temp {
    if (file->fileType != FILETYPE_PNG && file->fileType != FILETYPE_JPEG) {
        return NO;
    }

    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)file.path, NULL);
    if (!source) {
        return NO;
    }
    CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
    if (!image) {
        CFRelease(source);
        return NO;
    }

    CFDictionaryRef properties = CGImageSourceCopyPropertiesAtIndex(source, 0, NULL);
    NSNumber *orientation = properties ? (__bridge NSNumber *)CFDictionaryGetValue(properties, kCGImagePropertyOrientation) : nil;
    BOOL swapped = orientation && orientation.integerValue >= 5 && orientation.integerValue <= 8;

    NSInteger srcW = (NSInteger)CGImageGetWidth(image);
    NSInteger srcH = (NSInteger)CGImageGetHeight(image);
    NSInteger targetW = 0, targetH = 0;
    ComputeTargetSize(srcW, srcH, mode, percent, longEdge, width, height, noUpscale, swapped, &targetW, &targetH);
    if (targetW == srcW && targetH == srcH) {
        if (properties) CFRelease(properties);
        CGImageRelease(image);
        CFRelease(source);
        return NO;
    }

    const BOOL isJPEG = file->fileType == FILETYPE_JPEG;
    CGColorSpaceRef sourceSpace = CGImageGetColorSpace(image);
    if (sourceSpace && CGColorSpaceGetModel(sourceSpace) == kCGColorSpaceModelIndexed) {
        sourceSpace = CGColorSpaceGetBaseColorSpace(sourceSpace);
    }
    CGColorSpaceRef colorSpace = NULL;
    if (sourceSpace && CGColorSpaceGetModel(sourceSpace) == kCGColorSpaceModelRGB && CGColorSpaceSupportsOutput(sourceSpace)) {
        colorSpace = CGColorSpaceRetain(sourceSpace);
    } else {
        colorSpace = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
    }

    // JPEG 没有透明通道：铺白底；PNG 保留透明
    CGBitmapInfo bitmapInfo = isJPEG
        ? ((CGBitmapInfo)kCGImageAlphaNoneSkipLast | kCGBitmapByteOrderDefault)
        : ((CGBitmapInfo)kCGImageAlphaPremultipliedLast | kCGBitmapByteOrderDefault);
    CGContextRef context = CGBitmapContextCreate(NULL, (size_t)targetW, (size_t)targetH, 8, 0, colorSpace, bitmapInfo);
    CGImageRef resized = NULL;
    if (context) {
        if (isJPEG) {
            CGContextSetRGBFillColor(context, 1.0, 1.0, 1.0, 1.0);
            CGContextFillRect(context, CGRectMake(0, 0, targetW, targetH));
        } else {
            CGContextClearRect(context, CGRectMake(0, 0, targetW, targetH));
        }
        if ([filter isEqualToString:@"Nearest"]) {
            CGContextSetInterpolationQuality(context, kCGInterpolationNone);
        } else if ([filter isEqualToString:@"Linear"]) {
            CGContextSetInterpolationQuality(context, kCGInterpolationMedium);
        } else {
            CGContextSetInterpolationQuality(context, kCGInterpolationHigh);
        }
        CGContextDrawImage(context, CGRectMake(0, 0, targetW, targetH), image);
        resized = CGBitmapContextCreateImage(context);
        CGContextRelease(context);
    }
    CGColorSpaceRelease(colorSpace);

    BOOL ok = NO;
    if (resized) {
        CGImageDestinationRef destination = CGImageDestinationCreateWithURL((__bridge CFURLRef)temp,
                                                                           isJPEG ? CFSTR("public.jpeg") : CFSTR("public.png"), 1, NULL);
        if (destination) {
            if (isJPEG) {
                // 缩放后编码质量：ResizeQuality 为 0 时复用 JPEG 质量设置
                NSInteger q = quality > 0 ? quality : fallbackQuality;
                NSDictionary *options = @{ (id)kCGImageDestinationLossyCompressionQuality : @((double)q / 100.0) };
                CGImageDestinationAddImage(destination, resized, (__bridge CFDictionaryRef)options);
            } else {
                CGImageDestinationAddImage(destination, resized, NULL);
            }
            ok = CGImageDestinationFinalize(destination);
            CFRelease(destination);
        }
        CGImageRelease(resized);
    }
    if (properties) CFRelease(properties);
    CGImageRelease(image);
    CFRelease(source);

    if (!ok) {
        IOWarn(@"Resize failed for %@", file.path.path);
        return NO;
    }

    // 保留元信息（EXIF 方向、ICC、文本等），缩放不改色彩空间，可直接套用原图配置
    BOOL metadataOK = isJPEG
        ? [ImageMetadata copyFromURL:file.path toJPEG:temp includeICC:YES]
        : [ImageMetadata copyFromURL:file.path toPNG:temp];
    if (!metadataOK) {
        return NO;
    }

    TempFile *output = [file tempCopyOfPath:temp];
    if (!output) {
        return NO;
    }
    return [job setConversionOutput:output toolName:[self toolNameForWidth:targetW height:targetH]];
}

@end
