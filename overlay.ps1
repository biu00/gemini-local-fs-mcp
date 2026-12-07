﻿param(
  [int]$AdminPort = 8788
)

$ErrorActionPreference = "Stop"
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$TokenPath = Join-Path $ScriptDir ".data\overlay.token"

# 单实例互斥锁：防止重复启动多个悬浮守护进程
$MutexCreated = $false
$Mutex = New-Object System.Threading.Mutex($true, "Local\LocalFsMcpOverlayDaemonMutex", [ref]$MutexCreated)
if (-not $MutexCreated) {
  exit 0
}

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Net.Http

# Win32 窗口查找与矩形坐标 API (仅读取窗口外部矩形坐标用于对齐悬浮位置，零注入零修改)
Add-Type @"
using System;
using System.Text;
using System.Runtime.InteropServices;

public class GeminiWindowLocator {
    [StructLayout(LayoutKind.Sequential)]
    public struct RECT {
        public int Left;
        public int Top;
        public int Right;
        public int Bottom;
    }

    public delegate bool EnumWindowsProc(IntPtr hWnd, IntPtr lParam);

    [DllImport("user32.dll")]
    public static extern bool EnumWindows(EnumWindowsProc lpEnumFunc, IntPtr lParam);

    [DllImport("user32.dll")]
    public static extern bool IsWindowVisible(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern bool IsIconic(IntPtr hWnd);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern int GetWindowText(IntPtr hWnd, StringBuilder lpString, int nMaxCount);

    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    public static extern int GetWindowTextLength(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern bool GetWindowRect(IntPtr hWnd, out RECT lpRect);

    [DllImport("dwmapi.dll")]
    public static extern int DwmGetWindowAttribute(IntPtr hwnd, int dwAttribute, out RECT pvAttribute, int cbAttribute);

    [DllImport("user32.dll")]
    public static extern IntPtr GetDC(IntPtr hWnd);

    [DllImport("user32.dll")]
    public static extern int ReleaseDC(IntPtr hWnd, IntPtr hDC);

    [DllImport("gdi32.dll")]
    public static extern uint GetPixel(IntPtr hdc, int nXPos, int nYPos);

    [DllImport("user32.dll")]
    public static extern IntPtr GetForegroundWindow();

    public static bool GetVisibleWindowRect(IntPtr hWnd, out RECT rect) {
        const int DWMWA_EXTENDED_FRAME_BOUNDS = 9;
        if (DwmGetWindowAttribute(hWnd, DWMWA_EXTENDED_FRAME_BOUNDS, out rect, Marshal.SizeOf(typeof(RECT))) == 0) {
            if ((rect.Right - rect.Left) > 0 && (rect.Bottom - rect.Top) > 0) {
                return true;
            }
        }
        return GetWindowRect(hWnd, out rect);
    }

    public static bool TrySampleIsLight(RECT r, out bool isLight) {
        isLight = false;
        int w = r.Right - r.Left;
        int h = r.Bottom - r.Top;
        if (w < 200 || h < 200) return false;
        IntPtr hdc = GetDC(IntPtr.Zero);
        if (hdc == IntPtr.Zero) return false;
        try {
            int[,] pts = new int[,] {
                { r.Right - 36, r.Bottom - 36 },
                { r.Left + Math.Min(90, w / 4), r.Top + Math.Min(72, h / 4) },
                { r.Right - 36, r.Top + Math.Min(72, h / 4) }
            };
            double sumLum = 0;
            int valid = 0;
            for (int i = 0; i < 3; i++) {
                uint px = GetPixel(hdc, pts[i, 0], pts[i, 1]);
                if (px != 0xFFFFFFFF) {
                    int red = (int)(px & 0xFF);
                    int green = (int)((px >> 8) & 0xFF);
                    int blue = (int)((px >> 16) & 0xFF);
                    sumLum += (0.299 * red + 0.587 * green + 0.114 * blue);
                    valid++;
                }
            }
            if (valid > 0) {
                isLight = (sumLum / valid) >= 145.0;
                return true;
            }
        } finally {
            ReleaseDC(IntPtr.Zero, hdc);
        }
        return false;
    }

    public static string GetTitle(IntPtr hWnd) {
        int len = GetWindowTextLength(hWnd);
        if (len <= 0) return "";
        StringBuilder sb = new StringBuilder(len + 1);
        GetWindowText(hWnd, sb, sb.Capacity);
        return sb.ToString();
    }

    public static bool TryFindGeminiRect(IntPtr excludeHwnd, out RECT bestRect) {
        RECT found = new RECT();
        bool hasExact = false;
        bool hasPartial = false;

        // 1. 若当前前台活动窗口标题就是 Gemini，优先吸附当前活动窗口
        IntPtr fg = GetForegroundWindow();
        if (fg != IntPtr.Zero && fg != excludeHwnd && IsWindowVisible(fg) && !IsIconic(fg)) {
            string fgTitle = GetTitle(fg).Trim();
            if (fgTitle.Equals("Gemini", StringComparison.OrdinalIgnoreCase) ||
                fgTitle.StartsWith("Gemini -", StringComparison.OrdinalIgnoreCase) ||
                fgTitle.Contains("Google Gemini")) {
                if (GetVisibleWindowRect(fg, out found) && (found.Right - found.Left) > 350) {
                    bestRect = found;
                    return true;
                }
            }
        }

        // 2. 枚举可见顶层窗口寻找 Gemini 客户端或网页窗口
        RECT exactRect = new RECT();
        RECT partialRect = new RECT();

        EnumWindows((hWnd, lParam) => {
            if (hWnd == excludeHwnd || !IsWindowVisible(hWnd) || IsIconic(hWnd)) return true;
            string t = GetTitle(hWnd).Trim();
            if (string.IsNullOrEmpty(t)) return true;

            RECT r;
            if (!GetVisibleWindowRect(hWnd, out r)) return true;
            if ((r.Right - r.Left) < 350 || (r.Bottom - r.Top) < 300) return true;

            if (!hasExact && t.Equals("Gemini", StringComparison.OrdinalIgnoreCase)) {
                exactRect = r;
                hasExact = true;
                return false;
            }
            if (!hasPartial && (t.StartsWith("Gemini -", StringComparison.OrdinalIgnoreCase) ||
                                t.EndsWith("- Gemini", StringComparison.OrdinalIgnoreCase) ||
                                t.Contains("Google Gemini"))) {
                partialRect = r;
                hasPartial = true;
            }
            return true;
        }, IntPtr.Zero);

        if (hasExact) { bestRect = exactRect; return true; }
        if (hasPartial) { bestRect = partialRect; return true; }

        // 3. 回退到当前前台窗口底部
        if (fg != IntPtr.Zero && fg != excludeHwnd && IsWindowVisible(fg) && !IsIconic(fg) && GetVisibleWindowRect(fg, out found)) {
            if ((found.Right - found.Left) > 400 && (found.Bottom - found.Top) > 300) {
                bestRect = found;
                return true;
            }
        }

        bestRect = found;
        return false;
    }
}
"@

[xml]$Xaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="LocalFS Permission Overlay"
        Width="680"
        SizeToContent="Height"
        WindowStyle="None"
        AllowsTransparency="True"
        Background="Transparent"
        Topmost="True"
        ShowInTaskbar="False"
        ShowActivated="False"
        ResizeMode="NoResize"
        FontFamily="Segoe UI Variable Text, Segoe UI, Microsoft YaHei UI">
  <Border Name="OuterCard"
          Margin="12"
          CornerRadius="20"
          Background="#F71E1F20"
          BorderBrush="#333537"
          BorderThickness="1"
          Padding="14,8,14,10">
    <Border.Effect>
      <DropShadowEffect BlurRadius="24" ShadowDepth="6" Opacity="0.45" Color="#000000" />
    </Border.Effect>

    <StackPanel>
      <!-- 顶部标题栏 (支持鼠标拖拽移动 + 关闭收起) -->
      <Grid Name="DragBar" Background="Transparent" Margin="2,0,0,6" Cursor="SizeAll">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*" />
          <ColumnDefinition Width="Auto" />
        </Grid.ColumnDefinitions>
        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
          <Viewbox Width="14" Height="14" Margin="0,0,6,0" VerticalAlignment="Center">
            <Path Data="M12,2 C12.4,7.2 16.8,11.6 22,12 C16.8,12.4 12.4,16.8 12,22 C11.6,16.8 7.2,12.4 2,12 C7.2,11.6 11.6,7.2 12,2 Z">
              <Path.Fill>
                <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
                  <GradientStop Color="#4285F4" Offset="0" />
                  <GradientStop Color="#9B72CB" Offset="0.55" />
                  <GradientStop Color="#D96570" Offset="1" />
                </LinearGradientBrush>
              </Path.Fill>
            </Path>
          </Viewbox>
          <TextBlock Name="TitleText" Text="本地文件权限" Foreground="#E3E3E3" FontSize="12.5" FontWeight="SemiBold" VerticalAlignment="Center" />
          <Button Name="ModeToggleBtn" Margin="8,0,0,0" Padding="9,2.5" Background="#282A2C" BorderBrush="#444746" BorderThickness="1" Cursor="Hand" FocusVisualStyle="{x:Null}" ToolTip="点击切换权限模式" VerticalAlignment="Center">
            <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
              <TextBlock Name="StatusHint" Text="自主处理" Foreground="#E3E3E3" FontSize="11" FontWeight="Medium" VerticalAlignment="Center" />
              <TextBlock Name="ModeChevron" Text=" ▾" Foreground="#C4C7C5" FontSize="10.5" Margin="2,0,0,0" VerticalAlignment="Center" />
            </StackPanel>
          </Button>
        </StackPanel>
        <Button Name="CloseBtn" Grid.Column="1" Content="✕" Width="22" Height="22"
                Background="Transparent" Foreground="#9AA0A6" BorderThickness="0" FocusVisualStyle="{x:Null}"
                FontSize="11" Cursor="Hand" ToolTip="收起悬浮条" />
      </Grid>

      <!-- 三档权限胶囊选项卡 -->
      <Border Name="TabTrack" Background="#131314" CornerRadius="14" Padding="3" BorderBrush="#282A2C" BorderThickness="1">
        <UniformGrid Rows="1" Columns="3">
          <Button Name="TabReadOnly" Margin="1" Padding="6,4" BorderThickness="1" BorderBrush="Transparent" Background="Transparent" Cursor="Hand">
            <StackPanel>
              <TextBlock Name="TabReadOnlyTitle" Text="只读模式" Foreground="#C4C7C5" FontSize="12" FontWeight="SemiBold" HorizontalAlignment="Center" />
              <TextBlock Name="TabReadOnlySub" Text="写操作与跨区均审批" Foreground="#8E918F" FontSize="10" Margin="0,1,0,0" HorizontalAlignment="Center" />
            </StackPanel>
          </Button>
          <Button Name="TabAutoWs" Margin="1" Padding="6,4" BorderThickness="1" BorderBrush="Transparent" Background="Transparent" Cursor="Hand">
            <StackPanel>
              <TextBlock Name="TabAutoWsTitle" Text="自主处理" Foreground="#C4C7C5" FontSize="12" FontWeight="SemiBold" HorizontalAlignment="Center" />
              <TextBlock Name="TabAutoWsSub" Text="区内自动 · 区外审批" Foreground="#8E918F" FontSize="10" Margin="0,1,0,0" HorizontalAlignment="Center" />
            </StackPanel>
          </Button>
          <Button Name="TabFullAccess" Margin="1" Padding="6,4" BorderThickness="1" BorderBrush="Transparent" Background="Transparent" Cursor="Hand">
            <StackPanel>
              <TextBlock Name="TabFullAccessTitle" Text="完全放行" Foreground="#C4C7C5" FontSize="12" FontWeight="SemiBold" HorizontalAlignment="Center" />
              <TextBlock Name="TabFullAccessSub" Text="常规路径免批执行" Foreground="#8E918F" FontSize="10" Margin="0,1,0,0" HorizontalAlignment="Center" />
            </StackPanel>
          </Button>
        </UniformGrid>
      </Border>

      <!-- 越界/受限操作实时审批区 (无挂起审批时自动隐藏 Collapsed) -->
      <Border Name="ApprovalSection" Visibility="Collapsed" Margin="0"
              Background="#28292C" CornerRadius="14" Padding="12,8"
              BorderBrush="#80F59E0B" BorderThickness="1">
        <StackPanel>
          <TextBlock Name="ApprovalHeader" Text="待审批操作" Foreground="#FDD663" FontSize="12" FontWeight="SemiBold" />
          <TextBlock Name="ApprovalReason" Text="" Foreground="#C4C7C5" FontSize="11" Margin="0,2,0,6" TextWrapping="Wrap" />
          <Grid>
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="*" />
              <ColumnDefinition Width="Auto" />
            </Grid.ColumnDefinitions>
            <Border Name="PathBox" Grid.Column="0" Background="#131314" CornerRadius="8" Padding="8,4" BorderBrush="#333537" BorderThickness="1" VerticalAlignment="Center">
              <TextBlock Name="ApprovalPath" Text="" Foreground="#A8C7FA" FontFamily="Consolas, Cascadia Mono" FontSize="11" TextWrapping="Wrap" />
            </Border>
            <StackPanel Grid.Column="1" Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="10,0,0,0">
              <Button Name="BtnApproveOnce" Margin="0,0,6,0" Padding="10,4"
                      Background="#A8C7FA" Foreground="#062E6F" BorderThickness="0" FontWeight="SemiBold" FontSize="11" Cursor="Hand"
                      Content="允许本次" />
              <Button Name="BtnApproveDir" Margin="0,0,6,0" Padding="10,4"
                      Background="#333537" Foreground="#E3E3E3" BorderBrush="#444746" BorderThickness="1" FontWeight="SemiBold" FontSize="11" Cursor="Hand"
                      Content="信任所在目录" />
              <Button Name="BtnDeny" Padding="10,4"
                      Background="#3C2525" Foreground="#F2B8B5" BorderThickness="0" FontWeight="SemiBold" FontSize="11" Cursor="Hand"
                      Content="拒绝" />
            </StackPanel>
          </Grid>
        </StackPanel>
      </Border>
    </StackPanel>
  </Border>
</Window>
"@

$Reader = New-Object System.Xml.XmlNodeReader $Xaml
$Window = [Windows.Markup.XamlReader]::Load($Reader)

$OuterCard = $Window.FindName("OuterCard")
$OuterShadow = $OuterCard.Effect
$DragBar = $Window.FindName("DragBar")
$TitleText = $Window.FindName("TitleText")
$ModeToggleBtn = $Window.FindName("ModeToggleBtn")
$StatusHint = $Window.FindName("StatusHint")
$ModeChevron = $Window.FindName("ModeChevron")
$CloseBtn = $Window.FindName("CloseBtn")
$TabTrack = $Window.FindName("TabTrack")
$TabReadOnly = $Window.FindName("TabReadOnly")
$TabAutoWs = $Window.FindName("TabAutoWs")
$TabFullAccess = $Window.FindName("TabFullAccess")
$TabReadOnlyTitle = $Window.FindName("TabReadOnlyTitle")
$TabAutoWsTitle = $Window.FindName("TabAutoWsTitle")
$TabFullAccessTitle = $Window.FindName("TabFullAccessTitle")
$TabReadOnlySub = $Window.FindName("TabReadOnlySub")
$TabAutoWsSub = $Window.FindName("TabAutoWsSub")
$TabFullAccessSub = $Window.FindName("TabFullAccessSub")
$ApprovalSection = $Window.FindName("ApprovalSection")
$ApprovalHeader = $Window.FindName("ApprovalHeader")
$ApprovalReason = $Window.FindName("ApprovalReason")
$PathBox = $Window.FindName("PathBox")
$ApprovalPath = $Window.FindName("ApprovalPath")
$BtnApproveOnce = $Window.FindName("BtnApproveOnce")
$BtnApproveDir = $Window.FindName("BtnApproveDir")
$BtnDeny = $Window.FindName("BtnDeny")

# 统一去除 WPF 默认按钮浅色悬停白底模板，使用贴近 Gemini Material 3 的圆角胶囊按钮
function New-PillButtonTemplate([int]$radius) {
  $xml = @"
<ControlTemplate xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" TargetType="Button">
  <Border Name="Bd" Background="{TemplateBinding Background}"
          BorderBrush="{TemplateBinding BorderBrush}"
          BorderThickness="{TemplateBinding BorderThickness}"
          CornerRadius="$radius"
          Padding="{TemplateBinding Padding}">
    <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center" />
  </Border>
  <ControlTemplate.Triggers>
    <Trigger Property="IsMouseOver" Value="True">
      <Setter TargetName="Bd" Property="Opacity" Value="0.86" />
    </Trigger>
    <Trigger Property="IsPressed" Value="True">
      <Setter TargetName="Bd" Property="Opacity" Value="0.72" />
    </Trigger>
  </ControlTemplate.Triggers>
</ControlTemplate>
"@
  return [Windows.Markup.XamlReader]::Parse($xml)
}

$TabBtnTemplate = New-PillButtonTemplate 10
$ActionBtnTemplate = New-PillButtonTemplate 12
$CloseBtnTemplate = New-PillButtonTemplate 11
$ModeToggleTemplate = New-PillButtonTemplate 11

foreach ($b in @($TabReadOnly, $TabAutoWs, $TabFullAccess)) {
  $b.Template = $TabBtnTemplate
  $b.FocusVisualStyle = $null
}
foreach ($b in @($BtnApproveOnce, $BtnApproveDir, $BtnDeny)) {
  $b.Template = $ActionBtnTemplate
  $b.FocusVisualStyle = $null
}
$CloseBtn.Template = $CloseBtnTemplate
$CloseBtn.FocusVisualStyle = $null
$ModeToggleBtn.Template = $ModeToggleTemplate
$ModeToggleBtn.FocusVisualStyle = $null

$Script:CurrentApprovalId = ""
$Script:UserDragged = $false
$Script:LastSeq = 0
$Script:PollTask = $null
$Script:IsLightTheme = $false
$Script:LastMode = "auto_workspace"
$Script:HasPending = $false
$Script:TabsExpanded = $true

$HttpClient = New-Object System.Net.Http.HttpClient
$HttpClient.Timeout = [TimeSpan]::FromSeconds(25)

function Get-OverlayToken {
  if ([System.IO.File]::Exists($TokenPath)) {
    return [System.IO.File]::ReadAllText($TokenPath, [System.Text.Encoding]::UTF8).Trim()
  }
  return ""
}

function BrushFromHex([string]$hex) {
  return (New-Object System.Windows.Media.BrushConverter).ConvertFromString($hex)
}

function Get-ClientIsLightTheme {
  try {
    $ownHwnd = (New-Object System.Windows.Interop.WindowInteropHelper($Window)).Handle
    $rect = New-Object GeminiWindowLocator+RECT
    if ([GeminiWindowLocator]::TryFindGeminiRect($ownHwnd, [ref]$rect)) {
      [bool]$sampled = $false
      if ([GeminiWindowLocator]::TrySampleIsLight($rect, [ref]$sampled)) {
        return $sampled
      }
    }
  } catch {}
  try {
    $reg = Get-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\Themes\Personalize" -Name "AppsUseLightTheme" -ErrorAction SilentlyContinue
    if ($null -ne $reg -and $null -ne $reg.AppsUseLightTheme) {
      return ([int]$reg.AppsUseLightTheme -eq 1)
    }
  } catch {}
  return $false
}

function Apply-Theme([bool]$isLight) {
  $Script:IsLightTheme = $isLight

  if ($isLight) {
    # Gemini 浅色主题配色 (Material 3 Light)
    $OuterCard.Background = BrushFromHex("#FAFFFFFF")
    if ($OuterShadow) {
      $OuterShadow.Opacity = 0.16
      $OuterShadow.BlurRadius = 20
    }
    $TitleText.Foreground = BrushFromHex("#1F1F1F")
    $ModeToggleBtn.Background = BrushFromHex("#F0F4F9")
    $ModeToggleBtn.BorderBrush = BrushFromHex("#D3DCE6")
    $StatusHint.Foreground = BrushFromHex("#1F1F1F")
    $ModeChevron.Foreground = BrushFromHex("#5F6368")
    $CloseBtn.Foreground = BrushFromHex("#5F6368")

    $TabTrack.Background = BrushFromHex("#F0F4F9")
    $TabTrack.BorderBrush = BrushFromHex("#E1E6EE")

    $ApprovalSection.Background = BrushFromHex("#F8FAFD")
    $ApprovalSection.BorderBrush = BrushFromHex("#F9AB00")
    $ApprovalHeader.Foreground = BrushFromHex("#B06000")
    $ApprovalReason.Foreground = BrushFromHex("#444746")
    $PathBox.Background = BrushFromHex("#EEF3FA")
    $PathBox.BorderBrush = BrushFromHex("#DDE3EA")
    $ApprovalPath.Foreground = BrushFromHex("#0B57D0")

    $BtnApproveOnce.Background = BrushFromHex("#0B57D0")
    $BtnApproveOnce.Foreground = BrushFromHex("#FFFFFF")
    $BtnApproveDir.Background = BrushFromHex("#E8F0FE")
    $BtnApproveDir.Foreground = BrushFromHex("#0B57D0")
    $BtnApproveDir.BorderBrush = BrushFromHex("#C2D7FA")
    $BtnDeny.Background = BrushFromHex("#FCE8E6")
    $BtnDeny.Foreground = BrushFromHex("#B3261E")
  } else {
    # Gemini 深色主题配色 (Material 3 Dark)
    $OuterCard.Background = BrushFromHex("#F71E1F20")
    if ($OuterShadow) {
      $OuterShadow.Opacity = 0.45
      $OuterShadow.BlurRadius = 24
    }
    $TitleText.Foreground = BrushFromHex("#E3E3E3")
    $ModeToggleBtn.Background = BrushFromHex("#282A2C")
    $ModeToggleBtn.BorderBrush = BrushFromHex("#444746")
    $StatusHint.Foreground = BrushFromHex("#E3E3E3")
    $ModeChevron.Foreground = BrushFromHex("#C4C7C5")
    $CloseBtn.Foreground = BrushFromHex("#9AA0A6")

    $TabTrack.Background = BrushFromHex("#131314")
    $TabTrack.BorderBrush = BrushFromHex("#282A2C")

    $ApprovalSection.Background = BrushFromHex("#28292C")
    $ApprovalSection.BorderBrush = BrushFromHex("#80F59E0B")
    $ApprovalHeader.Foreground = BrushFromHex("#FDD663")
    $ApprovalReason.Foreground = BrushFromHex("#C4C7C5")
    $PathBox.Background = BrushFromHex("#131314")
    $PathBox.BorderBrush = BrushFromHex("#333537")
    $ApprovalPath.Foreground = BrushFromHex("#A8C7FA")

    $BtnApproveOnce.Background = BrushFromHex("#A8C7FA")
    $BtnApproveOnce.Foreground = BrushFromHex("#062E6F")
    $BtnApproveDir.Background = BrushFromHex("#333537")
    $BtnApproveDir.Foreground = BrushFromHex("#E3E3E3")
    $BtnApproveDir.BorderBrush = BrushFromHex("#444746")
    $BtnDeny.Background = BrushFromHex("#3C2525")
    $BtnDeny.Foreground = BrushFromHex("#F2B8B5")
  }

  Update-ModeHighlight $Script:LastMode $Script:HasPending
}

function Update-ModeHighlight([string]$mode, [bool]$hasPending) {
  $isLight = $Script:IsLightTheme

  $idleTitle = if ($isLight) { "#444746" } else { "#C4C7C5" }
  $idleSub = if ($isLight) { "#5F6368" } else { "#8E918F" }

  foreach ($t in @($TabReadOnly, $TabAutoWs, $TabFullAccess)) {
    $t.Background = BrushFromHex("Transparent")
    $t.BorderBrush = BrushFromHex("Transparent")
  }
  foreach ($tt in @($TabReadOnlyTitle, $TabAutoWsTitle, $TabFullAccessTitle)) {
    $tt.Foreground = BrushFromHex($idleTitle)
  }
  foreach ($ts in @($TabReadOnlySub, $TabAutoWsSub, $TabFullAccessSub)) {
    $ts.Foreground = BrushFromHex($idleSub)
  }

  $activeBlueBg = if ($isLight) { "#D3E3FD" } else { "#004A77" }
  $activeBlueBorder = if ($isLight) { "#A8C7FA" } else { "#4C8DF6" }
  $activeBlueTitle = if ($isLight) { "#041E49" } else { "#C2E7FF" }
  $activeBlueSub = if ($isLight) { "#0B57D0" } else { "#7FCFFF" }

  $activeWarnBg = if ($isLight) { "#FEF7E0" } else { "#3F2E00" }
  $activeWarnBorder = if ($isLight) { "#F9AB00" } else { "#F59E0B" }
  $activeWarnTitle = if ($isLight) { "#7A4F01" } else { "#FDD663" }
  $activeWarnSub = if ($isLight) { "#B06000" } else { "#FCD34D" }

  if ($mode -eq "read_only") {
    $TabReadOnly.Background = BrushFromHex($activeBlueBg)
    $TabReadOnly.BorderBrush = BrushFromHex($activeBlueBorder)
    $TabReadOnlyTitle.Foreground = BrushFromHex($activeBlueTitle)
    $TabReadOnlySub.Foreground = BrushFromHex($activeBlueSub)
    $StatusHint.Text = "只读模式"
  } elseif ($mode -eq "full_access") {
    $TabFullAccess.Background = BrushFromHex($activeWarnBg)
    $TabFullAccess.BorderBrush = BrushFromHex($activeWarnBorder)
    $TabFullAccessTitle.Foreground = BrushFromHex($activeWarnTitle)
    $TabFullAccessSub.Foreground = BrushFromHex($activeWarnSub)
    $StatusHint.Text = "完全放行"
  } else {
    $TabAutoWs.Background = BrushFromHex($activeBlueBg)
    $TabAutoWs.BorderBrush = BrushFromHex($activeBlueBorder)
    $TabAutoWsTitle.Foreground = BrushFromHex($activeBlueTitle)
    $TabAutoWsSub.Foreground = BrushFromHex($activeBlueSub)
    $StatusHint.Text = "自主处理"
  }

  if ($hasPending) {
    $borderHex = if ($isLight) { "#F9AB00" } else { "#F59E0B" }
    $OuterCard.BorderBrush = BrushFromHex($borderHex)
  } else {
    $borderHex = if ($isLight) { "#DDE3EA" } else { "#333537" }
    $OuterCard.BorderBrush = BrushFromHex($borderHex)
  }
}

function Update-PositionAboveGeminiInput {
  $ownHwnd = (New-Object System.Windows.Interop.WindowInteropHelper($Window)).Handle
  $rect = New-Object GeminiWindowLocator+RECT
  $found = [GeminiWindowLocator]::TryFindGeminiRect($ownHwnd, [ref]$rect)

  $workArea = [System.Windows.SystemParameters]::WorkArea

  if ($found) {
    $src = [System.Windows.PresentationSource]::FromVisual($Window)
    if ($src -and $src.CompositionTarget) {
      $m = $src.CompositionTarget.TransformFromDevice
      $tl = $m.Transform((New-Object System.Windows.Point($rect.Left, $rect.Top)))
      $br = $m.Transform((New-Object System.Windows.Point($rect.Right, $rect.Bottom)))
    } else {
      $tl = New-Object System.Windows.Point($rect.Left, $rect.Top)
      $br = New-Object System.Windows.Point($rect.Right, $rect.Bottom)
    }

    $winW = $br.X - $tl.X
    # 当 Gemini 窗口较宽（左侧展开了侧边栏）时，向右补偿对齐输入框中心，宽度动态贴合输入框
    $sidebarOffset = if ($winW -ge 820) { 142 } else { 0 }
    $availW = if ($winW -ge 820) { $winW - 284 } else { $winW }
    $targetW = [Math]::Min(680, [Math]::Max(460, $availW - 24))
    if ([Math]::Abs($Window.Width - $targetW) -gt 2) {
      $Window.Width = $targetW
    }

    $Window.UpdateLayout()
    $popupW = if ($Window.ActualWidth -gt 100) { $Window.ActualWidth } else { $targetW }
    $popupH = if ($Window.ActualHeight -gt 60) { $Window.ActualHeight } else { 110 }

    $centerX = $tl.X + ($winW / 2.0) + $sidebarOffset
    $targetLeft = $centerX - ($popupW / 2.0)
    # 精准悬停在底部输入框正上方 (可见卡片底边距窗口真实底边约 166px，留出安全呼吸间距避免重叠)
    $targetTop = $br.Y - $popupH - 154
  } else {
    $Window.UpdateLayout()
    $popupW = if ($Window.ActualWidth -gt 100) { $Window.ActualWidth } else { 680 }
    $popupH = if ($Window.ActualHeight -gt 60) { $Window.ActualHeight } else { 110 }
    $targetLeft = $workArea.Left + (($workArea.Width - $popupW) / 2.0)
    $targetTop = $workArea.Bottom - $popupH - 154
  }

  # 屏幕边界安全钳制
  if ($targetLeft -lt ($workArea.Left + 8)) { $targetLeft = $workArea.Left + 8 }
  if (($targetLeft + $popupW) -gt ($workArea.Right - 8)) { $targetLeft = $workArea.Right - $popupW - 8 }
  if ($targetTop -lt ($workArea.Top + 8)) { $targetTop = $workArea.Top + 8 }
  if (($targetTop + $popupH) -gt ($workArea.Bottom - 8)) { $targetTop = $workArea.Bottom - $popupH - 8 }

  $Window.Left = $targetLeft
  $Window.Top = $targetTop
}

function Update-SectionLayout {
  if ($Script:HasPending) {
    $ApprovalSection.Visibility = [System.Windows.Visibility]::Visible
  } else {
    $ApprovalSection.Visibility = [System.Windows.Visibility]::Collapsed
  }

  if ($Script:TabsExpanded) {
    $TabTrack.Visibility = [System.Windows.Visibility]::Visible
    if ($Script:HasPending) {
      $TabTrack.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
    } else {
      $TabTrack.Margin = New-Object System.Windows.Thickness(0)
    }
    $ModeChevron.Text = " ▴"
  } else {
    $TabTrack.Visibility = [System.Windows.Visibility]::Collapsed
    $TabTrack.Margin = New-Object System.Windows.Thickness(0)
    $ModeChevron.Text = " ▾"
  }

  if ($Window.IsVisible -and (-not $Script:UserDragged)) {
    $null = $Window.Dispatcher.BeginInvoke(
      [Action]{
        if ($Window.IsVisible -and (-not $Script:UserDragged)) {
          Update-PositionAboveGeminiInput
        }
      },
      [System.Windows.Threading.DispatcherPriority]::Loaded
    )
  }
}

function Render-Snapshot($snap) {
  if (-not $snap) { return }
  $Script:LastMode = [string]$snap.permissionMode

  $pending = @($snap.pendingApprovals)
  if ($pending.Count -gt 0 -and $pending[0]) {
    $item = $pending[0]
    $newId = [string]$item.id
    if ($newId -ne $Script:CurrentApprovalId) {
      $Script:TabsExpanded = $false
    }
    $Script:CurrentApprovalId = $newId
    $Script:HasPending = $true
    $opKind = if ($item.toolName -eq "run_command") { "执行命令" } elseif ($item.isWrite) { "写入/修改" } else { "只读查看" }
    $ApprovalHeader.Text = "请求执行：$($item.toolName)（$opKind）"
    $ApprovalReason.Text = [string]$item.reason
    $ApprovalPath.Text = [string]$item.targetPath
  } else {
    if ($Script:HasPending) {
      $Script:TabsExpanded = $true
    }
    $Script:CurrentApprovalId = ""
    $Script:HasPending = $false
  }

  Update-ModeHighlight $Script:LastMode $Script:HasPending
  Update-SectionLayout
}

function Send-OverlayDecision([hashtable]$bodyObj) {
  try {
    $tok = Get-OverlayToken
    $reqMsg = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Post, "http://127.0.0.1:$AdminPort/api/decision")
    $reqMsg.Headers.Add("X-Overlay-Token", $tok)
    $jsonBody = $bodyObj | ConvertTo-Json -Compress
    $reqMsg.Content = New-Object System.Net.Http.StringContent($jsonBody, [System.Text.Encoding]::UTF8, "application/json")
    $resp = $HttpClient.SendAsync($reqMsg).GetAwaiter().GetResult()
    $txt = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
    return ($txt | ConvertFrom-Json)
  } catch {
    $StatusHint.Text = "  · 通信失败: $($_.Exception.Message)"
    return $null
  }
}

function Show-PopupAboveInput {
  $Script:UserDragged = $false
  $Script:TabsExpanded = (-not $Script:HasPending)
  Apply-Theme (Get-ClientIsLightTheme)
  Update-SectionLayout
  if (-not $Window.IsVisible) {
    # 先显示一次以获取 PresentationSource DPI 缩放矩阵，随即瞬移对齐输入框上方
    $Window.Opacity = 0.01
    $Window.Show()
  }
  Update-PositionAboveGeminiInput
  $Window.Opacity = 1.0
  $Window.Topmost = $false
  $Window.Topmost = $true
}

# 窗口高度变化时（展开/收起权限栏），底边始终锚定在输入框上方，默认向上延伸
$Window.Add_SizeChanged({
  if ($Window.IsVisible -and (-not $Script:UserDragged)) {
    Update-PositionAboveGeminiInput
  }
})

# 绑定鼠标拖拽与按钮事件（仅在真正拖动窗口位移后才锁定用户位置）
$DragBar.Add_MouseLeftButtonDown({
  if ($_.LeftButton -eq [System.Windows.Input.MouseButtonState]::Pressed) {
    $oldL = $Window.Left
    $oldT = $Window.Top
    $Window.DragMove()
    if ([Math]::Abs($Window.Left - $oldL) -gt 2 -or [Math]::Abs($Window.Top - $oldT) -gt 2) {
      $Script:UserDragged = $true
    }
  }
})

$ModeToggleBtn.Add_Click({
  $Script:TabsExpanded = -not $Script:TabsExpanded
  Update-SectionLayout
})

$CloseBtn.Add_Click({
  if ($Script:CurrentApprovalId -ne "") {
    # 若有挂起审批时点关闭，自动视为拒绝取消，避免请求卡住等待
    $null = Send-OverlayDecision @{ action = "deny"; approval_id = $Script:CurrentApprovalId }
    $Script:CurrentApprovalId = ""
  }
  $Window.Hide()
})

$TabReadOnly.Add_Click({
  $res = Send-OverlayDecision @{ action = "set_mode"; mode = "read_only" }
  if ($res -and $res.snapshot) { Render-Snapshot $res.snapshot }
})

$TabAutoWs.Add_Click({
  $res = Send-OverlayDecision @{ action = "set_mode"; mode = "auto_workspace" }
  if ($res -and $res.snapshot) { Render-Snapshot $res.snapshot }
})

$TabFullAccess.Add_Click({
  $res = Send-OverlayDecision @{ action = "set_mode"; mode = "full_access" }
  if ($res -and $res.snapshot) {
    Render-Snapshot $res.snapshot
    # 若切为完全放行后已无待批项，短暂停留 0.4s 让用户看清高亮状态后自动收起
    if (@($res.snapshot.pendingApprovals).Count -eq 0) {
      Update-PositionAboveGeminiInput
    }
  }
})

$BtnApproveOnce.Add_Click({
  if ($Script:CurrentApprovalId -eq "") { return }
  $id = $Script:CurrentApprovalId
  $Window.Hide()
  $res = Send-OverlayDecision @{ action = "approve_once"; approval_id = $id }
  if ($res -and $res.snapshot) { Render-Snapshot $res.snapshot }
})

$BtnApproveDir.Add_Click({
  if ($Script:CurrentApprovalId -eq "") { return }
  $id = $Script:CurrentApprovalId
  $Window.Hide()
  $res = Send-OverlayDecision @{ action = "approve_dir"; approval_id = $id }
  if ($res -and $res.snapshot) { Render-Snapshot $res.snapshot }
})

$BtnDeny.Add_Click({
  if ($Script:CurrentApprovalId -eq "") { return }
  $id = $Script:CurrentApprovalId
  $Window.Hide()
  $res = Send-OverlayDecision @{ action = "deny"; approval_id = $id }
  if ($res -and $res.snapshot) { Render-Snapshot $res.snapshot }
})

# 启动异步长轮询定时器 (50ms 检查一次异步 Task，0 阻塞 UI 线程，事件到达即毫秒级唤醒弹出)
function Start-NextPoll {
  $tok = Get-OverlayToken
  if ([string]::IsNullOrWhiteSpace($tok)) { return $null }
  $reqMsg = New-Object System.Net.Http.HttpRequestMessage(
    [System.Net.Http.HttpMethod]::Get,
    "http://127.0.0.1:$AdminPort/api/overlay-wait?seq=$($Script:LastSeq)"
  )
  $reqMsg.Headers.Add("X-Overlay-Token", $tok)
  return $HttpClient.SendAsync($reqMsg)
}

$Timer = New-Object System.Windows.Threading.DispatcherTimer
$Timer.Interval = [TimeSpan]::FromMilliseconds(60)
$TickCount = 0

$Timer.Add_Tick({
  $Script:TickCount++

  # 若悬浮窗正在显示且用户未手动拖拽过，每 300ms 自动跟随 Gemini 窗口移动
  if ($Window.IsVisible -and (-not $Script:UserDragged) -and ($Script:TickCount % 5 -eq 0)) {
    Update-PositionAboveGeminiInput
  }

  # 若悬浮窗正在显示，每 1.5s 轻量检测一次客户端深浅色主题变化
  if ($Window.IsVisible -and ($Script:TickCount % 25 -eq 0)) {
    $nowLight = Get-ClientIsLightTheme
    if ($nowLight -ne $Script:IsLightTheme) {
      Apply-Theme $nowLight
    }
  }

  if ($null -eq $Script:PollTask) {
    $Script:PollTask = Start-NextPoll
    return
  }

  if (-not $Script:PollTask.IsCompleted) {
    return
  }

  try {
    if (-not $Script:PollTask.IsFaulted -and -not $Script:PollTask.IsCanceled) {
      $resp = $Script:PollTask.Result
      if ($resp.IsSuccessStatusCode) {
        $jsonTxt = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $data = $jsonTxt | ConvertFrom-Json
        if ($data -and $data.ok) {
          $Script:LastSeq = [int]$data.seq
          Render-Snapshot $data.snapshot
          $ev = [string]$data.event
          $hasPending = (@($data.snapshot.pendingApprovals).Count -gt 0)

          if ($ev -eq "show_approval" -or $ev -eq "show_panel" -or ($ev -eq "init" -and $hasPending)) {
            Show-PopupAboveInput
          } elseif ($ev -eq "sync" -and (-not $hasPending) -and $Window.IsVisible -and $Script:CurrentApprovalId -eq "") {
            Update-PositionAboveGeminiInput
          }
        }
      }
    }
  } catch {
    # 服务重启短暂断连时静默等待下次重连
  } finally {
    $Script:PollTask = $null
  }
})

# 初始化时先隐身预热 WPF 渲染管线，之后进入后台消息循环等待唤醒
try {
  $Window.Opacity = 0
  $Window.Show()
  $Window.Hide()
  $Timer.Start()

  $App = New-Object System.Windows.Application
  $null = $App.Run()
} catch {
  $errLog = Join-Path $ScriptDir ".data\overlay-error.log"
  try {
    [System.IO.File]::AppendAllText($errLog, "[$(Get-Date -Format o)] $($_.Exception.ToString())`r`n", [System.Text.Encoding]::UTF8)
  } catch {}
}
