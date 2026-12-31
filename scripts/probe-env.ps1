#Requires -Version 5.1
<#
.SYNOPSIS
    环境探测：把 homelab.env 里能自动探测的项填好，剩下的列成待办（Windows 版）。

.DESCRIPTION
    与 scripts/probe-env.sh 一一对应，只是把探测手段换成 Windows 上真实存在的那一套
    （Get-NetRoute / Get-NetIPAddress / Get-NetTCPConnection / Get-CimInstance / powercfg）。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File scripts\probe-env.ps1
    powershell -ExecutionPolicy Bypass -File scripts\probe-env.ps1 -Write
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
    [Console]::Error.WriteLine("probe-env 内部错误: $msg")
    try { [Console]::Error.WriteLine("  第 $($_.InvocationInfo.ScriptLineNumber) 行: " + ([string]$_.InvocationInfo.Line).Trim()) } catch { }
    exit 1
}

# 5.1 默认不启用 TLS 1.2，https 查询会直接握手失败
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$KitDir = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot "..")).Path
if (-not $EnvFile) {
    if ($env:HOMELAB_ENV) { $EnvFile = $env:HOMELAB_ENV } else { $EnvFile = Join-Path $KitDir "homelab.env" }
}

# ---------------------------------------------------------------------------
# homelab.env 解析
# ---------------------------------------------------------------------------
# 只做 KEY=VALUE 的字面解析：不 Invoke-Expression、不 dot-source。
# 但值里允许 $VAR / ${VAR}，因为示例文件就是靠 $HOMELAB_ROOT 派生出 CERT_DIR 这类值的。
function Expand-HomelabValue {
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
if (Test-Path -LiteralPath $EnvFile) {
    # 显式按 UTF-8 读：5.1 默认按 ANSI 读，文件里的中文注释会变乱码
    $envText = [System.IO.File]::ReadAllText($EnvFile, (New-Object System.Text.UTF8Encoding($false)))
    foreach ($line in ($envText -split "`r?`n")) {
        if ($line -match '^\s*#') { continue }
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        if ($line -match '^\s*(?:export\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*)$') {
            $key = $matches[1]
            $val = $matches[2].Trim()
            # 外层引号去掉（COMPOSE_CMD="docker compose" 这种）
            if ($val.Length -ge 2) {
                $first = $val.Substring(0, 1)
                $lastQ = $val.Substring($val.Length - 1, 1)
                if (($first -eq '"' -and $lastQ -eq '"') -or ($first -eq "'" -and $lastQ -eq "'")) {
                    $val = $val.Substring(1, $val.Length - 2)
                }
            }
            $val = Expand-HomelabValue -Value $val -Table $cfg
            $cfg[$key] = $val
            # 写进程环境变量只是给后面的脚本用，失败也不该让探测崩掉
            try { Set-Item -Path "env:$key" -Value $val } catch { }
        }
    }
}

# ---------------------------------------------------------------------------
# 辅助函数
# ---------------------------------------------------------------------------
# 原生命令统一走这里：5.1 里 native 命令写 stderr 会因为 $ErrorActionPreference=Stop 直接抛错，
# 而 docker/powercfg 正常工作时 stderr 上是有输出的。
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

# powercfg 的输出是 UTF-16LE，不改编码读出来全是乱码
function Invoke-PowerCfg {
    param([string[]]$Arguments = @())

    $prevEnc = [Console]::OutputEncoding
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
    [Console]::OutputEncoding = [System.Text.Encoding]::Unicode
    try {
        $out = (& powercfg.exe @Arguments 2>$null | Out-String)
    } finally {
        [Console]::OutputEncoding = $prevEnc
        $ErrorActionPreference = $prev
    }
    return $out
}

function Set-EnvFileValue {
    param([string]$Path, [string]$Key, [string]$Value)

    # 空值不写：探测不到的东西保持原样，让人自己填
    if ([string]::IsNullOrEmpty($Value)) { return }

    $lines = @()
    if (Test-Path -LiteralPath $Path) { $lines = @(Get-Content -LiteralPath $Path) }
    $rx = "^" + [regex]::Escape($Key) + "="
    $found = $false
    for ($i = 0; $i -lt $lines.Count; $i++) {
        if ($lines[$i] -match $rx) {
            $lines[$i] = "$Key=$Value"
            $found = $true
        }
    }
    if (-not $found) { $lines += "$Key=$Value" }

    $utf8 = New-Object System.Text.UTF8Encoding($false)
    $text = ($lines -join "`n") + "`n"
    [System.IO.File]::WriteAllText($Path, $text, $utf8)
}

# ---------------------------------------------------------------------------
# 1. 操作系统
# ---------------------------------------------------------------------------
Write-Host "=== 操作系统 ==="
$OsName = "Windows"
$Arch = $env:PROCESSOR_ARCHITECTURE
try { $Arch = [System.Runtime.InteropServices.RuntimeInformation]::OSArchitecture.ToString() } catch { }
if (-not $Arch) { $Arch = $env:PROCESSOR_ARCHITEW6432 }
Write-Host "  系统: $OsName    架构: $Arch"
Write-Host "  → 用 scripts\*.ps1 与 templates\lan-dns\install-windows.ps1"

# ---------------------------------------------------------------------------
# 2. 默认网卡与局域网 IP
# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "=== 默认网卡与局域网 IP ==="
$LanIface = ""
$LanIp = ""
try {
    # 默认路由走哪块网卡：0.0.0.0/0 的那条
    $defRoute = Get-NetRoute -DestinationPrefix "0.0.0.0/0" -ErrorAction Stop |
        Sort-Object -Property RouteMetric | Select-Object -First 1
    if ($defRoute) {
        $LanIface = $defRoute.InterfaceAlias
        $addr = Get-NetIPAddress -InterfaceIndex $defRoute.InterfaceIndex -AddressFamily IPv4 -ErrorAction SilentlyContinue |
            Where-Object { $_.IPAddress -notlike "169.254.*" } | Select-Object -First 1
        if ($addr) { $LanIp = $addr.IPAddress }
    }
} catch { }
if (-not $LanIp) {
    # 兜底：找有网关的那张网卡
    try {
        $cfgNet = Get-NetIPConfiguration -ErrorAction Stop |
            Where-Object { $_.IPv4DefaultGateway } | Select-Object -First 1
        if ($cfgNet) {
            if (-not $LanIface) { $LanIface = $cfgNet.InterfaceAlias }
            $LanIp = $cfgNet.IPv4Address.IPAddress
        }
    } catch { }
}
if (-not $LanIp) {
    Write-Host "  取不到（可能没联网或网卡配置异常）"
} else {
    Write-Host "  网卡: $(if ($LanIface) { $LanIface } else { '?' })"
    Write-Host "  IP:   $LanIp"
    Write-Host "  ⚠ 这个值会漂。给这台机器设 DHCP 静态绑定，端口转发目标也用它。"
}

# ---------------------------------------------------------------------------
# 3. 公网出口 IP
# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "=== 公网出口 IP ==="
$PublicIp = ""
foreach ($u in @("https://myip.ipip.net", "http://ip.3322.net")) {
    if ($PublicIp) { break }
    try {
        $resp = Invoke-WebRequest -Uri $u -UseBasicParsing -TimeoutSec 8 -ErrorAction Stop
        $m = [regex]::Match([string]$resp.Content, '(\d{1,3}\.){3}\d{1,3}')
        if ($m.Success) { $PublicIp = $m.Value }
    } catch { }
}
if ($PublicIp) {
    Write-Host "  $PublicIp"
    Write-Host "  ⚠ 用境内服务查的。境外服务在这条线路上会显示透明代理的地址。"
} else {
    Write-Host "  取不到"
}

# ---------------------------------------------------------------------------
# 4. 容器运行时
# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "=== 容器运行时 ==="
$DockerBin = ""
$dockerCandidates = @()
if ($env:ProgramFiles) { $dockerCandidates += (Join-Path $env:ProgramFiles "Docker\Docker\resources\bin\docker.exe") }
if ($env:ProgramData) { $dockerCandidates += (Join-Path $env:ProgramData "DockerDesktop\version-bin\docker.exe") }
$dockerCandidates += @("C:\Program Files\Docker\Docker\resources\bin\docker.exe", "C:\ProgramData\DockerDesktop\version-bin\docker.exe")
foreach ($c in $dockerCandidates) {
    if ($DockerBin) { break }
    if (Test-Path -LiteralPath $c) { $DockerBin = $c }
}
if (-not $DockerBin) {
    $cmd = Get-Command docker.exe -ErrorAction SilentlyContinue
    if ($cmd) { $DockerBin = $cmd.Source }
}
if ($DockerBin) {
    Write-Host "  CLI: $DockerBin"
    $info = Invoke-NativeCmd -Exe $DockerBin -Arguments @("info")
    if ($info.ExitCode -eq 0) {
        Write-Host "  引擎: 在跑"
    } else {
        Write-Host "  ⚠ 引擎没跑（桌面版 Docker 没启动？）"
    }
    Write-Host "  已发布的端口："
    $ps = Invoke-NativeCmd -Exe $DockerBin -Arguments @("ps", "--format", "    {{.Names}}`t{{.Ports}}")
    if ($ps.Output.Trim()) {
        foreach ($line in ($ps.Output -split "`r?`n")) {
            if ($line.Trim()) { Write-Host "  $line" }
        }
    }
} else {
    Write-Host "  没找到 docker CLI"
}

# ---------------------------------------------------------------------------
# 5. 监听中的端口
# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "=== 监听中的端口 ==="
try {
    $ports = Get-NetTCPConnection -State Listen -ErrorAction Stop |
        Select-Object -ExpandProperty LocalPort -Unique | Sort-Object
    if ($ports) { Write-Host ("  " + (($ports | ForEach-Object { [string]$_ }) -join " ")) }
} catch { }

# ---------------------------------------------------------------------------
# 6. 磁盘与内存
# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "=== 磁盘与内存 ==="
try {
    $drive = $env:SystemDrive
    if (-not $drive) { $drive = "C:" }
    $d = Get-PSDrive -Name $drive.TrimEnd(':') -ErrorAction Stop
    Write-Host ("  磁盘可用: " + [math]::Round($d.Free / 1GB, 1) + " GB（已用 " + [math]::Round($d.Used / 1GB, 1) + " GB）")
} catch { }
try {
    $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction Stop
    Write-Host ("  内存: " + [math]::Round($cs.TotalPhysicalMemory / 1GB, 0) + " GB")
} catch { }

# ---------------------------------------------------------------------------
# 7. 已有的反向代理 / 隧道
# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "=== 已有的反向代理 / 隧道 ==="
try {
    $procs = Get-Process -ErrorAction SilentlyContinue |
        Where-Object { $_.ProcessName -match 'nginx|caddy|traefik|cloudflared' }
    $n = 0
    foreach ($p in $procs) {
        if ($n -ge 10) { break }
        Write-Host "  $($p.ProcessName) $($p.Path)"
        $n++
    }
} catch { }

# ---------------------------------------------------------------------------
# 8. 电源与睡眠
# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "=== 电源与睡眠 ==="
try {
    # 睡眠时长：pmset 在 macOS 上管的"谁在顶睡眠"，Windows 上对应的是电源计划里的休眠超时
    $pow = Invoke-PowerCfg -Arguments @("/query", "SCHEME_CURRENT", "SUB_SLEEP")
    foreach ($line in ($pow -split "`r?`n")) {
        if ($line -match '休眠|睡眠|Sleep|Hibernate') { Write-Host "  $($line.Trim())" }
    }
} catch { }
try {
    $powA = Invoke-PowerCfg -Arguments @("/a")
    foreach ($line in ($powA -split "`r?`n")) {
        if ($line -match '快速启动|Fast startup') {
            Write-Host "  $($line.Trim())"
            Write-Host "  ⚠ 快速启动开着时，断电后无人值守恢复做不到（卡在登录界面）"
        }
    }
} catch { }
try {
    # 全盘加密：BitLocker 的状态决定了断电后能不能自己起来
    $bl = Get-BitLockerVolume -ErrorAction Stop | Where-Object { $_.MountPoint -like "C:*" }
    if ($bl) {
        Write-Host "  BitLocker: $($bl.ProtectionStatus)"
        if ($bl.ProtectionStatus -ne "Off") {
            Write-Host "  ⚠ 磁盘加密开着时，断电后无人值守恢复做不到（卡在解锁界面）"
        }
    }
} catch { }
try {
    # 断电后自动开机是 BIOS/UEFI 里的选项，Windows 侧读不到，只能提示
    Write-Host "  断电后自动开机：BIOS/UEFI 里的 Restore on AC Power Loss，脚本读不到"
} catch { }
try {
    $reg = Get-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon" -ErrorAction Stop
    if ($reg.AutoAdminLogon -eq 1) {
        Write-Host "  自动登录: 开（用户 $($reg.DefaultUserName)）"
        Write-Host "  ⚠ 自动登录开着意味着任何能碰到这台机器屏幕的人都能进桌面（凭据都在里面）"
    } else {
        Write-Host "  自动登录: 未设置"
    }
} catch { }

# ---------------------------------------------------------------------------
# 9. 需要你决定的
# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "=== 需要你决定的（无法自动探测） ==="
$todo = @(
    "  [ ] 有域名吗？NS 托管在哪家 DNS？          → DOMAIN / DNS_PROVIDER",
    "  [ ] 家里是几层 NAT？（光猫+路由器=2层）        → SPLIT_DNS_ENABLED",
    "  [ ] 路由器型号和后台管理地址？                → 端口映射怎么配",
    "  [ ] 用自建直连还是 Cloudflare Tunnel？         → ENTRY_MODE",
    "  [ ] 公网 IP 是动态的吗？                      → 要不要 DDNS",
    "  [ ] 80/443 从外面通不通？                     → TLS_MODE",
    "  [ ] 打算跑哪些应用？各自的前缀和端口？        → routes.tsv",
    "  [ ] 有异地备份目标吗？                        → BACKUP_*",
    "  [ ] 磁盘全盘加密开了吗？                      → 能不能做无人值守"
)
foreach ($t in $todo) { Write-Host $t }

# ---------------------------------------------------------------------------
# 10. 写回 homelab.env
# ---------------------------------------------------------------------------
if ($Write) {
    if (-not (Test-Path -LiteralPath $EnvFile)) {
        Copy-Item -LiteralPath (Join-Path $KitDir "templates\homelab.env.example") -Destination $EnvFile
        Write-Host ""
        Write-Host "已创建 $EnvFile"
    }
    # 原脚本用 sed -i.bak，留一份备份，改坏了能退回去
    if (Test-Path -LiteralPath $EnvFile) {
        Copy-Item -LiteralPath $EnvFile -Destination ($EnvFile + ".bak") -Force
    }
    Set-EnvFileValue -Path $EnvFile -Key "OS" -Value "windows"
    Set-EnvFileValue -Path $EnvFile -Key "LAN_IFACE" -Value $LanIface
    Set-EnvFileValue -Path $EnvFile -Key "LAN_IP" -Value $LanIp
    Set-EnvFileValue -Path $EnvFile -Key "PUBLIC_IP" -Value $PublicIp
    Set-EnvFileValue -Path $EnvFile -Key "DOCKER_BIN" -Value $DockerBin
    Write-Host "已写入探测到的值：OS / LAN_IFACE / LAN_IP / PUBLIC_IP / DOCKER_BIN"
    Write-Host "剩下的 TODO 手工填。$EnvFile"
}
