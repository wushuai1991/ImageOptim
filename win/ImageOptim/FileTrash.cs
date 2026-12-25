using System.IO;
using Microsoft.VisualBasic.FileIO;
using VBFileSystem = Microsoft.VisualBasic.FileIO.FileSystem;

namespace ImageOptim;

/// <summary>
/// 删除用户文件的统一出口。
/// "压缩后剔除原文件"是破坏性操作，始终优先移入回收站让用户能撤销。
/// 回收站不可用时（网络驱动器、非 NTFS、组策略禁用）不退回永久删除，而是返回 false，
/// 由调用方走"保留原内容"的安全路径（原子覆盖或保留原文件）。
/// </summary>
internal static class FileTrash
{
    /// <summary>
    /// 尝试把文件移入回收站。返回 true 表示文件已离开原路径；
    /// 返回 false 表示未移入（文件仍在原位或已不存在），不会执行永久删除。
    /// </summary>
    public static bool TryRecycle(string path)
    {
        if (!File.Exists(path))
            return true;

        try
        {
            // OnlyErrorDialogs：只在真出错时打扰用户，正常情况不弹进度条
            VBFileSystem.DeleteFile(path, UIOption.OnlyErrorDialogs, RecycleOption.SendToRecycleBin);
        }
        catch (Exception ex)
        {
            Log.Warn($"移入回收站失败，原文件保留 {path}: {ex.Message}");
            return false;
        }

        if (File.Exists(path))
        {
            Log.Warn($"移入回收站后文件仍在原位 {path}");
            return false;
        }
        return true;
    }
}
