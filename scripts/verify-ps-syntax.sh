#!/bin/bash
# PowerShell 语法解析检查：不需要在本机装 PowerShell。
#
# 用官方 PowerShell 容器跑解析器，逐个检查仓库里的 .ps1：
#   1) 能不能被 PowerShell 解析器读懂（语法错误、括号不配平都在这里暴露）
#   2) 有没有 UTF-8 BOM（PowerShell 5.1 读无 BOM 的中文文件会按 ANSI 解码 → 乱码）
#
# 用法：bash scripts/verify-ps-syntax.sh
# 退出码 0 = 全部通过；非 0 = 有失败
set -uo pipefail

KIT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
IMAGE="${PWSH_IMAGE:-mcr.microsoft.com/powershell:7.4-ubuntu-22.04}"

command -v docker >/dev/null 2>&1 || {
    echo "没找到 docker。Windows 上直接用系统自带的 powershell.exe 跑同样检查：" >&2
    echo '  powershell -NoProfile -Command "Get-ChildItem -Recurse *.ps1 | % { \$t=\$null;\$e=\$null;' >&2
    echo '    [System.Management.Automation.Language.Parser]::ParseFile(\$_.FullName,[ref]\$t,[ref]\$e)|Out-Null;' >&2
    echo '    if(\$e.Count){ \"FAIL \" + \$_.Name } else { \"OK   \" + \$_.Name } }"' >&2
    exit 2
}

docker run --rm -v "$KIT_DIR:/w" "$IMAGE" pwsh -NoProfile -Command '
$files = Get-ChildItem -Path /w -Recurse -Filter *.ps1 | Sort-Object FullName
$bad = 0
foreach ($f in $files) {
    $tokens = $null; $errors = $null
    [System.Management.Automation.Language.Parser]::ParseFile($f.FullName, [ref]$tokens, [ref]$errors) | Out-Null
    $bytes = [System.IO.File]::ReadAllBytes($f.FullName)
    $hasBom = ($bytes.Length -ge 3 -and $bytes[0] -eq 0xEF -and $bytes[1] -eq 0xBB -and $bytes[2] -eq 0xBF)
    $bom = if ($hasBom) { "BOM" } else { "无BOM" }
    if ($errors.Count -gt 0) {
        $bad++
        Write-Output ("FAIL  {0,-26} {1}  解析错误 {2} 处" -f $f.Name, $bom, $errors.Count)
        foreach ($e in $errors) {
            Write-Output ("      行 {0}: {1}" -f $e.Extent.StartLineNumber, $e.Message)
        }
    } else {
        Write-Output ("OK    {0,-26} {1}  token {2}" -f $f.Name, $bom, $tokens.Count)
    }
}
Write-Output ""
Write-Output ("结果: {0} 个文件, 失败 {1}" -f $files.Count, $bad)
if ($bad -gt 0) { exit 1 }
'
exit $?
