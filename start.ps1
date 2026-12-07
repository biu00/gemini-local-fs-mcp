param(
  [string]$Workspace = "",
  [switch]$NoAutostart,
  [switch]$PopupNow
)

$ErrorActionPreference = "Stop"
# 强制以 UTF-8 解码外部命令输出 (如 tailscale status --json)，防止未开全局 UTF-8 的 Win10/11 在 PS 5.1 (GBK) 下解析中文昵称 JSON 崩溃
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8
$OutputEncoding = [System.Text.Encoding]::UTF8

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location -LiteralPath $ScriptDir

if ($Workspace -ne "") {
  $env:MCP_WORKSPACE = $Workspace
}

# 1. 首次运行自动从 config.example.json 初始化本地 config.json（使用 .NET File API 免疫 PS 5.1 方括号通配符 Bug）
$ConfigPath = Join-Path $ScriptDir "config.json"
$ExampleConfigPath = Join-Path $ScriptDir "config.example.json"
if (-not [System.IO.File]::Exists($ConfigPath) -and [System.IO.File]::Exists($ExampleConfigPath)) {
  [System.IO.File]::Copy($ExampleConfigPath, $ConfigPath, $true)
  Write-Host "  [初始化] 已从 config.example.json 生成本地 config.json" -ForegroundColor Cyan
}

# 2. 读取端口配置
$Port = 8787
$AdminPort = 8788
if ([System.IO.File]::Exists($ConfigPath)) {
  try {
    $cfg = [System.IO.File]::ReadAllText($ConfigPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    if ($cfg.port) { $Port = [int]$cfg.port }
    if ($cfg.adminPort) { $AdminPort = [int]$cfg.adminPort }
  } catch {}
}

# 3. 自动检测并按需一键安装 Node.js 与 Tailscale，未登录时自动引导登录
function Find-NodeExe {
  $cmd = Get-Command node -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  foreach ($p in @(
    "C:\Program Files\nodejs\node.exe",
    "$env:LOCALAPPDATA\Programs\nodejs\node.exe"
  )) {
    if (Test-Path $p) { return $p }
  }
  return $null
}

function Find-TailscaleExe {
  if (Test-Path "C:\Program Files\Tailscale\tailscale.exe") {
    return "C:\Program Files\Tailscale\tailscale.exe"
  }
  $cmd = Get-Command tailscale -ErrorAction SilentlyContinue
  if ($cmd) { return $cmd.Source }
  return $null
}

$WingetCmd = Get-Command winget -ErrorAction SilentlyContinue

$NodeExe = Find-NodeExe
if (-not $NodeExe) {
  if ($WingetCmd) {
    Write-Host "  [前置安装] 未检测到 Node.js，正在通过 winget 自动安装 Node.js LTS..." -ForegroundColor Yellow
    & winget install -e --id OpenJS.NodeJS.LTS --accept-source-agreements --accept-package-agreements
    Start-Sleep -Seconds 2
    $NodeExe = Find-NodeExe
  }
  if (-not $NodeExe) {
    throw "未找到 node.exe，请手动安装 Node.js 18+ (https://nodejs.org/) 后重试。"
  }
  Write-Host "  [完成] Node.js 已就绪: $NodeExe" -ForegroundColor Green
}

$TailscaleExe = Find-TailscaleExe
if (-not $TailscaleExe) {
  if ($WingetCmd) {
    Write-Host "  [前置安装] 未检测到 Tailscale，正在通过 winget 自动安装官方 Tailscale 客户端..." -ForegroundColor Yellow
    & winget install -e --id Tailscale.Tailscale --accept-source-agreements --accept-package-agreements
    for ($w = 0; $w -lt 15; $w++) {
      Start-Sleep -Seconds 2
      $TailscaleExe = Find-TailscaleExe
      if ($TailscaleExe) { break }
    }
  }
  if (-not $TailscaleExe) {
    throw "未检测到 Tailscale 客户端，请手动下载安装 (https://tailscale.com/download/windows) 后重试。"
  }
  Write-Host "  [完成] Tailscale 客户端已安装: $TailscaleExe" -ForegroundColor Green
}

# 若 Tailscale 托盘程序尚未运行，自动拉起
$TsIpnExe = "C:\Program Files\Tailscale\tailscale-ipn.exe"
if ((Test-Path $TsIpnExe) -and -not (Get-Process -Name "tailscale-ipn" -ErrorAction SilentlyContinue)) {
  Start-Process -FilePath $TsIpnExe -ErrorAction SilentlyContinue
  Start-Sleep -Seconds 3
}

function Get-TailscaleStatus {
  try {
    $raw = & $TailscaleExe status --json 2>$null
    if ($raw) { return ($raw | ConvertFrom-Json) }
  } catch {}
  return $null
}

$TsStatus = Get-TailscaleStatus
if (-not $TsStatus -or $TsStatus.BackendState -ne "Running") {
  $stateLabel = if ($TsStatus) { $TsStatus.BackendState } else { "NotReady" }
  Write-Host ""
  Write-Host "  [Tailscale 登录引导] 当前状态: $stateLabel，正在自动打开登录流程..." -ForegroundColor Yellow
  Write-Host "  请在弹出的浏览器（或右下角 Tailscale 托盘图标）中完成登录，本脚本将自动等待并继续..." -ForegroundColor Cyan
  Start-Process -FilePath $TailscaleExe -ArgumentList "up" -NoNewWindow -ErrorAction SilentlyContinue

  $Connected = $false
  for ($t = 0; $t -lt 90; $t++) {
    Start-Sleep -Seconds 2
    $TsStatus = Get-TailscaleStatus
    if ($TsStatus -and $TsStatus.BackendState -eq "Running") {
      $Connected = $true
      break
    }
  }
  if (-not $Connected) {
    throw "等待 Tailscale 登录超时（3 分钟）。请完成右下角 Tailscale 登录后重新运行 .\start.ps1。"
  }
  Write-Host "  [完成] Tailscale 已成功连接！" -ForegroundColor Green
}

$DnsName = ([string]$TsStatus.Self.DNSName).TrimEnd(".")
if ([string]::IsNullOrWhiteSpace($DnsName)) {
  throw "未获取到 Tailscale MagicDNS 域名，请在 Tailscale 网页后台 DNS 页面启用 MagicDNS。"
}
$PublicOrigin = "https://$DnsName"

# 4. 停止旧的 server.mjs 与 overlay.ps1 进程（平滑热更新，兼容含空格/中文/方括号路径）
$PortConns = Get-NetTCPConnection -LocalPort $Port, $AdminPort -State Listen -ErrorAction SilentlyContinue
if ($PortConns) {
  $Pids = $PortConns | Select-Object -ExpandProperty OwningProcess -Unique | Where-Object { $_ -gt 4 }
  foreach ($procId in $Pids) {
    try {
      Stop-Process -Id $procId -Force -ErrorAction Stop
    } catch {
      throw "旧后台服务 (PID: $procId) 之前是以【管理员身份】启动的，当前窗口无权停止它。请在【管理员 PowerShell】中运行一次 .\start.ps1 完成切换！"
    }
  }
}

$OldOverlays = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
  Where-Object {
    ($_.Name -eq "powershell.exe" -or $_.Name -eq "pwsh.exe") -and
    $_.CommandLine -and
    $_.CommandLine.IndexOf($ScriptDir, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -and
    $_.CommandLine.IndexOf("overlay.ps1", [System.StringComparison]::OrdinalIgnoreCase) -ge 0
  }
foreach ($p in $OldOverlays) {
  Stop-Process -Id $p.ProcessId -Force -ErrorAction SilentlyContinue
}
Start-Sleep -Milliseconds 600

# 5. 生成零闪烁纯隐藏 VBS 启动器 (使用 Unicode UTF-16LE 编码，100% 兼容中文用户名与任意特殊路径)
$SilentLauncher = Join-Path $ScriptDir "launch-silent.vbs"
$EscNode = $NodeExe.Replace('"', '""')
$EscServer = (Join-Path $ScriptDir "server.mjs").Replace('"', '""')
$EscOverlay = (Join-Path $ScriptDir "overlay.ps1").Replace('"', '""')
$EscDir = $ScriptDir.Replace('"', '""')

$VbsContent = @"
Set WshShell = CreateObject("WScript.Shell")
WshShell.CurrentDirectory = "$EscDir"
WshShell.Run """$EscNode"" ""$EscServer""", 0, False
WshShell.Run "powershell.exe -NoProfile -STA -WindowStyle Hidden -ExecutionPolicy Bypass -File ""$EscOverlay"" -AdminPort $AdminPort", 0, False
"@
[System.IO.File]::WriteAllText($SilentLauncher, $VbsContent, [System.Text.Encoding]::Unicode)

# 6. 配置开机无感自启 (写入当前用户 Startup 目录，无需管理员权限，零弹窗)
$StartupFolder = [Environment]::GetFolderPath("Startup")
$StartupVbs = Join-Path $StartupFolder "LocalFS-MCP-Autostart.vbs"
if (-not $NoAutostart) {
  [System.IO.File]::Copy($SilentLauncher, $StartupVbs, $true)
}

# 7. 立即以纯隐藏模式拉起本地 MCP 服务与输入框悬浮守护进程 (直接传变量兼容 PS 5.1 与 PS 7.3+ 空格参数转义)
& wscript.exe $SilentLauncher

$Ready = $false
for ($i = 0; $i -lt 25; $i++) {
  Start-Sleep -Milliseconds 250
  try {
    $resp = Invoke-RestMethod -Uri "http://127.0.0.1:$Port/health" -Method Get -TimeoutSec 1
    if ($resp.status -eq "ok") {
      $Ready = $true
      break
    }
  } catch {}
}

if (-not $Ready) {
  throw "隐藏后台服务启动超时，请查看 $ScriptDir\.data\server.log 排查原因。"
}

# 提取当前一次性 6 位授权 PIN 以便首次绑定用户直接查看
$CurrentPinDisplay = "请访问 http://127.0.0.1:$AdminPort 查看"
$LogFile = Join-Path $ScriptDir ".data\server.log"
if ([System.IO.File]::Exists($LogFile)) {
  try {
    $allLines = [System.IO.File]::ReadAllLines($LogFile, [System.Text.Encoding]::UTF8)
    $startIdx = [Math]::Max(0, $allLines.Length - 35)
    for ($idx = $allLines.Length - 1; $idx -ge $startIdx; $idx--) {
      if ($allLines[$idx] -match "一次性授权PIN:\s*(\d{6})") {
        $CurrentPinDisplay = "$($Matches[1])  (首次绑定用后即焚；已绑定用户无需再输)"
        break
      }
    }
  } catch {}
}

# 8. 开启 Tailscale Funnel 持久后台转发 (若首次使用尚未授权 Funnel，保留输出提示引导开启链接)
$HasFunnelCap = ($null -ne $TsStatus.Self.CapMap) -and (
  ($TsStatus.Self.CapMap.PSObject.Properties.Name -contains "funnel") -or
  ($TsStatus.Self.CapMap.PSObject.Properties.Name -contains "https://tailscale.com/cap/funnel")
)

if (-not $HasFunnelCap) {
  Write-Host ""
  Write-Host "  [首次配置提示] 检测到当前 Tailscale 账号可能尚未启用 Funnel 公网转发权限。" -ForegroundColor Yellow
  Write-Host "  若下方弹出 https://login.tailscale.com/f/funnel?... 链接，请在浏览器打开并点击 Enable！" -ForegroundColor Yellow
  & $TailscaleExe funnel --bg $Port
} else {
  & $TailscaleExe funnel --bg $Port | Out-Null
}

if ($PopupNow) {
  Start-Sleep -Milliseconds 900
  $ovTokenFile = Join-Path $ScriptDir ".data\overlay.token"
  if ([System.IO.File]::Exists($ovTokenFile)) {
    $tok = [System.IO.File]::ReadAllText($ovTokenFile, [System.Text.Encoding]::UTF8).Trim()
    try {
      Invoke-RestMethod -Uri "http://127.0.0.1:$AdminPort/api/decision" -Method Post `
        -Headers @{ "X-Overlay-Token" = $tok } `
        -ContentType "application/json; charset=utf-8" `
        -Body '{"action":"popup_panel"}' | Out-Null
    } catch {}
  }
}

Write-Host ""
Write-Host "======================================================================" -ForegroundColor Green
Write-Host "  ✅ Gemini LocalFS MCP v0.1.1 (Experimental) 已后台静默启动！" -ForegroundColor Green
Write-Host "======================================================================" -ForegroundColor Green
Write-Host "  • Gemini 绑定入口 : $PublicOrigin/mcp" -ForegroundColor Yellow
Write-Host "  • 一次性授权 PIN  : $CurrentPinDisplay" -ForegroundColor Yellow
Write-Host "  • 本机安全管理台  : http://127.0.0.1:$AdminPort (仅本机可见，可切权限/刷新 PIN)" -ForegroundColor Cyan
Write-Host "  • 开机自启状态    : $(if ($NoAutostart) { '未启用' } else { '已启用 (开机零黑框自动运行)' })" -ForegroundColor White
Write-Host "  • 停止后台服务    : 运行 .\stop.ps1（加 -RemoveAutostart 取消开机自启）" -ForegroundColor Gray
Write-Host "======================================================================" -ForegroundColor Green
Write-Host ""
