using System.Diagnostics;
using System.IO;

namespace ImageOptim;

/// <summary>
/// 极简日志：Debug 输出 + <c>%LOCALAPPDATA%\ImageOptim\logs\app.log</c>（超过 1MB 轮转一份）。
/// 原先大量 <c>catch { }</c> 把异常完全吞掉，用户遇到"设置没保存""缓存没生效""回退后备份还在"时
/// 无从排查；这里给所有"允许失败但需要可诊断"的分支一个统一出口。
/// 日志自身失败必须静默：它不能反过来把上层逻辑带崩。
/// </summary>
internal static class Log
{
    private static readonly object WriteLock = new();
    private static readonly string LogDir = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "ImageOptim", "logs");
    private static readonly string LogPath = Path.Combine(LogDir, "app.log");
    private static readonly string RotatedPath = LogPath + ".1";
    private const long MaxBytes = 1024 * 1024;

    public static void Warn(string message) => Write("WARN", message);

    /// <summary>日志文件路径，供崩溃提示告诉用户去哪里找详情。</summary>
    public static string LogFilePath => LogPath;

    public static void Info(string message) => Write("INFO", message);

    private static void Write(string level, string message)
    {
        Debug.WriteLine($"[{level}] {message}");

        try
        {
            lock (WriteLock)
            {
                Directory.CreateDirectory(LogDir);
                RotateIfNeeded();
                File.AppendAllText(LogPath, $"{DateTime.Now:yyyy-MM-dd HH:mm:ss.fff} [{level}] {message}{Environment.NewLine}");
            }
        }
        catch
        {
            // 日志写不出去（磁盘满、权限不足）时不做任何事，避免在错误处理路径上再抛
        }
    }

    private static void RotateIfNeeded()
    {
        var info = new FileInfo(LogPath);
        if (!info.Exists || info.Length < MaxBytes)
            return;

        if (File.Exists(RotatedPath))
            File.Delete(RotatedPath);
        File.Move(LogPath, RotatedPath);
    }
}
