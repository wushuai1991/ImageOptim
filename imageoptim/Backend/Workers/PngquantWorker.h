
@import Cocoa;
#import "CommandWorker.h"

@interface PngquantWorker : CommandWorker {
    NSUInteger minQuality, speed;
    BOOL strip;
}

- (id)initWithLevel:(NSInteger)level minQuality:(NSUInteger)aMinQ stripMetadata:(BOOL)aStrip file:(Job *)f;
- (BOOL)makesNonOptimizingModifications;

@end
