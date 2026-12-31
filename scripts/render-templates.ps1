#Requires -Version 5.1
<#
.SYNOPSIS
    从 homelab.env + routes.tsv 生成网关配置（Windows 版）。

.DESCRIPTION
    与 scripts/render-templates.sh 产出完全一致的三个文件：
      nginx-gateway.conf / nginx-gateway-locations.conf / docker-compose.yml
    只有 homelab.env 和 routes.tsv 需要按环境改，其余都由这里生成。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File scripts\render-templates.ps1
#>
[CmdletBinding()]
param(
    [string]$EnvFile = "",
    [string]$RoutesFile = ""
)

$ErrorActionPreference = "Stop"

# 输出被重定向到文件时按 UTF-8 写：中文 Windows 默认代码页是 936，
# 不改的话父进程按 UTF-8 读回来全是乱码
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }

# 任何没接住的错误都打印成一行人话，别只留一个退出码
trap {
    $msg = ""
    try { $msg = [string]$_.Exception.Message } catch { }
    [Console]::Error.WriteLine("render-templates 内部错误: $msg")
    try { [Console]::Error.WriteLine("  第 $($_.InvocationInfo.ScriptLineNumber) 行: " + ([string]$_.InvocationInfo.Line).Trim()) } catch { }
    exit 1
}

$KitDir = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot "..")).Path
if (-not $EnvFile) {
    if ($env:HOMELAB_ENV) { $EnvFile = $env:HOMELAB_ENV } else { $EnvFile = Join-Path $KitDir "homelab.env" }
}
if (-not $RoutesFile) {
    if ($env:HOMELAB_ROUTES) { $RoutesFile = $env:HOMELAB_ROUTES } else { $RoutesFile = Join-Path $KitDir "routes.tsv" }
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
        # 写进程环境变量只是给后面的脚本用，失败也不该让渲染崩掉
        try { Set-Item -Path "env:$key" -Value $val } catch { }
    }
}

function Get-CfgValue {
    param([string]$Name)

    # 先看解析出来的表，再看进程环境变量：
    # 前者是配置文件的权威值，后者是 dot-source 的等效物
    if ($cfg.ContainsKey($Name)) {
        $v = [string]$cfg[$Name]
        if (-not [string]::IsNullOrEmpty($v)) { return $v }
    }
    return [System.Environment]::GetEnvironmentVariable($Name)
}

function Get-Required {
    param([string]$Name)

    $v = Get-CfgValue $Name
    if ([string]::IsNullOrEmpty($v)) {
        [Console]::Error.WriteLine("homelab.env 里没填 $Name")
        exit 1
    }
    return $v
}

function Get-Optional {
    param([string]$Name, [string]$Default = "")

    $v = Get-CfgValue $Name
    if ([string]::IsNullOrEmpty($v)) { return $Default }
    return $v
}

$Root = Get-Required "HOMELAB_ROOT"
$Domain = Get-Required "DOMAIN"
$CertDir = Get-Required "CERT_DIR"
$HttpPort = Get-Required "GATEWAY_HTTP_PORT"
$HttpsPort = Get-Required "GATEWAY_HTTPS_PORT"
$ContainerName = Get-Optional "GATEWAY_CONTAINER_NAME" "homelab-gateway"

# 桌面版 Docker 默认不在 PATH 里，提示里要用绝对路径
$DockerBin = Get-Optional "DOCKER_BIN" "docker"

# 用字符串拼接而不是 Join-Path：HOMELAB_ROOT 可能是 "C:/ProgramData/homelab" 这种
# 带盘符的路径，Join-Path 会去解析那个盘符，在没有该盘符的系统上直接抛错
$RootTrimmed = $Root.TrimEnd('/', '\')
$GwDir = "$RootTrimmed/gateway"
foreach ($d in @($GwDir, "$RootTrimmed/config", "$RootTrimmed/logs", "$RootTrimmed/data")) {
    if (-not (Test-Path -LiteralPath $d)) { New-Item -ItemType Directory -Force -Path $d | Out-Null }
}

# ---------------------------------------------------------------------------
# 解析路由表
# ---------------------------------------------------------------------------
# 四个字段：前缀 upstream名 目标 模式
#   模式 prefix —— 后端自带 context-path，proxy_pass 不带尾斜杠，前缀原样透传
#   模式 strip —— 后端没有 context-path，proxy_pass 带尾斜杠，前缀被剥掉
#   目标以 / 开头 —— 静态目录，用 alias
#   目标为 local —— 网关内置 location（healthz）
# ---------------------------------------------------------------------------
$upstreamLines = @()
$locationLines = @()
$declaredUpstreams = @()

# 显式按 UTF-8 读：5.1 默认按 ANSI 读，文件里的中文注释会变乱码
$routesText = [System.IO.File]::ReadAllText($RoutesFile, (New-Object System.Text.UTF8Encoding($false)))
foreach ($raw in ($routesText -split "`r?`n")) {
    $line = $raw
    $hashIdx = $line.IndexOf("#")
    if ($hashIdx -ge 0) { $line = $line.Substring(0, $hashIdx) }
    # 连续空白压成一个空格，再去掉首尾空格、切成四个字段
    # （制表符/多空格都认；注释行去掉 # 后会剩下一个空格，不是空串）
    $line = ($line -replace '\s+', ' ').Trim()
    if ([string]::IsNullOrWhiteSpace($line)) { continue }

    $fields = @($line -split ' ' | Where-Object { $_ -ne '' })
    if ($fields.Count -lt 4) {
        [Console]::Error.WriteLine("routes.tsv 这一行字段不够: $line")
        exit 1
    }
    $prefix = $fields[0]
    $upstream = $fields[1]
    $target = $fields[2]
    $mode = $fields[3]

    if ($prefix -eq "/") {
        [Console]::Error.WriteLine("前缀不能是 /: $line")
        exit 1
    }
    if ($mode -ne "prefix" -and $mode -ne "strip") {
        [Console]::Error.WriteLine("模式只能是 prefix 或 strip: $line")
        exit 1
    }

    # 前缀统一去掉尾斜杠，尾斜杠由模式决定
    if ($prefix.EndsWith("/")) { $prefix = $prefix.Substring(0, $prefix.Length - 1) }

    # 内置 location（不配 upstream）
    if ($target -eq "local") {
        $locationLines += "location = $prefix {"
        $locationLines += "    access_log off;"
        $locationLines += "    default_type text/plain;"
        $locationLines += "    return 200 `"ok\n`";"
        $locationLines += "}"
        $locationLines += ""
        continue
    }

    # 静态目录：alias 的 location 必须带尾斜杠，否则目录名会拼错
    if ($target.StartsWith("/")) {
        $locationLines += "location $prefix/ {"
        $locationLines += "    alias $target;"
        $locationLines += "    autoindex off;"
        $locationLines += "    add_header Content-Disposition `"attachment`";"
        $locationLines += "}"
        $locationLines += ""
        continue
    }

    # 反向代理
    # upstream 块只声明一次：多行路由可以共用一个 upstream 名，
    # 重复声明 nginx 会报 duplicate upstream 直接起不来
    if ($declaredUpstreams -notcontains $upstream) {
        $declaredUpstreams += $upstream
        $upstreamLines += "    upstream $upstream {"
        $upstreamLines += "        server $target;"
        $upstreamLines += "    }"
        $upstreamLines += ""
    }

    # proxy_pass 后面那个分号由输出语句统一加，这里不要再带
    #
    # strip 模式：location 带尾斜杠 + proxy_pass 带 URI 部分
    #   nginx 用 proxy_pass 的 URI 部分替换掉匹配到的 location 前缀，
    #   所以 location 和 proxy_pass 必须同时带尾斜杠，
    #   只给 proxy_pass 加尾斜杠会得到 //api/hello 这种双斜杠路径
    #
    # prefix 模式：两边都不带尾斜杠
    #   proxy_pass 不含 URI 部分时 nginx 原样透传请求路径，前缀由后端自己剥
    if ($mode -eq "strip") {
        $loc = "$prefix/"
        $pass = "http://$upstream/"
    } else {
        $loc = "$prefix"
        $pass = "http://$upstream"
    }

    $locationLines += "# $prefix → $target （$mode）"
    $locationLines += "location $loc {"
    $locationLines += "    proxy_pass $pass;"
    $locationLines += "    proxy_set_header Host `$host;"
    $locationLines += "    proxy_set_header X-Real-IP `$remote_addr;"
    $locationLines += "    proxy_set_header X-Forwarded-For `$proxy_add_x_forwarded_for;"
    $locationLines += "    proxy_set_header X-Forwarded-Proto `$scheme;"
    $locationLines += "    proxy_http_version 1.1;"
    $locationLines += "    proxy_set_header Upgrade `$http_upgrade;"
    $locationLines += "    proxy_set_header Connection `$connection_upgrade;"
    $locationLines += "    proxy_read_timeout 3600s;"
    $locationLines += "    proxy_send_timeout 60s;"
    $locationLines += "    client_max_body_size 200M;"
    $locationLines += "}"
    $locationLines += ""
}

if ($upstreamLines.Count -eq 0 -and $locationLines.Count -eq 0) {
    [Console]::Error.WriteLine("routes.tsv 里没有有效路由")
    exit 1
}

# ---------------------------------------------------------------------------
# 渲染
# ---------------------------------------------------------------------------
# 标记行被整块内容替换掉（等价于 sed 的 "先 r 再 d"）。
function Expand-BlockMarker {
    param([string]$Text, [string]$Marker, [string[]]$Block)

    $out = New-Object System.Collections.ArrayList
    foreach ($l in ($Text -split "`n")) {
        if ($l.Contains($Marker)) {
            foreach ($b in $Block) { [void]$out.Add($b) }
        } else {
            [void]$out.Add($l)
        }
    }
    return ($out -join "`n")
}

function Write-TextFile {
    param([string]$Path, [string]$Content)

    # nginx 配置要挂进 Linux 容器：必须 LF + 无 BOM，
    # CRLF 和 BOM 都会让 nginx 报些莫名其妙的错
    $utf8 = New-Object System.Text.UTF8Encoding($false)
    [System.IO.File]::WriteAllText($Path, $Content, $utf8)
}

function Render-Template {
    param([string]$TemplatePath, [string]$OutPath)

    $text = [System.IO.File]::ReadAllText($TemplatePath)
    $text = Expand-BlockMarker -Text $text -Marker "@@UPSTREAM_BLOCK@@" -Block $upstreamLines
    $text = Expand-BlockMarker -Text $text -Marker "@@LOCATION_BLOCK@@" -Block $locationLines
    $text = $text.Replace("@@DOMAIN@@", $Domain)
    $text = $text.Replace("@@CERT_DIR@@", $CertDir)
    $text = $text.Replace("@@HTTP_PORT@@", $HttpPort)
    $text = $text.Replace("@@HTTPS_PORT@@", $HttpsPort)
    $text = $text.Replace("@@CONTAINER_NAME@@", $ContainerName)
    Write-TextFile -Path $OutPath -Content $text
}

Render-Template -TemplatePath (Join-Path $KitDir "templates\gateway\nginx-gateway.conf.template") -OutPath (Join-Path $GwDir "nginx-gateway.conf")
Render-Template -TemplatePath (Join-Path $KitDir "templates\gateway\nginx-gateway-locations.conf.template") -OutPath (Join-Path $GwDir "nginx-gateway-locations.conf")
Render-Template -TemplatePath (Join-Path $KitDir "templates\gateway\docker-compose.yml.template") -OutPath (Join-Path $GwDir "docker-compose.yml")

# 分流 DNS 覆盖表：把对外域名指到本机局域网 IP
$splitDns = Get-Optional "SPLIT_DNS_ENABLED" "false"
$lanIp = Get-Optional "LAN_IP" ""
if ($splitDns -eq "true" -and $lanIp) {
    $hostsFile = Get-Optional "DNS_HOSTS_FILE" ""
    if (-not $hostsFile) { $hostsFile = "$RootTrimmed/config/lan-dns.hosts" }
    $hostsDir = Split-Path -Parent $hostsFile
    if ($hostsDir -and -not (Test-Path -LiteralPath $hostsDir)) {
        New-Item -ItemType Directory -Force -Path $hostsDir | Out-Null
    }
    if (-not (Test-Path -LiteralPath $hostsFile)) {
        $hostsText = "# lan-dns 覆盖表：每行 域名=IPv4，# 开头是注释。子域名自动命中。" + "`n" + "$Domain=$lanIp" + "`n"
        Write-TextFile -Path $hostsFile -Content $hostsText
        Write-Host "生成了覆盖表 $hostsFile"
    } else {
        Write-Host "覆盖表已存在，未覆盖：$hostsFile（要改就手工编辑，然后重载服务）"
    }
}

# ---------------------------------------------------------------------------
# 共享网络：网关和所有后端容器共用，建一次就够
# ---------------------------------------------------------------------------
# 网关和后端两个 compose 项目都必须写 external: true，
# 所以这个网络得手工建、名字固定为 homelab-net。
# 原生命令统一走这里：5.1 里 native 命令写 stderr 会因为 $ErrorActionPreference=Stop 直接抛错，
# 而 docker 正常工作时 stderr 上是有输出的。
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

$dockerOk = $false
if (Test-Path -LiteralPath $DockerBin) {
    $dockerOk = $true
} else {
    $cmd = Get-Command $DockerBin -ErrorAction SilentlyContinue
    if ($cmd) { $dockerOk = $true }
}
if ($dockerOk) {
    $insp = Invoke-NativeCmd -Exe $DockerBin -Arguments @("network", "inspect", "homelab-net")
    if ($insp.ExitCode -ne 0) {
        $new = Invoke-NativeCmd -Exe $DockerBin -Arguments @("network", "create", "homelab-net")
        if ($new.ExitCode -eq 0) { Write-Host "已创建共享网络 homelab-net" }
    }
} else {
    [Console]::Error.WriteLine("找不到 docker 命令，跳过建网络（网关启动前记得：docker network create homelab-net）")
}

Write-Host ""
Write-Host "已生成："
Write-Host ("  " + (Join-Path $GwDir "nginx-gateway.conf"))
Write-Host ("  " + (Join-Path $GwDir "nginx-gateway-locations.conf"))
Write-Host ("  " + (Join-Path $GwDir "docker-compose.yml"))
Write-Host ""
Write-Host "下一步："
# 续行符（反引号）和要原样打出来的引号都用 [char] 拼，免得跟转义打架
$cont = [string][char]96
$q = [string][char]34
Write-Host "  1) 在一次性容器里预校验语法（别让网关因为一个分号停机）："
Write-Host ("     cd $GwDir; $DockerBin run --rm --network homelab-net " + $cont)
Write-Host ('       -v "$PWD/nginx-gateway.conf:/etc/nginx/nginx.conf:ro" ' + $cont)
Write-Host ('       -v "$PWD/nginx-gateway-locations.conf:/etc/nginx/gateway-locations.conf:ro" ' + $cont)
Write-Host ("       -v " + $q + "${CertDir}:/etc/letsencrypt:ro" + $q + " nginx:alpine nginx -t")
Write-Host "     注意：必须接 homelab-net。nginx 启动时要解析 upstream 域名，"
Write-Host "     用 --network none 会报 host not found in upstream。"
Write-Host "  2) 预校验通过后重建网关容器："
Write-Host "     cd $GwDir; $DockerBin compose up -d --force-recreate gateway"
Write-Host "  3) 跑验收：powershell -ExecutionPolicy Bypass -File scripts\verify-home-path.ps1"
