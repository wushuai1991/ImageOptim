//
//  AdvCompWorker.h
//
//  Created by porneL on 30.wrz.07.
//

@import Cocoa;
#import "CommandWorker.h"

@interface OxiPngWorker : CommandWorker {
    NSInteger optlevel;
    BOOL strip, lossy;
}

- (instancetype)initWithLevel:(NSInteger)level stripMetadata:(BOOL)aStrip lossy:(BOOL)isLossy file:(Job *)aFile;
@end
