//
//  ImageMetadata.m
//  ImageOptim
//

#import "ImageMetadata.h"
#import "../log.h"
#include <string.h>

static const NSUInteger kMaxSegmentPayload = 65533;
static const char kExifHeader[6] = {'E', 'x', 'i', 'f', 0, 0};
static const char kXmpHeader[] = "http://ns.adobe.com/xap/1.0/"; // 连同结尾的 NUL 一起写入
static const char kIccHeader[12] = "ICC_PROFILE";
static const char kMpfHeader[4] = "MPF";
static const unsigned char kPngSignature[8] = {0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A};

/// JPEG 的一个 APPn / COM 段，或 PNG 的一个 chunk
@interface IOMetadataBlock : NSObject
@property (assign) uint8_t marker;
@property (copy) NSString *type;
@property (strong) NSData *data;
@end

@implementation IOMetadataBlock

+ (instancetype)segment:(uint8_t)marker data:(NSData *)data {
    IOMetadataBlock *block = [self new];
    block.marker = marker;
    block.data = data;
    return block;
}

/// 同类段的标识：marker + 首个 NUL 之前的签名（COM 没有签名）
- (NSString *)kind {
    if (self.marker == 0xFE) {
        return @"FE";
    }
    const char *bytes = self.data.bytes;
    const NSUInteger limit = MIN(self.data.length, (NSUInteger)40);
    const char *end = limit ? memchr(bytes, 0, limit) : NULL;
    NSString *signature = end ? [[NSString alloc] initWithBytes:bytes length:(NSUInteger)(end - bytes) encoding:NSISOLatin1StringEncoding] : @"";
    return [NSString stringWithFormat:@"%02X:%@", self.marker, signature];
}

@end

static BOOL hasPrefix(NSData *data, const void *prefix, NSUInteger length) {
    return data.length >= length && memcmp(data.bytes, prefix, length) == 0;
}

static uint32_t readBE32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) | ((uint32_t)p[2] << 8) | p[3];
}

static void appendBE32(NSMutableData *out, uint32_t value) {
    const uint8_t bytes[4] = {(uint8_t)(value >> 24), (uint8_t)(value >> 16), (uint8_t)(value >> 8), (uint8_t)value};
    [out appendBytes:bytes length:4];
}

static uint32_t crc32Of(NSData *data) {
    const uint8_t *bytes = data.bytes;
    uint32_t crc = 0xFFFFFFFF;
    for (NSUInteger i = 0; i < data.length; i++) {
        crc ^= bytes[i];
        for (int bit = 0; bit < 8; bit++) {
            crc = (crc >> 1) ^ ((crc & 1) ? 0xEDB88320 : 0);
        }
    }
    return ~crc;
}

static NSData *subdataFrom(NSData *data, NSUInteger offset) {
    return offset <= data.length ? [data subdataWithRange:NSMakeRange(offset, data.length - offset)] : nil;
}

static NSData *inflateZlib(NSData *data) {
    // 系统接口只认裸 deflate 流，跳过 2 字节 zlib 头（结尾的校验和会被忽略）
    NSData *raw = subdataFrom(data, 2);
    NSError *error = nil;
    NSData *result = raw.length ? [raw decompressedDataUsingAlgorithm:NSDataCompressionAlgorithmZlib error:&error] : nil;
    if (!result) {
        IOWarn("Can't decompress image metadata: %@", error);
    }
    return result;
}

#pragma mark - 构造 JPEG 段

static void addPrefixed(NSMutableArray<IOMetadataBlock *> *result, const void *header, NSUInteger headerLength, NSData *payload) {
    if (!payload.length) {
        return;
    }
    if (headerLength + payload.length > kMaxSegmentPayload) {
        IOWarn("Metadata block of %lu bytes doesn't fit in a JPEG segment", (unsigned long)payload.length);
        return;
    }
    NSMutableData *data = [NSMutableData dataWithBytes:header length:headerLength];
    [data appendData:payload];
    [result addObject:[IOMetadataBlock segment:0xE1 data:data]];
}

static void addExif(NSMutableArray<IOMetadataBlock *> *result, NSData *exif) {
    NSData *body = hasPrefix(exif, kExifHeader, sizeof(kExifHeader)) ? subdataFrom(exif, sizeof(kExifHeader)) : exif;
    addPrefixed(result, kExifHeader, sizeof(kExifHeader), body);
}

static void addXmp(NSMutableArray<IOMetadataBlock *> *result, NSData *xmp) {
    addPrefixed(result, kXmpHeader, sizeof(kXmpHeader), xmp);
}

static void addIcc(NSMutableArray<IOMetadataBlock *> *result, NSData *icc) {
    // 产物是 RGB JPEG：灰度 / CMYK 配置套上去是非法组合
    if (icc.length < 128 || memcmp((const char *)icc.bytes + 16, "RGB ", 4) != 0) {
        return;
    }
    const NSUInteger max = kMaxSegmentPayload - sizeof(kIccHeader) - 2;
    const NSUInteger count = (icc.length + max - 1) / max;
    if (count > 255) {
        return;
    }
    for (NSUInteger i = 0; i < count; i++) {
        const uint8_t index[2] = {(uint8_t)(i + 1), (uint8_t)count};
        NSMutableData *data = [NSMutableData dataWithBytes:kIccHeader length:sizeof(kIccHeader)];
        [data appendBytes:index length:2];
        [data appendData:[icc subdataWithRange:NSMakeRange(i * max, MIN(max, icc.length - i * max))]];
        [result addObject:[IOMetadataBlock segment:0xE2 data:data]];
    }
}

static void addComment(NSMutableArray<IOMetadataBlock *> *result, NSString *text) {
    NSData *utf8 = [text dataUsingEncoding:NSUTF8StringEncoding];
    for (NSUInteger i = 0; i < utf8.length; i += kMaxSegmentPayload) {
        NSData *part = [utf8 subdataWithRange:NSMakeRange(i, MIN(kMaxSegmentPayload, utf8.length - i))];
        [result addObject:[IOMetadataBlock segment:0xFE data:part]];
    }
}

#pragma mark - 解析

/// 收集 APPn / COM 段。headerOnly 时停在第一个其它标记处（bodyStart 指向它）；
/// 否则一直扫描到 SOS，因为原图的元信息可能夹在量化表等标记之间。
static NSArray<IOMetadataBlock *> *readJpegSegments(NSData *jpeg, BOOL headerOnly, NSUInteger *bodyStart) {
    NSMutableArray *result = [NSMutableArray new];
    const uint8_t *bytes = jpeg.bytes;
    const NSUInteger length = jpeg.length;
    NSUInteger pos = 2;
    while (pos + 4 <= length && bytes[pos] == 0xFF) {
        const uint8_t marker = bytes[pos + 1];
        if (marker == 0xFF) { // 填充字节
            pos++;
            continue;
        }
        const BOOL isMetadata = marker == 0xFE || (marker >= 0xE0 && marker <= 0xEF);
        if (marker == 0xDA || marker == 0xD9 || (headerOnly && !isMetadata)) {
            break;
        }
        const NSUInteger size = ((NSUInteger)bytes[pos + 2] << 8) | bytes[pos + 3];
        if (size < 2 || pos + 2 + size > length) {
            break;
        }
        if (isMetadata) {
            [result addObject:[IOMetadataBlock segment:marker data:[jpeg subdataWithRange:NSMakeRange(pos + 4, size - 2)]]];
        }
        pos += 2 + size;
    }
    if (bodyStart) {
        *bodyStart = pos;
    }
    return result;
}

static NSArray<IOMetadataBlock *> *readPngChunks(NSData *png) {
    NSMutableArray *result = [NSMutableArray new];
    if (!hasPrefix(png, kPngSignature, sizeof(kPngSignature))) {
        return result;
    }
    const uint8_t *bytes = png.bytes;
    NSUInteger pos = sizeof(kPngSignature);
    while (pos + 12 <= png.length) {
        const NSUInteger size = readBE32(bytes + pos);
        if (pos + 12 + size > png.length) {
            break;
        }
        IOMetadataBlock *chunk = [IOMetadataBlock new];
        chunk.type = [[NSString alloc] initWithBytes:bytes + pos + 4 length:4 encoding:NSISOLatin1StringEncoding];
        // 像素数据占绝大部分体积，这里用不到，不复制
        const BOOL isPixels = [chunk.type isEqualToString:@"IDAT"] || [chunk.type isEqualToString:@"fdAT"];
        chunk.data = isPixels ? [NSData data] : [png subdataWithRange:NSMakeRange(pos + 8, size)];
        [result addObject:chunk];
        pos += 12 + size;
    }
    return result;
}

/// 返回首个 NUL 之后的偏移；找不到返回 NSNotFound
static NSUInteger offsetAfterNul(NSData *data, NSUInteger from) {
    if (from >= data.length) {
        return NSNotFound;
    }
    const char *bytes = data.bytes;
    const char *end = memchr(bytes + from, 0, data.length - from);
    return end ? (NSUInteger)(end - bytes) + 1 : NSNotFound;
}

static void addPngText(NSMutableArray<IOMetadataBlock *> *result, IOMetadataBlock *chunk) {
    NSData *data = chunk.data;
    NSUInteger pos = offsetAfterNul(data, 0);
    if (pos == NSNotFound) {
        return;
    }
    NSString *keyword = [[NSString alloc] initWithBytes:data.bytes length:pos - 1 encoding:NSISOLatin1StringEncoding];
    NSStringEncoding encoding = NSISOLatin1StringEncoding;
    NSData *body;

    if ([chunk.type isEqualToString:@"tEXt"]) {
        body = subdataFrom(data, pos);
    } else if ([chunk.type isEqualToString:@"zTXt"]) {
        NSData *compressed = subdataFrom(data, pos + 1);
        body = compressed ? inflateZlib(compressed) : nil;
    } else {
        // iTXt：压缩标志、压缩方法、语言标签\0、翻译后的关键字\0、正文（UTF-8）
        if (pos + 2 > data.length) {
            return;
        }
        const BOOL isCompressed = ((const uint8_t *)data.bytes)[pos] == 1;
        pos = offsetAfterNul(data, pos + 2);
        pos = pos == NSNotFound ? pos : offsetAfterNul(data, pos);
        if (pos == NSNotFound) {
            return;
        }
        encoding = NSUTF8StringEncoding;
        body = subdataFrom(data, pos);
        if (isCompressed) {
            body = inflateZlib(body);
        }
    }
    if (!body) {
        return;
    }

    if ([keyword isEqualToString:@"XML:com.adobe.xmp"]) {
        addXmp(result, body);
        return;
    }
    NSString *text = [[NSString alloc] initWithData:body encoding:encoding];
    if (text) {
        addComment(result, [NSString stringWithFormat:@"%@: %@", keyword, text]);
    }
}

static NSArray<IOMetadataBlock *> *segmentsFromSource(NSData *source, BOOL includeICC) {
    NSMutableArray<IOMetadataBlock *> *result = [NSMutableArray new];
    const uint8_t *bytes = source.bytes;

    if (source.length > 3 && bytes[0] == 0xFF && bytes[1] == 0xD8) {
        for (IOMetadataBlock *segment in readJpegSegments(source, NO, NULL)) {
            const BOOL isIcc = segment.marker == 0xE2 && hasPrefix(segment.data, kIccHeader, sizeof(kIccHeader));
            // MPF 记录的是文件尾附加图的偏移，重编码后已失效
            const BOOL isMpf = segment.marker == 0xE2 && hasPrefix(segment.data, kMpfHeader, sizeof(kMpfHeader));
            // Adobe 段（EE）描述的是编码器自己的颜色变换，必须以产物为准
            if (segment.marker == 0xEE || isMpf || (isIcc && !includeICC)) {
                continue;
            }
            [result addObject:segment];
        }
    } else if (hasPrefix(source, kPngSignature, sizeof(kPngSignature))) {
        for (IOMetadataBlock *chunk in readPngChunks(source)) {
            if ([chunk.type isEqualToString:@"eXIf"]) {
                addExif(result, chunk.data);
            } else if ([chunk.type isEqualToString:@"iCCP"] && includeICC) {
                const NSUInteger pos = offsetAfterNul(chunk.data, 0);
                NSData *compressed = pos == NSNotFound ? nil : subdataFrom(chunk.data, pos + 1);
                NSData *icc = compressed ? inflateZlib(compressed) : nil;
                if (icc) {
                    addIcc(result, icc);
                }
            } else if ([@[ @"tEXt", @"zTXt", @"iTXt" ] containsObject:chunk.type]) {
                addPngText(result, chunk);
            }
        }
    } else if (source.length > 12 && hasPrefix(source, "RIFF", 4) && memcmp(bytes + 8, "WEBP", 4) == 0) {
        NSUInteger pos = 12;
        while (pos + 8 <= source.length) {
            const uint8_t *p = bytes + pos;
            const NSUInteger size = p[4] | ((NSUInteger)p[5] << 8) | ((NSUInteger)p[6] << 16) | ((NSUInteger)p[7] << 24);
            if (pos + 8 + size > source.length) {
                break;
            }
            NSRange range = NSMakeRange(pos + 8, size);
            if (memcmp(p, "EXIF", 4) == 0) {
                addExif(result, [source subdataWithRange:range]);
            } else if (memcmp(p, "XMP ", 4) == 0) {
                addXmp(result, [source subdataWithRange:range]);
            } else if (memcmp(p, "ICCP", 4) == 0 && includeICC) {
                addIcc(result, [source subdataWithRange:range]);
            }
            pos += 8 + size + (size & 1);
        }
    }
    return result;
}

#pragma mark - 合并

static NSData *mergeIntoJpeg(NSData *source, NSData *jpeg, BOOL includeICC) {
    const uint8_t *bytes = jpeg.bytes;
    if (jpeg.length < 4 || bytes[0] != 0xFF || bytes[1] != 0xD8) {
        return nil;
    }
    NSArray<IOMetadataBlock *> *transferred = segmentsFromSource(source, includeICC);
    if (!transferred.count) {
        return jpeg;
    }

    NSMutableSet *kinds = [NSMutableSet new];
    for (IOMetadataBlock *segment in transferred) {
        [kinds addObject:[segment kind]];
    }
    NSUInteger bodyStart = 0;
    NSMutableArray<IOMetadataBlock *> *merged = [transferred mutableCopy];
    for (IOMetadataBlock *segment in readJpegSegments(jpeg, YES, &bodyStart)) {
        if (![kinds containsObject:[segment kind]]) {
            [merged addObject:segment];
        }
    }

    NSMutableData *out = [NSMutableData dataWithBytes:bytes length:2];
    // JFIF 必须紧跟 SOI；其余保持「原图在前、编码器自带在后」
    for (int pass = 0; pass < 2; pass++) {
        for (IOMetadataBlock *segment in merged) {
            if ((segment.marker == 0xE0) != (pass == 0)) {
                continue;
            }
            const NSUInteger size = segment.data.length + 2;
            const uint8_t header[4] = {0xFF, segment.marker, (uint8_t)(size >> 8), (uint8_t)size};
            [out appendBytes:header length:4];
            [out appendData:segment.data];
        }
    }
    [out appendBytes:bytes + bodyStart length:jpeg.length - bodyStart];
    return out;
}

/// 只搬与像素数据无关的块：PNG 规范用第 4 个字母小写标记「改动像素后仍可安全复制」。
/// 色彩类块不在其中——pngquant 已把像素转成 sRGB 并自行写入对应标记。
static BOOL isPortableChunk(NSString *type) {
    const unichar first = [type characterAtIndex:0], last = [type characterAtIndex:3];
    return [type isEqualToString:@"tIME"] || (first >= 'a' && first <= 'z' && last >= 'a' && last <= 'z');
}

static NSData *mergeIntoPng(NSData *source, NSData *png) {
    NSArray<IOMetadataBlock *> *target = readPngChunks(png);
    if (![target.firstObject.type isEqualToString:@"IHDR"]) {
        return nil;
    }

    NSMutableArray<IOMetadataBlock *> *toInsert = [NSMutableArray new];
    NSMutableSet<NSString *> *replaceTypes = [NSMutableSet new];
    for (IOMetadataBlock *chunk in readPngChunks(source)) {
        if (!isPortableChunk(chunk.type)) {
            continue;
        }
        BOOL isText = [@[ @"tEXt", @"zTXt", @"iTXt" ] containsObject:chunk.type];
        NSMutableArray<IOMetadataBlock *> *existing = [NSMutableArray new];
        for (IOMetadataBlock *candidate in target) {
            if ([candidate.type isEqualToString:chunk.type]) {
                [existing addObject:candidate];
            }
        }
        if (isText) {
            BOOL same = NO;
            for (IOMetadataBlock *candidate in existing) {
                if ([candidate.data isEqualToData:chunk.data]) { same = YES; break; }
            }
            if (!same) [toInsert addObject:chunk];
            continue;
        }
        if (existing.count == 1 && [existing.firstObject.data isEqualToData:chunk.data]) {
            continue; // 已经一致
        }
        if (existing.count > 0) {
            [replaceTypes addObject:chunk.type];
        }
        [toInsert addObject:chunk];
    }
    if (!toInsert.count && !replaceTypes.count) {
        return png;
    }

    NSMutableData *out = [[png subdataWithRange:NSMakeRange(0, sizeof(kPngSignature))] mutableCopy];
    const uint8_t *bytes = png.bytes;
    NSUInteger pos = sizeof(kPngSignature);
    while (pos + 12 <= png.length) {
        NSUInteger length = readBE32(bytes + pos);
        NSString *type = [[NSString alloc] initWithBytes:bytes + pos + 4 length:4 encoding:NSISOLatin1StringEncoding];
        if ([type isEqualToString:@"IHDR"]) {
            [out appendBytes:bytes + pos length:12 + length];
            pos += 12 + length;
            for (IOMetadataBlock *chunk in toInsert) {
                NSMutableData *body = [[chunk.type dataUsingEncoding:NSISOLatin1StringEncoding] mutableCopy];
                [body appendData:chunk.data];
                appendBE32(out, (uint32_t)chunk.data.length);
                [out appendData:body];
                appendBE32(out, crc32Of(body));
            }
            continue;
        }
        if (![replaceTypes containsObject:type]) {
            [out appendBytes:bytes + pos length:12 + length];
        }
        pos += 12 + length;
    }
    return out;
}

@implementation ImageMetadata

+ (BOOL)copyFromURL:(NSURL *)source to:(NSURL *)target merge:(NSData * (^)(NSData *sourceData, NSData *targetData))merge {
    NSError *error = nil;
    NSData *sourceData = [NSData dataWithContentsOfURL:source options:NSDataReadingMappedIfSafe error:&error];
    // target 会被改写，不能用内存映射读取
    NSData *targetData = sourceData ? [NSData dataWithContentsOfURL:target options:0 error:&error] : nil;
    NSData *merged = targetData ? merge(sourceData, targetData) : nil;
    if (!merged) {
        IOWarn("Can't copy metadata from %@ to %@: %@", source.path, target.path, error);
        return NO;
    }
    if (merged != targetData && ![merged writeToURL:target options:0 error:&error]) {
        IOWarn("Can't write metadata to %@: %@", target.path, error);
        return NO;
    }
    // NSURL 会缓存文件大小，不清掉的话调用方拿到的是改写前的值
    [target removeAllCachedResourceValues];
    return YES;
}

+ (BOOL)copyFromURL:(NSURL *)source toJPEG:(NSURL *)jpeg includeICC:(BOOL)includeICC {
    return [self copyFromURL:source to:jpeg merge:^NSData *(NSData *sourceData, NSData *targetData) {
        return mergeIntoJpeg(sourceData, targetData, includeICC);
    }];
}

+ (BOOL)copyFromURL:(NSURL *)source toPNG:(NSURL *)png {
    return [self copyFromURL:source to:png merge:^NSData *(NSData *sourceData, NSData *targetData) {
        return mergeIntoPng(sourceData, targetData);
    }];
}

@end
