using System.Collections.ObjectModel;
using System.Diagnostics;
using System.IO;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Threading;
using Microsoft.Win32;

namespace ImageOptim;

public partial class MainWindow : Window
{
    private readonly Preferences _prefs;
    private readonly ResultsCache _cache;
    private readonly JobQueue _queue;
    private readonly FilesController _files;
    private readonly StatusBarCalculator _statusCalc = new();
    private readonly DispatcherTimer _statusTimer;

    // 状态栏只在"确实有变化"时重算，空闲时定时器不做任何遍历
    private bool _statusDirty = true;

    public ObservableCollection<JobItem> Items => _files.Items;

    public MainWindow()
    {
        InitializeComponent();

        _prefs = Preferences.Load();
        ThemeManager.Apply(_prefs.DarkMode);
        Loaded += (_, _) => ThemeManager.ApplyTitleBar(this, ThemeManager.IsDark);
        _cache = new ResultsCache();
        _queue = new JobQueue(_prefs, _cache);
        _files = new FilesController(_queue, _prefs);

        DataContext = this;
        Topmost = _prefs.WindowTopmost;

        _queue.BusyStateChanged += () => Dispatcher.BeginInvoke(UpdateStatusBar);
        _queue.QueueFinished += () => Dispatcher.BeginInvoke(OnQueueFinished);

        // 列表成员或任一条目状态变化时打脏标记（事件本身已在 UI 线程聚合）
        _files.ItemsChanged += () => _statusDirty = true;

        // 状态栏定时刷新（500ms 足够平滑）。空闲时 _statusDirty 为 false，直接跳过遍历。
        _statusTimer = new DispatcherTimer { Interval = TimeSpan.FromMilliseconds(500) };
        _statusTimer.Tick += (_, _) =>
        {
            if (!_statusDirty)
                return;
            UpdateStatusBar();
        };
        _statusTimer.Start();

        UpdateStatusBar();
    }

    private void Window_DragOver(object sender, DragEventArgs e)
    {
        e.Effects = e.Data.GetDataPresent(DataFormats.FileDrop)
            ? DragDropEffects.Copy
            : DragDropEffects.None;
        e.Handled = true;
    }

    private async void Window_Drop(object sender, DragEventArgs e)
    {
        if (e.Data.GetDataPresent(DataFormats.FileDrop))
        {
            var paths = (string[])e.Data.GetData(DataFormats.FileDrop);
            await AddPathsAsync(paths);
        }
    }

    /// <summary>拖放 / 粘贴 / 文件对话框共用的添加入口：先扫描确认，再走批量添加。</summary>
    private async Task AddPathsAsync(string[] paths)
    {
        var (proceed, preScanned) = await ConfirmAddPathsAsync(paths);
        if (!proceed)
            return;

        if (preScanned != null)
            _files.AddScannedFiles(preScanned.Files);
        else
            _files.AddPaths(paths);
    }

    /// <summary>
    /// Ctrl+V 恒为可执行。
    /// 这里故意不查剪贴板：CanExecute 会被 CommandManager 在焦点/输入/选区变化时反复 requery，
    /// 而读剪贴板是跨进程 OleGetClipboard 调用（还可能被占用而抛 COMException），
    /// 放进 CanExecute 会让整个界面的输入响应变慢。真正的判断放在 Executed 里做一次。
    /// </summary>
    private void Paste_CanExecute(object sender, CanExecuteRoutedEventArgs e)
    {
        e.CanExecute = true;
        e.Handled = true;
    }

    /// <summary>Ctrl+V：把剪贴板里复制的文件/文件夹加入列表。</summary>
    private async void Paste_Executed(object sender, ExecutedRoutedEventArgs e)
    {
        e.Handled = true;

        string[] paths;
        try
        {
            if (!Clipboard.ContainsFileDropList())
            {
                // 剪贴板里是文本/图片等其它内容，静默忽略，不打扰用户
                Log.Info("Ctrl+V 忽略：剪贴板中不是文件列表");
                return;
            }
            paths = Clipboard.GetFileDropList().Cast<string>().ToArray();
        }
        catch (Exception ex)
        {
            // 典型原因：剪贴板被其他进程占用（CLIPBRD_E_CANT_OPEN）
            Log.Warn($"读取剪贴板文件列表失败: {ex.Message}");
            return;
        }

        if (paths.Length == 0)
            return;

        await AddPathsAsync(paths);
    }

    /// <summary>
    /// 添加前的扫描与确认。
    /// 返回的 PreScanned 在"未超阈值"时非空，可直接复用来添加，
    /// 省掉正式添加时的第二遍目录枚举（旧实现是统计一遍 + 扫描一遍）。
    /// </summary>
    private async Task<(bool Proceed, JobQueue.ScanResult? PreScanned)> ConfirmAddPathsAsync(string[] paths)
    {
        int threshold = _prefs.AddFilesThreshold;

        // 扫描在后台线程执行，避免拖入大目录时在 UI 线程递归遍历导致卡顿
        JobQueue.ScanResult scan;
        try
        {
            scan = await Task.Run(() => _queue.Scan(paths, threshold));
        }
        catch (Exception ex)
        {
            Log.Warn($"添加前扫描失败，回退到异步扫描: {ex.Message}");
            return (true, null); // 不拦截添加流程，退回原有的异步扫描路径
        }

        if (scan.Files.Count > threshold)
        {
            var result = MessageBox.Show(
                this,
                $"本次将添加超过 {threshold} 个文件（已扫描到 {scan.Files.Count} 个）。是否继续？",
                "确认添加文件",
                MessageBoxButton.YesNo,
                MessageBoxImage.Warning);
            return (result == MessageBoxResult.Yes, null);
        }

        // Truncated（超上限或目录异常）时结果不完整，交给正式扫描重来
        return (true, scan.Truncated ? null : scan);
    }

    private async void BrowseFiles_Click(object sender, RoutedEventArgs e)
    {
        var dialog = new OpenFileDialog
        {
            Multiselect = true,
            Title = "选择要优化的图片",
            Filter = "图片文件|*.png;*.jpg;*.jpeg;*.gif;*.svg;*.bmp;*.webp|所有文件|*.*",
        };
        if (dialog.ShowDialog() == true)
            await AddPathsAsync(dialog.FileNames);
    }

    /// <summary>
    /// 选择文件夹加入列表（递归子目录，扫描/阈值确认与拖入文件夹完全同一条路径）。
    /// 用 .NET 8 起 WPF 自带的 OpenFolderDialog；不要用 WinForms 的 FolderBrowserDialog，
    /// 那需要额外开启 UseWindowsForms。
    /// </summary>
    private async void BrowseFolder_Click(object sender, RoutedEventArgs e)
    {
        var dialog = new OpenFolderDialog
        {
            Title = "选择要优化的图片文件夹",
            Multiselect = true,
        };
        if (dialog.ShowDialog() == true)
            await AddPathsAsync(dialog.FolderNames);
    }

    private void Stop_Click(object sender, RoutedEventArgs e)
    {
        _files.StopSelected(FileGrid.SelectedItems.Cast<JobItem>());
    }

    private void StartAgain_Click(object sender, RoutedEventArgs e)
    {
        var selected = FileGrid.SelectedItems.Cast<JobItem>().ToList();
        if (selected.Count == 0)
            selected = _files.Items.ToList();
        bool optimizedOnly = (Keyboard.Modifiers & ModifierKeys.Alt) != 0;
        _files.StartAgain(selected, optimizedOnly);
    }

    private void ClearComplete_Click(object sender, RoutedEventArgs e)
    {
        _files.ClearComplete();
    }

    private void Revert_Click(object sender, RoutedEventArgs e)
    {
        _files.RevertSelected(FileGrid.SelectedItems.Cast<JobItem>());
    }

    private void ShowPrefs_Click(object sender, RoutedEventArgs e)
    {
        var prefsWindow = new PrefsWindow(_prefs) { Owner = this };
        if (prefsWindow.ShowDialog() == true)
        {
            _prefs.CopyFrom(prefsWindow.EditedPrefs);
            _prefs.Save();
            ThemeManager.Apply(_prefs.DarkMode);
            Topmost = _prefs.WindowTopmost;
            UpdateStatusBar();
        }
    }

    /// <summary>双击行：在资源管理器中打开所在目录并选中该文件。</summary>
    private void FileRow_MouseDoubleClick(object sender, MouseButtonEventArgs e)
    {
        if (sender is not DataGridRow row || row.Item is not JobItem item)
            return;

        e.Handled = true;
        RevealInExplorer(item.FilePath);
    }

    /// <summary>
    /// 调用 explorer.exe /select 定位文件。
    /// 文件已被外部程序删除（或优化过程被中断）时退回打开所在目录，都找不到才提示。
    /// </summary>
    private void RevealInExplorer(string path)
    {
        try
        {
            if (File.Exists(path))
            {
                Process.Start(new ProcessStartInfo
                {
                    FileName = "explorer.exe",
                    // /select 必须和路径写在同一个参数里，且引号只包住路径本身：
                    // 写成 "/select,path" 整体加引号时 explorer 会丢弃该参数，直接打开"文档"。
                    Arguments = $"/select,\"{path}\"",
                    UseShellExecute = true,
                });
                return;
            }

            var dir = Path.GetDirectoryName(path);
            if (!string.IsNullOrEmpty(dir) && Directory.Exists(dir))
            {
                Process.Start(new ProcessStartInfo(dir) { UseShellExecute = true });
                return;
            }

            MessageBox.Show(this, $"文件已不存在：\n{path}", "无法定位文件",
                MessageBoxButton.OK, MessageBoxImage.Warning);
        }
        catch (Exception ex)
        {
            // 资源管理器被策略禁用、路径过长等情况不应该让应用崩溃
            Log.Warn($"在资源管理器中定位文件失败 {path}: {ex.Message}");
        }
    }

    private void UpdateStatusBar()
    {
        _statusDirty = false;
        if (StatusText != null)
            StatusText.Text = _statusCalc.Calculate(_files.GetStatusTotals(), _prefs, quitWhenDone: false);
    }

    private void OnQueueFinished()
    {
        if (_prefs.BounceDock)
        {
            // 在 Windows 下通过任务栏闪烁提示
            Activate();
        }
    }

    protected override void OnClosed(EventArgs e)
    {
        _statusTimer.Stop();
        _files.Cleanup();
        _prefs.Save();
        _cache.Flush();
        base.OnClosed(e);
    }
}
