﻿param(
  [int]$AdminPort = 8788
)

$ErrorActionPreference = "Stop"
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$TokenPath = Join-Path $ScriptDir ".data\overlay.token"

# 单实例互斥锁：防止重复启动多个悬浮守护进程（重启场景下短暂等待旧实例释放锁）
$Script:AppMutex = New-Object System.Threading.Mutex($false, "Local\LocalFsMcpOverlayDaemonMutex")
$HasMutex = $false
try {
  $HasMutex = $Script:AppMutex.WaitOne(3500, $false)
} catch [System.Threading.AbandonedMutexException] {
  $HasMutex = $true
}
if (-not $HasMutex) {
  try { $Script:AppMutex.Dispose() } catch {}
  exit 0
}

Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase, System.Net.Http, System.Windows.Forms, System.Drawing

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
    <!-- 态 1：常驻 Gemini 迷你药丸按钮 (NS2 风格常驻流光边框，轻点展开，按住拖动，右键复位) -->
    <Border Name="PillCard"
            Margin="10"
            CornerRadius="18"
            Background="#F21E1F20"
            BorderBrush="#3C4043"
            BorderThickness="1.15"
            Padding="11,5.5"
            Cursor="Hand"
            Visibility="Visible"
            ToolTip="点击展开本地文件工作台（按住拖动调整位置，右键恢复默认位置）">
      <Border.Effect>
        <DropShadowEffect BlurRadius="18" ShadowDepth="3" Opacity="0.40" Color="#000000" />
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
        <Ellipse Name="PillStatusDot" Width="7" Height="7" Margin="0,0,6,0" Fill="#8E918F" VerticalAlignment="Center" />
        <TextBlock Name="PillModeText" Text="自主处理" Foreground="#E3E3E3" FontSize="11.5" FontWeight="SemiBold" VerticalAlignment="Center" />
        <TextBlock Name="PillSep" Text=" · " Foreground="#8E918F" FontSize="11" VerticalAlignment="Center" />
        <TextBlock Name="PillWsText" Text="workspace" Foreground="#A8C7FA" FontSize="11" FontWeight="Medium" MaxWidth="140" TextTrimming="CharacterEllipsis" VerticalAlignment="Center" />
        <TextBlock Name="PillActivityText" Text="" Foreground="#A8C7FA" FontSize="11" FontWeight="SemiBold" Margin="5,0,0,0" MaxWidth="170" TextTrimming="CharacterEllipsis" Visibility="Collapsed" VerticalAlignment="Center" />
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
            <Button Name="BtnPreview" Margin="0,0,5,0" Padding="8,2.5" Background="#282A2C" Foreground="#C4C7C5" BorderBrush="#444746" BorderThickness="1" FontSize="10.5" Cursor="Hand" ToolTip="预览 AI 最近修改/删除的文件内容差异 (Diff)" Content="📝 预览" />
            <Button Name="BtnUndo" Margin="0,0,5,0" Padding="8,2.5" Background="#282A2C" Foreground="#C4C7C5" BorderBrush="#444746" BorderThickness="1" FontSize="10.5" Cursor="Hand" ToolTip="一键撤销最近一次 AI 文件修改或删除" Content="↩ 撤销" />
            <Button Name="BtnOpenAdmin" Margin="0,0,5,0" Padding="8,2.5" Background="#282A2C" Foreground="#C4C7C5" BorderBrush="#444746" BorderThickness="1" FontSize="10.5" Cursor="Hand" ToolTip="弹出原生本地安全管理台桌面窗口" Content="🎛 控制台" />
            <Button Name="BtnRestart" Margin="0,0,5,0" Padding="7,2.5" Background="#282A2C" Foreground="#C4C7C5" BorderBrush="#444746" BorderThickness="1" FontSize="10.5" Cursor="Hand" ToolTip="后台静默重启 MCP 服务" Content="🔄" />
            <Button Name="BtnStop" Margin="0,0,4,0" Padding="7,2.5" Background="#3A2424" Foreground="#F2B8B5" BorderBrush="#5C3232" BorderThickness="1" FontSize="10.5" Cursor="Hand" ToolTip="彻底停止 MCP 后台服务与公网转发并退出药丸" Content="⏻" />
            <Button Name="CloseBtn" Content="✕" Width="22" Height="22"
                    Background="Transparent" Foreground="#9AA0A6" BorderThickness="0" FocusVisualStyle="{x:Null}"
                    FontSize="11" Cursor="Hand" ToolTip="收起回药丸按钮" />
          </StackPanel>
        </Grid>

        <!-- 当前工作区路径信息条 (点击直接用资源管理器打开) -->
        <Border Name="WorkspaceBar" Margin="0,0,0,6" Background="#161718" CornerRadius="10" Padding="9,4.5" BorderBrush="#282A2C" BorderThickness="1" Cursor="Hand" ToolTip="点击在文件资源管理器中打开当前工作区">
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

        <!-- 常用工作区快捷胶囊条 (有 2 个及以上历史工作区时自动显示，左键秒切，右键移除) -->
        <StackPanel Name="RecentWsRow" Orientation="Horizontal" Margin="2,0,2,6" Visibility="Collapsed">
          <TextBlock Name="RecentWsLabel" Text="最近:" Foreground="#8E918F" FontSize="10" Margin="0,2,6,0" VerticalAlignment="Top" />
          <WrapPanel Name="RecentWsWrap" Orientation="Horizontal" MaxWidth="590" />
        </StackPanel>

        <!-- 实时连接与工作状态条（解决长时间“正在连接”时无反馈的问题） -->
        <Border Name="ActivityBar" Margin="0,0,0,7" Background="#161718" CornerRadius="10" Padding="9,4.5" BorderBrush="#282A2C" BorderThickness="1">
          <Grid>
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="Auto" />
              <ColumnDefinition Width="*" />
              <ColumnDefinition Width="Auto" />
            </Grid.ColumnDefinitions>
            <Ellipse Name="ActivityDot" Width="7" Height="7" Margin="0,0,7,0" Fill="#8E918F" VerticalAlignment="Center" />
            <TextBlock Name="ActivityText" Grid.Column="1" Text="等待同步连接状态..." Foreground="#C4C7C5" FontSize="10.5" TextTrimming="CharacterEllipsis" VerticalAlignment="Center" />
            <TextBlock Name="ActivityRightText" Grid.Column="2" Text="" Foreground="#8E918F" FontSize="10.5" Margin="8,0,0,0" VerticalAlignment="Center" />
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

        <!-- 修改文件差异预览抽屉 (点击「📝 预览」展开/收起) -->
        <Border Name="PreviewSection" Visibility="Collapsed" Margin="0,7,0,0"
                Background="#161718" CornerRadius="14" Padding="10,8"
                BorderBrush="#333537" BorderThickness="1">
          <StackPanel>
            <Grid Margin="0,0,0,6">
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*" />
                <ColumnDefinition Width="Auto" />
              </Grid.ColumnDefinitions>
              <StackPanel Orientation="Vertical" VerticalAlignment="Center">
                <TextBlock Name="PreviewTitle" Text="📝 文件修改预览" Foreground="#E3E3E3" FontSize="11.5" FontWeight="SemiBold" TextTrimming="CharacterEllipsis" />
                <TextBlock Name="PreviewMeta" Text="" Foreground="#8E918F" FontSize="10.5" Margin="0,1,0,0" TextTrimming="CharacterEllipsis" />
              </StackPanel>
              <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center" Margin="8,0,0,0">
                <Button Name="BtnPrevSnap" Margin="0,0,4,0" Padding="7,2" Background="#282A2C" Foreground="#E3E3E3" BorderBrush="#444746" BorderThickness="1" FontSize="10.5" Cursor="Hand" ToolTip="查看更新一条修改" Content="◀" />
                <Button Name="BtnNextSnap" Margin="0,0,5,0" Padding="7,2" Background="#282A2C" Foreground="#E3E3E3" BorderBrush="#444746" BorderThickness="1" FontSize="10.5" Cursor="Hand" ToolTip="查看更早一条修改" Content="▶" />
                <Button Name="BtnPreviewUndo" Margin="0,0,5,0" Padding="8,2" Background="#3C2525" Foreground="#F2B8B5" BorderBrush="#5C3232" BorderThickness="1" FontSize="10.5" FontWeight="SemiBold" Cursor="Hand" ToolTip="撤销当前预览的这次文件修改" Content="↩ 撤销此项" />
                <Button Name="BtnClosePreview" Padding="6,2" Background="Transparent" Foreground="#9AA0A6" BorderThickness="0" FontSize="11" Cursor="Hand" ToolTip="收起预览" Content="✕" />
              </StackPanel>
            </Grid>
            <Border Name="PreviewDiffBox" Background="#101113" CornerRadius="9" Padding="6,4" BorderBrush="#282A2C" BorderThickness="1">
              <ScrollViewer MaxHeight="220" VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto">
                <StackPanel Name="PreviewDiffLines" />
              </ScrollViewer>
            </Border>
          </StackPanel>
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
$PillStatusDot = $Window.FindName("PillStatusDot")
$PillModeText = $Window.FindName("PillModeText")
$PillSep = $Window.FindName("PillSep")
$PillWsText = $Window.FindName("PillWsText")
$PillActivityText = $Window.FindName("PillActivityText")
$PillChevron = $Window.FindName("PillChevron")

$OuterCard = $Window.FindName("OuterCard")
$OuterShadow = $OuterCard.Effect
$DragBar = $Window.FindName("DragBar")
$TitleText = $Window.FindName("TitleText")
$ModeToggleBtn = $Window.FindName("ModeToggleBtn")
$StatusHint = $Window.FindName("StatusHint")
$ModeChevron = $Window.FindName("ModeChevron")
$BtnSwitchWs = $Window.FindName("BtnSwitchWs")
$BtnPreview = $Window.FindName("BtnPreview")
$BtnUndo = $Window.FindName("BtnUndo")
$BtnOpenAdmin = $Window.FindName("BtnOpenAdmin")
$BtnRestart = $Window.FindName("BtnRestart")
$BtnStop = $Window.FindName("BtnStop")
$CloseBtn = $Window.FindName("CloseBtn")
$RecentWsRow = $Window.FindName("RecentWsRow")
$RecentWsLabel = $Window.FindName("RecentWsLabel")
$RecentWsWrap = $Window.FindName("RecentWsWrap")
$PreviewSection = $Window.FindName("PreviewSection")
$PreviewTitle = $Window.FindName("PreviewTitle")
$PreviewMeta = $Window.FindName("PreviewMeta")
$BtnPrevSnap = $Window.FindName("BtnPrevSnap")
$BtnNextSnap = $Window.FindName("BtnNextSnap")
$BtnPreviewUndo = $Window.FindName("BtnPreviewUndo")
$BtnClosePreview = $Window.FindName("BtnClosePreview")
$PreviewDiffBox = $Window.FindName("PreviewDiffBox")
$PreviewDiffLines = $Window.FindName("PreviewDiffLines")
$WorkspaceBar = $Window.FindName("WorkspaceBar")
$WsBarLabel = $Window.FindName("WsBarLabel")
$WsPathText = $Window.FindName("WsPathText")
$ToastHintText = $Window.FindName("ToastHintText")
$ActivityBar = $Window.FindName("ActivityBar")
$ActivityDot = $Window.FindName("ActivityDot")
$ActivityText = $Window.FindName("ActivityText")
$ActivityRightText = $Window.FindName("ActivityRightText")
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
foreach ($b in @($ModeToggleBtn, $BtnSwitchWs, $BtnPreview, $BtnUndo, $BtnOpenAdmin, $BtnRestart, $BtnStop, $BtnPrevSnap, $BtnNextSnap, $BtnPreviewUndo)) {
  $b.Template = $MiniBtnTemplate
  $b.FocusVisualStyle = $null
}
$WsChipTemplate = New-PillButtonTemplate 9

# NS2 风格常驻珍珠虹彩流光边框引擎（GPU 硬件 DoubleAnimation + SpreadMethod=Repeat 无缝斜向循环，隐藏时自动休眠 0 占用）
function New-Ns2FlowBrush([string[]]$hexStops) {
  $brush = New-Object System.Windows.Media.LinearGradientBrush
  $brush.MappingMode = [System.Windows.Media.BrushMappingMode]::RelativeToBoundingBox
  $brush.SpreadMethod = [System.Windows.Media.GradientSpreadMethod]::Repeat
  $brush.StartPoint = New-Object System.Windows.Point(0, 0)
  $brush.EndPoint = New-Object System.Windows.Point(1, 0.4)
  $count = $hexStops.Length
  for ($i = 0; $i -lt $count; $i++) {
    $offset = if ($count -gt 1) { [double]$i / [double]($count - 1) } else { 0.0 }
    $color = [System.Windows.Media.ColorConverter]::ConvertFromString($hexStops[$i])
    $brush.GradientStops.Add((New-Object System.Windows.Media.GradientStop($color, $offset)))
  }
  $xform = New-Object System.Windows.Media.TranslateTransform(0, 0)
  $brush.RelativeTransform = $xform
  return @{ Brush = $brush; Transform = $xform }
}

# 淡雅珍珠极光细线调色盘（克制半透明流光，不刺眼不厚重）
$Script:FlowDark = New-Ns2FlowBrush @("#B05CC8FF", "#A86EE2C2", "#A8F0D68A", "#B0E68BBF", "#B0A98CF5", "#B06EA4FF", "#B05CC8FF")
$Script:FlowLight = New-Ns2FlowBrush @("#9E3CA6F0", "#9636C29B", "#9EE0B452", "#9EE072AA", "#9E9478EB", "#9E4C8BF5", "#9E3CA6F0")
$Script:FlowBusy = New-Ns2FlowBrush @("#C84CD8FF", "#C85B9BFF", "#C8A67FE8", "#C84CD8FF", "#C85B9BFF", "#C8A67FE8", "#C84CD8FF")

$Script:FlowRunning = $false
$Script:FlowSpeedMode = ""

function Sync-FlowAnimation([bool]$shouldRun, [bool]$isBusy = $false) {
  $targetSpeed = if ($isBusy) { "busy" } else { "idle" }
  if (-not $shouldRun) {
    if ($Script:FlowRunning) {
      foreach ($pair in @($Script:FlowDark, $Script:FlowLight, $Script:FlowBusy)) {
        try { $pair.Transform.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $null) } catch {}
      }
      $Script:FlowRunning = $false
      $Script:FlowSpeedMode = ""
    }
    return
  }

  if ($Script:FlowRunning -and $Script:FlowSpeedMode -eq $targetSpeed) { return }

  $sec = if ($isBusy) { 1.8 } else { 4.6 }
  $anim = New-Object System.Windows.Media.Animation.DoubleAnimation
  # 数学精确无缝周期：EndPoint=(1,0.4) -> 1^2 + 0.4^2 = 1.16，X 走完 1.16 恰好等于 1.0000 个 Repeat 周期，零跳变接缝
  $anim.From = 0.0
  $anim.To = 1.16
  $anim.Duration = [System.Windows.Duration]::new([TimeSpan]::FromSeconds($sec))
  $anim.RepeatBehavior = [System.Windows.Media.Animation.RepeatBehavior]::Forever

  foreach ($pair in @($Script:FlowDark, $Script:FlowLight, $Script:FlowBusy)) {
    try {
      $pair.Transform.BeginAnimation([System.Windows.Media.TranslateTransform]::XProperty, $anim)
    } catch {}
  }
  $Script:FlowRunning = $true
  $Script:FlowSpeedMode = $targetSpeed
}

function Get-ActiveFlowBrush {
  if ($Script:ActiveTasks.Count -gt 0) { return $Script:FlowBusy.Brush }
  if ($Script:IsLightTheme) { return $Script:FlowLight.Brush }
  return $Script:FlowDark.Brush
}

$Script:RecentWorkspaces = @()
$Script:PillHovered = $false
$Script:AdminWindow = $null
$Script:AdminUi = $null
$Script:AdminLastSnap = $null
$Script:AdminSelectedSnapId = ""
$Script:AdminLastDiffPreview = $null

function Test-AnyOverlayVisible {
  if ($Window.IsVisible) { return $true }
  if ($null -ne $Script:AdminWindow -and $Script:AdminWindow.IsVisible) { return $true }
  return $false
}

function Start-FadeInWindow([int]$durationMs = 135) {
  try {
    $anim = New-Object System.Windows.Media.Animation.DoubleAnimation
    $anim.From = 0.08
    $anim.To = 1.0
    $anim.Duration = [System.Windows.Duration]::new([TimeSpan]::FromMilliseconds($durationMs))
    $ease = New-Object System.Windows.Media.Animation.CubicEase
    $ease.EasingMode = [System.Windows.Media.Animation.EasingMode]::EaseOut
    $anim.EasingFunction = $ease
    $Window.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $anim)
  } catch {
    $Window.Opacity = 1.0
  }
}

function Render-RecentWorkspaces {
  $RecentWsWrap.Children.Clear()
  if ($null -eq $Script:RecentWorkspaces -or $Script:RecentWorkspaces.Count -lt 2) {
    $RecentWsRow.Visibility = [System.Windows.Visibility]::Collapsed
    return
  }
  $RecentWsRow.Visibility = [System.Windows.Visibility]::Visible
  $isLight = $Script:IsLightTheme
  $RecentWsLabel.Foreground = BrushFromHex($(if ($isLight) { "#5F6368" } else { "#8E918F" }))

  foreach ($dirPath in $Script:RecentWorkspaces) {
    $p = [string]$dirPath
    if ([string]::IsNullOrWhiteSpace($p)) { continue }
    $isCurrent = $p.Equals($Script:LastWorkspaceDir, [System.StringComparison]::OrdinalIgnoreCase)
    $leaf = Split-Path -Leaf $p
    if ([string]::IsNullOrWhiteSpace($leaf)) { $leaf = $p }
    if ($leaf.Length -gt 20) { $leaf = $leaf.Substring(0, 18) + "…" }

    $chip = New-Object System.Windows.Controls.Button
    $chip.Template = $WsChipTemplate
    $chip.FocusVisualStyle = $null
    $chip.Cursor = [System.Windows.Input.Cursors]::Hand
    $chip.Margin = New-Object System.Windows.Thickness(0, 0, 5, 3)
    $chip.Padding = New-Object System.Windows.Thickness(7, 2, 7, 2)
    $chip.FontSize = 10
    $chip.BorderThickness = New-Object System.Windows.Thickness(1)
    $chip.Tag = $p

    if ($isCurrent) {
      $chip.Content = "● $leaf"
      $chip.FontWeight = [System.Windows.FontWeights]::SemiBold
      $chip.Background = BrushFromHex($(if ($isLight) { "#D3E3FD" } else { "#004A77" }))
      $chip.BorderBrush = BrushFromHex($(if ($isLight) { "#A8C7FA" } else { "#4C8DF6" }))
      $chip.Foreground = BrushFromHex($(if ($isLight) { "#041E49" } else { "#C2E7FF" }))
      $chip.ToolTip = "当前工作区: $p"
    } else {
      $chip.Content = $leaf
      $chip.Background = BrushFromHex($(if ($isLight) { "#F0F4F9" } else { "#222426" }))
      $chip.BorderBrush = BrushFromHex($(if ($isLight) { "#D3DCE6" } else { "#3C4043" }))
      $chip.Foreground = BrushFromHex($(if ($isLight) { "#3C4043" } else { "#C4C7C5" }))
      $chip.ToolTip = "点击一键切换工作区：$p`n（右键从最近列表移除）"
      $chip.Add_Click({
        param($sender, $e)
        $targetDir = [string]$sender.Tag
        if (-not [string]::IsNullOrWhiteSpace($targetDir)) {
          $res = Send-OverlayDecision @{ action = "set_workspace"; dir = $targetDir }
          if ($res -and $res.ok) {
            if ($res.snapshot) { Render-Snapshot $res.snapshot }
            Show-Toast "已秒切工作区"
          }
        }
      })
      $chip.Add_MouseRightButtonUp({
        param($sender, $e)
        $targetDir = [string]$sender.Tag
        if (-not [string]::IsNullOrWhiteSpace($targetDir)) {
          $res = Send-OverlayDecision @{ action = "remove_workspace_history"; dir = $targetDir }
          if ($res -and $res.ok -and $res.snapshot) {
            Render-Snapshot $res.snapshot
            Show-Toast "已移除历史项"
          }
        }
      })
    }
    [void]$RecentWsWrap.Children.Add($chip)
  }
}
$CloseBtn.Template = $CloseBtnTemplate
$CloseBtn.FocusVisualStyle = $null
$BtnClosePreview.Template = $CloseBtnTemplate
$BtnClosePreview.FocusVisualStyle = $null

$Script:CurrentApprovalId = ""
$Script:UserDragged = $false
$Script:HasPillCustomOffset = $false
$Script:PillOffsetX = 0.0
$Script:PillOffsetY = 0.0
$Script:IsDragging = $false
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
$Script:ServerOnline = $true
$Script:ConsecutivePollFailures = 0
$Script:NextPollRetryTick = 0
$Script:RuntimeState = $null
$Script:ActiveTasks = @()
$Script:SpinnerIdx = 0
$Script:SpinnerFrames = @("⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏")
$Script:LastHeartbeatKey = ""
$Script:HeartbeatFlashUntilTick = 0
$Script:LastFinishedAtMs = 0
$Script:CompletionFlashUntilTick = 0
$Script:RecentSnapshots = @()
$Script:PreviewOpen = $false
$Script:PreviewIndex = 0
$Script:LastPreviewData = $null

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
    if ($PillShadow) { $PillShadow.Opacity = 0.16; $PillShadow.BlurRadius = 15 }
    $PillModeText.Foreground = BrushFromHex("#1F1F1F")
    $PillSep.Foreground = BrushFromHex("#8E918F")
    $PillWsText.Foreground = BrushFromHex("#0B57D0")
    $PillChevron.Foreground = BrushFromHex("#5F6368")

    $OuterCard.Background = BrushFromHex("#FAFFFFFF")
    if ($OuterShadow) { $OuterShadow.Opacity = 0.16; $OuterShadow.BlurRadius = 20 }
    $TitleText.Foreground = BrushFromHex("#1F1F1F")
    foreach ($b in @($ModeToggleBtn, $BtnSwitchWs, $BtnPreview, $BtnUndo, $BtnOpenAdmin, $BtnRestart, $BtnPrevSnap, $BtnNextSnap)) {
      $b.Background = BrushFromHex("#F0F4F9")
      $b.BorderBrush = BrushFromHex("#D3DCE6")
      $b.Foreground = BrushFromHex("#1F1F1F")
    }
    $PreviewSection.Background = BrushFromHex("#F4F7FB")
    $PreviewSection.BorderBrush = BrushFromHex("#DDE3EA")
    if ($Script:PreviewOpen) {
      $BtnPreview.Background = BrushFromHex("#D3E3FD")
      $BtnPreview.BorderBrush = BrushFromHex("#A8C7FA")
      $BtnPreview.Foreground = BrushFromHex("#0B57D0")
    }
    $PreviewTitle.Foreground = BrushFromHex("#1F1F1F")
    $PreviewMeta.Foreground = BrushFromHex("#5F6368")
    $PreviewDiffBox.Background = BrushFromHex("#FFFFFF")
    $PreviewDiffBox.BorderBrush = BrushFromHex("#E1E6EE")
    $BtnPreviewUndo.Background = BrushFromHex("#FCE8E6")
    $BtnPreviewUndo.Foreground = BrushFromHex("#B3261E")
    $BtnPreviewUndo.BorderBrush = BrushFromHex("#F6AEA9")
    $BtnStop.Background = BrushFromHex("#FCE8E6")
    $BtnStop.Foreground = BrushFromHex("#B3261E")
    $BtnStop.BorderBrush = BrushFromHex("#F6AEA9")
    $BtnClosePreview.Foreground = BrushFromHex("#5F6368")
    $StatusHint.Foreground = BrushFromHex("#1F1F1F")
    $ModeChevron.Foreground = BrushFromHex("#5F6368")
    $CloseBtn.Foreground = BrushFromHex("#5F6368")

    $WorkspaceBar.Background = BrushFromHex("#F4F7FB")
    $WorkspaceBar.BorderBrush = BrushFromHex("#E1E6EE")
    $WsBarLabel.Foreground = BrushFromHex("#5F6368")
    $WsPathText.Foreground = BrushFromHex("#0B57D0")
    $ToastHintText.Foreground = BrushFromHex("#137333")
    $ActivityBar.Background = BrushFromHex("#F4F7FB")
    $ActivityBar.BorderBrush = BrushFromHex("#E1E6EE")
    $ActivityText.Foreground = BrushFromHex("#3C4043")
    $ActivityRightText.Foreground = BrushFromHex("#5F6368")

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
    if ($PillShadow) { $PillShadow.Opacity = 0.42; $PillShadow.BlurRadius = 18 }
    $PillModeText.Foreground = BrushFromHex("#E3E3E3")
    $PillSep.Foreground = BrushFromHex("#8E918F")
    $PillWsText.Foreground = BrushFromHex("#A8C7FA")
    $PillChevron.Foreground = BrushFromHex("#9AA0A6")

    $OuterCard.Background = BrushFromHex("#F71E1F20")
    if ($OuterShadow) { $OuterShadow.Opacity = 0.45; $OuterShadow.BlurRadius = 24 }
    $TitleText.Foreground = BrushFromHex("#E3E3E3")
    foreach ($b in @($ModeToggleBtn, $BtnSwitchWs, $BtnPreview, $BtnUndo, $BtnOpenAdmin, $BtnRestart, $BtnPrevSnap, $BtnNextSnap)) {
      $b.Background = BrushFromHex("#282A2C")
      $b.BorderBrush = BrushFromHex("#444746")
      $b.Foreground = BrushFromHex("#E3E3E3")
    }
    $PreviewSection.Background = BrushFromHex("#161718")
    $PreviewSection.BorderBrush = BrushFromHex("#333537")
    if ($Script:PreviewOpen) {
      $BtnPreview.Background = BrushFromHex("#004A77")
      $BtnPreview.BorderBrush = BrushFromHex("#4C8DF6")
      $BtnPreview.Foreground = BrushFromHex("#C2E7FF")
    }
    $PreviewTitle.Foreground = BrushFromHex("#E3E3E3")
    $PreviewMeta.Foreground = BrushFromHex("#8E918F")
    $PreviewDiffBox.Background = BrushFromHex("#101113")
    $PreviewDiffBox.BorderBrush = BrushFromHex("#282A2C")
    $BtnPreviewUndo.Background = BrushFromHex("#3C2525")
    $BtnPreviewUndo.Foreground = BrushFromHex("#F2B8B5")
    $BtnPreviewUndo.BorderBrush = BrushFromHex("#5C3232")
    $BtnClosePreview.Foreground = BrushFromHex("#9AA0A6")
    $StatusHint.Foreground = BrushFromHex("#E3E3E3")
    $ModeChevron.Foreground = BrushFromHex("#C4C7C5")
    $CloseBtn.Foreground = BrushFromHex("#9AA0A6")

    $WorkspaceBar.Background = BrushFromHex("#161718")
    $WorkspaceBar.BorderBrush = BrushFromHex("#282A2C")
    $WsBarLabel.Foreground = BrushFromHex("#8E918F")
    $WsPathText.Foreground = BrushFromHex("#A8C7FA")
    $ToastHintText.Foreground = BrushFromHex("#81C995")
    $ActivityBar.Background = BrushFromHex("#161718")
    $ActivityBar.BorderBrush = BrushFromHex("#282A2C")
    $ActivityText.Foreground = BrushFromHex("#C4C7C5")
    $ActivityRightText.Foreground = BrushFromHex("#8E918F")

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
    $BtnStop.Background = BrushFromHex("#3A2424")
    $BtnStop.Foreground = BrushFromHex("#F2B8B5")
    $BtnStop.BorderBrush = BrushFromHex("#5C3232")
  }

  Update-ModeHighlight $Script:LastMode $Script:HasPending
  if ($Script:LastPreviewData) { Render-DiffPreview $Script:LastPreviewData }
  Render-RecentWorkspaces
  if ($Script:AdminWindow -and $Script:AdminWindow.IsVisible) {
    Apply-AdminConsoleTheme $isLight
    if ($Script:AdminLastSnap) { Render-AdminConsoleData $Script:AdminLastSnap }
  }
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
  } elseif (-not $Script:ServerOnline) {
    $borderHex = if ($isLight) { "#D93025" } else { "#EA4335" }
    $OuterCard.BorderBrush = BrushFromHex($borderHex)
    $PillCard.BorderBrush = BrushFromHex($borderHex)
  } else {
    # NS2 常驻流光边框：正常空闲=淡雅彩虹慢流，AI 干活中=高能蓝紫快流（引用判重防闪烁）
    $flowBrush = Get-ActiveFlowBrush
    if (-not [object]::ReferenceEquals($OuterCard.BorderBrush, $flowBrush)) {
      $OuterCard.BorderBrush = $flowBrush
    }
    if (-not [object]::ReferenceEquals($PillCard.BorderBrush, $flowBrush)) {
      $PillCard.BorderBrush = $flowBrush
    }
    if ($Script:AdminUi -and $Script:AdminUi.Card -and (-not [object]::ReferenceEquals($Script:AdminUi.Card.BorderBrush, $flowBrush))) {
      $Script:AdminUi.Card.BorderBrush = $flowBrush
    }
    Sync-FlowAnimation (Test-AnyOverlayVisible) ($Script:ActiveTasks.Count -gt 0)
  }
}

function Format-AgeText([double]$tsMs, [double]$nowMs) {
  if ($tsMs -le 0) { return "尚未通信" }
  $sec = [Math]::Max(0, [int][Math]::Floor(($nowMs - $tsMs) / 1000.0))
  if ($sec -lt 3) { return "刚刚" }
  if ($sec -lt 60) { return "${sec} 秒前" }
  $min = [int][Math]::Floor($sec / 60.0)
  if ($min -lt 60) { return "${min} 分钟前" }
  $hr = [int][Math]::Floor($min / 60.0)
  return "${hr} 小时前"
}

function Update-ActivityDisplay {
  $isLight = $Script:IsLightTheme
  $nowMs = [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
  $rt = $Script:RuntimeState

  $greenHex = if ($isLight) { "#188038" } else { "#81C995" }
  $blueHex = if ($isLight) { "#1A73E8" } else { "#7FCFFF" }
  $warnHex = if ($isLight) { "#B06000" } else { "#FDD663" }
  $redHex = if ($isLight) { "#D93025" } else { "#F28B82" }
  $mutedHex = if ($isLight) { "#5F6368" } else { "#8E918F" }

  if (-not $Script:ServerOnline) {
    $PillStatusDot.Fill = BrushFromHex($redHex)
    $PillStatusDot.Opacity = 1.0
    $ActivityDot.Fill = BrushFromHex($redHex)
    $ActivityDot.Opacity = 1.0
    $PillActivityText.Text = " · 服务离线"
    $PillActivityText.Foreground = BrushFromHex($redHex)
    $PillActivityText.Visibility = [System.Windows.Visibility]::Visible
    $ActivityText.Text = "无法连接本地 MCP 服务 (127.0.0.1:$AdminPort)，请点击右上角 🔄 重启"
    $ActivityRightText.Text = "服务离线"
    $ActivityRightText.Foreground = BrushFromHex($redHex)
    $PillCard.ToolTip = "本地 MCP 服务未响应，点击展开可重启服务"
    Update-ModeHighlight $Script:LastMode $Script:HasPending
    return
  }

  $tasks = @($Script:ActiveTasks)
  if ($tasks.Count -gt 0 -and $tasks[0]) {
    $t = $tasks[0]
    $elapsed = [Math]::Max(0, [int][Math]::Floor(($nowMs - [double]$t.startedAt) / 1000.0))
    $spin = $Script:SpinnerFrames[$Script:SpinnerIdx % $Script:SpinnerFrames.Count]
    $isHeartbeatFlash = ($Script:HeartbeatFlashUntilTick -gt $Script:TickCount)
    $dotColor = if ($Script:HasPending) { $warnHex } else { $blueHex }
    $pulseOpacity = if (($Script:TickCount % 10) -lt 5) { 1.0 } else { 0.4 }

    $PillStatusDot.Fill = BrushFromHex($dotColor)
    $PillStatusDot.Opacity = if ($isHeartbeatFlash) { 1.0 } else { $pulseOpacity }
    $ActivityDot.Fill = BrushFromHex($dotColor)
    $ActivityDot.Opacity = if ($isHeartbeatFlash) { 1.0 } else { $pulseOpacity }

    $titleLabel = if ($t.title) { [string]$t.title } else { [string]$t.toolName }
    if ($Script:HasPending) {
      $PillActivityText.Text = " · ⏳ 待审批 ${elapsed}s"
      $PillActivityText.Foreground = BrushFromHex($warnHex)
    } elseif ($isHeartbeatFlash) {
      $PillActivityText.Text = " · 💓 工作中 ${elapsed}s"
      $PillActivityText.Foreground = BrushFromHex($blueHex)
    } else {
      $PillActivityText.Text = " · $spin $titleLabel ${elapsed}s"
      $PillActivityText.Foreground = BrushFromHex($blueHex)
    }
    $PillActivityText.Visibility = [System.Windows.Visibility]::Visible

    $targetPart = if ($t.target) { " · $($t.target)" } else { "" }
    $hbCount = if ($null -ne $t.reportCount) { [int]$t.reportCount } else { 0 }
    $hbPart = if ($hbCount -gt 0) { " · 心跳 #$hbCount" } else { "" }
    $ActivityText.Text = "正在工作：${titleLabel}（$($t.stage)）$targetPart"
    $ActivityRightText.Text = "已耗时 ${elapsed}s$hbPart"
    $ActivityRightText.Foreground = BrushFromHex($dotColor)
    $PillCard.ToolTip = "MCP 正在工作：${titleLabel}（$($t.stage)，已耗时 ${elapsed}s$hbPart）`n点击展开查看详情"
    Update-ModeHighlight $Script:LastMode $Script:HasPending
    return
  }

  $PillStatusDot.Opacity = 1.0
  $ActivityDot.Opacity = 1.0

  $lastMcpAt = if ($rt -and $null -ne $rt.lastMcpRequestAt) { [double]$rt.lastMcpRequestAt } else { 0 }
  $lastClient = if ($rt -and $rt.lastClientName) { [string]$rt.lastClientName } else { "Gemini" }
  $lastTool = if ($rt) { $rt.lastTool } else { $null }
  $isRecentConnected = ($lastMcpAt -gt 0) -and (($nowMs - $lastMcpAt) -lt 120000)

  if ($Script:CompletionFlashUntilTick -gt $Script:TickCount -and $lastTool) {
    $okDone = ([string]$lastTool.status -eq "ok")
    $doneColor = if ($okDone) { $greenHex } else { $warnHex }
    $PillStatusDot.Fill = BrushFromHex($doneColor)
    $ActivityDot.Fill = BrushFromHex($doneColor)
    $durSec = [Math]::Round(([double]$lastTool.durationMs) / 1000.0, 1)
    if ($okDone) {
      $PillActivityText.Text = if ($durSec -lt 0.1) { " · ✓ 完成" } else { " · ✓ ${durSec}s" }
    } else {
      $PillActivityText.Text = " · ! $($lastTool.status)"
    }
    $PillActivityText.Foreground = BrushFromHex($doneColor)
    $PillActivityText.Visibility = [System.Windows.Visibility]::Visible
  } else {
    $PillActivityText.Visibility = [System.Windows.Visibility]::Collapsed
    $dotColor = if ($isRecentConnected) { $greenHex } else { $mutedHex }
    $PillStatusDot.Fill = BrushFromHex($dotColor)
    $ActivityDot.Fill = BrushFromHex($dotColor)
  }

  if ($lastMcpAt -gt 0) {
    $ageTxt = Format-AgeText $lastMcpAt $nowMs
    $lastToolTxt = if ($lastTool) { " · 最近：$($lastTool.title) ($($lastTool.durationMs)ms · $($lastTool.status))" } else { "" }
    $ActivityText.Text = "已连接 ${lastClient} · ${ageTxt}通信${lastToolTxt}"
    $ActivityRightText.Text = if ($isRecentConnected) { "通信正常" } else { "待机中" }
    $ActivityRightText.Foreground = BrushFromHex($(if ($isRecentConnected) { $greenHex } else { $mutedHex }))
    $PillCard.ToolTip = "工作区: $($Script:LastWorkspaceDir)`n连接状态: 已连接 ${lastClient}（${ageTxt}通信）`n点击展开本地文件工作台"
  } else {
    $ActivityText.Text = "本地服务在线 · 尚未收到 Gemini 请求（若前端长时间显示「正在连接」，请确认 Funnel/绑定状态）"
    $ActivityRightText.Text = "等待连接"
    $ActivityRightText.Foreground = BrushFromHex($mutedHex)
    $PillCard.ToolTip = "工作区: $($Script:LastWorkspaceDir)`n状态: 本地服务在线，等待 Gemini 发起连接`n点击展开本地文件工作台"
  }

  Update-ModeHighlight $Script:LastMode $Script:HasPending
  if ($Script:LastPreviewData) { Render-DiffPreview $Script:LastPreviewData }
}

function Get-WorkAreaDipForRect($rect, $src) {
  try {
    $cx = [int](($rect.Left + $rect.Right) / 2)
    $cy = [int](($rect.Top + $rect.Bottom) / 2)
    $scr = [System.Windows.Forms.Screen]::FromPoint((New-Object System.Drawing.Point($cx, $cy)))
    if ($scr -and $scr.WorkingArea) {
      $wa = $scr.WorkingArea
      if ($src -and $src.CompositionTarget) {
        $m = $src.CompositionTarget.TransformFromDevice
        $p1 = $m.Transform((New-Object System.Windows.Point($wa.Left, $wa.Top)))
        $p2 = $m.Transform((New-Object System.Windows.Point($wa.Right, $wa.Bottom)))
        return (New-Object System.Windows.Rect($p1, $p2))
      } else {
        return (New-Object System.Windows.Rect($wa.Left, $wa.Top, $wa.Width, $wa.Height))
      }
    }
  } catch {}
  return [System.Windows.SystemParameters]::WorkArea
}

function Get-GeminiAnchorDip([bool]$preferForegroundOnly = $false) {
  $ownHwnd = (New-Object System.Windows.Interop.WindowInteropHelper($Window)).Handle
  $rect = New-Object GeminiWindowLocator+RECT
  $found = if ($preferForegroundOnly) {
    [GeminiWindowLocator]::TryFindForegroundGeminiRect($ownHwnd, [ref]$rect)
  } else {
    [GeminiWindowLocator]::TryFindGeminiRect($ownHwnd, [ref]$rect)
  }
  if (-not $found) { return $null }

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

  return @{
    Rect = $rect
    Source = $src
    TopLeft = $tl
    BottomRight = $br
    WinW = $winW
    AvailW = $availW
    CenterX = $centerX
  }
}

function Should-AutoPosition {
  if ($Script:IsDragging) { return $false }
  if ($Script:IsExpanded -and $Script:UserDragged) { return $false }
  return $true
}

function Update-PositionAboveGeminiInput([bool]$preferForegroundOnly = $false) {
  if ($Script:IsDragging) { return }

  $anchor = Get-GeminiAnchorDip $preferForegroundOnly
  $workArea = [System.Windows.SystemParameters]::WorkArea

  if ($anchor) {
    $tl = $anchor.TopLeft
    $br = $anchor.BottomRight
    $availW = $anchor.AvailW
    $centerX = $anchor.CenterX
    $workArea = Get-WorkAreaDipForRect $anchor.Rect $anchor.Source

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
      # 常驻迷你药丸：默认贴靠输入框右上方边缘；若用户拖动过，则按相对 Gemini 窗口的偏移持续跟随
      $Window.UpdateLayout()
      $popupW = $Window.ActualWidth
      $popupH = $Window.ActualHeight
      if ($popupW -le 40 -or $popupW -gt 480 -or $popupH -le 20 -or $popupH -gt 120) {
        $PillCard.Measure((New-Object System.Windows.Size([Double]::PositiveInfinity, [Double]::PositiveInfinity)))
        $popupW = if ($PillCard.DesiredSize.Width -gt 40) { $PillCard.DesiredSize.Width } else { 190 }
        $popupH = if ($PillCard.DesiredSize.Height -gt 20) { $PillCard.DesiredSize.Height } else { 44 }
      }
      if ($Script:HasPillCustomOffset) {
        $targetLeft = $centerX + $Script:PillOffsetX
        $targetTop = $br.Y + $Script:PillOffsetY
      } else {
        $inputRight = [Math]::Min($br.X - 24, $centerX + 340)
        $targetLeft = $inputRight - $popupW
        $targetTop = $br.Y - $popupH - 152
      }
    }
  } else {
    if ($preferForegroundOnly) { return }
    $Window.UpdateLayout()
    $popupW = if ($Window.ActualWidth -gt 40) { $Window.ActualWidth } else { 680 }
    $popupH = if ($Window.ActualHeight -gt 20) { $Window.ActualHeight } else { 140 }
    $targetLeft = $workArea.Left + (($workArea.Width - $popupW) / 2.0)
    $targetTop = $workArea.Bottom - $popupH - 154
  }

  # 屏幕边界安全钳制（基于 Gemini 所在显示器工作区，兼容多屏）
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

  if ($Script:PreviewOpen) {
    $PreviewSection.Visibility = [System.Windows.Visibility]::Visible
  } else {
    $PreviewSection.Visibility = [System.Windows.Visibility]::Collapsed
  }

  if ($Script:TabsExpanded) {
    $TabTrack.Visibility = [System.Windows.Visibility]::Visible
    if ($Script:HasPending -or $Script:PreviewOpen) {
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

  if ($Script:PreviewOpen -and $Script:HasPending) {
    $PreviewSection.Margin = New-Object System.Windows.Thickness(0, 0, 0, 8)
  } elseif ($Script:PreviewOpen -and (-not $Script:TabsExpanded)) {
    $PreviewSection.Margin = New-Object System.Windows.Thickness(0)
  } elseif ($Script:PreviewOpen) {
    $PreviewSection.Margin = New-Object System.Windows.Thickness(0)
  }

  if ($Window.IsVisible -and (Should-AutoPosition)) {
    $null = $Window.Dispatcher.BeginInvoke(
      [Action]{
        if ($Window.IsVisible -and (Should-AutoPosition)) {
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
    $PillCard.ToolTip = "当前工作区: $($Script:LastWorkspaceDir)`n点击展开本地文件工作台（按住拖动，右键复位）"
  }
  if ($snap.recentWorkspaces) {
    $Script:RecentWorkspaces = @($snap.recentWorkspaces)
  } else {
    $Script:RecentWorkspaces = @()
  }
  Render-RecentWorkspaces

  $undoCount = 0
  if ($null -ne $snap.undoableCount) { $undoCount = [int]$snap.undoableCount }
  $Script:UndoableCount = $undoCount
  if ($snap.recentSnapshots) {
    $Script:RecentSnapshots = @($snap.recentSnapshots)
  } else {
    $Script:RecentSnapshots = @()
  }
  if ($Script:PreviewIndex -ge $Script:RecentSnapshots.Count) {
    $Script:PreviewIndex = [Math]::Max(0, $Script:RecentSnapshots.Count - 1)
  }

  if ($Script:RecentSnapshots.Count -gt 0) {
    $BtnPreview.IsEnabled = $true
    $BtnPreview.Opacity = 1.0
  } else {
    $BtnPreview.IsEnabled = $false
    $BtnPreview.Opacity = 0.5
  }

  if ($undoCount -gt 0) {
    $BtnUndo.Content = "↩ 撤销($undoCount)"
    $BtnUndo.IsEnabled = $true
    $BtnUndo.Opacity = 1.0
    if ($snap.latestUndoable -and $snap.latestUndoable.displayPath) {
      $BtnUndo.ToolTip = "一键撤销最近修改：$($snap.latestUndoable.displayPath) ($($snap.latestUndoable.tool))`n建议先点左侧「📝 预览」确认修改内容"
    } else {
      $BtnUndo.ToolTip = "一键撤销最近一次 AI 文件修改或删除"
    }
  } else {
    $BtnUndo.Content = "↩ 撤销"
    $BtnUndo.IsEnabled = $false
    $BtnUndo.Opacity = 0.5
    $BtnUndo.ToolTip = "当前没有可撤销的文件修改记录"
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

  $Script:RuntimeState = $snap.runtime
  if ($snap.runtime -and $snap.runtime.activeTasks) {
    $Script:ActiveTasks = @($snap.runtime.activeTasks)
    if ($Script:ActiveTasks.Count -gt 0 -and $Script:ActiveTasks[0]) {
      $t0 = $Script:ActiveTasks[0]
      $hbKey = "$($t0.id):$($t0.reportCount)"
      if ($hbKey -ne $Script:LastHeartbeatKey) {
        $Script:LastHeartbeatKey = $hbKey
        if ([int]$t0.reportCount -gt 0) {
          $Script:HeartbeatFlashUntilTick = $Script:TickCount + 22
        }
      }
    }
  } else {
    $Script:ActiveTasks = @()
    $Script:LastHeartbeatKey = ""
  }

  if ($snap.runtime -and $snap.runtime.lastTool -and $snap.runtime.lastTool.finishedAt) {
    $finAt = [double]$snap.runtime.lastTool.finishedAt
    if ($finAt -gt $Script:LastFinishedAtMs) {
      $Script:LastFinishedAtMs = $finAt
      if ($Script:ActiveTasks.Count -eq 0) {
        $Script:CompletionFlashUntilTick = $Script:TickCount + 55
      }
    }
  }

  Update-ActivityDisplay
  Update-SectionLayout
  if ($Script:AdminWindow -and $Script:AdminWindow.IsVisible) {
    Render-AdminConsoleData $snap
  }
}

function Render-DiffPreview($preview) {
  $Script:LastPreviewData = $preview
  $PreviewDiffLines.Children.Clear()
  $isLight = $Script:IsLightTheme

  if (-not $preview -or $preview.empty) {
    $PreviewTitle.Text = "📝 文件修改预览"
    $PreviewMeta.Text = if ($preview -and $preview.message) { [string]$preview.message } else { "当前没有可预览的文件修改记录" }
    $BtnPreviewUndo.IsEnabled = $false
    $BtnPreviewUndo.Opacity = 0.45
    $BtnPrevSnap.IsEnabled = $false
    $BtnNextSnap.IsEnabled = $false
    return
  }

  $totalSnaps = $Script:RecentSnapshots.Count
  $idxLabel = if ($totalSnaps -gt 0) { "$($Script:PreviewIndex + 1)/$totalSnaps · " } else { "" }
  $PreviewTitle.Text = "📝 $($preview.displayPath)"
  $notePart = if ($preview.note) { " · $($preview.note)" } else { "" }
  $truncPart = if ($preview.truncated) { " (仅展示局部前160行)" } else { "" }
  $PreviewMeta.Text = "${idxLabel}$($preview.summaryText)${notePart}${truncPart}"

  $BtnPrevSnap.IsEnabled = ($Script:PreviewIndex -gt 0)
  $BtnPrevSnap.Opacity = if ($BtnPrevSnap.IsEnabled) { 1.0 } else { 0.4 }
  $BtnNextSnap.IsEnabled = ($Script:PreviewIndex + 1 -lt $totalSnaps)
  $BtnNextSnap.Opacity = if ($BtnNextSnap.IsEnabled) { 1.0 } else { 0.4 }

  $canUndoThis = (-not [bool]$preview.reverted)
  $BtnPreviewUndo.IsEnabled = $canUndoThis
  $BtnPreviewUndo.Opacity = if ($canUndoThis) { 1.0 } else { 0.45 }
  $BtnPreviewUndo.Content = if ($canUndoThis) { "↩ 撤销此项" } else { "已撤销" }

  $monoFont = New-Object System.Windows.Media.FontFamily("Consolas, Cascadia Mono")
  $lines = @($preview.lines)
  if ($lines.Count -eq 0) {
    $tb = New-Object System.Windows.Controls.TextBlock
    $tb.Text = "(文件内容无文本差异)"
    $tb.FontFamily = $monoFont
    $tb.FontSize = 10.5
    $tb.Margin = New-Object System.Windows.Thickness(4, 3, 4, 3)
    $tb.Foreground = BrushFromHex($(if ($isLight) { "#5F6368" } else { "#8E918F" }))
    $null = $PreviewDiffLines.Children.Add($tb)
    return
  }

  foreach ($ln in $lines) {
    $rowBorder = New-Object System.Windows.Controls.Border
    $rowBorder.Padding = New-Object System.Windows.Thickness(5, 1, 5, 1)
    $rowBorder.CornerRadius = New-Object System.Windows.CornerRadius(3)
    $tb = New-Object System.Windows.Controls.TextBlock
    $tb.FontFamily = $monoFont
    $tb.FontSize = 10.5

    $ltype = [string]$ln.type
    $prefix = ""
    if ($ltype -eq "add") {
      $prefix = "+ "
      $rowBorder.Background = BrushFromHex($(if ($isLight) { "#E6F4EA" } else { "#173324" }))
      $tb.Foreground = BrushFromHex($(if ($isLight) { "#137333" } else { "#81C995" }))
    } elseif ($ltype -eq "del") {
      $prefix = "- "
      $rowBorder.Background = BrushFromHex($(if ($isLight) { "#FCE8E6" } else { "#3A1F21" }))
      $tb.Foreground = BrushFromHex($(if ($isLight) { "#B3261E" } else { "#F28B82" }))
    } elseif ($ltype -eq "hunk") {
      $rowBorder.Background = BrushFromHex($(if ($isLight) { "#E8F0FE" } else { "#1B293E" }))
      $tb.Foreground = BrushFromHex($(if ($isLight) { "#0B57D0" } else { "#A8C7FA" }))
    } else {
      $prefix = "  "
      $rowBorder.Background = BrushFromHex("Transparent")
      $tb.Foreground = BrushFromHex($(if ($isLight) { "#5F6368" } else { "#9AA0A6" }))
    }
    $tb.Text = "$prefix$($ln.text)"
    $rowBorder.Child = $tb
    $null = $PreviewDiffLines.Children.Add($rowBorder)
  }
}

function Load-SnapshotPreviewAt([int]$index) {
  if ($Script:RecentSnapshots.Count -eq 0) {
    $res = Send-OverlayDecision @{ action = "preview_snapshot" }
  } else {
    $safeIdx = [Math]::Max(0, [Math]::Min($index, $Script:RecentSnapshots.Count - 1))
    $Script:PreviewIndex = $safeIdx
    $sid = [string]$Script:RecentSnapshots[$safeIdx].id
    $res = Send-OverlayDecision @{ action = "preview_snapshot"; snapshot_id = $sid }
  }
  if ($res -and $res.ok) {
    if ($res.preview) { Render-DiffPreview $res.preview }
    Update-SectionLayout
  } elseif ($res -and $res.error) {
    Show-Toast "预览失败"
  }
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
  Start-FadeInWindow 140
  Sync-FlowAnimation $true ($Script:ActiveTasks.Count -gt 0)
  $Window.Topmost = $false
  $Window.Topmost = $true
}

function Collapse-ToPill {
  $Script:IsExpanded = $false
  $Script:UserDragged = $false
  $Script:PreviewOpen = $false
  Update-SectionLayout
  $ownHwnd = (New-Object System.Windows.Interop.WindowInteropHelper($Window)).Handle
  $rect = New-Object GeminiWindowLocator+RECT
  if ([GeminiWindowLocator]::TryFindForegroundGeminiRect($ownHwnd, [ref]$rect)) {
    if (-not $Window.IsVisible) {
      $Window.Opacity = 0.01
      $Window.Show()
    }
    Update-PositionAboveGeminiInput $true
    Start-FadeInWindow 120
    Sync-FlowAnimation $true ($Script:ActiveTasks.Count -gt 0)
  } else {
    $Window.Hide()
    Sync-FlowAnimation (Test-AnyOverlayVisible) ($Script:ActiveTasks.Count -gt 0)
  }
}

$Window.Add_SizeChanged({
  if ($Window.IsVisible -and (Should-AutoPosition)) {
    Update-PositionAboveGeminiInput (-not $Script:HasPending)
  }
})

# 常驻药丸交互：轻点展开工作台，按住拖动可调整相对停靠位置并持续跟随 Gemini 窗口，右键复位默认位置
$PillCard.Add_MouseLeftButtonDown({
  if ($_.LeftButton -eq [System.Windows.Input.MouseButtonState]::Pressed) {
    $oldL = $Window.Left
    $oldT = $Window.Top
    $Script:IsDragging = $true
    try {
      $Window.DragMove()
    } catch {} finally {
      $Script:IsDragging = $false
    }
    $moved = [Math]::Abs($Window.Left - $oldL) -gt 8 -or [Math]::Abs($Window.Top - $oldT) -gt 8
    if ($moved) {
      $anchor = Get-GeminiAnchorDip $false
      if ($anchor) {
        $Script:PillOffsetX = $Window.Left - $anchor.CenterX
        $Script:PillOffsetY = $Window.Top - $anchor.BottomRight.Y
        $Script:HasPillCustomOffset = $true
      }
    } else {
      Expand-WorkbenchCard $true
    }
  }
})

$PillCard.Add_MouseEnter({
  $Script:PillHovered = $true
  $PillCard.BorderThickness = New-Object System.Windows.Thickness(1.45)
  if ($PillShadow) {
    $PillShadow.BlurRadius = 20
    $PillShadow.Opacity = if ($Script:IsLightTheme) { 0.20 } else { 0.52 }
  }
})

$PillCard.Add_MouseLeave({
  $Script:PillHovered = $false
  $PillCard.BorderThickness = New-Object System.Windows.Thickness(1.15)
  Update-ModeHighlight $Script:LastMode $Script:HasPending
  if ($PillShadow) {
    $PillShadow.BlurRadius = if ($Script:IsLightTheme) { 15 } else { 18 }
    $PillShadow.Opacity = if ($Script:IsLightTheme) { 0.16 } else { 0.42 }
  }
})

$PillCard.Add_MouseRightButtonUp({
  $Script:HasPillCustomOffset = $false
  $Script:PillOffsetX = 0.0
  $Script:PillOffsetY = 0.0
  Update-PositionAboveGeminiInput $true
})

# 展开卡片顶部拖拽栏
$DragBar.Add_MouseLeftButtonDown({
  if ($_.LeftButton -eq [System.Windows.Input.MouseButtonState]::Pressed) {
    $oldL = $Window.Left
    $oldT = $Window.Top
    $Script:IsDragging = $true
    try {
      $Window.DragMove()
    } catch {} finally {
      $Script:IsDragging = $false
    }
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

# 预览 AI 修改文件差异 (Diff)
$BtnPreview.Add_Click({
  if ($Script:RecentSnapshots.Count -eq 0) { return }
  $Script:PreviewOpen = -not $Script:PreviewOpen
  Apply-Theme $Script:IsLightTheme
  if ($Script:PreviewOpen) {
    Load-SnapshotPreviewAt $Script:PreviewIndex
  } else {
    Update-SectionLayout
  }
})

$BtnPrevSnap.Add_Click({
  if ($Script:PreviewIndex -gt 0) {
    Load-SnapshotPreviewAt ($Script:PreviewIndex - 1)
  }
})

$BtnNextSnap.Add_Click({
  if ($Script:PreviewIndex + 1 -lt $Script:RecentSnapshots.Count) {
    Load-SnapshotPreviewAt ($Script:PreviewIndex + 1)
  }
})

$BtnPreviewUndo.Add_Click({
  if ($Script:RecentSnapshots.Count -eq 0) { return }
  $sid = [string]$Script:RecentSnapshots[$Script:PreviewIndex].id
  if (-not $sid) { return }
  $res = Send-OverlayDecision @{ action = "undo_snapshot"; snapshot_id = $sid }
  if ($res -and $res.ok) {
    if ($res.snapshot) { Render-Snapshot $res.snapshot }
    if ($Script:PreviewOpen) { Load-SnapshotPreviewAt $Script:PreviewIndex }
    Show-Toast "已撤销该项修改"
  } elseif ($res -and $res.error) {
    Show-Toast "撤销失败"
  }
})

$BtnClosePreview.Add_Click({
  $Script:PreviewOpen = $false
  Apply-Theme $Script:IsLightTheme
  Update-SectionLayout
})

# 一键撤销最近一次文件修改
$BtnUndo.Add_Click({
  if ($Script:UndoableCount -le 0) { return }
  $res = Send-OverlayDecision @{ action = "undo_snapshot" }
  if ($res -and $res.ok) {
    if ($res.snapshot) { Render-Snapshot $res.snapshot }
    if ($Script:PreviewOpen) { Load-SnapshotPreviewAt $Script:PreviewIndex }
    Show-Toast "已撤销上次修改"
  } elseif ($res -and $res.error) {
    Show-Toast "撤销失败"
  }
})

# ============================================================
# 原生独立本地安全管理台桌面窗口（零浏览器跳转，同步深浅色与 NS2 流光细边）
# ============================================================
function Apply-AdminConsoleTheme([bool]$isLight) {
  if (-not $Script:AdminUi) { return }
  $u = $Script:AdminUi
  if ($isLight) {
    $u.Card.Background = BrushFromHex("#FAFFFFFF")
    if ($u.Shadow) { $u.Shadow.Opacity = 0.22; $u.Shadow.BlurRadius = 24 }
    $u.Title.Foreground = BrushFromHex("#1F1F1F")
    $u.SubTitle.Foreground = BrushFromHex("#5F6368")
    $u.FooterStatus.Foreground = BrushFromHex("#5F6368")
    $u.FooterToast.Foreground = BrushFromHex("#137333")
    foreach ($p in @($u.AuthPanel, $u.ModePanel, $u.WsPanel, $u.TrustPanel, $u.SnapPanel, $u.LogPanel)) {
      $p.Background = BrushFromHex("#F4F7FB")
      $p.BorderBrush = BrushFromHex("#E1E6EE")
    }
    foreach ($h in @($u.AuthTitle, $u.ModeTitle, $u.WsTitle, $u.TrustTitle, $u.SnapTitle, $u.LogTitle)) {
      $h.Foreground = BrushFromHex("#1F1F1F")
    }
    foreach ($box in @($u.UrlBox, $u.PinBox, $u.WsBox)) {
      $box.Background = BrushFromHex("#FFFFFF")
      $box.BorderBrush = BrushFromHex("#D3DCE6")
    }
    $u.UrlText.Foreground = BrushFromHex("#0B57D0")
    $u.PinText.Foreground = BrushFromHex("#137333")
    $u.WsText.Foreground = BrushFromHex("#0B57D0")
    $u.DiffBox.Background = BrushFromHex("#FFFFFF")
    $u.DiffBox.BorderBrush = BrushFromHex("#DDE3EA")
    $u.DiffMeta.Foreground = BrushFromHex("#5F6368")
    foreach ($b in @($u.BtnRefresh, $u.BtnWeb, $u.BtnCopyUrl, $u.BtnCopyPin, $u.BtnResetPin, $u.BtnPickWs, $u.BtnOpenWs, $u.BtnRestart, $u.BtnBackToLogs)) {
      $b.Background = BrushFromHex("#EEF3FA")
      $b.BorderBrush = BrushFromHex("#D3DCE6")
      $b.Foreground = BrushFromHex("#1F1F1F")
    }
    $u.BtnClose.Foreground = BrushFromHex("#5F6368")
  } else {
    $u.Card.Background = BrushFromHex("#FA1B1C1E")
    if ($u.Shadow) { $u.Shadow.Opacity = 0.55; $u.Shadow.BlurRadius = 28 }
    $u.Title.Foreground = BrushFromHex("#E8EAED")
    $u.SubTitle.Foreground = BrushFromHex("#9AA0A6")
    $u.FooterStatus.Foreground = BrushFromHex("#9AA0A6")
    $u.FooterToast.Foreground = BrushFromHex("#81C995")
    foreach ($p in @($u.AuthPanel, $u.ModePanel, $u.WsPanel, $u.TrustPanel, $u.SnapPanel, $u.LogPanel)) {
      $p.Background = BrushFromHex("#131416")
      $p.BorderBrush = BrushFromHex("#2A2D30")
    }
    foreach ($h in @($u.AuthTitle, $u.ModeTitle, $u.WsTitle, $u.TrustTitle, $u.SnapTitle, $u.LogTitle)) {
      $h.Foreground = BrushFromHex("#E3E3E3")
    }
    foreach ($box in @($u.UrlBox, $u.PinBox, $u.WsBox)) {
      $box.Background = BrushFromHex("#1E1F22")
      $box.BorderBrush = BrushFromHex("#33363A")
    }
    $u.UrlText.Foreground = BrushFromHex("#A8C7FA")
    $u.PinText.Foreground = BrushFromHex("#81C995")
    $u.WsText.Foreground = BrushFromHex("#A8C7FA")
    $u.DiffBox.Background = BrushFromHex("#101113")
    $u.DiffBox.BorderBrush = BrushFromHex("#2A2D30")
    $u.DiffMeta.Foreground = BrushFromHex("#9AA0A6")
    foreach ($b in @($u.BtnRefresh, $u.BtnWeb, $u.BtnCopyUrl, $u.BtnCopyPin, $u.BtnResetPin, $u.BtnPickWs, $u.BtnOpenWs, $u.BtnRestart, $u.BtnBackToLogs)) {
      $b.Background = BrushFromHex("#282A2C")
      $b.BorderBrush = BrushFromHex("#444746")
      $b.Foreground = BrushFromHex("#E3E3E3")
    }
    $u.BtnClose.Foreground = BrushFromHex("#9AA0A6")
  }
  $u.Card.BorderBrush = Get-ActiveFlowBrush
}

function Render-AdminDiffView($preview) {
  if (-not $Script:AdminUi) { return }
  $u = $Script:AdminUi
  $isLight = $Script:IsLightTheme
  $Script:AdminLastDiffPreview = $preview
  $u.DiffLines.Children.Clear()

  if (-not $preview -or $preview.empty) {
    $u.LogTitle.Text = "📝 文件修改详情"
    $u.DiffMeta.Text = if ($preview -and $preview.message) { [string]$preview.message } else { "该快照暂无可展示的文本差异" }
  } else {
    $u.LogTitle.Text = "📝 $($preview.displayPath)"
    $notePart = if ($preview.note) { " · $($preview.note)" } else { "" }
    $truncPart = if ($preview.truncated) { " (前160行)" } else { "" }
    $u.DiffMeta.Text = "$($preview.summaryText)${notePart}${truncPart}"
    $monoFont = New-Object System.Windows.Media.FontFamily("Consolas, Cascadia Mono")
    $lines = @($preview.lines)
    if ($lines.Count -eq 0) {
      $tb = New-Object System.Windows.Controls.TextBlock
      $tb.Text = "(文件内容无文本差异)"
      $tb.FontFamily = $monoFont; $tb.FontSize = 10.5; $tb.Margin = New-Object System.Windows.Thickness(4, 3, 4, 3)
      $tb.Foreground = BrushFromHex($(if ($isLight) { "#5F6368" } else { "#8E918F" }))
      [void]$u.DiffLines.Children.Add($tb)
    } else {
      foreach ($ln in $lines) {
        $rb = New-Object System.Windows.Controls.Border
        $rb.Padding = New-Object System.Windows.Thickness(5, 1, 5, 1)
        $rb.CornerRadius = New-Object System.Windows.CornerRadius(3)
        $tb = New-Object System.Windows.Controls.TextBlock
        $tb.FontFamily = $monoFont; $tb.FontSize = 10.5
        $lt = [string]$ln.type
        $prefix = ""
        if ($lt -eq "add") {
          $prefix = "+ "
          $rb.Background = BrushFromHex($(if ($isLight) { "#E6F4EA" } else { "#173324" }))
          $tb.Foreground = BrushFromHex($(if ($isLight) { "#137333" } else { "#81C995" }))
        } elseif ($lt -eq "del") {
          $prefix = "- "
          $rb.Background = BrushFromHex($(if ($isLight) { "#FCE8E6" } else { "#3A1F21" }))
          $tb.Foreground = BrushFromHex($(if ($isLight) { "#B3261E" } else { "#F28B82" }))
        } elseif ($lt -eq "hunk") {
          $rb.Background = BrushFromHex($(if ($isLight) { "#E8F0FE" } else { "#1B293E" }))
          $tb.Foreground = BrushFromHex($(if ($isLight) { "#0B57D0" } else { "#A8C7FA" }))
        } else {
          $prefix = "  "
          $tb.Foreground = BrushFromHex($(if ($isLight) { "#3C4043" } else { "#C4C7C5" }))
        }
        $tb.Text = "$prefix$([string]$ln.text)"
        $rb.Child = $tb
        [void]$u.DiffLines.Children.Add($rb)
      }
    }
  }

  $u.LogScroll.Visibility = [System.Windows.Visibility]::Collapsed
  $u.DiffContainer.Visibility = [System.Windows.Visibility]::Visible
  $u.BtnBackToLogs.Visibility = [System.Windows.Visibility]::Visible
}

function Show-AdminSnapshotDiff([string]$snapId) {
  if ([string]::IsNullOrWhiteSpace($snapId)) { return }
  $Script:AdminSelectedSnapId = $snapId
  $res = Send-OverlayDecision @{ action = "preview_snapshot"; snapshot_id = $snapId }
  if ($res -and $res.ok -and $res.preview) {
    if ($res.snapshot) { Render-AdminConsoleData $res.snapshot }
    Render-AdminDiffView $res.preview
    Set-AdminToast "📝 正在查看快照修改详情"
  } elseif ($res -and $res.error) {
    Set-AdminToast "❌ $($res.error)"
  }
}

function Show-AdminLogsView {
  if (-not $Script:AdminUi) { return }
  $u = $Script:AdminUi
  $Script:AdminSelectedSnapId = ""
  $Script:AdminLastDiffPreview = $null
  $u.LogTitle.Text = "📜 最近审计操作日志"
  $u.DiffContainer.Visibility = [System.Windows.Visibility]::Collapsed
  $u.BtnBackToLogs.Visibility = [System.Windows.Visibility]::Collapsed
  $u.LogScroll.Visibility = [System.Windows.Visibility]::Visible
  if ($Script:AdminLastSnap) { Render-AdminConsoleData $Script:AdminLastSnap }
}

function Set-AdminToast([string]$msg) {
  if ($Script:AdminUi -and $Script:AdminUi.FooterToast) {
    $Script:AdminUi.FooterToast.Text = $msg
  }
}

function Render-AdminConsoleData($snap) {
  if (-not $Script:AdminUi -or -not $snap) { return }
  $u = $Script:AdminUi
  $isLight = $Script:IsLightTheme

  if ($snap.localAuthInfo) {
    $Script:AdminLastSnap = $snap
    $u.UrlText.Text = [string]$snap.localAuthInfo.publicMcpUrl
    $pinVal = [string]$snap.localAuthInfo.activePin
    if ($snap.localAuthInfo.pinLocked) {
      $u.PinText.Text = "$pinVal (已锁定，请刷新)"
    } else {
      $u.PinText.Text = $pinVal
    }
  }
  if ($snap.workspaceDir) {
    $u.WsText.Text = [string]$snap.workspaceDir
  }

  # 模式按钮高亮
  $mode = [string]$snap.permissionMode
  $idleBg = BrushFromHex($(if ($isLight) { "#FFFFFF" } else { "#1E1F22" }))
  $idleBd = BrushFromHex($(if ($isLight) { "#D3DCE6" } else { "#33363A" }))
  $idleFg = BrushFromHex($(if ($isLight) { "#3C4043" } else { "#C4C7C5" }))
  foreach ($mb in @($u.ModeReadOnly, $u.ModeAutoWs, $u.ModeFullAccess)) {
    $mb.Background = $idleBg; $mb.BorderBrush = $idleBd; $mb.Foreground = $idleFg
  }
  if ($mode -eq "read_only") {
    $u.ModeReadOnly.Background = BrushFromHex($(if ($isLight) { "#D3E3FD" } else { "#004A77" }))
    $u.ModeReadOnly.BorderBrush = BrushFromHex($(if ($isLight) { "#A8C7FA" } else { "#4C8DF6" }))
    $u.ModeReadOnly.Foreground = BrushFromHex($(if ($isLight) { "#041E49" } else { "#C2E7FF" }))
  } elseif ($mode -eq "full_access") {
    $u.ModeFullAccess.Background = BrushFromHex($(if ($isLight) { "#FEF7E0" } else { "#3F2E00" }))
    $u.ModeFullAccess.BorderBrush = BrushFromHex($(if ($isLight) { "#F9AB00" } else { "#F59E0B" }))
    $u.ModeFullAccess.Foreground = BrushFromHex($(if ($isLight) { "#7A4F01" } else { "#FDD663" }))
  } else {
    $u.ModeAutoWs.Background = BrushFromHex($(if ($isLight) { "#D3E3FD" } else { "#004A77" }))
    $u.ModeAutoWs.BorderBrush = BrushFromHex($(if ($isLight) { "#A8C7FA" } else { "#4C8DF6" }))
    $u.ModeAutoWs.Foreground = BrushFromHex($(if ($isLight) { "#041E49" } else { "#C2E7FF" }))
  }

  # 常用工作区快捷胶囊
  $u.RecentWsWrap.Children.Clear()
  $rwList = if ($snap.recentWorkspaces) { @($snap.recentWorkspaces) } else { @() }
  foreach ($dPath in $rwList) {
    $p = [string]$dPath
    if ([string]::IsNullOrWhiteSpace($p)) { continue }
    $isCur = $p.Equals([string]$snap.workspaceDir, [System.StringComparison]::OrdinalIgnoreCase)
    $leaf = Split-Path -Leaf $p
    if ([string]::IsNullOrWhiteSpace($leaf)) { $leaf = $p }
    $chip = New-Object System.Windows.Controls.Button
    $chip.Template = $WsChipTemplate
    $chip.FocusVisualStyle = $null
    $chip.Cursor = [System.Windows.Input.Cursors]::Hand
    $chip.Margin = New-Object System.Windows.Thickness(0, 0, 6, 4)
    $chip.Padding = New-Object System.Windows.Thickness(8, 2.5, 8, 2.5)
    $chip.FontSize = 10.5
    $chip.BorderThickness = New-Object System.Windows.Thickness(1)
    $chip.Tag = $p
    if ($isCur) {
      $chip.Content = "● $leaf"
      $chip.Background = BrushFromHex($(if ($isLight) { "#D3E3FD" } else { "#004A77" }))
      $chip.BorderBrush = BrushFromHex($(if ($isLight) { "#A8C7FA" } else { "#4C8DF6" }))
      $chip.Foreground = BrushFromHex($(if ($isLight) { "#041E49" } else { "#C2E7FF" }))
    } else {
      $chip.Content = $leaf
      $chip.Background = $idleBg; $chip.BorderBrush = $idleBd; $chip.Foreground = $idleFg
      $chip.ToolTip = "点击秒切工作区：$p"
      $chip.Add_Click({
        param($sender, $e)
        $res = Send-OverlayDecision @{ action = "set_workspace"; dir = [string]$sender.Tag }
        if ($res -and $res.ok -and $res.snapshot) {
          Render-Snapshot $res.snapshot
          Render-AdminConsoleData $res.snapshot
          Set-AdminToast "✅ 已切换工作区"
        }
      })
    }
    [void]$u.RecentWsWrap.Children.Add($chip)
  }

  # 已信任外部目录列表
  $u.TrustList.Children.Clear()
  $tDirs = if ($snap.trustedDirs) { @($snap.trustedDirs) } else { @() }
  if ($tDirs.Count -eq 0) {
    $empty = New-Object System.Windows.Controls.TextBlock
    $empty.Text = "暂无额外信任的外部目录（仅主工作区内免批）"
    $empty.FontSize = 11
    $empty.Foreground = BrushFromHex($(if ($isLight) { "#5F6368" } else { "#8E918F" }))
    [void]$u.TrustList.Children.Add($empty)
  } else {
    foreach ($td in $tDirs) {
      $tdPath = [string]$td.path
      $row = New-Object System.Windows.Controls.Grid
      $row.Margin = New-Object System.Windows.Thickness(0, 0, 0, 4)
      $c0 = New-Object System.Windows.Controls.ColumnDefinition; $c0.Width = [System.Windows.GridLength]::new(1, [System.Windows.GridUnitType]::Star)
      $c1 = New-Object System.Windows.Controls.ColumnDefinition; $c1.Width = [System.Windows.GridLength]::Auto
      $row.ColumnDefinitions.Add($c0); $row.ColumnDefinitions.Add($c1)

      $tb = New-Object System.Windows.Controls.TextBlock
      $tb.Text = $tdPath
      $tb.FontFamily = New-Object System.Windows.Media.FontFamily("Consolas, Cascadia Mono")
      $tb.FontSize = 11
      $tb.TextTrimming = [System.Windows.TextTrimming]::CharacterEllipsis
      $tb.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
      $tb.Foreground = BrushFromHex($(if ($isLight) { "#1F1F1F" } else { "#E3E3E3" }))
      [System.Windows.Controls.Grid]::SetColumn($tb, 0)
      [void]$row.Children.Add($tb)

      $rmBtn = New-Object System.Windows.Controls.Button
      $rmBtn.Template = $WsChipTemplate
      $rmBtn.FocusVisualStyle = $null
      $rmBtn.Content = "移除"
      $rmBtn.FontSize = 10
      $rmBtn.Padding = New-Object System.Windows.Thickness(7, 1.5, 7, 1.5)
      $rmBtn.Margin = New-Object System.Windows.Thickness(8, 0, 0, 0)
      $rmBtn.Cursor = [System.Windows.Input.Cursors]::Hand
      $rmBtn.Background = BrushFromHex($(if ($isLight) { "#FCE8E6" } else { "#3C2525" }))
      $rmBtn.Foreground = BrushFromHex($(if ($isLight) { "#B3261E" } else { "#F2B8B5" }))
      $rmBtn.BorderThickness = New-Object System.Windows.Thickness(0)
      $rmBtn.Tag = $tdPath
      $rmBtn.Add_Click({
        param($sender, $e)
        $res = Send-OverlayDecision @{ action = "revoke_trusted_dir"; dir = [string]$sender.Tag }
        if ($res -and $res.ok -and $res.snapshot) {
          Render-Snapshot $res.snapshot
          Render-AdminConsoleData $res.snapshot
          Set-AdminToast "✅ 已移除信任目录"
        }
      })
      [System.Windows.Controls.Grid]::SetColumn($rmBtn, 1)
      [void]$row.Children.Add($rmBtn)
      [void]$u.TrustList.Children.Add($row)
    }
  }

  # 最近可回滚文件快照列表（点击任意行可直接在右栏预览红绿 Diff 修改详情）
  $u.SnapList.Children.Clear()
  $snaps = if ($snap.recentSnapshots) { @($snap.recentSnapshots) } else { @() }
  if ($snaps.Count -eq 0) {
    $emptyS = New-Object System.Windows.Controls.TextBlock
    $emptyS.Text = "暂无文件修改快照记录"
    $emptyS.FontSize = 11
    $emptyS.Foreground = BrushFromHex($(if ($isLight) { "#5F6368" } else { "#8E918F" }))
    [void]$u.SnapList.Children.Add($emptyS)
  } else {
    foreach ($s in ($snaps | Select-Object -First 15)) {
      $sid = [string]$s.id
      $isSelected = ($Script:AdminSelectedSnapId -ne "" -and $Script:AdminSelectedSnapId -eq $sid)

      $itemBorder = New-Object System.Windows.Controls.Border
      $itemBorder.CornerRadius = New-Object System.Windows.CornerRadius(8)
      $itemBorder.Padding = New-Object System.Windows.Thickness(7, 4, 6, 4)
      $itemBorder.Margin = New-Object System.Windows.Thickness(0, 0, 4, 4)
      $itemBorder.BorderThickness = New-Object System.Windows.Thickness(1)
      $itemBorder.Cursor = [System.Windows.Input.Cursors]::Hand
      $itemBorder.Tag = $sid
      $itemBorder.ToolTip = "点击在右侧查看本次修改的红绿 Diff 详情`n$($s.time)`n$($s.displayPath)"

      if ($isSelected) {
        $itemBorder.Background = BrushFromHex($(if ($isLight) { "#E8F0FE" } else { "#1B293E" }))
        $itemBorder.BorderBrush = BrushFromHex($(if ($isLight) { "#A8C7FA" } else { "#4C8DF6" }))
      } else {
        $itemBorder.Background = BrushFromHex($(if ($isLight) { "#FFFFFF" } else { "#1B1D20" }))
        $itemBorder.BorderBrush = BrushFromHex($(if ($isLight) { "#E6EBF2" } else { "#2A2D30" }))
      }

      $itemBorder.Add_MouseLeftButtonUp({
        param($sender, $e)
        $clickedId = [string]$sender.Tag
        if ($clickedId) { Show-AdminSnapshotDiff $clickedId }
      })

      $row = New-Object System.Windows.Controls.Grid
      $c0 = New-Object System.Windows.Controls.ColumnDefinition; $c0.Width = [System.Windows.GridLength]::new(1, [System.Windows.GridUnitType]::Star)
      $c1 = New-Object System.Windows.Controls.ColumnDefinition; $c1.Width = [System.Windows.GridLength]::Auto
      $row.ColumnDefinitions.Add($c0); $row.ColumnDefinitions.Add($c1)

      $info = New-Object System.Windows.Controls.TextBlock
      $tagTxt = if ($s.reverted) { "[已撤销] " } else { "" }
      $pathLabel = if ($s.sourceDisplayPath) { "$($s.sourceDisplayPath) -> $($s.displayPath)" } else { "$($s.displayPath)" }
      $info.Text = "$tagTxt$($s.tool) · $pathLabel"
      $info.FontFamily = New-Object System.Windows.Media.FontFamily("Consolas, Cascadia Mono")
      $info.FontSize = 10.5
      $info.TextTrimming = [System.Windows.TextTrimming]::CharacterEllipsis
      $info.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
      $info.Foreground = if ($s.reverted) {
        BrushFromHex($(if ($isLight) { "#8E918F" } else { "#6E7175" }))
      } elseif ($isSelected) {
        BrushFromHex($(if ($isLight) { "#0B57D0" } else { "#C2E7FF" }))
      } else {
        BrushFromHex($(if ($isLight) { "#1F1F1F" } else { "#E3E3E3" }))
      }
      [System.Windows.Controls.Grid]::SetColumn($info, 0)
      [void]$row.Children.Add($info)

      if (-not $s.reverted) {
        $uBtn = New-Object System.Windows.Controls.Button
        $uBtn.Template = $WsChipTemplate
        $uBtn.FocusVisualStyle = $null
        $uBtn.Content = "↩ 撤销"
        $uBtn.FontSize = 10
        $uBtn.Padding = New-Object System.Windows.Thickness(6, 1.5, 6, 1.5)
        $uBtn.Margin = New-Object System.Windows.Thickness(6, 0, 0, 0)
        $uBtn.Cursor = [System.Windows.Input.Cursors]::Hand
        $uBtn.Background = BrushFromHex($(if ($isLight) { "#E8F0FE" } else { "#282A2C" }))
        $uBtn.Foreground = BrushFromHex($(if ($isLight) { "#0B57D0" } else { "#A8C7FA" }))
        $uBtn.BorderThickness = New-Object System.Windows.Thickness(0)
        $uBtn.Tag = $sid
        $uBtn.Add_Click({
          param($sender, $e)
          $e.Handled = $true
          $res = Send-OverlayDecision @{ action = "undo_snapshot"; snapshot_id = [string]$sender.Tag }
          if ($res -and $res.ok -and $res.snapshot) {
            Render-Snapshot $res.snapshot
            Render-AdminConsoleData $res.snapshot
            if ($Script:AdminSelectedSnapId -eq [string]$sender.Tag) {
              Show-AdminSnapshotDiff $Script:AdminSelectedSnapId
            }
            Set-AdminToast "✅ 已撤销选中快照"
          } elseif ($res -and $res.error) {
            Set-AdminToast "❌ $($res.error)"
          }
        })
        [System.Windows.Controls.Grid]::SetColumn($uBtn, 1)
        [void]$row.Children.Add($uBtn)
      }
      $itemBorder.Child = $row
      [void]$u.SnapList.Children.Add($itemBorder)
    }
  }

  # 最近审计日志列表
  $u.LogList.Children.Clear()
  $logs = if ($snap.recentLogs) { @($snap.recentLogs) } else { @() }
  if ($logs.Count -eq 0) {
    $emptyL = New-Object System.Windows.Controls.TextBlock
    $emptyL.Text = "暂无操作审计日志"
    $emptyL.FontSize = 11
    $emptyL.Foreground = BrushFromHex($(if ($isLight) { "#5F6368" } else { "#8E918F" }))
    [void]$u.LogList.Children.Add($emptyL)
  } else {
    foreach ($lg in ($logs | Select-Object -First 12)) {
      $timeStr = ""
      $rawTs = if ($lg.time) { [string]$lg.time } elseif ($lg.at) { [string]$lg.at } else { "" }
      if ($rawTs) {
        try { $timeStr = ([DateTime]::Parse($rawTs)).ToLocalTime().ToString("HH:mm:ss") } catch { $timeStr = "" }
      }
      $detail = if ($lg.from -and $lg.to) { "$($lg.from) -> $($lg.to)" } elseif ($lg.path) { [string]$lg.path } elseif ($lg.command) { [string]$lg.command } elseif ($lg.label) { [string]$lg.label } else { "" }
      $tbL = New-Object System.Windows.Controls.TextBlock
      $tbL.Text = "[$timeStr] $($lg.type)  $detail"
      $tbL.FontFamily = New-Object System.Windows.Media.FontFamily("Consolas, Cascadia Mono")
      $tbL.FontSize = 10.5
      $tbL.Margin = New-Object System.Windows.Thickness(0, 0, 0, 4)
      $tbL.TextTrimming = [System.Windows.TextTrimming]::CharacterEllipsis
      $tbL.ToolTip = $tbL.Text
      $tbL.Foreground = BrushFromHex($(if ($isLight) { "#3C4043" } else { "#C4C7C5" }))
      [void]$u.LogList.Children.Add($tbL)
    }
  }

  $activeCount = if ($snap.runtime -and $snap.runtime.activeTasks) { @($snap.runtime.activeTasks).Count } else { 0 }
  $u.FooterStatus.Text = "本机管理端口 127.0.0.1:$AdminPort · 活跃任务: $activeCount"
}

function Open-NativeAdminConsole {
  if ($null -eq $Script:AdminWindow) {
    [xml]$adminXaml = @"
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Gemini LocalFS · 本地安全管理台"
        Width="780" Height="620"
        WindowStartupLocation="CenterScreen"
        WindowStyle="None"
        AllowsTransparency="True"
        Background="Transparent"
        ShowInTaskbar="True"
        ResizeMode="CanMinimize"
        FontFamily="Segoe UI Variable Text, Segoe UI, Microsoft YaHei UI">
  <Border Name="AdminCard" Margin="14" CornerRadius="20" Background="#FA1B1C1E" BorderBrush="#3C4043" BorderThickness="1.2" Padding="18,14,18,14">
    <Border.Effect>
      <DropShadowEffect BlurRadius="28" ShadowDepth="6" Opacity="0.55" Color="#000000" />
    </Border.Effect>
    <Grid>
      <Grid.RowDefinitions>
        <RowDefinition Height="Auto" />
        <RowDefinition Height="Auto" />
        <RowDefinition Height="Auto" />
        <RowDefinition Height="*" />
        <RowDefinition Height="Auto" />
      </Grid.RowDefinitions>

      <!-- 标题栏（可拖拽） -->
      <Grid Name="AdminDragBar" Grid.Row="0" Background="Transparent" Margin="0,0,0,12" Cursor="SizeAll">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*" />
          <ColumnDefinition Width="Auto" />
        </Grid.ColumnDefinitions>
        <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
          <Viewbox Width="16" Height="16" Margin="0,0,8,0" VerticalAlignment="Center">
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
          <StackPanel>
            <TextBlock Name="AdminTitle" Text="Gemini LocalFS · 本地安全管理台" FontSize="14" FontWeight="SemiBold" Foreground="#E8EAED" />
            <TextBlock Name="AdminSubTitle" Text="原生桌面控制台 · 仅限本机回环认证访问" FontSize="10.5" Foreground="#9AA0A6" />
          </StackPanel>
        </StackPanel>
        <StackPanel Grid.Column="1" Orientation="Horizontal" VerticalAlignment="Center">
          <Button Name="AdminBtnRefresh" Content="🔄 刷新" Margin="0,0,6,0" Padding="9,4" FontSize="11" BorderThickness="1" Cursor="Hand" />
          <Button Name="AdminBtnWeb" Content="🌐 网页版" Margin="0,0,6,0" Padding="9,4" FontSize="11" BorderThickness="1" Cursor="Hand" ToolTip="在默认浏览器打开 Web 版管理台" />
          <Button Name="AdminBtnClose" Content="✕" Width="26" Height="26" Background="Transparent" BorderThickness="0" FontSize="12" Cursor="Hand" ToolTip="关闭窗口" />
        </StackPanel>
      </Grid>

      <!-- 行 1：Gemini 绑定与 6 位 PIN -->
      <Border Name="AdminAuthPanel" Grid.Row="1" CornerRadius="14" BorderThickness="1" Padding="12,10" Margin="0,0,0,10">
        <StackPanel>
          <TextBlock Name="AdminAuthTitle" Text="🔗 Gemini 绑定入口与一次性授权 PIN" FontSize="12" FontWeight="SemiBold" Margin="0,0,0,8" />
          <Grid Margin="0,0,0,7">
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="78" />
              <ColumnDefinition Width="*" />
              <ColumnDefinition Width="Auto" />
            </Grid.ColumnDefinitions>
            <TextBlock Text="MCP 入口" FontSize="11" Foreground="#8E918F" VerticalAlignment="Center" />
            <Border Name="AdminUrlBox" Grid.Column="1" CornerRadius="8" BorderThickness="1" Padding="9,4.5">
              <TextBlock Name="AdminUrlText" Text="加载中..." FontFamily="Consolas, Cascadia Mono" FontSize="11.5" TextTrimming="CharacterEllipsis" />
            </Border>
            <Button Name="AdminBtnCopyUrl" Grid.Column="2" Content="📋 复制地址" Margin="8,0,0,0" Padding="10,4.5" FontSize="11" BorderThickness="1" Cursor="Hand" />
          </Grid>
          <Grid>
            <Grid.ColumnDefinitions>
              <ColumnDefinition Width="78" />
              <ColumnDefinition Width="*" />
              <ColumnDefinition Width="Auto" />
              <ColumnDefinition Width="Auto" />
            </Grid.ColumnDefinitions>
            <TextBlock Text="授权 PIN" FontSize="11" Foreground="#8E918F" VerticalAlignment="Center" />
            <Border Name="AdminPinBox" Grid.Column="1" CornerRadius="8" BorderThickness="1" Padding="9,4.5">
              <TextBlock Name="AdminPinText" Text="------" FontFamily="Consolas, Cascadia Mono" FontSize="13" FontWeight="Bold" />
            </Border>
            <Button Name="AdminBtnCopyPin" Grid.Column="2" Content="📋 复制 PIN" Margin="8,0,0,0" Padding="10,4.5" FontSize="11" BorderThickness="1" Cursor="Hand" />
            <Button Name="AdminBtnResetPin" Grid.Column="3" Content="🔄 刷新 PIN" Margin="6,0,0,0" Padding="10,4.5" FontSize="11" BorderThickness="1" Cursor="Hand" />
          </Grid>
        </StackPanel>
      </Border>

      <!-- 行 2：三档权限 + 工作区与信任目录 -->
      <Grid Grid.Row="2" Margin="0,0,0,10">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="260" />
          <ColumnDefinition Width="10" />
          <ColumnDefinition Width="*" />
        </Grid.ColumnDefinitions>

        <Border Name="AdminModePanel" Grid.Column="0" CornerRadius="14" BorderThickness="1" Padding="12,10">
          <StackPanel>
            <TextBlock Name="AdminModeTitle" Text="🛡️ 权限安全档位" FontSize="12" FontWeight="SemiBold" Margin="0,0,0,8" />
            <Button Name="AdminModeReadOnly" Content="🔒 只读模式（写与跨区均审批）" Margin="0,0,0,6" Padding="10,6.5" FontSize="11" BorderThickness="1" Cursor="Hand" />
            <Button Name="AdminModeAutoWs" Content="⚖️ 自主处理（区内自动·区外审批）" Margin="0,0,0,6" Padding="10,6.5" FontSize="11" BorderThickness="1" Cursor="Hand" />
            <Button Name="AdminModeFullAccess" Content="🔓 完全放行（常规免批·护栏常在）" Padding="10,6.5" FontSize="11" BorderThickness="1" Cursor="Hand" />
          </StackPanel>
        </Border>

        <StackPanel Grid.Column="2">
          <Border Name="AdminWsPanel" CornerRadius="14" BorderThickness="1" Padding="12,9" Margin="0,0,0,8">
            <StackPanel>
              <Grid Margin="0,0,0,6">
                <Grid.ColumnDefinitions>
                  <ColumnDefinition Width="*" />
                  <ColumnDefinition Width="Auto" />
                  <ColumnDefinition Width="Auto" />
                </Grid.ColumnDefinitions>
                <TextBlock Name="AdminWsTitle" Text="📂 默认工作区与常用切换" FontSize="12" FontWeight="SemiBold" VerticalAlignment="Center" />
                <Button Name="AdminBtnPickWs" Grid.Column="1" Content="📂 切换目录" Padding="8,2.5" FontSize="10.5" BorderThickness="1" Cursor="Hand" />
                <Button Name="AdminBtnOpenWs" Grid.Column="2" Content="📁 打开" Margin="5,0,0,0" Padding="8,2.5" FontSize="10.5" BorderThickness="1" Cursor="Hand" />
              </Grid>
              <Border Name="AdminWsBox" CornerRadius="8" BorderThickness="1" Padding="8,4" Margin="0,0,0,6">
                <TextBlock Name="AdminWsText" Text="" FontFamily="Consolas, Cascadia Mono" FontSize="11" TextTrimming="CharacterEllipsis" />
              </Border>
              <WrapPanel Name="AdminRecentWsWrap" Orientation="Horizontal" />
            </StackPanel>
          </Border>

          <Border Name="AdminTrustPanel" CornerRadius="14" BorderThickness="1" Padding="12,8">
            <StackPanel>
              <TextBlock Name="AdminTrustTitle" Text="✅ 已信任外部目录" FontSize="11.5" FontWeight="SemiBold" Margin="0,0,0,5" />
              <ScrollViewer MaxHeight="52" VerticalScrollBarVisibility="Auto">
                <StackPanel Name="AdminTrustList" />
              </ScrollViewer>
            </StackPanel>
          </Border>
        </StackPanel>
      </Grid>

      <!-- 行 3：最近文件快照 & 审计日志双栏 -->
      <Grid Grid.Row="3" Margin="0,0,0,10">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*" />
          <ColumnDefinition Width="10" />
          <ColumnDefinition Width="*" />
        </Grid.ColumnDefinitions>

        <Border Name="AdminSnapPanel" Grid.Column="0" CornerRadius="14" BorderThickness="1" Padding="12,10">
          <Grid>
            <Grid.RowDefinitions>
              <RowDefinition Height="Auto" />
              <RowDefinition Height="*" />
            </Grid.RowDefinitions>
            <TextBlock Name="AdminSnapTitle" Grid.Row="0" Text="↩ 最近文件修改快照（点击任意行预览 Diff）" FontSize="12" FontWeight="SemiBold" Margin="0,0,0,7" />
            <ScrollViewer Grid.Row="1" VerticalScrollBarVisibility="Auto" Focusable="False" FocusVisualStyle="{x:Null}">
              <StackPanel Name="AdminSnapList" />
            </ScrollViewer>
          </Grid>
        </Border>

        <Border Name="AdminLogPanel" Grid.Column="2" CornerRadius="14" BorderThickness="1" Padding="12,10">
          <Grid>
            <Grid.RowDefinitions>
              <RowDefinition Height="Auto" />
              <RowDefinition Height="*" />
            </Grid.RowDefinitions>
            <Grid Grid.Row="0" Margin="0,0,0,7">
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="*" />
                <ColumnDefinition Width="Auto" />
              </Grid.ColumnDefinitions>
              <TextBlock Name="AdminLogTitle" Grid.Column="0" Text="📜 最近审计操作日志" FontSize="12" FontWeight="SemiBold" TextTrimming="CharacterEllipsis" VerticalAlignment="Center" />
              <Button Name="AdminBtnBackToLogs" Grid.Column="1" Content="📜 返回日志" Padding="7,2" FontSize="10" BorderThickness="1" Cursor="Hand" Visibility="Collapsed" />
            </Grid>
            <ScrollViewer Name="AdminLogScroll" Grid.Row="1" VerticalScrollBarVisibility="Auto" Focusable="False" FocusVisualStyle="{x:Null}">
              <StackPanel Name="AdminLogList" />
            </ScrollViewer>
            <Grid Name="AdminDiffContainer" Grid.Row="1" Visibility="Collapsed">
              <Grid.RowDefinitions>
                <RowDefinition Height="Auto" />
                <RowDefinition Height="*" />
              </Grid.RowDefinitions>
              <TextBlock Name="AdminDiffMeta" Grid.Row="0" Text="" FontSize="10.5" Margin="0,0,0,5" TextTrimming="CharacterEllipsis" />
              <Border Name="AdminDiffBox" Grid.Row="1" CornerRadius="8" BorderThickness="1" Padding="6,4">
                <ScrollViewer VerticalScrollBarVisibility="Auto" HorizontalScrollBarVisibility="Auto" Focusable="False" FocusVisualStyle="{x:Null}">
                  <StackPanel Name="AdminDiffLines" />
                </ScrollViewer>
              </Border>
            </Grid>
          </Grid>
        </Border>
      </Grid>

      <!-- 底部状态栏 -->
      <Grid Grid.Row="4">
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="Auto" />
          <ColumnDefinition Width="*" />
          <ColumnDefinition Width="Auto" />
        </Grid.ColumnDefinitions>
        <TextBlock Name="AdminFooterStatus" Grid.Column="0" Text="就绪" FontSize="11" VerticalAlignment="Center" />
        <TextBlock Name="AdminFooterToast" Grid.Column="1" Text="" FontSize="11" FontWeight="SemiBold" Margin="14,0,0,0" VerticalAlignment="Center" />
        <Button Name="AdminBtnRestart" Grid.Column="2" Content="🔄 重启服务" Padding="10,4" FontSize="11" BorderThickness="1" Cursor="Hand" />
      </Grid>
    </Grid>
  </Border>
</Window>
"@
    $aReader = New-Object System.Xml.XmlNodeReader $adminXaml
    $aw = [Windows.Markup.XamlReader]::Load($aReader)
    $Script:AdminWindow = $aw
    $u = @{
      Card = $aw.FindName("AdminCard")
      Shadow = ($aw.FindName("AdminCard")).Effect
      DragBar = $aw.FindName("AdminDragBar")
      Title = $aw.FindName("AdminTitle")
      SubTitle = $aw.FindName("AdminSubTitle")
      BtnRefresh = $aw.FindName("AdminBtnRefresh")
      BtnWeb = $aw.FindName("AdminBtnWeb")
      BtnClose = $aw.FindName("AdminBtnClose")
      AuthPanel = $aw.FindName("AdminAuthPanel")
      AuthTitle = $aw.FindName("AdminAuthTitle")
      UrlBox = $aw.FindName("AdminUrlBox")
      UrlText = $aw.FindName("AdminUrlText")
      BtnCopyUrl = $aw.FindName("AdminBtnCopyUrl")
      PinBox = $aw.FindName("AdminPinBox")
      PinText = $aw.FindName("AdminPinText")
      BtnCopyPin = $aw.FindName("AdminBtnCopyPin")
      BtnResetPin = $aw.FindName("AdminBtnResetPin")
      ModePanel = $aw.FindName("AdminModePanel")
      ModeTitle = $aw.FindName("AdminModeTitle")
      ModeReadOnly = $aw.FindName("AdminModeReadOnly")
      ModeAutoWs = $aw.FindName("AdminModeAutoWs")
      ModeFullAccess = $aw.FindName("AdminModeFullAccess")
      WsPanel = $aw.FindName("AdminWsPanel")
      WsTitle = $aw.FindName("AdminWsTitle")
      BtnPickWs = $aw.FindName("AdminBtnPickWs")
      BtnOpenWs = $aw.FindName("AdminBtnOpenWs")
      WsBox = $aw.FindName("AdminWsBox")
      WsText = $aw.FindName("AdminWsText")
      RecentWsWrap = $aw.FindName("AdminRecentWsWrap")
      TrustPanel = $aw.FindName("AdminTrustPanel")
      TrustTitle = $aw.FindName("AdminTrustTitle")
      TrustList = $aw.FindName("AdminTrustList")
      SnapPanel = $aw.FindName("AdminSnapPanel")
      SnapTitle = $aw.FindName("AdminSnapTitle")
      SnapList = $aw.FindName("AdminSnapList")
      LogPanel = $aw.FindName("AdminLogPanel")
      LogTitle = $aw.FindName("AdminLogTitle")
      LogScroll = $aw.FindName("AdminLogScroll")
      LogList = $aw.FindName("AdminLogList")
      BtnBackToLogs = $aw.FindName("AdminBtnBackToLogs")
      DiffContainer = $aw.FindName("AdminDiffContainer")
      DiffMeta = $aw.FindName("AdminDiffMeta")
      DiffBox = $aw.FindName("AdminDiffBox")
      DiffLines = $aw.FindName("AdminDiffLines")
      FooterStatus = $aw.FindName("AdminFooterStatus")
      FooterToast = $aw.FindName("AdminFooterToast")
      BtnRestart = $aw.FindName("AdminBtnRestart")
    }
    $Script:AdminUi = $u

    foreach ($b in @($u.BtnRefresh, $u.BtnWeb, $u.BtnCopyUrl, $u.BtnCopyPin, $u.BtnResetPin, $u.BtnPickWs, $u.BtnOpenWs, $u.BtnRestart, $u.BtnBackToLogs, $u.ModeReadOnly, $u.ModeAutoWs, $u.ModeFullAccess)) {
      $b.Template = $MiniBtnTemplate
      $b.FocusVisualStyle = $null
    }
    $u.BtnBackToLogs.Add_Click({ Show-AdminLogsView })
    $u.BtnClose.Template = $CloseBtnTemplate
    $u.BtnClose.FocusVisualStyle = $null

    $u.DragBar.Add_MouseLeftButtonDown({
      if ($_.LeftButton -eq [System.Windows.Input.MouseButtonState]::Pressed) {
        try { $Script:AdminWindow.DragMove() } catch {}
      }
    })
    $u.BtnClose.Add_Click({
      $Script:AdminWindow.Hide()
      Sync-FlowAnimation (Test-AnyOverlayVisible) ($Script:ActiveTasks.Count -gt 0)
    })
    $aw.Add_Closing({
      param($s, $e)
      $e.Cancel = $true
      $Script:AdminWindow.Hide()
      Sync-FlowAnimation (Test-AnyOverlayVisible) ($Script:ActiveTasks.Count -gt 0)
    })
    $aw.Add_KeyDown({
      if ($_.Key -eq [System.Windows.Input.Key]::Escape) {
        $Script:AdminWindow.Hide()
        Sync-FlowAnimation (Test-AnyOverlayVisible) ($Script:ActiveTasks.Count -gt 0)
      }
    })
    $u.BtnRefresh.Add_Click({
      $res = Send-OverlayDecision @{ action = "get_state" }
      if ($res -and $res.snapshot) {
        Render-Snapshot $res.snapshot
        Render-AdminConsoleData $res.snapshot
        Set-AdminToast "✅ 状态已刷新"
      }
    })
    $u.BtnWeb.Add_Click({
      Start-Process "http://127.0.0.1:$AdminPort" -ErrorAction SilentlyContinue
    })
    $u.BtnCopyUrl.Add_Click({
      if ($Script:AdminUi.UrlText.Text) {
        [System.Windows.Clipboard]::SetText($Script:AdminUi.UrlText.Text)
        Set-AdminToast "✅ 已复制 MCP 地址"
      }
    })
    $u.BtnCopyPin.Add_Click({
      if ($Script:AdminLastSnap -and $Script:AdminLastSnap.localAuthInfo -and $Script:AdminLastSnap.localAuthInfo.activePin) {
        [System.Windows.Clipboard]::SetText([string]$Script:AdminLastSnap.localAuthInfo.activePin)
        Set-AdminToast "✅ 已复制 6 位 PIN"
      }
    })
    $u.BtnResetPin.Add_Click({
      $res = Send-OverlayDecision @{ action = "reset_pin" }
      if ($res -and $res.ok -and $res.snapshot) {
        Render-AdminConsoleData $res.snapshot
        Set-AdminToast "✅ 已刷新 6 位授权 PIN"
      }
    })
    $u.ModeReadOnly.Add_Click({
      $res = Send-OverlayDecision @{ action = "set_mode"; mode = "read_only" }
      if ($res -and $res.snapshot) { Render-Snapshot $res.snapshot; Render-AdminConsoleData $res.snapshot; Set-AdminToast "✅ 已切换为只读模式" }
    })
    $u.ModeAutoWs.Add_Click({
      $res = Send-OverlayDecision @{ action = "set_mode"; mode = "auto_workspace" }
      if ($res -and $res.snapshot) { Render-Snapshot $res.snapshot; Render-AdminConsoleData $res.snapshot; Set-AdminToast "✅ 已切换为自主处理" }
    })
    $u.ModeFullAccess.Add_Click({
      $res = Send-OverlayDecision @{ action = "set_mode"; mode = "full_access" }
      if ($res -and $res.snapshot) { Render-Snapshot $res.snapshot; Render-AdminConsoleData $res.snapshot; Set-AdminToast "✅ 已切换为完全放行" }
    })
    $u.BtnPickWs.Add_Click({
      $Script:DialogOpen = $true
      try {
        $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
        $dlg.Description = "选择新的默认工作区目录"
        $dlg.ShowNewFolderButton = $true
        if ($Script:LastWorkspaceDir -and [System.IO.Directory]::Exists($Script:LastWorkspaceDir)) {
          $dlg.SelectedPath = $Script:LastWorkspaceDir
        }
        if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK -and -not [string]::IsNullOrWhiteSpace($dlg.SelectedPath)) {
          $res = Send-OverlayDecision @{ action = "set_workspace"; dir = $dlg.SelectedPath }
          if ($res -and $res.ok -and $res.snapshot) {
            Render-Snapshot $res.snapshot
            Render-AdminConsoleData $res.snapshot
            Set-AdminToast "✅ 已切换工作区目录"
          } elseif ($res -and $res.error) {
            Set-AdminToast "❌ $($res.error)"
          }
        }
      } finally {
        $Script:DialogOpen = $false
      }
    })
    $u.BtnOpenWs.Add_Click({
      if ($Script:LastWorkspaceDir -and [System.IO.Directory]::Exists($Script:LastWorkspaceDir)) {
        Start-Process "explorer.exe" -ArgumentList "`"$($Script:LastWorkspaceDir)`"" -ErrorAction SilentlyContinue
      }
    })
    $u.BtnRestart.Add_Click({
      $BtnRestart.RaiseEvent((New-Object System.Windows.RoutedEventArgs([System.Windows.Controls.Primitives.ButtonBase]::ClickEvent)))
    })
  }

  Apply-AdminConsoleTheme $Script:IsLightTheme
  $res = Send-OverlayDecision @{ action = "get_state" }
  if ($res -and $res.snapshot) {
    Render-AdminConsoleData $res.snapshot
  }
  Set-AdminToast ""
  if (-not $Script:AdminWindow.IsVisible) {
    $Script:AdminWindow.Show()
  }
  if ($Script:AdminWindow.WindowState -eq [System.Windows.WindowState]::Minimized) {
    $Script:AdminWindow.WindowState = [System.Windows.WindowState]::Normal
  }
  $Script:AdminWindow.Activate() | Out-Null
  Sync-FlowAnimation $true ($Script:ActiveTasks.Count -gt 0)
}

# 打开本机安全管理台（弹出原生桌面窗口，告别跳浏览器标签页）
$BtnOpenAdmin.Add_Click({
  Open-NativeAdminConsole
})

# 点击工作区路径条，直接在资源管理器打开该文件夹
$WorkspaceBar.Add_MouseLeftButtonUp({
  if ($Script:LastWorkspaceDir -and [System.IO.Directory]::Exists($Script:LastWorkspaceDir)) {
    Start-Process "explorer.exe" -ArgumentList "`"$($Script:LastWorkspaceDir)`"" -ErrorAction SilentlyContinue
  }
})

# 彻底停止服务并退出（免终端 stop.ps1）
$BtnStop.Add_Click({
  $Script:DialogOpen = $true
  try {
    $confirm = [System.Windows.Forms.MessageBox]::Show(
      "确定要彻底停止本地 MCP 后台服务、关闭 Tailscale Funnel 公网转发并退出药丸吗？`n（下次需重新运行 .\start.ps1 启动）",
      "停止 Gemini LocalFS MCP",
      [System.Windows.Forms.MessageBoxButtons]::YesNo,
      [System.Windows.Forms.MessageBoxIcon]::Question
    )
    if ($confirm -ne [System.Windows.Forms.DialogResult]::Yes) { return }
  } finally {
    $Script:DialogOpen = $false
  }

  try { $Timer.Stop() } catch {}
  try {
    $tsExe = if (Test-Path "C:\Program Files\Tailscale\tailscale.exe") {
      "C:\Program Files\Tailscale\tailscale.exe"
    } else {
      $cmd = Get-Command tailscale -ErrorAction SilentlyContinue
      if ($cmd) { $cmd.Source } else { $null }
    }
    if ($tsExe) {
      Start-Process -FilePath $tsExe -ArgumentList "funnel reset" -WindowStyle Hidden -ErrorAction SilentlyContinue
    }
  } catch {}

  $mcpPort = 8787
  $cfgPath = Join-Path $ScriptDir "config.json"
  if ([System.IO.File]::Exists($cfgPath)) {
    try {
      $cfg = [System.IO.File]::ReadAllText($cfgPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
      if ($cfg.port) { $mcpPort = [int]$cfg.port }
    } catch {}
  }

  try {
    $PortConns = Get-NetTCPConnection -LocalPort $AdminPort, $mcpPort -State Listen -ErrorAction SilentlyContinue
    if ($PortConns) {
      $Pids = $PortConns | Select-Object -ExpandProperty OwningProcess -Unique | Where-Object { $_ -gt 4 }
      foreach ($pId in $Pids) {
        Stop-Process -Id $pId -Force -ErrorAction SilentlyContinue
      }
    }
  } catch {}

  $Window.Dispatcher.InvokeShutdown()
})

# 后台静默重启服务（免终端）
$BtnRestart.Add_Click({
  Show-Toast "正在重启..."
  try { $Timer.Stop() } catch {}

  $mcpPort = 8787
  $cfgPath = Join-Path $ScriptDir "config.json"
  if ([System.IO.File]::Exists($cfgPath)) {
    try {
      $cfg = [System.IO.File]::ReadAllText($cfgPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
      if ($cfg.port) { $mcpPort = [int]$cfg.port }
    } catch {}
  }

  try {
    $PortConns = Get-NetTCPConnection -LocalPort $AdminPort, $mcpPort -State Listen -ErrorAction SilentlyContinue
    if ($PortConns) {
      $Pids = $PortConns | Select-Object -ExpandProperty OwningProcess -Unique | Where-Object { $_ -gt 4 }
      foreach ($pId in $Pids) {
        Stop-Process -Id $pId -Force -ErrorAction SilentlyContinue
      }
    }
  } catch {}

  try {
    $SrvProcs = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
      Where-Object {
        $_.Name -eq "node.exe" -and
        $_.CommandLine -and
        $_.CommandLine.IndexOf($ScriptDir, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -and
        $_.CommandLine.IndexOf("server.mjs", [System.StringComparison]::OrdinalIgnoreCase) -ge 0
      }
    foreach ($sp in $SrvProcs) {
      Stop-Process -Id $sp.ProcessId -Force -ErrorAction SilentlyContinue
    }
  } catch {}

  # 等待端口释放，避免新旧服务端口冲突
  for ($w = 0; $w -lt 15; $w++) {
    $stillUp = $null
    try {
      $stillUp = Get-NetTCPConnection -LocalPort $AdminPort -State Listen -ErrorAction SilentlyContinue
    } catch {}
    if (-not $stillUp) { break }
    Start-Sleep -Milliseconds 100
  }

  # 必须在拉起新实例前释放互斥锁，否则新 overlay.ps1 会误判已有实例而直接退出
  if ($Script:AppMutex) {
    try { $Script:AppMutex.ReleaseMutex() } catch {}
    try { $Script:AppMutex.Dispose() } catch {}
    $Script:AppMutex = $null
  }

  $vbs = Join-Path $ScriptDir "launch-silent.vbs"
  if ([System.IO.File]::Exists($vbs)) {
    Start-Process "wscript.exe" -ArgumentList "`"$vbs`"" -ErrorAction SilentlyContinue
  } else {
    $srvJs = Join-Path $ScriptDir "server.mjs"
    $ovPs1 = Join-Path $ScriptDir "overlay.ps1"
    Start-Process "node.exe" -ArgumentList "`"$srvJs`"" -WorkingDirectory $ScriptDir -WindowStyle Hidden -ErrorAction SilentlyContinue
    Start-Process "powershell.exe" -ArgumentList "-NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File `"$ovPs1`" -AdminPort $AdminPort" -WorkingDirectory $ScriptDir -WindowStyle Hidden -ErrorAction SilentlyContinue
  }

  try { $Window.Hide() } catch {}
  if ($Script:App) {
    try { $Script:App.Shutdown(0) } catch {}
  }
  $Window.Dispatcher.InvokeShutdown()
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

  # 工作中每 240ms 动画脉冲 & 计时刷新；空闲且可见时每 ~1s 刷新一次相对通信时间
  if ($Script:ActiveTasks.Count -gt 0 -and ($Script:TickCount % 4 -eq 0)) {
    $Script:SpinnerIdx++
    if ($Window.IsVisible) { Update-ActivityDisplay }
  } elseif ($Window.IsVisible -and ($Script:TickCount % 16 -eq 0)) {
    Update-ActivityDisplay
  } elseif ($Script:CompletionFlashUntilTick -gt 0 -and $Script:TickCount -ge $Script:CompletionFlashUntilTick) {
    $Script:CompletionFlashUntilTick = 0
    if ($Window.IsVisible) { Update-ActivityDisplay }
  }

  # 每 240ms 检查 Gemini 是否在前台：前台时常驻药丸自动跟随显示，切到其它软件且无待审批时自动隐藏零打扰
  if ((-not $Script:DialogOpen) -and (-not $Script:IsDragging) -and ($Script:TickCount % 4 -eq 0)) {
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
      if (Should-AutoPosition) {
        Update-PositionAboveGeminiInput $false
      }
    } elseif ($geminiActive) {
      if (-not $Window.IsVisible) {
        Apply-Theme (Get-ClientIsLightTheme)
        Update-SectionLayout
        $Window.Opacity = 0.01
        $Window.Show()
        if (Should-AutoPosition) { Update-PositionAboveGeminiInput $true }
        Start-FadeInWindow 120
        Sync-FlowAnimation $true ($Script:ActiveTasks.Count -gt 0)
        $Window.Topmost = $false
        $Window.Topmost = $true
      } else {
        if (Should-AutoPosition) { Update-PositionAboveGeminiInput $true }
        Sync-FlowAnimation $true ($Script:ActiveTasks.Count -gt 0)
      }
    } else {
      # 切去其它应用时自动隐藏药丸；仅当药丸与独立控制台均隐藏时才暂停流光动画
      if ($Window.IsVisible) {
        $Script:IsExpanded = $false
        $Script:UserDragged = $false
        $Script:PreviewOpen = $false
        $Window.Hide()
        Sync-FlowAnimation (Test-AnyOverlayVisible) ($Script:ActiveTasks.Count -gt 0)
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
    if ($Script:TickCount -ge $Script:NextPollRetryTick) {
      $Script:PollTask = Start-NextPoll
    }
    return
  }

  if (-not $Script:PollTask.IsCompleted) {
    return
  }

  $pollOk = $false
  try {
    if (-not $Script:PollTask.IsFaulted -and -not $Script:PollTask.IsCanceled) {
      $resp = $Script:PollTask.Result
      if ($resp.IsSuccessStatusCode) {
        $jsonTxt = $resp.Content.ReadAsStringAsync().GetAwaiter().GetResult()
        $data = $jsonTxt | ConvertFrom-Json
        if ($data -and $data.ok) {
          $pollOk = $true
          $Script:ConsecutivePollFailures = 0
          if (-not $Script:ServerOnline) {
            $Script:ServerOnline = $true
          }
          $Script:LastSeq = [int]$data.seq
          Render-Snapshot $data.snapshot
          $ev = [string]$data.event
          $hasPending = (@($data.snapshot.pendingApprovals).Count -gt 0)

          if ($ev -eq "show_approval" -or $ev -eq "show_panel" -or ($ev -eq "init" -and $hasPending)) {
            Expand-WorkbenchCard ($ev -eq "show_panel")
          } elseif (($ev -eq "sync" -or $ev -eq "activity" -or $ev -eq "progress") -and (-not $hasPending) -and $Window.IsVisible -and $Script:CurrentApprovalId -eq "") {
            if (Should-AutoPosition) { Update-PositionAboveGeminiInput $true }
          }
        }
      }
    }
  } catch {
    # 捕获短暂断连
  } finally {
    $Script:PollTask = $null
    if (-not $pollOk) {
      $Script:ConsecutivePollFailures++
      $Script:NextPollRetryTick = $Script:TickCount + 25
      if ($Script:ConsecutivePollFailures -ge 3 -and $Script:ServerOnline) {
        $Script:ServerOnline = $false
        if ($Window.IsVisible) { Update-ActivityDisplay }
      }
    }
  }
})

# 初始化时先隐身预热 WPF 渲染管线，之后进入后台消息循环等待 Gemini 窗口出现或审批唤醒
try {
  $Window.Opacity = 0
  $Window.Show()
  $Window.Hide()
  $Timer.Start()

  $Script:App = New-Object System.Windows.Application
  $null = $Script:App.Run()
} catch {
  $errLog = Join-Path $ScriptDir ".data\overlay-error.log"
  try {
    [System.IO.File]::AppendAllText($errLog, "[$(Get-Date -Format o)] $($_.Exception.ToString())`r`n", [System.Text.Encoding]::UTF8)
  } catch {}
} finally {
  if ($Script:AppMutex) {
    try { $Script:AppMutex.ReleaseMutex() } catch {}
    try { $Script:AppMutex.Dispose() } catch {}
    $Script:AppMutex = $null
  }
}
