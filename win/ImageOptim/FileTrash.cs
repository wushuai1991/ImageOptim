using System.IO;
using Microsoft.VisualBasic.FileIO;
using VBFileSystem = Microsoft.VisualBasic.FileIO.FileSystem;

namespace ImageOptim;

/// <summary>
/// 删除用户文件的统一出口。
/// "压缩后剔除原文件"是破坏性操作，默认走回收站让用户能撤销；
/// 回收站不可用时（网络驱动器、非 NTFS、组策略禁用）退回永久删除，并留日志。
/// </summary>
internal static class FileTrash
{
    /// <summary>
    /// 删除文件。<paramref name="toRecycleBin"/> 为 true 时优先移入回收站。
    /// 返回 true 表示文件已不在原路径（成功移入回收站、成功删除，或本来就不存在）。
    /// </summary>
    public static bool Delete(string path, bool toRecycleBin)
    {
        if (!File.Exists(path))
            return true;

        if (toRecycleBin)
        {
            try
            {
                // OnlyErrorDialogs：只在真出错时打扰用户，正常情况不弹进度条
                VBFileSystem.DeleteFile(path, UIOption.OnlyErrorDialogs, RecycleOption.SendToRecycleBin);
                if (!File.Exists(path))
                    return true;
            }
            catch (Exception ex)
            {
                Log.Warn($"移入回收站失败，改为直接删除 {path}: {ex.Message}");
            }
        }

        try
        {
            File.Delete(path);
        }
        catch (Exception ex)
        {
            Log.Warn($"删除文件失败 {path}: {ex.Message}");
        }

        return !File.Exists(path);
    }
}
