#!/bin/bash
# 端口选择：给一个用途挑一个当前没人用的端口。
#
# 规则：
#   - 避开运营商线路级封禁的端口（25/80/443/445/8080/8443）
#   - 避开常见服务默认端口（3306/6379/27017/53…）
#   - 避开 Docker 已经发布的端口（容器发布和宿主机监听会打架）
#
# 用法：
#   bash scripts/select-ports.sh 9443          # 找一个替代 9443 的端口
#   bash scripts/select-ports.sh --range 3000 3100
set -uo pipefail

PREFERRED=""
RANGE_START=3000
RANGE_END=3100

while [ $# -gt 0 ]; do
    case "$1" in
        --range) RANGE_START="$2"; RANGE_END="$3"; shift 3 ;;
        *) PREFERRED="$1"; shift ;;
    esac
done

BLOCKED="25 80 443 445 8080 8443 53 3306 6379 27017 22 23 25 110 143 465 587 993 995"

used_ports() {
    if command -v lsof >/dev/null 2>&1; then
        lsof -nP -iTCP -sTCP:LISTEN 2>/dev/null | awk 'NR>1{print $9}' | sed 's/.*://'
    elif command -v ss >/dev/null 2>&1; then
        ss -ltn 2>/dev/null | awk 'NR>1{print $4}' | sed 's/.*://'
    fi
    # Docker 已发布的端口也算
    if command -v docker >/dev/null 2>&1; then
        docker ps --format '{{.Ports}}' 2>/dev/null | grep -oE '[0-9]+->' | tr -d '->'
    fi
}

USED=$(used_ports | sort -n -u)

is_free() {
    local p="$1"
    for b in $BLOCKED; do [ "$p" = "$b" ] && return 1; done
    echo "$USED" | grep -qx "$p" && return 1
    return 0
}

if [ -n "$PREFERRED" ] && is_free "$PREFERRED"; then
    echo "$PREFERRED"
    exit 0
fi

for p in $(seq "$RANGE_START" "$RANGE_END"); do
    if is_free "$p"; then
        echo "$p"
        exit 0
    fi
done

echo "" >&2
echo "在 $RANGE_START-$RANGE_END 里没有空闲端口了。已占用：$USED" >&2
exit 1
