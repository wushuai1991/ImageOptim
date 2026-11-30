using System.IO;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace ImageOptim;

/// <summary>
/// JPEG 工具选择模式。
/// - <see cref="Best"/>：混合最优，所有启用的 JPEG 工具都跑，取体积最小的结果（默认）。
/// - 其余枚举值：只运行指定的单一工具。
/// </summary>
public enum JpegToolMode
{
    Best = 0,
    Jpegli = 1,
    MozJpeg = 2,
    JpegOptim = 3,
    Guetzli = 4,
}

/// <summary>
/// 应用偏好设置，对应 macOS 原版的 <c>NSUserDefaults</c> + <c>defaults.plist</c>。
/// 使用 JSON 文件持久化到用户配置目录，支持默认值注册与读写。
/// </summary>
public sealed class Preferences
{
    private static readonly string PrefsDir = System.IO.Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.ApplicationData), "ImageOptim");
    private static readonly string PrefsPath = System.IO.Path.Combine(PrefsDir, "prefs.json");

    // 有损压缩总开关
    public bool LossyEnabled { get; set; }
    public int JpegOptimMaxQuality { get; set; } = 80;
    public int PngMinQuality { get; set; } = 80;
    public int GifQuality { get; set; } = 80;

    // 各工具开关
    public bool AdvPngEnabled { get; set; } = true;
    public int AdvPngLevel { get; set; } = 4;

    /// <summary>JPEG 工具选择模式：Best=混合最优（默认），或指定单一工具。</summary>
    [JsonConverter(typeof(JsonStringEnumConverter))]
    public JpegToolMode JpegToolMode { get; set; } = JpegToolMode.Best;

    public bool JpegliEnabled { get; set; } = true;
    public bool JpegOptimEnabled { get; set; } = true;
    public bool JpegTranStripAll { get; set; } = true;
    public bool JpegTranEnabled { get; set; } = true;
    public bool OptiPngEnabled { get; set; } = true;
    public bool PngCrush2Enabled { get; set; } = false;
    public bool PngOutEnabled { get; set; } = true;
    public bool PngOutRemoveChunks { get; set; } = true;
    public bool ZopfliEnabled { get; set; } = true;
    public bool GifsicleEnabled { get; set; } = true;
    // svgo 上游从未提供 Windows 单文件 exe（release 资产只有 svgo.browser.js，需 Node 运行），
    // 下载源已 404 且在 download-tools.ps1 里标为 Unavailable。默认关掉，避免新用户
    // 默认就开着一个永远启动不起来的工具（SVG 侧由 svgcleaner 覆盖）。
    // 契约（shared/toolchain.json）里的 svgo 条目保留，macOS 端仍在使用。
    public bool SvgoEnabled { get; set; } = false;
    public bool SvgcleanerEnabled { get; set; } = true;
    public bool GuetzliEnabled { get; set; } = false;

    // 文件保存选项
    public bool PreservePermissions { get; set; } = true;
    public bool PreserveDates { get; set; } = true;
    public bool RemoveOriginal { get; set; } = true;

    /// <summary>
    /// 剔除原文件时把原文件移入回收站（默认开），而不是直接覆盖。
    /// 关掉则沿用旧行为：用 MoveFileEx 原子覆盖原文件（保留原 ACL/创建时间，但原内容不可恢复）。
    /// 只对"需要删除用户文件"的两处生效：覆盖原文件、格式转换后删除原文件。
    /// </summary>
    public bool RemoveOriginalToRecycleBin { get; set; } = true;

    // 格式转换（PNG/BMP → JPEG）：输出另存同名 .jpg，质量复用 JpegOptimMaxQuality
    public bool ConvertToJpegEnabled { get; set; }
    /// <summary>转换后是否删除原文件（默认保留）。</summary>
    public bool ConvertToJpegRemoveOriginal { get; set; }
    /// <summary>转换结果是否写入原目录下的 jpg-tran 子目录（默认写原目录）。</summary>
    public bool ConvertToJpegOutputDir { get; set; }

    // 并发与进程选项
    // RunConcurrentFiles 同时是"并发文件数"和"全局外部进程预算"：
    //   * 单文件时，该文件的多个工具可以并行，最多同时跑这么多进程（能吃满多核）；
    //   * 多文件时，所有文件共享这份额度，进程总数上限与旧实现一致，不会因为
    //     按 CPU 逻辑核心数（如 32 核）并发而同时启动几十个外部进程拖垮系统。
    public int RunConcurrentFiles { get; set; } = Math.Min(4, Environment.ProcessorCount);
    public int RunConcurrentDirscans { get; set; } = Math.Max(1, (int)Math.Ceiling(Environment.ProcessorCount / 3.9));
    public int RunConcurrentFileops { get; set; } = 2;
    public bool RunLowPriority { get; set; } = false;
    public bool BounceDock { get; set; } = true;

    // 窗口选项
    public bool WindowTopmost { get; set; } = false;

    // 交互提醒
    public int AddFilesThreshold { get; set; } = 2000;

    // 仅用于 Guetzli 联动状态（不持久化也行，但保持一致）
    [JsonIgnore]
    public bool JpegTranStripAllSetByGuetzli { get; set; }

    private static readonly JsonSerializerOptions JsonOpts = new()
    {
        WriteIndented = true,
        ReadCommentHandling = JsonCommentHandling.Skip,
        AllowTrailingCommas = true,
    };

    public static Preferences Load()
    {
        try
        {
            if (File.Exists(PrefsPath))
            {
                var json = File.ReadAllText(PrefsPath);
                var prefs = JsonSerializer.Deserialize<Preferences>(json, JsonOpts);
                if (prefs != null)
                    return prefs;
            }
        }
        catch (Exception ex)
        {
            // 读取失败会静默回退到默认值，用户看到的是"设置全丢了"，必须留痕
            Log.Warn($"读取设置失败 {PrefsPath}: {ex.Message}");
        }
        return new Preferences();
    }

    public void Save()
    {
        try
        {
            Directory.CreateDirectory(PrefsDir);
            var json = JsonSerializer.Serialize(this, JsonOpts);
            File.WriteAllText(PrefsPath, json);
        }
        catch (Exception ex)
        {
            Log.Warn($"保存设置失败 {PrefsPath}: {ex.Message}");
        }
    }

    /// <summary>根据启用工具计算支持的文件扩展名列表。</summary>
    public HashSet<string> EnabledExtensions()
    {
        var result = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        // 开启格式转换后：BMP/WebP 可处理；PNG 即使无损工具全关也应允许加入（转 JPEG 就是它的"优化"）
        if (ConvertToJpegEnabled) { result.Add("bmp"); result.Add("webp"); }
        if (IsPngEnabled() || ConvertToJpegEnabled) { result.Add("png"); }
        // JPEG 支持：非 Best 模式下总是启用；Best 模式下需至少一个 JPEG 工具开关为 true
        if (JpegToolMode != JpegToolMode.Best ||
            JpegliEnabled || JpegOptimEnabled || JpegTranEnabled || GuetzliEnabled)
        {
            result.Add("jpg"); result.Add("jpeg");
        }
        if (GifsicleEnabled) { result.Add("gif"); }
        if (SvgoEnabled || SvgcleanerEnabled) { result.Add("svg"); }
        return result;
    }

    public bool IsPngEnabled() =>
        PngCrush2Enabled || PngOutEnabled || OptiPngEnabled || AdvPngEnabled || ZopfliEnabled;
}
