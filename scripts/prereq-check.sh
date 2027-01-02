#!/bin/bash
# 前置条件盘点：把「缺什么」分成自己能补的（A）、必须用户配合的（B）、有替代的（C），
# 并给出每一项的判定结果。
#
# 用法：
#   bash scripts/prereq-check.sh              # 打印清单（markdown）
#   bash scripts/prereq-check.sh --write      # 写到 prereq-checklist.md
#
# 输出可以直接粘进 templates/prereq-checklist.template.md。
set -uo pipefail

KIT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
ENV_FILE="${HOMELAB_ENV:-$KIT_DIR/homelab.env}"
OUT_FILE="$KIT_DIR/prereq-checklist.md"

WRITE=0
[ "${1:-}" = "--write" ] && WRITE=1
TMPFILE=""
if [ "$WRITE" -eq 1 ]; then
    TMPFILE="$(mktemp)"
    exec 3>&1
    exec > "$TMPFILE"
fi

# 读配置（没有就当全空，不报错）
if [ -f "$ENV_FILE" ]; then
    set -a; . "$ENV_FILE"; set +a
fi

have() { command -v "$1" >/dev/null 2>&1; }

A_OK=0
A_MISS=0
B_LIST=""
B_COUNT=0

# ---------------------------------------------------------------- A 类：自己补

echo "## 一、Agent 已自动补齐"
echo
echo "| 项目 | 状态 | 判定 |"
echo "|---|---|---|"

row() {  # row <名称> <状态> <判定说明>
    printf '| %s | %s | %s |\n' "$1" "$2" "$3"
    if [ "$2" = "✅" ]; then A_OK=$((A_OK + 1)); else A_MISS=$((A_MISS + 1)); fi
}

# 1) Docker
DOCKER_BIN="${DOCKER_BIN:-}"
if [ -z "$DOCKER_BIN" ] && have docker; then DOCKER_BIN="$(command -v docker)"; fi
if [ -z "$DOCKER_BIN" ]; then
    row "Docker 运行时" "❌" "没找到 CLI —— macOS/Windows: brew install --cask docker-desktop；Linux: 发行版包管理器"
elif ! "$DOCKER_BIN" info >/dev/null 2>&1; then
    row "Docker 引擎" "❌" "CLI 在 $DOCKER_BIN，但引擎没响应 —— macOS: open -a Docker；Linux: systemctl start docker"
else
    row "Docker 运行时" "✅" "docker info 通过（$DOCKER_BIN）"
fi

# 2) Go（编 lan-dns 用）
if have go; then
    row "Go 工具链" "✅" "$(go version 2>/dev/null | head -1)"
else
    row "Go 工具链" "❌" "没装 —— lan-dns 需要 Go 1.21+；brew install go 或官方 tar 包"
fi

# 3) MySQL
MYSQL_BIN=""
if [ -n "${MYSQL_HOME:-}" ]; then MYSQL_BIN="$MYSQL_HOME/bin/mysql"; fi
if [ -z "$MYSQL_BIN" ] && have mysql; then MYSQL_BIN="$(command -v mysql)"; fi
if [ -z "$MYSQL_BIN" ]; then
    row "MySQL" "❌" "没找到 —— 官方 tar/zip 包解到 \$HOMELAB_ROOT 或 /usr/local，再注册系统服务"
elif "$MYSQL_BIN" -e "select 1" >/dev/null 2>&1; then
    row "MySQL" "✅" "select 1 通过（$MYSQL_BIN）"
else
    row "MySQL" "❌" "客户端在但连不上 —— 确认实例在跑、socket/端口对得上"
fi

# 4) acme.sh
if have acme.sh || [ -x "$HOME/.local/share/acme.sh/acme.sh" ]; then
    row "acme.sh" "✅" "已安装"
else
    row "acme.sh" "❌" "没装 —— curl https://get.acme.sh \| sh -s email=<你的邮箱>（国内可走 gitee 镜像）"
fi

# 5) python3（DDNS 脚本要）
PY_BIN=""
if have python3; then PY_BIN="$(command -v python3)"; elif have python; then PY_BIN="$(command -v python)"; fi
if [ -z "$PY_BIN" ]; then
    row "python3" "❌" "没装 —— DDNS 更新脚本要它（公网 IP 变了靠它改 DNS 记录）；brew install python3 或官方安装包"
else
    row "python3" "✅" "$("$PY_BIN" --version 2>/dev/null | head -1)"
fi

# 6) cloudflared（只有 tunnel 模式要）
if [ "${ENTRY_MODE:-direct}" = "tunnel" ]; then
    if have cloudflared; then
        row "cloudflared" "✅" "$(cloudflared --version 2>/dev/null | head -1)"
    else
        row "cloudflared" "❌" "没装 —— tunnel 模式要它当客户端：brew install cloudflared 或官方安装包；装完还要 cloudflared tunnel login，在浏览器里授权"
    fi
fi

# 7) 共享网络
if [ -n "$DOCKER_BIN" ] && "$DOCKER_BIN" network ls 2>/dev/null | grep -q 'homelab-net'; then
    row "共享网络 homelab-net" "✅" "docker network ls 里有"
else
    row "共享网络 homelab-net" "❌" "docker network create homelab-net（只建一次，所有 compose 用 external: true）"
fi

# 8) 运行目录
ROOT="${HOMELAB_ROOT:-$HOME/homelab}"
MISSING_DIRS=""
for d in gateway apps config data logs scripts; do
    [ -d "$ROOT/$d" ] || MISSING_DIRS="$MISSING_DIRS $d"
done
if [ -z "$MISSING_DIRS" ]; then
    row "运行目录" "✅" "$ROOT 下 6 个目录都在"
else
    row "运行目录" "❌" "缺:$MISSING_DIRS —— mkdir -p $ROOT/{gateway,apps,config,data,logs,scripts}"
fi

# 9) 配置文件
if [ -f "$ENV_FILE" ]; then
    TODO_N=$(grep -c 'TODO' "$ENV_FILE" 2>/dev/null | head -1)
    [ -z "$TODO_N" ] && TODO_N=0
    if [ "$TODO_N" -eq 0 ]; then
        row "homelab.env" "✅" "存在且没有 TODO"
    else
        row "homelab.env" "❌" "还有 $TODO_N 处 TODO —— 全部填完再往下走"
    fi
else
    row "homelab.env" "❌" "不存在 —— cp templates/homelab.env.example homelab.env"
fi

# ---------------------------------------------------------------- B 类：用户配合

echo
echo "## 二、需要你配合"
echo

b() {  # b <事项说明>
    B_COUNT=$((B_COUNT + 1))
    B_LIST="$B_LIST$B_COUNT. $1
"
}

if [ -z "${DOMAIN:-}" ]; then
    b "**域名** —— 证书、DNS 记录、客户端地址都要它。注册一个便宜、支持改 NS 的域名；注册后先把 NS 指到 Cloudflare（\`dig NS <域名>\` 能查到才算好）。"
fi
if [ -z "${PUBLIC_IP:-}" ]; then
    b "**公网 IP** —— 用境内服务查（myip.ipip.net / ip.3322.net），境外服务在这条线路上会显示透明代理的地址。"
fi
if [ -z "${LAN_IP:-}" ]; then
    b "**本机局域网 IP** —— 默认路由那张网卡的地址。拿它去路由器做端口映射和 DHCP 静态绑定。"
fi
if [ "${TLS_MODE:-letsencrypt-dns01}" = "letsencrypt-dns01" ] && [ -z "${CF_Token:-}" ]; then
    b "**Cloudflare 账号** —— 签证书（DNS-01）、DDNS 自动更新 IP、备用隧道入口都要用它。要邮箱注册，可能要 2FA；在 Dashboard 里加站点，等域名状态变成 Active。"
    b "**DNS API Token** —— 给 Agent 用的「DNS 机器人钥匙」，用来写证书的 TXT 记录和 DDNS 的 A 记录。在 DNS 服务商后台建，权限只要 Zone:DNS:Edit + Zone:Zone:Read，范围只给这一个域名，不要 Global。填进 homelab.env 的 CF_Token。"
fi
if [ -z "${ENTRY_MODE:-}" ]; then
    b "**入口方案** —— 自建直连（direct）还是 Cloudflare Tunnel（tunnel）：有域名且 443 通选 direct，没有域名或 80/443 被封选 tunnel。"
fi

if [ "$(id -u)" != "0" ]; then
    b "**管理员权限** —— 绑 53 端口、装系统服务/计划任务、放防火墙规则都要提权。密码你自己在终端里输，Agent 不代输；macOS 用 sudo，Windows 用「以管理员身份运行」的 PowerShell。"
fi

b "**路由器 / 光猫后台** —— 端口映射要在后台配。先试机身标签上的默认密码，登录后改掉默认密码；改完把「公网端口 → 内网 IP:网关端口」这条规则存上。"
b "**80/443 从外面通不通** —— 用手机流量（关 Wi-Fi）访问 http://<域名> 和 https://<域名>，把结论告诉 Agent，它决定 TLS_MODE。"
b "**从外面访问一次** —— 验收必须从家外面打一次，在家里 Wi-Fi 上测不作数。手机流量（关 Wi-Fi）访问一次；或用免注册的多地测速服务。"

if [ "$B_COUNT" -eq 0 ]; then
    echo "（配置里的必需项都齐了。）"
else
    printf '%s' "$B_LIST"
fi

# ---------------------------------------------------------------- C 类：降级

echo
echo "## 三、降级方案"
echo
echo "| 缺什么 | 替代 | 代价 |"
echo "|---|---|---|"
echo "| 域名 | Cloudflare Tunnel 临时域名 / 自签证书 + IP 访问 | 临时域名会变；自签证书客户端要手动信任 |"
echo "| 没有 Cloudflare 账号 | 阿里云 / 腾讯云 DNS API，或 HTTP-01 | 要另开一家账号；HTTP-01 要求 80 端口对外通 |"
echo "| 公网 IP（CGNAT） | 只能走 Cloudflare Tunnel | 流量经过第三方边缘，隧道断了就全断 |"
echo "| 路由器后台密码 | 用户自己配，或改走隧道（不需要端口映射） | 隧道方案少了端口映射这一层确定性 |"

# ---------------------------------------------------------------- 结论

echo
echo "---"
echo "A 类已就绪 $A_OK 项，待补 $A_MISS 项；B 类待问 $B_COUNT 项。"
echo "A 类请直接装完并自检；B 类一次性问出去，同时继续做不依赖它们的部分。"

if [ "$WRITE" -eq 1 ]; then
    {
        echo "# 前置条件清单"
        echo
        echo "> 生成时间：$(date '+%Y-%m-%d %H:%M')    机器：$(uname -s)/$(uname -m)"
        echo "> 配置来源：$ENV_FILE"
        echo
        cat "$TMPFILE"
    } > "$OUT_FILE"
    rm -f "$TMPFILE"
    exec 1>&3
    echo "已写入 $OUT_FILE"
fi
