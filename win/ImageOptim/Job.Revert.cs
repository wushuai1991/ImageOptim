using System.IO;

namespace ImageOptim;

// Job 的拆分之一：回退到优化前（备份恢复 + 原子替换 + 时间戳）。
public sealed partial class Job
{
    public bool CanRevert { get { lock (_lock) return CanRevertLocked(); } }

    /// <summary>回退到优化前的原始文件。</summary>
    public bool Revert()
    {
        ImageFile? revertFile;
        lock (_lock)
        {
            if (!CanRevertLocked())
                return false;
            revertFile = _revertFile;
        }
        if (revertFile == null)
            return false;

        try
        {
            // 若目标是只读，先清除只读属性
            try
            {
                var attrs = File.GetAttributes(FilePath);
                if ((attrs & FileAttributes.ReadOnly) == FileAttributes.ReadOnly)
                    File.SetAttributes(FilePath, attrs & ~FileAttributes.ReadOnly);
            }
            catch (Exception ex)
            {
                Log.Warn($"回退时清除只读属性失败 {FilePath}: {ex.Message}");
            }

            ReplaceFile(revertFile.Path, FilePath);
            if (_prefs.PreserveDates)
            {
                try
                {
                    File.SetCreationTime(FilePath, File.GetCreationTime(revertFile.Path));
                    File.SetLastWriteTime(FilePath, File.GetLastWriteTime(revertFile.Path));
                }
                catch (Exception ex)
                {
                    Log.Warn($"回退时恢复时间戳失败 {FilePath}: {ex.Message}");
                }
            }

            lock (_lock)
            {
                _initialInput = new ImageFile(FilePath, revertFile.ByteSize, revertFile.Type);
                _unoptimizedInput = _initialInput;
                _wipInput = _initialInput;
                _savedOutput = null;
                _revertFile = null;
                _bestToolName = null;
                _bestTools.Clear();
                _isFailed = false; // 回退后清除失败状态，允许后续再次优化
            }

            // 备份已完成使命，清掉避免积压
            BackupStore.Default.Remove(revertFile.Path);

            SetStatus("noopt", 6, "已还原到原始文件");
            return true;
        }
        catch (Exception ex)
        {
            Log.Warn($"回退失败: {FilePath}: {ex.Message}");
            return false;
        }
    }

}
