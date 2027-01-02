using System.Buffers.Binary;
using System.IO;
using System.IO.Compression;
using System.Text;

namespace ImageOptim;

/// <summary>
/// 把原图的元信息补回到「会丢元信息」的工具产物里。
/// cjpegli / guetzli / pngquant / WIC 编码都不保留 EXIF、XMP 等信息，也没有相应开关，
/// 只能在字节层面从原图搬运。与 macOS 的 <c>ImageMetadata.m</c> 对应，规则需保持一致。
/// </summary>
internal static class ImageMetadata
{
    private const int MaxSegmentPayload = 65533;

    private static readonly byte[] PngSignature = { 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A };
    private static readonly byte[] ExifHeader = Encoding.ASCII.GetBytes("Exif\0\0");
    private static readonly byte[] XmpHeader = Encoding.ASCII.GetBytes("http://ns.adobe.com/xap/1.0/\0");
    private static readonly byte[] IccHeader = Encoding.ASCII.GetBytes("ICC_PROFILE\0");
    private static readonly byte[] MpfHeader = Encoding.ASCII.GetBytes("MPF\0");
    private const string XmpKeyword = "XML:com.adobe.xmp";

    private readonly record struct Segment(byte Marker, byte[] Data)
    {
        /// <summary>同类段的标识：marker + 首个 NUL 之前的签名（COM 没有签名）。</summary>
        public string Kind
        {
            get
            {
                if (Marker == 0xFE)
                    return "FE";
                int end = Array.IndexOf(Data, (byte)0, 0, Math.Min(Data.Length, 40));
                return $"{Marker:X2}:{Encoding.Latin1.GetString(Data, 0, Math.Max(0, end))}";
            }
        }
    }

    private readonly record struct Chunk(string Type, byte[] Data);

    // ---------------------------------------------------------------- 入口

    /// <summary>
    /// 把 <paramref name="sourcePath"/>（JPEG / PNG / WebP）的元信息写进 JPEG 产物。
    /// </summary>
    /// <param name="includeIcc">产物像素仍处于原图色彩空间时为 true；已转成 sRGB 时必须为 false，否则会偏色。</param>
    public static void CopyToJpeg(string sourcePath, string jpegPath, bool includeIcc)
    {
        var jpeg = File.ReadAllBytes(jpegPath);
        var merged = MergeIntoJpeg(File.ReadAllBytes(sourcePath), jpeg, includeIcc);
        if (!ReferenceEquals(merged, jpeg))
            File.WriteAllBytes(jpegPath, merged);
    }

    /// <summary>把原 PNG 的元信息写进 pngquant / pngcrush 产物。</summary>
    public static void CopyToPng(string sourcePath, string pngPath)
    {
        TryCopyToPng(sourcePath, pngPath);
    }

    /// <summary>同上；读写失败返回 false，调用方不应采纳产物。</summary>
    public static bool TryCopyToPng(string sourcePath, string pngPath)
    {
        try
        {
            var png = File.ReadAllBytes(pngPath);
            var merged = MergeIntoPng(File.ReadAllBytes(sourcePath), png);
            if (!ReferenceEquals(merged, png))
                File.WriteAllBytes(pngPath, merged);
            return true;
        }
        catch (Exception ex)
        {
            Log.Warn($"补充 {pngPath} 的元信息失败: {ex.Message}");
            return false;
        }
    }

    // ---------------------------------------------------------------- JPEG

    internal static byte[] MergeIntoJpeg(byte[] source, byte[] jpeg, bool includeIcc)
    {
        var transferred = ReadSourceSegments(source, includeIcc);
        if (transferred.Count == 0 || !TryReadJpegSegments(jpeg, out var existing, out int bodyStart))
            return jpeg;

        var kinds = transferred.Select(s => s.Kind).ToHashSet(StringComparer.Ordinal);
        // JFIF 必须紧跟 SOI；其余保持「原图在前、编码器自带在后」。OrderBy 是稳定排序。
        var merged = transferred
            .Concat(existing.Where(s => !kinds.Contains(s.Kind)))
            .OrderBy(s => s.Marker == 0xE0 ? 0 : 1);

        using var ms = new MemoryStream(jpeg.Length + transferred.Sum(s => s.Data.Length + 4));
        ms.Write(jpeg, 0, 2);
        foreach (var s in merged)
        {
            ms.WriteByte(0xFF);
            ms.WriteByte(s.Marker);
            ms.WriteByte((byte)((s.Data.Length + 2) >> 8));
            ms.WriteByte((byte)(s.Data.Length + 2));
            ms.Write(s.Data);
        }
        ms.Write(jpeg, bodyStart, jpeg.Length - bodyStart);
        return ms.ToArray();
    }

    /// <summary>读取文件头部连续的 APPn / COM 段；bodyStart 指向第一个其它标记。</summary>
    private static bool TryReadJpegSegments(byte[] data, out List<Segment> segments, out int bodyStart)
    {
        segments = new List<Segment>();
        bodyStart = 2;
        if (data.Length < 4 || data[0] != 0xFF || data[1] != 0xD8)
            return false;

        int pos = 2;
        while (pos + 4 <= data.Length && data[pos] == 0xFF)
        {
            byte marker = data[pos + 1];
            if (marker == 0xFF) // 填充字节
            {
                pos++;
                continue;
            }
            if (marker != 0xFE && (marker < 0xE0 || marker > 0xEF))
                break;
            int length = (data[pos + 2] << 8) | data[pos + 3];
            if (length < 2 || pos + 2 + length > data.Length)
                return false;
            segments.Add(new Segment(marker, data[(pos + 4)..(pos + 2 + length)]));
            pos += 2 + length;
        }
        bodyStart = pos;
        return true;
    }

    /// <summary>原 JPEG 的元信息段可能夹在量化表等标记之间，因此一直扫描到 SOS。</summary>
    private static List<Segment> ReadAllJpegMetadata(byte[] data)
    {
        var result = new List<Segment>();
        int pos = 2;
        while (pos + 4 <= data.Length && data[pos] == 0xFF)
        {
            byte marker = data[pos + 1];
            if (marker == 0xFF)
            {
                pos++;
                continue;
            }
            if (marker is 0xDA or 0xD9)
                break;
            int length = (data[pos + 2] << 8) | data[pos + 3];
            if (length < 2 || pos + 2 + length > data.Length)
                break;
            if (marker == 0xFE || (marker >= 0xE0 && marker <= 0xEF))
                result.Add(new Segment(marker, data[(pos + 4)..(pos + 2 + length)]));
            pos += 2 + length;
        }
        return result;
    }

    private static List<Segment> ReadSourceSegments(byte[] source, bool includeIcc)
    {
        if (source.Length > 3 && source[0] == 0xFF && source[1] == 0xD8)
        {
            return ReadAllJpegMetadata(source).Where(s =>
                s.Marker != 0xEE && // Adobe 段描述的是编码器自己的颜色变换，必须以产物为准
                !(s.Marker == 0xE2 && StartsWith(s.Data, MpfHeader)) && // 指向文件尾附加图的偏移，重编码后已失效
                (includeIcc || !(s.Marker == 0xE2 && StartsWith(s.Data, IccHeader)))).ToList();
        }
        if (StartsWith(source, PngSignature))
            return SegmentsFromPng(source, includeIcc);
        if (source.Length > 12 && StartsWith(source, "RIFF"u8) && source.AsSpan(8, 4).SequenceEqual("WEBP"u8))
            return SegmentsFromWebP(source, includeIcc);
        return new List<Segment>();
    }

    private static List<Segment> SegmentsFromPng(byte[] source, bool includeIcc)
    {
        var result = new List<Segment>();
        foreach (var chunk in ReadPngChunks(source))
        {
            switch (chunk.Type)
            {
                case "eXIf":
                    AddExif(result, chunk.Data);
                    break;
                case "iCCP" when includeIcc:
                    int nameEnd = Array.IndexOf(chunk.Data, (byte)0);
                    if (nameEnd >= 0 && nameEnd + 2 <= chunk.Data.Length && Inflate(chunk.Data[(nameEnd + 2)..]) is { } icc)
                        AddIcc(result, icc);
                    break;
                case "tEXt":
                case "zTXt":
                case "iTXt":
                    if (ReadPngText(chunk) is not { } text)
                        break;
                    if (text.Keyword == XmpKeyword)
                        AddXmp(result, Encoding.UTF8.GetBytes(text.Value));
                    else
                        AddComment(result, $"{text.Keyword}: {text.Value}");
                    break;
            }
        }
        return result;
    }

    private static List<Segment> SegmentsFromWebP(byte[] source, bool includeIcc)
    {
        var result = new List<Segment>();
        long pos = 12;
        while (pos + 8 <= source.Length)
        {
            var type = Encoding.ASCII.GetString(source, (int)pos, 4);
            long size = BinaryPrimitives.ReadUInt32LittleEndian(source.AsSpan((int)pos + 4));
            if (pos + 8 + size > source.Length)
                break;
            var data = source.AsSpan((int)pos + 8, (int)size);
            if (type == "EXIF")
                AddExif(result, data.ToArray());
            else if (type == "XMP ")
                AddXmp(result, data.ToArray());
            else if (type == "ICCP" && includeIcc)
                AddIcc(result, data.ToArray());
            pos += 8 + size + (size & 1);
        }
        return result;
    }

    private static void AddExif(List<Segment> result, byte[] exif)
        => AddPrefixed(result, ExifHeader, StartsWith(exif, ExifHeader) ? exif[ExifHeader.Length..] : exif, "EXIF");

    private static void AddXmp(List<Segment> result, byte[] xmp) => AddPrefixed(result, XmpHeader, xmp, "XMP");

    private static void AddPrefixed(List<Segment> result, byte[] header, byte[] payload, string what)
    {
        if (payload.Length == 0)
            return;
        if (header.Length + payload.Length > MaxSegmentPayload)
        {
            Log.Warn($"{what} 有 {payload.Length} 字节，超过 JPEG 单段上限，无法写入");
            return;
        }
        result.Add(new Segment(0xE1, header.Concat(payload).ToArray()));
    }

    private static void AddIcc(List<Segment> result, byte[] icc)
    {
        // 产物是 RGB JPEG：灰度 / CMYK 配置套上去是非法组合
        if (icc.Length < 128 || !icc.AsSpan(16, 4).SequenceEqual("RGB "u8))
            return;
        int max = MaxSegmentPayload - IccHeader.Length - 2;
        int count = (icc.Length + max - 1) / max;
        if (count > 255)
            return;
        for (int i = 0; i < count; i++)
        {
            var part = icc.AsSpan(i * max, Math.Min(max, icc.Length - i * max)).ToArray();
            result.Add(new Segment(0xE2, IccHeader.Concat(new[] { (byte)(i + 1), (byte)count }).Concat(part).ToArray()));
        }
    }

    private static void AddComment(List<Segment> result, string text)
    {
        var bytes = Encoding.UTF8.GetBytes(text);
        for (int i = 0; i < bytes.Length; i += MaxSegmentPayload)
            result.Add(new Segment(0xFE, bytes[i..Math.Min(bytes.Length, i + MaxSegmentPayload)]));
    }

    // ---------------------------------------------------------------- PNG

    internal static byte[] MergeIntoPng(byte[] source, byte[] png)
    {
        var target = ReadPngChunks(png);
        if (target.Count == 0 || target[0].Type != "IHDR")
            return png;

        // 非文本的可安全复制块：源与产物不一致时以源为准（产物可能是编码器重写过的 eXIf 等）
        var sourceChunks = ReadPngChunks(source).Where(c => IsPortableChunk(c.Type)).ToList();
        var targetByType = target.GroupBy(c => c.Type).ToDictionary(g => g.Key, g => g.ToList(), StringComparer.Ordinal);

        var toInsert = new List<Chunk>();
        var replaceTypes = new HashSet<string>(StringComparer.Ordinal);
        foreach (var chunk in sourceChunks)
        {
            if (IsTextChunk(chunk.Type))
            {
                if (!target.Any(t => t.Type == chunk.Type && t.Data.AsSpan().SequenceEqual(chunk.Data)))
                    toInsert.Add(chunk);
                continue;
            }
            if (targetByType.TryGetValue(chunk.Type, out var existing))
            {
                if (existing.Count == 1 && existing[0].Data.AsSpan().SequenceEqual(chunk.Data))
                    continue; // 已经一致
                replaceTypes.Add(chunk.Type);
            }
            toInsert.Add(chunk);
        }
        if (toInsert.Count == 0 && replaceTypes.Count == 0)
            return png;

        using var ms = new MemoryStream(png.Length + toInsert.Sum(c => c.Data.Length + 12));
        ms.Write(png, 0, 8);
        long pos = 8;
        while (pos + 12 <= png.Length)
        {
            int length = (int)BinaryPrimitives.ReadUInt32BigEndian(png.AsSpan((int)pos));
            var type = Encoding.Latin1.GetString(png, (int)pos + 4, 4);
            if (type == "IHDR")
            {
                ms.Write(png, (int)pos, 12 + length);
                pos += 12 + length;
                foreach (var chunk in toInsert)
                    WritePngChunk(ms, chunk);
                continue;
            }
            if (!replaceTypes.Contains(type))
                ms.Write(png, (int)pos, 12 + length);
            pos += 12 + length;
        }
        return ms.ToArray();
    }

    /// <summary>
    /// 只搬与像素数据无关的块：PNG 规范用第 4 个字母小写标记「改动像素后仍可安全复制」。
    /// 色彩类块不在其中——pngquant 已把像素转成 sRGB 并自行写入对应标记。
    /// </summary>
    private static bool IsPortableChunk(string type)
        => type == "tIME" || (char.IsAsciiLetterLower(type[0]) && char.IsAsciiLetterLower(type[3]));

    private static bool IsTextChunk(string type) => type is "tEXt" or "zTXt" or "iTXt";

    private static List<Chunk> ReadPngChunks(byte[] data)
    {
        var result = new List<Chunk>();
        if (!StartsWith(data, PngSignature))
            return result;
        long pos = 8;
        while (pos + 12 <= data.Length)
        {
            long length = BinaryPrimitives.ReadUInt32BigEndian(data.AsSpan((int)pos));
            if (pos + 12 + length > data.Length)
                break;
            var type = Encoding.Latin1.GetString(data, (int)pos + 4, 4);
            // 像素数据占绝大部分体积，这里用不到，不复制
            result.Add(new Chunk(type, type is "IDAT" or "fdAT"
                ? Array.Empty<byte>()
                : data.AsSpan((int)pos + 8, (int)length).ToArray()));
            pos += 12 + length;
        }
        return result;
    }

    private static (string Keyword, string Value)? ReadPngText(Chunk chunk)
    {
        var data = chunk.Data;
        int keyEnd = Array.IndexOf(data, (byte)0);
        if (keyEnd < 0)
            return null;
        var keyword = Encoding.Latin1.GetString(data, 0, keyEnd);
        int pos = keyEnd + 1;

        if (chunk.Type == "tEXt")
            return (keyword, Encoding.Latin1.GetString(data, pos, data.Length - pos));

        if (chunk.Type == "zTXt")
        {
            if (pos + 1 > data.Length || Inflate(data[(pos + 1)..]) is not { } raw)
                return null;
            return (keyword, Encoding.Latin1.GetString(raw));
        }

        // iTXt：压缩标志、压缩方法、语言标签\0、翻译后的关键字\0、正文（UTF-8）
        if (pos + 2 > data.Length)
            return null;
        bool compressed = data[pos] == 1;
        int languageEnd = Array.IndexOf(data, (byte)0, pos + 2);
        int translatedEnd = languageEnd < 0 ? -1 : Array.IndexOf(data, (byte)0, languageEnd + 1);
        if (translatedEnd < 0)
            return null;
        byte[]? body = data[(translatedEnd + 1)..];
        if (compressed)
            body = Inflate(body);
        return body == null ? null : (keyword, Encoding.UTF8.GetString(body));
    }

    private static byte[]? Inflate(byte[] zlib)
    {
        try
        {
            using var input = new ZLibStream(new MemoryStream(zlib), CompressionMode.Decompress);
            using var output = new MemoryStream();
            input.CopyTo(output);
            return output.ToArray();
        }
        catch (InvalidDataException ex)
        {
            Log.Warn($"元信息解压失败: {ex.Message}");
            return null;
        }
    }

    private static void WritePngChunk(Stream stream, Chunk chunk)
    {
        var body = Encoding.Latin1.GetBytes(chunk.Type).Concat(chunk.Data).ToArray();
        Span<byte> number = stackalloc byte[4];
        BinaryPrimitives.WriteUInt32BigEndian(number, (uint)chunk.Data.Length);
        stream.Write(number);
        stream.Write(body);
        BinaryPrimitives.WriteUInt32BigEndian(number, Crc32(body));
        stream.Write(number);
    }

    private static uint Crc32(byte[] data)
    {
        uint crc = 0xFFFFFFFF;
        foreach (var b in data)
        {
            crc ^= b;
            for (int i = 0; i < 8; i++)
                crc = (crc >> 1) ^ (0xEDB88320 & (uint)-(int)(crc & 1));
        }
        return ~crc;
    }

    private static bool StartsWith(byte[] data, ReadOnlySpan<byte> prefix)
        => data.AsSpan().StartsWith(prefix);
}
