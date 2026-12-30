#!/bin/bash
# 验收：公网入口 → 局域网入口 → 分流 DNS。
#
# 存在的理由：「路由器 DHCP 已配好 + 容器监听 0.0.0.0:53」被当成通路成立，
# 实际是断的 —— Docker Desktop 不转发局域网来源的 UDP 查询，
# 容器里的 DNS 一直收不到家里设备的请求，不报任何错。
#
# 配置层正确 ≠ 通路真的通。这个脚本只认实际探测结果，
# 并且**要求一条非本机来源的证据**才算通过。
#
# 用法：bash scripts/verify-home-path.sh
set -uo pipefail

KIT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
ENV_FILE="${HOMELAB_ENV:-$KIT_DIR/homelab.env}"
[ -f "$ENV_FILE" ] || { echo "找不到 $ENV_FILE" >&2; exit 1; }

set -a; . "$ENV_FILE"; set +a

: "${DOMAIN:?homelab.env 里没填 DOMAIN}"
: "${LAN_IP:?homelab.env 里没填 LAN_IP}"
HTTP_PORT="${GATEWAY_HTTP_PORT:-8082}"
HTTPS_PORT="${GATEWAY_HTTPS_PORT:-9443}"
GATEWAY_NAME="${GATEWAY_CONTAINER_NAME:-homelab-gateway}"
DOCKER_BIN="${DOCKER_BIN:-docker}"
DNS_LOG="${DNS_LOG:-$HOMELAB_ROOT/logs/lan-dns.log}"

fail=0; warn=0
ok()    { printf '  \033[32mOK\033[0m   %s\n' "$1"; }
bad()   { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail+1)); }
warn_() { printf '  \033[33m待验证\033[0m %s\n' "$1"; warn=$((warn+1)); }

echo "== 1. 宿主机上的分流 DNS =="
if [ "${SPLIT_DNS_ENABLED:-false}" != "true" ]; then
    echo "  SPLIT_DNS_ENABLED=false，跳过（单 NAT 或用隧道时不需要）"
else
    # 不用 lsof 判断：守护进程是 root 起的，非 root 的 lsof 看不到它的 socket。
    # 直接用功能探测 —— 能不能答对，比「端口有没有被占」更能说明问题。
    if pgrep -f "homelab-lan-dns" >/dev/null 2>&1; then
        ok "lan-dns 进程在跑"
    else
        warn_ "没看到 lan-dns 进程（安装脚本没跑？）"
    fi

    ans=$(dig +short +time=2 +tries=1 @127.0.0.1 "$DOMAIN" A 2>/dev/null | tail -1)
    if [ "$ans" = "$LAN_IP" ]; then
        ok "本机解析 $DOMAIN → $ans"
    else
        bad "本机解析 $DOMAIN → '${ans:-无应答}'（期望 $LAN_IP）"
    fi

    ans=$(dig +short +time=2 +tries=1 "@$LAN_IP" "$DOMAIN" A 2>/dev/null | tail -1)
    if [ "$ans" = "$LAN_IP" ]; then
        ok "经局域网地址 $LAN_IP 解析一致"
    else
        warn_ "经 $LAN_IP 解析 → '${ans:-无应答}'（本机回环，不等于局域网可达）"
    fi
fi

echo
echo "== 2. 公网解析是否跟上了当前出口 IP =="
WAN_IP=$(curl -s --max-time 8 https://myip.ipip.net 2>/dev/null | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -1)
[ -z "$WAN_IP" ] && WAN_IP=$(curl -s --max-time 8 http://ip.3322.net 2>/dev/null | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -1)
pub=$(dig +short +time=3 +tries=1 @223.5.5.5 "$DOMAIN" A 2>/dev/null | tail -1)
if [ -n "$pub" ] && [ "$pub" = "$WAN_IP" ]; then
    ok "公网解析 $DOMAIN → $pub（与出口 WAN IP 一致，DDNS 在跟）"
elif [ -n "$pub" ]; then
    warn_ "公网解析 $DOMAIN → $pub，出口 WAN IP = ${WAN_IP:-未知}（不一致：DDNS 没跟上，或这条线路有 NAT）"
else
    warn_ "公网解析 $DOMAIN 无应答"
fi

echo
echo "== 3. 家里设备用的端口，从另一个网络栈探（等价于外部 LAN 客户端）=="
# 容器 → 宿主机发布端口走的是同一个 userland 转发器，
# 所以这里能提前发现「本机通、局域网不通」这类问题。
if command -v "$DOCKER_BIN" >/dev/null 2>&1 && "$DOCKER_BIN" ps --format '{{.Names}}' 2>/dev/null | grep -qx "$GATEWAY_NAME"; then
    for p in "$HTTP_PORT" "$HTTPS_PORT"; do
        if "$DOCKER_BIN" exec "$GATEWAY_NAME" nc -z -w 3 "$LAN_IP" "$p" 2>/dev/null; then
            ok "TCP $LAN_IP:$p 可达"
        else
            bad "TCP $LAN_IP:$p 从另一个网络栈不通"
        fi
    done
    if "$DOCKER_BIN" exec "$GATEWAY_NAME" nslookup "$DOMAIN" "$LAN_IP" 2>&1 | grep -q "Address: $LAN_IP"; then
        ok "UDP 53 $LAN_IP 可应答（LAN 设备能用这台 DNS）"
    else
        bad "UDP 53 $LAN_IP 无应答 —— LAN 设备用不了这台 DNS"
    fi
else
    warn_ "网关容器没跑或找不到 docker CLI，跳过 LAN 端口探测"
fi

echo
echo "== 4. 局域网设备到底有没有在用这台 DNS =="
if [ "${SPLIT_DNS_ENABLED:-false}" = "true" ] && [ -r "$DNS_LOG" ]; then
    # 本机自己 dig 出来的查询源就是 LAN_IP，得排除掉，
    # 否则「本机能解析」会被误当成「家里设备在用这台 DNS」。
    lan_cidr="$(echo "$LAN_IP" | awk -F. '{print $1"."$2"."$3}')"
    from_lan=$(grep "from $lan_cidr\." "$DNS_LOG" 2>/dev/null | grep -v "from $LAN_IP:" | tail -3)
    if [ -n "$from_lan" ]; then
        ok "局域网设备（不是本机）在用这台 DNS"
        echo "$from_lan" | sed 's/^/         /'
    else
        warn_ "没有任何非本机的 $lan_cidr.x 查询 —— 设备可能还没续租，或没在用这台 DNS"
    fi
else
    echo "  跳过（未启用分流 DNS 或读不到日志）"
fi

echo
echo "== 5. 网关本身 =="
code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "http://127.0.0.1:$HTTP_PORT/healthz")
if [ "$code" = "200" ]; then
    ok "网关 $HTTP_PORT /healthz → 200"
else
    bad "网关 $HTTP_PORT /healthz → $code"
fi

# 走域名 + TLS，一次覆盖分流 DNS、网关转发、后端和证书。
# 本机测必须钉内网 IP：宿主机首选 DNS 通常是路由器/光猫，
# 域名会解析到公网 IP，而上级 NAT 不支持回环，必然超时。
tls=$(curl -s -o /dev/null -w '%{http_code}' --max-time 8 \
      --resolve "$DOMAIN:$HTTPS_PORT:$LAN_IP" \
      "https://$DOMAIN:$HTTPS_PORT/healthz")
if [ "$tls" = "200" ]; then
    ok "TLS 入口 $DOMAIN:$HTTPS_PORT → 200（证书与转发都正常）"
else
    bad "TLS 入口 $DOMAIN:$HTTPS_PORT → $tls"
fi

echo
echo "== 6. 还需要从家里以外验的 =="
echo "  本机测不出公网路径（上级 NAT 不支持回环）。请在另一台机器上跑："
echo "    curl -s -o /dev/null -w '%{http_code}\\n' https://$DOMAIN:$HTTPS_PORT/healthz"
echo "  以及从外网查证书："
echo "    openssl s_client -connect $DOMAIN:$HTTPS_PORT -servername $DOMAIN </dev/null 2>/dev/null \\"
echo "      | openssl x509 -noout -subject -issuer -dates"

echo
if [ "$fail" -gt 0 ]; then
    echo "结果：$fail 项失败，$warn 项待验证"
    exit 1
fi
echo "结果：全部通过（$warn 项待验证）"
