<#
.SYNOPSIS
    在 Windows 上安装分流 DNS（split-horizon DNS）。

.DESCRIPTION
    必须装成系统级的计划任务（或服务）：
      1) 53 是特权端口
      2) 它不能跑在 Docker 容器里 —— Docker Desktop 不转发局域网来源的 UDP 查询，
         容器里的 DNS 服务家里设备一个查询都收不到，而且不报任何错。

    触发器设为「计算机启动时」，并勾选「不管用户是否登录都运行」，
    这样不需要有人登录桌面也会起来。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File install-windows.ps1
    powershell -ExecutionPolicy Bypass -File install-windows.ps1 -HostsFile C:\path\lan-dns.hosts -Upstream "223.5.5.5:53,119.29.29.29:53"
#>
[CmdletBinding()]
param(
    [string]$HostsFile = "",
    [string]$Upstream = "",
    [string]$Listen = ":53",
    [string]$InstallDir = "C:\ProgramData\homelab",
    [string]$TaskName = "Homelab LanDns"
)

$ErrorActionPreference = "Stop"
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$KitDir = Resolve-Path (Join-Path $ScriptDir "..\..")

if (-not $HostsFile) {
    $envFile = Join-Path $KitDir "homelab.env"
    if (Test-Path $envFile) {
        foreach ($line in Get-Content $envFile) {
            if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') {
                Set-Item -Path "env:$($matches[1])" -Value $matches[2]
            }
        }
        if ($env:DNS_HOSTS_FILE) { $HostsFile = $env:DNS_HOSTS_FILE }
        if ($env:DNS_UPSTREAM)   { $Upstream   = $env:DNS_UPSTREAM }
        if ($env:DNS_LISTEN)     { $Listen     = $env:DNS_LISTEN }
    }
}

if (-not $HostsFile) {
    throw "找不到覆盖表。用 -HostsFile 指定，或在 homelab.env 里设置 DNS_HOSTS_FILE。"
}
if (-not (Test-Path $HostsFile)) { throw "覆盖表不存在: $HostsFile" }

# --- 编译 ---
$exeName = "lan-dns.exe"
$exeSrc = Join-Path $ScriptDir $exeName
if (-not (Test-Path $exeSrc)) {
    Write-Host "== 编译 lan-dns ==" -ForegroundColor Cyan
    if (-not (Get-Command go -ErrorAction SilentlyContinue)) {
        throw "没装 Go，先装 Go 1.21+"
    }
    Push-Location $ScriptDir
    try {
        $env:GOOS = "windows"; $env:GOARCH = "amd64"
        go build -o $exeName .
    } finally {
        Pop-Location
        Remove-Item env:GOOS -ErrorAction SilentlyContinue
        Remove-Item env:GOARCH -ErrorAction SilentlyContinue
    }
}

# --- 安装 ---
Write-Host "== 安装 ==" -ForegroundColor Cyan
New-Item -ItemType Directory -Force -Path $InstallDir | Out-Null
$configDir = Join-Path $InstallDir "config"
New-Item -ItemType Directory -Force -Path $configDir | Out-Null
Copy-Item $exeSrc (Join-Path $InstallDir $exeName) -Force

$hostsDest = Join-Path $configDir "lan-dns.hosts"
if (Test-Path $hostsDest) {
    Copy-Item $hostsDest "$hostsDest.bak.$(Get-Date -Format yyyyMMdd-HHmmss)"
}
Copy-Item $HostsFile $hostsDest -Force

# --- 注册计划任务 ---
Write-Host "== 注册计划任务 ==" -ForegroundColor Cyan
$logDir = Join-Path $InstallDir "logs"
New-Item -ItemType Directory -Force -Path $logDir | Out-Null
$exe = Join-Path $InstallDir $exeName

$action = New-ScheduledTaskAction -Execute $exe -Argument "-listen `"$Listen`" -hosts `"$hostsDest`" -upstream `"$Upstream`" -log `"$logDir\lan-dns.log`""
$trigger = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId "SYSTEM" -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries `
    -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
    -ExecutionTimeLimit ([TimeSpan]::Zero) -StartWhenAvailable

Unregister-ScheduledTask -TaskName $TaskName -Confirm:$false -ErrorAction SilentlyContinue
Register-ScheduledTask -TaskName $TaskName -Action $action -Trigger $trigger `
    -Principal $principal -Settings $settings | Out-Null

Start-ScheduledTask -TaskName $TaskName
Start-Sleep -Seconds 2

Write-Host "== 验证 ==" -ForegroundColor Cyan
$info = Get-ScheduledTaskInfo -TaskName $TaskName
if ($info.LastTaskResult -eq 0) {
    Write-Host "任务已启动，PID $($info.LastRunTime)" -ForegroundColor Green
} else {
    Write-Warning "任务最近一次返回码: $($info.LastTaskResult)"
    Write-Warning "看日志: $logDir\lan-dns.log"
}

Write-Host ""
Write-Host "下一步："
Write-Host "  1) 在路由器 DHCP 服务器里把首选 DNS 设成这台机器的局域网 IP"
Write-Host "  2) 跑自检: cd `"$ScriptDir\clientcheck`"; go build -o clientcheck.exe .; .\clientcheck.exe <本机IP> <域名>"
Write-Host "     期望 IP 不用给，它会从覆盖表 $configDir\lan-dns.hosts 里查"
Write-Host "  3) 等真实设备查一次，日志里出现非本机来源的查询才算成"
