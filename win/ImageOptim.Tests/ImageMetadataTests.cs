using System.Buffers.Binary;
using System.IO.Compression;
using System.Text;

namespace ImageOptim.Tests;

/// <summary>元信息搬运是字节层面的操作：写坏一个长度或 CRC 就会产出打不开的图片。</summary>
public sealed class ImageMetadataTests
{
    private static readonly byte[] ExifBody = { (byte)'M', (byte)'M', 0, 42, 0, 0, 0, 8, 0, 1, 1, 0x12, 0, 3, 0, 0, 0, 1, 0, 6, 0, 0, 0, 0, 0, 0 };
    private static readonly byte[] Scan = { 0xFF, 0xDB, 0, 3, 7, 0xFF, 0xDA, 0, 2, 1, 2, 3, 0xFF, 0xD9 };

    private static byte[] Ascii(string s) => Encoding.Latin1.GetBytes(s);
    private static byte[] Join(params byte[][] parts) => parts.SelectMany(p => p).ToArray();

    private static byte[] Segment(byte marker, byte[] data)
        => Join(new byte[] { 0xFF, marker, (byte)((data.Length + 2) >> 8), (byte)(data.Length + 2) }, data);

    private static byte[] Jpeg(params byte[][] segments) => Join(new byte[] { 0xFF, 0xD8 }, Join(segments), Scan);

    private static byte[] Icc(string colorSpace, int size = 200)
    {
        var icc = new byte[size];
        Ascii(colorSpace).CopyTo(icc, 16);
        return icc;
    }

    private static List<(byte Marker, string Text)> Segments(byte[] jpeg)
    {
        var result = new List<(byte, string)>();
        int pos = 2;
        while (jpeg[pos + 1] != 0xDA)
        {
            Assert.Equal(0xFF, jpeg[pos]);
            int length = (jpeg[pos + 2] << 8) | jpeg[pos + 3];
            result.Add((jpeg[pos + 1], Encoding.Latin1.GetString(jpeg, pos + 4, length - 2)));
            pos += 2 + length;
        }
        return result;
    }

    private static byte[] Chunk(string type, byte[] data)
    {
        var length = new byte[4];
        BinaryPrimitives.WriteUInt32BigEndian(length, (uint)data.Length);
        return Join(length, Ascii(type), data, new byte[4]);
    }

    private static byte[] Png(params byte[][] chunks) => Join(
        new byte[] { 0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A },
        Chunk("IHDR", new byte[13]), Join(chunks), Chunk("IDAT", new byte[] { 1, 2, 3 }), Chunk("IEND", Array.Empty<byte>()));

    private static byte[] Zlib(byte[] data)
    {
        using var ms = new MemoryStream();
        using (var z = new ZLibStream(ms, CompressionMode.Compress, leaveOpen: true))
            z.Write(data);
        return ms.ToArray();
    }

    [Fact]
    public void Jpeg_RestoresAllMetadata_AndKeepsScanUntouched()
    {
        var source = Jpeg(
            Segment(0xE0, Ascii("JFIF\0source")),
            Segment(0xE1, Join(Ascii("Exif\0\0"), ExifBody)),
            Segment(0xE1, Ascii("http://ns.adobe.com/xap/1.0/\0<x/>")),
            Segment(0xE2, Ascii("ICC_PROFILE\0\u0001\u0001profile")),
            Segment(0xE2, Ascii("MPF\0offsets")),
            Segment(0xED, Ascii("Photoshop 3.0\0iptc")),
            Segment(0xEE, Ascii("Adobe-source")),
            Segment(0xFE, Ascii("comment")));
        var output = Jpeg(
            Segment(0xE0, Ascii("JFIF\0encoder")),
            Segment(0xE2, Ascii("ICC_PROFILE\0\u0001\u0001rewritten")),
            Segment(0xEE, Ascii("Adobe-encoder")));

        var merged = ImageMetadata.MergeIntoJpeg(source, output, includeIcc: true);
        var texts = Segments(merged).Select(s => s.Text).ToList();

        Assert.Equal("JFIF\0source", texts[0]);
        Assert.Contains(texts, t => t.StartsWith("Exif\0\0MM"));
        Assert.Contains(texts, t => t.EndsWith("<x/>"));
        Assert.Contains("ICC_PROFILE\0\u0001\u0001profile", texts);
        Assert.Contains("Photoshop 3.0\0iptc", texts);
        Assert.Contains("comment", texts);
        Assert.Contains("Adobe-encoder", texts);
        Assert.DoesNotContain(texts, t => t.StartsWith("MPF") || t.Contains("rewritten") || t == "Adobe-source" || t.Contains("JFIF\0encoder"));
        Assert.Equal(Scan, merged[^Scan.Length..]);
    }

    [Fact]
    public void Jpeg_ConvertedToSrgb_DoesNotReceiveOriginalProfile()
    {
        var source = Jpeg(Segment(0xE2, Ascii("ICC_PROFILE\0\u0001\u0001p3")), Segment(0xFE, Ascii("comment")));

        var texts = Segments(ImageMetadata.MergeIntoJpeg(source, Jpeg(), includeIcc: false)).Select(s => s.Text);

        Assert.Contains("comment", texts);
        Assert.DoesNotContain(texts, t => t.StartsWith("ICC_PROFILE"));
    }

    [Fact]
    public void PngToJpeg_CarriesExifXmpIccAndText()
    {
        var source = Png(
            Chunk("iCCP", Join(Ascii("P3\0\0"), Zlib(Icc("RGB ", 70000)))),
            Chunk("eXIf", ExifBody),
            Chunk("tEXt", Ascii("Copyright\0me")),
            Chunk("zTXt", Join(Ascii("Comment\0\0"), Zlib(Ascii("packed")))),
            Chunk("iTXt", Ascii("XML:com.adobe.xmp\0\0\0\0\0<x/>")));

        var segments = Segments(ImageMetadata.MergeIntoJpeg(source, Jpeg(Segment(0xE0, Ascii("JFIF\0x"))), includeIcc: true));

        Assert.Equal(0xE0, segments[0].Marker);
        Assert.Contains(((byte)0xE1, "Exif\0\0" + Encoding.Latin1.GetString(ExifBody)), segments);
        Assert.Contains(((byte)0xE1, "http://ns.adobe.com/xap/1.0/\0<x/>"), segments);
        Assert.Contains(((byte)0xFE, "Copyright: me"), segments);
        Assert.Contains(((byte)0xFE, "Comment: packed"), segments);
        Assert.Equal(2, segments.Count(s => s.Marker == 0xE2));
        Assert.Equal(70000, segments.Where(s => s.Marker == 0xE2).Sum(s => s.Text.Length - 14));
    }

    [Fact]
    public void PngToJpeg_SkipsGrayProfile()
    {
        var source = Png(Chunk("iCCP", Join(Ascii("g\0\0"), Zlib(Icc("GRAY")))), Chunk("tEXt", Ascii("a\0b")));

        Assert.DoesNotContain(Segments(ImageMetadata.MergeIntoJpeg(source, Jpeg(), includeIcc: true)), s => s.Marker == 0xE2);
    }

    [Fact]
    public void WebPToJpeg_CarriesExifXmpAndIcc()
    {
        static byte[] Riff(string type, byte[] data)
        {
            var size = new byte[4];
            BinaryPrimitives.WriteUInt32LittleEndian(size, (uint)data.Length);
            return Join(Ascii(type), size, data, new byte[data.Length & 1]);
        }
        var body = Join(Ascii("WEBP"), Riff("ICCP", Icc("RGB ")), Riff("VP8 ", new byte[3]), Riff("EXIF", ExifBody), Riff("XMP ", Ascii("<x/>")));
        var source = Riff("RIFF", body);

        var segments = Segments(ImageMetadata.MergeIntoJpeg(source, Jpeg(), includeIcc: true));

        Assert.Equal(new byte[] { 0xE2, 0xE1, 0xE1, 0xDB }, segments.Select(s => s.Marker));
    }

    [Fact]
    public void Png_RestoresMissingChunks_WithoutTouchingColorChunks()
    {
        var source = Png(
            Chunk("iCCP", Ascii("P3")), Chunk("bKGD", new byte[] { 1 }), Chunk("pHYs", Ascii("source")),
            Chunk("eXIf", ExifBody), Chunk("tEXt", Ascii("a\0b")), Chunk("acTL", new byte[8]));
        var output = Png(Chunk("sRGB", new byte[] { 0 }), Chunk("pHYs", Ascii("output")));

        var merged = ImageMetadata.MergeIntoPng(source, output);

        var types = new List<string>();
        for (int pos = 8; pos < merged.Length;)
        {
            int length = BinaryPrimitives.ReadInt32BigEndian(merged.AsSpan(pos));
            types.Add(Encoding.Latin1.GetString(merged, pos + 4, 4));
            pos += 12 + length;
        }
        Assert.Equal(new[] { "IHDR", "pHYs", "eXIf", "tEXt", "sRGB", "IDAT", "IEND" }, types);
        Assert.Same(merged, ImageMetadata.MergeIntoPng(source, merged));
    }

    [Fact]
    public void Png_ReplacesStaleChunkFromEncoder()
    {
        var source = Png(Chunk("eXIf", ExifBody));
        var output = Png(Chunk("eXIf", new byte[] { 0xFF, 0xD8, 0x00 }));

        var merged = ImageMetadata.MergeIntoPng(source, output);

        var chunks = new List<(string Type, byte[] Data)>();
        for (int pos = 8; pos < merged.Length;)
        {
            int length = BinaryPrimitives.ReadInt32BigEndian(merged.AsSpan(pos));
            chunks.Add((Encoding.Latin1.GetString(merged, pos + 4, 4), merged[(pos + 8)..(pos + 8 + length)]));
            pos += 12 + length;
        }
        Assert.Single(chunks, c => c.Type == "eXIf");
        Assert.Equal(ExifBody, chunks.Single(c => c.Type == "eXIf").Data);
    }

    [Fact]
    public void TruncatedInput_IsIgnored()
    {
        var output = Jpeg();
        Assert.Same(output, ImageMetadata.MergeIntoJpeg(new byte[] { 0xFF, 0xD8, 0xFF, 0xE1, 0xFF, 0xFF, 1 }, output, includeIcc: true));
        Assert.Same(output, ImageMetadata.MergeIntoJpeg(Array.Empty<byte>(), output, includeIcc: true));
    }
}
