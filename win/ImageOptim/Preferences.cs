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

    private const int CurrentSettingsVersion = 1;

    /// <summary>设置文件的版本；旧文件没有该字段，读出来是 0。</summary>
    public int SettingsVersion { get; set; }

    // 有损压缩总开关（默认开启）。关闭后只会使用无损工具，格式转换也不执行
    public bool LossyEnabled { get; set; } = true;
    public int JpegOptimMaxQuality { get; set; } = 80;
    public int PngMinQuality { get; set; } = 80;
    public int GifQuality { get; set; } = 80;

    // 像素尺寸缩放（有损预处理；仅 LossyEnabled 时生效）。默认按比例 80%，不放大
    public bool ResizeEnabled { get; set; } = false;
    [JsonConverter(typeof(JsonStringEnumConverter))]
    public ResizeMode ResizeMode { get; set; } = ResizeMode.Percent;
    public int ResizePercent { get; set; } = 80;
    public int ResizeLongEdge { get; set; } = 1920;
    public int ResizeWidth { get; set; } = 1920;
    public int ResizeHeight { get; set; } = 1920;
    public bool ResizeNoUpscale { get; set; } = true;
    /// <summary>采样算法：Mitchell（默认）/ CatmullRom / Linear / Nearest。</summary>
    public string ResizeFilter { get; set; } = "Mitchell";
    /// <summary>缩放后 JPEG 编码质量；0 表示沿用 JpegOptimMaxQuality。</summary>
    public int ResizeQuality { get; set; } = 0;

    // 各工具开关
    public bool AdvPngEnabled { get; set; } = true;
    public int AdvPngLevel { get; set; } = 4;

    /// <summary>JPEG 工具选择模式：Windows 默认仅使用 jpegli。</summary>
    [JsonConverter(typeof(JsonStringEnumConverter))]
    public JpegToolMode JpegToolMode { get; set; } = JpegToolMode.Jpegli;

    public bool JpegliEnabled { get; set; } = true;
    public bool JpegOptimEnabled { get; set; } = true;
    /// <summary>剥离 JPEG 元信息（EXIF、拍摄方向、色彩配置等），默认保留。</summary>
    public bool JpegTranStripAll { get; set; } = false;
    public bool JpegTranEnabled { get; set; } = true;
    public bool OptiPngEnabled { get; set; } = true;
    public bool PngCrush2Enabled { get; set; } = false;
    public bool PngOutEnabled { get; set; } = true;
    /// <summary>剥离 PNG 元信息，默认保留。</summary>
    public bool PngOutRemoveChunks { get; set; } = false;
    public bool ZopfliEnabled { get; set; } = true;
    public bool GifsicleEnabled { get; set; } = true;
    // svgo 是 macOS 专有工具：上游从未提供 Windows 单文件 exe（release 资产只有
    // svgo.browser.js，需 Node 运行），因此 Windows 侧整体移除（偏好项、Worker、下载段），
    // SVG 侧由 svgcleaner 覆盖。契约里该条目带 "platforms": ["macos"]。
    public bool SvgcleanerEnabled { get; set; } = true;
    public bool GuetzliEnabled { get; set; } = false;

    // 文件保存选项
    public bool PreservePermissions { get; set; } = true;
    public bool PreserveDates { get; set; } = true;
    public bool RemoveOriginal { get; set; } = true;

    // 格式转换（PNG/BMP/WebP → JPEG）：输出另存同名 .jpg，质量复用 JpegOptimMaxQuality
    // 默认开启转换、移除原文件，并输出到原目录下的 jpg-tran 子目录
    public bool ConvertToJpegEnabled { get; set; } = true;
    /// <summary>转换后是否删除原文件（默认删除）。</summary>
    public bool ConvertToJpegRemoveOriginal { get; set; } = true;
    /// <summary>转换结果是否写入原目录下的 jpg-tran 子目录（默认写入）。</summary>
    public bool ConvertToJpegOutputDir { get; set; } = true;

    // 并发与进程选项
    // RunConcurrentFiles 同时是"并发文件数"和"全局外部进程预算"：
    //   * 单文件时，该文件的多个工具可以并行，最多同时跑这么多进程（能吃满多核）；
    //   * 多文件时，所有文件共享这份额度，进程总数上限与旧实现一致，不会因为
    //     按 CPU 逻辑核心数（如 32 核）并发而同时启动几十个外部进程拖垮系统。
    public int RunConcurrentFiles { get; set; } = Math.Min(4, Environment.ProcessorCount);
    public int RunConcurrentDirscans { get; set; } = Math.Max(1, (int)Math.Ceiling(Environment.ProcessorCount / 3.9));
    public bool RunLowPriority { get; set; } = false;
    public bool BounceDock { get; set; } = true;

    // 窗口选项
    public bool WindowTopmost { get; set; } = false;
    /// <summary>暗色模式（深色界面，默认关闭即浅色）。</summary>
    public bool DarkMode { get; set; } = false;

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
                {
                    prefs.Migrate();
                    return prefs;
                }
            }
        }
        catch (Exception ex)
        {
            // 读取失败会静默回退到默认值，用户看到的是"设置全丢了"，必须留痕
            Log.Warn($"读取设置失败 {PrefsPath}: {ex.Message}");
        }
        return new Preferences { SettingsVersion = CurrentSettingsVersion };
    }

    /// <summary>
    /// 版本 0 → 1：旧版默认剥离元信息并把默认值写进了设置文件，且界面上没有对应开关，
    /// 所以文件里的 true 不代表用户的选择，统一改为保留。
    /// </summary>
    internal void Migrate()
    {
        if (SettingsVersion < 1)
        {
            JpegTranStripAll = false;
            PngOutRemoveChunks = false;
        }
        SettingsVersion = CurrentSettingsVersion;
    }

    public void Save()
    {
        var tempPath = PrefsPath + ".tmp";
        try
        {
            Directory.CreateDirectory(PrefsDir);
            var json = JsonSerializer.Serialize(this, JsonOpts);
            File.WriteAllText(tempPath, json);
            // 临时文件 + 原子替换：直接覆盖写下半截崩溃/断电会把 prefs.json 留成截断 JSON
            File.Move(tempPath, PrefsPath, overwrite: true);
        }
        catch (Exception ex)
        {
            Log.Warn($"保存设置失败 {PrefsPath}: {ex.Message}");
            try
            {
                if (File.Exists(tempPath))
                    File.Delete(tempPath);
            }
            catch (Exception cleanupEx)
            {
                Log.Info($"清理设置临时文件失败 {tempPath}: {cleanupEx.Message}");
            }
        }
    }

    /// <summary>供偏好设置对话框编辑的副本：点「取消」时丢弃，不污染运行中的设置对象。</summary>
    public Preferences Clone() => (Preferences)MemberwiseClone();

    /// <summary>把对话框确认后的副本写回原对象（属性较多，集中维护避免遗漏）。</summary>
    public void CopyFrom(Preferences other)
    {
        SettingsVersion = other.SettingsVersion;
        LossyEnabled = other.LossyEnabled;
        JpegOptimMaxQuality = other.JpegOptimMaxQuality;
        PngMinQuality = other.PngMinQuality;
        GifQuality = other.GifQuality;
        ResizeEnabled = other.ResizeEnabled;
        ResizeMode = other.ResizeMode;
        ResizePercent = other.ResizePercent;
        ResizeLongEdge = other.ResizeLongEdge;
        ResizeWidth = other.ResizeWidth;
        ResizeHeight = other.ResizeHeight;
        ResizeNoUpscale = other.ResizeNoUpscale;
        ResizeFilter = other.ResizeFilter;
        ResizeQuality = other.ResizeQuality;
        AdvPngEnabled = other.AdvPngEnabled;
        AdvPngLevel = other.AdvPngLevel;
        JpegToolMode = other.JpegToolMode;
        JpegliEnabled = other.JpegliEnabled;
        JpegOptimEnabled = other.JpegOptimEnabled;
        JpegTranStripAll = other.JpegTranStripAll;
        JpegTranEnabled = other.JpegTranEnabled;
        OptiPngEnabled = other.OptiPngEnabled;
        PngCrush2Enabled = other.PngCrush2Enabled;
        PngOutEnabled = other.PngOutEnabled;
        PngOutRemoveChunks = other.PngOutRemoveChunks;
        ZopfliEnabled = other.ZopfliEnabled;
        GifsicleEnabled = other.GifsicleEnabled;
        SvgcleanerEnabled = other.SvgcleanerEnabled;
        GuetzliEnabled = other.GuetzliEnabled;
        PreservePermissions = other.PreservePermissions;
        PreserveDates = other.PreserveDates;
        RemoveOriginal = other.RemoveOriginal;
        ConvertToJpegEnabled = other.ConvertToJpegEnabled;
        ConvertToJpegRemoveOriginal = other.ConvertToJpegRemoveOriginal;
        ConvertToJpegOutputDir = other.ConvertToJpegOutputDir;
        RunConcurrentFiles = other.RunConcurrentFiles;
        RunConcurrentDirscans = other.RunConcurrentDirscans;
        RunLowPriority = other.RunLowPriority;
        BounceDock = other.BounceDock;
        WindowTopmost = other.WindowTopmost;
        DarkMode = other.DarkMode;
        AddFilesThreshold = other.AddFilesThreshold;
        JpegTranStripAllSetByGuetzli = other.JpegTranStripAllSetByGuetzli;
    }

    /// <summary>根据启用工具计算支持的文件扩展名列表。</summary>
    public HashSet<string> EnabledExtensions()
    {
        var result = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        // 开启格式转换后：BMP/WebP 可处理；PNG 即使无损工具全关也应允许加入（转 JPEG 就是它的"优化"）
        // 转 JPEG 是有损操作，关闭有损压缩时不执行
        bool convertToJpeg = ConvertToJpegEnabled && LossyEnabled;
        if (convertToJpeg) { result.Add("bmp"); result.Add("webp"); }
        if (IsPngEnabled() || convertToJpeg) { result.Add("png"); }
        // JPEG 支持：非 Best 模式下总是启用；Best 模式下需至少一个 JPEG 工具开关为 true
        if (JpegToolMode != JpegToolMode.Best ||
            JpegliEnabled || JpegOptimEnabled || JpegTranEnabled || GuetzliEnabled)
        {
            result.Add("jpg"); result.Add("jpeg");
        }
        if (GifsicleEnabled) { result.Add("gif"); }
        if (SvgcleanerEnabled) { result.Add("svg"); }
        return result;
    }

    public bool IsPngEnabled() =>
        PngCrush2Enabled || PngOutEnabled || OptiPngEnabled || AdvPngEnabled || ZopfliEnabled;
}
