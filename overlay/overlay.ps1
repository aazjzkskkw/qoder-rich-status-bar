# Qoder 多段状态栏 - 主界面底部叠加层 (Windows PowerShell + WPF)
# 不修改 Qoder 安装文件：创建一个透明的、鼠标穿透的附属窗口，作为 Qoder 主窗口
# 的 owned window 停靠在主窗口底部中间，每 5 秒从插件的本地 HTTP 端点读取数据。
# 仅在当前显示的是具体会话（页头标题可匹配到本地会话，含在主界面发起的任务）时
# 才显示；初始主界面（无对话）与设置等非会话页面隐藏。
# 悬停各段时在段上方显示与原生页脚一致的气泡说明（鼠标穿透，轮询光标位置实现）。
# 自适应：通过截取主窗口底部区域、检测原生页脚行的位置与高度，动态校准叠加条的
# 垂直位置和整体缩放（适配不同 DPI、界面缩放/字号、主题与布局变化）。
param(
  [int]$Port = 47831,
  [string]$StatsUrl = "",
  [string]$LogPath = ""
)

$ErrorActionPreference = "Stop"
if (-not $StatsUrl) { $StatsUrl = "http://127.0.0.1:$Port/stats" }
$script:LogPath = $LogPath
function Write-Dbg([string]$msg) {
  if (-not $script:LogPath) { return }
  try {
    if ((Test-Path -LiteralPath $script:LogPath) -and ((Get-Item -LiteralPath $script:LogPath).Length -gt 200KB)) { return }
    Add-Content -LiteralPath $script:LogPath -Value ("[{0:HH:mm:ss.fff}] {1}" -f (Get-Date), $msg) -Encoding UTF8
  } catch { }
}

$script:Lang = "zh"
function T([string]$zh, [string]$en) {
  if ($script:Lang -eq "en") { return $en }
  return $zh
}

# 插件更新/重载时旧的叠加窗可能还在退出过程中（最长约 15 秒检测到服务断开后退出），
# 新实例最长等待约 30 秒接手单实例互斥量，避免服务重启后叠加条丢失。
$mutex = New-Object System.Threading.Mutex($false, "Local\QoderRichStatusOverlay_v1")
$acquired = $false
for ($i = 0; $i -lt 120 -and -not $acquired; $i++) {
  try { $acquired = $mutex.WaitOne(250) } catch [System.Threading.AbandonedMutexException] { $acquired = $true }
}
if (-not $acquired) { Write-Dbg "another overlay instance is active; exit"; exit 0 }
Write-Dbg ("overlay start port=$Port pid=$PID ps=" + $PSVersionTable.PSVersion.ToString())

# 在创建任何窗口前声明 Per-Monitor V2 DPI 感知：Win32 坐标统一为物理像素，
# 文字按系统缩放原生渲染（清晰不模糊）。
Add-Type @'
using System;
using System.Runtime.InteropServices;
public static class QtsDpi {
  [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr value);
}
'@
try { [void][QtsDpi]::SetProcessDpiAwarenessContext([IntPtr](-4)) } catch { }

Add-Type -AssemblyName PresentationCore, PresentationFramework, WindowsBase, System.Drawing
# UI Automation：读取主窗口顶部当前显示的会话标题，用于判断用户正在查看哪个会话（失败时自动退回最近活跃会话）。
$script:UiaEnabled = $false
try {
  Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes
  $script:UiaEnabled = $true
} catch { }

Add-Type @'
using System;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;

public static class QtsNative {
  [StructLayout(LayoutKind.Sequential)]
  public struct RECT { public int Left, Top, Right, Bottom; }
  [StructLayout(LayoutKind.Sequential)]
  public struct POINT { public int X, Y; }
  public delegate bool EnumProc(IntPtr hWnd, IntPtr lParam);

  [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc p, IntPtr lParam);
  [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool IsWindow(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
  [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetClassName(IntPtr hWnd, StringBuilder s, int n);
  [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr hWnd, out RECT r);
  [DllImport("user32.dll")] public static extern uint GetDpiForWindow(IntPtr hWnd);
  [DllImport("user32.dll")] public static extern bool SetWindowPos(IntPtr hWnd, IntPtr insertAfter, int x, int y, int cx, int cy, uint flags);
  [DllImport("user32.dll", EntryPoint = "GetWindowLongPtrW")] public static extern IntPtr GetWindowLongPtr(IntPtr hWnd, int idx);
  [DllImport("user32.dll", EntryPoint = "SetWindowLongPtrW")] public static extern IntPtr SetWindowLongPtr(IntPtr hWnd, int idx, IntPtr val);
  [DllImport("user32.dll")] public static extern bool GetCursorPos(out POINT p);
  [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();

  public static IntPtr FindQoderWindow() {
    IntPtr best = IntPtr.Zero;
    long bestArea = 0;
    EnumWindows((h, l) => {
      if (!IsWindowVisible(h)) return true;
      uint pid; GetWindowThreadProcessId(h, out pid);
      if (pid == 0) return true;
      string name;
      try { name = Process.GetProcessById((int)pid).ProcessName; } catch { return true; }
      if (!name.StartsWith("Qoder", StringComparison.OrdinalIgnoreCase)) return true;
      var cn = new StringBuilder(128);
      GetClassName(h, cn, 128);
      if (!cn.ToString().StartsWith("Chrome_WidgetWin")) return true;
      RECT r;
      if (!GetWindowRect(h, out r)) return true;
      long area = (long)(r.Right - r.Left) * (long)(r.Bottom - r.Top);
      if (area > bestArea) { bestArea = area; best = h; }
      return true;
    }, IntPtr.Zero);
    return best;
  }
}

// 分析截取的底部条带（BGRA 位图），找出距底部最近、且有足够内容的横向内容带
// （即原生页脚行：左侧「本地/工作区」与右侧上下文进度条/百分比）。
// 返回 false 表示没有找到可信的内容带。
public static class QtsCalib {
  public static bool Analyze(byte[] data, int w, int h, int stride, int stepX, int excludeX0, int excludeX1, out double bandCenterY, out double bandHeight, out double peakScore) {
    bandCenterY = 0; bandHeight = 0; peakScore = 0;
    int maxCols = (w + stepX - 1) / stepX + 1;
    int[] xs = new int[maxCols];
    int cntX = 0;
    for (int x = 0; x < w; x += stepX) {
      if (x >= excludeX0 && x <= excludeX1) continue;
      xs[cntX++] = x;
    }
    if (cntX < 8 || h < 8) return false;

    int[] lum = new int[cntX * h];
    int k = 0;
    for (int y = 0; y < h; y++) {
      int row = y * stride;
      for (int i = 0; i < cntX; i++) {
        int off = row + xs[i] * 4;
        int b = data[off], g = data[off + 1], r = data[off + 2];
        lum[k++] = (r * 30 + g * 59 + b * 11) / 100;
      }
    }
    int[] sorted = (int[])lum.Clone();
    Array.Sort(sorted);
    int bg = sorted[sorted.Length / 2];

    double[] scores = new double[h];
    double maxScore = 0;
    for (int y = 0; y < h; y++) {
      int baseIdx = y * cntX;
      int c = 0;
      for (int i = 0; i < cntX; i++) {
        int d = lum[baseIdx + i] - bg;
        if (d < 0) d = -d;
        if (d > 26) c++;
      }
      scores[y] = c;
      if (c > maxScore) maxScore = c;
    }
    if (maxScore < 6) return false;

    // 强阈值用于可靠地定位内容带（过滤整行边框线/分隔线），再用低阈值向上下扩展到
    // 字形抗锯齿边缘，得到准确的内容带高度（用于自适应字号缩放）。
    double thr = Math.Max(3.0, cntX * 0.025);
    double lowThr = Math.Max(1.5, cntX * 0.006);
    double minPeak = Math.Max(8.0, cntX * 0.08);
    double bestOffset = 1e12;
    double bestCenter = -1;
    double bestHeight = 0;
    double bestPeak = 0;
    int yHi = h - 1;
    while (yHi >= 0) {
      if (scores[yHi] < thr) { yHi--; continue; }
      int yLo = yHi;
      while (yLo - 1 >= 0 && scores[yLo - 1] >= thr) yLo--;
      double peak = 0;
      for (int yy = yLo; yy <= yHi; yy++) if (scores[yy] > peak) peak = scores[yy];
      if (peak >= minPeak) {
        int eLo = yLo, eHi = yHi;
        while (eLo - 1 >= 0 && scores[eLo - 1] >= lowThr) eLo--;
        while (eHi + 1 < h && scores[eHi + 1] >= lowThr) eHi++;
        double bh = eHi - eLo + 1;
        // 过滤细线（分隔线/边框）和过高的内容块
        if (bh >= 4 && bh <= 70) {
          // 用各行内容像素数加权求中心，偏向文字主体而不是较高的图标外框
          double sumW = 0, sumYS = 0;
          for (int yy = eLo; yy <= eHi; yy++) { sumW += scores[yy]; sumYS += yy * scores[yy]; }
          double center = sumW > 0 ? sumYS / sumW : (eLo + eHi) / 2.0;
          double offset = (h - 1) - center;
          if (offset < bestOffset) {
            bestOffset = offset;
            bestCenter = center;
            bestHeight = bh;
            bestPeak = peak;
          }
        }
      }
      yHi = yLo - 1;
    }
    if (bestCenter < 0) return false;
    bandCenterY = bestCenter;
    bandHeight = bestHeight;
    peakScore = bestPeak;
    return true;
  }
}
'@

# ---------- 配色（浅色 / 深色；深色与原生页脚文字/气泡一致） ----------
$script:Palettes = @{
  light = @{ fg = "#757575"; icon = "#828282"; track = "#E6E6E6"; fill = "#3D3D3D"; warn = "#B26A09"; danger = "#C0392F"; ok = "#2E9E5B"; idle = "#B0B0B0"; bg = "#FFFFFF"; tipBg = "#FFFFFF"; tipBorder = "#D9D9D9"; tipFg = "#333333" }
  dark  = @{ fg = "#B3BAB4"; icon = "#9FA8A1"; track = "#3B423D"; fill = "#D9E0DA"; warn = "#E0A04A"; danger = "#F07167"; ok = "#4CC38A"; idle = "#77817B"; bg = "#171717"; tipBg = "#171717"; tipBorder = "#343935"; tipFg = "#B3BAB4" }
}
$script:Brushes = @{}
function Get-Brush([string]$key, [string]$hex) {
  $id = "$key|$hex"
  if (-not $script:Brushes.ContainsKey($id)) {
    $color = [System.Windows.Media.ColorConverter]::ConvertFromString($hex)
    $brush = [System.Windows.Media.SolidColorBrush]::new($color)
    $brush.Freeze()
    $script:Brushes[$id] = $brush
  }
  return $script:Brushes[$id]
}

# ---------- 构建界面（以 13px 为基准设计，整体缩放由 RootScale 自适应） ----------
$script:TextBlocks = @()
$script:IconPaths = @()
$script:RingTrack = $null
$script:RingFillPath = $null
$script:BgBorder = $null
$script:StatusDot = $null
$script:TextModel = $null
$script:TextTurns = $null
$script:TextTime = $null
$script:TextSpeed = $null
$script:TextIO = $null
$script:TextCache = $null
$script:TextCtx = $null
$script:TextAI = $null
$script:TextCredits = $null
$script:TextErrors = $null
$script:TipBorder = $null
$script:TipText = $null
$script:Segments = @()
$script:Appearance = "dark"
$script:FailCount = 0
$script:HasStats = $false
$script:QoderHwnd = [IntPtr]::Zero
$script:LastQoderSeen = [DateTime]::Now
$script:RowCenterDip = 32.5
$script:FontFactor = 1.0
$script:FitFactor = 1.0
$script:CalibNext = [DateTime]::MinValue
$script:CalibLogs = 0
$script:CalibPending = $null
$script:TitleMatched = $false
$script:LastGeomKey = ""
$script:DisplayedTitle = $null
$script:HoverLogs = 0
$script:TipCtxDetail = ""

function New-IconPath([string]$data, [double]$strokeWidth) {
  $path = [System.Windows.Shapes.Path]::new()
  if ([string]::IsNullOrEmpty($data)) { $path.Data = [System.Windows.Media.Geometry]::Empty }
  else { $path.Data = [System.Windows.Media.Geometry]::Parse($data) }
  $path.StrokeThickness = $strokeWidth
  $path.StrokeStartLineCap = [System.Windows.Media.PenLineCap]::Round
  $path.StrokeEndLineCap = [System.Windows.Media.PenLineCap]::Round
  $path.StrokeLineJoin = [System.Windows.Media.PenLineJoin]::Round
  $script:IconPaths += $path
  return $path
}

function New-Icon([string]$data, [double]$size) {
  $canvas = [System.Windows.Controls.Canvas]::new()
  $canvas.Width = 24
  $canvas.Height = 24
  $path = New-IconPath $data 1.8
  [void]$canvas.Children.Add($path)
  $viewbox = [System.Windows.Controls.Viewbox]::new()
  $viewbox.Width = $size
  $viewbox.Height = $size
  $viewbox.Child = $canvas
  $viewbox.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
  return $viewbox
}

function New-StatText([string]$text) {
  $tb = [System.Windows.Controls.TextBlock]::new()
  $tb.Text = $text
  $tb.FontFamily = [System.Windows.Media.FontFamily]::new("Segoe UI, Microsoft YaHei UI, Microsoft YaHei, PingFang SC")
  $tb.FontSize = 13
  $tb.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
  $script:TextBlocks += $tb
  return $tb
}

$gaugeData = "M12,14 L16,10 M3.34,19 A10,10 0 1 1 20.66,19"
$databaseData = "M3,5 A9,3 0 1 0 21,5 A9,3 0 1 0 3,5 M3,5 L3,19 A9,3 0 0 0 21,19 L21,5 M3,12 A9,3 0 0 0 21,12"
$clockData = "M12,3 A9,9 0 1 1 11.99,3 M12,7 V12 L15.5,14"
$boltData = "M13,2 L5,13 H11 L10,22 L19,10 H13 Z"
$hourglassData = "M6,3 H18 M6,21 H18 M7,3 C7,8 12,9 12,12 C12,15 7,16 7,21 M17,3 C17,8 12,9 12,12 C12,15 17,16 17,21"
$tagData = "M20.59,13.41 L11.41,4.19 A2,2 0 0 0 10,3.6 H4.6 A1,1 0 0 0 3.6,4.6 V10 A2,2 0 0 0 4.19,11.41 L13.41,20.59 A1.5,1.5 0 0 0 15.53,20.59 L20.59,15.53 A1.5,1.5 0 0 0 20.59,13.41 Z M7.6,7.6 h.01"
$alertData = "M12,3 L22,20 H2 Z M12,9 V14 M12,17 h.01"

$root = [System.Windows.Controls.StackPanel]::new()
$root.Orientation = [System.Windows.Controls.Orientation]::Horizontal
$root.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Center
$root.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
$root.Margin = [System.Windows.Thickness]::new(2, 1, 2, 1)
$script:RootScale = [System.Windows.Media.ScaleTransform]::new(1.0, 1.0)
$root.LayoutTransform = $script:RootScale

function New-Segment {
  $seg = [System.Windows.Controls.StackPanel]::new()
  $seg.Orientation = [System.Windows.Controls.Orientation]::Horizontal
  $seg.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
  $seg.Margin = [System.Windows.Thickness]::new(0, 0, 18, 0)
  return $seg
}
function Add-SegIcon($seg, [string]$data) {
  $icon = New-Icon $data 14
  $icon.Margin = [System.Windows.Thickness]::new(0, 0, 5, 0)
  [void]$seg.Children.Add($icon)
}

# 段 1：状态点 + 运行状态 · 模型 · 思考强度
$seg0 = New-Segment
$script:StatusDot = [System.Windows.Shapes.Ellipse]::new()
$script:StatusDot.Width = 8
$script:StatusDot.Height = 8
$script:StatusDot.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
$script:StatusDot.Margin = [System.Windows.Thickness]::new(0, 0, 6, 0)
[void]$seg0.Children.Add($script:StatusDot)
$script:TextModel = New-StatText "—"
[void]$seg0.Children.Add($script:TextModel)
[void]$root.Children.Add($seg0)

# 段 2：仪表盘 + 轮/步
$seg1 = New-Segment
Add-SegIcon $seg1 $gaugeData
$script:TextTurns = New-StatText (T "— 轮 — 步" "— turns — steps")
[void]$seg1.Children.Add($script:TextTurns)
[void]$root.Children.Add($seg1)

# 段 3：时钟 + 模型耗时 / 工具耗时
$seg2 = New-Segment
Add-SegIcon $seg2 $clockData
$script:TextTime = New-StatText (T "模型 — · 工具 —" "LLM — · tools —")
[void]$seg2.Children.Add($script:TextTime)
[void]$root.Children.Add($seg2)

# 段 4：闪电 + tok/s
$seg3 = New-Segment
Add-SegIcon $seg3 $boltData
$script:TextSpeed = New-StatText "— tok/s"
[void]$seg3.Children.Add($script:TextSpeed)
[void]$root.Children.Add($seg3)

# 段 5：数据库 + 输入/输出 token
$seg4 = New-Segment
Add-SegIcon $seg4 $databaseData
$script:TextIO = New-StatText (T "入 — · 出 —" "in — · out —")
[void]$seg4.Children.Add($script:TextIO)
[void]$root.Children.Add($seg4)

# 段 6：缓存命中
$seg5 = New-Segment
$script:TextCache = New-StatText (T "缓存命中 —" "cache hit —")
[void]$seg5.Children.Add($script:TextCache)
[void]$root.Children.Add($seg5)

# 段 7：环形进度 + 上下文占用
$seg6 = New-Segment
$ringGrid = [System.Windows.Controls.Grid]::new()
$ringGrid.Width = 16
$ringGrid.Height = 16
$ringGrid.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
$ringGrid.Margin = [System.Windows.Thickness]::new(0, 0, 5, 0)
$ringCanvas = [System.Windows.Controls.Canvas]::new()
$ringCanvas.Width = 16
$ringCanvas.Height = 16
$script:RingTrack = [System.Windows.Shapes.Ellipse]::new()
$script:RingTrack.Width = 13
$script:RingTrack.Height = 13
$script:RingTrack.StrokeThickness = 2
[System.Windows.Controls.Canvas]::SetLeft($script:RingTrack, 1.5)
[System.Windows.Controls.Canvas]::SetTop($script:RingTrack, 1.5)
[void]$ringCanvas.Children.Add($script:RingTrack)
$script:RingFillPath = New-IconPath "" 2
[void]$ringCanvas.Children.Add($script:RingFillPath)
[void]$ringGrid.Children.Add($ringCanvas)
[void]$seg6.Children.Add($ringGrid)
$script:TextCtx = New-StatText "—"
[void]$seg6.Children.Add($script:TextCtx)
[void]$root.Children.Add($seg6)

# 段 8：沙漏 + AI 用时
$seg7 = New-Segment
Add-SegIcon $seg7 $hourglassData
$script:TextAI = New-StatText (T "AI 用时 —" "AI —")
[void]$seg7.Children.Add($script:TextAI)
[void]$root.Children.Add($seg7)

# 段 9：积分
$seg8 = New-Segment
Add-SegIcon $seg8 $tagData
$script:TextCredits = New-StatText (T "积分 —" "credits —")
[void]$seg8.Children.Add($script:TextCredits)
[void]$root.Children.Add($seg8)

# 段 10：错误数
$seg9 = New-Segment
Add-SegIcon $seg9 $alertData
$script:TextErrors = New-StatText (T "错误 —" "errors —")
[void]$seg9.Children.Add($script:TextErrors)
[void]$root.Children.Add($seg9)
$seg9.Margin = [System.Windows.Thickness]::new(0, 0, 2, 0)

$script:Segments = @($seg0, $seg1, $seg2, $seg3, $seg4, $seg5, $seg6, $seg7, $seg8, $seg9)

$win = [System.Windows.Window]::new()
$win.WindowStyle = [System.Windows.WindowStyle]::None
$win.AllowsTransparency = $true
$win.Background = [System.Windows.Media.Brushes]::Transparent
$win.ShowInTaskbar = $false
$win.ShowActivated = $false
$win.Topmost = $false
$win.ResizeMode = [System.Windows.ResizeMode]::NoResize
$win.SizeToContent = [System.Windows.SizeToContent]::WidthAndHeight
$win.Focusable = $false
$win.IsHitTestVisible = $false
$win.Left = -10000
$win.Top = -10000
# 不透明底色（与主题一致）：底栏比原生页脚控件宽时会盖住下方内容，避免透字。
$script:BgBorder = [System.Windows.Controls.Border]::new()
$script:BgBorder.CornerRadius = [System.Windows.CornerRadius]::new(8)
$script:BgBorder.Padding = [System.Windows.Thickness]::new(10, 1, 10, 1)
$script:BgBorder.Child = $root
$win.Content = $script:BgBorder

# ---------- 悬停说明气泡（与原生页脚一致：深色圆角框 + 细边框；显式尺寸避免定位时被遮挡） ----------
$script:TipBorder = [System.Windows.Controls.Border]::new()
$script:TipBorder.CornerRadius = [System.Windows.CornerRadius]::new(6)
$script:TipBorder.BorderThickness = [System.Windows.Thickness]::new(1)
$script:TipBorder.Padding = [System.Windows.Thickness]::new(9, 5, 9, 6)
$script:TipText = [System.Windows.Controls.TextBlock]::new()
$script:TipText.FontFamily = [System.Windows.Media.FontFamily]::new("Segoe UI, Microsoft YaHei UI, Microsoft YaHei, PingFang SC")
$script:TipText.FontSize = 12
$script:TipText.Text = ""
$script:TipBorder.Child = $script:TipText

$tipWin = [System.Windows.Window]::new()
$tipWin.WindowStyle = [System.Windows.WindowStyle]::None
$tipWin.AllowsTransparency = $true
$tipWin.Background = [System.Windows.Media.Brushes]::Transparent
$tipWin.ShowInTaskbar = $false
$tipWin.ShowActivated = $false
$tipWin.Topmost = $false
$tipWin.ResizeMode = [System.Windows.ResizeMode]::NoResize
$tipWin.SizeToContent = [System.Windows.SizeToContent]::Manual
$tipWin.Width = 10
$tipWin.Height = 10
$tipWin.Focusable = $false
$tipWin.IsHitTestVisible = $false
$tipWin.Left = -10000
$tipWin.Top = -10000
$tipWin.Content = $script:TipBorder

$script:OverlayHwnd = [IntPtr]::Zero
$script:TooltipHwnd = [IntPtr]::Zero
$script:Visible = $false
$script:TipShown = $false
$script:HoverSeg = 0
$script:HoverX0 = 0
$script:HoverX1 = 0

function Show-Overlay {
  if (-not $script:Visible) {
    $win.Visibility = [System.Windows.Visibility]::Visible
    $script:Visible = $true
    Write-Dbg "show overlay"
  }
}
function Hide-Overlay {
  if ($script:Visible) {
    $win.Visibility = [System.Windows.Visibility]::Hidden
    $script:Visible = $false
    Write-Dbg "hide overlay"
  }
  Hide-Tooltip
}
function Show-Tooltip {
  if (-not $script:TipShown -and $script:TooltipHwnd -ne [IntPtr]::Zero) {
    $tipWin.Visibility = [System.Windows.Visibility]::Visible
    $script:TipShown = $true
    Write-Dbg "tooltip shown seg=$($script:HoverSeg)"
  }
}
function Hide-Tooltip {
  if ($script:TipShown) {
    $tipWin.Visibility = [System.Windows.Visibility]::Hidden
    $script:TipShown = $false
  }
  $script:HoverSeg = 0
}

# ---------- 主题 ----------
function Apply-Appearance([string]$appearance, [double]$pct) {
  if ($appearance -ne "light" -and $appearance -ne "dark") { $appearance = "dark" }
  $script:Appearance = $appearance
  $p = $script:Palettes[$appearance]
  $fg = Get-Brush "fg" $p.fg
  $icon = Get-Brush "icon" $p.icon
  $script:BgBorder.Background = Get-Brush "bg" $p.bg
  foreach ($tb in $script:TextBlocks) { $tb.Foreground = $fg }
  foreach ($path in $script:IconPaths) { $path.Stroke = $icon }
  $script:RingTrack.Stroke = Get-Brush "track" $p.track
  if ($pct -ge 0.95) { $script:RingFillPath.Stroke = Get-Brush "danger" $p.danger }
  elseif ($pct -ge 0.8) { $script:RingFillPath.Stroke = Get-Brush "warn" $p.warn }
  else { $script:RingFillPath.Stroke = Get-Brush "fill" $p.fill }
  $script:TipBorder.Background = Get-Brush "tipBg" $p.tipBg
  $script:TipBorder.BorderBrush = Get-Brush "tipBorder" $p.tipBorder
  $script:TipText.Foreground = Get-Brush "tipFg" $p.tipFg
}

function Get-ArcGeometry([double]$pct) {
  if ($pct -le 0.004) { return [System.Windows.Media.Geometry]::Empty }
  $r = 6.5
  $cx = 8.0
  $cy = 8.0
  $top = [System.Windows.Point]::new($cx, $cy - $r)
  $bottom = [System.Windows.Point]::new($cx, $cy + $r)
  $size = [System.Windows.Size]::new($r, $r)
  $geo = [System.Windows.Media.PathGeometry]::new()
  $fig = [System.Windows.Media.PathFigure]::new()
  $fig.StartPoint = $top
  if ($pct -ge 0.999) {
    $arc1 = [System.Windows.Media.ArcSegment]::new($bottom, $size, 0, $false, [System.Windows.Media.SweepDirection]::Clockwise, $true)
    $arc2 = [System.Windows.Media.ArcSegment]::new($top, $size, 0, $false, [System.Windows.Media.SweepDirection]::Clockwise, $true)
    [void]$fig.Segments.Add($arc1)
    [void]$fig.Segments.Add($arc2)
  } else {
    $theta = $pct * 2.0 * [Math]::PI
    $end = [System.Windows.Point]::new($cx + $r * [Math]::Sin($theta), $cy - $r * [Math]::Cos($theta))
    $arc = [System.Windows.Media.ArcSegment]::new($end, $size, 0, ($theta -gt [Math]::PI), [System.Windows.Media.SweepDirection]::Clockwise, $true)
    [void]$fig.Segments.Add($arc)
  }
  [void]$geo.Figures.Add($fig)
  return $geo
}

function Format-Tokens([double]$n) {
  $inv = [System.Globalization.CultureInfo]::InvariantCulture
  if ($n -ge 1e9) { return ($n / 1e9).ToString("0.0", $inv) + "B" }
  if ($n -ge 1e6) { return ($n / 1e6).ToString("0.0", $inv) + "M" }
  if ($n -ge 1e5) { return [Math]::Round($n / 1e3).ToString($inv) + "K" }
  if ($n -ge 1e3) { return ($n / 1e3).ToString("0.0", $inv) + "K" }
  return [Math]::Round($n).ToString($inv)
}
function Clamp01([double]$v) {
  if ($v -lt 0) { return 0.0 }
  if ($v -gt 1) { return 1.0 }
  return $v
}

function Format-Dur([double]$ms) {
  if ($ms -lt 0 -or [double]::IsNaN($ms)) { return "—" }
  $s = [Math]::Floor($ms / 1000)
  if ($s -lt 60) { return "${s}s" }
  $m = [Math]::Floor($s / 60)
  $rs = $s % 60
  if ($m -lt 60) { return ("{0}m{1:00}s" -f $m, $rs) }
  $h = [Math]::Floor($m / 60)
  $rm = $m % 60
  return ("{0}h{1:00}m" -f $h, $rm)
}
function Num-OrZero($v) {
  if ($null -eq $v) { return 0.0 }
  try { return [double]$v } catch { return 0.0 }
}

function Apply-Stats($stats) {
  if ($stats.language -eq "en") { $script:Lang = "en" } elseif ($stats.language -eq "zh") { $script:Lang = "zh" }
  $inv = [System.Globalization.CultureInfo]::InvariantCulture
  $turns = [Math]::Max(0, [Math]::Round((Num-OrZero $stats.turns)))
  $steps = [Math]::Max(0, [Math]::Round((Num-OrZero $stats.steps)))
  $speed = if ((Num-OrZero $stats.tokPerSec) -gt 0) { [Math]::Round((Num-OrZero $stats.tokPerSec)).ToString($inv) } else { "—" }
  if ($steps -gt 0) { $cache = ([Math]::Round((Clamp01 (Num-OrZero $stats.cacheHit)) * 100)).ToString($inv) + "%" } else { $cache = "—" }
  $ctxPct = $null
  if ($stats.contextPercent -ne $null) { $ctxPct = Clamp01 (Num-OrZero $stats.contextPercent) }
  $ctx = if ($ctxPct -ne $null) { ([Math]::Round($ctxPct * 100)).ToString($inv) + "%" } else { "—" }
  $compactions = [Math]::Max(0, [Math]::Round((Num-OrZero $stats.compactionCount)))
  if ($stats.contextWindow -ne $null -and (Num-OrZero $stats.contextWindow) -gt 0) {
    $ctxParts = (Format-Tokens (Num-OrZero $stats.contextTokens)) + " / " + (Format-Tokens (Num-OrZero $stats.contextWindow)) + " tokens"
    $script:TipCtxDetail = if ($script:Lang -eq "en") { ": approx. " + $ctxParts + ", compacted $compactions times" } else { "：约 " + $ctxParts + "，已压缩 $compactions 次" }
  } else {
    $script:TipCtxDetail = ""
  }
  $running = [bool]$stats.running
  $statusTxt = if ($running) { T "运行中" "running" } else { T "空闲" "idle" }
  $modelName = if ($stats.modelDisplay) { [string]$stats.modelDisplay } elseif ($stats.model) { [string]$stats.model } else { "—" }
  $effort = if ($stats.reasoningEffort) { [string]$stats.reasoningEffort } else { "" }
  $modelTxt = if ($effort) { "$modelName · $effort" } else { $modelName }
  $llmDur = Format-Dur (Num-OrZero $stats.genMs)
  $toolDur = Format-Dur (Num-OrZero $stats.toolMs)
  $inTok = Format-Tokens (Num-OrZero $stats.inputTokens)
  $outTok = Format-Tokens (Num-OrZero $stats.outputTokens)
  $aiDur = Format-Dur (Num-OrZero $stats.aiRunMs)
  $creditsVal = Num-OrZero $stats.credits
  $creditsTxt = if ($creditsVal -gt 0) { $creditsVal.ToString("0.##", $inv) } else { "—" }
  $errCount = [Math]::Max(0, [Math]::Round((Num-OrZero $stats.errorCount)))

  if ($script:Lang -eq "en") {
    $script:TextModel.Text = "$statusTxt · $modelTxt"
    $script:TextTurns.Text = "$turns turns $steps steps"
    $script:TextTime.Text = "LLM $llmDur · tools $toolDur"
    $script:TextSpeed.Text = "$speed tok/s"
    $script:TextIO.Text = "in $inTok · out $outTok"
    $script:TextCache.Text = "cache hit $cache"
    $script:TextAI.Text = "AI $aiDur"
    $script:TextCredits.Text = "credits $creditsTxt"
    $script:TextErrors.Text = "errors $errCount"
  } else {
    $script:TextModel.Text = "$statusTxt · $modelTxt"
    $script:TextTurns.Text = "$turns 轮 $steps 步"
    $script:TextTime.Text = "模型 $llmDur · 工具 $toolDur"
    $script:TextSpeed.Text = "$speed tok/s"
    $script:TextIO.Text = "入 $inTok · 出 $outTok"
    $script:TextCache.Text = "缓存命中 $cache"
    $script:TextAI.Text = "AI 用时 $aiDur"
    $script:TextCredits.Text = "积分 $creditsTxt"
    $script:TextErrors.Text = "错误 $errCount"
  }
  $script:TextCtx.Text = $ctx
  $pctValue = 0.0
  if ($ctxPct -ne $null) { $pctValue = [double]$ctxPct }
  $script:RingFillPath.Data = Get-ArcGeometry $pctValue
  Apply-Appearance ([string]$stats.appearance) $pctValue
  $pal = $script:Palettes[$script:Appearance]
  if ($running) { $script:StatusDot.Fill = Get-Brush "ok" $pal.ok } else { $script:StatusDot.Fill = Get-Brush "idle" $pal.idle }
  if ($errCount -gt 0) { $script:TextErrors.Foreground = Get-Brush "err" $pal.danger } else { $script:TextErrors.Foreground = Get-Brush "fg" $pal.fg }
  $script:HasStats = $true
}

function Get-SegmentTip([int]$seg) {
  switch ($seg) {
    1 {
      return T "运行状态（来自 Qoder 活动轮次）与当前模型、思考强度" "Running state (from Qoder active turns), current model and reasoning effort"
    }
    2 {
      return T "本会话的对话轮数（用户提问）与模型请求步数" "Conversation turns (user prompts) and model request steps for this session"
    }
    3 {
      return T "模型各步响应耗时合计（本地估算）与工具调用耗时合计（tool_use 到 tool_result 时间戳）" "Total model response time (local estimate) and total tool call time (tool_use to tool_result timestamps)"
    }
    4 {
      return T "输出速度：输出 token 本地估算 ÷ 各步响应耗时之和" "Output speed: locally estimated output tokens ÷ summed per-step response time"
    }
    5 {
      return T "累计输入 / 输出 token（完成轮次取应用数据库真实值折算，进行中为本地估算）" "Total input / output tokens (completed turns from the app database, current turn estimated locally)"
    }
    6 {
      return T "缓存命中率（本地估算；转录带真实 usage 时用 cache_read_input_tokens）" "Cache hit rate (local estimate; uses cache_read_input_tokens when real usage is present)"
    }
    7 { return (T "上下文占用" "Context usage") + $script:TipCtxDetail }
    8 {
      return T "各轮 AI 运行用时合计（用户提问到本轮最后一次回复；进行中轮次计到当前）" "Total AI run time over turns (prompt to last reply; running turn counted up to now)"
    }
    9 {
      return T "本会话各步 credits 合计（来自转录中的真实 usage）" "Sum of per-step credits in this session (from real usage in the transcript)"
    }
    10 {
      return T "工具结果标记为错误的次数（is_error）" "Number of tool results flagged as errors (is_error)"
    }
  }
  return ""
}

function Get-DisplayedSessionTitle {
  if (-not $script:UiaEnabled -or $script:QoderHwnd -eq [IntPtr]::Zero) { return $null }
  try {
    $root = [System.Windows.Automation.AutomationElement]::FromHandle($script:QoderHwnd)
    if ($null -eq $root) { return $null }
    $qr = [QtsNative+RECT]::new()
    if (-not [QtsNative]::GetWindowRect($script:QoderHwnd, [ref]$qr)) { return $null }
    $dpi = [QtsNative]::GetDpiForWindow($script:QoderHwnd)
    if ($dpi -eq 0) { $dpi = 96 }
    $scale = [double]$dpi / 96.0
    $topLimit = $qr.Top + [int](24 * $scale)
    $bottomLimit = $qr.Top + [int](124 * $scale)
    $cond = New-Object System.Windows.Automation.PropertyCondition([System.Windows.Automation.AutomationElement]::ControlTypeProperty, [System.Windows.Automation.ControlType]::Text)
    $els = $root.FindAll([System.Windows.Automation.TreeScope]::Descendants, $cond)
    $fallback = $null
    foreach ($e in $els) {
      try {
        $r = $e.Current.BoundingRectangle
        if ($r.Height -le 0 -or $r.Width -le 0) { continue }
        if ($r.Y -lt $topLimit -or $r.Y -gt $bottomLimit) { continue }
        $name = $e.Current.Name
        if ([string]::IsNullOrWhiteSpace($name)) { continue }
        $name = $name.Trim()
        $cls = [string]$e.Current.ClassName
        # 聊天页头部的会话标题使用 truncate 样式；优先它，其次取标题带内第一个短文本
        if ($cls -like '*truncate*') { return $name }
        if ($fallback -eq $null -and $name.Length -le 120) { $fallback = $name }
      } catch { }
    }
    return $fallback
  } catch {
    return $null
  }
}

function Refresh-Stats {
  try {
    $title = $null
    try { $title = Get-DisplayedSessionTitle } catch { $title = $null }
    if ($title -ne $script:DisplayedTitle) {
      $script:DisplayedTitle = $title
      Write-Dbg ("displayed session title=" + $(if ($title) { $title } else { "<none>" }))
    }
    $url = $script:StatsUrl
    if ($title) { $url = $script:StatsUrl + "?title=" + [System.Uri]::EscapeDataString($title) }
    $wc = [System.Net.WebClient]::new()
    $wc.Proxy = $null
    $wc.Encoding = [System.Text.Encoding]::UTF8
    $json = $wc.DownloadString($url) | ConvertFrom-Json
    $wc.Dispose()
    $serverTitle = if ($json.title) { ([string]$json.title).Trim() } else { "" }
    $script:TitleMatched = [bool]($title -and $serverTitle -and $title.Trim() -eq $serverTitle)
    $script:FailCount = 0
    Apply-Stats $json
    Update-Position
  } catch {
    $script:FailCount++
    if ($script:FailCount -eq 1 -or $script:FailCount -eq 3) { Write-Dbg "refresh failed ($($script:FailCount)): $($_.Exception.Message)" }
    if ($script:FailCount -ge 2) { Hide-Overlay }
    if ($script:FailCount -ge 3) { Stop-Overlay }
  }
}

# 截取主窗口底部条带（排除叠加窗自身区域），检测原生页脚行的中心与高度。
# 成功返回 @{ RowCenterDip = ...; FontFactor = ... }，失败返回 $null。
function Get-FooterCalibration {
  $qr = [QtsNative+RECT]::new()
  $or = [QtsNative+RECT]::new()
  if (-not [QtsNative]::GetWindowRect($script:QoderHwnd, [ref]$qr)) { return $null }
  if (-not [QtsNative]::GetWindowRect($script:OverlayHwnd, [ref]$or)) { return $null }
  $qW = $qr.Right - $qr.Left
  $qH = $qr.Bottom - $qr.Top
  if ($qW -le 0 -or $qH -le 0) { return $null }
  $dpi = [QtsNative]::GetDpiForWindow($script:QoderHwnd)
  if ($dpi -eq 0) { $dpi = 96 }
  $scale = [double]$dpi / 96.0

  $stripBottomDip = 8.0
  $stripHeightDip = 84.0
  $y0 = $qr.Bottom - [int](($stripBottomDip + $stripHeightDip) * $scale)
  $y1 = $qr.Bottom - [int]($stripBottomDip * $scale)
  $x0 = [Math]::Max($qr.Left + 4, $or.Left - [int](520 * $scale))
  $x1 = [Math]::Min($qr.Right - 4, $or.Right + [int](520 * $scale))
  $w = $x1 - $x0
  $h = $y1 - $y0
  if ($w -lt [int](140 * $scale) -or $h -lt [int](24 * $scale)) { return $null }

  $bmp = $null
  try {
    $bmp = [System.Drawing.Bitmap]::new($w, $h, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    try { $g.CopyFromScreen($x0, $y0, 0, 0, [System.Drawing.Size]::new($w, $h)) } finally { $g.Dispose() }
    $rect = [System.Drawing.Rectangle]::new(0, 0, $w, $h)
    $bits = $bmp.LockBits($rect, [System.Drawing.Imaging.ImageLockMode]::ReadOnly, [System.Drawing.Imaging.PixelFormat]::Format32bppArgb)
    try {
      $stride = $bits.Stride
      $bytes = [byte[]]::new($stride * $h)
      [System.Runtime.InteropServices.Marshal]::Copy($bits.Scan0, $bytes, 0, $bytes.Length)
    } finally {
      $bmp.UnlockBits($bits)
    }
  } catch {
    return $null
  } finally {
    if ($bmp -ne $null) { $bmp.Dispose() }
  }

  $ex0 = ($or.Left - [int](10 * $scale)) - $x0
  $ex1 = ($or.Right + [int](10 * $scale)) - $x0
  $centerY = 0.0
  $bandHeight = 0.0
  $peak = 0.0
  $ok = [QtsCalib]::Analyze($bytes, $w, $h, $stride, 3, $ex0, $ex1, [ref]$centerY, [ref]$bandHeight, [ref]$peak)
  if (-not $ok) { return $null }

  $centerOffsetPx = ($stripBottomDip + $stripHeightDip) * $scale - $centerY
  $centerDip = $centerOffsetPx / $scale
  $heightDip = $bandHeight / $scale
  # 聊天页脚行的合理范围（排除设置页等非聊天页面的底部内容块）
  if ($centerDip -lt 20 -or $centerDip -gt 46) { return $null }
  if ($heightDip -lt 9 -or $heightDip -gt 19.5) { return $null }
  # 量化高度，避免 1px 抖动引起缩放反复变化；基准 13 DIP 文字带高约 12.8 DIP
  $quantized = [Math]::Round($heightDip * 2.0) / 2.0
  $factor = $quantized / 13.0
  if ($factor -lt 0.78) { $factor = 0.78 }
  if ($factor -gt 1.5) { $factor = 1.5 }
  return @{ RowCenterDip = $centerDip; FontFactor = $factor; BandDip = $heightDip; Peak = $peak }
}

function Apply-Calibration($cal) {
  $changed = $false
  if ([Math]::Abs($cal.RowCenterDip - $script:RowCenterDip) -gt 0.3) {
    $script:RowCenterDip = $cal.RowCenterDip
    $changed = $true
  }
  if ([Math]::Abs($cal.FontFactor - $script:FontFactor) -gt 0.04) {
    $script:FontFactor = $cal.FontFactor
    $script:RootScale.ScaleX = $cal.FontFactor * $script:FitFactor
    $script:RootScale.ScaleY = $cal.FontFactor * $script:FitFactor
    $changed = $true
  }
  if ($changed) {
    Write-Dbg ("calibrated: rowCenterDip={0:0.0} bandDip={1:0.0} fontFactor={2:0.00}" -f $script:RowCenterDip, $cal.BandDip, $script:FontFactor)
  }
}

function Update-Position {
  if ($script:QoderHwnd -eq [IntPtr]::Zero -or -not [QtsNative]::IsWindow($script:QoderHwnd)) {
    $newHwnd = [QtsNative]::FindQoderWindow()
    if ($newHwnd -ne [IntPtr]::Zero -and $newHwnd -ne $script:QoderHwnd) {
      $script:QoderHwnd = $newHwnd
      try {
        $helper = [System.Windows.Interop.WindowInteropHelper]::new($win)
        $helper.Owner = $newHwnd
        Write-Dbg "qoder window found hwnd=$newHwnd owner attached"
      } catch {
        Write-Dbg "owner attach failed: $($_.Exception.Message)"
      }
      $script:CalibNext = [DateTime]::MinValue
    }
  }
  if ($script:QoderHwnd -eq [IntPtr]::Zero) {
    Hide-Overlay
    if (([DateTime]::Now - $script:LastQoderSeen).TotalSeconds -gt 15) { Stop-Overlay }
    return
  }
  if ([QtsNative]::IsIconic($script:QoderHwnd) -or -not [QtsNative]::IsWindowVisible($script:QoderHwnd)) {
    Hide-Overlay
    return
  }
  $script:LastQoderSeen = [DateTime]::Now
  if ($script:FailCount -ge 2) { return }
  if ($script:OverlayHwnd -eq [IntPtr]::Zero) { return }
  $qr = [QtsNative+RECT]::new()
  $or = [QtsNative+RECT]::new()
  if (-not [QtsNative]::GetWindowRect($script:QoderHwnd, [ref]$qr)) { return }
  if (-not [QtsNative]::GetWindowRect($script:OverlayHwnd, [ref]$or)) { return }
  $qW = $qr.Right - $qr.Left
  $qH = $qr.Bottom - $qr.Top
  $oW = $or.Right - $or.Left
  $oH = $or.Bottom - $or.Top
  if ($qW -le 0 -or $qH -le 0 -or $oW -le 0 -or $oH -le 0) { return }
  $dpi = [QtsNative]::GetDpiForWindow($script:QoderHwnd)
  if ($dpi -eq 0) { $dpi = 96 }
  $scale = [double]$dpi / 96.0

  $geomKey = "$($qr.Left),$($qr.Top),$($qr.Right),$($qr.Bottom),$dpi"
  if ($geomKey -ne $script:LastGeomKey) {
    $script:LastGeomKey = $geomKey
    $script:CalibNext = [DateTime]::MinValue
  }

  # 自适应缩放：叠加条宽于主窗口可用宽度时等比缩小，低至 0.6 倍仍放不下才隐藏。
  $avail = $qW - [int](16 * $scale)
  $baseW = $oW / [Math]::Max(0.1, $script:FitFactor)
  $fit = if ($baseW -gt 0) { [Math]::Min(1.0, $avail / $baseW) } else { 1.0 }
  if ($fit -lt 0.6) { Hide-Overlay; return }
  if ([Math]::Abs($fit - $script:FitFactor) -gt 0.01) {
    $script:FitFactor = $fit
    $script:RootScale.ScaleX = $script:FontFactor * $fit
    $script:RootScale.ScaleY = $script:FontFactor * $fit
  }
  $x = $qr.Left + [int](($qW - $oW) / 2)
  $y = $qr.Bottom - [int]($script:RowCenterDip * $scale) - [int]($oH / 2)
  $flags = 0x0001 -bor 0x0004 -bor 0x0010  # SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE
  [void][QtsNative]::SetWindowPos($script:OverlayHwnd, [IntPtr]::Zero, $x, $y, 0, 0, $flags)

  # 仅当当前视图的页头标题匹配到本地会话时才显示（初始主界面无标题、设置页标题不匹配，均隐藏）
  if ($script:HasStats -and $script:FailCount -lt 2 -and $script:TitleMatched) {
    Show-Overlay
    # 主窗口在前台且气泡未显示时校准行位置与缩放
    if ([DateTime]::Now -ge $script:CalibNext -and -not $script:TipShown -and [QtsNative]::GetForegroundWindow() -eq $script:QoderHwnd) {
      $cal = $null
      try { $cal = Get-FooterCalibration } catch {
        $cal = $null
        if ($script:CalibLogs -lt 6) { $script:CalibLogs++; Write-Dbg "calib error: $($_.Exception.Message)" }
      }
      if ($cal -ne $null) {
        if ($script:CalibLogs -lt 3) {
          $script:CalibLogs++
          Write-Dbg ("calib detected: rowCenterDip={0:0.0} bandDip={1:0.0} fontFactor={2:0.00} peak={3:0}" -f $cal.RowCenterDip, $cal.BandDip, $cal.FontFactor, $cal.Peak)
        }
        $nearCurrent = ([Math]::Abs($cal.RowCenterDip - $script:RowCenterDip) -le 0.3) -and ([Math]::Abs($cal.FontFactor - $script:FontFactor) -le 0.04)
        if ($nearCurrent) {
          $script:CalibPending = $null
          $script:CalibNext = [DateTime]::Now.AddSeconds(15)
        } elseif ($script:CalibPending -ne $null -and [Math]::Abs($cal.RowCenterDip - $script:CalibPending.RowCenterDip) -le 1.5 -and [Math]::Abs($cal.FontFactor - $script:CalibPending.FontFactor) -le 0.01) {
          # 连续两次测量一致才应用，过滤页面切换/弹层等瞬时干扰
          Apply-Calibration $cal
          $script:CalibPending = $null
          $script:CalibNext = [DateTime]::Now.AddSeconds(15)
        } else {
          $script:CalibPending = $cal
          $script:CalibNext = [DateTime]::Now.AddMilliseconds(1500)
        }
      } else {
        $script:CalibPending = $null
        $script:CalibNext = [DateTime]::Now.AddSeconds(4)
      }
    }
  } else {
    Hide-Overlay
  }
}

function Update-Hover {
  try {
    if (-not $script:Visible -or $script:OverlayHwnd -eq [IntPtr]::Zero -or $script:TooltipHwnd -eq [IntPtr]::Zero) {
      Hide-Tooltip
      return
    }
    if ($script:QoderHwnd -eq [IntPtr]::Zero -or [QtsNative]::GetForegroundWindow() -ne $script:QoderHwnd) {
      Hide-Tooltip
      return
    }
    $pt = [QtsNative+POINT]::new()
    if (-not [QtsNative]::GetCursorPos([ref]$pt)) { Hide-Tooltip; return }
    $or = [QtsNative+RECT]::new()
    if (-not [QtsNative]::GetWindowRect($script:OverlayHwnd, [ref]$or)) { Hide-Tooltip; return }
    if ($pt.X -lt $or.Left -or $pt.X -gt $or.Right -or $pt.Y -lt $or.Top -or $pt.Y -gt $or.Bottom) { Hide-Tooltip; return }

    $seg = 0
    for ($i = 0; $i -lt $script:Segments.Count; $i++) {
      $el = $script:Segments[$i]
      try {
        $p0 = $el.PointToScreen([System.Windows.Point]::new(0, 0))
        $p1 = $el.PointToScreen([System.Windows.Point]::new($el.ActualWidth, $el.ActualHeight))
        $sx0 = [int]$p0.X - 2
        $sx1 = [int]$p1.X + 2
        $sy0 = [int]$p0.Y
        $sy1 = [int]$p1.Y
        if ($pt.X -ge $sx0 -and $pt.X -le $sx1 -and $pt.Y -ge $sy0 -and $pt.Y -le $sy1) {
          $seg = $i + 1
          $script:HoverX0 = $sx0
          $script:HoverX1 = $sx1
          break
        }
      } catch { }
    }
    if ($seg -eq 0) { Hide-Tooltip; return }
    if ($seg -ne $script:HoverSeg -or -not $script:TipShown) {
      if ($seg -ne $script:HoverSeg) {
        $script:HoverSeg = $seg
        $script:TipText.Text = Get-SegmentTip $seg
      }
      # 立即弹出：显式计算气泡尺寸后再定位，确保完整显示在分段上方而不遮挡状态条
      $script:TipBorder.Measure([System.Windows.Size]::new([double]::PositiveInfinity, [double]::PositiveInfinity))
      $desired = $script:TipBorder.DesiredSize
      $dw = [Math]::Ceiling($desired.Width)
      $dh = [Math]::Ceiling($desired.Height)
      $tipWin.Width = $dw
      $tipWin.Height = $dh
      $tipWin.UpdateLayout()
      $dpi = [QtsNative]::GetDpiForWindow($script:QoderHwnd)
      if ($dpi -eq 0) { $dpi = 96 }
      $scale = [double]$dpi / 96.0
      $tW = [int][Math]::Ceiling($dw * $scale)
      $tH = [int][Math]::Ceiling($dh * $scale)
      $qr = [QtsNative+RECT]::new()
      if (-not [QtsNative]::GetWindowRect($script:QoderHwnd, [ref]$qr)) { return }
      $centerX = [int](($script:HoverX0 + $script:HoverX1) / 2)
      $tx = $centerX - [int]($tW / 2)
      if ($tx -lt $qr.Left + 8) { $tx = $qr.Left + 8 }
      if ($tx + $tW -gt $qr.Right - 8) { $tx = $qr.Right - 8 - $tW }
      $ty = $or.Top - $tH - [int](8 * $scale)
      if ($ty -lt $qr.Top + 4) { $ty = $or.Bottom + [int](6 * $scale) }
      $flags = 0x0001 -bor 0x0004 -bor 0x0010
      [void][QtsNative]::SetWindowPos($script:TooltipHwnd, [IntPtr]::Zero, $tx, $ty, 0, 0, $flags)
      Show-Tooltip
    }
  } catch {
    if ($script:HoverLogs -lt 5) { $script:HoverLogs++; Write-Dbg "hover error: $($_.Exception.Message)" }
  }
}

$script:TrackTimer = [System.Windows.Threading.DispatcherTimer]::new()
$script:StatsTimer = [System.Windows.Threading.DispatcherTimer]::new()
$script:HoverTimer = [System.Windows.Threading.DispatcherTimer]::new()
function Stop-Timers {
  $script:TrackTimer.Stop()
  $script:StatsTimer.Stop()
  $script:HoverTimer.Stop()
}
function Stop-Overlay {
  Stop-Timers
  try { $tipWin.Close() } catch { }
  try { $win.Close() } catch { }
  try { [System.Windows.Threading.Dispatcher]::CurrentDispatcher.InvokeShutdown() } catch { }
}

$win.Add_SourceInitialized({
  try {
    $helper = [System.Windows.Interop.WindowInteropHelper]::new($win)
    $script:OverlayHwnd = $helper.Handle
    Write-Dbg "source initialized overlayHwnd=$($script:OverlayHwnd)"
    $ex = [QtsNative]::GetWindowLongPtr($script:OverlayHwnd, -20).ToInt64()
    $ex = $ex -bor 0x00000020 -bor 0x00000080 -bor 0x08000000  # WS_EX_TRANSPARENT | WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE
    [void][QtsNative]::SetWindowLongPtr($script:OverlayHwnd, -20, [IntPtr]$ex)

    $script:QoderHwnd = [QtsNative]::FindQoderWindow()
    Write-Dbg "initial qoder hwnd=$($script:QoderHwnd)"
    if ($script:QoderHwnd -ne [IntPtr]::Zero) { $helper.Owner = $script:QoderHwnd }
    Apply-Appearance "dark" 0.0

    $script:TrackTimer.Interval = [TimeSpan]::FromMilliseconds(200)
    $script:TrackTimer.Add_Tick({ Update-Position })
    $script:TrackTimer.Start()

    $script:StatsTimer.Interval = [TimeSpan]::FromMilliseconds(5000)
    $script:StatsTimer.Add_Tick({ Refresh-Stats })
    $script:StatsTimer.Start()

    $script:HoverTimer.Interval = [TimeSpan]::FromMilliseconds(50)
    $script:HoverTimer.Add_Tick({ Update-Hover })
    $script:HoverTimer.Start()
    Write-Dbg "timers started"
  } catch {
    Write-Dbg "source initialized failed: $($_.Exception.Message)"
    try { Microsoft.PowerShell.Utility\Write-Error $_ } catch { }
  }
})

$tipWin.Add_SourceInitialized({
  try {
    $tipHelper = [System.Windows.Interop.WindowInteropHelper]::new($tipWin)
    $script:TooltipHwnd = $tipHelper.Handle
    $ex = [QtsNative]::GetWindowLongPtr($script:TooltipHwnd, -20).ToInt64()
    $ex = $ex -bor 0x00000020 -bor 0x00000080 -bor 0x08000000
    [void][QtsNative]::SetWindowLongPtr($script:TooltipHwnd, -20, [IntPtr]$ex)
    if ($script:OverlayHwnd -ne [IntPtr]::Zero) { $tipHelper.Owner = $script:OverlayHwnd }
  } catch {
    Write-Dbg "tooltip init failed: $($_.Exception.Message)"
  }
})

$win.Add_Closed({
  Stop-Timers
  try { [void]$mutex.ReleaseMutex() } catch { }
})

$win.Show()
$win.Visibility = [System.Windows.Visibility]::Hidden
$script:Visible = $false
$tipWin.Show()
$tipWin.Visibility = [System.Windows.Visibility]::Hidden
$script:TipShown = $false
Refresh-Stats
Update-Position

[System.Windows.Threading.Dispatcher]::Run()
