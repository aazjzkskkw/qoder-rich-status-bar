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
$script:ConfigUrl = ($StatsUrl -replace '/stats.*$', '') + '/config'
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
# UI Automation（读取页头会话标题 / off 模式锚点）已移到后台线程 QtsBg 里执行，
# 界面线程不再同步调用 UIA 或等待 HTTP。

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

# 后台工作线程（QtsBg）：把耗时的 UI Automation 查询（页头会话标题、off 模式锚点）和
# HTTP 取数都放到界面线程之外；界面线程的定时器只读最新快照，不再同步等网络或 UIA。
Add-Type -ReferencedAssemblies 'System.dll','System.Core.dll','UIAutomationClient','UIAutomationTypes','WindowsBase' -TypeDefinition @'
using System;
using System.Diagnostics;
using System.IO;
using System.Net;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;
using System.Windows.Automation;

public static class QtsBg {
  [StructLayout(LayoutKind.Sequential)] struct RECT { public int Left, Top, Right, Bottom; }
  [DllImport("user32.dll")] static extern bool GetWindowRect(IntPtr hWnd, out RECT r);
  [DllImport("user32.dll")] static extern uint GetDpiForWindow(IntPtr hWnd);
  [DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr hWnd);
  [DllImport("user32.dll")] static extern bool IsIconic(IntPtr hWnd);
  [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
  [StructLayout(LayoutKind.Sequential)] struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }
  [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);

  static bool RecentInput(int ms) {
    try {
      LASTINPUTINFO lii = new LASTINPUTINFO();
      lii.cbSize = (uint)Marshal.SizeOf(typeof(LASTINPUTINFO));
      if (!GetLastInputInfo(ref lii)) return true;
      uint idle = unchecked((uint)Environment.TickCount - lii.dwTime);
      return idle < (uint)ms;
    } catch { return true; }
  }

  static readonly object Gate = new object();
  static Thread Worker;

  public static volatile IntPtr Hwnd = IntPtr.Zero;
  public static volatile int Port = 47831;
  public static volatile string BaseUrl = "";
  public static volatile bool AnchorNeeded = false;
  public static int TitleIntervalMs = 1500;
  public static int TitleIdleIntervalMs = 4000;
  public static int StatsIntervalMs = 5000;

  static string _title = null;
  static int[] _anchor = null;
  static string _statsBody = null;
  static string _statsTitle = null;
  static int _statsState = 0;
  static string _statsError = null;
  static long _statsAttempt = 0;
  static long _statsStamp = DateTime.UtcNow.Ticks;

  static bool _extValid = false;
  static int _extLeft = 0;
  static int _extRight = 0;
  static long _extentLast = -1000000;
  public static int ExtentIntervalMs = 15000;

  public static void Start() {
    if (Worker != null) return;
    Worker = new Thread(Loop);
    Worker.IsBackground = true;
    Worker.Name = "QtsBgWorker";
    Worker.Start();
  }

  static void Loop() {
    Stopwatch sw = Stopwatch.StartNew();
    long lastTitle = -1000000;
    long lastStats = -1000000;
    bool wasFg = false;
    while (true) {
      try {
        long now = sw.ElapsedMilliseconds;
        IntPtr h = Hwnd;
        if (h != IntPtr.Zero) {
          bool fg = GetForegroundWindow() == h;
          if (fg && !wasFg) { lastTitle = -1000000; lastStats = -1000000; _extentLast = -1000000; }
          wasFg = fg;
          long titleEvery = RecentInput(2500) ? TitleIntervalMs : TitleIdleIntervalMs;
          if (now - lastTitle >= titleEvery) {
            lastTitle = now;
            if (PollUi(h)) {
              FetchStats();
              lastStats = sw.ElapsedMilliseconds;
            }
          }
          if (now - lastStats >= StatsIntervalMs) { lastStats = now; FetchStats(); }
          if (fg && now - _extentLast >= ExtentIntervalMs) { _extentLast = now; PollExtent(h); }
        } else {
          wasFg = false;
        }
      } catch { }
      Thread.Sleep(120);
    }
  }

  static string ReadTitle(IntPtr h) {
    RECT qr;
    if (!GetWindowRect(h, out qr)) return null;
    uint dpi = GetDpiForWindow(h);
    if (dpi == 0) dpi = 96;
    double scale = dpi / 96.0;
    int topLimit = qr.Top + (int)(24 * scale);
    int bottomLimit = qr.Top + (int)(124 * scale);
    AutomationElement root = AutomationElement.FromHandle(h);
    if (root == null) return null;
    // 快路径：会话页头标题元素有固定 class，用精确匹配 FindFirst（~50ms），失败再走全量扫描
    try {
      Condition cText = new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Text);
      Condition cCls = new PropertyCondition(AutomationElement.ClassNameProperty, "truncate text-xs font-medium text-text-primary");
      AutomationElement t = root.FindFirst(TreeScope.Descendants, new AndCondition(cText, cCls));
      if (t != null) {
        System.Windows.Rect tr = t.Current.BoundingRectangle;
        string tn = t.Current.Name;
        if (!string.IsNullOrWhiteSpace(tn) && tr.Height > 0 && tr.Y >= topLimit && tr.Y <= bottomLimit) return tn.Trim();
      }
    } catch { }
    PropertyCondition cond = new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Text);
    CacheRequest cr = new CacheRequest();
    cr.Add(AutomationElement.NameProperty);
    cr.Add(AutomationElement.ClassNameProperty);
    cr.Add(AutomationElement.BoundingRectangleProperty);
    AutomationElementCollection els;
    using (cr.Activate()) {
      els = root.FindAll(TreeScope.Descendants, cond);
    }
    string fallback = null;
    for (int i = 0; i < els.Count; i++) {
      try {
        AutomationElement e = els[i];
        System.Windows.Rect r = e.Cached.BoundingRectangle;
        if (r.Height <= 0 || r.Width <= 0) continue;
        if (r.Y < topLimit || r.Y > bottomLimit) continue;
        string name = e.Cached.Name;
        if (string.IsNullOrWhiteSpace(name)) continue;
        name = name.Trim();
        string cls = e.Cached.ClassName;
        if (cls != null && cls.IndexOf("truncate", StringComparison.OrdinalIgnoreCase) >= 0) return name;
        if (fallback == null && name.Length <= 120) fallback = name;
      } catch { }
    }
    return fallback;
  }

  static int[] ReadAnchor(IntPtr h) {
    RECT qr;
    if (!GetWindowRect(h, out qr)) return null;
    uint dpi = GetDpiForWindow(h);
    if (dpi == 0) dpi = 96;
    double scale = dpi / 96.0;
    int topLimit = qr.Bottom - (int)(150 * scale);
    int bottomLimit = qr.Bottom - (int)(60 * scale);
    AutomationElement root = AutomationElement.FromHandle(h);
    if (root == null) return null;
    PropertyCondition cond = new PropertyCondition(AutomationElement.ControlTypeProperty, ControlType.Button);
    AutomationElementCollection els = root.FindAll(TreeScope.Descendants, cond);
    for (int i = 0; i < els.Count; i++) {
      try {
        AutomationElement e = els[i];
        System.Windows.Rect r = e.Current.BoundingRectangle;
        if (r.Height <= 0 || r.Width <= 0) continue;
        if (r.Y < topLimit || r.Y > bottomLimit) continue;
        string name = e.Current.Name;
        if (string.IsNullOrEmpty(name)) continue;
        if (name.StartsWith("\u6a21\u578b") || name.StartsWith("Model")) {
          return new int[] { (int)r.X, (int)r.Y, (int)r.Width, (int)r.Height };
        }
      } catch { }
    }
    return null;
  }

  static bool PollUi(IntPtr h) {
    try {
      if (!IsWindowVisible(h) || IsIconic(h)) return false;
      if (GetForegroundWindow() != h) return false;
      string title = ReadTitle(h);
      bool changed;
      lock (Gate) {
        changed = !string.Equals(_title, title, StringComparison.Ordinal);
        _title = title;
      }
      if (AnchorNeeded) {
        int[] rect = null;
        try { rect = ReadAnchor(h); } catch { rect = null; }
        lock (Gate) { _anchor = rect; }
      } else {
        lock (Gate) { _anchor = null; }
      }
      return changed;
    } catch { return false; }
  }

  static void FetchStats() {
    string title;
    lock (Gate) { title = _title; }
    string url = BaseUrl;
    if (string.IsNullOrEmpty(url)) url = "http://127.0.0.1:" + Port + "/stats";
    if (!string.IsNullOrEmpty(title)) url += "?title=" + Uri.EscapeDataString(title);
    try {
      HttpWebRequest req = (HttpWebRequest)WebRequest.Create(url);
      req.Proxy = null;
      req.Timeout = 4000;
      req.ReadWriteTimeout = 4000;
      req.KeepAlive = false;
      using (WebResponse resp = req.GetResponse())
      using (StreamReader sr = new StreamReader(resp.GetResponseStream(), Encoding.UTF8)) {
        string body = sr.ReadToEnd();
        lock (Gate) {
          _statsBody = body;
          _statsTitle = title;
          _statsState = 1;
          _statsError = null;
          _statsStamp = DateTime.UtcNow.Ticks;
          _statsAttempt++;
        }
      }
    } catch (Exception ex) {
      lock (Gate) {
        _statsState = -1;
        _statsError = ex.Message;
        _statsStamp = DateTime.UtcNow.Ticks;
        _statsAttempt++;
      }
    }
  }

  static void PollExtent(IntPtr h) {
    try {
      RECT qr;
      if (!GetWindowRect(h, out qr)) return;
      uint dpi = GetDpiForWindow(h);
      if (dpi == 0) dpi = 96;
      double scale = dpi / 96.0;
      int bandTop = qr.Bottom - (int)(80 * scale);
      AutomationElement root = AutomationElement.FromHandle(h);
      if (root == null) return;
      CacheRequest cr = new CacheRequest();
      cr.Add(AutomationElement.BoundingRectangleProperty);
      cr.Add(AutomationElement.ClassNameProperty);
      AutomationElementCollection els;
      using (cr.Activate()) { els = root.FindAll(TreeScope.Descendants, Condition.TrueCondition); }
      for (int i = 0; i < els.Count; i++) {
        try {
          string cls = els[i].Cached.ClassName;
          if (cls == null) continue;
          if (cls.IndexOf("min-h-[18px]", StringComparison.Ordinal) < 0) continue;
          if (cls.IndexOf("flex-nowrap", StringComparison.Ordinal) < 0) continue;
          System.Windows.Rect r = els[i].Cached.BoundingRectangle;
          if (r.Width < 200 || r.Height < 10) continue;
          if (r.Y < bandTop || r.Y > qr.Bottom) continue;
          int l = (int)r.X;
          int rr = (int)(r.X + r.Width);
          if (l < qr.Left || rr > qr.Right) continue;
          lock (Gate) { _extLeft = l; _extRight = rr; _extValid = true; }
          return;
        } catch { }
      }
    } catch { }
  }

  public static string GetTitle() { lock (Gate) { return _title; } }
  public static int[] GetAnchor() { lock (Gate) { return _anchor; } }
  public static long Attempt { get { lock (Gate) { return _statsAttempt; } } }
  public static int StatsState { get { lock (Gate) { return _statsState; } } }
  public static string StatsBody { get { lock (Gate) { return _statsBody; } } }
  public static string StatsTitle { get { lock (Gate) { return _statsTitle; } } }
  public static string StatsError { get { lock (Gate) { return _statsError; } } }
  public static long StatsStampTicks { get { lock (Gate) { return _statsStamp; } } }
  public static bool ExtentValid { get { lock (Gate) { return _extValid; } } }
  public static int ExtentLeft { get { lock (Gate) { return _extLeft; } } }
  public static int ExtentRight { get { lock (Gate) { return _extRight; } } }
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
$script:TextStatus = $null
$script:TextModel = $null
$script:TextTitle = $null
$script:TextWorkspace = $null
$script:TextTurns = $null
$script:TextTime = $null
$script:TextSpeed = $null
$script:TextIO = $null
$script:TextCache = $null
$script:TextCtx = $null
$script:TextAI = $null
$script:TextCredits = $null
$script:TextErrors = $null
$script:TextSimple1 = $null
$script:TextSimple2 = $null
$script:TextSimple3 = $null
$script:RingTrack2 = $null
$script:RingFillPath2 = $null
$script:RowRich1 = $null
$script:RowRich2 = $null
$script:RowRich3 = $null
$script:RowSimple = $null
$script:RowOff = $null
$script:GearButton = $null
$script:GearButton2 = $null
$script:GearButton3 = $null
$script:SegByKey = @{}
$script:TipBorder = $null
$script:TipText = $null
$script:Segments = @()
$script:Mode = "rich"
$script:Config = $null
$script:Menu = $null
$script:LastStats = $null
$script:ComposerAnchor = $null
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
$script:LastStatsAttempt = 0
$script:LastAppliedRaw = $null
$script:LastPosKey = ""
$script:DockedWidth = 0.0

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
$titleData = "M4,6 H20 M4,11 H14 M4,16 H20 M4,21 H10"
$folderData = "M3,6 H9 L11,8 H21 V19 H3 Z"

# 根容器：纵向堆叠多行。rich 模式三行（会话行 + 耗时行 + 用量行），simple 模式一行（旧版 Token 状态栏）。
$root = [System.Windows.Controls.StackPanel]::new()
$root.Orientation = [System.Windows.Controls.Orientation]::Vertical
$root.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Center
$root.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
$root.Margin = [System.Windows.Thickness]::new(2, 0, 2, 0)
$script:RootScale = [System.Windows.Media.ScaleTransform]::new(1.0, 1.0)
$root.LayoutTransform = $script:RootScale

function New-Row {
  $row = [System.Windows.Controls.StackPanel]::new()
  $row.Orientation = [System.Windows.Controls.Orientation]::Horizontal
  $row.HorizontalAlignment = [System.Windows.HorizontalAlignment]::Center
  $row.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
  $row.Margin = [System.Windows.Thickness]::new(0, 0, 0, 0)
  return $row
}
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
function New-Ring {
  $grid = [System.Windows.Controls.Grid]::new()
  $grid.Width = 16
  $grid.Height = 16
  $grid.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
  $grid.Margin = [System.Windows.Thickness]::new(0, 0, 5, 0)
  $canvas = [System.Windows.Controls.Canvas]::new()
  $canvas.Width = 16
  $canvas.Height = 16
  $track = [System.Windows.Shapes.Ellipse]::new()
  $track.Width = 13
  $track.Height = 13
  $track.StrokeThickness = 2
  [System.Windows.Controls.Canvas]::SetLeft($track, 1.5)
  [System.Windows.Controls.Canvas]::SetTop($track, 1.5)
  [void]$canvas.Children.Add($track)
  $fill = New-IconPath "" 2
  [void]$canvas.Children.Add($fill)
  [void]$grid.Children.Add($canvas)
  return @{ Grid = $grid; Track = $track; Fill = $fill }
}
function Register-Seg([string]$key, $seg) {
  $script:SegByKey[$key] = $seg
  return $seg
}

# ===== rich 模式 · 第 1 行：会话与状态 =====
$script:RowRich1 = New-Row

# 会话状态
$segStatus = New-Segment
$script:StatusDot = [System.Windows.Shapes.Ellipse]::new()
$script:StatusDot.Width = 8
$script:StatusDot.Height = 8
$script:StatusDot.VerticalAlignment = [System.Windows.VerticalAlignment]::Center
$script:StatusDot.Margin = [System.Windows.Thickness]::new(0, 0, 6, 0)
[void]$segStatus.Children.Add($script:StatusDot)
$script:TextStatus = New-StatText "—"
[void]$segStatus.Children.Add($script:TextStatus)
[void]$script:RowRich1.Children.Add((Register-Seg "status" $segStatus))

# 当前模型 + 思考强度
$segModel = New-Segment
$script:TextModel = New-StatText "—"
[void]$segModel.Children.Add($script:TextModel)
[void]$script:RowRich1.Children.Add((Register-Seg "model" $segModel))

# 会话标题
$segTitle = New-Segment
Add-SegIcon $segTitle $titleData
$script:TextTitle = New-StatText "—"
[void]$segTitle.Children.Add($script:TextTitle)
[void]$script:RowRich1.Children.Add((Register-Seg "title" $segTitle))

# 工作区
$segWorkspace = New-Segment
Add-SegIcon $segWorkspace $folderData
$script:TextWorkspace = New-StatText "—"
[void]$segWorkspace.Children.Add($script:TextWorkspace)
[void]$script:RowRich1.Children.Add((Register-Seg "workspace" $segWorkspace))

# 轮次与步数
$segTurns = New-Segment
Add-SegIcon $segTurns $gaugeData
$script:TextTurns = New-StatText (T "— 轮 — 步" "— turns — steps")
[void]$segTurns.Children.Add($script:TextTurns)
[void]$script:RowRich1.Children.Add((Register-Seg "turns" $segTurns))

# 设置齿轮（左键打开状态栏设置菜单；底栏任意处右键也可打开）
$script:GearButton = New-StatText ([string][char]0x2699)
$script:GearButton.Margin = [System.Windows.Thickness]::new(4, 0, 0, 0)
$script:GearButton.Cursor = [System.Windows.Input.Cursors]::Hand
$script:GearButton.ToolTip = (T "状态栏设置（右键底栏也可打开）" "Status bar settings (right-click the bar)")
[void]$script:RowRich1.Children.Add($script:GearButton)
[void]$root.Children.Add($script:RowRich1)

# ===== rich 模式 · 第 2 行：耗时与速度 =====
$script:RowRich2 = New-Row

# 模型与工具耗时
$segTime = New-Segment
Add-SegIcon $segTime $clockData
$script:TextTime = New-StatText (T "模型 — · 工具 —" "LLM — · tools —")
[void]$segTime.Children.Add($script:TextTime)
[void]$script:RowRich2.Children.Add((Register-Seg "time" $segTime))

# 输出速度
$segSpeed = New-Segment
Add-SegIcon $segSpeed $boltData
$script:TextSpeed = New-StatText "— tok/s"
[void]$segSpeed.Children.Add($script:TextSpeed)
[void]$script:RowRich2.Children.Add((Register-Seg "speed" $segSpeed))

# AI 运行用时
$segAI = New-Segment
Add-SegIcon $segAI $hourglassData
$script:TextAI = New-StatText (T "AI 用时 —" "AI —")
[void]$segAI.Children.Add($script:TextAI)
$segAI.Margin = [System.Windows.Thickness]::new(0, 0, 2, 0)
[void]$script:RowRich2.Children.Add((Register-Seg "ai" $segAI))
[void]$root.Children.Add($script:RowRich2)

# ===== rich 模式 · 第 3 行：用量与上下文 =====
$script:RowRich3 = New-Row

# 输入/输出 token
$segIO = New-Segment
Add-SegIcon $segIO $databaseData
$script:TextIO = New-StatText (T "入 — · 出 —" "in — · out —")
[void]$segIO.Children.Add($script:TextIO)
[void]$script:RowRich3.Children.Add((Register-Seg "io" $segIO))

# 缓存命中率
$segCache = New-Segment
$script:TextCache = New-StatText (T "缓存命中 —" "cache hit —")
[void]$segCache.Children.Add($script:TextCache)
[void]$script:RowRich3.Children.Add((Register-Seg "cache" $segCache))

# 上下文圆环
$segCtx = New-Segment
$ringA = New-Ring
$script:RingTrack = $ringA.Track
$script:RingFillPath = $ringA.Fill
[void]$segCtx.Children.Add($ringA.Grid)
$script:TextCtx = New-StatText "—"
[void]$segCtx.Children.Add($script:TextCtx)
[void]$script:RowRich3.Children.Add((Register-Seg "context" $segCtx))

# 积分
$segCredits = New-Segment
Add-SegIcon $segCredits $tagData
$script:TextCredits = New-StatText (T "积分 —" "credits —")
[void]$segCredits.Children.Add($script:TextCredits)
[void]$script:RowRich3.Children.Add((Register-Seg "credits" $segCredits))

# 错误数
$segErrors = New-Segment
Add-SegIcon $segErrors $alertData
$script:TextErrors = New-StatText (T "错误 —" "errors —")
[void]$segErrors.Children.Add($script:TextErrors)
$segErrors.Margin = [System.Windows.Thickness]::new(0, 0, 2, 0)
[void]$script:RowRich3.Children.Add((Register-Seg "errors" $segErrors))
[void]$root.Children.Add($script:RowRich3)

# ===== simple 模式：旧版 Token 状态栏（单行 3 段） =====
$script:RowSimple = New-Row
$segS1 = New-Segment
Add-SegIcon $segS1 $gaugeData
$script:TextSimple1 = New-StatText (T "— 轮 — 步 · — tok/s" "— turns — steps · — tok/s")
[void]$segS1.Children.Add($script:TextSimple1)
[void]$script:RowSimple.Children.Add($segS1)
$segS2 = New-Segment
Add-SegIcon $segS2 $databaseData
$script:TextSimple2 = New-StatText (T "— tok · 缓存命中 —" "— tok · cache hit —")
[void]$segS2.Children.Add($script:TextSimple2)
[void]$script:RowSimple.Children.Add($segS2)
$segS3 = New-Segment
$ringB = New-Ring
$script:RingTrack2 = $ringB.Track
$script:RingFillPath2 = $ringB.Fill
[void]$segS3.Children.Add($ringB.Grid)
$script:TextSimple3 = New-StatText "—"
[void]$segS3.Children.Add($script:TextSimple3)
$segS3.Margin = [System.Windows.Thickness]::new(0, 0, 2, 0)
[void]$script:RowSimple.Children.Add($segS3)
# 旧版模式同样保留设置齿轮，否则切过去后无法用鼠标切回
$script:GearButton2 = New-StatText ([string][char]0x2699)
$script:GearButton2.Margin = [System.Windows.Thickness]::new(6, 0, 0, 0)
$script:GearButton2.Cursor = [System.Windows.Input.Cursors]::Hand
$script:GearButton2.ToolTip = (T "状态栏设置（右键底栏也可打开）" "Status bar settings (right-click the bar)")
[void]$script:RowSimple.Children.Add($script:GearButton2)
$script:RowSimple.Visibility = [System.Windows.Visibility]::Collapsed
[void]$root.Children.Add($script:RowSimple)

# ===== off 模式：底栏关闭（原生页脚照常可用），只保留一个小齿轮入口以便随时重新开启 =====
$script:RowOff = New-Row
$script:GearButton3 = New-StatText ([string][char]0x2699)
$script:GearButton3.Cursor = [System.Windows.Input.Cursors]::Hand
$script:GearButton3.ToolTip = (T "底栏已关闭（使用原生底栏）· 点击重新开启" "Status bar hidden (native footer) · click to re-enable")
$script:GearButton3.Opacity = 0.75
[void]$script:RowOff.Children.Add($script:GearButton3)
$script:RowOff.Visibility = [System.Windows.Visibility]::Collapsed
[void]$root.Children.Add($script:RowOff)

$script:Segments = @(
  $segStatus, $segModel, $segTitle, $segWorkspace, $segTurns,
  $segTime, $segSpeed, $segIO, $segCache, $segCtx, $segAI, $segCredits, $segErrors,
  $segS1, $segS2, $segS3
)

$script:SegDefs = @(
  @{ k = "status"; zh = "会话状态"; en = "Session status" },
  @{ k = "model"; zh = "当前模型"; en = "Current model" },
  @{ k = "title"; zh = "会话标题"; en = "Session title" },
  @{ k = "workspace"; zh = "工作区"; en = "Workspace" },
  @{ k = "turns"; zh = "轮次与步数"; en = "Turns & steps" },
  @{ k = "time"; zh = "模型与工具耗时"; en = "Model & tool time" },
  @{ k = "speed"; zh = "输出速度 tok/s"; en = "Output speed tok/s" },
  @{ k = "io"; zh = "输入/输出 Token"; en = "Input/output tokens" },
  @{ k = "cache"; zh = "缓存命中率"; en = "Cache hit rate" },
  @{ k = "context"; zh = "上下文圆环"; en = "Context ring" },
  @{ k = "ai"; zh = "AI 运行用时"; en = "AI run time" },
  @{ k = "credits"; zh = "积分"; en = "Credits" },
  @{ k = "errors"; zh = "错误数"; en = "Errors" }
)
$script:Row1Keys = @("status", "model", "title", "workspace", "turns")
$script:Row2Keys = @("time", "speed", "ai")
$script:Row3Keys = @("io", "cache", "context", "credits", "errors")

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
$win.IsHitTestVisible = $true
$win.Left = -10000
$win.Top = -10000
# 不透明底色（与主题一致）：底栏比原生页脚控件宽时会盖住下方内容，避免透字。
$script:BgBorder = [System.Windows.Controls.Border]::new()
$script:BgBorder.CornerRadius = [System.Windows.CornerRadius]::new(8)
$script:BgBorder.Padding = [System.Windows.Thickness]::new(10, 0, 10, 0)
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
  $script:RingTrack2.Stroke = Get-Brush "track" $p.track
  if ($pct -ge 0.95) { $script:RingFillPath2.Stroke = Get-Brush "danger" $p.danger }
  elseif ($pct -ge 0.8) { $script:RingFillPath2.Stroke = Get-Brush "warn" $p.warn }
  else { $script:RingFillPath2.Stroke = Get-Brush "fill" $p.fill }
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
  $script:LastStats = $stats
  if ($null -ne $stats.config) { $script:Config = $stats.config }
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
  $titleTxt = if ($stats.title) { [string]$stats.title } else { "—" }
  $workspaceTxt = if ($stats.project) { [string]$stats.project } else { "—" }
  $total = Format-Tokens (Num-OrZero $stats.totalTokens)
  $llmDur = Format-Dur (Num-OrZero $stats.genMs)
  $toolDur = Format-Dur (Num-OrZero $stats.toolMs)
  $inTok = Format-Tokens (Num-OrZero $stats.inputTokens)
  $outTok = Format-Tokens (Num-OrZero $stats.outputTokens)
  $aiDur = Format-Dur (Num-OrZero $stats.aiRunMs)
  $creditsVal = Num-OrZero $stats.credits
  $creditsTxt = if ($creditsVal -gt 0) { $creditsVal.ToString("0.##", $inv) } else { "—" }
  $errCount = [Math]::Max(0, [Math]::Round((Num-OrZero $stats.errorCount)))

  if ($script:Lang -eq "en") {
    $script:TextStatus.Text = $statusTxt
    $script:TextModel.Text = $modelTxt
    $script:TextTitle.Text = $titleTxt
    $script:TextWorkspace.Text = $workspaceTxt
    $script:TextTurns.Text = "$turns turns $steps steps"
    $script:TextTime.Text = "LLM $llmDur · tools $toolDur"
    $script:TextSpeed.Text = "$speed tok/s"
    $script:TextIO.Text = "in $inTok · out $outTok"
    $script:TextCache.Text = "cache hit $cache"
    $script:TextAI.Text = "AI $aiDur"
    $script:TextCredits.Text = "credits $creditsTxt"
    $script:TextErrors.Text = "errors $errCount"
    $script:TextSimple1.Text = "$turns turns $steps steps · $speed tok/s"
    $script:TextSimple2.Text = "$total tok · cache hit $cache"
  } else {
    $script:TextStatus.Text = $statusTxt
    $script:TextModel.Text = $modelTxt
    $script:TextTitle.Text = $titleTxt
    $script:TextWorkspace.Text = $workspaceTxt
    $script:TextTurns.Text = "$turns 轮 $steps 步"
    $script:TextTime.Text = "模型 $llmDur · 工具 $toolDur"
    $script:TextSpeed.Text = "$speed tok/s"
    $script:TextIO.Text = "入 $inTok · 出 $outTok"
    $script:TextCache.Text = "缓存命中 $cache"
    $script:TextAI.Text = "AI 用时 $aiDur"
    $script:TextCredits.Text = "积分 $creditsTxt"
    $script:TextErrors.Text = "错误 $errCount"
    $script:TextSimple1.Text = "$turns 轮 $steps 步 · $speed tok/s"
    $script:TextSimple2.Text = "$total tok · 缓存命中 $cache"
  }
  $script:TextCtx.Text = $ctx
  $script:TextSimple3.Text = $ctx
  $pctValue = 0.0
  if ($ctxPct -ne $null) { $pctValue = [double]$ctxPct }
  $script:RingFillPath.Data = Get-ArcGeometry $pctValue
  $script:RingFillPath2.Data = Get-ArcGeometry $pctValue
  Apply-Appearance ([string]$stats.appearance) $pctValue
  $pal = $script:Palettes[$script:Appearance]
  if ($running) { $script:StatusDot.Fill = Get-Brush "ok" $pal.ok } else { $script:StatusDot.Fill = Get-Brush "idle" $pal.idle }
  if ($errCount -gt 0) { $script:TextErrors.Foreground = Get-Brush "err" $pal.danger } else { $script:TextErrors.Foreground = Get-Brush "fg" $pal.fg }
  $script:HasStats = $true
  Apply-Config
}

function Test-SegOn($segs, [string]$key) {
  if ($null -eq $segs) { return $true }
  $prop = $segs.PSObject.Properties[$key]
  if ($null -eq $prop -or $null -eq $prop.Value) { return $true }
  return [bool]$prop.Value
}

function Apply-Config {
  $cfg = $script:Config
  $mode = "rich"
  $segs = $null
  if ($null -ne $cfg) {
    if ($cfg.mode -eq "simple" -or $cfg.mode -eq "off" -or $cfg.mode -eq "rich") { $mode = [string]$cfg.mode }
    $segs = $cfg.segments
  }
  $script:Mode = $mode
  try { [QtsBg]::AnchorNeeded = ($mode -eq "off") } catch { }
  $vis = [System.Windows.Visibility]::Visible
  $col = [System.Windows.Visibility]::Collapsed
  $any1 = $false
  $any2 = $false
  $any3 = $false
  foreach ($key in $script:Row1Keys) {
    $on = ($mode -eq "rich") -and (Test-SegOn $segs $key)
    if ($on) { $script:SegByKey[$key].Visibility = $vis; $any1 = $true } else { $script:SegByKey[$key].Visibility = $col }
  }
  foreach ($key in $script:Row2Keys) {
    $on = ($mode -eq "rich") -and (Test-SegOn $segs $key)
    if ($on) { $script:SegByKey[$key].Visibility = $vis; $any2 = $true } else { $script:SegByKey[$key].Visibility = $col }
  }
  foreach ($key in $script:Row3Keys) {
    $on = ($mode -eq "rich") -and (Test-SegOn $segs $key)
    if ($on) { $script:SegByKey[$key].Visibility = $vis; $any3 = $true } else { $script:SegByKey[$key].Visibility = $col }
  }
  if ($any1) { $script:RowRich1.Visibility = $vis } else { $script:RowRich1.Visibility = $col }
  if ($any2) { $script:RowRich2.Visibility = $vis } else { $script:RowRich2.Visibility = $col }
  if ($any3) { $script:RowRich3.Visibility = $vis } else { $script:RowRich3.Visibility = $col }
  if ($mode -eq "simple") { $script:RowSimple.Visibility = $vis } else { $script:RowSimple.Visibility = $col }
  if ($mode -eq "off") { $script:RowOff.Visibility = $vis } else { $script:RowOff.Visibility = $col }
}

function Save-Config($newCfg) {
  $script:Config = $newCfg
  try {
    $json = $newCfg | ConvertTo-Json -Depth 5 -Compress
    $wc = [System.Net.WebClient]::new()
    $wc.Proxy = $null
    $wc.Encoding = [System.Text.Encoding]::UTF8
    $wc.Headers[[System.Net.HttpRequestHeader]::ContentType] = "application/json"
    $resp = $wc.UploadString($script:ConfigUrl, "POST", $json)
    $wc.Dispose()
    try {
      $parsed = $resp | ConvertFrom-Json
      if ($null -ne $parsed) { $script:Config = $parsed }
    } catch { }
  } catch {
    Write-Dbg ("config save failed: " + $_.Exception.Message)
  }
  Apply-Config
  Update-Position
}

function New-MenuItem([string]$header, [bool]$checkable, [bool]$checked, [bool]$enabled) {
  $mi = [System.Windows.Controls.MenuItem]::new()
  $mi.Header = $header
  $mi.IsCheckable = $checkable
  $mi.IsChecked = $checked
  $mi.IsEnabled = $enabled
  return $mi
}

function Open-SettingsMenu {
  try {
    if ($script:Menu -ne $null) {
      try { $script:Menu.IsOpen = $false } catch { }
      $script:Menu = $null
    }
    if ($null -eq $script:Config) { return }
    $cfg = $script:Config
    $curMode = [string]$cfg.mode
    if ($curMode -ne "rich" -and $curMode -ne "simple" -and $curMode -ne "off") { $curMode = "rich" }
    $pal = $script:Palettes[$script:Appearance]
    $menu = [System.Windows.Controls.ContextMenu]::new()
    $menu.Background = Get-Brush "menubg" $pal.bg
    $menu.Foreground = Get-Brush "fg" $pal.fg
    $menu.BorderBrush = Get-Brush "tipBorder" $pal.tipBorder

    $modeDefs = @(
      @{ m = "rich"; t = (T "多段状态栏（新版）" "Multi-segment bar") },
      @{ m = "simple"; t = (T "旧版 Token 状态栏" "Classic token bar") },
      @{ m = "off"; t = (T "关闭底栏（用原生）" "Hide bar (native footer)") }
    )
    foreach ($d in $modeDefs) {
      $mi = New-MenuItem $d.t $true ($curMode -eq $d.m) $true
      $mi.Foreground = $menu.Foreground
      $mi.Tag = $d.m
      $mi.Add_Click({
        param($s, $e)
        try {
          $c = $script:Config
          $c.mode = [string]$s.Tag
          Save-Config $c
          Write-Dbg ("mode -> " + [string]$s.Tag)
        } catch { Write-Dbg ("mode click error: " + $_.Exception.Message) }
      })
      [void]$menu.Items.Add($mi)
    }
    [void]$menu.Items.Add([System.Windows.Controls.Separator]::new())

    foreach ($def in $script:SegDefs) {
      $on = Test-SegOn $cfg.segments $def.k
      $mi = New-MenuItem (T $def.zh $def.en) $true $on ($curMode -eq "rich")
      $mi.Foreground = $menu.Foreground
      $mi.Tag = $def.k
      $mi.Add_Click({
        param($s, $e)
        try {
          $k = [string]$s.Tag
          $c = $script:Config
          $prop = $c.segments.PSObject.Properties[$k]
          if ($null -ne $prop) { $prop.Value = [bool]$s.IsChecked }
          else { Add-Member -InputObject $c.segments -NotePropertyName $k -NotePropertyValue ([bool]$s.IsChecked) }
          Save-Config $c
          Write-Dbg ("segment " + $k + " -> " + [string]$s.IsChecked)
        } catch { Write-Dbg ("segment click error: " + $_.Exception.Message) }
      })
      [void]$menu.Items.Add($mi)
    }
    [void]$menu.Items.Add([System.Windows.Controls.Separator]::new())

    $reset = New-MenuItem (T "恢复默认" "Reset to defaults") $false $false $true
    $reset.Foreground = $menu.Foreground
    $reset.Add_Click({
      param($s, $e)
      try {
        $segMap = [ordered]@{}
        foreach ($def in $script:SegDefs) { $segMap[$def.k] = $true }
        $c = [pscustomobject]@{ mode = "rich"; segments = [pscustomobject]$segMap }
        Save-Config $c
        Write-Dbg "config reset to defaults"
      } catch { Write-Dbg ("reset click error: " + $_.Exception.Message) }
    })
    [void]$menu.Items.Add($reset)

    $menu.PlacementTarget = $win
    $menu.Placement = [System.Windows.Controls.Primitives.PlacementMode]::MousePoint
    $menu.IsOpen = $true
    $script:Menu = $menu
    Write-Dbg "settings menu opened"
  } catch {
    Write-Dbg ("menu open failed: " + $_.Exception.Message)
  }
}

function Get-SegmentTip([int]$seg) {
  switch ($seg) {
    1 {
      return T "会话状态：Qoder 活动轮次中存在本会话即为运行中" "Session state: running when this session has an active turn in Qoder"
    }
    2 {
      return T "当前模型与思考强度（来自 Qoder 模型档案 / 偏好）" "Current model and reasoning effort (from Qoder model profile / preferences)"
    }
    3 {
      return T "会话标题" "Session title"
    }
    4 {
      return T "工作区（会话工作目录名）" "Workspace (session cwd folder name)"
    }
    5 {
      return T "本会话的对话轮数（用户提问）与模型请求步数" "Conversation turns (user prompts) and model request steps for this session"
    }
    6 {
      return T "模型各步响应耗时合计（本地估算）与工具调用耗时合计（tool_use 到 tool_result 时间戳）" "Total model response time (local estimate) and total tool call time (tool_use to tool_result timestamps)"
    }
    7 {
      return T "输出速度：输出 token 本地估算 ÷ 各步响应耗时之和" "Output speed: locally estimated output tokens ÷ summed per-step response time"
    }
    8 {
      return T "累计输入 / 输出 token（完成轮次取应用数据库真实值折算，进行中为本地估算）" "Total input / output tokens (completed turns from the app database, current turn estimated locally)"
    }
    9 {
      return T "缓存命中率（本地估算；转录带真实 usage 时用 cache_read_input_tokens）" "Cache hit rate (local estimate; uses cache_read_input_tokens when real usage is present)"
    }
    10 { return (T "上下文占用" "Context usage") + $script:TipCtxDetail }
    11 {
      return T "各轮 AI 运行用时合计（用户提问到本轮最后一次回复；进行中轮次计到当前）" "Total AI run time over turns (prompt to last reply; running turn counted up to now)"
    }
    12 {
      return T "本会话各步 credits 合计（来自转录中的真实 usage）" "Sum of per-step credits in this session (from real usage in the transcript)"
    }
    13 {
      return T "工具结果标记为错误的次数（is_error）" "Number of tool results flagged as errors (is_error)"
    }
    14 {
      return T "旧版：轮数、步数与输出速度" "Classic: turns, steps and output speed"
    }
    15 {
      return T "旧版：累计 token 与缓存命中率" "Classic: total tokens and cache hit rate"
    }
    16 { return (T "旧版：上下文占用" "Classic: context usage") + $script:TipCtxDetail }
  }
  return ""
}

function Refresh-Stats {
  try {
    $attempt = [QtsBg]::Attempt
    if ($attempt -le 0) { return }
    $ageSec = ([DateTime]::UtcNow.Ticks - [QtsBg]::StatsStampTicks) / 10000000.0
    if ($ageSec -gt 12.0) { throw "stats worker stalled" }
    if ($attempt -eq $script:LastStatsAttempt) { return }
    $script:LastStatsAttempt = $attempt
    $title = [QtsBg]::GetTitle()
    if ($title -ne $script:DisplayedTitle) {
      $script:DisplayedTitle = $title
      Write-Dbg ("displayed session title=" + $(if ($title) { $title } else { "<none>" }))
    }
    $anchor = [QtsBg]::GetAnchor()
    if ($null -ne $anchor -and $anchor.Length -ge 4) {
      $script:ComposerAnchor = @{ Left = [int]$anchor[0]; Top = [int]$anchor[1]; Width = [int]$anchor[2]; Height = [int]$anchor[3] }
    } else {
      $script:ComposerAnchor = $null
    }
    if ([QtsBg]::StatsState -ne 1) { throw ([string][QtsBg]::StatsError) }
    $raw = [QtsBg]::StatsBody
    $queryTitle = [QtsBg]::StatsTitle
    $json = $raw | ConvertFrom-Json
    $serverTitle = if ($json.title) { ([string]$json.title).Trim() } else { "" }
    $script:TitleMatched = [bool]($queryTitle -and $serverTitle -and $queryTitle.Trim() -eq $serverTitle)
    $script:FailCount = 0
    if ($raw -ne $script:LastAppliedRaw) {
      $script:LastAppliedRaw = $raw
      Apply-Stats $json
    }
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
      try { [QtsBg]::Hwnd = $newHwnd } catch { }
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

  # 自适应缩放：按内容宽度算（不含横向拓宽的背景），宽于可用宽度时等比缩小，低至 0.6 倍仍放不下才隐藏。
  $avail = $qW - [int](16 * $scale)
  $baseW = $root.ActualWidth * $scale
  $fit = if ($baseW -gt 0) { [Math]::Min(1.0, $avail / $baseW) } else { 1.0 }
  if ($fit -lt 0.6) { Hide-Overlay; return }
  if ([Math]::Abs($fit - $script:FitFactor) -gt 0.01) {
    $script:FitFactor = $fit
    $script:RootScale.ScaleX = $script:FontFactor * $fit
    $script:RootScale.ScaleY = $script:FontFactor * $fit
  }
  # rich 模式：把叠加窗背景横向拉宽，盖住整条原生页脚（左侧“本地”到右侧上下文占比）
  $dockW = 0.0
  $dockX = 0
  if ($script:Mode -eq "rich" -and [QtsBg]::ExtentValid) {
    $pad = [int](14 * $scale)
    $el = [int][QtsBg]::ExtentLeft - $pad
    $er = [int][QtsBg]::ExtentRight + $pad
    if ($el -lt $qr.Left + 4) { $el = $qr.Left + 4 }
    if ($er -gt $qr.Right - 4) { $er = $qr.Right - 4 }
    $wantDip = [Math]::Round(($er - $el) / $scale, 1)
    if ($wantDip * $scale -ge ($baseW * $script:FitFactor - 2)) { $dockW = $wantDip; $dockX = $el }
  }
  if ($dockW -gt 0) {
    if ([Math]::Abs($script:DockedWidth - $dockW) -gt 0.6) {
      $script:DockedWidth = $dockW
      $script:BgBorder.Width = $dockW
    }
  } elseif ($script:DockedWidth -gt 0) {
    $script:DockedWidth = 0
    $script:BgBorder.Width = [double]::NaN
  }
  $x = if ($dockW -gt 0) { $dockX } else { $qr.Left + [int](($qW - $oW) / 2) }
  $y = $qr.Bottom - [int]($script:RowCenterDip * $scale) - [int]($oH / 2)
  # off 模式：小齿轮入口停靠到输入框工具条（模型选择器按钮左侧），像输入框上的一个小图标；找不到锚点则退回底部居中
  if ($script:Mode -eq "off" -and $null -ne $script:ComposerAnchor -and $script:ComposerAnchor.Width -gt 0) {
    $anchor = $script:ComposerAnchor
    $x = $anchor.Left - [int](8 * $scale) - $oW
    $y = $anchor.Top + [int](($anchor.Height - $oH) / 2)
    if ($x -lt $qr.Left + 4) { $x = $qr.Left + 4 }
  }
  $posKey = "$x,$y"
  if ($posKey -ne $script:LastPosKey) {
    $script:LastPosKey = $posKey
    $flags = 0x0001 -bor 0x0004 -bor 0x0010  # SWP_NOSIZE | SWP_NOZORDER | SWP_NOACTIVATE
    [void][QtsNative]::SetWindowPos($script:OverlayHwnd, [IntPtr]::Zero, $x, $y, 0, 0, $flags)
  }

  # 仅当当前视图的页头标题匹配到本地会话时才显示（初始主界面无标题、设置页标题不匹配，均隐藏）；mode=off 时只显示一个小齿轮入口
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
      if ($el.Visibility -ne [System.Windows.Visibility]::Visible -or $el.ActualWidth -le 0) { continue }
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
$script:FastTimer = [System.Windows.Threading.DispatcherTimer]::new()
function Stop-Timers {
  $script:TrackTimer.Stop()
  $script:StatsTimer.Stop()
  $script:HoverTimer.Stop()
  $script:FastTimer.Stop()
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
    # WS_EX_TOOLWINDOW | WS_EX_NOACTIVATE；不设 WS_EX_TRANSPARENT，底栏可接收右键/齿轮点击打开设置菜单
    $ex = $ex -bor 0x00000080 -bor 0x08000000
    [void][QtsNative]::SetWindowLongPtr($script:OverlayHwnd, -20, [IntPtr]$ex)

    $script:QoderHwnd = [QtsNative]::FindQoderWindow()
    try { [QtsBg]::Hwnd = $script:QoderHwnd } catch { }
    Write-Dbg "initial qoder hwnd=$($script:QoderHwnd)"
    if ($script:QoderHwnd -ne [IntPtr]::Zero) { $helper.Owner = $script:QoderHwnd }
    Apply-Appearance "dark" 0.0

    $script:TrackTimer.Interval = [TimeSpan]::FromMilliseconds(250)
    $script:TrackTimer.Add_Tick({ Update-Position })
    $script:TrackTimer.Start()

    $script:StatsTimer.Interval = [TimeSpan]::FromMilliseconds(5000)
    $script:StatsTimer.Add_Tick({ Refresh-Stats })
    $script:StatsTimer.Start()

    $script:HoverTimer.Interval = [TimeSpan]::FromMilliseconds(100)
    $script:HoverTimer.Add_Tick({ Update-Hover })
    $script:HoverTimer.Start()

    $script:FastTimer.Interval = [TimeSpan]::FromMilliseconds(250)
    $script:FastTimer.Add_Tick({ if ([QtsBg]::Attempt -ne $script:LastStatsAttempt -and [QtsBg]::Attempt -gt 0) { Refresh-Stats } })
    $script:FastTimer.Start()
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

# 右键底栏任意处或左键点齿轮：打开设置菜单（模式切换 + 各段开关 + 恢复默认）
$win.Add_MouseRightButtonUp({
  try { Open-SettingsMenu } catch { }
})
$script:GearButton.Add_MouseLeftButtonUp({
  param($s, $e)
  try { $e.Handled = $true; Open-SettingsMenu } catch { }
})
$script:GearButton2.Add_MouseLeftButtonUp({
  param($s, $e)
  try { $e.Handled = $true; Open-SettingsMenu } catch { }
})
$script:GearButton3.Add_MouseLeftButtonUp({
  param($s, $e)
  try { $e.Handled = $true; Open-SettingsMenu } catch { }
})

$win.Show()
$win.Visibility = [System.Windows.Visibility]::Hidden
$script:Visible = $false
$tipWin.Show()
$tipWin.Visibility = [System.Windows.Visibility]::Hidden
$script:TipShown = $false
[QtsBg]::Port = $Port
[QtsBg]::BaseUrl = $script:StatsUrl
[QtsBg]::Start()
Refresh-Stats
Update-Position
$script:InitTimer = [System.Windows.Threading.DispatcherTimer]::new()
$script:InitTimer.Interval = [TimeSpan]::FromMilliseconds(800)
$script:InitTimer.Add_Tick({
  $script:InitTimer.Stop()
  Refresh-Stats
})
$script:InitTimer.Start()

[System.Windows.Threading.Dispatcher]::Run()
