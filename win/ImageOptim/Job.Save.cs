using System.IO;
using System.Security.AccessControl;

namespace ImageOptim;

// Job 的拆分之一：保存与落盘（结果保存、格式转换输出、原子替换、时间戳、输出目录）。
// 这是全项目最"碰用户数据"的一段，拆分时保持逐行搬移、零逻辑改动。
public sealed partial class Job
{
    private void SaveResultAndUpdateStatus(byte[] settingsHash, string? precomputedFileHash)
    {
        // 保存和缓存写入涉及磁盘 IO，不应持锁执行；分为「锁内判断+置位」与「锁外 IO」两阶段。
        bool needSave;
        string? tempToCleanup = null;
        lock (_lock)
        {
            // 格式转换即使体积变大也要保存（换格式本身是目的）
            needSave = IsOptimizedLocked() || IsConversionLocked() || _forcedOutput;
            if (!needSave)
            {
                // 未产生更小结果：如果 _wipInput 是临时文件，需清理
                if (_wipInput != null && _initialInput != null &&
                    !string.Equals(_wipInput.Path, _initialInput.Path, StringComparison.OrdinalIgnoreCase))
                {
                    tempToCleanup = _wipInput.Path;
                }
                _wipInput = null;
                _isDone = true;
                _workers.Clear();
            }
        }

        if (needSave)
        {
            bool saved = SaveResultLocked();

            bool wasConversion;
            lock (_lock)
            {
                _isDone = true;
                _workers.Clear();
                wasConversion = _savedOutput != null && _initialInput != null &&
                                _savedOutput.Type != _initialInput.Type;
            }

            if (saved)
            {
                SetStatus("ok", 7, $"已用 {_bestToolName} 成功优化");
                // 转换成功也记入缓存，否则重复运行会不断生成 "xxx 2.jpg"
                if (wasConversion)
                    _cache.MarkUnoptimizable(precomputedFileHash ?? ResultsCache.ComputeHash(settingsHash, FilePath));
            }
            else
            {
                SetError("优化后的文件无法保存");
            }
        }
        else
        {
            if (tempToCleanup != null)
                TryDelete(tempToCleanup);

            SetStatus("noopt", 5, "文件无法进一步优化");

            bool shouldCache;
            lock (_lock) { shouldCache = !_stopping && !_isFailed; }
            if (shouldCache)
            {
                var fileHash = precomputedFileHash ?? ResultsCache.ComputeHash(settingsHash, FilePath);
                _cache.MarkUnoptimizable(fileHash);
            }
        }
    }

    /// <summary>
    /// 获取（或创建）源目录下的输出文件夹，用于「不剔除原文件」模式。
    /// 同一源目录共享同一个输出文件夹，已存在则直接复用（同名文件覆盖）。
    /// </summary>
    private static string GetOutputDirectory(string sourceDir)
    {
        lock (_outputDirLock)
        {
            if (_outputDirCache.TryGetValue(sourceDir, out var cached) && Directory.Exists(cached))
                return cached;

            // 固定复用同名输出目录。旧实现发现 ImageOptim 已存在就新建 ImageOptim_1/_2/…，
            // 每运行一次就多一个目录，且静态缓存跨会话不失效。
            string candidate = System.IO.Path.Combine(sourceDir, "ImageOptim");
            if (!Directory.Exists(candidate))
                Directory.CreateDirectory(candidate);

            _outputDirCache[sourceDir] = candidate;
            return candidate;
        }
    }

    /// <summary>
    /// 用 <paramref name="source"/> 的内容原子替换 <paramref name="destination"/>。
    /// 同卷时 <see cref="File.Move(string, string, bool)"/> 走 MoveFileEx(MOVEFILE_REPLACE_EXISTING)，
    /// 是元数据级原子操作，不会出现"复制到一半崩溃导致原图被截断"的窗口。
    /// </summary>
    internal static void ReplaceFile(string source, string destination)
    {
        try
        {
            File.Move(source, destination, overwrite: true);
            return;
        }
        catch (Exception ex) when (ex is IOException || ex is UnauthorizedAccessException)
        {
            // 兜底：极端情况下（如跨卷、目标被占用）退化为"先落到目标目录再替换"
            Log.Info($"原子替换失败，回退为同目录中转后替换: {ex.Message}");
        }

        // 兜底路径同样不能直接 File.Copy 覆盖目标：写一半失败会截断用户原图，
        // 正是 OPT-03 要消灭的窗口。中转文件必须落在目标所在目录（同卷才能原子 Move）。
        var staging = destination + ".imageoptim.tmp";
        try
        {
            File.Copy(source, staging, overwrite: true);
            File.Move(staging, destination, overwrite: true);
        }
        catch
        {
            TryDelete(staging);
            throw;
        }

        TryDelete(source);
    }

    /// <summary>用临时优化结果替换原文件（原子替换），并保留回退备份。</summary>
    private bool SaveResultLocked()
    {
        ImageFile? fileToSave;
        ImageFile? original;
        bool removeOriginal;
        bool preserveDates;
        bool preservePermissions;
        lock (_lock)
        {
            fileToSave = _wipInput;
            original = _unoptimizedInput;
        }
        removeOriginal = _prefs.RemoveOriginal;
        preserveDates = _prefs.PreserveDates;
        preservePermissions = _prefs.PreservePermissions;

        if (fileToSave == null || original == null)
            return false;

        // 产物类型与原图不同 → 一次格式转换（PNG/BMP → JPEG），必须另存新文件
        if (fileToSave.Type != original.Type)
            return SaveConvertedFile(fileToSave);

        string tempToCleanup = fileToSave.Path;
        string? backupPath = null;
        bool originalRemoved = false;
        try
        {
            var dir = System.IO.Path.GetDirectoryName(FilePath)!;

            if (!removeOriginal)
            {
                // 不剔除原文件：保存到新文件夹，文件名保持不变，原文件不动（无需备份/回退）
                var outputDir = GetOutputDirectory(dir);
                var outputPath = System.IO.Path.Combine(outputDir, System.IO.Path.GetFileName(FilePath));
                ReplaceFile(fileToSave.Path, outputPath);

                lock (_lock)
                {
                    _savedOutput = new ImageFile(outputPath, fileToSave.ByteSize, fileToSave.Type);
                    _wipInput = null;
                }
                return true;
            }

            // 剔除原文件：先用原文件生成回退备份，再优先尝试移入回收站

            // 备份原文件到应用私有目录（不再往用户图片目录里丢 .bak）
            backupPath = BackupStore.Default.NewBackupPath(FilePath);
            File.Copy(FilePath, backupPath, overwrite: false);
            lock (_lock)
            {
                if (_revertFile == null)
                    _revertFile = new ImageFile(backupPath, original.ByteSize, original.Type);
            }

            // 时间戳必须在动原文件之前采集：走回收站时原文件被删除，顶上来的新文件创建时间是"现在"
            var creation = File.GetCreationTime(FilePath);
            var modified = File.GetLastWriteTime(FilePath);

            // 权限（DACL）同样要在动原文件之前读取：回收站/覆盖后新文件不会继承原文件 ACL
            FileSecurity? originalAcl = null;
            if (preservePermissions)
            {
                try
                {
                    originalAcl = new FileInfo(FilePath).GetAccessControl(AccessControlSections.Access);
                }
                catch (Exception ex)
                {
                    Log.Warn($"读取原文件权限失败 {FilePath}: {ex.Message}");
                }
            }

            // 两条落盘路径：
            //   a) 优先回收站：原文件移入回收站，再把优化结果搬到原路径。
            //      误操作可从回收站还原；代价是新文件重新继承目录 ACL，只读等属性也不保留（时间戳仍按设置恢复）。
            //   b) 兜底覆盖：回收站不可用（网络盘/非 NTFS/组策略禁用）时不永久删除原文件，
            //      改为 MoveFileEx 原子替换，保留原文件 ACL 与创建时间，原内容仍可从私有备份恢复。
            originalRemoved = FileTrash.TryRecycle(FilePath);

            if (!originalRemoved)
            {
                // 原文件还在：清掉只读属性才能覆盖
                try
                {
                    var attrs = File.GetAttributes(FilePath);
                    if ((attrs & FileAttributes.ReadOnly) == FileAttributes.ReadOnly)
                        File.SetAttributes(FilePath, attrs & ~FileAttributes.ReadOnly);
                }
                catch (Exception ex)
                {
                    // 清只读失败通常紧跟着替换失败，记下来便于定位"保存失败"的真实原因
                    Log.Warn($"清除只读属性失败 {FilePath}: {ex.Message}");
                }
            }

            // 用优化结果原子替换原文件
            ReplaceFile(fileToSave.Path, FilePath);

            if (preserveDates)
            {
                try
                {
                    File.SetCreationTime(FilePath, creation);
                    File.SetLastWriteTime(FilePath, modified);
                }
                catch (Exception ex)
                {
                    Log.Warn($"恢复时间戳失败 {FilePath}: {ex.Message}");
                }
            }

            if (originalAcl != null)
            {
                try
                {
                    new FileInfo(FilePath).SetAccessControl(originalAcl);
                }
                catch (Exception ex)
                {
                    Log.Warn($"恢复文件权限失败 {FilePath}: {ex.Message}");
                }
            }

            lock (_lock)
            {
                _savedOutput = new ImageFile(FilePath, fileToSave.ByteSize, fileToSave.Type);
                _wipInput = null;
            }
            return true;
        }
        catch (Exception ex)
        {
            Log.Warn($"保存失败: {FilePath}: {ex.Message}");

            // 原文件已经进了回收站、优化结果却没搬过来：从备份还原，避免原路径上"文件凭空消失"
            if (originalRemoved && backupPath != null && !File.Exists(FilePath))
            {
                try
                {
                    File.Copy(backupPath, FilePath, overwrite: true);
                    Log.Info($"保存失败后已从备份还原原文件: {FilePath}");
                }
                catch (Exception restoreEx)
                {
                    Log.Warn($"从备份还原原文件失败 {FilePath}: {restoreEx.Message}");
                }
            }
            return false;
        }
        finally
        {
            // 保存链路结束后，若临时文件仍存在（说明它不是原始输入），清理掉
            if (original != null &&
                !string.Equals(tempToCleanup, original.Path, StringComparison.OrdinalIgnoreCase) &&
                !string.Equals(tempToCleanup, FilePath, StringComparison.OrdinalIgnoreCase))
            {
                TryDelete(tempToCleanup);
            }
        }
    }

    /// <summary>
    /// 格式转换（PNG/BMP → JPEG）的落盘：写入新的 .jpg 文件，原文件按设置保留或删除。
    /// 与 macOS 的 <c>saveConvertedFile:</c> 语义一致。
    /// </summary>
    private bool SaveConvertedFile(ImageFile converted)
    {
        string? reservedTarget = null;
        try
        {
            var dir = System.IO.Path.GetDirectoryName(FilePath)!;
            if (_prefs.ConvertToJpegOutputDir)
            {
                dir = System.IO.Path.Combine(dir, "jpg-tran");
                Directory.CreateDirectory(dir);
            }

            // 先在目标目录原子占位（CreateNew），避免多个并发转换任务
            // 同时选中同一个 “name.jpg” 后互相覆盖。
            reservedTarget = ReserveUniqueJpegPath(dir, System.IO.Path.GetFileNameWithoutExtension(FilePath));
            if (reservedTarget == null)
            {
                Log.Warn($"找不到可用的 .jpg 文件名 {FilePath} in {dir}");
                return false;
            }
            ReplaceFile(converted.Path, reservedTarget);
            var targetPath = reservedTarget;
            reservedTarget = null; // 已落盘成功，不再由失败清理逻辑删除

            if (_prefs.ConvertToJpegRemoveOriginal)
            {
                // 与"剔除原文件"一样优先移入回收站；回收站不可用时保留原文件，不做永久删除
                if (!FileTrash.TryRecycle(FilePath))
                    Log.Warn($"转换后未能将原文件移入回收站，已保留原文件 {FilePath}");
            }

            lock (_lock)
            {
                _savedOutput = new ImageFile(targetPath, converted.ByteSize, FileType.Jpeg);
                _wipInput = null;
            }
            return true;
        }
        catch (Exception ex)
        {
            if (reservedTarget != null)
                TryDelete(reservedTarget);
            Log.Warn($"转换文件保存失败: {FilePath}: {ex.Message}");
            return false;
        }
        finally
        {
            // 保存成功时文件已被移走；失败时清掉残留
            if (File.Exists(converted.Path))
                TryDelete(converted.Path);
        }
    }

    /// <summary>
    /// 在目标目录原子占用一个不重名的 .jpg 文件名：优先 “原名.jpg”，
    /// 已存在（文件或目录）时追加 “ 2”、“ 3”…。用 CreateNew 占位保证多任务并发安全，
    /// 调用方落盘成功后会把临时产物覆盖到占位文件上；失败时需删除占位文件。
    /// </summary>
    internal static string? ReserveUniqueJpegPath(string dir, string baseName)
    {
        const int maxAttempts = 100000;
        for (int i = 1; i < maxAttempts; i++)
        {
            var candidate = System.IO.Path.Combine(dir, i == 1 ? baseName + ".jpg" : $"{baseName} {i}.jpg");
            if (File.Exists(candidate) || Directory.Exists(candidate))
                continue;
            try
            {
                using (new FileStream(candidate, FileMode.CreateNew, FileAccess.Write, FileShare.None))
                {
                }
                return candidate;
            }
            catch (IOException)
            {
                // 并发下刚被别的任务占用，继续试下一个序号
            }
            catch (UnauthorizedAccessException)
            {
                if (File.Exists(candidate) || Directory.Exists(candidate))
                    continue;
                return null;
            }
        }
        return null;
    }
}
