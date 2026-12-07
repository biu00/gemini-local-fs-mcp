param(
  [switch]$RemoveAutostart
)

$ErrorActionPreference = "Continue"
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path

$Port = 8787
$AdminPort = 8788
$ConfigPath = Join-Path $ScriptDir "config.json"
if ([System.IO.File]::Exists($ConfigPath)) {
  try {
    $cfg = [System.IO.File]::ReadAllText($ConfigPath, [System.Text.Encoding]::UTF8) | ConvertFrom-Json
    if ($cfg.port) { $Port = [int]$cfg.port }
    if ($cfg.adminPort) { $AdminPort = [int]$cfg.adminPort }
  } catch {}
}

Write-Host "正在停止后台运行的 LocalFS MCP 服务与悬浮窗守护进程..." -ForegroundColor Yellow

# 1. 关闭 Tailscale Funnel 后台转发
$TailscaleExe = if (Test-Path "C:\Program Files\Tailscale\tailscale.exe") {
  "C:\Program Files\Tailscale\tailscale.exe"
} else {
  $tsCmd = Get-Command tailscale -ErrorAction SilentlyContinue
  if ($tsCmd) { $tsCmd.Source } else { $null }
}
if ($TailscaleExe) {
  & $TailscaleExe funnel reset 2>$null | Out-Null
  Write-Host "  [√] 已关闭 Tailscale Funnel 公网转发。" -ForegroundColor Green
}

# 2. 通过端口监听与路径匹配停止后台 node server.mjs 与 overlay.ps1 进程
$StoppedAny = $false
$ElevationBlocked = $false

$PortConns = Get-NetTCPConnection -LocalPort $Port, $AdminPort -State Listen -ErrorAction SilentlyContinue
if ($PortConns) {
  $Pids = $PortConns | Select-Object -ExpandProperty OwningProcess -Unique | Where-Object { $_ -gt 4 }
  foreach ($procId in $Pids) {
    try {
      Stop-Process -Id $procId -Force -ErrorAction Stop
      $StoppedAny = $true
    } catch {
      $ElevationBlocked = $true
    }
  }
}

$Procs = Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
  Where-Object {
    $_.CommandLine -and
    $_.CommandLine.IndexOf($ScriptDir, [System.StringComparison]::OrdinalIgnoreCase) -ge 0 -and
    (
      ($_.Name -eq "node.exe" -and $_.CommandLine.IndexOf("server.mjs", [System.StringComparison]::OrdinalIgnoreCase) -ge 0) -or
      (($_.Name -eq "powershell.exe" -or $_.Name -eq "pwsh.exe") -and $_.CommandLine.IndexOf("overlay.ps1", [System.StringComparison]::OrdinalIgnoreCase) -ge 0)
    )
  }
if ($Procs) {
  foreach ($p in $Procs) {
    try {
      Stop-Process -Id $p.ProcessId -Force -ErrorAction Stop
      $StoppedAny = $true
    } catch {
      $ElevationBlocked = $true
    }
  }
}

if ($ElevationBlocked) {
  Write-Host "  [!] 检测到后台服务是以【管理员身份】启动的，请右键以【管理员 PowerShell】重新运行 .\stop.ps1！" -ForegroundColor Red
} elseif ($StoppedAny) {
  Write-Host "  [√] 已停止后台服务与输入框悬浮守护进程。" -ForegroundColor Green
} else {
  Write-Host "  [-] 当前没有正在运行的后台服务进程。" -ForegroundColor Gray
}

# 3. 可选移除开机自启
if ($RemoveAutostart) {
  $StartupFolder = [Environment]::GetFolderPath("Startup")
  $StartupVbs = Join-Path $StartupFolder "LocalFS-MCP-Autostart.vbs"
  if ([System.IO.File]::Exists($StartupVbs)) {
    [System.IO.File]::Delete($StartupVbs)
    Write-Host "  [√] 已移除开机自动启动项。" -ForegroundColor Green
  }
}
