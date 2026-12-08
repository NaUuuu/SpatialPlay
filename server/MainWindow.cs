using System.IO;
using System.Reflection;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Imaging;
using System.Windows.Shell;
using Microsoft.Win32;
using WpfApp = System.Windows.Application;
using WpfButton = System.Windows.Controls.Button;
using WpfCheckBox = System.Windows.Controls.CheckBox;
using WpfComboBox = System.Windows.Controls.ComboBox;
using WpfOrientation = System.Windows.Controls.Orientation;
using WpfTextBox = System.Windows.Controls.TextBox;
using WpfHorizontalAlignment = System.Windows.HorizontalAlignment;
using WpfVerticalAlignment = System.Windows.VerticalAlignment;
using WpfBrushes = System.Windows.Media.Brushes;
using WpfColor = System.Windows.Media.Color;
using WpfFontFamily = System.Windows.Media.FontFamily;
using WpfImage = System.Windows.Controls.Image;

namespace SpatialPlayServer;

public sealed class MainWindow : Window
{
    private readonly ServerCore _core;
    private bool _isDark;
    private FluentTheme.ThemePalette _pal;
    private string _activePage = "overview";
    private string? _editingConfigId;

    // Cloud browser state
    private RcloneConfig? _browseConfig;
    private List<RcloneRemoteInfo> _browseRemotes = new();
    private string _browseRemote = "";
    private string _browsePath = "";
    private List<RcloneBrowseEntry> _browseEntries = new();
    private bool _suppressComboEvent;

    // Theme-bound root & dynamic panels
    private readonly Border _rootGlassBorder = new();
    private readonly Border _sidebarBorder = new();
    private readonly TextBlock _titleText = new();
    private readonly TextBlock _verText = new();
    private readonly TextBlock _themeBtnIcon = new();
    private readonly TextBlock _themeBtnLabel = new();
    private readonly TextBlock _toastText = new();
    private readonly Border _toastBanner = new();

    private readonly Dictionary<string, (WpfButton Btn, Border Indicator, TextBlock Icon, TextBlock Label)> _navItems = new();
    private readonly Dictionary<string, FrameworkElement> _pages = new();
    private readonly List<Border> _themedCards = new();
    private readonly List<Border> _themedSubCards = new();
    private readonly List<TextBlock> _primaryTexts = new();
    private readonly List<TextBlock> _secondaryTexts = new();

    // Overview controls
    private readonly TextBlock _stTotal = new();
    private readonly TextBlock _stLocal = new();
    private readonly TextBlock _stCloud = new();
    private readonly TextBlock _stWatched = new();
    private readonly TextBlock _lanAddrText = new();
    private readonly TextBlock _ffmpegBadge = new();
    private readonly TextBlock _rcloneBadge = new();

    // Local dirs controls
    private readonly WpfTextBox _localDirInput = new();
    private readonly GapStackPanel _localDirList = new() { Spacing = 8 };

    // Cloud controls
    private readonly TextBlock _rcFormTitle = new();
    private readonly WpfButton _rcCancelBtn = new();
    private readonly WpfButton _rcSaveBtn = new();
    private readonly WrapPanel _detectedConfWrap = new() { Margin = new Thickness(0, 0, 0, 6) };
    private readonly WpfTextBox _rcNameInput = new();
    private readonly WpfTextBox _rcProxyInput = new();
    private readonly WpfTextBox _rcConfInput = new();
    private readonly WpfTextBox _rcExeInput = new();
    private readonly GapStackPanel _rcConfigList = new() { Spacing = 8 };
    private readonly GapStackPanel _rcSourceList = new() { Spacing = 8 };

    // Cloud browser controls
    private readonly Border _cloudBrowserPanel = new();
    private readonly TextBlock _brwTitle = new();
    private readonly WpfComboBox _brwRemoteCombo = new();
    private readonly TextBlock _brwPathText = new();
    private readonly TextBlock _brwStatusText = new();
    private readonly GapStackPanel _brwDirList = new() { Spacing = 6 };

    // System & External Tool Updater controls (Rclone + FFmpeg)
    private readonly TextBlock _upPathDesc = new();
    private readonly TextBlock _upCurVer = new();
    private readonly TextBlock _upLatestVer = new();
    private readonly TextBlock _upStageText = new();
    private readonly Border _upProgressFill = new();
    private readonly Grid _upProgressTrack = new();
    private readonly TextBlock _upErrText = new();
    private readonly WpfButton _btnCheckUp = new();
    private readonly WpfButton _btnRunUp = new();

    private readonly TextBlock _ffPathDesc = new();
    private readonly TextBlock _ffCurVer = new();
    private readonly TextBlock _ffLatestVer = new();
    private readonly TextBlock _ffStageText = new();
    private readonly Border _ffProgressFill = new();
    private readonly Grid _ffProgressTrack = new();
    private readonly TextBlock _ffErrText = new();
    private readonly WpfButton _btnCheckFf = new();
    private readonly WpfButton _btnRunFf = new();

    private readonly WpfCheckBox _chkRcloneAutoUp = new();
    private readonly WpfTextBox _upProxyInput = new();
    private readonly WpfCheckBox _chkWinAutoStart = new();

    private CancellationTokenSource? _toastCts;

    private static readonly WpfFontFamily IconFont = new("Segoe Fluent Icons, Segoe MDL2 Assets");
    private static readonly WpfFontFamily UiFont = new("Segoe UI Variable Text, Microsoft YaHei UI, Segoe UI");

    public MainWindow(ServerCore core)
    {
        _core = core;
        _isDark = core.IsDarkTheme; // Default false -> Light Acrylic Glass
        _pal = FluentTheme.GetPalette(_isDark);

        Title = "SpatialPlay 服务端控制台";
        Width = 980;
        Height = 680;
        MinWidth = 820;
        MinHeight = 580;
        WindowStartupLocation = WindowStartupLocation.CenterScreen;

        // STRICT RULE 1: Never set AllowsTransparency = true!
        WindowStyle = WindowStyle.SingleBorderWindow;
        AllowsTransparency = false;
        Background = WpfBrushes.Transparent;
        FontFamily = UiFont;

        WindowChrome.SetWindowChrome(this, new WindowChrome
        {
            CaptionHeight = 0,
            GlassFrameThickness = new Thickness(-1),
            ResizeBorderThickness = new Thickness(6),
            UseAeroCaptionButtons = false
        });

        LoadWindowIcon();
        BuildLayout();
        ApplyTheme(_isDark, persist: false);

        SourceInitialized += (_, _) =>
        {
            var hwnd = new WindowInteropHelper(this).Handle;
            FluentTheme.RemoveNativeSysMenuButtons(hwnd);
        };

        Loaded += (_, _) =>
        {
            FluentTheme.ApplyWin11Acrylic(this, _isDark);
            RefreshAllUI();
        };

        Closing += (_, e) =>
        {
            // Hide to tray instead of exiting
            e.Cancel = true;
            Hide();
        };

        _core.StateUpdated += () =>
        {
            Dispatcher.BeginInvoke(RefreshAllUI);
        };
    }

    private void LoadWindowIcon()
    {
        try
        {
            var asm = Assembly.GetExecutingAssembly();
            var resName = asm.GetManifestResourceNames().FirstOrDefault(n => n.EndsWith("icon.ico", StringComparison.OrdinalIgnoreCase));
            if (resName != null)
            {
                using var s = asm.GetManifestResourceStream(resName);
                if (s != null)
                {
                    var decoder = BitmapDecoder.Create(s, BitmapCreateOptions.PreservePixelFormat, BitmapCacheOption.OnLoad);
                    Icon = decoder.Frames.OrderByDescending(f => f.PixelWidth).First();
                }
            }
        }
        catch { }
    }

    private BitmapSource? LoadLogoImage()
    {
        try
        {
            var asm = Assembly.GetExecutingAssembly();
            var resName = asm.GetManifestResourceNames().FirstOrDefault(n => n.EndsWith("icon.png", StringComparison.OrdinalIgnoreCase));
            if (resName != null)
            {
                using var s = asm.GetManifestResourceStream(resName);
                if (s != null)
                {
                    var bmp = new BitmapImage();
                    bmp.BeginInit();
                    bmp.StreamSource = s;
                    bmp.CacheOption = BitmapCacheOption.OnLoad;
                    bmp.EndInit();
                    bmp.Freeze();
                    return bmp;
                }
            }
        }
        catch { }
        return null;
    }

    private void BuildLayout()
    {
        // Root translucent glass container (NO DropShadowEffect so Win11 DWM Acrylic shines through!)
        _rootGlassBorder.CornerRadius = new CornerRadius(0);
        var rootGrid = new Grid();
        rootGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(48) });
        rootGrid.RowDefinitions.Add(new RowDefinition { Height = new GridLength(1, GridUnitType.Star) });

        // Top Custom Title Bar (Zero-flicker DragMove + Capsule Theme/Min/Close Buttons)
        var titleBar = BuildTitleBar();
        Grid.SetRow(titleBar, 0);
        rootGrid.Children.Add(titleBar);

        // Main Split Area (Sidebar + Scrollable Page Content)
        var bodyGrid = new Grid();
        bodyGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(210) });
        bodyGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        Grid.SetRow(bodyGrid, 1);

        var sidebar = BuildSidebar();
        Grid.SetColumn(sidebar, 0);
        bodyGrid.Children.Add(sidebar);

        var contentHost = new Grid { Margin = new Thickness(18, 8, 22, 18) };
        _pages["overview"] = BuildOverviewPage();
        _pages["local"] = BuildLocalPage();
        _pages["cloud"] = BuildCloudPage();
        _pages["system"] = BuildSystemPage();

        foreach (var kv in _pages)
        {
            kv.Value.Visibility = kv.Key == _activePage ? Visibility.Visible : Visibility.Collapsed;
            contentHost.Children.Add(kv.Value);
        }

        // Floating Toast Banner
        _toastBanner.CornerRadius = new CornerRadius(12);
        _toastBanner.Padding = new Thickness(16, 9, 16, 9);
        _toastBanner.HorizontalAlignment = WpfHorizontalAlignment.Right;
        _toastBanner.VerticalAlignment = WpfVerticalAlignment.Bottom;
        _toastBanner.Margin = new Thickness(0, 0, 6, 4);
        _toastBanner.Visibility = Visibility.Collapsed;
        _toastBanner.IsHitTestVisible = false;
        _toastText.FontSize = 12.5;
        _toastText.FontWeight = FontWeights.SemiBold;
        _toastBanner.Child = _toastText;
        contentHost.Children.Add(_toastBanner);

        Grid.SetColumn(contentHost, 1);
        bodyGrid.Children.Add(contentHost);

        rootGrid.Children.Add(bodyGrid);
        _rootGlassBorder.Child = rootGrid;
        Content = _rootGlassBorder;
    }

    private Grid BuildTitleBar()
    {
        var bar = new Grid { Background = WpfBrushes.Transparent, Margin = new Thickness(14, 0, 12, 0) };
        bar.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        bar.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        // Drag surface (Rule 3: direct DragMove, never mutate DWM during drag)
        var leftStack = new GapStackPanel { Orientation = WpfOrientation.Horizontal, VerticalAlignment = WpfVerticalAlignment.Center };
        var logoBmp = LoadLogoImage();
        if (logoBmp != null)
        {
            var logoBorder = new Border { Width = 24, Height = 24, CornerRadius = new CornerRadius(6), Margin = new Thickness(0, 0, 10, 0), ClipToBounds = true };
            logoBorder.Child = new WpfImage { Source = logoBmp, Stretch = Stretch.UniformToFill };
            leftStack.Children.Add(logoBorder);
        }
        _titleText.Text = "SpatialPlay 服务端";
        _titleText.FontSize = 13.5;
        _titleText.FontWeight = FontWeights.Bold;
        _titleText.VerticalAlignment = WpfVerticalAlignment.Center;
        _primaryTexts.Add(_titleText);
        leftStack.Children.Add(_titleText);

        _verText.Text = $"  v{ServerCore.AppVersion}";
        _verText.FontSize = 11.5;
        _verText.VerticalAlignment = WpfVerticalAlignment.Center;
        _secondaryTexts.Add(_verText);
        leftStack.Children.Add(_verText);

        bar.MouseLeftButtonDown += (_, e) =>
        {
            if (e.ClickCount == 2)
            {
                WindowState = WindowState == WindowState.Maximized ? WindowState.Normal : WindowState.Maximized;
                return;
            }
            if (Mouse.LeftButton == MouseButtonState.Pressed)
            {
                try { DragMove(); } catch { }
            }
        };

        Grid.SetColumn(leftStack, 0);
        bar.Children.Add(leftStack);

        // Right capsule buttons: Theme Toggle + Minimize + Close to Tray
        var rightStack = new GapStackPanel { Orientation = WpfOrientation.Horizontal, VerticalAlignment = WpfVerticalAlignment.Center, Spacing = 6 };

        var themeBtn = new WpfButton { Style = null };
        var themeContent = new GapStackPanel { Orientation = WpfOrientation.Horizontal, Spacing = 6 };
        _themeBtnIcon.FontFamily = IconFont;
        _themeBtnIcon.FontSize = 13;
        _themeBtnIcon.VerticalAlignment = WpfVerticalAlignment.Center;
        _themeBtnLabel.FontSize = 12;
        _themeBtnLabel.VerticalAlignment = WpfVerticalAlignment.Center;
        themeContent.Children.Add(_themeBtnIcon);
        themeContent.Children.Add(_themeBtnLabel);
        themeBtn.Content = themeContent;
        themeBtn.Tag = "TitlePillButton";
        themeBtn.Click += (_, _) => ApplyTheme(!_isDark, persist: true);
        rightStack.Children.Add(themeBtn);

        var minBtn = new WpfButton
        {
            Content = MakeGlyph("\uE921", 11),
            Tag = "TitlePillButton",
            ToolTip = "最小化"
        };
        minBtn.Click += (_, _) => WindowState = WindowState.Minimized;
        rightStack.Children.Add(minBtn);

        var closeBtn = new WpfButton
        {
            Content = MakeGlyph("\uE711", 11),
            Tag = "TitlePillButton",
            ToolTip = "隐藏到系统托盘"
        };
        closeBtn.Click += (_, _) => Hide();
        rightStack.Children.Add(closeBtn);

        Grid.SetColumn(rightStack, 1);
        bar.Children.Add(rightStack);
        return bar;
    }

    private Border BuildSidebar()
    {
        _sidebarBorder.CornerRadius = new CornerRadius(14);
        _sidebarBorder.Margin = new Thickness(12, 6, 0, 14);
        _sidebarBorder.Padding = new Thickness(10, 12, 10, 12);
        _sidebarBorder.BorderThickness = new Thickness(1);

        var dock = new DockPanel();

        // Bottom tray hide button
        var footer = new GapStackPanel { Spacing = 8 };
        DockPanel.SetDock(footer, Dock.Bottom);

        var statusPill = new Border { CornerRadius = new CornerRadius(10), Padding = new Thickness(10, 7, 10, 7) };
        var statusRow = new GapStackPanel { Orientation = WpfOrientation.Horizontal, Spacing = 7 };
        statusRow.Children.Add(MakeGlyph("\uE930", 13, new SolidColorBrush(WpfColor.FromRgb(22, 163, 74))));
        var statusLbl = new TextBlock { Text = "局域网服务运行中", FontSize = 11.5, FontWeight = FontWeights.SemiBold, VerticalAlignment = WpfVerticalAlignment.Center };
        _primaryTexts.Add(statusLbl);
        statusRow.Children.Add(statusLbl);
        statusPill.Child = statusRow;
        _themedSubCards.Add(statusPill);
        footer.Children.Add(statusPill);

        var hideBtn = new WpfButton { Content = "隐藏到系统托盘", HorizontalAlignment = WpfHorizontalAlignment.Stretch };
        hideBtn.Click += (_, _) => Hide();
        footer.Children.Add(hideBtn);
        dock.Children.Add(footer);

        // Navigation Items (Segoe Fluent Icons)
        var navStack = new GapStackPanel { Spacing = 5 };
        AddNavItem(navStack, "overview", "\uE80F", "运行概览");
        AddNavItem(navStack, "local", "\uE8B7", "本地目录");
        AddNavItem(navStack, "cloud", "\uE753", "Rclone 网盘");
        AddNavItem(navStack, "system", "\uE713", "系统与更新");
        dock.Children.Add(navStack);

        _sidebarBorder.Child = dock;
        return _sidebarBorder;
    }

    private void AddNavItem(GapStackPanel parent, string key, string glyph, string title)
    {
        var btn = new WpfButton
        {
            HorizontalContentAlignment = WpfHorizontalAlignment.Left,
            Padding = new Thickness(10, 9, 10, 9),
            Background = WpfBrushes.Transparent,
            BorderThickness = new Thickness(0)
        };
        var row = new GapStackPanel { Orientation = WpfOrientation.Horizontal, Spacing = 10 };
        var ind = new Border { Width = 3, Height = 16, CornerRadius = new CornerRadius(2), Background = WpfBrushes.Transparent };
        var ico = new TextBlock { Text = glyph, FontFamily = IconFont, FontSize = 15, VerticalAlignment = WpfVerticalAlignment.Center };
        var lbl = new TextBlock { Text = title, FontSize = 13, FontWeight = FontWeights.SemiBold, VerticalAlignment = WpfVerticalAlignment.Center };
        row.Children.Add(ind);
        row.Children.Add(ico);
        row.Children.Add(lbl);
        btn.Content = row;
        btn.Click += (_, _) => SwitchPage(key);
        _navItems[key] = (btn, ind, ico, lbl);
        parent.Children.Add(btn);
    }

    private void SwitchPage(string key)
    {
        _activePage = key;
        foreach (var kv in _pages)
            kv.Value.Visibility = kv.Key == key ? Visibility.Visible : Visibility.Collapsed;
        UpdateNavHighlight();
        RefreshAllUI();
    }

    private void UpdateNavHighlight()
    {
        foreach (var kv in _navItems)
        {
            bool active = kv.Key == _activePage;
            kv.Value.Btn.Background = active ? new SolidColorBrush(_pal.AccentSoft) : WpfBrushes.Transparent;
            kv.Value.Indicator.Background = active ? new SolidColorBrush(_pal.Accent) : WpfBrushes.Transparent;
            var fg = active ? new SolidColorBrush(_pal.Accent) : new SolidColorBrush(_pal.TextPrimary);
            kv.Value.Icon.Foreground = fg;
            kv.Value.Label.Foreground = fg;
        }
    }

    // =========================================================================
    // Page 1: Overview
    // =========================================================================

    private ScrollViewer BuildOverviewPage()
    {
        var stack = new GapStackPanel { Spacing = 14 };
        stack.Children.Add(MakePageHeader("运行概览", "支持 iPhone 原生 App 自动发现（Bonjour + UDP 25252）与网页 PWA", "立即重扫全部", async () =>
        {
            ShowToast("正在重新扫描本地与网盘视频...");
            await Task.Run(() => _core.ScanLocalVideos(forceRebuild: true));
            await _core.Rclone.ScanSourcesAsync(forceRefresh: true);
            ShowToast("全量扫描完成");
        }));

        var statsGrid = new Grid();
        for (int i = 0; i < 4; i++) statsGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        AddStatCard(statsGrid, 0, "视频总数", _stTotal, new Thickness(0, 0, 8, 0));
        AddStatCard(statsGrid, 1, "本地硬盘", _stLocal, new Thickness(4, 0, 4, 0));
        AddStatCard(statsGrid, 2, "Rclone 网盘", _stCloud, new Thickness(4, 0, 4, 0));
        AddStatCard(statsGrid, 3, "已看记录", _stWatched, new Thickness(8, 0, 0, 0));
        stack.Children.Add(statsGrid);

        var connBody = new GapStackPanel { Spacing = 10 };
        var addrRow = new DockPanel();
        var copyBtn = new WpfButton { Content = "复制地址", Margin = new Thickness(10, 0, 0, 0) };
        copyBtn.Click += (_, _) =>
        {
            System.Windows.Clipboard.SetText(_lanAddrText.Text);
            ShowToast("已复制局域网访问地址");
        };
        DockPanel.SetDock(copyBtn, Dock.Right);
        addrRow.Children.Add(copyBtn);

        var addrBox = MakeSubCard();
        addrBox.Padding = new Thickness(12, 9, 12, 9);
        _lanAddrText.FontFamily = new WpfFontFamily("Cascadia Code, Consolas, monospace");
        _lanAddrText.FontSize = 14;
        _lanAddrText.FontWeight = FontWeights.Bold;
        _primaryTexts.Add(_lanAddrText);
        addrBox.Child = _lanAddrText;
        addrRow.Children.Add(addrBox);
        connBody.Children.Add(addrRow);

        var badges = new WrapPanel { Margin = new Thickness(0, 2, 0, 0) };
        badges.Children.Add(MakeBadge(_ffmpegBadge));
        badges.Children.Add(MakeBadge(_rcloneBadge));
        var discLbl = new TextBlock { Text = "自动发现: Bonjour mDNS + UDP 25252", FontSize = 11.5, FontWeight = FontWeights.SemiBold };
        _secondaryTexts.Add(discLbl);
        badges.Children.Add(MakeBadge(discLbl));
        connBody.Children.Add(badges);

        stack.Children.Add(MakeCard("iPhone 局域网连接地址", "确保 iPhone 与电脑在同一 Wi-Fi 下，打开 SpatialPlay App 即可自动搜到本机", connBody));

        return new ScrollViewer { Content = stack, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    }

    private void AddStatCard(Grid grid, int col, string title, TextBlock valueBlock, Thickness margin)
    {
        var card = MakeCardContainer();
        card.Margin = margin;
        card.Padding = new Thickness(15, 13, 15, 13);
        var sp = new GapStackPanel { Spacing = 4 };
        var lbl = new TextBlock { Text = title, FontSize = 11.5 };
        _secondaryTexts.Add(lbl);
        valueBlock.Text = "0";
        valueBlock.FontSize = 24;
        valueBlock.FontWeight = FontWeights.Bold;
        _primaryTexts.Add(valueBlock);
        sp.Children.Add(lbl);
        sp.Children.Add(valueBlock);
        card.Child = sp;
        Grid.SetColumn(card, col);
        grid.Children.Add(card);
    }

    // =========================================================================
    // Page 2: Local Directories
    // =========================================================================

    private ScrollViewer BuildLocalPage()
    {
        var stack = new GapStackPanel { Spacing = 14 };
        stack.Children.Add(MakePageHeader("本地视频目录", "每 3 秒自动监控新增与删除的视频文件", "浏览添加文件夹...", () =>
        {
            using var dlg = new System.Windows.Forms.FolderBrowserDialog
            {
                Description = "请选择要添加的本地视频文件夹",
                UseDescriptionForTitle = true
            };
            if (dlg.ShowDialog() == System.Windows.Forms.DialogResult.OK && !string.IsNullOrWhiteSpace(dlg.SelectedPath))
            {
                var (ok, err) = _core.AddLocalDir(dlg.SelectedPath);
                ShowToast(ok ? "已添加本地视频目录" : err);
            }
            return Task.CompletedTask;
        }));

        var body = new GapStackPanel { Spacing = 12 };
        var inputRow = new DockPanel();
        var addBtn = new WpfButton { Content = "添加路径", Tag = "PrimaryButton", Margin = new Thickness(8, 0, 0, 0) };
        addBtn.Click += (_, _) =>
        {
            var d = _localDirInput.Text.Trim();
            if (string.IsNullOrEmpty(d)) return;
            var (ok, err) = _core.AddLocalDir(d);
            if (ok) { _localDirInput.Text = ""; ShowToast("已添加本地视频目录"); }
            else ShowToast(err);
        };
        DockPanel.SetDock(addBtn, Dock.Right);
        inputRow.Children.Add(addBtn);
        _localDirInput.ToolTip = "手动输入本地目录路径，例如 D:\\Videos";
        inputRow.Children.Add(_localDirInput);
        body.Children.Add(inputRow);
        body.Children.Add(_localDirList);

        stack.Children.Add(MakeCard("已监控的本地目录", "支持添加多个不同磁盘或子目录，跨目录混合随机播放", body));
        return new ScrollViewer { Content = stack, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    }

    // =========================================================================
    // Page 3: Rclone Cloud Drives (Multi-Config + Per-Config Proxy + Browser)
    // =========================================================================

    private ScrollViewer BuildCloudPage()
    {
        var stack = new GapStackPanel { Spacing = 14 };
        stack.Children.Add(MakePageHeader("Rclone 网盘管理", "支持多个 rclone.conf 且每份配置独立设置代理或直连，内置 VFS 缓存加速拖进度条", "刷新网盘视频", async () =>
        {
            ShowToast("正在扫描已选网盘目录...");
            var err = await _core.Rclone.ScanSourcesAsync(forceRefresh: true);
            ShowToast(err == null ? "网盘视频已更新" : "部分网盘扫描异常: " + err);
        }));

        // Card 1: Config Editor
        var formBody = new GapStackPanel { Spacing = 10 };
        var topTools = new DockPanel();
        var detectBtn = new WpfButton { Content = "探测本机 .conf" };
        detectBtn.Click += (_, _) => PopulateDetectedConfs();
        DockPanel.SetDock(detectBtn, Dock.Right);
        topTools.Children.Add(detectBtn);

        _rcCancelBtn.Content = "取消编辑";
        _rcCancelBtn.Margin = new Thickness(0, 0, 8, 0);
        _rcCancelBtn.Visibility = Visibility.Collapsed;
        _rcCancelBtn.Click += (_, _) => ResetRcloneForm();
        DockPanel.SetDock(_rcCancelBtn, Dock.Right);
        topTools.Children.Add(_rcCancelBtn);

        _rcFormTitle.Text = "添加 Rclone 配置";
        _rcFormTitle.FontSize = 14;
        _rcFormTitle.FontWeight = FontWeights.Bold;
        _rcFormTitle.VerticalAlignment = WpfVerticalAlignment.Center;
        _primaryTexts.Add(_rcFormTitle);
        topTools.Children.Add(_rcFormTitle);
        formBody.Children.Add(topTools);

        _detectedConfWrap.Visibility = Visibility.Collapsed;
        formBody.Children.Add(_detectedConfWrap);

        var row1 = new Grid();
        row1.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row1.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(12) });
        row1.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1.4, GridUnitType.Star) });
        var fName = MakeField("配置名称（如：海外网盘 / 国内直连）", _rcNameInput);
        var fProxy = MakeField("独立代理（留空=直连，如 http://127.0.0.1:7890）", _rcProxyInput);
        Grid.SetColumn(fName, 0);
        Grid.SetColumn(fProxy, 2);
        row1.Children.Add(fName);
        row1.Children.Add(fProxy);
        formBody.Children.Add(row1);

        // .conf picker row
        var confRow = new DockPanel();
        var pickConfBtn = new WpfButton { Content = "选择 .conf 文件...", Margin = new Thickness(8, 0, 0, 0) };
        pickConfBtn.Click += (_, _) =>
        {
            var dlg = new Microsoft.Win32.OpenFileDialog { Title = "选择 rclone.conf 配置文件", Filter = "Rclone 配置 (*.conf)|*.conf|所有文件 (*.*)|*.*" };
            if (dlg.ShowDialog() == true)
            {
                _rcConfInput.Text = dlg.FileName;
                if (string.IsNullOrWhiteSpace(_rcNameInput.Text))
                    _rcNameInput.Text = System.IO.Path.GetFileNameWithoutExtension(dlg.FileName);
            }
        };
        DockPanel.SetDock(pickConfBtn, Dock.Right);
        confRow.Children.Add(pickConfBtn);
        confRow.Children.Add(_rcConfInput);
        formBody.Children.Add(MakeField("rclone.conf 配置文件路径", confRow));

        // Optional custom exe + save button
        var exeRow = new DockPanel();
        _rcSaveBtn.Content = "添加配置";
        _rcSaveBtn.Tag = "PrimaryButton";
        _rcSaveBtn.Margin = new Thickness(8, 0, 0, 0);
        _rcSaveBtn.Click += (_, _) =>
        {
            var (ok, _, err) = _core.SaveRcloneConfig(_editingConfigId, _rcNameInput.Text, _rcConfInput.Text, _rcExeInput.Text, _rcProxyInput.Text);
            if (!ok) { ShowToast(err); return; }
            ShowToast(_editingConfigId == null ? "已添加 Rclone 配置，点击下方「浏览选目录」" : "配置与独立代理已更新");
            ResetRcloneForm();
        };
        DockPanel.SetDock(_rcSaveBtn, Dock.Right);
        exeRow.Children.Add(_rcSaveBtn);

        var pickExeBtn = new WpfButton { Content = "选择 exe...", Margin = new Thickness(8, 0, 0, 0) };
        pickExeBtn.Click += (_, _) =>
        {
            var dlg = new Microsoft.Win32.OpenFileDialog { Title = "选择自定义 rclone.exe", Filter = "可执行文件 (*.exe)|*.exe|所有文件 (*.*)|*.*" };
            if (dlg.ShowDialog() == true) _rcExeInput.Text = dlg.FileName;
        };
        DockPanel.SetDock(pickExeBtn, Dock.Right);
        exeRow.Children.Add(pickExeBtn);
        exeRow.Children.Add(_rcExeInput);
        formBody.Children.Add(MakeField("自定义 rclone.exe（可选，留空自动使用托管自动更新版或系统 rclone）", exeRow));

        var cfgCard = MakeCardContainer();
        cfgCard.Child = formBody;
        stack.Children.Add(cfgCard);

        // Card 2: Saved Configs + Inline Cloud Directory Browser
        var listAndBrowser = new GapStackPanel { Spacing = 12 };
        listAndBrowser.Children.Add(_rcConfigList);

        _cloudBrowserPanel.CornerRadius = new CornerRadius(12);
        _cloudBrowserPanel.Padding = new Thickness(14);
        _cloudBrowserPanel.BorderThickness = new Thickness(1);
        _cloudBrowserPanel.Visibility = Visibility.Collapsed;
        _themedSubCards.Add(_cloudBrowserPanel);

        var brwStack = new GapStackPanel { Spacing = 10 };
        var brwHead = new DockPanel();
        var brwClose = new WpfButton { Content = "收起" };
        brwClose.Click += (_, _) => _cloudBrowserPanel.Visibility = Visibility.Collapsed;
        DockPanel.SetDock(brwClose, Dock.Right);
        brwHead.Children.Add(brwClose);
        _brwTitle.FontSize = 13.5;
        _brwTitle.FontWeight = FontWeights.Bold;
        _brwTitle.VerticalAlignment = WpfVerticalAlignment.Center;
        _primaryTexts.Add(_brwTitle);
        brwHead.Children.Add(_brwTitle);
        brwStack.Children.Add(brwHead);

        var remoteRow = new DockPanel();
        var remoteLbl = new TextBlock { Text = "网盘节点 (Remote):", FontSize = 12, VerticalAlignment = WpfVerticalAlignment.Center, Margin = new Thickness(0, 0, 10, 0) };
        _secondaryTexts.Add(remoteLbl);
        DockPanel.SetDock(remoteLbl, Dock.Left);
        remoteRow.Children.Add(remoteLbl);
        _brwRemoteCombo.SelectionChanged += async (_, _) =>
        {
            if (_suppressComboEvent) return;
            if (_brwRemoteCombo.SelectedIndex >= 0 && _brwRemoteCombo.SelectedIndex < _browseRemotes.Count)
            {
                _browseRemote = _browseRemotes[_brwRemoteCombo.SelectedIndex].Name;
                await LoadCloudDirAsync("");
            }
        };
        remoteRow.Children.Add(_brwRemoteCombo);
        brwStack.Children.Add(remoteRow);

        var pathBar = new DockPanel();
        var addCurBtn = new WpfButton { Content = "添加当前目录", Tag = "PrimaryButton", Margin = new Thickness(8, 0, 0, 0) };
        addCurBtn.Click += (_, _) =>
        {
            if (_browseConfig == null || string.IsNullOrEmpty(_browseRemote)) return;
            var lbl = string.IsNullOrEmpty(_browsePath)
                ? $"{_browseConfig.Name} · {_browseRemote}"
                : $"{_browseConfig.Name} · {_browsePath.Split('/').Last()}";
            var (ok, err) = _core.AddRcloneSource(_browseConfig.Id, _browseRemote, _browsePath, lbl);
            ShowToast(ok ? $"已添加网盘目录「{lbl}」" : err);
        };
        DockPanel.SetDock(addCurBtn, Dock.Right);
        pathBar.Children.Add(addCurBtn);

        var upBtn = new WpfButton { Content = "返回上级", Margin = new Thickness(8, 0, 0, 0) };
        upBtn.Click += async (_, _) =>
        {
            if (string.IsNullOrEmpty(_browsePath)) return;
            var parts = _browsePath.Split('/').ToList();
            parts.RemoveAt(parts.Count - 1);
            await LoadCloudDirAsync(string.Join('/', parts));
        };
        DockPanel.SetDock(upBtn, Dock.Right);
        pathBar.Children.Add(upBtn);

        _brwPathText.FontFamily = new WpfFontFamily("Cascadia Code, Consolas, monospace");
        _brwPathText.FontSize = 12;
        _brwPathText.VerticalAlignment = WpfVerticalAlignment.Center;
        _primaryTexts.Add(_brwPathText);
        pathBar.Children.Add(_brwPathText);
        brwStack.Children.Add(pathBar);

        _brwStatusText.FontSize = 11.5;
        _secondaryTexts.Add(_brwStatusText);
        brwStack.Children.Add(_brwStatusText);

        var dirScroll = new ScrollViewer { MaxHeight = 220, VerticalScrollBarVisibility = ScrollBarVisibility.Auto, Content = _brwDirList };
        brwStack.Children.Add(dirScroll);

        _cloudBrowserPanel.Child = brwStack;
        listAndBrowser.Children.Add(_cloudBrowserPanel);

        stack.Children.Add(MakeCard("已保存的 Rclone 配置", "点击「浏览选目录」即可直接浏览网盘文件夹并勾选视频目录", listAndBrowser));
        stack.Children.Add(MakeCard("已选中的网盘视频目录", "所有选中的网盘目录会与本地文件夹混合播放，支持收藏与统一清理", _rcSourceList));

        return new ScrollViewer { Content = stack, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    }

    // =========================================================================
    // Page 4: System Settings & Rclone Auto-Updater
    // =========================================================================

    private ScrollViewer BuildSystemPage()
    {
        var stack = new GapStackPanel { Spacing = 14 };
        stack.Children.Add(MakePageHeader("系统与外部工具自动更新", "自动下载并每 7 天定期更新 rclone.exe 与 ffmpeg.exe/ffprobe.exe 到程序 bin 目录", "一键更新全部工具", async () =>
        {
            ShowToast("开始通过代理检查并更新全部外部工具...");
            await Task.WhenAll(
                _core.Rclone.CheckOrUpdateAsync(downloadIfNeeded: true),
                _core.Ffmpeg.CheckOrUpdateAsync(downloadIfNeeded: true)
            );
            ShowToast("外部工具检查与更新完成");
        }));

        // Shared Proxy & Periodic Auto-Update Card
        var sharedBody = new GapStackPanel { Spacing = 10 };
        _chkRcloneAutoUp.Content = "每 7 天定期自动检查并更新外部工具（rclone + FFmpeg，缺失时启动自动下载）";
        _chkRcloneAutoUp.Click += (_, _) =>
        {
            _core.UpdateRcloneUpdaterSettings(_chkRcloneAutoUp.IsChecked == true, _upProxyInput.Text);
            ShowToast(_chkRcloneAutoUp.IsChecked == true ? "已开启外部工具定期自动更新" : "已关闭外部工具定期自动更新");
        };
        sharedBody.Children.Add(_chkRcloneAutoUp);

        var proxyRow = new DockPanel();
        var saveProxyBtn = new WpfButton { Content = "保存代理", Margin = new Thickness(8, 0, 0, 0) };
        saveProxyBtn.Click += (_, _) =>
        {
            _core.UpdateRcloneUpdaterSettings(_chkRcloneAutoUp.IsChecked == true, _upProxyInput.Text);
            ShowToast("已保存外部工具下载/更新代理");
        };
        DockPanel.SetDock(saveProxyBtn, Dock.Right);
        proxyRow.Children.Add(saveProxyBtn);
        proxyRow.Children.Add(_upProxyInput);
        sharedBody.Children.Add(MakeField("外部工具下载与更新代理（rclone 与 FFmpeg 共用，默认 http://127.0.0.1:7890）", proxyRow));
        stack.Children.Add(MakeCard("下载代理与更新策略", "所有外部工具均通过此处配置的代理从 GitHub 官方 Release 拉取并托管至 bin 目录", sharedBody));

        // Tool Card 1: rclone.exe
        stack.Children.Add(BuildToolUpdaterCard(
            "rclone.exe 自动托管与更新",
            "用于挂载与高速拉流网盘视频，托管路径: bin\\rclone.exe",
            _upPathDesc, _upCurVer, _upLatestVer, _upStageText, _upProgressTrack, _upProgressFill, _upErrText,
            _btnCheckUp, _btnRunUp, "立即下载 / 更新 rclone",
            () => _core.Rclone.CheckOrUpdateAsync(downloadIfNeeded: false),
            () => _core.Rclone.CheckOrUpdateAsync(downloadIfNeeded: true)
        ));

        // Tool Card 2: ffmpeg.exe + ffprobe.exe
        stack.Children.Add(BuildToolUpdaterCard(
            "ffmpeg.exe + ffprobe.exe 自动托管与更新",
            "用于 1080p 流畅转码与非原生格式 HLS 硬件加速切片，托管路径: bin\\ffmpeg.exe",
            _ffPathDesc, _ffCurVer, _ffLatestVer, _ffStageText, _ffProgressTrack, _ffProgressFill, _ffErrText,
            _btnCheckFf, _btnRunFf, "立即下载 / 更新 FFmpeg",
            () => _core.Ffmpeg.CheckOrUpdateAsync(downloadIfNeeded: false),
            () => _core.Ffmpeg.CheckOrUpdateAsync(downloadIfNeeded: true)
        ));

        var sysBody = new GapStackPanel { Spacing = 10 };
        _chkWinAutoStart.Content = "Windows 开机自动启动（登录时静默驻留系统托盘）";
        _chkWinAutoStart.Click += (_, _) =>
        {
            bool en = _chkWinAutoStart.IsChecked == true;
            _core.SetAutoStart(en);
            ShowToast(en ? "已开启开机静默自启" : "已关闭开机自启");
        };
        sysBody.Children.Add(_chkWinAutoStart);
        stack.Children.Add(MakeCard("启动选项", "关闭窗口不会退出服务，请从系统托盘右键退出", sysBody));

        return new ScrollViewer { Content = stack, VerticalScrollBarVisibility = ScrollBarVisibility.Auto };
    }

    private Border BuildToolUpdaterCard(
        string title, string subtitle,
        TextBlock pathDesc, TextBlock curVer, TextBlock latestVer, TextBlock stageText,
        Grid progressTrack, Border progressFill, TextBlock errText,
        WpfButton btnCheck, WpfButton btnRun, string runBtnLabel,
        Func<Task> onCheck, Func<Task> onUpdate)
    {
        var body = new GapStackPanel { Spacing = 10 };
        pathDesc.FontSize = 11.5;
        pathDesc.TextWrapping = TextWrapping.Wrap;
        _secondaryTexts.Add(pathDesc);
        body.Children.Add(pathDesc);

        var verGrid = new Grid();
        verGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        verGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(12) });
        verGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        var c1 = MakeSubCard();
        c1.Padding = new Thickness(12, 9, 12, 9);
        var s1 = new GapStackPanel { Spacing = 2 };
        var l1 = new TextBlock { Text = "当前已安装版本", FontSize = 11 };
        _secondaryTexts.Add(l1);
        curVer.FontSize = 14.5; curVer.FontWeight = FontWeights.Bold;
        _primaryTexts.Add(curVer);
        s1.Children.Add(l1); s1.Children.Add(curVer);
        c1.Child = s1;
        Grid.SetColumn(c1, 0);
        verGrid.Children.Add(c1);

        var c2 = MakeSubCard();
        c2.Padding = new Thickness(12, 9, 12, 9);
        var s2 = new GapStackPanel { Spacing = 2 };
        var l2 = new TextBlock { Text = "GitHub 最新版本", FontSize = 11 };
        _secondaryTexts.Add(l2);
        latestVer.FontSize = 14.5; latestVer.FontWeight = FontWeights.Bold;
        _primaryTexts.Add(latestVer);
        s2.Children.Add(l2); s2.Children.Add(latestVer);
        c2.Child = s2;
        Grid.SetColumn(c2, 2);
        verGrid.Children.Add(c2);
        body.Children.Add(verGrid);

        stageText.FontSize = 12;
        _secondaryTexts.Add(stageText);
        body.Children.Add(stageText);

        progressTrack.Height = 6;
        var trackBg = new Border { CornerRadius = new CornerRadius(3), Background = new SolidColorBrush(WpfColor.FromArgb(40, 128, 140, 160)) };
        progressFill.CornerRadius = new CornerRadius(3);
        progressFill.HorizontalAlignment = WpfHorizontalAlignment.Left;
        progressFill.Width = 0;
        progressFill.Background = new SolidColorBrush(WpfColor.FromRgb(0, 120, 212));
        progressTrack.Children.Add(trackBg);
        progressTrack.Children.Add(progressFill);
        body.Children.Add(progressTrack);

        errText.FontSize = 12;
        errText.Foreground = new SolidColorBrush(WpfColor.FromRgb(220, 50, 75));
        errText.Visibility = Visibility.Collapsed;
        errText.TextWrapping = TextWrapping.Wrap;
        body.Children.Add(errText);

        var btnRow = new GapStackPanel { Orientation = WpfOrientation.Horizontal, Spacing = 8 };
        btnCheck.Content = "检查最新版本";
        btnCheck.Click += async (_, _) => await onCheck();
        btnRun.Content = runBtnLabel;
        btnRun.Tag = "PrimaryButton";
        btnRun.Click += async (_, _) => await onUpdate();
        btnRow.Children.Add(btnCheck);
        btnRow.Children.Add(btnRun);
        body.Children.Add(btnRow);

        return MakeCard(title, subtitle, body);
    }

    // =========================================================================
    // Theme Application (Light Default <-> Dark, Zero Flicker, Instant Swap)
    // =========================================================================

    public void ApplyTheme(bool dark, bool persist)
    {
        _isDark = dark;
        if (persist) _core.IsDarkTheme = dark;
        _pal = FluentTheme.GetPalette(dark);

        // Update Win11 DWM attribute 20 (Light=0, Dark=1)
        FluentTheme.UpdateDwmDarkMode(this, dark);

        // Swap crash-proof Fluent ControlTemplates
        Resources.MergedDictionaries.Clear();
        Resources.MergedDictionaries.Add(FluentTheme.BuildFluentResourceDictionary(dark));

        // Re-apply tagged button styles
        ReapplyTaggedStyles(this);

        _rootGlassBorder.Background = new SolidColorBrush(_pal.RootGlass);
        _sidebarBorder.Background = new SolidColorBrush(_pal.SidebarBg);
        _sidebarBorder.BorderBrush = new SolidColorBrush(_pal.CardBorder);

        foreach (var c in _themedCards)
        {
            c.Background = new SolidColorBrush(_pal.CardBg);
            c.BorderBrush = new SolidColorBrush(_pal.CardBorder);
        }
        foreach (var sc in _themedSubCards)
        {
            sc.Background = new SolidColorBrush(_pal.SubCardBg);
            sc.BorderBrush = new SolidColorBrush(_pal.CardBorder);
        }
        foreach (var t in _primaryTexts) t.Foreground = new SolidColorBrush(_pal.TextPrimary);
        foreach (var t in _secondaryTexts) t.Foreground = new SolidColorBrush(_pal.TextSecondary);

        _themeBtnIcon.Text = dark ? "\uE706" : "\uE708";
        _themeBtnIcon.Foreground = new SolidColorBrush(_pal.TextPrimary);
        _themeBtnLabel.Text = dark ? "浅色毛玻璃" : "深色毛玻璃";
        _themeBtnLabel.Foreground = new SolidColorBrush(_pal.TextPrimary);

        _toastBanner.Background = new SolidColorBrush(dark ? WpfColor.FromArgb(230, 26, 32, 48) : WpfColor.FromArgb(238, 255, 255, 255));
        _toastBanner.BorderBrush = new SolidColorBrush(_pal.CardBorder);
        _toastBanner.BorderThickness = new Thickness(1);
        _toastText.Foreground = new SolidColorBrush(_pal.TextPrimary);

        UpdateNavHighlight();
        RefreshAllUI();
    }

    private void ReapplyTaggedStyles(DependencyObject parent)
    {
        int count = VisualTreeHelper.GetChildrenCount(parent);
        for (int i = 0; i < count; i++)
        {
            var child = VisualTreeHelper.GetChild(parent, i);
            if (child is WpfButton btn && btn.Tag is string key && Resources.MergedDictionaries.Count > 0)
            {
                if (Resources.MergedDictionaries[0].Contains(key))
                    btn.Style = (Style)Resources.MergedDictionaries[0][key];
            }
            ReapplyTaggedStyles(child);
        }
    }

    // =========================================================================
    // Data Binding & Refresh
    // =========================================================================

    public void RefreshAllUI()
    {
        var snap = _core.GetDashboardSnapshot();
        _stTotal.Text = snap.Total.ToString();
        _stLocal.Text = snap.Local.ToString();
        _stCloud.Text = snap.Cloud.ToString();
        _stWatched.Text = snap.Watched.ToString();
        _lanAddrText.Text = $"http://{LanDiscovery.GetPrimaryLanIp()}:{ServerCore.ServerPort}";

        _ffmpegBadge.Text = _core.HasFfmpeg ? "FFmpeg: 已就绪" : "FFmpeg: 未检测到";
        _ffmpegBadge.Foreground = new SolidColorBrush(_core.HasFfmpeg ? _pal.Success : _pal.TextSecondary);
        _rcloneBadge.Text = _core.HasRclone ? "Rclone: 已就绪" : "Rclone: 自动下载中";
        _rcloneBadge.Foreground = new SolidColorBrush(_core.HasRclone ? _pal.Success : _pal.TextSecondary);

        // Local directory rows
        _localDirList.Children.Clear();
        if (snap.RootDirs.Count == 0)
        {
            _localDirList.Children.Add(MakeEmptyHint("尚未添加本地视频目录"));
        }
        else
        {
            foreach (var dir in snap.RootDirs)
            {
                var row = MakeItemCard("\uE8B7", dir, "本地监控目录", "移除", () =>
                {
                    _core.RemoveLocalDir(dir);
                    ShowToast("已移除本地目录");
                });
                _localDirList.Children.Add(row);
            }
        }

        // Rclone config rows
        _rcConfigList.Children.Clear();
        if (snap.Configs.Count == 0)
        {
            _rcConfigList.Children.Add(MakeEmptyHint("尚未添加 rclone.conf 配置，可在上方导入或点击「探测本机 .conf」"));
        }
        else
        {
            foreach (var cfg in snap.Configs)
            {
                var card = new Border
                {
                    CornerRadius = new CornerRadius(11),
                    Background = new SolidColorBrush(_pal.SubCardBg),
                    BorderBrush = new SolidColorBrush(_pal.CardBorder),
                    BorderThickness = new Thickness(1),
                    Padding = new Thickness(12, 10, 12, 10)
                };
                var dp = new DockPanel();

                var btns = new GapStackPanel { Orientation = WpfOrientation.Horizontal, Spacing = 6, VerticalAlignment = WpfVerticalAlignment.Center };
                var brwBtn = new WpfButton { Content = "浏览选目录", Tag = "PrimaryButton" };
                brwBtn.Click += async (_, _) => await OpenCloudBrowserAsync(cfg);
                var editBtn = new WpfButton { Content = "改代理" };
                editBtn.Click += (_, _) => LoadConfigIntoForm(cfg);
                var delBtn = new WpfButton { Content = "删除", Tag = "DangerButton" };
                delBtn.Click += (_, _) =>
                {
                    _core.DeleteRcloneConfig(cfg.Id);
                    if (_browseConfig?.Id == cfg.Id) _cloudBrowserPanel.Visibility = Visibility.Collapsed;
                    ShowToast("已删除配置");
                };
                ApplyStyleIfFound(brwBtn, "PrimaryButton");
                ApplyStyleIfFound(delBtn, "DangerButton");
                btns.Children.Add(brwBtn);
                btns.Children.Add(editBtn);
                btns.Children.Add(delBtn);
                DockPanel.SetDock(btns, Dock.Right);
                dp.Children.Add(btns);

                var left = new GapStackPanel { Spacing = 3, VerticalAlignment = WpfVerticalAlignment.Center };
                var titleRow = new GapStackPanel { Orientation = WpfOrientation.Horizontal, Spacing = 8 };
                titleRow.Children.Add(MakeGlyph("\uE753", 14, new SolidColorBrush(_pal.Accent)));
                titleRow.Children.Add(new TextBlock { Text = cfg.Name, FontSize = 13, FontWeight = FontWeights.Bold, Foreground = new SolidColorBrush(_pal.TextPrimary) });
                var proxyBadge = new Border
                {
                    CornerRadius = new CornerRadius(6),
                    Padding = new Thickness(7, 2, 7, 2),
                    Background = new SolidColorBrush(string.IsNullOrWhiteSpace(cfg.Proxy) ? _pal.AccentSoft : _pal.SuccessSoft)
                };
                proxyBadge.Child = new TextBlock
                {
                    Text = string.IsNullOrWhiteSpace(cfg.Proxy) ? "直连" : "代理: " + cfg.Proxy,
                    FontSize = 10.5,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = new SolidColorBrush(string.IsNullOrWhiteSpace(cfg.Proxy) ? _pal.Accent : _pal.Success)
                };
                titleRow.Children.Add(proxyBadge);
                left.Children.Add(titleRow);

                left.Children.Add(new TextBlock
                {
                    Text = cfg.ConfigPath,
                    FontSize = 11,
                    Foreground = new SolidColorBrush(_pal.TextSecondary),
                    TextTrimming = TextTrimming.CharacterEllipsis
                });
                dp.Children.Add(left);
                card.Child = dp;
                _rcConfigList.Children.Add(card);
            }
        }

        // Selected cloud sources
        _rcSourceList.Children.Clear();
        if (snap.Sources.Count == 0)
        {
            _rcSourceList.Children.Add(MakeEmptyHint("尚未选择网盘视频目录"));
        }
        else
        {
            var cfgById = snap.Configs.ToDictionary(c => c.Id);
            foreach (var src in snap.Sources)
            {
                string proxyInfo = cfgById.TryGetValue(src.ConfigId, out var c) && !string.IsNullOrWhiteSpace(c.Proxy)
                    ? c.Proxy
                    : "直连";
                var row = MakeItemCard("\uE753", src.Label, $"{src.Remote}:/{src.RemotePath}  ·  {proxyInfo}", "移除", () =>
                {
                    _core.RemoveRcloneSource(src.Id);
                    ShowToast("已移除网盘目录");
                });
                _rcSourceList.Children.Add(row);
            }
        }

        // System & External Tool Updaters UI (Rclone + FFmpeg)
        var up = _core.Rclone.GetUpdaterStatus();
        BindUpdaterCard(up, "rclone.exe", _upPathDesc, _upCurVer, _upLatestVer, _upStageText, _upProgressTrack, _upProgressFill, _upErrText, _btnCheckUp, _btnRunUp);

        var ff = _core.Ffmpeg.GetUpdaterStatus();
        BindUpdaterCard(ff, "ffmpeg.exe", _ffPathDesc, _ffCurVer, _ffLatestVer, _ffStageText, _ffProgressTrack, _ffProgressFill, _ffErrText, _btnCheckFf, _btnRunFf);

        _chkRcloneAutoUp.IsChecked = up.AutoUpdate;
        if (!_upProxyInput.IsKeyboardFocused) _upProxyInput.Text = up.UpdateProxy;
        _chkWinAutoStart.IsChecked = _core.IsAutoStartEnabled();
    }

    private static void BindUpdaterCard(
        RcloneUpdaterStatus st, string toolName,
        TextBlock pathDesc, TextBlock curVer, TextBlock latestVer, TextBlock stageText,
        Grid progressTrack, Border progressFill, TextBlock errText,
        WpfButton btnCheck, WpfButton btnRun)
    {
        pathDesc.Text = string.IsNullOrEmpty(st.InstalledPath)
            ? $"当前未检测到 {toolName}（托管路径: {st.ManagedPath}）"
            : $"当前生效: {st.InstalledPath}";
        curVer.Text = string.IsNullOrEmpty(st.InstalledVersion) ? "未安装" : st.InstalledVersion;
        latestVer.Text = string.IsNullOrEmpty(st.LatestVersion) ? "点击检查" : st.LatestVersion;
        stageText.Text = string.IsNullOrEmpty(st.Stage) ? "就绪" : st.Stage;
        btnCheck.IsEnabled = !st.Busy;
        btnRun.IsEnabled = !st.Busy;

        double trackW = progressTrack.ActualWidth > 10 ? progressTrack.ActualWidth : 640;
        progressFill.Width = trackW * Math.Clamp(st.Progress, 0, 100) / 100.0;

        if (!string.IsNullOrEmpty(st.LastError))
        {
            errText.Text = "错误: " + st.LastError;
            errText.Visibility = Visibility.Visible;
        }
        else
        {
            errText.Visibility = Visibility.Collapsed;
        }
    }

    private void PopulateDetectedConfs()
    {
        var list = _core.Rclone.DetectLocalConfFiles();
        _detectedConfWrap.Children.Clear();
        if (list.Count == 0)
        {
            _detectedConfWrap.Visibility = Visibility.Collapsed;
            ShowToast("未探测到 .conf 文件，请点击「选择 .conf 文件...」");
            return;
        }
        _detectedConfWrap.Visibility = Visibility.Visible;
        var hint = new TextBlock { Text = "探测到配置: ", FontSize = 11.5, Foreground = new SolidColorBrush(_pal.TextSecondary), VerticalAlignment = WpfVerticalAlignment.Center, Margin = new Thickness(0, 0, 6, 4) };
        _detectedConfWrap.Children.Add(hint);
        foreach (var path in list)
        {
            var btn = new WpfButton { Content = System.IO.Path.GetFileName(path), Margin = new Thickness(0, 0, 6, 4), Padding = new Thickness(10, 4, 10, 4) };
            btn.Click += (_, _) =>
            {
                _rcConfInput.Text = path;
                if (string.IsNullOrWhiteSpace(_rcNameInput.Text))
                    _rcNameInput.Text = System.IO.Path.GetFileNameWithoutExtension(path);
            };
            _detectedConfWrap.Children.Add(btn);
        }
    }

    private void LoadConfigIntoForm(RcloneConfig cfg)
    {
        _editingConfigId = cfg.Id;
        _rcNameInput.Text = cfg.Name;
        _rcProxyInput.Text = cfg.Proxy;
        _rcConfInput.Text = cfg.ConfigPath;
        _rcExeInput.Text = cfg.RcloneExe;
        _rcFormTitle.Text = "编辑 Rclone 配置: " + cfg.Name;
        _rcSaveBtn.Content = "保存修改";
        _rcCancelBtn.Visibility = Visibility.Visible;
    }

    private void ResetRcloneForm()
    {
        _editingConfigId = null;
        _rcNameInput.Text = "";
        _rcProxyInput.Text = "";
        _rcConfInput.Text = "";
        _rcExeInput.Text = "";
        _rcFormTitle.Text = "添加 Rclone 配置";
        _rcSaveBtn.Content = "添加配置";
        _rcCancelBtn.Visibility = Visibility.Collapsed;
    }

    private async Task OpenCloudBrowserAsync(RcloneConfig cfg)
    {
        _browseConfig = cfg;
        _browsePath = "";
        _browseRemote = "";
        _brwTitle.Text = $"浏览网盘 · {cfg.Name} ({(string.IsNullOrWhiteSpace(cfg.Proxy) ? "直连" : "代理: " + cfg.Proxy)})";
        _cloudBrowserPanel.Visibility = Visibility.Visible;
        _brwStatusText.Text = "正在解析配置文件节点...";
        _brwDirList.Children.Clear();

        var (ok, remotes, err) = await _core.Rclone.ParseRemotesAsync(cfg);
        if (!ok || remotes.Count == 0)
        {
            _brwStatusText.Text = string.IsNullOrEmpty(err) ? "未在配置中找到可用节点" : err;
            return;
        }

        _browseRemotes = remotes;
        _suppressComboEvent = true;
        _brwRemoteCombo.Items.Clear();
        foreach (var r in remotes)
            _brwRemoteCombo.Items.Add(string.IsNullOrEmpty(r.Type) ? r.Name : $"{r.Name} ({r.Type})");
        _brwRemoteCombo.SelectedIndex = 0;
        _suppressComboEvent = false;

        _browseRemote = remotes[0].Name;
        await LoadCloudDirAsync("");
    }

    private async Task LoadCloudDirAsync(string subPath)
    {
        if (_browseConfig == null || string.IsNullOrEmpty(_browseRemote)) return;
        _browsePath = subPath.Trim('/');
        _brwPathText.Text = $"{_browseRemote}:/{_browsePath}";
        _brwStatusText.Text = "正在读取网盘目录...";
        _brwDirList.Children.Clear();

        var (ok, entries, err) = await _core.Rclone.BrowseDirAsync(_browseConfig, _browseRemote, _browsePath);
        if (!ok)
        {
            _brwStatusText.Text = "读取失败: " + err;
            return;
        }

        _browseEntries = entries;
        _brwStatusText.Text = entries.Count == 0
            ? "无下级子文件夹，可直接点击上方「添加当前目录」"
            : $"共 {entries.Count} 个子文件夹（点击进入，或直接点右侧「选用」）";

        foreach (var e in entries)
        {
            var row = new Border
            {
                CornerRadius = new CornerRadius(9),
                Background = new SolidColorBrush(_pal.CardBg),
                BorderBrush = new SolidColorBrush(_pal.CardBorder),
                BorderThickness = new Thickness(1),
                Padding = new Thickness(10, 7, 10, 7),
                Cursor = System.Windows.Input.Cursors.Hand
            };
            var dp = new DockPanel();
            var pickBtn = new WpfButton { Content = "选用", Tag = "PrimaryButton", Padding = new Thickness(10, 4, 10, 4) };
            ApplyStyleIfFound(pickBtn, "PrimaryButton");
            pickBtn.Click += (_, ev) =>
            {
                ev.Handled = true;
                var lbl = $"{_browseConfig.Name} · {e.Name}";
                var (added, aErr) = _core.AddRcloneSource(_browseConfig.Id, _browseRemote, e.Path, lbl);
                ShowToast(added ? $"已添加网盘目录「{lbl}」" : aErr);
            };
            DockPanel.SetDock(pickBtn, Dock.Right);
            dp.Children.Add(pickBtn);

            var left = new GapStackPanel { Orientation = WpfOrientation.Horizontal, Spacing = 8, VerticalAlignment = WpfVerticalAlignment.Center };
            left.Children.Add(MakeGlyph("\uE8B7", 14, new SolidColorBrush(_pal.Accent)));
            left.Children.Add(new TextBlock { Text = e.Name, FontSize = 12.5, FontWeight = FontWeights.SemiBold, Foreground = new SolidColorBrush(_pal.TextPrimary) });
            dp.Children.Add(left);
            row.Child = dp;
            row.MouseLeftButtonUp += async (_, _) => await LoadCloudDirAsync(e.Path);
            _brwDirList.Children.Add(row);
        }
    }

    // =========================================================================
    // UI Factory Helpers (Zero Emoji, Fluent Vector Glyphs Only)
    // =========================================================================

    private void ApplyStyleIfFound(WpfButton btn, string key)
    {
        if (Resources.MergedDictionaries.Count > 0 && Resources.MergedDictionaries[0].Contains(key))
            btn.Style = (Style)Resources.MergedDictionaries[0][key];
    }

    private TextBlock MakeGlyph(string glyph, double size, System.Windows.Media.Brush? color = null)
    {
        var tb = new TextBlock
        {
            Text = glyph,
            FontFamily = IconFont,
            FontSize = size,
            VerticalAlignment = WpfVerticalAlignment.Center
        };
        if (color != null) tb.Foreground = color;
        else _primaryTexts.Add(tb);
        return tb;
    }

    private DockPanel MakePageHeader(string title, string subtitle, string actionTitle, Func<Task> onAction)
    {
        var dp = new DockPanel { Margin = new Thickness(0, 0, 0, 2) };
        var btn = new WpfButton { Content = actionTitle, Tag = "PrimaryButton", VerticalAlignment = WpfVerticalAlignment.Center };
        btn.Click += async (_, _) => await onAction();
        DockPanel.SetDock(btn, Dock.Right);
        dp.Children.Add(btn);

        var sp = new GapStackPanel { Spacing = 2 };
        var t = new TextBlock { Text = title, FontSize = 20, FontWeight = FontWeights.Bold };
        var s = new TextBlock { Text = subtitle, FontSize = 12 };
        _primaryTexts.Add(t);
        _secondaryTexts.Add(s);
        sp.Children.Add(t);
        sp.Children.Add(s);
        dp.Children.Add(sp);
        return dp;
    }

    private Border MakeCardContainer()
    {
        var b = new Border
        {
            CornerRadius = new CornerRadius(14),
            BorderThickness = new Thickness(1),
            Padding = new Thickness(16, 14, 16, 14)
        };
        _themedCards.Add(b);
        return b;
    }

    private Border MakeSubCard()
    {
        var b = new Border
        {
            CornerRadius = new CornerRadius(10),
            BorderThickness = new Thickness(1)
        };
        _themedSubCards.Add(b);
        return b;
    }

    private Border MakeCard(string title, string subtitle, UIElement body)
    {
        var card = MakeCardContainer();
        var sp = new GapStackPanel { Spacing = 10 };
        var hdr = new GapStackPanel { Spacing = 2 };
        var t = new TextBlock { Text = title, FontSize = 14, FontWeight = FontWeights.Bold };
        var s = new TextBlock { Text = subtitle, FontSize = 11.5 };
        _primaryTexts.Add(t);
        _secondaryTexts.Add(s);
        hdr.Children.Add(t);
        hdr.Children.Add(s);
        sp.Children.Add(hdr);
        sp.Children.Add(body);
        card.Child = sp;
        return card;
    }

    private GapStackPanel MakeField(string label, UIElement input)
    {
        var sp = new GapStackPanel { Spacing = 5 };
        var lbl = new TextBlock { Text = label, FontSize = 11.5, FontWeight = FontWeights.SemiBold };
        _secondaryTexts.Add(lbl);
        sp.Children.Add(lbl);
        sp.Children.Add(input);
        return sp;
    }

    private Border MakeBadge(TextBlock tb)
    {
        tb.FontSize = 11.5;
        tb.FontWeight = FontWeights.SemiBold;
        var b = MakeSubCard();
        b.CornerRadius = new CornerRadius(8);
        b.Padding = new Thickness(10, 5, 10, 5);
        b.Margin = new Thickness(0, 0, 8, 6);
        b.Child = tb;
        return b;
    }

    private Border MakeItemCard(string glyph, string title, string sub, string actionText, Action onAction)
    {
        var card = new Border
        {
            CornerRadius = new CornerRadius(11),
            Background = new SolidColorBrush(_pal.SubCardBg),
            BorderBrush = new SolidColorBrush(_pal.CardBorder),
            BorderThickness = new Thickness(1),
            Padding = new Thickness(12, 9, 12, 9)
        };
        var dp = new DockPanel();
        var btn = new WpfButton { Content = actionText, Tag = "DangerButton", VerticalAlignment = WpfVerticalAlignment.Center };
        ApplyStyleIfFound(btn, "DangerButton");
        btn.Click += (_, _) => onAction();
        DockPanel.SetDock(btn, Dock.Right);
        dp.Children.Add(btn);

        var row = new GapStackPanel { Orientation = WpfOrientation.Horizontal, Spacing = 10, VerticalAlignment = WpfVerticalAlignment.Center };
        row.Children.Add(MakeGlyph(glyph, 15, new SolidColorBrush(_pal.Accent)));
        var txt = new GapStackPanel { Spacing = 2 };
        txt.Children.Add(new TextBlock { Text = title, FontSize = 13, FontWeight = FontWeights.SemiBold, Foreground = new SolidColorBrush(_pal.TextPrimary) });
        txt.Children.Add(new TextBlock { Text = sub, FontSize = 11, Foreground = new SolidColorBrush(_pal.TextSecondary) });
        row.Children.Add(txt);
        dp.Children.Add(row);
        card.Child = dp;
        return card;
    }

    private TextBlock MakeEmptyHint(string msg) => new()
    {
        Text = msg,
        FontSize = 12,
        Foreground = new SolidColorBrush(_pal.TextSecondary),
        Margin = new Thickness(2, 6, 2, 6)
    };

    private async void ShowToast(string msg)
    {
        _toastCts?.Cancel();
        _toastCts = new CancellationTokenSource();
        var token = _toastCts.Token;

        _toastText.Text = msg;
        _toastBanner.Visibility = Visibility.Visible;
        try
        {
            await Task.Delay(2400, token);
            _toastBanner.Visibility = Visibility.Collapsed;
        }
        catch { }
    }
}
