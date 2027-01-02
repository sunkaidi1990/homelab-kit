#Requires -Version 5.1
<#
.SYNOPSIS
    把一个已经接入的应用更新到新版本：换产物 → 重建容器 → 轮询健康端点 → 失败自动回滚。

.DESCRIPTION
    与 scripts/deploy-app.sh 行为一致：同一份 routes.tsv、同一套判定、同样输出。
    桌面版 Docker 的命令行工具默认不在 PATH 里，
    homelab.env 里的 DOCKER_BIN 要填绝对路径。

    它从 routes.tsv 读三样东西：
      第 3 列 目标        容器名:容器内端口 → 决定重建哪个服务
      第 5 列 产物路径   宿主侧部署位置（相对 $HOMELAB_ROOT 或绝对路径）
      第 6 列 健康端点   从网关访问的完整路径，例如 /app-api/healthz

    第 5、6 列没填的 app 走不了自动部署——那属于首次接入，走 references/08-app.md。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File scripts\deploy-app.ps1 demo D:\build\demo.jar -DryRun

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File scripts\deploy-app.ps1 demo D:\build\demo.jar -Timeout 120
#>
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true, Position = 0)]
    [string]$App,

    [Parameter(Mandatory = $true, Position = 1)]
    [string]$Source,

    [switch]$DryRun,

    [int]$Timeout = 90,

    [string]$EnvFile = "",
    [string]$RoutesFile = ""
)

$ErrorActionPreference = "Stop"

# 输出重定向到文件时按 UTF-8 写，别让中文变成乱码
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }

$KitDir = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot "..")).Path
if (-not $EnvFile) {
    if ($env:HOMELAB_ENV) { $EnvFile = $env:HOMELAB_ENV } else { $EnvFile = Join-Path $KitDir "homelab.env" }
}
if (-not $RoutesFile) {
    if ($env:HOMELAB_ROUTES) { $RoutesFile = $env:HOMELAB_ROUTES } else { $RoutesFile = Join-Path $KitDir "routes.tsv" }
}

function Say { param([string]$Text) Write-Output $Text }
function Step { param([string]$Text) Write-Output ("== " + $Text) }
function Die {
    param([string]$Text)
    [Console]::Error.WriteLine("ERROR: " + $Text)
    exit 1
}

if (-not (Test-Path -LiteralPath $EnvFile)) {
    [Console]::Error.WriteLine("找不到 $EnvFile，先 copy templates\homelab.env.example homelab.env")
    exit 1
}
if (-not (Test-Path -LiteralPath $RoutesFile)) {
    [Console]::Error.WriteLine("找不到 $RoutesFile，先 copy templates\routes.tsv.example routes.tsv")
    exit 1
}

# ---------------------------------------------------------------------------
# homelab.env 解析
# ---------------------------------------------------------------------------
# 只做 KEY=VALUE 的字面解析：不 Invoke-Expression、不 dot-source。
# 值里允许 $VAR / ${VAR}，示例文件就是靠 $HOMELAB_ROOT 派生出 CERT_DIR 这类值的。
function Expand-Value {
    param([string]$Value, [hashtable]$Table)

    if ([string]::IsNullOrEmpty($Value)) { return "" }

    $rx = New-Object System.Text.RegularExpressions.Regex '\$(?:\{(?<b>[A-Za-z_][A-Za-z0-9_]*)\}|(?<p>[A-Za-z_][A-Za-z0-9_]*))'
    $sb = New-Object System.Text.StringBuilder
    $last = 0
    foreach ($m in $rx.Matches($Value)) {
        [void]$sb.Append($Value.Substring($last, $m.Index - $last))
        $name = $m.Groups['p'].Value
        if ($m.Groups['b'].Success) { $name = $m.Groups['b'].Value }

        $resolved = $null
        if ($Table -and $Table.ContainsKey($name)) {
            $resolved = [string]$Table[$name]
        } else {
            $resolved = [System.Environment]::GetEnvironmentVariable($name)
            # Windows 没有 HOME，示例文件里的 $HOME/homelab 要靠 USERPROFILE 才展开得了
            if ($null -eq $resolved -and $name -eq "HOME") {
                $resolved = [System.Environment]::GetEnvironmentVariable("USERPROFILE")
            }
        }

        if ($null -eq $resolved) { [void]$sb.Append($m.Value) } else { [void]$sb.Append($resolved) }
        $last = $m.Index + $m.Length
    }
    [void]$sb.Append($Value.Substring($last))
    return $sb.ToString()
}

$cfg = @{}
$envText = [System.IO.File]::ReadAllText($EnvFile, (New-Object System.Text.UTF8Encoding($false)))
foreach ($line in ($envText -split "`r?`n")) {
    if ($line -match '^\s*#') { continue }
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    if ($line -match '^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') {
        $key = $matches[1]
        $val = $matches[2].Trim()
        if ($val.Length -ge 2) {
            $first = $val.Substring(0, 1)
            $lastQ = $val.Substring($val.Length - 1, 1)
            if (($first -eq '"' -and $lastQ -eq '"') -or ($first -eq "'" -and $lastQ -eq "'")) {
                $val = $val.Substring(1, $val.Length - 2)
            }
        }
        $cfg[$key] = Expand-Value -Value $val -Table $cfg
    }
}

function Get-CfgValue {
    param([string]$Name)

    if ($cfg.ContainsKey($Name)) {
        $v = [string]$cfg[$Name]
        if (-not [string]::IsNullOrEmpty($v)) { return $v }
    }
    return [System.Environment]::GetEnvironmentVariable($Name)
}

function Get-Optional {
    param([string]$Name, [string]$Default = "")

    $v = Get-CfgValue $Name
    if ([string]::IsNullOrEmpty($v)) { return $Default }
    return $v
}

# 原生命令统一走这里：5.1 里 native 命令写 stderr 会因为 $ErrorActionPreference=Stop 直接抛错
function Invoke-NativeCmd {
    param([string]$Exe, [string[]]$Arguments = @(), [string]$WorkingDir = "")

    $out = ""
    $code = -1
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "SilentlyContinue"
    try {
        if ($WorkingDir) { Push-Location -LiteralPath $WorkingDir }
        try {
            $out = (& $Exe @Arguments 2>&1 | Out-String)
            $code = $LASTEXITCODE
        } finally {
            if ($WorkingDir) { Pop-Location }
        }
    } catch {
        $code = -1
    } finally {
        $ErrorActionPreference = $prev
    }
    return @{ Output = $out; ExitCode = $code }
}

# 健康检查用 .NET 自带的请求器，不依赖 curl（Windows 上 curl.exe 的退出码和参数行为有版本差异）
function Get-HttpStatus {
    param([string]$Url, [int]$TimeoutSec = 5)

    $code = 0
    try {
        $req = [System.Net.HttpWebRequest]::Create($Url)
        $req.Method = "GET"
        $req.Timeout = $TimeoutSec * 1000
        $req.ReadWriteTimeout = $TimeoutSec * 1000
        $req.UserAgent = "homelab-deploy"
        $resp = $req.GetResponse()
        $code = [int]$resp.StatusCode
        $resp.Close()
    } catch [System.Net.WebException] {
        # 4xx/5xx 也会走到这里，但状态码是有效信息，要取出来
        $resp = $_.Exception.Response
        if ($resp) {
            try { $code = [int]$resp.StatusCode } catch { $code = 0 }
            try { $resp.Close() } catch { }
        } else {
            $code = 0
        }
    } catch {
        $code = 0
    }
    return $code
}

$Root = Get-Optional "HOMELAB_ROOT" ""
if (-not $Root) { $Root = "$env:USERPROFILE/homelab" }
$GatewayHttpPort = Get-Optional "GATEWAY_HTTP_PORT" "8082"

$DockerBin = Get-Optional "DOCKER_BIN" ""
if (-not $DockerBin) {
    $cmd = Get-Command docker -ErrorAction SilentlyContinue
    if ($cmd) { $DockerBin = $cmd.Source }
}
if (-not $DockerBin) {
    [Console]::Error.WriteLine("找不到 docker 命令。")
    [Console]::Error.WriteLine("桌面版 Docker 的命令行工具默认不在 PATH 里，在 homelab.env 里填 DOCKER_BIN 的绝对路径。")
    exit 1
}
$dockerOk = $false
if (Test-Path -LiteralPath $DockerBin) {
    $dockerOk = $true
} else {
    if (Get-Command $DockerBin -ErrorAction SilentlyContinue) { $dockerOk = $true }
}
if (-not $dockerOk) {
    [Console]::Error.WriteLine("homelab.env 里的 DOCKER_BIN 指向的文件不存在：$DockerBin")
    exit 1
}

# ---------------------------------------------------------------------------
# 找路由
# ---------------------------------------------------------------------------
# 渲染器按空白切分、只取前 4 列；这里多取第 5、6 列（产物路径、健康端点）。
# 路径里不能有空格。
$rows = @()
$routesText = [System.IO.File]::ReadAllText($RoutesFile, (New-Object System.Text.UTF8Encoding($false)))
foreach ($raw in ($routesText -split "`r?`n")) {
    $line = $raw
    $hashIdx = $line.IndexOf("#")
    if ($hashIdx -ge 0) { $line = $line.Substring(0, $hashIdx) }
    $line = ($line -replace '\s+', ' ').Trim()
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    $fields = @($line -split ' ' | Where-Object { $_ -ne '' })
    $rows += ,$fields
}

$route = $null
foreach ($fields in $rows) {
    if ($fields[1] -eq "${App}_backend" -or $fields[0] -eq "/${App}-api/" -or $fields[0] -eq "/${App}/") {
        $route = $fields
        break
    }
}

if ($null -eq $route) {
    [Console]::Error.WriteLine("routes.tsv 里没有 app「$App」的路由。可用的是：")
    foreach ($fields in $rows) {
        [Console]::Error.WriteLine("  " + $fields[1] + "（前缀 " + $fields[0] + "）")
    }
    exit 1
}

$Prefix = $route[0]
$Upstream = $route[1]
$Target = $route[2]
$Mode = $route[3]
$Artifact = ""
$Health = ""
if ($route.Count -gt 4) { $Artifact = $route[4] }
if ($route.Count -gt 5) { $Health = $route[5] }

if (-not $Artifact) {
    Die "routes.tsv 里 $Upstream 这行第 5 列（产物路径）没填，无法自动部署。先按 references/08-app.md 完成首次接入。"
}
if (-not $Health) {
    Die "routes.tsv 里 $Upstream 这行第 6 列（健康端点）没填，无法自动部署。填从网关访问的完整路径，例如 /${App}-api/healthz"
}

$colonIdx = $Target.IndexOf(":")
if ($colonIdx -lt 0) {
    Die "目标「$Target」没有端口，格式应该是 容器名:容器内端口"
}
$Container = $Target.Substring(0, $colonIdx)

if ($Container -eq "host.docker.internal" -or $Container -eq "localhost") {
    Die "目标「$Target」是宿主机上的原生服务，不是 compose 起的容器，本脚本管不了。手动重启服务后跑 scripts/verify-home-path.sh。"
}

# 产物路径：相对 $HOMELAB_ROOT 或绝对
if ($Artifact -match '^[A-Za-z]:[\\/]' -or $Artifact.StartsWith("/")) {
    $Dest = $Artifact
} else {
    $Dest = "$Root/$Artifact"
}
$AppDir = [System.IO.Path]::GetDirectoryName($Dest)
$BackupDir = "$AppDir/.deploy"
$Backup = "$BackupDir/previous-" + [System.IO.Path]::GetFileName($Dest)

$HealthUrl = "http://127.0.0.1:$GatewayHttpPort$Health"

# ---------------------------------------------------------------------------
# 找 compose 服务
# ---------------------------------------------------------------------------

$ComposeFile = "$AppDir/docker-compose.yml"
if (-not (Test-Path -LiteralPath $ComposeFile)) {
    Die "$AppDir 下没有 docker-compose.yml，这个 app 不像是按 templates/app/ 接进来的"
}

$svcRes = Invoke-NativeCmd -Exe $DockerBin -Arguments @("compose", "config", "--services") -WorkingDir $AppDir
$Services = @()
foreach ($l in ($svcRes.Output -split "`r?`n")) {
    $t = $l.Trim()
    if ($t) { $Services += $t }
}

$Service = ""
if ($Services -contains $Container) {
    $Service = $Container
} elseif ($Services.Count -eq 1) {
    $Service = $Services[0]
} else {
    Die "compose 里的服务名和容器名对不上：容器是 $Container，compose 服务是 [" + ($Services -join " ") + "]。把 compose 里的服务名改成和容器名一致。"
}

# ---------------------------------------------------------------------------
# 计划
# ---------------------------------------------------------------------------

if ($DryRun) {
    Step "部署计划（dry-run，不动任何东西）"
    Say ("  app        : " + $App)
    Say ("  路由       : " + $Prefix + "  →  " + $Upstream + "  →  " + $Target + "  （" + $Mode + "）")
    Say ("  新产物     : " + $Source)
    Say ("  部署位置   : " + $Dest)
    Say ("  回滚备份   : " + $Backup)
    Say ("  compose    : " + $ComposeFile + "  服务 " + $Service)
    Say ("  健康检查   : " + $HealthUrl)
    Say ("  超时       : " + $Timeout + "s")
    if (Test-Path -LiteralPath $Source) {
        Say "  新产物存在 ✓"
    } else {
        Say "  新产物不存在 ✗"
    }
    exit 0
}

# ---------------------------------------------------------------------------
# 真部署
# ---------------------------------------------------------------------------

$LogDir = "$Root/logs"
if (-not (Test-Path -LiteralPath $LogDir)) { New-Item -ItemType Directory -Force -Path $LogDir | Out-Null }
$LogFile = "$LogDir/deploy-$App-" + (Get-Date -Format "yyyyMMdd-HHmmss") + ".log"
$script:LogLines = New-Object System.Collections.ArrayList

function Write-Log {
    param([string]$Text)

    [void]$script:LogLines.Add($Text)
}

function Log-Say {
    param([string]$Text)
    Say $Text
    Write-Log $Text
}

function Log-Step {
    param([string]$Text)
    Step $Text
    Write-Log ("== " + $Text)
}

try {
    Log-Step "部署 $App"
    Log-Say ("时间：" + (Get-Date -Format "yyyy-MM-dd HH:mm:ss"))
    Log-Say ("日志：" + $LogFile)
    Log-Say ("新产物：" + $Source)
    Log-Say ("部署位置：" + $Dest)
    Log-Say ("健康检查：" + $HealthUrl)

    if (-not (Test-Path -LiteralPath $Source)) { Die "新产物不存在：$Source" }

    if (-not (Test-Path -LiteralPath $BackupDir)) { New-Item -ItemType Directory -Force -Path $BackupDir | Out-Null }

    # 换产物之前先备份，失败时才有得退。
    # 新产物和部署位置是同一个文件时，这次没有旧版可退——那就用上一次部署留下的备份。
    $srcAbs = [System.IO.Path]::GetFullPath($Source)
    $destAbs = [System.IO.Path]::GetFullPath($Dest)

    if ((Test-Path -LiteralPath $Dest) -and ($srcAbs -ne $destAbs)) {
        [System.IO.File]::Copy($Dest, $Backup, $true)
        Log-Say ("已备份旧产物 → " + $Backup)
    } else {
        Log-Say ("注意：新产物和部署位置是同一个文件，这次没有旧版可退（回滚会用上一次部署留下的 " + $Backup + "）")
    }

    [System.IO.File]::Copy($Source, $Dest, $true)
    Log-Say "已替换产物"

    function Invoke-Recreate {
        return Invoke-NativeCmd -Exe $DockerBin -Arguments @("compose", "up", "-d", "--force-recreate", $Service) -WorkingDir $AppDir
    }

    function Show-RecreateOutput {
        param($Res)

        $txt = $Res.Output.TrimEnd()
        if ($txt) { Write-Output $txt; Write-Log $txt }
    }

    Log-Step "重建容器"
    $res = Invoke-Recreate
    Show-RecreateOutput $res
    if ($res.ExitCode -ne 0) { Die "docker compose 重建失败" }

    Log-Step "等健康端点"
    $deadline = (Get-Date).AddSeconds($Timeout)
    $ok = $false
    $code = 0
    while ((Get-Date) -lt $deadline) {
        $code = Get-HttpStatus -Url $HealthUrl -TimeoutSec 5
        $state = (Invoke-NativeCmd -Exe $DockerBin -Arguments @("inspect", "-f", "{{.State.Status}}", $Container)).Output.Trim()
        if ($code -ge 200 -and $code -lt 300) {
            $ok = $true
            Log-Say ("健康检查通过：HTTP " + $code + "（容器状态 " + $state + "）")
            break
        }
        if ($state -eq "restarting") {
            Log-Say ("容器在反复重启，先看日志：" + $DockerBin + " logs --tail 50 " + $Container)
            break
        }
        Start-Sleep -Seconds 2
    }

    if (-not $ok) {
        Log-Say ("健康检查没通过（最后一次 HTTP " + $(if ($code -eq 0) { "无应答" } else { $code }) + "）")
        if (Test-Path -LiteralPath $Backup) {
            Log-Step "回滚"
            [System.IO.File]::Copy($Backup, $Dest, $true)
            $rb = Invoke-Recreate
            Show-RecreateOutput $rb
            Log-Say "已退回上一版产物并重建容器"
        } else {
            Log-Say ("没有备份可退（" + $Backup + " 不存在），产物保持现在的状态，需要你手动处理")
        }
        Log-Say ("排查顺序：" + $DockerBin + " logs --tail 100 " + $Container + " → 容器内自检 → routes.tsv 模式对不对 → 网关有没有重建")
        exit 1
    }

    Log-Step "完成"
    Log-Say ("app「" + $App + "」已更新并通过健康检查")
    exit 0
} finally {
    if ($script:LogLines.Count -gt 0) {
        try {
            $utf8 = New-Object System.Text.UTF8Encoding($false)
            [System.IO.File]::WriteAllText($LogFile, ($script:LogLines -join "`n") + "`n", $utf8)
        } catch { }
    }
}
