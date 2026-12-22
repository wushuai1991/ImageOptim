using System.Windows;
using System.Windows.Threading;

namespace ImageOptim;

public partial class App : Application
{
    protected override void OnStartup(StartupEventArgs e)
    {
        // 清理过期的回退备份（超过 7 天），避免备份目录无限增长
        BackupStore.Default.CleanupExpired();
        base.OnStartup(e);
        InstallCrashHandlers();
    }

    /// <summary>
    /// 兜底异常处理。
    /// 之前没有任何全局处理，UI 线程上一旦有未捕获异常（例如集合发了 WPF 不支持的
    /// 多元素 Add 通知），表现就是窗口直接消失、既没有提示也没有日志，完全无法排查。
    /// 现在统一记日志并弹一次可读的错误提示，同时把异常标记为已处理，避免整个应用退出。
    /// </summary>
    private void InstallCrashHandlers()
    {
        DispatcherUnhandledException += (_, args) =>
        {
            Log.Warn($"未处理的 UI 异常: {args.Exception}");

            // 弹窗本身也可能失败（例如启动早期没有窗口），失败就只留日志
            try
            {
                MessageBox.Show(
                    $"操作失败：{args.Exception.Message}\n\n详细信息已写入：\n{Log.LogFilePath}",
                    "ImageOptim",
                    MessageBoxButton.OK,
                    MessageBoxImage.Error);
            }
            catch
            {
                // 忽略：错误提示失败不应再制造新的异常
            }

            args.Handled = true;
        };

        // 后台线程/线程池的未捕获异常无法阻止进程退出，至少留下现场
        AppDomain.CurrentDomain.UnhandledException += (_, args) =>
            Log.Warn($"未处理的非 UI 异常: {args.ExceptionObject}");

        TaskScheduler.UnobservedTaskException += (_, args) =>
        {
            Log.Warn($"未观察的任务异常: {args.Exception}");
            args.SetObserved();
        };
    }
}
