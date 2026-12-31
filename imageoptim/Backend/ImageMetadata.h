//
//  ImageMetadata.h
//  ImageOptim
//
//  把原图的元信息补回到「会丢元信息」的工具产物里。
//  guetzli / pngquant / ImageIO 重新编码后都不保留完整的 EXIF、XMP 等信息，也没有相应开关，
//  只能在字节层面从原图搬运。与 Windows 的 ImageMetadata.cs 对应，规则需保持一致。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

@interface ImageMetadata : NSObject

/// 把 source（JPEG / PNG / WebP）的元信息写进 JPEG 产物。
/// includeICC：产物像素仍处于原图色彩空间、且产物自己没写色彩配置时为 YES；已转成 sRGB 时必须为 NO，否则会偏色。
/// 返回 NO 表示读写失败，调用方不应采纳该产物。
+ (BOOL)copyFromURL:(NSURL *)source toJPEG:(NSURL *)jpeg includeICC:(BOOL)includeICC;

/// 把原 PNG 的元信息写进 pngquant 产物。
+ (BOOL)copyFromURL:(NSURL *)source toPNG:(NSURL *)png;

@end

NS_ASSUME_NONNULL_END
