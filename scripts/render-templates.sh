#!/bin/bash
# 从 homelab.env + routes.tsv 生成网关配置。
#
# 只有这两个文件需要按环境改，其余都由这里生成。
#
# 用法：bash scripts/render-templates.sh
set -euo pipefail

KIT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
ENV_FILE="${HOMELAB_ENV:-$KIT_DIR/homelab.env}"
ROUTES_FILE="${HOMELAB_ROUTES:-$KIT_DIR/routes.tsv}"

[ -f "$ENV_FILE" ] || { echo "找不到 $ENV_FILE，先 cp templates/homelab.env.example homelab.env" >&2; exit 1; }
[ -f "$ROUTES_FILE" ] || { echo "找不到 $ROUTES_FILE，先 cp templates/routes.tsv.example routes.tsv" >&2; exit 1; }

set -a
. "$ENV_FILE"
set +a

: "${HOMELAB_ROOT:?homelab.env 里没填 HOMELAB_ROOT}"
: "${DOMAIN:?homelab.env 里没填 DOMAIN}"
: "${CERT_DIR:?homelab.env 里没填 CERT_DIR}"
: "${GATEWAY_HTTP_PORT:?homelab.env 里没填 GATEWAY_HTTP_PORT}"
: "${GATEWAY_HTTPS_PORT:?homelab.env 里没填 GATEWAY_HTTPS_PORT}"

GW_DIR="$HOMELAB_ROOT/gateway"
mkdir -p "$GW_DIR" "$HOMELAB_ROOT/config" "$HOMELAB_ROOT/logs" "$HOMELAB_ROOT/data"

UPSTREAM_TMP="$(mktemp)"
LOCATION_TMP="$(mktemp)"
trap 'rm -f "$UPSTREAM_TMP" "$LOCATION_TMP"' EXIT

# ---------------------------------------------------------------------------
# 解析路由表
# ---------------------------------------------------------------------------
# 四个字段：前缀 upstream名 目标 模式
#   模式 prefix —— 后端自带 context-path，proxy_pass 不带尾斜杠，前缀原样透传
#   模式 strip —— 后端没有 context-path，proxy_pass 带尾斜杠，前缀被剥掉
#   目标以 / 开头 —— 静态目录，用 alias
#   目标为 local —— 网关内置 location（healthz）
# ---------------------------------------------------------------------------
: > "$UPSTREAM_TMP"
: > "$LOCATION_TMP"
declared_upstreams=""

while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    line="$(echo "$line" | tr -s '[:space:]' ' ')"
    # 去首尾空格：注释行去掉 # 后会剩下一个空格，不是空串，
    # 直接判空会漏掉它，然后被当成「字段不够」报错
    line="$(echo "$line" | sed -e 's/^ *//' -e 's/ *$//')"
    [ -z "$line" ] && continue

    set -- $line
    [ "$#" -ge 4 ] || { echo "routes.tsv 这一行字段不够: $line" >&2; exit 1; }
    prefix="$1"; upstream="$2"; target="$3"; mode="$4"

    case "$prefix" in
        /) echo "前缀不能是 /: $line" >&2; exit 1 ;;
    esac
    case "$mode" in
        prefix|strip) ;;
        *) echo "模式只能是 prefix 或 strip: $line" >&2; exit 1 ;;
    esac

    # 前缀统一去掉尾斜杠，尾斜杠由模式决定
    prefix="${prefix%/}"

    # 内置 location（不配 upstream）
    if [ "$target" = "local" ]; then
        {
            echo "location = $prefix {"
            echo "    access_log off;"
            echo "    default_type text/plain;"
            echo "    return 200 \"ok\\n\";"
            echo "}"
            echo
        } >> "$LOCATION_TMP"
        continue
    fi

    # 静态目录：alias 的 location 必须带尾斜杠，否则目录名会拼错
    if [ "${target#/}" != "$target" ]; then
        {
            echo "location $prefix/ {"
            echo "    alias $target;"
            echo "    autoindex off;"
            echo "    add_header Content-Disposition \"attachment\";"
            echo "}"
            echo
        } >> "$LOCATION_TMP"
        continue
    fi

    # 反向代理
    # upstream 块只声明一次：多行路由可以共用一个 upstream 名，
    # 重复声明 nginx 会报 duplicate upstream 直接起不来
    if ! printf '%s\n' "$declared_upstreams" | grep -qx "$upstream"; then
        declared_upstreams="$declared_upstreams$upstream
"
        {
            echo "    upstream $upstream {"
            echo "        server $target;"
            echo "    }"
            echo
        } >> "$UPSTREAM_TMP"
    fi

    # proxy_pass 后面那个分号由输出语句统一加，这里不要再带
    #
    # strip 模式：location 带尾斜杠 + proxy_pass 带 URI 部分
    #   nginx 用 proxy_pass 的 URI 部分替换掉匹配到的 location 前缀，
    #   所以 location 和 proxy_pass 必须同时带尾斜杠，
    #   只给 proxy_pass 加尾斜杠会得到 //api/hello 这种双斜杠路径
    #
    # prefix 模式：两边都不带尾斜杠
    #   proxy_pass 不含 URI 部分时 nginx 原样透传请求路径，前缀由后端自己剥
    if [ "$mode" = "strip" ]; then
        loc="$prefix/"
        pass="http://$upstream/"
    else
        loc="$prefix"
        pass="http://$upstream"
    fi

    {
        echo "# $prefix → $target （$mode）"
        echo "location $loc {"
        echo "    proxy_pass $pass;"
        echo "    proxy_set_header Host \$host;"
        echo "    proxy_set_header X-Real-IP \$remote_addr;"
        echo "    proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;"
        echo "    proxy_set_header X-Forwarded-Proto \$scheme;"
        echo "    proxy_http_version 1.1;"
        echo "    proxy_set_header Upgrade \$http_upgrade;"
        echo "    proxy_set_header Connection \$connection_upgrade;"
        echo "    proxy_read_timeout 3600s;"
        echo "    proxy_send_timeout 60s;"
        echo "    client_max_body_size 200M;"
        echo "}"
        echo
    } >> "$LOCATION_TMP"
done < "$ROUTES_FILE"

if [ ! -s "$UPSTREAM_TMP" ] && [ ! -s "$LOCATION_TMP" ]; then
    echo "routes.tsv 里没有有效路由" >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# 渲染
# ---------------------------------------------------------------------------
render() {
    local template="$1" out="$2"
    sed "/@@UPSTREAM_BLOCK@@/r $UPSTREAM_TMP" "$template" \
        | sed "/@@UPSTREAM_BLOCK@@/d" \
        | sed "/@@LOCATION_BLOCK@@/r $LOCATION_TMP" \
        | sed "/@@LOCATION_BLOCK@@/d" \
        | sed -e "s|@@DOMAIN@@|$DOMAIN|g" \
              -e "s|@@CERT_DIR@@|$CERT_DIR|g" \
              -e "s|@@HTTP_PORT@@|$GATEWAY_HTTP_PORT|g" \
              -e "s|@@HTTPS_PORT@@|$GATEWAY_HTTPS_PORT|g" \
              -e "s|@@CONTAINER_NAME@@|${GATEWAY_CONTAINER_NAME:-homelab-gateway}|g" \
        > "$out"
}

render "$KIT_DIR/templates/gateway/nginx-gateway.conf.template"        "$GW_DIR/nginx-gateway.conf"
render "$KIT_DIR/templates/gateway/nginx-gateway-locations.conf.template" "$GW_DIR/nginx-gateway-locations.conf"
render "$KIT_DIR/templates/gateway/docker-compose.yml.template"         "$GW_DIR/docker-compose.yml"

# 分流 DNS 覆盖表：把对外域名指到本机局域网 IP
if [ "${SPLIT_DNS_ENABLED:-false}" = "true" ] && [ -n "${LAN_IP:-}" ]; then
    HOSTS_FILE="${DNS_HOSTS_FILE:-$HOMELAB_ROOT/config/lan-dns.hosts}"
    mkdir -p "$(dirname "$HOSTS_FILE")"
    if [ ! -f "$HOSTS_FILE" ]; then
        cat > "$HOSTS_FILE" <<EOF
# lan-dns 覆盖表：每行 域名=IPv4，# 开头是注释。子域名自动命中。
$DOMAIN=$LAN_IP
EOF
        echo "生成了覆盖表 $HOSTS_FILE"
    else
        echo "覆盖表已存在，未覆盖：$HOSTS_FILE（要改就手工编辑，然后重载服务）"
    fi
fi

# ---------------------------------------------------------------------------
# 共享网络：网关和所有后端容器共用，建一次就够
# ---------------------------------------------------------------------------
# 网关和后端两个 compose 项目都必须写 external: true，
# 所以这个网络得手工建、名字固定为 homelab-net。
DOCKER_CMD="${DOCKER_BIN:-docker}"
if command -v "$DOCKER_CMD" >/dev/null 2>&1; then
	if ! "$DOCKER_CMD" network inspect homelab-net >/dev/null 2>&1; then
		"$DOCKER_CMD" network create homelab-net >/dev/null && echo "已创建共享网络 homelab-net"
	fi
else
	echo "找不到 docker 命令，跳过建网络（网关启动前记得：docker network create homelab-net）" >&2
fi

echo
echo "已生成："
echo "  $GW_DIR/nginx-gateway.conf"
echo "  $GW_DIR/nginx-gateway-locations.conf"
echo "  $GW_DIR/docker-compose.yml"
echo
echo "下一步："
echo "  1) 在一次性容器里预校验语法（别让网关因为一个分号停机）："
echo "     cd $GW_DIR && $DOCKER_BIN run --rm --network homelab-net \\"
echo "       -v \"\$PWD/nginx-gateway.conf:/etc/nginx/nginx.conf:ro\" \\"
echo "       -v \"\$PWD/nginx-gateway-locations.conf:/etc/nginx/gateway-locations.conf:ro\" \\"
echo "       -v \"$CERT_DIR:/etc/letsencrypt:ro\" nginx:alpine nginx -t"
echo "     注意：必须接 homelab-net。nginx 启动时要解析 upstream 域名，"
echo "     用 --network none 会报 host not found in upstream。"
echo "  2) 预校验通过后重建网关容器："
echo "     cd $GW_DIR && $DOCKER_BIN compose up -d --force-recreate gateway"
echo "  3) 跑验收：bash scripts/verify-home-path.sh"
