#Requires -Version 5.1
<#
.SYNOPSIS
    前置条件盘点（Windows 版）：把「缺什么」分成自己能补的（A）、必须用户配合的（B）、
    有替代的（C），并给出每一项的判定结果。

.DESCRIPTION
    与 scripts/prereq-check.sh 一一对应。
    输出是 markdown，可以直接粘进 templates/prereq-checklist.template.md。
    注意：正文走 Write-Output（不是 Write-Host），这样 `> 文件` 才能重定向。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File scripts\prereq-check.ps1
    powershell -ExecutionPolicy Bypass -File scripts\prereq-check.ps1 -Write
#>
[CmdletBinding()]
param(
    [switch]$Write,
    [string]$EnvFile = ""
)

$ErrorActionPreference = "Stop"

# 输出被重定向到文件时按 UTF-8 写：中文 Windows 默认代码页是 936，
# 不改的话父进程按 UTF-8 读回来全是乱码
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }

# 任何没接住的错误都打印成一行人话，别只留一个退出码
trap {
    $msg = ""
    try { $msg = [string]$_.Exception.Message } catch { }
    [Console]::Error.WriteLine("prereq-check 内部错误: $msg")
    try { [Console]::Error.WriteLine("  第 $($_.InvocationInfo.ScriptLineNumber) 行: " + ([string]$_.InvocationInfo.Line).Trim()) } catch { }
    exit 1
}

$KitDir = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot "..")).Path
if (-not $EnvFile) {
    if ($env:HOMELAB_ENV) { $EnvFile = $env:HOMELAB_ENV } else { $EnvFile = Join-Path $KitDir "homelab.env" }
}
$OutFile = Join-Path $KitDir "prereq-checklist.md"

# ---------------------------------------------------------------------------
# homelab.env 解析（只做字面解析，不 Invoke-Expression）
# ---------------------------------------------------------------------------
$cfg = @{}
if (Test-Path -LiteralPath $EnvFile) {
    # 显式按 UTF-8 读：5.1 默认按 ANSI 读，文件里的中文注释会变乱码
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
            $cfg[$key] = $val
            # 写进程环境变量只是给后面的脚本用，失败也不该让盘点崩掉
            try { Set-Item -Path "env:$key" -Value $val } catch { }
        }
    }
}

function Get-Cfg {
    param([string]$Key, [string]$Default = "")
    if ($cfg.ContainsKey($Key) -and -not [string]::IsNullOrEmpty($cfg[$Key])) { return [string]$cfg[$Key] }
    return $Default
}

function Invoke-NativeCmd {
    param([string]$Exe, [string[]]$Arguments = @())
    $out = ""
    $code = -1
    $prev = $ErrorActionPreference
    # SilentlyContinue 而不是 Continue：5.1 里 native 命令写 stderr 会生成错误记录，
    # EAP=Stop 时它会变成终止性错误，把整个脚本带崩
    $ErrorActionPreference = "SilentlyContinue"
    try {
        $out = (& $Exe @Arguments 2>$null | Out-String)
        $code = $LASTEXITCODE
    } catch {
        $code = -1
    } finally {
        $ErrorActionPreference = $prev
    }
    return @{ Output = $out; ExitCode = $code }
}

$script:ARows = New-Object System.Collections.ArrayList
$script:AOk = 0
$script:AMiss = 0

function Add-Row {
    param([string]$Name, [string]$Status, [string]$Detail)
    [void]$script:ARows.Add("| $Name | $Status | $Detail |")
    if ($Status -eq ([char]0x2705)) { $script:AOk++ } else { $script:AMiss++ }
}

# ---------------------------------------------------------------------------
# A 类：自己能补
# ---------------------------------------------------------------------------

# 1) Docker
$DockerBin = Get-Cfg "DOCKER_BIN"
if (-not $DockerBin) {
    $candidates = @()
    if ($env:ProgramFiles) { $candidates += (Join-Path $env:ProgramFiles "Docker\Docker\resources\bin\docker.exe") }
    if ($env:ProgramData) { $candidates += (Join-Path $env:ProgramData "DockerDesktop\version-bin\docker.exe") }
    foreach ($c in $candidates) {
        if (Test-Path -LiteralPath $c) { $DockerBin = $c; break }
    }
}
if (-not $DockerBin) {
    $cmd = Get-Command docker.exe -ErrorAction SilentlyContinue
    if ($cmd) { $DockerBin = $cmd.Source }
}
if (-not $DockerBin) {
    Add-Row "Docker 运行时" ([char]0x274C) "没找到 CLI —— Windows: 官方 Docker Desktop 安装包；装完在 Start 里启动一次"
} else {
    $info = Invoke-NativeCmd -Exe $DockerBin -Arguments @("info")
    if ($info.ExitCode -ne 0) {
        Add-Row "Docker 引擎" ([char]0x274C) "CLI 在 $DockerBin，但引擎没响应 —— Docker Desktop 是 GUI 应用，得手动启动过"
    } else {
        Add-Row "Docker 运行时" ([char]0x2705) "docker info 通过（$DockerBin）"
    }
}

# 2) Go（编 lan-dns 用）
$goCmd = Get-Command go.exe -ErrorAction SilentlyContinue
if ($goCmd) {
    $goVer = Invoke-NativeCmd -Exe $goCmd.Source -Arguments @("version")
    Add-Row "Go 工具链" ([char]0x2705) ($goVer.Output.Trim())
} else {
    Add-Row "Go 工具链" ([char]0x274C) "没装 —— lan-dns 需要 Go 1.21+；官方 msi 或 winget install GoLang.Go"
}

# 3) MySQL
$MySqlBin = ""
$myHome = Get-Cfg "MYSQL_HOME"
if ($myHome) { $MySqlBin = (Join-Path $myHome "bin\mysql.exe") }
# 5.1 的 Test-Path 不接受空字符串（会抛参数绑定错误，把整个脚本带崩），
# 所以空路径要先短路掉
if ($MySqlBin -and -not (Test-Path -LiteralPath $MySqlBin)) {
    $myCmd = Get-Command mysql.exe -ErrorAction SilentlyContinue
    if ($myCmd) { $MySqlBin = $myCmd.Source }
}
if (-not $MySqlBin) {
    Add-Row "MySQL" ([char]0x274C) "没找到 —— 官方 zip 版解到 C:\ProgramData\homelab，再用 mysqld --install 注册成服务"
} else {
    $q = Invoke-NativeCmd -Exe $MySqlBin -Arguments @("-e", "select 1")
    if ($q.ExitCode -eq 0) {
        Add-Row "MySQL" ([char]0x2705) "select 1 通过（$MySqlBin）"
    } else {
        Add-Row "MySQL" ([char]0x274C) "客户端在但连不上 —— 确认服务在跑、端口/默认文件对得上"
    }
}

# 4) acme.sh（Windows 上要靠 WSL 或 Git Bash）
$wslCmd = Get-Command wsl.exe -ErrorAction SilentlyContinue
$bashCmd = Get-Command bash.exe -ErrorAction SilentlyContinue
if (-not $wslCmd -and -not $bashCmd) {
    Add-Row "acme.sh" ([char]0x274C) "没装 —— Windows 上要装 WSL 或 Git Bash 再跑 acme.sh：curl https://get.acme.sh \| sh -s email=<你的邮箱>"
} else {
    $hasAcme = $false
    if ($wslCmd) {
        $w = Invoke-NativeCmd -Exe $wslCmd.Source -Arguments @("which", "acme.sh")
        if ($w.ExitCode -eq 0 -and $w.Output.Trim()) { $hasAcme = $true }
    }
    if (-not $hasAcme -and $bashCmd) {
        $b = Invoke-NativeCmd -Exe $bashCmd.Source -Arguments @("-lc", "command -v acme.sh")
        if ($b.ExitCode -eq 0 -and $b.Output.Trim()) { $hasAcme = $true }
    }
    if ($hasAcme) {
        Add-Row "acme.sh" ([char]0x2705) "已安装（WSL / Git Bash）"
    } else {
        Add-Row "acme.sh" ([char]0x274C) "WSL / Git Bash 里没装 —— curl https://get.acme.sh \| sh -s email=<你的邮箱>，签完把证书拷回 Windows 给 nginx 用"
    }
}

# 5) python3（DDNS 脚本要）
$pyBin = ""
foreach ($cand in @("python3.exe", "python.exe")) {
    $c = Get-Command $cand -ErrorAction SilentlyContinue
    if ($c) { $pyBin = $c.Source; break }
}
if (-not $pyBin) {
    Add-Row "python3" ([char]0x274C) "没装 —— DDNS 更新脚本要它（公网 IP 变了靠它改 DNS 记录）；winget install Python.Python.3 或官方安装包"
} else {
    $pv = Invoke-NativeCmd -Exe $pyBin -Arguments @("--version")
    Add-Row "python3" ([char]0x2705) $pv.Output.Trim()
}

# 6) cloudflared（只有 tunnel 模式要）
if ((Get-Cfg "ENTRY_MODE" "direct") -eq "tunnel") {
    $cf = Get-Command cloudflared.exe -ErrorAction SilentlyContinue
    if ($cf) {
        $cv = Invoke-NativeCmd -Exe $cf.Source -Arguments @("--version")
        Add-Row "cloudflared" ([char]0x2705) $cv.Output.Trim()
    } else {
        Add-Row "cloudflared" ([char]0x274C) "没装 —— tunnel 模式要它当客户端：官方安装包；装完还要 cloudflared tunnel login，在浏览器里授权"
    }
}

# 7) 共享网络
if ($DockerBin) {
    $nets = Invoke-NativeCmd -Exe $DockerBin -Arguments @("network", "ls")
    if ($nets.Output -match 'homelab-net') {
        Add-Row "共享网络 homelab-net" ([char]0x2705) "docker network ls 里有"
    } else {
        Add-Row "共享网络 homelab-net" ([char]0x274C) "docker network create homelab-net（只建一次，所有 compose 用 external: true）"
    }
} else {
    Add-Row "共享网络 homelab-net" ([char]0x274C) "docker network create homelab-net（Docker 还没起来，先把 Docker 装好）"
}

# 8) 运行目录
$Root = Get-Cfg "HOMELAB_ROOT"
if (-not $Root) { $Root = "C:/ProgramData/homelab" }
# 用字符串拼接而不是 Join-Path：HOMELAB_ROOT 可能是 "C:/ProgramData/homelab" 这种
# 带盘符的路径，Join-Path 会去解析那个盘符，在没有该盘符的系统上直接抛错。
$RootTrimmed = $Root.TrimEnd('/', '\')
$missing = @()
foreach ($d in @("gateway", "apps", "config", "data", "logs", "scripts")) {
    if (-not (Test-Path -LiteralPath "$RootTrimmed/$d")) { $missing += $d }
}
if ($missing.Count -eq 0) {
    Add-Row "运行目录" ([char]0x2705) "$Root 下 6 个目录都在"
} else {
    Add-Row "运行目录" ([char]0x274C) ("缺: " + ($missing -join " ") + " —— New-Item -ItemType Directory 逐个建出来")
}

# 9) 配置文件
if (Test-Path -LiteralPath $EnvFile) {
    $todoCount = @((Get-Content -LiteralPath $EnvFile) | Where-Object { $_ -match 'TODO' }).Count
    if ($todoCount -eq 0) {
        Add-Row "homelab.env" ([char]0x2705) "存在且没有 TODO"
    } else {
        Add-Row "homelab.env" ([char]0x274C) "还有 $todoCount 处 TODO —— 全部填完再往下走"
    }
} else {
    Add-Row "homelab.env" ([char]0x274C) "不存在 —— Copy-Item templates\homelab.env.example homelab.env"
}

# ---------------------------------------------------------------------------
# B 类：用户配合
# ---------------------------------------------------------------------------
$BItems = New-Object System.Collections.ArrayList
function Add-BItem { param([string]$Text) [void]$script:BItems.Add($Text) }

if (-not (Get-Cfg "DOMAIN")) {
    Add-BItem "**域名** —— 证书、DNS 记录、客户端地址都要它。注册一个便宜、支持改 NS 的域名；注册后先把 NS 指到 Cloudflare（``dig NS <域名>`` 能查到才算好）。"
}
if (-not (Get-Cfg "PUBLIC_IP")) {
    Add-BItem "**公网 IP** —— 用境内服务查（myip.ipip.net / ip.3322.net），境外服务在这条线路上会显示透明代理的地址。"
}
if (-not (Get-Cfg "LAN_IP")) {
    Add-BItem "**本机局域网 IP** —— 默认路由那张网卡的地址。拿它去路由器做端口映射和 DHCP 静态绑定。"
}
if ((Get-Cfg "TLS_MODE" "letsencrypt-dns01") -eq "letsencrypt-dns01" -and -not (Get-Cfg "CF_Token")) {
    Add-BItem "**Cloudflare 账号** —— 签证书（DNS-01）、DDNS 自动更新 IP、备用隧道入口都要用它。要邮箱注册，可能要 2FA；在 Dashboard 里加站点，等域名状态变成 Active。"
    Add-BItem "**DNS API Token** —— 给 Agent 用的「DNS 机器人钥匙」，用来写证书的 TXT 记录和 DDNS 的 A 记录。在 DNS 服务商后台建，权限只要 Zone:DNS:Edit + Zone:Zone:Read，范围只给这一个域名，不要 Global。填进 homelab.env 的 CF_Token。"
}
if (-not (Get-Cfg "ENTRY_MODE")) {
    Add-BItem "**入口方案** —— 自建直连（direct）还是 Cloudflare Tunnel（tunnel）：有域名且 443 通选 direct，没有域名或 80/443 被封选 tunnel。"
}
$isAdmin = $false
try {
    $ident = [Security.Principal.WindowsIdentity]::GetCurrent()
    $princ = New-Object Security.Principal.WindowsPrincipal($ident)
    $isAdmin = $princ.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
} catch { }
if (-not $isAdmin) {
    Add-BItem "**管理员权限** —— 绑 53 端口、装系统服务/计划任务、放防火墙规则都要提权。密码你自己在终端里输，Agent 不代输；macOS 用 sudo，Windows 用「以管理员身份运行」的 PowerShell。"
}

Add-BItem "**路由器 / 光猫后台** —— 端口映射要在后台配。先试机身标签上的默认密码，登录后改掉默认密码；改完把「公网端口 → 内网 IP:网关端口」这条规则存上。"
Add-BItem "**80/443 从外面通不通** —— 用手机流量（关 Wi-Fi）访问 http://<域名> 和 https://<域名>，把结论告诉 Agent，它决定 TLS_MODE。"
Add-BItem "**从外面访问一次** —— 验收必须从家外面打一次，在家里 Wi-Fi 上测不作数。手机流量（关 Wi-Fi）访问一次；或用免注册的多地测速服务。"

# ---------------------------------------------------------------------------
# C 类：降级
# ---------------------------------------------------------------------------
$CFallback = @(
    "| 缺什么 | 替代 | 代价 |",
    "|---|---|---|",
    "| 域名 | Cloudflare Tunnel 临时域名 / 自签证书 + IP 访问 | 临时域名会变；自签证书客户端要手动信任 |",
    "| 没有 Cloudflare 账号 | 阿里云 / 腾讯云 DNS API，或 HTTP-01 | 要另开一家账号；HTTP-01 要求 80 端口对外通 |",
    "| 公网 IP（CGNAT） | 只能走 Cloudflare Tunnel | 流量经过第三方边缘，隧道断了就全断 |",
    "| 路由器后台密码 | 用户自己配，或改走隧道（不需要端口映射） | 隧道方案少了端口映射这一层确定性 |"
)

# ---------------------------------------------------------------------------
# 输出
# ---------------------------------------------------------------------------
$lines = New-Object System.Collections.ArrayList
[void]$lines.Add("## 一、Agent 已自动补齐")
[void]$lines.Add("")
[void]$lines.Add("| 项目 | 状态 | 判定 |")
[void]$lines.Add("|---|---|---|")
foreach ($r in $script:ARows) { [void]$lines.Add($r) }
[void]$lines.Add("")
[void]$lines.Add("## 二、需要你配合")
[void]$lines.Add("")
if ($BItems.Count -eq 0) {
    [void]$lines.Add("（配置里的必需项都齐了。）")
} else {
    $i = 1
    foreach ($it in $BItems) { [void]$lines.Add("$i. $it"); $i++ }
}
[void]$lines.Add("")
[void]$lines.Add("## 三、降级方案")
[void]$lines.Add("")
foreach ($c in $CFallback) { [void]$lines.Add($c) }
[void]$lines.Add("")
[void]$lines.Add("---")
[void]$lines.Add("A 类已就绪 $($script:AOk) 项，待补 $($script:AMiss) 项；B 类待问 $($BItems.Count) 项。")
[void]$lines.Add("A 类请直接装完并自检；B 类一次性问出去，同时继续做不依赖它们的部分。")

if ($Write) {
    $header = @(
        "# 前置条件清单",
        "",
        "> 生成时间：$(Get-Date -Format 'yyyy-MM-dd HH:mm')    机器：Windows/$env:PROCESSOR_ARCHITECTURE",
        "> 配置来源：$EnvFile",
        ""
    )
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($OutFile, (($header + $lines) -join "`n") + "`n", $utf8)
    Write-Host "已写入 $OutFile"
} else {
    foreach ($l in $lines) { Write-Output $l }
}
