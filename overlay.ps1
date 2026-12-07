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

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Net.Http, System.Windows.Forms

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

    public static bool IsGeminiTitle(string t) {
        if (string.IsNullOrEmpty(t)) return false;
        return t.Equals("Gemini", StringComparison.OrdinalIgnoreCase) ||
               t.StartsWith("Gemini -", StringComparison.OrdinalIgnoreCase) ||
               t.EndsWith("- Gemini", StringComparison.OrdinalIgnoreCase) ||
               t.Contains("Google Gemini");
    }

    // 仅当 Gemini 窗口处于前台（或当前焦点就在本悬浮窗上且 Gemini 可见）时返回 true，用于常驻药丸自动显隐
    public static bool TryFindForegroundGeminiRect(IntPtr ownHwnd, out RECT bestRect) {
        RECT found = new RECT();
        IntPtr fg = GetForegroundWindow();
        if (fg != IntPtr.Zero && fg != ownHwnd && IsWindowVisible(fg) && !IsIconic(fg)) {
            string fgTitle = GetTitle(fg).Trim();
            if (IsGeminiTitle(fgTitle)) {
                if (GetVisibleWindowRect(fg, out found) && (found.Right - found.Left) > 350 && (found.Bottom - found.Top) > 300) {
                    bestRect = found;
                    return true;
                }
            }
            bestRect = found;
            return false;
        }

        // 若当前焦点正好在本悬浮窗上，保持吸附最近可见的 Gemini 窗口
        if (fg == ownHwnd) {
            return TryFindStrictGeminiRect(ownHwnd, out bestRect);
        }

        bestRect = found;
        return false;
    }

    public static bool TryFindStrictGeminiRect(IntPtr excludeHwnd, out RECT bestRect) {
        RECT exactRect = new RECT();
        RECT partialRect = new RECT();
        bool hasExact = false;
        bool hasPartial = false;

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
            if (!hasPartial && IsGeminiTitle(t)) {
                partialRect = r;
                hasPartial = true;
            }
            return true;
        }, IntPtr.Zero);

        if (hasExact) { bestRect = exactRect; return true; }
        if (hasPartial) { bestRect = partialRect; return true; }
        bestRect = new RECT();
        return false;
    }

    public static bool TryFindGeminiRect(IntPtr excludeHwnd, out RECT bestRect) {
        RECT found = new RECT();

        // 1. 若当前前台活动窗口标题就是 Gemini，优先吸附当前活动窗口
        IntPtr fg = GetForegroundWindow();
        if (fg != IntPtr.Zero && fg != excludeHwnd && IsWindowVisible(fg) && !IsIconic(fg)) {
            string fgTitle = GetTitle(fg).Trim();
            if (IsGeminiTitle(fgTitle)) {
                if (GetVisibleWindowRect(fg, out found) && (found.Right - found.Left) > 350) {
                    bestRect = found;
                    return true;
                }
            }
        }

        // 2. 枚举可见顶层窗口寻找 Gemini 客户端或网页窗口
        if (TryFindStrictGeminiRect(excludeHwnd, out found)) {
            bestRect = found;
            return true;
        }

        // 3. 回退到当前前台窗口底部（仅用于待审批紧急弹出）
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
        Title="LocalFS Workbench Overlay"
        SizeToContent="WidthAndHeight"
        WindowStyle="None"
        AllowsTransparency="True"
        Background="Transparent"
        Topmost="True"
        ShowInTaskbar="False"
        ShowActivated="False"
        ResizeMode="NoResize"
        FontFamily="Segoe UI Variable Text, Segoe UI, Microsoft YaHei UI">
  <Grid>
    <!-- 态 1：常驻 Gemini 迷你药丸按钮 (轻点展开工作台，按住可拖拽微调位置) -->
    <Border Name="PillCard"
            Margin="10"
            CornerRadius="18"
            Background="#F21E1F20"
            BorderBrush="#3C4043"
            BorderThickness="1"
            Padding="11,5.5"
            Cursor="Hand"
            Visibility="Visible"
            ToolTip="点击展开本地文件工作台（可按住拖动位置）">
      <Border.Effect>
        <DropShadowEffect BlurRadius="16" ShadowDepth="4" Opacity="0.38" Color="#000000" />
      </Border.Effect>
      <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
        <Viewbox Width="13" Height="13" Margin="0,0,6,0" VerticalAlignment="Center">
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
        <TextBlock Name="PillModeText" Text="自主处理" Foreground="#E3E3E3" FontSize="11.5" FontWeight="SemiBold" VerticalAlignment="Center" />
        <TextBlock Name="PillSep" Text=" · " Foreground="#8E918F" FontSize="11" VerticalAlignment="Center" />
        <TextBlock Name="PillWsText" Text="workspace" Foreground="#A8C7FA" FontSize="11" FontWeight="Medium" MaxWidth="140" TextTrimming="CharacterEllipsis" VerticalAlignment="Center" />
        <TextBlock Name="PillChevron" Text=" ▴" Foreground="#9AA0A6" FontSize="10" Margin="4,0,0,0" VerticalAlignment="Center" />
      </StackPanel>
    </Border>

    <!-- 态 2：展开态本地文件工作台卡片 -->
    <Border Name="OuterCard"
            Width="656"
            Margin="12"
            CornerRadius="20"
            Background="#F71E1F20"
            BorderBrush="#333537"
            BorderThickness="1"
            Padding="14,9,14,11"
            Visibility="Collapsed">
      <Border.Effect>
        <DropShadowEffect BlurRadius="24" ShadowDepth="6" Opacity="0.45" Color="#000000" />
      </Border.Effect>

      <StackPanel>
        <!-- 顶部标题与工作台快捷操作栏 -->
        <Grid Name="DragBar" Background="Transparent" Margin="2,0,0,7" Cursor="SizeAll">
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
            <TextBlock Name="TitleText" Text="本地文件工作台" Foreground="#E3E3E3" FontSize="12.5" FontWeight="SemiBold" VerticalAlignment="Center" />
            <Button Name="ModeToggleBtn" Margin="8,0,0,0" Padding="9,2.5" Background="#282A2C" BorderBrush="#444746" BorderThickness="1" Cursor="Hand" FocusVisualStyle="{x:Null}" ToolTip="展开/折叠三档权限切换栏" VerticalAlignment="Center">
              <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
                <TextBlock Name="StatusHint" Text="自主处理" Foreground="#E3E3E3" FontSize="11" FontWeight="Medium" VerticalAlignment="Center" />
                <TextBlock Name="ModeChevron" Text=" ▴" Foreground="#C4C7C5" FontSize="10.5" Margin="2,0,0,0" VerticalAlignment="Center" />
              </StackPanel>
            </Button>
          </StackPanel>

          <!-- 免终端快捷操作按钮组 -->
          <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
            <Button Name="BtnSwitchWs" Margin="0,0,5,0" Padding="8,2.5" Background="#282A2C" Foreground="#E3E3E3" BorderBrush="#444746" BorderThickness="1" FontSize="10.5" Cursor="Hand" ToolTip="免终端直接选择并热切换默认工作区目录" Content="📂 切目录" />
            <Button Name="BtnUndo" Margin="0,0,5,0" Padding="8,2.5" Background="#282A2C" Foreground="#C4C7C5" BorderBrush="#444746" BorderThickness="1" FontSize="10.5" Cursor="Hand" ToolTip="一键撤销最近一次 AI 文件修改或删除" Content="↩ 撤销" />
            <Button Name="BtnOpenAdmin" Margin="0,0,5,0" Padding="8,2.5" Background="#282A2C" Foreground="#C4C7C5" BorderBrush="#444746" BorderThickness="1" FontSize="10.5" Cursor="Hand" ToolTip="在浏览器打开本机安全管理台" Content="🌐 管理台" />
            <Button Name="BtnRestart" Margin="0,0,5,0" Padding="7,2.5" Background="#282A2C" Foreground="#C4C7C5" BorderBrush="#444746" BorderThickness="1" FontSize="10.5" Cursor="Hand" ToolTip="后台静默重启 MCP 服务" Content="🔄" />
            <Button Name="CloseBtn" Content="✕" Width="22" Height="22"
                    Background="Transparent" Foreground="#9AA0A6" BorderThickness="0" FocusVisualStyle="{x:Null}"
                    FontSize="11" Cursor="Hand" ToolTip="收起回药丸按钮" />
          </StackPanel>
        </Grid>

        <!-- 当前工作区路径信息条 (点击直接用资源管理器打开) -->
        <Border Name="WorkspaceBar" Margin="0,0,0,7" Background="#161718" CornerRadius="10" Padding="9,4.5" BorderBrush="#282A2C" BorderThickness="1" Cursor="Hand" ToolTip="点击在文件资源管理器中打开当前工作区">
          <Grid>
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="Auto" />
              <ColumnDefinition Width="*" />
              <ColumnDefinition Width="Auto" />
            </Grid.ColumnDefinitions>
            <TextBlock Name="WsBarLabel" Text="工作区" Foreground="#8E918F" FontSize="10.5" Margin="0,0,6,0" VerticalAlignment="Center" />
            <TextBlock Name="WsPathText" Grid.Column="1" Text="" Foreground="#A8C7FA" FontFamily="Consolas, Cascadia Mono" FontSize="10.5" TextTrimming="CharacterEllipsis" VerticalAlignment="Center" />
            <TextBlock Name="ToastHintText" Grid.Column="2" Text="" Foreground="#81C995" FontSize="10.5" Margin="8,0,0,0" VerticalAlignment="Center" />
          </Grid>
        </Border>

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
  </Grid>
</Window>
"@

$Reader = New-Object System.Xml.XmlNodeReader $Xaml
$Window = [Windows.Markup.XamlReader]::Load($Reader)

$PillCard = $Window.FindName("PillCard")
$PillShadow = $PillCard.Effect
$PillModeText = $Window.FindName("PillModeText")
$PillSep = $Window.FindName("PillSep")
$PillWsText = $Window.FindName("PillWsText")
$PillChevron = $Window.FindName("PillChevron")

$OuterCard = $Window.FindName("OuterCard")
$OuterShadow = $OuterCard.Effect
$DragBar = $Window.FindName("DragBar")
$TitleText = $Window.FindName("TitleText")
$ModeToggleBtn = $Window.FindName("ModeToggleBtn")
$StatusHint = $Window.FindName("StatusHint")
$ModeChevron = $Window.FindName("ModeChevron")
$BtnSwitchWs = $Window.FindName("BtnSwitchWs")
$BtnUndo = $Window.FindName("BtnUndo")
$BtnOpenAdmin = $Window.FindName("BtnOpenAdmin")
$BtnRestart = $Window.FindName("BtnRestart")
$CloseBtn = $Window.FindName("CloseBtn")
$WorkspaceBar = $Window.FindName("WorkspaceBar")
$WsBarLabel = $Window.FindName("WsBarLabel")
$WsPathText = $Window.FindName("WsPathText")
$ToastHintText = $Window.FindName("ToastHintText")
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
$MiniBtnTemplate = New-PillButtonTemplate 10

foreach ($b in @($TabReadOnly, $TabAutoWs, $TabFullAccess)) {
  $b.Template = $TabBtnTemplate
  $b.FocusVisualStyle = $null
}
foreach ($b in @($BtnApproveOnce, $BtnApproveDir, $BtnDeny)) {
  $b.Template = $ActionBtnTemplate
  $b.FocusVisualStyle = $null
}
foreach ($b in @($ModeToggleBtn, $BtnSwitchWs, $BtnUndo, $BtnOpenAdmin, $BtnRestart)) {
  $b.Template = $MiniBtnTemplate
  $b.FocusVisualStyle = $null
}
$CloseBtn.Template = $CloseBtnTemplate
$CloseBtn.FocusVisualStyle = $null

$Script:CurrentApprovalId = ""
$Script:UserDragged = $false
$Script:PillUserDragged = $false
$Script:LastSeq = 0
$Script:PollTask = $null
$Script:IsLightTheme = $false
$Script:LastMode = "auto_workspace"
$Script:LastWorkspaceDir = ""
$Script:UndoableCount = 0
$Script:HasPending = $false
$Script:TabsExpanded = $true
$Script:IsExpanded = $false
$Script:DialogOpen = $false
$Script:ToastExpireTick = 0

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

function Show-Toast([string]$msg) {
  $ToastHintText.Text = $msg
  $Script:ToastExpireTick = $Script:TickCount + 55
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
    $PillCard.Background = BrushFromHex("#F5FFFFFF")
    $PillCard.BorderBrush = BrushFromHex("#D3DCE6")
    if ($PillShadow) { $PillShadow.Opacity = 0.14; $PillShadow.BlurRadius = 14 }
    $PillModeText.Foreground = BrushFromHex("#1F1F1F")
    $PillSep.Foreground = BrushFromHex("#8E918F")
    $PillWsText.Foreground = BrushFromHex("#0B57D0")
    $PillChevron.Foreground = BrushFromHex("#5F6368")

    $OuterCard.Background = BrushFromHex("#FAFFFFFF")
    if ($OuterShadow) { $OuterShadow.Opacity = 0.16; $OuterShadow.BlurRadius = 20 }
    $TitleText.Foreground = BrushFromHex("#1F1F1F")
    foreach ($b in @($ModeToggleBtn, $BtnSwitchWs, $BtnUndo, $BtnOpenAdmin, $BtnRestart)) {
      $b.Background = BrushFromHex("#F0F4F9")
      $b.BorderBrush = BrushFromHex("#D3DCE6")
      $b.Foreground = BrushFromHex("#1F1F1F")
    }
    $StatusHint.Foreground = BrushFromHex("#1F1F1F")
    $ModeChevron.Foreground = BrushFromHex("#5F6368")
    $CloseBtn.Foreground = BrushFromHex("#5F6368")

    $WorkspaceBar.Background = BrushFromHex("#F4F7FB")
    $WorkspaceBar.BorderBrush = BrushFromHex("#E1E6EE")
    $WsBarLabel.Foreground = BrushFromHex("#5F6368")
    $WsPathText.Foreground = BrushFromHex("#0B57D0")
    $ToastHintText.Foreground = BrushFromHex("#137333")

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
    $PillCard.Background = BrushFromHex("#F21E1F20")
    $PillCard.BorderBrush = BrushFromHex("#3C4043")
    if ($PillShadow) { $PillShadow.Opacity = 0.42; $PillShadow.BlurRadius = 16 }
    $PillModeText.Foreground = BrushFromHex("#E3E3E3")
    $PillSep.Foreground = BrushFromHex("#8E918F")
    $PillWsText.Foreground = BrushFromHex("#A8C7FA")
    $PillChevron.Foreground = BrushFromHex("#9AA0A6")

    $OuterCard.Background = BrushFromHex("#F71E1F20")
    if ($OuterShadow) { $OuterShadow.Opacity = 0.45; $OuterShadow.BlurRadius = 24 }
    $TitleText.Foreground = BrushFromHex("#E3E3E3")
    foreach ($b in @($ModeToggleBtn, $BtnSwitchWs, $BtnUndo, $BtnOpenAdmin, $BtnRestart)) {
      $b.Background = BrushFromHex("#282A2C")
      $b.BorderBrush = BrushFromHex("#444746")
      $b.Foreground = BrushFromHex("#E3E3E3")
    }
    $StatusHint.Foreground = BrushFromHex("#E3E3E3")
    $ModeChevron.Foreground = BrushFromHex("#C4C7C5")
    $CloseBtn.Foreground = BrushFromHex("#9AA0A6")

    $WorkspaceBar.Background = BrushFromHex("#161718")
    $WorkspaceBar.BorderBrush = BrushFromHex("#282A2C")
    $WsBarLabel.Foreground = BrushFromHex("#8E918F")
    $WsPathText.Foreground = BrushFromHex("#A8C7FA")
    $ToastHintText.Foreground = BrushFromHex("#81C995")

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
    $PillModeText.Text = "只读"
  } elseif ($mode -eq "full_access") {
    $TabFullAccess.Background = BrushFromHex($activeWarnBg)
    $TabFullAccess.BorderBrush = BrushFromHex($activeWarnBorder)
    $TabFullAccessTitle.Foreground = BrushFromHex($activeWarnTitle)
    $TabFullAccessSub.Foreground = BrushFromHex($activeWarnSub)
    $StatusHint.Text = "完全放行"
    $PillModeText.Text = "放行"
  } else {
    $TabAutoWs.Background = BrushFromHex($activeBlueBg)
    $TabAutoWs.BorderBrush = BrushFromHex($activeBlueBorder)
    $TabAutoWsTitle.Foreground = BrushFromHex($activeBlueTitle)
    $TabAutoWsSub.Foreground = BrushFromHex($activeBlueSub)
    $StatusHint.Text = "自主处理"
    $PillModeText.Text = "自主"
  }

  if ($hasPending) {
    $borderHex = if ($isLight) { "#F9AB00" } else { "#F59E0B" }
    $OuterCard.BorderBrush = BrushFromHex($borderHex)
    $PillCard.BorderBrush = BrushFromHex($borderHex)
  } else {
    $borderHex = if ($isLight) { "#DDE3EA" } else { "#333537" }
    $OuterCard.BorderBrush = BrushFromHex($borderHex)
    $pillBorder = if ($isLight) { "#D3DCE6" } else { "#3C4043" }
    $PillCard.BorderBrush = BrushFromHex($pillBorder)
  }
}

function Update-PositionAboveGeminiInput([bool]$preferForegroundOnly = $false) {
  $ownHwnd = (New-Object System.Windows.Interop.WindowInteropHelper($Window)).Handle
  $rect = New-Object GeminiWindowLocator+RECT
  $found = if ($preferForegroundOnly) {
    [GeminiWindowLocator]::TryFindForegroundGeminiRect($ownHwnd, [ref]$rect)
  } else {
    [GeminiWindowLocator]::TryFindGeminiRect($ownHwnd, [ref]$rect)
  }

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
    $sidebarOffset = if ($winW -ge 820) { 142 } else { 0 }
    $availW = if ($winW -ge 820) { $winW - 284 } else { $winW }
    $centerX = $tl.X + ($winW / 2.0) + $sidebarOffset

    if ($Script:IsExpanded) {
      $targetW = [Math]::Min(656, [Math]::Max(460, $availW - 24))
      if ([Math]::Abs($OuterCard.Width - $targetW) -gt 2) {
        $OuterCard.Width = $targetW
      }
      $Window.UpdateLayout()
      $popupW = if ($Window.ActualWidth -gt 100) { $Window.ActualWidth } else { $targetW + 24 }
      $popupH = if ($Window.ActualHeight -gt 60) { $Window.ActualHeight } else { 150 }
      $targetLeft = $centerX - ($popupW / 2.0)
      $targetTop = $br.Y - $popupH - 154
    } else {
      # 常驻迷你药丸：贴靠在 Gemini 输入框右上方边缘，不挡输入字和发送按钮
      $Window.UpdateLayout()
      $popupW = if ($Window.ActualWidth -gt 40) { $Window.ActualWidth } else { 190 }
      $popupH = if ($Window.ActualHeight -gt 20) { $Window.ActualHeight } else { 44 }
      $inputRight = [Math]::Min($br.X - 24, $centerX + 340)
      $targetLeft = $inputRight - $popupW
      $targetTop = $br.Y - $popupH - 152
    }
  } else {
    $Window.UpdateLayout()
    $popupW = if ($Window.ActualWidth -gt 40) { $Window.ActualWidth } else { 680 }
    $popupH = if ($Window.ActualHeight -gt 20) { $Window.ActualHeight } else { 140 }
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
  if ($Script:IsExpanded) {
    $PillCard.Visibility = [System.Windows.Visibility]::Collapsed
    $OuterCard.Visibility = [System.Windows.Visibility]::Visible
  } else {
    $OuterCard.Visibility = [System.Windows.Visibility]::Collapsed
    $PillCard.Visibility = [System.Windows.Visibility]::Visible
  }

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

  $dragged = if ($Script:IsExpanded) { $Script:UserDragged } else { $Script:PillUserDragged }
  if ($Window.IsVisible -and (-not $dragged)) {
    $null = $Window.Dispatcher.BeginInvoke(
      [Action]{
        $d = if ($Script:IsExpanded) { $Script:UserDragged } else { $Script:PillUserDragged }
        if ($Window.IsVisible -and (-not $d)) {
          Update-PositionAboveGeminiInput (-not $Script:HasPending)
        }
      },
      [System.Windows.Threading.DispatcherPriority]::Loaded
    )
  }
}

function Render-Snapshot($snap) {
  if (-not $snap) { return }
  $Script:LastMode = [string]$snap.permissionMode

  if ($snap.workspaceDir) {
    $Script:LastWorkspaceDir = [string]$snap.workspaceDir
    $WsPathText.Text = $Script:LastWorkspaceDir
    $leaf = Split-Path -Leaf $Script:LastWorkspaceDir
    if ([string]::IsNullOrWhiteSpace($leaf)) { $leaf = $Script:LastWorkspaceDir }
    $PillWsText.Text = $leaf
    $PillCard.ToolTip = "当前工作区: $($Script:LastWorkspaceDir)`n点击展开本地文件工作台（可拖动位置）"
  }

  $undoCount = 0
  if ($null -ne $snap.undoableCount) { $undoCount = [int]$snap.undoableCount }
  $Script:UndoableCount = $undoCount
  if ($undoCount -gt 0) {
    $BtnUndo.Content = "↩ 撤销($undoCount)"
    $BtnUndo.IsEnabled = $true
    $BtnUndo.Opacity = 1.0
  } else {
    $BtnUndo.Content = "↩ 撤销"
    $BtnUndo.IsEnabled = $false
    $BtnUndo.Opacity = 0.5
  }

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
    Show-Toast "通信失败"
    return $null
  }
}

function Expand-WorkbenchCard([bool]$forceExpandTabs = $false) {
  $Script:IsExpanded = $true
  $Script:UserDragged = $false
  if ($forceExpandTabs) {
    $Script:TabsExpanded = $true
  } else {
    $Script:TabsExpanded = (-not $Script:HasPending)
  }
  Apply-Theme (Get-ClientIsLightTheme)
  Update-SectionLayout
  if (-not $Window.IsVisible) {
    $Window.Opacity = 0.01
    $Window.Show()
  }
  Update-PositionAboveGeminiInput $false
  $Window.Opacity = 1.0
  $Window.Topmost = $false
  $Window.Topmost = $true
}

function Collapse-ToPill {
  $Script:IsExpanded = $false
  $Script:UserDragged = $false
  Update-SectionLayout
  $ownHwnd = (New-Object System.Windows.Interop.WindowInteropHelper($Window)).Handle
  $rect = New-Object GeminiWindowLocator+RECT
  if ([GeminiWindowLocator]::TryFindForegroundGeminiRect($ownHwnd, [ref]$rect)) {
    if (-not $Window.IsVisible) {
      $Window.Opacity = 0.01
      $Window.Show()
    }
    if (-not $Script:PillUserDragged) {
      Update-PositionAboveGeminiInput $true
    }
    $Window.Opacity = 1.0
  } else {
    $Window.Hide()
  }
}

$Window.Add_SizeChanged({
  $dragged = if ($Script:IsExpanded) { $Script:UserDragged } else { $Script:PillUserDragged }
  if ($Window.IsVisible -and (-not $dragged)) {
    Update-PositionAboveGeminiInput (-not $Script:HasPending)
  }
})

# 常驻药丸交互：轻点展开工作台，按住拖动可自由调整停靠位置
$PillCard.Add_MouseLeftButtonDown({
  if ($_.LeftButton -eq [System.Windows.Input.MouseButtonState]::Pressed) {
    $oldL = $Window.Left
    $oldT = $Window.Top
    $Window.DragMove()
    $moved = [Math]::Abs($Window.Left - $oldL) -gt 4 -or [Math]::Abs($Window.Top - $oldT) -gt 4
    if ($moved) {
      $Script:PillUserDragged = $true
    } else {
      Expand-WorkbenchCard $true
    }
  }
})

# 展开卡片顶部拖拽栏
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
    $null = Send-OverlayDecision @{ action = "deny"; approval_id = $Script:CurrentApprovalId }
    $Script:CurrentApprovalId = ""
    $Script:HasPending = $false
  }
  Collapse-ToPill
})

# 免终端：弹出 Windows 原生目录选择器热切换工作区
$BtnSwitchWs.Add_Click({
  $Script:DialogOpen = $true
  try {
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = "选择新的默认工作区目录（选中后立即生效并保存到 config.json）"
    $dlg.ShowNewFolderButton = $true
    if ($Script:LastWorkspaceDir -and [System.IO.Directory]::Exists($Script:LastWorkspaceDir)) {
      $dlg.SelectedPath = $Script:LastWorkspaceDir
    }
    $result = $dlg.ShowDialog()
    if ($result -eq [System.Windows.Forms.DialogResult]::OK -and -not [string]::IsNullOrWhiteSpace($dlg.SelectedPath)) {
      $res = Send-OverlayDecision @{ action = "set_workspace"; dir = $dlg.SelectedPath }
      if ($res -and $res.ok) {
        if ($res.snapshot) { Render-Snapshot $res.snapshot }
        Show-Toast "已切换工作区"
      } elseif ($res -and $res.error) {
        Show-Toast "切换失败"
        [System.Windows.Forms.MessageBox]::Show($res.error, "切换工作区失败", [System.Windows.Forms.MessageBoxButtons]::OK, [System.Windows.Forms.MessageBoxIcon]::Warning) | Out-Null
      }
    }
  } finally {
    $Script:DialogOpen = $false
  }
})

# 一键撤销最近一次文件修改
$BtnUndo.Add_Click({
  if ($Script:UndoableCount -le 0) { return }
  $res = Send-OverlayDecision @{ action = "undo_snapshot" }
  if ($res -and $res.ok) {
    if ($res.snapshot) { Render-Snapshot $res.snapshot }
    Show-Toast "已撤销上次修改"
  } elseif ($res -and $res.error) {
    Show-Toast "撤销失败"
  }
})

# 打开本机安全管理台
$BtnOpenAdmin.Add_Click({
  Start-Process "http://127.0.0.1:$AdminPort" -ErrorAction SilentlyContinue
})

# 点击工作区路径条，直接在资源管理器打开该文件夹
$WorkspaceBar.Add_MouseLeftButtonUp({
  if ($Script:LastWorkspaceDir -and [System.IO.Directory]::Exists($Script:LastWorkspaceDir)) {
    Start-Process "explorer.exe" -ArgumentList "`"$($Script:LastWorkspaceDir)`"" -ErrorAction SilentlyContinue
  }
})

# 后台静默重启服务（免终端）
$BtnRestart.Add_Click({
  $vbs = Join-Path $ScriptDir "launch-silent.vbs"
  if ([System.IO.File]::Exists($vbs)) {
    Show-Toast "正在重启..."
    $PortConns = Get-NetTCPConnection -LocalPort $AdminPort -State Listen -ErrorAction SilentlyContinue
    if ($PortConns) {
      $Pids = $PortConns | Select-Object -ExpandProperty OwningProcess -Unique | Where-Object { $_ -gt 4 }
      foreach ($pId in $Pids) {
        Stop-Process -Id $pId -Force -ErrorAction SilentlyContinue
      }
    }
    Start-Sleep -Milliseconds 300
    Start-Process "wscript.exe" -ArgumentList "`"$vbs`"" -ErrorAction SilentlyContinue
    $Window.Dispatcher.InvokeShutdown()
  }
})

$TabReadOnly.Add_Click({
  $res = Send-OverlayDecision @{ action = "set_mode"; mode = "read_only" }
  if ($res -and $res.snapshot) { Render-Snapshot $res.snapshot; Show-Toast "已切只读" }
})

$TabAutoWs.Add_Click({
  $res = Send-OverlayDecision @{ action = "set_mode"; mode = "auto_workspace" }
  if ($res -and $res.snapshot) { Render-Snapshot $res.snapshot; Show-Toast "已切自主" }
})

$TabFullAccess.Add_Click({
  $res = Send-OverlayDecision @{ action = "set_mode"; mode = "full_access" }
  if ($res -and $res.snapshot) {
    Render-Snapshot $res.snapshot
    Show-Toast "已切放行"
  }
})

$BtnApproveOnce.Add_Click({
  if ($Script:CurrentApprovalId -eq "") { return }
  $id = $Script:CurrentApprovalId
  $res = Send-OverlayDecision @{ action = "approve_once"; approval_id = $id }
  if ($res -and $res.snapshot) { Render-Snapshot $res.snapshot }
  if (-not $Script:HasPending) { Collapse-ToPill }
})

$BtnApproveDir.Add_Click({
  if ($Script:CurrentApprovalId -eq "") { return }
  $id = $Script:CurrentApprovalId
  $res = Send-OverlayDecision @{ action = "approve_dir"; approval_id = $id }
  if ($res -and $res.snapshot) { Render-Snapshot $res.snapshot }
  if (-not $Script:HasPending) { Collapse-ToPill }
})

$BtnDeny.Add_Click({
  if ($Script:CurrentApprovalId -eq "") { return }
  $id = $Script:CurrentApprovalId
  $res = Send-OverlayDecision @{ action = "deny"; approval_id = $id }
  if ($res -and $res.snapshot) { Render-Snapshot $res.snapshot }
  if (-not $Script:HasPending) { Collapse-ToPill }
})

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

  if ($Script:ToastExpireTick -gt 0 -and $Script:TickCount -ge $Script:ToastExpireTick) {
    $ToastHintText.Text = ""
    $Script:ToastExpireTick = 0
  }

  # 每 240ms 检查 Gemini 是否在前台：前台时常驻药丸自动跟随显示，切到其它软件且无待审批时自动隐藏零打扰
  if ((-not $Script:DialogOpen) -and ($Script:TickCount % 4 -eq 0)) {
    $ownHwnd = (New-Object System.Windows.Interop.WindowInteropHelper($Window)).Handle
    $fgRect = New-Object GeminiWindowLocator+RECT
    $geminiActive = [GeminiWindowLocator]::TryFindForegroundGeminiRect($ownHwnd, [ref]$fgRect)

    if ($Script:HasPending) {
      if (-not $Script:IsExpanded) {
        Expand-WorkbenchCard $false
      } elseif (-not $Window.IsVisible) {
        $Window.Opacity = 1.0
        $Window.Show()
      }
      if (-not $Script:UserDragged) {
        Update-PositionAboveGeminiInput $false
      }
    } elseif ($geminiActive) {
      if (-not $Window.IsVisible) {
        Apply-Theme (Get-ClientIsLightTheme)
        Update-SectionLayout
        $Window.Opacity = 0.01
        $Window.Show()
        $dragged = if ($Script:IsExpanded) { $Script:UserDragged } else { $Script:PillUserDragged }
        if (-not $dragged) { Update-PositionAboveGeminiInput $true }
        $Window.Opacity = 1.0
        $Window.Topmost = $false
        $Window.Topmost = $true
      } else {
        $dragged = if ($Script:IsExpanded) { $Script:UserDragged } else { $Script:PillUserDragged }
        if (-not $dragged) { Update-PositionAboveGeminiInput $true }
      }
    } else {
      # 切去其它应用时自动隐藏并重置展开态为药丸，避免挡住其它窗口
      if ($Window.IsVisible) {
        $Script:IsExpanded = $false
        $Window.Hide()
      }
    }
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
            Expand-WorkbenchCard ($ev -eq "show_panel")
          } elseif ($ev -eq "sync" -and (-not $hasPending) -and $Window.IsVisible -and $Script:CurrentApprovalId -eq "") {
            $dragged = if ($Script:IsExpanded) { $Script:UserDragged } else { $Script:PillUserDragged }
            if (-not $dragged) { Update-PositionAboveGeminiInput $true }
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

# 初始化时先隐身预热 WPF 渲染管线，之后进入后台消息循环等待 Gemini 窗口出现或审批唤醒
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
