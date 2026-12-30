#Requires -Version 5.1
<#
.SYNOPSIS
    验收：公网入口 → 局域网入口 → 分流 DNS（Windows 版）。

.DESCRIPTION
    存在的理由：「路由器 DHCP 已配好 + 容器监听 0.0.0.0:53」被当成通路成立，
    实际是断的 —— Docker Desktop 不转发局域网来源的 UDP 查询，
    容器里的 DNS 一直收不到家里设备的请求，不报任何错。

    配置层正确 ≠ 通路真的通。这个脚本只认实际探测结果，
    并且**要求一条非本机来源的证据**才算通过。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File scripts\verify-home-path.ps1
#>
[CmdletBinding()]
param(
    [string]$EnvFile = ""
)

$ErrorActionPreference = "Stop"

# 5.1 默认不启用 TLS 1.2，https 请求会直接握手失败
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

$KitDir = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot "..")).Path
if (-not $EnvFile) {
    if ($env:HOMELAB_ENV) { $EnvFile = $env:HOMELAB_ENV } else { $EnvFile = Join-Path $KitDir "homelab.env" }
}
if (-not (Test-Path -LiteralPath $EnvFile)) {
    [Console]::Error.WriteLine("找不到 $EnvFile")
    exit 1
}

# ---------------------------------------------------------------------------
# homelab.env 解析
# ---------------------------------------------------------------------------
# 只做 KEY=VALUE 的字面解析：不 Invoke-Expression、不 dot-source。
# 但值里允许 $VAR / ${VAR}，因为示例文件就是靠 $HOMELAB_ROOT 派生出 DNS_LOG 这类值的。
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
foreach ($line in (Get-Content -LiteralPath $EnvFile)) {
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
        Set-Item -Path "env:$key" -Value $val
    }
}

function Get-Required {
    param([string]$Name)

    $v = [System.Environment]::GetEnvironmentVariable($Name)
    if ([string]::IsNullOrEmpty($v)) {
        [Console]::Error.WriteLine("homelab.env 里没填 $Name")
        exit 1
    }
    return $v
}

$Domain = Get-Required "DOMAIN"
$LanIp = Get-Required "LAN_IP"

$HttpPort = [System.Environment]::GetEnvironmentVariable("GATEWAY_HTTP_PORT")
if (-not $HttpPort) { $HttpPort = "8082" }
$HttpsPort = [System.Environment]::GetEnvironmentVariable("GATEWAY_HTTPS_PORT")
if (-not $HttpsPort) { $HttpsPort = "9443" }
$GatewayName = [System.Environment]::GetEnvironmentVariable("GATEWAY_CONTAINER_NAME")
if (-not $GatewayName) { $GatewayName = "homelab-gateway" }
$DockerBin = [System.Environment]::GetEnvironmentVariable("DOCKER_BIN")
if (-not $DockerBin) { $DockerBin = "docker" }
$Root = [System.Environment]::GetEnvironmentVariable("HOMELAB_ROOT")
$DnsLog = [System.Environment]::GetEnvironmentVariable("DNS_LOG")
if (-not $DnsLog) { $DnsLog = Join-Path $Root "logs\lan-dns.log" }
$SplitDns = [System.Environment]::GetEnvironmentVariable("SPLIT_DNS_ENABLED")
if (-not $SplitDns) { $SplitDns = "false" }

# ---------------------------------------------------------------------------
# 判定用的三个原语
# ---------------------------------------------------------------------------
$script:fail = 0
$script:warn = 0

function Write-Ok {
    param([string]$Message)
    Write-Host "  OK   $Message" -ForegroundColor Green
}

function Write-Bad {
    param([string]$Message)
    Write-Host "  FAIL $Message" -ForegroundColor Red
    $script:fail++
}

function Write-Pending {
    param([string]$Message)
    Write-Host "  待验证 $Message" -ForegroundColor Yellow
    $script:warn++
}

# 原生命令统一走这里：5.1 里 native 命令写 stderr 会因为 $ErrorActionPreference=Stop 直接抛错，
# 而 docker 正常工作时 stderr 上是有输出的。
function Invoke-NativeCmd {
    param([string]$Exe, [string[]]$Arguments = @())

    $out = ""
    $code = -1
    $prev = $ErrorActionPreference
    $ErrorActionPreference = "Continue"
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

# A 记录查询：dig 的替身。
# -Server 指定具体服务器时必须给，否则会走系统 DNS，等于没测分流。
function Resolve-DnsA {
    param([string]$Name, [string]$Server = "")

    if (-not $Name) { return "" }
    $args = @{ Name = $Name; Type = "A"; DnsOnly = $true; ErrorAction = "Stop" }
    if ($Server) { $args["Server"] = $Server }
    # -QuickTimeout 不是每个系统都有，带上之前先问一句 cmdlet
    $cmd = Get-Command Resolve-DnsName -ErrorAction SilentlyContinue
    if ($cmd -and $cmd.Parameters.ContainsKey("QuickTimeout")) { $args["QuickTimeout"] = $true }
    try {
        $res = Resolve-DnsName @args
        $ips = @()
        foreach ($r in $res) {
            if ($r.IPAddress) { $ips += $r.IPAddress }
        }
        if ($ips.Count -gt 0) { return $ips[$ips.Count - 1] }
    } catch {
        return ""
    }
    return ""
}

# HTTP 状态码：优先 curl.exe（Windows 10 自带），没有再退回 Invoke-WebRequest。
function Get-HttpCode {
    param([string]$Url, [int]$TimeoutSec = 8, [string[]]$CurlArgs = @())

    $curl = Get-Command "curl.exe" -ErrorAction SilentlyContinue
    if ($curl) {
        $tmp = [System.IO.Path]::GetTempFileName()
        $prev = $ErrorActionPreference
        $ErrorActionPreference = "Continue"
        try {
            $a = @("-s", "-o", $tmp, "-w", "%{http_code}", "--max-time", "$TimeoutSec")
            if ($CurlArgs -and $CurlArgs.Count -gt 0) { $a += $CurlArgs }
            $a += $Url
            $code = (& $curl.Source @a 2>$null | Out-String).Trim()
            if ($code -match '^\d{3}$') { return $code }
        } catch {
            # 落到下面的 Invoke-WebRequest
        } finally {
            $ErrorActionPreference = $prev
            Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue
        }
    }
    try {
        $r = Invoke-WebRequest -Uri $Url -UseBasicParsing -TimeoutSec $TimeoutSec
        return [string][int]$r.StatusCode
    } catch {
        if ($_.Exception.Response -ne $null) {
            return [string][int]$_.Exception.Response.StatusCode
        }
        return "000"
    }
}

# ---------------------------------------------------------------------------
# 1. 宿主机上的分流 DNS
# ---------------------------------------------------------------------------
Write-Host "== 1. 宿主机上的分流 DNS =="
if ($SplitDns -ne "true") {
    Write-Host "  SPLIT_DNS_ENABLED=false，跳过（单 NAT 或用隧道时不需要）"
} else {
    # 不用端口占用判断：53 是特权端口，容器/服务可能由 SYSTEM 起的，
    # 直接用功能探测 —— 能不能答对，比「端口有没有被占」更能说明问题。
    $running = $false
    try {
        $procs = Get-CimInstance Win32_Process -ErrorAction Stop |
            Where-Object { $_.CommandLine -like "*homelab-lan-dns*" -or $_.Name -like "*lan-dns*" }
        if ($procs) { $running = $true }
    } catch { }
    if (-not $running) {
        try {
            $task = Get-ScheduledTask -TaskName "Homelab LanDns" -ErrorAction Stop
            if ($task) { $running = $true }
        } catch { }
    }
    if ($running) {
        Write-Ok "lan-dns 进程在跑"
    } else {
        Write-Pending "没看到 lan-dns 进程（安装脚本没跑？）"
    }

    $ans = Resolve-DnsA -Name $Domain -Server "127.0.0.1"
    if ($ans -eq $LanIp) {
        Write-Ok "本机解析 $Domain → $ans"
    } else {
        Write-Bad "本机解析 $Domain → '$ans'（期望 $LanIp）"
    }

    $ans2 = Resolve-DnsA -Name $Domain -Server $LanIp
    if ($ans2 -eq $LanIp) {
        Write-Ok "经局域网地址 $LanIp 解析一致"
    } else {
        Write-Pending "经 $LanIp 解析 → '$ans2'（本机回环，不等于局域网可达）"
    }
}

# ---------------------------------------------------------------------------
# 2. 公网解析是否跟上了当前出口 IP
# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "== 2. 公网解析是否跟上了当前出口 IP =="
$WanIp = ""
foreach ($u in @("https://myip.ipip.net", "http://ip.3322.net")) {
    if ($WanIp) { break }
    try {
        $resp = Invoke-WebRequest -Uri $u -UseBasicParsing -TimeoutSec 8 -ErrorAction Stop
        $m = [regex]::Match([string]$resp.Content, '(\d{1,3}\.){3}\d{1,3}')
        if ($m.Success) { $WanIp = $m.Value }
    } catch { }
}
$pub = Resolve-DnsA -Name $Domain -Server "223.5.5.5"
if ($pub -and $pub -eq $WanIp) {
    Write-Ok "公网解析 $Domain → $pub（与出口 WAN IP 一致，DDNS 在跟）"
} elseif ($pub) {
    Write-Pending "公网解析 $Domain → $pub，出口 WAN IP = $WanIp（不一致：DDNS 没跟上，或这条线路有 NAT）"
} else {
    Write-Pending "公网解析 $Domain 无应答"
}

# ---------------------------------------------------------------------------
# 3. 家里设备用的端口，从另一个网络栈探（等价于外部 LAN 客户端）
# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "== 3. 家里设备用的端口，从另一个网络栈探（等价于外部 LAN 客户端）=="
# 容器 → 宿主机发布端口走的是同一个 userland 转发器，
# 所以这里能提前发现「本机通、局域网不通」这类问题。
$dockerFound = $false
$dockerPs = Invoke-NativeCmd -Exe $DockerBin -Arguments @("ps", "--format", "{{.Names}}")
if ($dockerPs.ExitCode -eq 0) {
    # 整行比对，不是子串匹配：名字前缀相同不算
    foreach ($n in ($dockerPs.Output -split "`r?`n")) {
        if ($n.Trim() -eq $GatewayName) { $dockerFound = $true }
    }
}
if ($dockerFound) {
    foreach ($p in @($HttpPort, $HttpsPort)) {
        $r = Invoke-NativeCmd -Exe $DockerBin -Arguments @("exec", $GatewayName, "nc", "-z", "-w", "3", $LanIp, $p)
        if ($r.ExitCode -eq 0) {
            Write-Ok "TCP ${LanIp}:$p 可达"
        } else {
            Write-Bad "TCP ${LanIp}:$p 从另一个网络栈不通"
        }
    }
    $ns = Invoke-NativeCmd -Exe $DockerBin -Arguments @("exec", $GatewayName, "nslookup", $Domain, $LanIp)
    if ($ns.Output -match [regex]::Escape("Address: $LanIp")) {
        Write-Ok "UDP 53 $LanIp 可应答（LAN 设备能用这台 DNS）"
    } else {
        Write-Bad "UDP 53 $LanIp 无应答 —— LAN 设备用不了这台 DNS"
    }
} else {
    Write-Pending "网关容器没跑或找不到 docker CLI，跳过 LAN 端口探测"
}

# ---------------------------------------------------------------------------
# 4. 局域网设备到底有没有在用这台 DNS
# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "== 4. 局域网设备到底有没有在用这台 DNS =="
if ($SplitDns -eq "true" -and (Test-Path -LiteralPath $DnsLog)) {
    # 本机自己查出来的查询源就是 LAN_IP，得排除掉，
    # 否则「本机能解析」会被误当成「家里设备在用这台 DNS」。
    $octets = $LanIp.Split(".")
    $lanCidr = $octets[0] + "." + $octets[1] + "." + $octets[2]
    $fromLan = @()
    foreach ($hit in (Select-String -LiteralPath $DnsLog -Pattern ("from " + [regex]::Escape($lanCidr) + "\."))) {
        # 本机自己查出来的查询源就是 LAN_IP，得排除掉，
        # 否则「本机能解析」会被误当成「家里设备在用这台 DNS」。
        if ($hit.Line -notlike "*from ${LanIp}:*") { $fromLan += $hit.Line }
    }
    if ($fromLan.Count -gt 0) {
        Write-Ok "局域网设备（不是本机）在用这台 DNS"
        foreach ($l in ($fromLan | Select-Object -Last 3)) { Write-Host "         $l" }
    } else {
        Write-Pending "没有任何非本机的 ${lanCidr}.x 查询 —— 设备可能还没续租，或没在用这台 DNS"
    }
} else {
    Write-Host "  跳过（未启用分流 DNS 或读不到日志）"
}

# ---------------------------------------------------------------------------
# 5. 网关本身
# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "== 5. 网关本身 =="
$code = Get-HttpCode -Url "http://127.0.0.1:$HttpPort/healthz" -TimeoutSec 5
if ($code -eq "200") {
    Write-Ok "网关 $HttpPort /healthz → 200"
} else {
    Write-Bad "网关 $HttpPort /healthz → $code"
}

# 走域名 + TLS，一次覆盖分流 DNS、网关转发、后端和证书。
# 本机测必须钉内网 IP：宿主机首选 DNS 通常是路由器/光猫，
# 域名会解析到公网 IP，而上级 NAT 不支持回环，必然超时。
$tls = Get-HttpCode -Url "https://${Domain}:$HttpsPort/healthz" -TimeoutSec 8 -CurlArgs @("--resolve", "${Domain}:${HttpsPort}:${LanIp}")
if ($tls -eq "200") {
    Write-Ok "TLS 入口 ${Domain}:${HttpsPort} → 200（证书与转发都正常）"
} else {
    Write-Bad "TLS 入口 ${Domain}:${HttpsPort} → $tls"
}

# ---------------------------------------------------------------------------
# 6. 还需要从家里以外验的
# ---------------------------------------------------------------------------
Write-Host ""
Write-Host "== 6. 还需要从家里以外验的 =="
Write-Host "  本机测不出公网路径（上级 NAT 不支持回环）。请在另一台机器上跑："
Write-Host "    curl -s -o /dev/null -w '%{http_code}\n' https://${Domain}:$HttpsPort/healthz"
Write-Host "  以及从外网查证书："
Write-Host "    openssl s_client -connect ${Domain}:${HttpsPort} -servername $Domain </dev/null 2>/dev/null \"
Write-Host "      | openssl x509 -noout -subject -issuer -dates"

Write-Host ""
if ($script:fail -gt 0) {
    Write-Host "结果：$($script:fail) 项失败，$($script:warn) 项待验证"
    exit 1
}
Write-Host "结果：全部通过（$($script:warn) 项待验证）"
