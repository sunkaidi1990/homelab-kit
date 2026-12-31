#Requires -Version 5.1
<#
.SYNOPSIS
    Windows 真机验收：一条命令跑完 L3 能验的全部检查，输出汇总并写日志。

.DESCRIPTION
    L1（语法解析）和 L2（两版对拍）在任何有 Docker 的机器上都能跑，见
    scripts/verify-ps-syntax.sh 与 scripts/verify-ps-parity.sh。
    这个脚本只管 L3：只有在 Windows 真机上才验得了的那些行为。

    它检查六组：
      1. 语法 + BOM       —— 仓库里每个 .ps1 都能被解析器读懂，且带 UTF-8 BOM
      2. probe-env        —— 环境探测脚本实跑
      3. prereq-check     —— 前置条件盘点脚本实跑
      4. 渲染产物         —— 用一份临时配置跑渲染器，逐条断言产物内容
      5. Windows 专属     —— 计划任务触发器/身份/重启策略、53 端口、网关端口
      6. Docker           —— CLI、引擎、共享网络

    不需要任何配置：渲染检查用的是脚本自己造的临时 env/routes，
    跑完删掉，不碰你的 homelab.env，也不碰 C:\ProgramData\homelab。

    Windows 专属项在非 Windows 上自动标 SKIP，所以这个脚本在 Linux/macOS 上
    也能跑（当冒烟测试用）。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File scripts\verify-windows.ps1

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File scripts\verify-windows.ps1 -LogFile D:\out\verify.log
#>
[CmdletBinding()]
param(
    [string]$LogFile = ""
)

$ErrorActionPreference = "Stop"

# 输出被重定向到文件时按 UTF-8 写：中文 Windows 默认代码页是 936，
# 不改的话父进程按 UTF-8 读回来全是乱码
try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch { }

# 任何没接住的错误都打印成一行人话，别只留一个退出码
trap {
    $msg = ""
    try { $msg = [string]$_.Exception.Message } catch { }
    [Console]::Error.WriteLine("verify-windows 内部错误: $msg")
    try { [Console]::Error.WriteLine("  第 $($_.InvocationInfo.ScriptLineNumber) 行: " + ([string]$_.InvocationInfo.Line).Trim()) } catch { }
    exit 1
}

$KitDir = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot "..")).Path
if (-not $LogFile) { $LogFile = Join-Path $KitDir "verify-windows.log" }

# 判定计数
$script:Pass = 0
$script:Fail = 0
$script:Skip = 0

# 日志：所有输出同时写进文件，方便贴回 issue
$LogDir = Split-Path -Parent $LogFile
if ($LogDir -and -not (Test-Path -LiteralPath $LogDir)) {
    New-Item -ItemType Directory -Force -Path $LogDir | Out-Null
}
$Utf8Bom = New-Object System.Text.UTF8Encoding($true)
$Utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$script:LogLines = New-Object System.Collections.ArrayList

function Write-Log {
    param([string]$Text)
    [void]$script:LogLines.Add($Text)
}

function Save-Log {
    [System.IO.File]::WriteAllText($LogFile, (($script:LogLines -join "`r`n") + "`r`n"), $Utf8Bom)
}

function Say {
    param([string]$Text, [string]$Color = "Gray")
    Write-Host $Text -ForegroundColor $Color
    Write-Log $Text
}

function Check-Ok {
    param([string]$Name, [string]$Detail = "")
    $script:Pass++
    Say ("  OK    {0}{1}" -f $Name, $(if ($Detail) { " —— $Detail" } else { "" })) "Green"
}

function Check-Fail {
    param([string]$Name, [string]$Detail = "")
    $script:Fail++
    Say ("  FAIL  {0}{1}" -f $Name, $(if ($Detail) { " —— $Detail" } else { "" })) "Red"
}

function Check-Skip {
    param([string]$Name, [string]$Detail = "")
    $script:Skip++
    Say ("  SKIP  {0}{1}" -f $Name, $(if ($Detail) { " —— $Detail" } else { "" })) "DarkYellow"
}

function Check-Result {
    param([bool]$Condition, [string]$Name, [string]$Detail = "")
    if ($Condition) { Check-Ok -Name $Name -Detail $Detail } else { Check-Fail -Name $Name -Detail $Detail }
}

# 5.1 默认不启用 TLS 1.2
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

# ---------------------------------------------------------------------------
# 运行环境判定
# ---------------------------------------------------------------------------
$OnWindows = ($env:OS -eq "Windows_NT")

$HostExe = ""
try { $HostExe = (Get-Process -Id $PID).Path } catch { }
if (-not $HostExe) {
    if ($OnWindows) {
        $HostExe = Join-Path $env:SystemRoot "System32\WindowsPowerShell\v1.0\powershell.exe"
    } else {
        $HostExe = "pwsh"
    }
}

$IsAdmin = $false
try {
    $ident = [System.Security.Principal.WindowsIdentity]::GetCurrent()
    $princ = New-Object System.Security.Principal.WindowsPrincipal($ident)
    $IsAdmin = $princ.IsInRole([System.Security.Principal.WindowsBuiltInRole]::Administrator)
} catch { }

# ---------------------------------------------------------------------------
# 子脚本调用：独立进程跑，exit 1 不影响本脚本
# ---------------------------------------------------------------------------
function Invoke-KitScript {
    param(
        [string]$Path,
        [string[]]$ScriptArgs = @(),
        [hashtable]$ChildEnv = @{}
    )

    # 子脚本的配置路径走环境变量，不走命令行参数：
    # 参数在 5.1 里要经过一层命令行引号解析，路径里有空格或中文就容易传歪
    $saved = @{}
    foreach ($k in $ChildEnv.Keys) {
        $saved[$k] = [System.Environment]::GetEnvironmentVariable($k)
        [System.Environment]::SetEnvironmentVariable($k, [string]$ChildEnv[$k], "Process")
    }

    $outFile = [System.IO.Path]::GetTempFileName()
    $errFile = [System.IO.Path]::GetTempFileName()
    try {
        $argList = @("-NoProfile")
        # ExecutionPolicy 只有 Windows 有意义，pwsh 在 Linux 上会直接报参数错
        if ($OnWindows) { $argList += @("-ExecutionPolicy", "Bypass") }
        $argList += @("-File", ("`"" + $Path + "`""))
        foreach ($a in $ScriptArgs) { $argList += ("`"" + $a + "`"") }

        $proc = Start-Process -FilePath $HostExe -ArgumentList $argList `
            -NoNewWindow -Wait -PassThru `
            -RedirectStandardOutput $outFile -RedirectStandardError $errFile

        # 子进程按 UTF-8 写输出（脚本里显式设过 OutputEncoding），这里也按 UTF-8 读
        $utf8 = New-Object System.Text.UTF8Encoding($false)
        $text = ""
        if (Test-Path -LiteralPath $outFile) { $text += [System.IO.File]::ReadAllText($outFile, $utf8) }
        if (Test-Path -LiteralPath $errFile) { $text += [System.IO.File]::ReadAllText($errFile, $utf8) }
        return @{ ExitCode = $proc.ExitCode; Output = $text }
    } catch {
        return @{ ExitCode = -1; Output = "调用失败: $($_.Exception.Message)" }
    } finally {
        foreach ($k in $ChildEnv.Keys) {
            [System.Environment]::SetEnvironmentVariable($k, $saved[$k], "Process")
        }
        Remove-Item -LiteralPath $outFile -Force -ErrorAction SilentlyContinue
        Remove-Item -LiteralPath $errFile -Force -ErrorAction SilentlyContinue
    }
}

# 子进程的输出要进日志；失败时还要打到控制台：
# 只写日志的话，用户贴回来的往往只有退出码，看不出根因
function Show-ChildOutput {
    param([string]$Text, [int]$Max = 12, [switch]$Console)

    $lines = @($Text -split "`r?`n" | Where-Object { $_.Trim() })
    $n = [Math]::Min($lines.Count, $Max)
    for ($i = 0; $i -lt $n; $i++) {
        Write-Log ("      " + $lines[$i].Trim())
        if ($Console) { Write-Host ("      " + $lines[$i].Trim()) }
    }
    if ($lines.Count -gt $Max) {
        $tail = "      …… 还有 " + ($lines.Count - $Max) + " 行，日志文件里有完整内容"
        Write-Log $tail
        if ($Console) { Write-Host $tail }
    }
}

# 原生命令统一走这里：5.1 里 native 命令写 stderr 会因为 $ErrorActionPreference=Stop 直接抛错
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

# ---------------------------------------------------------------------------
# 日志：所有输出同时写进文件，方便贴回 issue
# ---------------------------------------------------------------------------
# 头部信息
Say "========================================" "Cyan"
Say " homelab-kit Windows 真机验收 (L3)" "Cyan"
Say "========================================" "Cyan"
Say "仓库目录 : $KitDir"
Say "PowerShell: $($PSVersionTable.PSVersion) ($($PSVersionTable.PSEdition))"
Say "系统      : $([System.Environment]::OSVersion.VersionString)"
Say "管理员    : $(if ($IsAdmin) { '是' } else { '否' })"
Say "日志      : $LogFile"
Say ""

# ---------------------------------------------------------------------------
# 1. 语法 + BOM
# ---------------------------------------------------------------------------
Say "== 1. 语法解析 + BOM ==" "Cyan"

$psFiles = @(Get-ChildItem -Path $KitDir -Recurse -Filter *.ps1 -File -ErrorAction SilentlyContinue |
    Sort-Object FullName)
$parseBad = 0
$bomBad = 0
foreach ($f in $psFiles) {
    $tokens = $null
    $errors = $null
    [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tokens, [ref]$errors) | Out-Null
    $bytes = [System.IO.File]::ReadAllBytes($f.FullName)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)

    if ($errors.Count -gt 0) {
        $parseBad++
        Say ("  FAIL  {0} —— 解析错误 {1} 处" -f $f.Name, $errors.Count) "Red"
        foreach ($e in $errors) {
            Say ("        行 {0}: {1}" -f $e.Extent.StartLineNumber, $e.Message) "Red"
        }
    } else {
        $tag = "OK"
        if (-not $hasBom) { $tag = "FAIL"; $bomBad++ }
        Say ("  {0}    {1,-28} {2}  token {3}" -f $tag, $f.Name, $(if ($hasBom) { "BOM" } else { "无BOM" }), $tokens.Count) $(if ($hasBom) { "Green" } else { "Red" })
    }
}
if ($psFiles.Count -gt 0 -and $parseBad -eq 0 -and $bomBad -eq 0) {
    Check-Ok -Name "全部 .ps1 可解析且带 BOM" -Detail "$($psFiles.Count) 个文件"
} elseif ($parseBad -gt 0 -or $bomBad -gt 0) {
    Check-Fail -Name "语法/BOM" -Detail "解析错误 $parseBad 个，无 BOM $bomBad 个"
}

# ---------------------------------------------------------------------------
# 2. probe-env
# ---------------------------------------------------------------------------
Say ""
Say "== 2. probe-env.ps1 ==" "Cyan"

$probePath = Join-Path $KitDir "scripts\probe-env.ps1"
if (Test-Path -LiteralPath $probePath) {
    $r = Invoke-KitScript -Path $probePath
    Show-ChildOutput -Text $r.Output -Console:($r.ExitCode -ne 0)
    if ($r.ExitCode -eq 0) {
        Check-Ok -Name "probe-env 实跑通过" -Detail "退出码 0"
    } else {
        Check-Fail -Name "probe-env 实跑" -Detail "退出码 $($r.ExitCode)"
    }
} else {
    Check-Skip -Name "probe-env.ps1 不存在"
}

# ---------------------------------------------------------------------------
# 3. prereq-check
# ---------------------------------------------------------------------------
Say ""
Say "== 3. prereq-check.ps1 ==" "Cyan"

$prePath = Join-Path $KitDir "scripts\prereq-check.ps1"
if (Test-Path -LiteralPath $prePath) {
    $r = Invoke-KitScript -Path $prePath
    Show-ChildOutput -Text $r.Output -Console:($r.ExitCode -ne 0)
    $produced = @($r.Output -split "`r?`n" | Where-Object { $_.Trim() }).Count
    if ($r.ExitCode -eq 0) {
        Check-Ok -Name "prereq-check 实跑通过" -Detail "退出码 0，报告 $produced 行"
    } elseif ($produced -ge 10) {
        # 报告出来了但退出码不对：脚本内部有问题，但盘点的内容是对的
        Check-Fail -Name "prereq-check 报告生成了但退出码异常" -Detail "退出码 $($r.ExitCode)，报告 $produced 行"
    } else {
        Check-Fail -Name "prereq-check 实跑" -Detail "退出码 $($r.ExitCode)，没有产出报告"
    }
} else {
    Check-Skip -Name "prereq-check.ps1 不存在"
}

# ---------------------------------------------------------------------------
# 4. 渲染产物
# ---------------------------------------------------------------------------
Say ""
Say "== 4. render-templates.ps1 与产物断言 ==" "Cyan"

$renderPath = Join-Path $KitDir "scripts\render-templates.ps1"
if (-not (Test-Path -LiteralPath $renderPath)) {
    Check-Skip -Name "render-templates.ps1 不存在"
} else {
    # 临时配置：写死一套假值，跑完删掉。不碰用户的 homelab.env。
    $TempRoot = Join-Path ([System.IO.Path]::GetTempPath()) ("homelab-verify-" + [System.Guid]::NewGuid().ToString("N").Substring(0, 8))
    $TempRootFwd = $TempRoot.Replace('\', '/')
    $TempEnv = Join-Path $TempRoot "homelab.env"
    $TempRoutes = Join-Path $TempRoot "routes.tsv"
    $VerifyDomain = "verify.example.com"

    New-Item -ItemType Directory -Force -Path $TempRoot | Out-Null

    $envLines = @(
        "HOMELAB_ROOT=$TempRootFwd",
        "OS=windows",
        "LAN_IFACE=Ethernet",
        "LAN_IP=192.168.1.12",
        "PUBLIC_IP=203.0.113.10",
        "DOMAIN=$VerifyDomain",
        "TLS_MODE=letsencrypt-dns01",
        "CERT_DIR=$TempRootFwd/data/certs",
        "GATEWAY_HTTP_PORT=8082",
        "GATEWAY_HTTPS_PORT=9443",
        "GATEWAY_CONTAINER_NAME=homelab-gateway",
        # 故意指一个不存在的路径：验证过程不产生任何 docker 副作用
        "DOCKER_BIN=__verify_no_docker__",
        "COMPOSE_CMD=`"docker compose`"",
        "SPLIT_DNS_ENABLED=false"
    )
    # 配置文件不带 BOM：解析器用字面 KEY=VALUE 匹配，带 BOM 会在首行前多出不可见字符
    [System.IO.File]::WriteAllText($TempEnv, (($envLines -join "`n") + "`n"), $Utf8NoBom)

    $routeLines = @(
        "/healthz       healthz          local                        strip",
        "/api/          app_backend      host.docker.internal:3003    prefix",
        "/sa-api/       sa_backend       host.docker.internal:4000    strip",
        "/downloads/    static_files     host.docker.internal:9000    strip"
    )
    [System.IO.File]::WriteAllText($TempRoutes, (($routeLines -join "`n") + "`n"), $Utf8NoBom)

    $r = Invoke-KitScript -Path $renderPath -ChildEnv @{ HOMELAB_ENV = $TempEnv; HOMELAB_ROUTES = $TempRoutes }
    Show-ChildOutput -Text $r.Output -Console:($r.ExitCode -ne 0)

    if ($r.ExitCode -ne 0) {
        Check-Fail -Name "render-templates 实跑" -Detail "退出码 $($r.ExitCode)"
    } else {
        Check-Ok -Name "render-templates 实跑通过" -Detail "退出码 0"

        $GwDir = Join-Path $TempRoot "gateway"
        $conf = Join-Path $GwDir "nginx-gateway.conf"
        $locs = Join-Path $GwDir "nginx-gateway-locations.conf"
        $compose = Join-Path $GwDir "docker-compose.yml"

        $allPresent = (Test-Path -LiteralPath $conf) -and (Test-Path -LiteralPath $locs) -and (Test-Path -LiteralPath $compose)
        if (-not $allPresent) {
            $missing = @(@("nginx-gateway.conf", "nginx-gateway-locations.conf", "docker-compose.yml") |
                Where-Object { -not (Test-Path -LiteralPath (Join-Path $GwDir $_)) })
            Check-Fail -Name "三个产物都生成了" -Detail ("缺: " + ($missing -join ", "))
        } else {
            Check-Ok -Name "三个产物都生成了" -Detail $GwDir

            # 4a. 占位符必须全部替换掉
            $leftover = @()
            foreach ($f in @($conf, $locs, $compose)) {
                $txt = [System.IO.File]::ReadAllText($f)
                if ($txt.Contains("@@")) { $leftover += (Split-Path -Leaf $f) }
            }
            Check-Result ($leftover.Count -eq 0) -Name "占位符全部替换" -Detail $(if ($leftover.Count) { "残留 @@ 的文件: " + ($leftover -join ", ") } else { "无 @@ 残留" })

            # 4b. 编码与换行：nginx 配置必须是 UTF-8 无 BOM + LF
            $badEncoding = @()
            foreach ($f in @($conf, $locs, $compose)) {
                $bytes = [System.IO.File]::ReadAllBytes($f)
                $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
                $hasCr = ($bytes -contains 13)
                if ($hasBom -or $hasCr) { $badEncoding += (Split-Path -Leaf $f) }
            }
            Check-Result ($badEncoding.Count -eq 0) -Name "产物是 UTF-8 无 BOM + LF" -Detail $(if ($badEncoding.Count) { "不干净: " + ($badEncoding -join ", ") } else { "三个文件都干净" })

            # 4c. server_name 与证书路径
            $confText = [System.IO.File]::ReadAllText($conf)
            Check-Result ($confText.Contains("server_name $VerifyDomain;")) -Name "server_name 是配置的域名" -Detail $VerifyDomain

            # ssl_certificate 必须是容器内路径，不是宿主路径
            $certOk = $confText.Contains("/etc/letsencrypt/live/$VerifyDomain/fullchain.pem")
            $certHostPath = $false
            foreach ($l in ($confText -split "`r?`n")) {
                if ($l -match "ssl_certificate\s" -and $l -match "[A-Za-z]:\\") { $certHostPath = $true }
            }
            Check-Result ($certOk -and -not $certHostPath) -Name "ssl_certificate 是容器路径" -Detail $(if ($certHostPath) { "填成了宿主路径，nginx 会起不来" } else { "/etc/letsencrypt/live/<域名>/fullchain.pem" })

            # 4d. location 与 proxy_pass 的尾斜杠必须成对
            $locText = [System.IO.File]::ReadAllText($locs)
            $curLoc = $null
            $slashIssues = @()
            foreach ($l in ($locText -split "`r?`n")) {
                if ($l -match "^\s*location\s+(\S+)\s*\{") {
                    $curLoc = $matches[1]
                } elseif ($l -match "^\s*proxy_pass\s+(\S+);") {
                    $passUrl = $matches[1]
                    if ($curLoc) {
                        $locSlash = $curLoc.EndsWith("/")
                        $passSlash = $passUrl.EndsWith("/")
                        if ($locSlash -ne $passSlash) { $slashIssues += "$curLoc vs $passUrl" }
                    }
                    $curLoc = $null
                } elseif ($l -match "^\s*\}") {
                    $curLoc = $null
                }
            }
            Check-Result ($slashIssues.Count -eq 0) -Name "location/proxy_pass 尾斜杠成对" -Detail $(if ($slashIssues.Count) { ($slashIssues -join "; ") } else { "prefix 与 strip 都对" })

            # 4e. compose：容器名、端口、网络 external
            $composeText = [System.IO.File]::ReadAllText($compose)
            Check-Result ($composeText.Contains("container_name: homelab-gateway")) -Name "compose 容器名正确"
            Check-Result ($composeText.Contains("9443:443")) -Name "compose 发布 9443→443"
            Check-Result ($composeText.Contains("external: true")) -Name "compose 用 external 网络"
            Check-Result ($composeText.Contains("$TempRootFwd/data/certs")) -Name "compose 挂载了证书目录"
        }
    }
    Remove-Item -LiteralPath $TempRoot -Recurse -Force -ErrorAction SilentlyContinue
}

# ---------------------------------------------------------------------------
# 5. Windows 专属
# ---------------------------------------------------------------------------
Say ""
Say "== 5. Windows 专属行为 ==" "Cyan"

if (-not $OnWindows) {
    Check-Skip -Name "计划任务" -Detail "非 Windows"
    Check-Skip -Name "53 端口" -Detail "非 Windows"
    Check-Skip -Name "网关端口" -Detail "非 Windows"
    Check-Skip -Name "防火墙规则" -Detail "非 Windows"
} else {
    # 先判断 lan-dns 装没装。
    # 没装的时候 53 端口没人监听是正常的 —— 把它判成 FAIL 是误报：
    # 这台机器可能只是拿来验脚本的，不是目标服务器。
    $task = $null
    try { $task = Get-ScheduledTask -TaskName "Homelab LanDns" -ErrorAction Stop } catch { }

    $dnsProc = @()
    try {
        $dnsProc = @(Get-CimInstance Win32_Process -ErrorAction Stop |
            Where-Object { $_.Name -like "*lan-dns*" -or $_.CommandLine -like "*lan-dns*" })
    } catch { }

    $lanDnsInstalled = (($null -ne $task) -or ($dnsProc.Count -gt 0))

    # 5a. 计划任务
    if (-not $task) {
        if ($lanDnsInstalled) {
            Check-Fail -Name "计划任务 Homelab LanDns" -Detail "lan-dns 在跑但计划任务没注册 —— 重启后不会自己起来"
        } else {
            Check-Skip -Name "计划任务 Homelab LanDns" -Detail "还没注册"
        }
    } else {
        Check-Ok -Name "计划任务 Homelab LanDns 已注册"

        $triggerKind = ""
        try {
            if ($task.Triggers -and $task.Triggers.Count -gt 0) {
                $triggerKind = $task.Triggers[0].CimClass.CimClassName
            }
        } catch { }
        # MSFT_TaskBootTrigger = 计算机启动时；MSFT_TaskLogonTrigger = 登录时（错的）
        if ($triggerKind -eq "MSFT_TaskBootTrigger") {
            Check-Ok -Name "触发器是「计算机启动时」" -Detail $triggerKind
        } elseif ($triggerKind) {
            Check-Fail -Name "触发器是「计算机启动时」" -Detail "实际是 $triggerKind —— 重启后没人登录就不会起"
        } else {
            Check-Skip -Name "触发器类型" -Detail "读不到（需要管理员？）"
        }

        $logonType = ""
        try { $logonType = [string]$task.Principal.LogonType } catch { }
        if ($logonType -eq "ServiceAccount") {
            Check-Ok -Name "身份是系统账号" -Detail "ServiceAccount"
        } elseif ($logonType) {
            Check-Fail -Name "身份是系统账号" -Detail "实际是 $logonType —— 只在登录会话里跑的话，家里设备一个 DNS 查询都收不到"
        } else {
            Check-Skip -Name "运行身份" -Detail "读不到"
        }

        $restartCount = 0
        $restartInterval = ""
        try {
            $restartCount = [int]$task.Settings.RestartCount
            $restartInterval = [string]$task.Settings.RestartInterval
        } catch { }
        if ($restartCount -gt 0) {
            Check-Ok -Name "失败自动重启" -Detail "每 $restartInterval 重启一次"
        } else {
            Check-Fail -Name "失败自动重启" -Detail "没勾「失败后重启」—— 一次崩溃就永久停摆"
        }

        $lastResult = -1
        try { $lastResult = (Get-ScheduledTaskInfo -TaskName "Homelab LanDns" -ErrorAction Stop).LastTaskResult } catch { }
        if ($lastResult -eq 0) {
            Check-Ok -Name "最近一次运行成功" -Detail "LastTaskResult = 0"
        } elseif ($lastResult -ge 0) {
            Check-Fail -Name "最近一次运行成功" -Detail "LastTaskResult = $lastResult"
        } else {
            Check-Skip -Name "最近一次运行结果" -Detail "读不到"
        }
    }

    # 5b. 53 端口
    if ($dnsProc.Count -gt 0) {
        Check-Ok -Name "lan-dns 进程在跑" -Detail "$($dnsProc.Count) 个"
    } elseif ($lanDnsInstalled) {
        Check-Fail -Name "lan-dns 进程" -Detail "计划任务在，但进程没跑"
    } else {
        Check-Skip -Name "lan-dns 进程" -Detail "没在跑（lan-dns 没装）"
    }

    $udp53 = @()
    try { $udp53 = @(Get-NetUDPEndpoint -LocalPort 53 -ErrorAction Stop) } catch { }
    if ($udp53.Count -gt 0) {
        Check-Ok -Name "UDP 53 已绑定" -Detail "$($udp53.Count) 个端点"
    } elseif ($lanDnsInstalled) {
        Check-Fail -Name "UDP 53 已绑定" -Detail "没有监听者 —— 家里设备用不了这台 DNS"
    } else {
        Check-Skip -Name "UDP 53 已绑定" -Detail "lan-dns 没装，53 端口本来就没人监听"
    }

    # 5c. 网关端口
    foreach ($p in @(8082, 9443)) {
        $listener = @()
        try { $listener = @(Get-NetTCPConnection -State Listen -LocalPort $p -ErrorAction Stop) } catch { }
        if ($listener.Count -gt 0) {
            Check-Ok -Name "网关端口 $p 在监听"
        } else {
            Check-Skip -Name "网关端口 $p 在监听" -Detail "网关没跑"
        }
    }

    # 5d. 防火墙
    $rules = @()
    try {
        $rules = @(Get-NetFirewallRule -ErrorAction Stop |
            Where-Object { $_.DisplayName -like "*homelab*" -or $_.DisplayName -like "*Homelab*" })
    } catch { }
    if ($rules.Count -gt 0) {
        $enabled = @($rules | Where-Object { $_.Enabled -eq "True" }).Count
        Check-Ok -Name "防火墙规则" -Detail "$($rules.Count) 条，$enabled 条已启用"
    } elseif ($lanDnsInstalled) {
        Check-Fail -Name "防火墙规则" -Detail "lan-dns 装了但没放行 —— 家里别的设备会被挡在外面"
    } else {
        Check-Skip -Name "防火墙规则" -Detail "lan-dns 没装，不该有规则"
    }

    if (-not $lanDnsInstalled) {
        Say "  → 这台机器还没装 lan-dns，上面几项按「未安装」跳过，不算失败。"
        Say "    装完 templates\lan-dns\install-windows.ps1 再跑一次本脚本，"
        Say "    计划任务、53 端口和防火墙会变成强制项。"
    }
}

# ---------------------------------------------------------------------------
# 6. Docker
# ---------------------------------------------------------------------------
Say ""
Say "== 6. Docker ==" "Cyan"

$DockerBin = ""
if ($OnWindows) {
    $cands = @()
    if ($env:ProgramFiles) { $cands += (Join-Path $env:ProgramFiles "Docker\Docker\resources\bin\docker.exe") }
    if ($env:ProgramData) { $cands += (Join-Path $env:ProgramData "DockerDesktop\version-bin\docker.exe") }
    foreach ($c in $cands) { if (-not $DockerBin -and (Test-Path -LiteralPath $c)) { $DockerBin = $c } }
    if (-not $DockerBin) {
        $cmd = Get-Command docker.exe -ErrorAction SilentlyContinue
        if ($cmd) { $DockerBin = $cmd.Source }
    }
} else {
    $cmd = Get-Command docker -ErrorAction SilentlyContinue
    if ($cmd) { $DockerBin = $cmd.Source }
}

if (-not $DockerBin) {
    Check-Skip -Name "Docker CLI" -Detail "没找到"
} else {
    Check-Ok -Name "Docker CLI" -Detail $DockerBin
    $info = Invoke-NativeCmd -Exe $DockerBin -Arguments @("info")
    if ($info.ExitCode -eq 0) {
        Check-Ok -Name "Docker 引擎在跑"
        $nets = Invoke-NativeCmd -Exe $DockerBin -Arguments @("network", "ls")
        if ($nets.Output -match "homelab-net") {
            Check-Ok -Name "共享网络 homelab-net 存在"
        } else {
            Check-Skip -Name "共享网络 homelab-net" -Detail "还没建（docker network create homelab-net）"
        }
    } else {
        Check-Fail -Name "Docker 引擎在跑" -Detail "CLI 在但引擎没响应（Docker Desktop 要手动启动过）"
    }
}

# ---------------------------------------------------------------------------
# 汇总
# ---------------------------------------------------------------------------
Say ""
Say "========================================" "Cyan"
Say " 结果：通过 $($script:Pass) 项，失败 $($script:Fail) 项，跳过 $($script:Skip) 项" "Cyan"
Say "========================================" "Cyan"
Say "日志已写入 $LogFile"
Say "把这份日志贴回来，我按 FAIL 项逐个改。"

Save-Log

if ($script:Fail -gt 0) { exit 1 }
exit 0
