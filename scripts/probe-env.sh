#!/bin/bash
# 环境探测：把 homelab.env 里能自动探测的项填好，剩下的列成待办。
#
# 用法：bash scripts/probe-env.sh            # 只打印
#       bash scripts/probe-env.sh --write    # 写进 homelab.env
#
# 探测不到、需要用户回答的项会以 TODO 标出。
set -uo pipefail

KIT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
ENV_FILE="${HOMELAB_ENV:-$KIT_DIR/homelab.env}"
WRITE=0
[ "${1:-}" = "--write" ] && WRITE=1

have() { command -v "$1" >/dev/null 2>&1; }

echo "=== 操作系统 ==="
OS_NAME=$(uname -s)
ARCH=$(uname -m)
echo "  系统: $OS_NAME    架构: $ARCH"
case "$OS_NAME" in
    Darwin) echo "  → 用 scripts/*.sh 与 templates/lan-dns/install-macos.sh" ;;
    Linux)  echo "  → 用 scripts/*.sh；Docker Engine 需要 host.docker.internal 的 extra_hosts" ;;
    *)      echo "  → Windows：用 scripts\\*.ps1 与 templates\\lan-dns\\install-windows.ps1" ;;
esac

echo
echo "=== 默认网卡与局域网 IP ==="
LAN_IFACE=""; LAN_IP=""
if have route && have ipconfig; then
    LAN_IFACE=$(route -n get default 2>/dev/null | awk '/interface:/{print $2}')
    [ -n "$LAN_IFACE" ] && LAN_IP=$(ipconfig getifaddr "$LAN_IFACE" 2>/dev/null)
elif have ip; then
    LAN_IFACE=$(ip route get 1.1.1.1 2>/dev/null | grep -oP 'dev \K\S+')
    [ -n "$LAN_IFACE" ] && LAN_IP=$(ip -4 addr show "$LAN_IFACE" 2>/dev/null | grep -oP 'inet \K[\d.]+')
fi
if [ -z "$LAN_IP" ]; then
    echo "  取不到（可能没联网或需要 sudo）"
else
    echo "  网卡: ${LAN_IFACE:-?}"
    echo "  IP:   $LAN_IP"
    echo "  ⚠ 这个值会漂。给这台机器设 DHCP 静态绑定，端口转发目标也用它。"
fi

echo
echo "=== 公网出口 IP ==="
PUBLIC_IP=$(curl -s --max-time 8 https://myip.ipip.net 2>/dev/null | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -1)
[ -z "$PUBLIC_IP" ] && PUBLIC_IP=$(curl -s --max-time 8 http://ip.3322.net 2>/dev/null | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -1)
if [ -n "$PUBLIC_IP" ]; then
    echo "  $PUBLIC_IP"
    echo "  ⚠ 用境内服务查的。境外服务在这条线路上会显示透明代理的地址。"
else
    echo "  取不到"
fi

echo
echo "=== 容器运行时 ==="
DOCKER_BIN=""
for p in "/Applications/Docker.app/Contents/Resources/bin/docker" \
         "/usr/local/bin/docker" "/usr/bin/docker" "/opt/homebrew/bin/docker"; do
    [ -x "$p" ] && { DOCKER_BIN="$p"; break; }
done
if [ -n "$DOCKER_BIN" ]; then
    echo "  CLI: $DOCKER_BIN"
    "$DOCKER_BIN" info >/dev/null 2>&1 && echo "  引擎: 在跑" || echo "  ⚠ 引擎没跑（桌面版 Docker 没启动？）"
    echo "  已发布的端口："
    "$DOCKER_BIN" ps --format '    {{.Names}}\t{{.Ports}}' 2>/dev/null | sed 's/^/  /'
else
    echo "  没找到 docker CLI"
fi

echo
echo "=== 监听中的端口 ==="
if have lsof; then
    lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null | awk 'NR>1{print $9}' | sed 's/.*://' | sort -n -u | tr '\n' ' '
    echo
elif have ss; then
    ss -ltn 2>/dev/null | awk 'NR>1{print $4}' | sed 's/.*://' | sort -n -u | tr '\n' ' '
    echo
fi

echo
echo "=== 磁盘与内存 ==="
df -h "$HOME" 2>/dev/null | tail -1 | awk '{print "  磁盘可用: "$4" ("$5" 已用)"}'
if have sysctl; then
    echo "  内存: $(( $(sysctl -n hw.memsize) / 1024 / 1024 / 1024 )) GB"
elif have free; then
    free -h 2>/dev/null | awk '/^Mem:/{print "  内存: "$2}'
fi

echo
echo "=== 已有的反向代理 / 隧道 ==="
ps aux 2>/dev/null | grep -iE '[n]ginx|[c]addy|[t]raefik|[c]loudflared' | awk '{print "  "$11" "$12}' | head -10

echo
echo "=== 电源与睡眠 ==="
if have pmset; then
    pmset -g custom 2>/dev/null | grep -E 'sleep|autorestart' | sed 's/^/  /'
    echo "  睡眠断言（谁在顶）："
    pmset -g assertions 2>/dev/null | grep -E 'NoIdleSleepAssertion|PreventUserIdleSystemSleep' | sed 's/^/    /' | head -6
fi
if have fdesetup; then
    echo "  $(fdesetup status 2>/dev/null | head -1)"
    echo "  ⚠ FileVault 开着时，断电后无人值守恢复做不到（卡在磁盘解锁界面）"
fi
if [ -f /Library/Preferences/com.apple.loginwindow.plist ]; then
    echo "  自动登录: $(defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser 2>/dev/null || echo '未设置')"
fi

echo
echo "=== 需要你决定的（无法自动探测） ==="
cat <<'TODO'
  [ ] 有域名吗？NS 托管在哪家 DNS？          → DOMAIN / DNS_PROVIDER
  [ ] 家里是几层 NAT？（光猫+路由器=2层）        → SPLIT_DNS_ENABLED
  [ ] 路由器型号和后台管理地址？                → 端口映射怎么配
  [ ] 用自建直连还是 Cloudflare Tunnel？         → ENTRY_MODE
  [ ] 公网 IP 是动态的吗？                      → 要不要 DDNS
  [ ] 80/443 从外面通不通？                     → TLS_MODE
  [ ] 打算跑哪些应用？各自的前缀和端口？        → routes.tsv
  [ ] 有异地备份目标吗？                        → BACKUP_*
  [ ] 磁盘全盘加密开了吗？                      → 能不能做无人值守
TODO

if [ "$WRITE" -eq 1 ]; then
    if [ ! -f "$ENV_FILE" ]; then
        cp "$KIT_DIR/templates/homelab.env.example" "$ENV_FILE"
        echo
        echo "已创建 $ENV_FILE"
    fi
    set_env() {
        local key="$1" val="$2"
        [ -z "$val" ] && return
        if grep -qE "^${key}=" "$ENV_FILE"; then
            sed -i.bak -E "s|^${key}=.*|${key}=${val}|" "$ENV_FILE"
        else
            printf '%s=%s\n' "$key" "$val" >> "$ENV_FILE"
        fi
    }
    set_env OS "$( [ "$OS_NAME" = "Darwin" ] && echo macos || echo linux )"
    set_env LAN_IFACE "$LAN_IFACE"
    set_env LAN_IP "$LAN_IP"
    set_env PUBLIC_IP "$PUBLIC_IP"
    set_env DOCKER_BIN "$DOCKER_BIN"
    echo "已写入探测到的值：OS / LAN_IFACE / LAN_IP / PUBLIC_IP / DOCKER_BIN"
    echo "剩下的 TODO 手工填。$ENV_FILE"
fi
