//
//  DirScanner.m
//
//  Created by porneL on 30.wrz.07.
//

#import "DirScanner.h"
#import "../FilesController.h"
#import "../log.h"

@implementation DirScanner

@synthesize path;

- (instancetype)initWithPath:(NSURL *)aPath filesController:(FilesController *)q extensions:(NSArray *)theExtensions {
    if (self = [super init]) {
        self.path = aPath;
        filesController = q;
        extensions = theExtensions;
    }
    return self;
}

- (void)main {
    const NSUInteger buffer_capacity = 256;
    NSUInteger buffer_size = 16;
    NSMutableArray *buffer = [NSMutableArray arrayWithCapacity:buffer_capacity];

    // 跳过本程序自己的输出目录：再次扫描同一文件夹时不能把上次的输出当成新输入重复压缩
    // （"不剔除原文件"模式的 ImageOptim 输出目录、格式转换的 jpg-tran 子目录，见 Job+Saving.m）。
    NSSet *skippedDirs = [NSSet setWithObjects:@"imageoptim", @"jpg-tran", nil];

    @try {
        NSDirectoryEnumerator *enumerator = [[NSFileManager defaultManager] enumeratorAtURL:path
                                                                  includingPropertiesForKeys:@[NSURLIsDirectoryKey]
                                                                                     options:0
                                                                                errorHandler:nil];
        for (NSURL *newPath in enumerator) {
            if (self.isCancelled) {
                break;
            }
            if ([skippedDirs containsObject:[newPath.lastPathComponent lowercaseString]]) {
                NSNumber *isDirectory = nil;
                if ([newPath getResourceValue:&isDirectory forKey:NSURLIsDirectoryKey error:nil] && isDirectory.boolValue) {
                    [enumerator skipDescendants];
                }
                continue;
            }
            if ([extensions containsObject:[newPath pathExtension]]) {
                [buffer addObject:newPath];
                if ([buffer count] >= buffer_size) {
                    // assuming that previous buffer flushes created some work to do
                    // buffer size can be increased to lower overhead
                    buffer_size = MIN(buffer_capacity, buffer_size * 4);
                    [filesController addURLs:buffer filesOnly:YES];
                    [buffer removeAllObjects];
                }
            }
        }

        if (!self.isCancelled && [buffer count]) {
            [filesController addURLs:buffer filesOnly:YES];
        }
    }
    @catch (NSException *ex) {
        IOWarn("DIR worker failed %@", ex);
    }
}

- (NSString *)description {
    return [NSString stringWithFormat:@"Dir %@ (%@)", path, [super description]];
}

@end
