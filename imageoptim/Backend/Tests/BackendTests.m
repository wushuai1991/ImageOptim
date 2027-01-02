//
//  BackendTests.m
//  BackendTests
//
//  Created by Kornel on 20/04/2015.
//
//

@import Cocoa;
#import <XCTest/XCTest.h>
#import <ImageIO/ImageIO.h>
#import "Job.h"
#import "JobQueue.h"
#import "File.h"

@interface BackendTests : XCTestCase

@end

@implementation BackendTests {
    NSUserDefaults *defaults;
    NSString *suiteName;
    NSURL *directory;
}

- (void)setUp {
    [super setUp];
    // 用独立的偏好域并写全所有相关键：标准域会混入开发者本机的设置
    suiteName = [@"BackendTests." stringByAppendingString:[[NSUUID UUID] UUIDString]];
    defaults = [[NSUserDefaults alloc] initWithSuiteName:suiteName];
    NSDictionary *settings = @{
        @"LossyEnabled" : @YES, @"JpegOptimMaxQuality" : @80, @"PngMinQuality" : @80, @"GifQuality" : @80,
        @"AdvPngEnabled" : @YES, @"AdvPngLevel" : @1, @"JpegOptimEnabled" : @YES, @"JpegTranEnabled" : @YES,
        @"JpegToolMode" : @"JpegOptim", @"JpegTranStripAll" : @NO, @"OptiPngEnabled" : @YES,
        @"PngCrush2Enabled" : @YES, @"PngOutEnabled" : @YES, @"PngOutRemoveChunks" : @NO, @"ZopfliEnabled" : @YES,
        @"GifsicleEnabled" : @YES, @"SvgcleanerEnabled" : @YES, @"SvgoEnabled" : @NO, @"GuetzliEnabled" : @NO,
        @"PreservePermissions" : @YES, @"PreserveDates" : @NO, @"RunLowPriority" : @NO,
        @"ConvertToJpegEnabled" : @NO, @"ConvertToJpegRemoveOriginal" : @NO, @"ConvertToJpegOutputDir" : @NO,
    };
    for (NSString *key in settings) {
        [defaults setObject:settings[key] forKey:key];
    }
    directory = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:suiteName] isDirectory:YES];
    XCTAssertTrue([[NSFileManager defaultManager] createDirectoryAtURL:directory withIntermediateDirectories:YES attributes:nil error:nil]);
}

- (void)tearDown {
    [defaults removePersistentDomainForName:suiteName];
    [[NSFileManager defaultManager] removeItemAtURL:directory error:nil];
    [super tearDown];
}

#pragma mark - 元信息与无损

/// 生成带 Display P3 配置、拍摄方向和作者信息的测试图；左半边全透明但带有颜色。
- (NSURL *)writeImageWithType:(NSString *)type name:(NSString *)name {
    const size_t side = 64;
    NSMutableData *pixels = [NSMutableData dataWithLength:side * side * 4];
    uint8_t *p = pixels.mutableBytes;
    uint32_t seed = 1;
    for (size_t i = 0; i < side * side; i++) {
        seed = seed * 1664525u + 1013904223u;
        p[i * 4] = (uint8_t)((i % side) * 3 + ((seed >> 24) & 7));
        p[i * 4 + 1] = (uint8_t)((i / side) * 3);
        p[i * 4 + 2] = (uint8_t)(seed >> 16);
        p[i * 4 + 3] = (i % side) < side / 2 ? 0 : 255;
    }
    const BOOL isPNG = [type isEqualToString:@"public.png"];
    CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceDisplayP3);
    CGDataProviderRef provider = CGDataProviderCreateWithCFData((__bridge CFDataRef)pixels);
    const CGBitmapInfo info = (CGBitmapInfo)(isPNG ? kCGImageAlphaLast : kCGImageAlphaNoneSkipLast);
    CGImageRef image = CGImageCreate(side, side, 8, 32, side * 4, space, info, provider, NULL, false, kCGRenderingIntentDefault);
    NSURL *url = [directory URLByAppendingPathComponent:name];
    CGImageDestinationRef destination = CGImageDestinationCreateWithURL((__bridge CFURLRef)url, (__bridge CFStringRef)type, 1, NULL);
    CGImageDestinationAddImage(destination, image, (__bridge CFDictionaryRef)@{
        (id)kCGImagePropertyOrientation : @6,
        (id)kCGImagePropertyExifDictionary : @{(id)kCGImagePropertyExifLensModel : @"TestLens"},
        (id)kCGImagePropertyPNGDictionary : @{(id)kCGImagePropertyPNGAuthor : @"TestAuthor"},
        (id)kCGImageDestinationLossyCompressionQuality : @1,
    });
    XCTAssertTrue(CGImageDestinationFinalize(destination));
    CFRelease(destination);
    CGImageRelease(image);
    CGDataProviderRelease(provider);
    CGColorSpaceRelease(space);
    if (isPNG) {
        // ImageIO 只会写 XMP，这里补上普通文本块：tEXt "Comment"="plain text"、zTXt "Parameters"="packed text"
        NSMutableData *png = [NSMutableData dataWithContentsOfURL:url];
        NSData *text = [[NSData alloc] initWithBase64EncodedString:@"AAAAEnRFWHRDb21tZW50AHBsYWluIHRleHSo3rkjAAAAH3pUWHRQYXJhbWV0ZXJzAAB4nCtITM5OTVEoSa0oAQAZlgROSyfPTw==" options:0];
        [png replaceBytesInRange:NSMakeRange(33, 0) withBytes:text.bytes length:text.length]; // IHDR 之后
        XCTAssertTrue([png writeToURL:url atomically:NO]);
    }
    return url;
}

- (NSDictionary *)propertiesOf:(NSURL *)url {
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    XCTAssertTrue(source != NULL);
    NSDictionary *properties = CFBridgingRelease(CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
    CFRelease(source);
    return properties;
}

- (NSData *)rawPixelsOf:(NSURL *)url {
    CGImageSourceRef source = CGImageSourceCreateWithURL((__bridge CFURLRef)url, NULL);
    CGImageRef image = CGImageSourceCreateImageAtIndex(source, 0, NULL);
    NSData *data = CFBridgingRelease(CGDataProviderCopyData(CGImageGetDataProvider(image)));
    CGImageRelease(image);
    CFRelease(source);
    return data;
}

- (Job *)runJobOn:(NSURL *)url {
    Job *job = [[Job alloc] initWithFilePath:url resultsDatabase:nil];
    JobQueue *queue = [[JobQueue alloc] initWithCPUs:4 dirs:1 files:4 defaults:defaults];
    [queue addJob:job];
    [queue wait];
    XCTAssertFalse([job isFailed], @"%@", [job statusText]);
    // bestToolName 在主队列异步更新
    [[NSRunLoop mainRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.05]];
    return job;
}

- (void)assertMetadataKeptIn:(NSURL *)url profile:(NSString *)profile {
    NSDictionary *properties = [self propertiesOf:url];
    XCTAssertEqualObjects(properties[(id)kCGImagePropertyOrientation], @6);
    XCTAssertEqualObjects(properties[(id)kCGImagePropertyExifDictionary][(id)kCGImagePropertyExifLensModel], @"TestLens");
    XCTAssertEqualObjects(properties[(id)kCGImagePropertyProfileName], profile);
}

- (void)assertFile:(NSURL *)url contains:(NSArray<NSString *> *)strings {
    NSData *bytes = [NSData dataWithContentsOfURL:url];
    for (NSString *string in strings) {
        NSData *needle = [string dataUsingEncoding:NSUTF8StringEncoding];
        XCTAssertNotEqual([bytes rangeOfData:needle options:0 range:NSMakeRange(0, bytes.length)].location, (NSUInteger)NSNotFound, @"%@", string);
    }
}

- (void)testLosslessPNGKeepsPixelsAndMetadata {
    [defaults setBool:NO forKey:@"LossyEnabled"];
    [defaults setBool:YES forKey:@"ConvertToJpegEnabled"]; // 有损操作，关闭有损时不应执行
    // 每个工具单独跑一遍，避免只验证了最后胜出的那一个
    for (NSString *tool in @[ @"OptiPngEnabled", @"PngCrush2Enabled", @"PngOutEnabled", @"ZopfliEnabled" ]) {
        for (NSString *key in @[ @"OptiPngEnabled", @"PngCrush2Enabled", @"PngOutEnabled", @"ZopfliEnabled" ]) {
            [defaults setBool:[key isEqualToString:tool] forKey:key];
        }
        // level >= 4 时 pngout 不会被抑制；zopfli 与 oxipng 关闭时 pngcrush 也会参与
        NSURL *url = [self writeImageWithType:@"public.png" name:[tool stringByAppendingPathExtension:@"png"]];
        NSData *before = [self rawPixelsOf:url];
        XCTAssertNotEqual(((const uint8_t *)before.bytes)[2], 0, @"全透明像素必须带颜色，否则测不出改写");

        Job *job = [self runJobOn:url];

        XCTAssertTrue([job isOptimized] || job.savedOutput != nil, @"%@ 没有产出", tool);
        XCTAssertEqual(job.savedOutput->fileType, FILETYPE_PNG);
        XCTAssertEqualObjects([self rawPixelsOf:url], before, @"%@ 改动了像素", tool);
        [self assertMetadataKeptIn:url profile:@"Display P3"];
        [self assertFile:url contains:@[ @"plain text", @"Parameters", @"TestAuthor" ]];
    }
}

- (void)testLossyPNGKeepsMetadata {
    NSURL *url = [self writeImageWithType:@"public.png" name:@"lossy.png"];
    [defaults setInteger:31 forKey:@"PngMinQuality"];

    Job *job = [self runJobOn:url];

    XCTAssertTrue([job.bestToolName containsString:@"pngquant"], @"%@", job.bestToolName);
    // pngquant 会把像素转成 sRGB，色彩配置随之改变
    [self assertMetadataKeptIn:url profile:@"sRGB IEC61966-2.1"];
    [self assertFile:url contains:@[ @"plain text", @"Parameters", @"TestAuthor" ]];
}

- (void)testJPEGKeepsMetadata {
    NSURL *lossy = [self writeImageWithType:@"public.jpeg" name:@"lossy.jpg"];
    XCTAssertNotNil([self runJobOn:lossy].savedOutput);
    [self assertMetadataKeptIn:lossy profile:@"Display P3"];

    [defaults setBool:NO forKey:@"LossyEnabled"];
    for (NSString *mode in @[ @"JpegOptim", @"MozJpeg", @"Jpegli", @"Guetzli", @"Best" ]) {
        [defaults setObject:mode forKey:@"JpegToolMode"];
        [defaults setBool:YES forKey:@"GuetzliEnabled"];
        NSURL *url = [self writeImageWithType:@"public.jpeg" name:[mode stringByAppendingPathExtension:@"jpg"]];
        NSData *before = [self rawPixelsOf:url];

        XCTAssertNotNil([self runJobOn:url].savedOutput, @"%@", mode);

        XCTAssertEqualObjects([self rawPixelsOf:url], before, @"%@ 在无损模式下改动了像素", mode);
        [self assertMetadataKeptIn:url profile:@"Display P3"];
    }
}

- (void)testGuetzliKeepsMetadata {
    [defaults setObject:@"Guetzli" forKey:@"JpegToolMode"];
    NSURL *url = [self writeImageWithType:@"public.jpeg" name:@"guetzli.jpg"];

    Job *job = [self runJobOn:url];

    XCTAssertEqualObjects(job.bestToolName, @"Guetzli");
    NSDictionary *properties = [self propertiesOf:url];
    XCTAssertEqualObjects(properties[(id)kCGImagePropertyOrientation], @6);
    XCTAssertEqualObjects(properties[(id)kCGImagePropertyExifDictionary][(id)kCGImagePropertyExifLensModel], @"TestLens");
    // 输入已转成 sRGB，不能再带上 P3 配置
    XCTAssertNotEqualObjects(properties[(id)kCGImagePropertyProfileName], @"Display P3");
}

- (void)testConversionEncodesOriginalAndKeepsMetadata {
    NSURL *reference = [self writeImageWithType:@"public.png" name:@"reference.png"];
    NSURL *url = [self writeImageWithType:@"public.png" name:@"convert.png"];
    [defaults setInteger:31 forKey:@"PngMinQuality"];
    [defaults setBool:YES forKey:@"ConvertToJpegEnabled"];

    Job *converted = [self runJobOn:url];
    // 关掉所有 PNG 工具后的结果就是「直接从原图编码」，两者必须逐字节一致
    for (NSString *key in @[ @"OptiPngEnabled", @"PngCrush2Enabled", @"PngOutEnabled", @"ZopfliEnabled", @"AdvPngEnabled" ]) {
        [defaults setBool:NO forKey:key];
    }
    [defaults setInteger:100 forKey:@"PngMinQuality"];
    Job *direct = [self runJobOn:reference];

    XCTAssertEqual(converted.savedOutput->fileType, FILETYPE_JPEG);
    XCTAssertEqualObjects([NSData dataWithContentsOfURL:converted.savedOutput.path], [NSData dataWithContentsOfURL:direct.savedOutput.path]);
    [self assertMetadataKeptIn:converted.savedOutput.path profile:@"Display P3"];
    [self assertFile:converted.savedOutput.path contains:@[ @"Comment: plain text", @"Parameters: packed text", @"TestAuthor" ]];
}

- (void)testSVGKeepsMetadata {
    NSString *svg = @"<?xml version=\"1.0\"?>\n<!-- license -->\n<svg xmlns=\"http://www.w3.org/2000/svg\" width=\"100\" height=\"100\">\n"
                     "  <title>T</title>\n  <desc>D</desc>\n  <metadata>M</metadata>\n"
                     "  <g>\n    <path fill=\"#ff0000\" d=\"M 1.1234567891 2 L 30 40.1234567891 L 5 5 Z\"/>\n  </g>\n</svg>\n";
    for (NSNumber *lossy in @[ @YES, @NO ]) {
        [defaults setObject:lossy forKey:@"LossyEnabled"];
        NSURL *url = [directory URLByAppendingPathComponent:lossy.boolValue ? @"lossy.svg" : @"lossless.svg"];
        XCTAssertTrue([svg writeToURL:url atomically:NO encoding:NSUTF8StringEncoding error:nil]);

        XCTAssertNotNil([self runJobOn:url].savedOutput);

        NSString *result = [NSString stringWithContentsOfURL:url encoding:NSUTF8StringEncoding error:nil];
        for (NSString *part in @[ @"<!-- license -->", @"<title>T</title>", @"<desc>D</desc>", @"<metadata>M</metadata>" ]) {
            XCTAssertTrue([result containsString:part], @"%@ 丢失于 %@", part, result);
        }
        if (!lossy.boolValue) {
            XCTAssertTrue([result containsString:@"40.1234567891"], @"%@", result);
        }
    }
}

- (CGSize)pixelSizeOf:(NSURL *)url {
    NSDictionary *p = [self propertiesOf:url];
    return CGSizeMake([p[(id)kCGImagePropertyPixelWidth] doubleValue], [p[(id)kCGImagePropertyPixelHeight] doubleValue]);
}

- (void)testResizePercentKeepsAspectAndMetadata {
    [defaults setBool:YES forKey:@"ResizeEnabled"];
    [defaults setObject:@"Percent" forKey:@"ResizeMode"];
    [defaults setInteger:50 forKey:@"ResizePercent"];
    NSURL *url = [self writeImageWithType:@"public.png" name:@"resize.png"];
    XCTAssertTrue(CGSizeEqualToSize([self pixelSizeOf:url], CGSizeMake(64, 64)));

    Job *job = [self runJobOn:url];

    XCTAssertNotNil(job.savedOutput, @"%@", job.statusText);
    XCTAssertEqual(job.savedOutput->fileType, FILETYPE_PNG);
    XCTAssertTrue(CGSizeEqualToSize([self pixelSizeOf:url], CGSizeMake(32, 32)));
    [self assertMetadataKeptIn:url profile:@"Display P3"];
    XCTAssertEqualObjects([self propertiesOf:url][(id)kCGImagePropertyPNGDictionary][(id)kCGImagePropertyPNGAuthor], @"TestAuthor");
    XCTAssertTrue([job canRevert]);
    XCTAssertTrue([job revert]);
    XCTAssertTrue(CGSizeEqualToSize([self pixelSizeOf:url], CGSizeMake(64, 64)));
}

- (void)testResizeJpegPercentKeepsMetadata {
    [defaults setBool:YES forKey:@"ResizeEnabled"];
    [defaults setObject:@"Percent" forKey:@"ResizeMode"];
    [defaults setInteger:80 forKey:@"ResizePercent"];
    NSURL *url = [self writeImageWithType:@"public.jpeg" name:@"resize.jpg"];

    Job *job = [self runJobOn:url];

    XCTAssertNotNil(job.savedOutput, @"%@", job.statusText);
    // 64 * 0.8 = 51.2 → 51
    XCTAssertTrue(CGSizeEqualToSize([self pixelSizeOf:url], CGSizeMake(51, 51)));
    [self assertMetadataKeptIn:url profile:@"Display P3"];
}

- (void)testResizeWidthFixedAndNoUpscale {
    [defaults setBool:YES forKey:@"ResizeEnabled"];
    [defaults setObject:@"Width" forKey:@"ResizeMode"];
    [defaults setInteger:32 forKey:@"ResizeWidth"];
    NSURL *url = [self writeImageWithType:@"public.png" name:@"width.png"];
    XCTAssertNotNil([self runJobOn:url].savedOutput);
    XCTAssertTrue(CGSizeEqualToSize([self pixelSizeOf:url], CGSizeMake(32, 32)));

    // 不放大：目标比原图大时保持原始尺寸，不产生缩放结果
    [defaults setObject:@"Percent" forKey:@"ResizeMode"];
    [defaults setInteger:200 forKey:@"ResizePercent"];
    [defaults setBool:YES forKey:@"ResizeNoUpscale"];
    NSURL *small = [self writeImageWithType:@"public.png" name:@"noUpscale.png"];
    [self runJobOn:small];
    XCTAssertTrue(CGSizeEqualToSize([self pixelSizeOf:small], CGSizeMake(64, 64)));
}

- (void)testConversionWithResizeEncodesDirectly {
    [defaults setBool:YES forKey:@"ConvertToJpegEnabled"];
    [defaults setInteger:31 forKey:@"PngMinQuality"];
    [defaults setBool:YES forKey:@"ResizeEnabled"];
    [defaults setObject:@"Percent" forKey:@"ResizeMode"];
    [defaults setInteger:50 forKey:@"ResizePercent"];
    NSURL *url = [self writeImageWithType:@"public.png" name:@"convert-resize.png"];

    Job *job = [self runJobOn:url];

    XCTAssertNotNil(job.savedOutput, @"%@", job.statusText);
    XCTAssertEqual(job.savedOutput->fileType, FILETYPE_JPEG);
    XCTAssertTrue(CGSizeEqualToSize([self pixelSizeOf:job.savedOutput.path], CGSizeMake(32, 32)));
    NSDictionary *p = [self propertiesOf:job.savedOutput.path];
    XCTAssertEqualObjects(p[(id)kCGImagePropertyOrientation], @6);
    XCTAssertEqualObjects(p[(id)kCGImagePropertyExifDictionary][(id)kCGImagePropertyExifLensModel], @"TestLens");
}

- (void)testAppHasNoAutomaticUpdateFeed {
    // 官方更新源会用官方版本覆盖本 fork。不用 mainBundle：脱离测试宿主运行时它是 xctest 自己。
    // 测试代码链接在应用内的 ImageOptimGPL.framework 里，从它向上找所属的 .app。
    NSURL *directory = [[NSBundle bundleForClass:NSClassFromString(@"Job")] bundleURL];
    NSDictionary *info = nil;
    for (int depth = 0; depth < 6 && !info; depth++) {
        directory = [directory URLByDeletingLastPathComponent];
        NSDictionary *candidate = [NSDictionary dictionaryWithContentsOfURL:[directory URLByAppendingPathComponent:@"Info.plist"]];
        if ([candidate[@"CFBundlePackageType"] isEqualToString:@"APPL"]) {
            info = candidate;
        }
    }
    XCTAssertNotNil(info[@"CFBundleIdentifier"]);
    for (NSString *key in @[ @"SUFeedURL", @"SUEnableAutomaticChecks", @"SUAllowsAutomaticUpdates" ]) {
        XCTAssertNil(info[key], @"%@", key);
    }
}

- (void)testCompressOne {
    NSURL *origPath = [[NSBundle bundleForClass:[self class]] URLForResource:@"unoptimized" withExtension:@"png"];
    NSURL *path = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[[NSUUID UUID] UUIDString]]];

    NSFileManager *fm = [NSFileManager defaultManager];
    XCTAssertTrue([fm copyItemAtURL:origPath toURL:path error:nil]);

    Job *f = [[Job alloc] initWithFilePath:path resultsDatabase:nil];
    JobQueue *q = [[JobQueue alloc] initWithCPUs:4
                                            dirs:1
                                           files:4
                                        defaults:defaults];

    [q addJob:f];
    XCTAssertTrue([f isBusy]);
    XCTAssertFalse([f isDone]);
    XCTAssertFalse([f isFailed]);
    [q wait];
    XCTAssertFalse([f isBusy]);

    NSNumber *size, *origSize;
    [path removeAllCachedResourceValues];
    [origPath removeAllCachedResourceValues];

    XCTAssertTrue([path getResourceValue:&size forKey:NSURLFileSizeKey error:nil]);
    XCTAssertTrue([origPath getResourceValue:&origSize forKey:NSURLFileSizeKey error:nil]);

    XCTAssertTrue([f isDone]);
    XCTAssertFalse([f isFailed]);
    XCTAssertFalse([f isStoppable]);

    // 只断言"性质"，不锁死具体字节数：工具升级、换架构（arm64/x86_64）、改默认工具链都会让
    // 绝对值漂移，写死 5552 会天天误报。
    NSInteger optimizedSize = [size integerValue];
    NSInteger originalSize = [origSize integerValue];

    XCTAssertLessThan(optimizedSize, originalSize, @"optimized file should be smaller than the original");
    XCTAssertGreaterThan(optimizedSize, 0, @"optimized file must not be empty");

    // 原图是固定 fixture，至少要省下 5%，否则说明工具链根本没跑起来（而不是"配置导致效果差"）
    XCTAssertLessThanOrEqual(optimizedSize * 100, originalSize * 95, @"optimized file should save at least 5%%");

    XCTAssertTrue([f canRevert]);

    XCTAssertEqual([[f byteSizeOptimized] integerValue], [size integerValue]);
    XCTAssertEqual([[f byteSizeOriginal] integerValue], [origSize integerValue]);
}

- (NSURL *)writeTempData:(NSData *)data extension:(NSString *)ext {
    NSURL *path = [NSURL fileURLWithPath:[NSTemporaryDirectory() stringByAppendingPathComponent:[[NSUUID UUID] UUIDString]]];
    if (ext.length) {
        path = [path URLByAppendingPathExtension:ext];
    }
    XCTAssertTrue([data writeToURL:path atomically:NO]);
    return path;
}

- (void)testFileTypeDetectionForTinySVG {
    NSData *data = [@"<svg/>" dataUsingEncoding:NSUTF8StringEncoding];
    NSURL *path = [self writeTempData:data extension:@"svg"];
    File *file = [[File alloc] initWithData:data fromPath:path];
    XCTAssertNotNil(file);
    XCTAssertEqual(file->fileType, FILETYPE_SVG);
    [[NSFileManager defaultManager] removeItemAtURL:path error:nil];
}

- (void)testFileTypeDetectionForUppercaseSVGExtension {
    // 内容不以 <svg 开头，靠扩展名兜底；扩展名大小写不应影响识别
    NSData *data = [@"<?xml version=\"1.0\"?><svg/>" dataUsingEncoding:NSUTF8StringEncoding];
    NSURL *path = [self writeTempData:data extension:@"SVG"];
    File *file = [[File alloc] initWithData:data fromPath:path];
    XCTAssertNotNil(file);
    XCTAssertEqual(file->fileType, FILETYPE_SVG);
    [[NSFileManager defaultManager] removeItemAtURL:path error:nil];
}

- (void)testFileTypeDetectionForWebP {
    const unsigned char bytes[] = {'R','I','F','F', 0,0,0,0, 'W','E','B','P', 'V','P','8', 0};
    NSData *data = [NSData dataWithBytes:bytes length:sizeof(bytes)];
    NSURL *path = [self writeTempData:data extension:@"webp"];
    File *file = [[File alloc] initWithData:data fromPath:path];
    XCTAssertNotNil(file);
    XCTAssertEqual(file->fileType, FILETYPE_WEBP);
    [[NSFileManager defaultManager] removeItemAtURL:path error:nil];
}

- (void)testToolchainContractIsBundledAndParses {
    NSURL *url = [[NSBundle bundleForClass:[Job class]] URLForResource:@"toolchain" withExtension:@"json"];
    if (!url) {
        url = [[NSBundle mainBundle] URLForResource:@"toolchain" withExtension:@"json"];
    }
    XCTAssertNotNil(url, "shared/toolchain.json 必须打进 Backend framework 资源");
    NSData *data = [NSData dataWithContentsOfURL:url];
    XCTAssertNotNil(data);
    NSDictionary *spec = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    XCTAssertTrue([spec isKindOfClass:[NSDictionary class]]);
    XCTAssertNotNil(spec[@"types"][@"png"]);
    XCTAssertNotNil(spec[@"types"][@"jpeg"]);
}

@end
