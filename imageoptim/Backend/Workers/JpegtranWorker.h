//
//  JpegoptimWorker.h
//
//  Created by porneL on 7.paź.07.
//

@import Cocoa;
#import "CommandWorker.h"

@interface JpegtranWorker : CommandWorker {
    BOOL strip;
    BOOL progressive;
}

- (instancetype)initWithDefaults:(NSUserDefaults *)defaults file:(Job *)aFile;

/// progressive=YES 时输出 progressive JPEG（大图通常再省 2~8%，小图可能略大）。
/// 两种模式作为独立 worker 并行竞争，最终仍由"谁小谁赢"决定，不会让结果变差。
- (instancetype)initWithDefaults:(NSUserDefaults *)defaults progressive:(BOOL)wantProgressive file:(Job *)aFile;
@end
