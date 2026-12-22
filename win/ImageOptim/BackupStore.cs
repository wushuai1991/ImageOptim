using System.IO;

namespace ImageOptim;

/// <summary>
/// 回退备份仓库。备份集中存放在 %LOCALAPPDATA%\ImageOptim\Backups，
/// 不在用户图片目录里生成 ~xxx.imageoptim.bak（原实现留下的备份永不回收，
/// 每优化一个文件就在用户目录里多一个隐藏文件）。
/// 备份仅用于「回退到优化前」功能，超过保留期由启动时清理。
/// </summary>
/// <remarks>
/// 目录与保留期可注入，供测试在临时目录里验证创建/删除/过期清理，
/// 不去碰用户真实的 %LOCALAPPDATA%。生产代码统一用 <see cref="Default"/>。
/// </remarks>
public sealed class BackupStore
{
    /// <summary>默认保留期。超过后启动时自动清理。</summary>
    public static readonly TimeSpan DefaultRetention = TimeSpan.FromDays(7);

    /// <summary>生产环境使用的实例（%LOCALAPPDATA%\ImageOptim\Backups，保留 7 天）。</summary>
    public static BackupStore Default { get; } = new();

    private readonly string _backupDir;
    private readonly TimeSpan _retention;

    public BackupStore(string? backupDirectory = null, TimeSpan? retention = null)
    {
        _backupDir = backupDirectory ?? System.IO.Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "ImageOptim", "Backups");
        _retention = retention ?? DefaultRetention;
    }

    /// <summary>备份目录（诊断/测试用）。</summary>
    public string BackupDirectory => _backupDir;

    /// <summary>为指定源文件分配一个唯一备份路径，保留原扩展名（回退时按类型写入）。</summary>
    public string NewBackupPath(string sourceFilePath)
    {
        Directory.CreateDirectory(_backupDir);
        var ext = System.IO.Path.GetExtension(sourceFilePath);
        return System.IO.Path.Combine(_backupDir, $"{Guid.NewGuid():N}{ext}");
    }

    /// <summary>删除单个备份文件（回退成功后调用）。</summary>
    public void Remove(string backupPath)
    {
        try
        {
            if (File.Exists(backupPath))
                File.Delete(backupPath);
        }
        catch (Exception ex)
        {
            // 删除失败不影响回退结果，等过期清理；留痕便于排查备份目录异常增长
            Log.Warn($"删除备份失败 {backupPath}: {ex.Message}");
        }
    }

    /// <summary>清理超过保留期的历史备份，避免目录无限增长。应用启动时调用一次。</summary>
    public void CleanupExpired()
    {
        try
        {
            if (!Directory.Exists(_backupDir))
                return;

            var limit = DateTime.UtcNow - _retention;
            foreach (var file in Directory.EnumerateFiles(_backupDir))
            {
                try
                {
                    if (File.GetLastWriteTimeUtc(file) < limit)
                        File.Delete(file);
                }
                catch (Exception ex)
                {
                    // 单个文件被占用时跳过
                    Log.Info($"清理过期备份跳过 {file}: {ex.Message}");
                }
            }
        }
        catch (Exception ex)
        {
            Log.Warn($"清理过期备份失败 {_backupDir}: {ex.Message}");
        }
    }
}
