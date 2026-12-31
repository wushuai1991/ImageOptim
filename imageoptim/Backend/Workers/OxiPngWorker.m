//
//  AdvCompWorker.m
//
//  Created by porneL on 30.wrz.07.
//

#import "OxiPngWorker.h"
#import "../Job.h"
#import "../TempFile.h"

@implementation OxiPngWorker

- (instancetype)initWithLevel:(NSInteger)level stripMetadata:(BOOL)aStrip lossy:(BOOL)isLossy file:(Job *)aJob {
    if (self = [super initWithFile:aJob]) {
        optlevel = MAX(2, MIN(level, 6));
        strip = aStrip;
        lossy = isLossy;
    }
    return self;
}


-(NSInteger)settingsIdentifier {
    return 2*(optlevel*2 + strip) + lossy;
}

-(BOOL)optimizeFile:(File *)file toTempPath:(NSURL *)temp {

    NSMutableArray *args = [NSMutableArray arrayWithObjects: [NSString stringWithFormat:@"-o%d",(int)(optlevel ? optlevel : 6)],
                            @"-i0",
                            @"--out",temp.path,@"--",file.path,nil];
    if (strip) {
        [args insertObject:@"--strip=safe" atIndex:0];
    }
    if (lossy) {
        // -a 会改写全透明像素的颜色值，严格说不是无损
        [args insertObject:@"-a" atIndex:0];
    }

    if (![self taskForKey:@"OptiPng" bundleName:@"oxipng" arguments:args]) {
        return NO;
    }

    NSFileHandle *devnull = [NSFileHandle fileHandleWithNullDevice];

    [task setStandardInput:devnull];
    [task setStandardError:devnull];
    [task setStandardOutput:devnull];

    [self launchTask];

    BOOL ok = [self waitUntilTaskExit];

    if (!ok) return NO;

    return [job setFileOptimized:[file tempCopyOfPath:temp] toolName:@"OxiPNG"];
}

@end
