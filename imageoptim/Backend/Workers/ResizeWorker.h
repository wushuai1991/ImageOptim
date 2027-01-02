//
//  ResizeWorker.h
//  ImageOptim
//
//  像素尺寸缩放（有损预处理）：按比例/长边/宽高缩放后同格式重新编码。
//  与 Windows 的 ResizeWorker 对应，规则需保持一致。
//

#import "CommandWorker.h"

@class Job;

@interface ResizeWorker : CommandWorker

- (instancetype)initWithDefaults:(NSUserDefaults *)defaults file:(Job *)aJob;

@end
