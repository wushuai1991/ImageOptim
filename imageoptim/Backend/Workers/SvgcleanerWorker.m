
#import "SvgcleanerWorker.h"
#import "../Job.h"
#import "../TempFile.h"
#import "../../log.h"

@implementation SvgcleanerWorker

- (instancetype)initWithLossy:(BOOL)lossy job:(Job *)f {
    if (self = [super initWithFile:f]) {
        useLossy = lossy;
    }
    return self;
}

- (NSInteger)settingsIdentifier {
    return useLossy ? 5 : 6;
}

- (BOOL)optimizeFile:(File *)file toTempPath:(NSURL *)temp {
    // 参数与 Windows 的 SvgcleanerWorker.cs 保持一致。
    NSArray *flags;
    if (useLossy) {
        // 默认清理会裁剪坐标精度；标题、描述、版权、注释与编辑器信息属于元信息，不删
        flags = @[
            @"--remove-comments=no", @"--remove-title=no", @"--remove-desc=no", @"--remove-metadata=no",
            @"--remove-nonsvg-elements=no", @"--remove-nonsvg-attributes=no",
        ];
    } else {
        // 只做不改变几何与颜色的结构清理，并把数值精度开到最大
        flags = @[
            @"--no-defaults",
            @"--coordinates-precision=12", @"--properties-precision=12",
            @"--transforms-precision=12", @"--paths-coordinates-precision=12",
            @"--remove-declarations=yes", @"--remove-unused-defs=yes", @"--ungroup-groups=yes",
            @"--remove-default-attributes=yes", @"--remove-needless-attributes=yes", @"--remove-xmlns-xlink-attribute=yes",
            @"--trim-colors=yes", @"--trim-paths=yes", @"--use-implicit-cmds=yes", @"--remove-dupl-cmd-in-paths=yes",
        ];
    }
    NSArray *args = [flags arrayByAddingObjectsFromArray:@[ @"--stdout", @"--", file.path ]];

    if (![self taskForKey:@"Svgcleaner" bundleName:@"svgcleaner" arguments:args]) {
        return NO;
    }

    NSError *err = nil;
    [[NSData new] writeToURL:temp atomically:NO]; // make the file
    NSFileHandle *fileOutputHandle = [NSFileHandle fileHandleForWritingToURL:temp error:&err];

    if (!fileOutputHandle) {
        IOWarn("Can't create %@ %@", temp.path, err);
        return NO;
    }

    [task setStandardOutput:fileOutputHandle];

    NSFileHandle *devnull = [NSFileHandle fileHandleWithNullDevice];

    [task setStandardInput:devnull];
    [task setStandardError:devnull];

    [self launchTask];
    BOOL ok = [self waitUntilTaskExit];

    [devnull closeFile];
    [fileOutputHandle closeFile];

    if (!ok) return NO;

    return [job setFileOptimized:[file tempCopyOfPath:temp] toolName:@"Svgcleaner"];
}

@end
