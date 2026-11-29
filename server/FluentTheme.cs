using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Interop;
using System.Windows.Markup;
using System.Windows.Media;
using Color = System.Windows.Media.Color;

namespace SpatialPlayServer;

public sealed class GapStackPanel : System.Windows.Controls.StackPanel
{
    public double Spacing { get; set; }

    protected override System.Windows.Size MeasureOverride(System.Windows.Size constraint)
    {
        bool horiz = Orientation == System.Windows.Controls.Orientation.Horizontal;
        double totalPrimary = 0;
        double maxSecondary = 0;
        int visibleCount = 0;

        var childConstraint = horiz
            ? new System.Windows.Size(double.PositiveInfinity, constraint.Height)
            : new System.Windows.Size(constraint.Width, double.PositiveInfinity);

        foreach (UIElement child in InternalChildren)
        {
            if (child.Visibility == Visibility.Collapsed) continue;
            child.Measure(childConstraint);
            if (visibleCount > 0) totalPrimary += Spacing;
            if (horiz)
            {
                totalPrimary += child.DesiredSize.Width;
                if (child.DesiredSize.Height > maxSecondary) maxSecondary = child.DesiredSize.Height;
            }
            else
            {
                totalPrimary += child.DesiredSize.Height;
                if (child.DesiredSize.Width > maxSecondary) maxSecondary = child.DesiredSize.Width;
            }
            visibleCount++;
        }

        return horiz
            ? new System.Windows.Size(Math.Min(totalPrimary, constraint.Width), Math.Min(maxSecondary, constraint.Height))
            : new System.Windows.Size(Math.Min(maxSecondary, constraint.Width), Math.Min(totalPrimary, constraint.Height));
    }

    protected override System.Windows.Size ArrangeOverride(System.Windows.Size arrangeSize)
    {
        bool horiz = Orientation == System.Windows.Controls.Orientation.Horizontal;
        double offset = 0;
        int visibleCount = 0;

        foreach (UIElement child in InternalChildren)
        {
            if (child.Visibility == Visibility.Collapsed) continue;
            if (visibleCount > 0) offset += Spacing;
            if (horiz)
            {
                child.Arrange(new Rect(offset, 0, child.DesiredSize.Width, arrangeSize.Height));
                offset += child.DesiredSize.Width;
            }
            else
            {
                child.Arrange(new Rect(0, offset, arrangeSize.Width, child.DesiredSize.Height));
                offset += child.DesiredSize.Height;
            }
            visibleCount++;
        }

        return arrangeSize;
    }
}

public static class FluentTheme
{
    [StructLayout(LayoutKind.Sequential)]
    private struct Margins { public int Left, Right, Top, Bottom; }

    [DllImport("dwmapi.dll")]
    private static extern int DwmExtendFrameIntoClientArea(IntPtr hwnd, ref Margins margins);

    [DllImport("dwmapi.dll")]
    private static extern int DwmSetWindowAttribute(IntPtr hwnd, int attr, ref int attrValue, int attrSize);

    [DllImport("user32.dll", EntryPoint = "GetWindowLong")]
    private static extern int GetWindowLong32(IntPtr hWnd, int nIndex);

    [DllImport("user32.dll", EntryPoint = "GetWindowLongPtr")]
    private static extern IntPtr GetWindowLongPtr64(IntPtr hWnd, int nIndex);

    [DllImport("user32.dll", EntryPoint = "SetWindowLong")]
    private static extern int SetWindowLong32(IntPtr hWnd, int nIndex, int dwNewLong);

    [DllImport("user32.dll", EntryPoint = "SetWindowLongPtr")]
    private static extern IntPtr SetWindowLongPtr64(IntPtr hWnd, int nIndex, IntPtr dwNewLong);

    private const int GwlStyle = -16;
    private const long WsSysMenu = 0x00080000L;

    public static void RemoveNativeSysMenuButtons(IntPtr hwnd)
    {
        if (hwnd == IntPtr.Zero) return;
        if (IntPtr.Size == 8)
        {
            long style = GetWindowLongPtr64(hwnd, GwlStyle).ToInt64();
            SetWindowLongPtr64(hwnd, GwlStyle, new IntPtr(style & ~WsSysMenu));
        }
        else
        {
            int style = GetWindowLong32(hwnd, GwlStyle);
            SetWindowLong32(hwnd, GwlStyle, style & ~(int)WsSysMenu);
        }
    }

    public static void ApplyWin11Acrylic(Window window, bool dark)
    {
        var hwnd = new WindowInteropHelper(window).Handle;
        if (hwnd == IntPtr.Zero) return;

        var src = HwndSource.FromHwnd(hwnd);
        if (src?.CompositionTarget != null)
        {
            src.CompositionTarget.BackgroundColor = Colors.Transparent;
        }

        var margins = new Margins { Left = -1, Right = -1, Top = -1, Bottom = -1 };
        DwmExtendFrameIntoClientArea(hwnd, ref margins);

        int darkFlag = dark ? 1 : 0;
        DwmSetWindowAttribute(hwnd, 20, ref darkFlag, sizeof(int));

        int cornerPref = 2; // DWMWCP_ROUND
        DwmSetWindowAttribute(hwnd, 33, ref cornerPref, sizeof(int));

        int backdropType = 3; // DWMSBT_TRANSIENTWINDOW (Win11 Start Menu Acrylic Blur)
        DwmSetWindowAttribute(hwnd, 38, ref backdropType, sizeof(int));

        RemoveNativeSysMenuButtons(hwnd);
    }

    public static void UpdateDwmDarkMode(Window window, bool dark)
    {
        var hwnd = new WindowInteropHelper(window).Handle;
        if (hwnd == IntPtr.Zero) return;
        int darkFlag = dark ? 1 : 0;
        DwmSetWindowAttribute(hwnd, 20, ref darkFlag, sizeof(int));
    }

    public sealed record ThemePalette(
        Color RootGlass,
        Color SidebarBg,
        Color CardBg,
        Color CardBorder,
        Color SubCardBg,
        Color TextPrimary,
        Color TextSecondary,
        Color Accent,
        Color AccentSoft,
        Color Success,
        Color SuccessSoft,
        Color Danger,
        Color DangerSoft
    );

    public static ThemePalette GetPalette(bool dark) => dark
        ? new ThemePalette(
            RootGlass: Color.FromArgb(28, 12, 15, 24),
            SidebarBg: Color.FromArgb(95, 16, 20, 32),
            CardBg: Color.FromArgb(128, 24, 29, 44),
            CardBorder: Color.FromArgb(46, 255, 255, 255),
            SubCardBg: Color.FromArgb(96, 15, 19, 30),
            TextPrimary: Color.FromRgb(244, 246, 251),
            TextSecondary: Color.FromArgb(170, 224, 232, 250),
            Accent: Color.FromRgb(96, 174, 255),
            AccentSoft: Color.FromArgb(52, 79, 156, 255),
            Success: Color.FromRgb(64, 219, 156),
            SuccessSoft: Color.FromArgb(42, 56, 217, 150),
            Danger: Color.FromRgb(255, 107, 129),
            DangerSoft: Color.FromArgb(46, 255, 84, 112))
        : new ThemePalette(
            RootGlass: Color.FromArgb(22, 255, 255, 255),
            SidebarBg: Color.FromArgb(92, 248, 250, 255),
            CardBg: Color.FromArgb(148, 255, 255, 255),
            CardBorder: Color.FromArgb(72, 15, 23, 42),
            SubCardBg: Color.FromArgb(125, 244, 247, 252),
            TextPrimary: Color.FromRgb(24, 28, 36),
            TextSecondary: Color.FromRgb(92, 102, 120),
            Accent: Color.FromRgb(0, 103, 192),
            AccentSoft: Color.FromArgb(36, 0, 103, 192),
            Success: Color.FromRgb(15, 138, 84),
            SuccessSoft: Color.FromArgb(34, 15, 138, 84),
            Danger: Color.FromRgb(208, 45, 72),
            DangerSoft: Color.FromArgb(30, 208, 45, 72));

    /// <summary>
    /// Generates crash-proof Fluent WPF ControlTemplates using literal hex color strings inside Triggers
    /// (NO {DynamicResource} inside ControlTemplate.Triggers; NO {TemplateBinding} on read-only properties).
    /// </summary>
    public static ResourceDictionary BuildFluentResourceDictionary(bool dark)
    {
        string text = dark ? "#F4F6FB" : "#181C24";
        string subText = dark ? "#B4C0D8" : "#5C6678";
        string btnBg = dark ? "#24FFFFFF" : "#AAFFFFFF";
        string btnHover = dark ? "#38FFFFFF" : "#DDFFFFFF";
        string btnPress = dark ? "#1AFFFFFF" : "#88E6ECF5";
        string btnBorder = dark ? "#38FFFFFF" : "#35101828";

        string accentBg = dark ? "#3B82F6" : "#0067C0";
        string accentHover = dark ? "#5394FF" : "#0078D4";
        string accentPress = dark ? "#2563EB" : "#005A9E";

        string dangerBg = dark ? "#30FF5470" : "#1FD02D48";
        string dangerHover = dark ? "#4AFF5470" : "#34D02D48";
        string dangerFg = dark ? "#FF8DA0" : "#C4223D";

        string inputBg = dark ? "#580A0D16" : "#CCFFFFFF";
        string inputBorder = dark ? "#40FFFFFF" : "#44101828";
        string inputFocus = dark ? "#60AEFF" : "#0067C0";

        string toggleOffBg = dark ? "#38FFFFFF" : "#48181C24";
        string toggleOnBg = dark ? "#3B82F6" : "#0067C0";
        string thumbColor = "#FFFFFF";

        string popupBg = dark ? "#F2181D2B" : "#F5FFFFFF";
        string itemHover = dark ? "#2C60AEFF" : "#220067C0";
        string scrollThumb = dark ? "#44FFFFFF" : "#3C181C24";

        string xaml = $@"
<ResourceDictionary xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation'
                    xmlns:x='http://schemas.microsoft.com/winfx/2006/xaml'>

  <!-- Default Capsule Button -->
  <Style TargetType='Button'>
    <Setter Property='Foreground' Value='{text}'/>
    <Setter Property='Background' Value='{btnBg}'/>
    <Setter Property='BorderBrush' Value='{btnBorder}'/>
    <Setter Property='BorderThickness' Value='1'/>
    <Setter Property='Padding' Value='13,7'/>
    <Setter Property='FontFamily' Value='Segoe UI Variable Text, Microsoft YaHei UI, Segoe UI'/>
    <Setter Property='FontSize' Value='12.5'/>
    <Setter Property='FontWeight' Value='SemiBold'/>
    <Setter Property='Cursor' Value='Hand'/>
    <Setter Property='Template'>
      <Setter.Value>
        <ControlTemplate TargetType='Button'>
          <Border x:Name='bd' CornerRadius='10' Background='{{TemplateBinding Background}}' BorderBrush='{{TemplateBinding BorderBrush}}' BorderThickness='{{TemplateBinding BorderThickness}}' Padding='{{TemplateBinding Padding}}'>
            <ContentPresenter HorizontalAlignment='Center' VerticalAlignment='Center'/>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property='IsMouseOver' Value='True'>
              <Setter TargetName='bd' Property='Background' Value='{btnHover}'/>
            </Trigger>
            <Trigger Property='IsPressed' Value='True'>
              <Setter TargetName='bd' Property='Background' Value='{btnPress}'/>
            </Trigger>
            <Trigger Property='IsEnabled' Value='False'>
              <Setter Property='Opacity' Value='0.45'/>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <!-- Primary Accent Button -->
  <Style x:Key='PrimaryButton' TargetType='Button'>
    <Setter Property='Foreground' Value='#FFFFFF'/>
    <Setter Property='Background' Value='{accentBg}'/>
    <Setter Property='BorderThickness' Value='0'/>
    <Setter Property='Padding' Value='14,7'/>
    <Setter Property='FontFamily' Value='Segoe UI Variable Text, Microsoft YaHei UI, Segoe UI'/>
    <Setter Property='FontSize' Value='12.5'/>
    <Setter Property='FontWeight' Value='SemiBold'/>
    <Setter Property='Cursor' Value='Hand'/>
    <Setter Property='Template'>
      <Setter.Value>
        <ControlTemplate TargetType='Button'>
          <Border x:Name='bd' CornerRadius='10' Background='{{TemplateBinding Background}}' Padding='{{TemplateBinding Padding}}'>
            <ContentPresenter HorizontalAlignment='Center' VerticalAlignment='Center'/>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property='IsMouseOver' Value='True'>
              <Setter TargetName='bd' Property='Background' Value='{accentHover}'/>
            </Trigger>
            <Trigger Property='IsPressed' Value='True'>
              <Setter TargetName='bd' Property='Background' Value='{accentPress}'/>
            </Trigger>
            <Trigger Property='IsEnabled' Value='False'>
              <Setter Property='Opacity' Value='0.45'/>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <!-- Danger Button -->
  <Style x:Key='DangerButton' TargetType='Button'>
    <Setter Property='Foreground' Value='{dangerFg}'/>
    <Setter Property='Background' Value='{dangerBg}'/>
    <Setter Property='BorderThickness' Value='0'/>
    <Setter Property='Padding' Value='12,6'/>
    <Setter Property='FontFamily' Value='Segoe UI Variable Text, Microsoft YaHei UI, Segoe UI'/>
    <Setter Property='FontSize' Value='12'/>
    <Setter Property='FontWeight' Value='SemiBold'/>
    <Setter Property='Cursor' Value='Hand'/>
    <Setter Property='Template'>
      <Setter.Value>
        <ControlTemplate TargetType='Button'>
          <Border x:Name='bd' CornerRadius='9' Background='{{TemplateBinding Background}}' Padding='{{TemplateBinding Padding}}'>
            <ContentPresenter HorizontalAlignment='Center' VerticalAlignment='Center'/>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property='IsMouseOver' Value='True'>
              <Setter TargetName='bd' Property='Background' Value='{dangerHover}'/>
            </Trigger>
            <Trigger Property='IsEnabled' Value='False'>
              <Setter Property='Opacity' Value='0.45'/>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <!-- Titlebar Pill Button -->
  <Style x:Key='TitlePillButton' TargetType='Button'>
    <Setter Property='Foreground' Value='{text}'/>
    <Setter Property='Background' Value='Transparent'/>
    <Setter Property='BorderThickness' Value='0'/>
    <Setter Property='Padding' Value='10,6'/>
    <Setter Property='Cursor' Value='Hand'/>
    <Setter Property='Template'>
      <Setter.Value>
        <ControlTemplate TargetType='Button'>
          <Border x:Name='bd' CornerRadius='14' Background='{{TemplateBinding Background}}' Padding='{{TemplateBinding Padding}}'>
            <ContentPresenter HorizontalAlignment='Center' VerticalAlignment='Center'/>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property='IsMouseOver' Value='True'>
              <Setter TargetName='bd' Property='Background' Value='{btnHover}'/>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <!-- Fluent TextBox -->
  <Style TargetType='TextBox'>
    <Setter Property='Foreground' Value='{text}'/>
    <Setter Property='CaretBrush' Value='{inputFocus}'/>
    <Setter Property='Background' Value='{inputBg}'/>
    <Setter Property='BorderBrush' Value='{inputBorder}'/>
    <Setter Property='BorderThickness' Value='1'/>
    <Setter Property='Padding' Value='10,7'/>
    <Setter Property='FontFamily' Value='Segoe UI Variable Text, Microsoft YaHei UI, Segoe UI'/>
    <Setter Property='FontSize' Value='12.5'/>
    <Setter Property='Template'>
      <Setter.Value>
        <ControlTemplate TargetType='TextBox'>
          <Border x:Name='bd' CornerRadius='9' Background='{{TemplateBinding Background}}' BorderBrush='{{TemplateBinding BorderBrush}}' BorderThickness='{{TemplateBinding BorderThickness}}'>
            <ScrollViewer x:Name='PART_ContentHost' VerticalAlignment='Center'/>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property='IsKeyboardFocused' Value='True'>
              <Setter TargetName='bd' Property='BorderBrush' Value='{inputFocus}'/>
              <Setter TargetName='bd' Property='BorderThickness' Value='1.5'/>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <!-- Win11 ToggleSwitch CheckBox -->
  <Style TargetType='CheckBox'>
    <Setter Property='Foreground' Value='{text}'/>
    <Setter Property='Cursor' Value='Hand'/>
    <Setter Property='Template'>
      <Setter.Value>
        <ControlTemplate TargetType='CheckBox'>
          <StackPanel Orientation='Horizontal' VerticalAlignment='Center'>
            <Border x:Name='track' Width='42' Height='22' CornerRadius='11' Background='{toggleOffBg}' VerticalAlignment='Center'>
              <Ellipse x:Name='thumb' Width='16' Height='16' Fill='{thumbColor}' HorizontalAlignment='Left' Margin='3,0,0,0'/>
            </Border>
            <ContentPresenter Margin='10,0,0,0' VerticalAlignment='Center'/>
          </StackPanel>
          <ControlTemplate.Triggers>
            <Trigger Property='IsChecked' Value='True'>
              <Setter TargetName='track' Property='Background' Value='{toggleOnBg}'/>
              <Setter TargetName='thumb' Property='HorizontalAlignment' Value='Right'/>
              <Setter TargetName='thumb' Property='Margin' Value='0,0,3,0'/>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <!-- Fluent ComboBox (Uses RelativeSource TemplatedParent for read-only SelectionBoxItem & ActualWidth!) -->
  <Style TargetType='ComboBox'>
    <Setter Property='Foreground' Value='{text}'/>
    <Setter Property='Background' Value='{inputBg}'/>
    <Setter Property='BorderBrush' Value='{inputBorder}'/>
    <Setter Property='BorderThickness' Value='1'/>
    <Setter Property='Padding' Value='10,6'/>
    <Setter Property='FontFamily' Value='Segoe UI Variable Text, Microsoft YaHei UI, Segoe UI'/>
    <Setter Property='FontSize' Value='12.5'/>
    <Setter Property='Template'>
      <Setter.Value>
        <ControlTemplate TargetType='ComboBox'>
          <Grid>
            <ToggleButton x:Name='toggle' Focusable='False' IsChecked='{{Binding Path=IsDropDownOpen, Mode=TwoWay, RelativeSource={{RelativeSource TemplatedParent}}}}' ClickMode='Press'>
              <ToggleButton.Template>
                <ControlTemplate TargetType='ToggleButton'>
                  <Border x:Name='bd' CornerRadius='9' Background='{inputBg}' BorderBrush='{inputBorder}' BorderThickness='1' Padding='10,6'>
                    <Grid>
                      <Grid.ColumnDefinitions>
                        <ColumnDefinition Width='*'/>
                        <ColumnDefinition Width='22'/>
                      </Grid.ColumnDefinitions>
                      <TextBlock Grid.Column='1' Text='&#xE70D;' FontFamily='Segoe Fluent Icons, Segoe MDL2 Assets' FontSize='11' Foreground='{subText}' HorizontalAlignment='Center' VerticalAlignment='Center'/>
                    </Grid>
                  </Border>
                </ControlTemplate>
              </ToggleButton.Template>
            </ToggleButton>
            <ContentPresenter IsHitTestVisible='False' Margin='11,6,28,6' VerticalAlignment='Center' HorizontalAlignment='Left'
                              Content='{{Binding Path=SelectionBoxItem, RelativeSource={{RelativeSource TemplatedParent}}}}'
                              ContentTemplate='{{Binding Path=SelectionBoxItemTemplate, RelativeSource={{RelativeSource TemplatedParent}}}}'/>
            <Popup x:Name='PART_Popup' Placement='Bottom' IsOpen='{{Binding Path=IsDropDownOpen, RelativeSource={{RelativeSource TemplatedParent}}}}' AllowsTransparency='True' Focusable='False' PopupAnimation='Fade'>
              <Border Margin='0,4,0,0' MinWidth='{{Binding Path=ActualWidth, RelativeSource={{RelativeSource TemplatedParent}}}}' MaxHeight='240' CornerRadius='11' Background='{popupBg}' BorderBrush='{inputBorder}' BorderThickness='1' Padding='4'>
                <ScrollViewer>
                  <StackPanel IsItemsHost='True'/>
                </ScrollViewer>
              </Border>
            </Popup>
          </Grid>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <Style TargetType='ComboBoxItem'>
    <Setter Property='Foreground' Value='{text}'/>
    <Setter Property='Padding' Value='10,7'/>
    <Setter Property='Template'>
      <Setter.Value>
        <ControlTemplate TargetType='ComboBoxItem'>
          <Border x:Name='bd' CornerRadius='7' Background='Transparent' Padding='{{TemplateBinding Padding}}'>
            <ContentPresenter/>
          </Border>
          <ControlTemplate.Triggers>
            <Trigger Property='IsHighlighted' Value='True'>
              <Setter TargetName='bd' Property='Background' Value='{itemHover}'/>
            </Trigger>
            <Trigger Property='IsSelected' Value='True'>
              <Setter TargetName='bd' Property='Background' Value='{itemHover}'/>
            </Trigger>
          </ControlTemplate.Triggers>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>

  <!-- Thin Fluent ScrollBar -->
  <Style TargetType='ScrollBar'>
    <Setter Property='Width' Value='6'/>
    <Setter Property='Background' Value='Transparent'/>
    <Setter Property='Template'>
      <Setter.Value>
        <ControlTemplate TargetType='ScrollBar'>
          <Grid Background='Transparent'>
            <Track x:Name='PART_Track' IsDirectionReversed='True'>
              <Track.Thumb>
                <Thumb>
                  <Thumb.Template>
                    <ControlTemplate TargetType='Thumb'>
                      <Border CornerRadius='3' Background='{scrollThumb}' Margin='1,0'/>
                    </ControlTemplate>
                  </Thumb.Template>
                </Thumb>
              </Track.Thumb>
            </Track>
          </Grid>
        </ControlTemplate>
      </Setter.Value>
    </Setter>
  </Style>
</ResourceDictionary>";

        return (ResourceDictionary)XamlReader.Parse(xaml);
    }
}
