using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;

namespace ImageOptim;

/// <summary>
/// 浅色 / 深色主题切换。
/// 两套调色板分别放在 Themes/Light.xaml 与 Themes/Dark.xaml，键名一致；
/// 本类负责在应用资源里只保留当前主题的字典，并同步刷新各窗口标题栏的深色样式。
/// </summary>
public static class ThemeManager
{
    private const string LightUri = "pack://application:,,,/ImageOptim;component/Themes/Light.xaml";
    private const string DarkUri = "pack://application:,,,/ImageOptim;component/Themes/Dark.xaml";

    private static ResourceDictionary? _light;
    private static ResourceDictionary? _dark;

    /// <summary>当前是否为深色主题。</summary>
    public static bool IsDark { get; private set; }

    public static void Apply(bool dark)
    {
        var app = Application.Current;
        if (app == null)
            return;

        _light ??= new ResourceDictionary { Source = new Uri(LightUri, UriKind.Absolute) };
        _dark ??= new ResourceDictionary { Source = new Uri(DarkUri, UriKind.Absolute) };

        var target = dark ? _dark : _light;
        var merged = app.Resources.MergedDictionaries;
        // 移除另一套调色板：同键名同时存在时先加入的会遮蔽后加入的，必须保证只留一份
        for (int i = merged.Count - 1; i >= 0; i--)
        {
            var source = merged[i].Source?.OriginalString ?? string.Empty;
            bool isPalette = source.EndsWith("/Themes/Light.xaml", StringComparison.OrdinalIgnoreCase) ||
                             source.EndsWith("/Themes/Dark.xaml", StringComparison.OrdinalIgnoreCase);
            if (isPalette && !ReferenceEquals(merged[i], target))
                merged.RemoveAt(i);
        }
        if (!merged.Contains(target))
            merged.Add(target);

        IsDark = dark;

        foreach (Window window in app.Windows)
            ApplyTitleBar(window, dark);
    }

    /// <summary>让系统标题栏跟随深浅色（Win10 20H1+ / Win11）；不支持的旧系统静默忽略。</summary>
    public static void ApplyTitleBar(Window window, bool dark)
    {
        try
        {
            var handle = new WindowInteropHelper(window).Handle;
            if (handle == IntPtr.Zero)
                return;

            int value = dark ? 1 : 0;
            // DWMWA_USE_IMMERSIVE_DARK_MODE：20（Win10 2004+ / Win11），早期预览版为 19
            if (DwmSetWindowAttribute(handle, 20, ref value, sizeof(int)) != 0)
                DwmSetWindowAttribute(handle, 19, ref value, sizeof(int));
        }
        catch
        {
            // 仅影响标题栏观感，失败不必打扰用户
        }
    }

    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attribute, ref int value, int size);
}
