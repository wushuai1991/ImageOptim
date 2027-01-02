using System.Windows;
using System.Windows.Controls;

namespace ImageOptim;

public partial class PrefsWindow : Window
{
    private readonly Preferences _prefs;
    private readonly bool _originalDarkMode;
    private bool _confirmed;
    private bool _ready;

    /// <summary>用户点「确定」后的编辑结果（副本）；点「取消」时该副本被丢弃。</summary>
    public Preferences EditedPrefs => _prefs;

    public PrefsWindow(Preferences prefs)
    {
        InitializeComponent();
        // 绑定到副本而不是共享对象：否则勾选框/滑块会实时改掉运行中的设置，
        // 即使点「取消」也已经生效。
        _prefs = prefs.Clone();
        _originalDarkMode = prefs.DarkMode;
        DataContext = _prefs;
        UpdateJpegToolCheckboxState();
        _ready = true;

        Loaded += (_, _) => ThemeManager.ApplyTitleBar(this, ThemeManager.IsDark);
        // 暗色模式是实时预览的；未点「确定」（点取消或直接关窗）时恢复原样
        Closed += (_, _) =>
        {
            if (!_confirmed)
                ThemeManager.Apply(_originalDarkMode);
        };
    }

    private void ChkDarkMode_Toggled(object sender, RoutedEventArgs e)
    {
        if (!_ready)
            return;
        ThemeManager.Apply(ChkDarkMode.IsChecked == true);
    }

    private void Ok_Click(object sender, RoutedEventArgs e)
    {
        // 数值文本框校验
        if (int.TryParse(TxtConcurrent.Text, out int concurrent))
            _prefs.RunConcurrentFiles = Math.Max(1, concurrent);

        if (int.TryParse(TxtAddThreshold.Text, out int threshold))
            _prefs.AddFilesThreshold = Math.Max(1, threshold);

        // 缩放的数值参数：非法输入回退默认范围，保证配置始终可用
        if (int.TryParse(TxtResizePercent.Text, out int resizePercent))
            _prefs.ResizePercent = Math.Clamp(resizePercent, 1, 1000);
        if (int.TryParse(TxtResizeLongEdge.Text, out int resizeLongEdge))
            _prefs.ResizeLongEdge = Math.Clamp(resizeLongEdge, 1, 65535);
        if (int.TryParse(TxtResizeWidth.Text, out int resizeWidth))
            _prefs.ResizeWidth = Math.Clamp(resizeWidth, 1, 65535);
        if (int.TryParse(TxtResizeHeight.Text, out int resizeHeight))
            _prefs.ResizeHeight = Math.Clamp(resizeHeight, 1, 65535);
        if (int.TryParse(TxtResizeQuality.Text, out int resizeQuality))
            _prefs.ResizeQuality = Math.Clamp(resizeQuality, 0, 100);
        if (_prefs.ResizeFilter is not ("Mitchell" or "CatmullRom" or "Linear" or "Nearest"))
            _prefs.ResizeFilter = "Mitchell";

        // Guetzli 联动：启用时提高 JPEG 质量下限
        if (_prefs.GuetzliEnabled)
        {
            if (_prefs.JpegOptimMaxQuality < 85)
                _prefs.JpegOptimMaxQuality = 85;
        }

        // 「仅使用 Guetzli」模式下，上面的联动不会触发（它只看 GuetzliEnabled 勾选框），
        // 而契约（shared/toolchain.json）要求 JpegOptimMaxQuality >= 80 才会把 Guetzli 加进工具链；
        // 质量滑块最低 30，于是会得到"空工具链"，运行时只报一句"工具都已被禁用"。
        // 这里按勾选 Guetzli 时的同一口径把质量抬到 85，并明确告诉用户改了什么。
        if (_prefs.JpegToolMode == JpegToolMode.Guetzli && _prefs.JpegOptimMaxQuality < 85)
        {
            _prefs.JpegOptimMaxQuality = 85;
            MessageBox.Show(
                this,
                "已选择「仅使用 Guetzli」。Guetzli 要求 JPEG 质量不低于 80，\n已自动把 JPEG 质量提高到 85%。",
                "JPEG 质量已调整",
                MessageBoxButton.OK,
                MessageBoxImage.Information);
        }

        _confirmed = true;
        DialogResult = true;
    }

    private void Cancel_Click(object sender, RoutedEventArgs e)
    {
        DialogResult = false;
    }

    /// <summary>模式切到"仅使用某个工具"时，四个 JPEG 勾选框置灰（它们不再参与决策）。</summary>
    private void CmbJpegMode_SelectionChanged(object sender, SelectionChangedEventArgs e)
        => UpdateJpegToolCheckboxState();

    /// <summary>
    /// 同步四个 JPEG 工具勾选框的可用状态。
    /// 契约里 jpeg 段是按 mode 分支的：单选模式下只认 mode，对应的 Enabled 布尔被完全忽略，
    /// 但界面一直可勾选，容易让人误以为"取消勾选 jpegli 就不会跑 jpegli"。
    /// 置灰只是 UI 限制，勾选值本身保留，切回混合最优后继续生效。
    /// </summary>
    private void UpdateJpegToolCheckboxState()
    {
        // SelectionChanged 可能在 InitializeComponent 期间、DataContext 绑定之前触发
        if (_prefs == null || ChkJpegli == null)
            return;

        bool enabled = _prefs.JpegToolMode == JpegToolMode.Best;
        ChkJpegli.IsEnabled = enabled;
        ChkJpegTran.IsEnabled = enabled;
        ChkJpegOptim.IsEnabled = enabled;
        ChkGuetzli.IsEnabled = enabled;
    }
}
