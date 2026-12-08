using System.Drawing;
using System.IO;
using System.Reflection;
using System.Windows;
using WinForms = System.Windows.Forms;

namespace SpatialPlayServer;

public static class Program
{
    private static Mutex? _singleInstanceMutex;

    [STAThread]
    public static void Main()
    {
        bool createdNew;
        _singleInstanceMutex = new Mutex(true, "SpatialPlay_TikTokLAN_SingleInstance", out createdNew);
        if (!createdNew) return;

        var app = new System.Windows.Application
        {
            ShutdownMode = ShutdownMode.OnExplicitShutdown
        };

        var core = new ServerCore();
        core.StartBackgroundServices();

        var mainWin = new MainWindow(core);
        var trayIcon = CreateTrayIcon(core, mainWin, app);

        app.Exit += (_, _) =>
        {
            trayIcon.Visible = false;
            trayIcon.Dispose();
            core.Shutdown();
        };

        app.Run();
    }

    private static Icon LoadTrayIcon()
    {
        try
        {
            var asm = Assembly.GetExecutingAssembly();
            var resName = asm.GetManifestResourceNames().FirstOrDefault(n => n.EndsWith("icon.ico", StringComparison.OrdinalIgnoreCase));
            if (resName != null)
            {
                using var s = asm.GetManifestResourceStream(resName);
                if (s != null) return new Icon(s);
            }
        }
        catch { }
        return SystemIcons.Application;
    }

    private static WinForms.NotifyIcon CreateTrayIcon(ServerCore core, MainWindow win, System.Windows.Application app)
    {
        var menu = new WinForms.ContextMenuStrip();

        var openItem = new WinForms.ToolStripMenuItem("打开 SpatialPlay 服务端控制台");
        openItem.Click += (_, _) => ShowMainWindow(win);
        menu.Items.Add(openItem);

        var addrItem = new WinForms.ToolStripMenuItem($"iPhone 地址: http://{LanDiscovery.GetPrimaryLanIp()}:{ServerCore.ServerPort}");
        addrItem.Click += (_, _) => ShowMainWindow(win);
        menu.Items.Add(addrItem);

        var rescanItem = new WinForms.ToolStripMenuItem("立即重扫本地与网盘");
        rescanItem.Click += async (_, _) =>
        {
            await Task.Run(() => core.ScanLocalVideos(forceRebuild: true));
            await core.Rclone.ScanSourcesAsync(forceRefresh: true);
        };
        menu.Items.Add(rescanItem);

        menu.Items.Add(new WinForms.ToolStripSeparator());

        var exitItem = new WinForms.ToolStripMenuItem("退出 SpatialPlay 服务端");
        exitItem.Click += (_, _) => app.Shutdown();
        menu.Items.Add(exitItem);

        var notify = new WinForms.NotifyIcon
        {
            Icon = LoadTrayIcon(),
            Text = $"SpatialPlay 服务端 (:{ServerCore.ServerPort})",
            Visible = true,
            ContextMenuStrip = menu
        };

        notify.MouseClick += (_, e) =>
        {
            if (e.Button == WinForms.MouseButtons.Left)
                ShowMainWindow(win);
        };

        return notify;
    }

    private static void ShowMainWindow(MainWindow win)
    {
        win.Dispatcher.BeginInvoke(() =>
        {
            if (!win.IsVisible) win.Show();
            if (win.WindowState == WindowState.Minimized) win.WindowState = WindowState.Normal;
            win.Activate();
            win.Topmost = true;
            win.Topmost = false;
            win.Focus();
        });
    }
}
