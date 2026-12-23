//
//  BackendTests.m
//  BackendTests
//
//  Created by Kornel on 20/04/2015.
//
//

@import Cocoa;
#import <XCTest/XCTest.h>
#import "Job.h"
#import "JobQueue.h"
#import "File.h"

@interface BackendTests : XCTestCase

@end

@implementation BackendTests

- (void)setUp {
    [super setUp];
    // Put setup code here. This method is called before the invocation of each test method in the class.
}

- (void)tearDown {
    // Put teardown code here. This method is called after the invocation of each test method in the class.
    [super tearDown];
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
                                        defaults:[NSUserDefaults standardUserDefaults]];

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
