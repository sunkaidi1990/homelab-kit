#!/bin/bash
# 一条命令验证全链路：demo 后端 → 网关路径前缀路由 → TLS → 隔离 → 验收。
#
# 这个脚本自己生成 homelab.env / routes.tsv / 自签证书，全部落在临时目录里，
# 不碰仓库里的任何文件，也不碰你的真实配置。
#
# 用法：
#   bash examples/demo-app/run.sh up     启动并验收
#   bash examples/demo-app/run.sh down   清理
set -euo pipefail

KIT_DIR="$(cd "$(dirname "$0")/../.." && pwd)"
DEMO_DIR="$(cd "$(dirname "$0")" && pwd)"
WORK="${HOMELAB_DEMO_WORK:-${TMPDIR:-/tmp}/homelab-kit-demo}"
DOMAIN="home.example.com"
# 端口和容器名都跟真实部署错开：demo 不能动你正在跑的网关
# （Docker 不允许同名容器，端口也会撞）
HTTP_PORT="${DEMO_HTTP_PORT:-18082}"
HTTPS_PORT="${DEMO_HTTPS_PORT:-19443}"
GATEWAY_NAME="homelab-demo-gateway"
DOCKER="${DOCKER_BIN:-docker}"
CERT_DIR="$WORK/certs"

fail=0
ok()   { printf '  \033[32mOK\033[0m   %s\n' "$1"; }
bad()  { printf '  \033[31mFAIL\033[0m %s\n' "$1"; fail=$((fail+1)); }

write_demo_config() {
	mkdir -p "$WORK/gateway" "$CERT_DIR/live/$DOMAIN"

	cat > "$WORK/homelab.env" <<EOF
# demo 用的环境配置：全是占位值，只在临时目录里生效
HOMELAB_NAME=homelab-demo
OS=$( [ "$(uname -s)" = "Darwin" ] && echo macos || echo linux )
HOMELAB_ROOT=$WORK
DOCKER_BIN=$DOCKER
GATEWAY_HTTP_PORT=$HTTP_PORT
GATEWAY_HTTPS_PORT=$HTTPS_PORT
GATEWAY_CONTAINER_NAME=$GATEWAY_NAME
DOMAIN=$DOMAIN
TLS_MODE=selfsigned
CERT_DIR=$CERT_DIR
SPLIT_DNS_ENABLED=false
EOF

	# 四列：前缀 / upstream / 目标 / 模式
	#   strip  —— proxy_pass 带 URI 部分，前缀被剥掉：/demo-api/api/hello -> 后端 /api/hello
	#   prefix —— proxy_pass 不带 URI 部分，前缀原样透传：后端自己剥
	#   local  —— 网关内置 location
	cat > "$WORK/routes.tsv" <<EOF
# 前缀          upstream    目标            模式
/demo-api       demo_app    demo-app:8080   strip
/demo-prefix    demo_app    demo-app:8080   prefix
/health         local       local           prefix
EOF
}

make_selfsigned_cert() {
	if [ -f "$CERT_DIR/live/$DOMAIN/fullchain.pem" ]; then
		return
	fi
	openssl req -x509 -newkey rsa:2048 -nodes -days 30 \
		-keyout "$CERT_DIR/live/$DOMAIN/privkey.pem" \
		-out "$CERT_DIR/live/$DOMAIN/fullchain.pem" \
		-subj "/CN=$DOMAIN" >/dev/null 2>&1
	echo "已生成自签证书（demo 用，curl 需要 -k）"
}

cmd_up() {
	echo "== 1. 生成 demo 配置 =="
	write_demo_config
	make_selfsigned_cert

	echo "== 2. 共享网络 =="
	# 网关和 demo 后端是两个 compose 项目，必须共用同一个外部网络
	if ! "$DOCKER" network inspect homelab-net >/dev/null 2>&1; then
		"$DOCKER" network create homelab-net >/dev/null
	fi
	ok "homelab-net 就绪"

	echo "== 3. demo 后端 =="
	"$DOCKER" compose -p demo-app -f "$DEMO_DIR/docker-compose.yml" up -d >/dev/null
	ok "demo-app 已启动（不发布端口，只有网关能访问）"

	echo "== 4. 渲染网关配置 =="
	HOMELAB_ENV="$WORK/homelab.env" HOMELAB_ROUTES="$WORK/routes.tsv" \
		bash "$KIT_DIR/scripts/render-templates.sh" >/dev/null
	ok "网关配置已生成到 $WORK/gateway"

	echo "== 5. 预校验 nginx 语法 =="
	# 别让网关因为一个分号停机：先在一次性容器里 nginx -t
	# 必须接 homelab-net：nginx 启动时要解析 upstream 域名，
	# 用 --network none 会报 host not found in upstream
	if "$DOCKER" run --rm --network homelab-net \
		-v "$WORK/gateway/nginx-gateway.conf:/etc/nginx/nginx.conf:ro" \
		-v "$WORK/gateway/nginx-gateway-locations.conf:/etc/nginx/gateway-locations.conf:ro" \
		-v "$CERT_DIR:/etc/letsencrypt:ro" nginx:alpine nginx -t >/dev/null 2>&1; then
		ok "nginx 配置语法正确"
	else
		bad "nginx 配置语法有问题，先别启动网关"
		return 1
	fi

	echo "== 6. 启动网关 =="
	(cd "$WORK/gateway" && "$DOCKER" compose -p homelab-demo up -d >/dev/null)
	ok "网关已启动（容器 $GATEWAY_NAME，端口 $HTTP_PORT / $HTTPS_PORT）"

	echo "== 7. 验收 =="
	# 容器 Started 不等于 nginx 已经能应答了，先等它真正 listening
	ready=""
	for _ in $(seq 1 30); do
		if curl -fsS --max-time 2 "http://127.0.0.1:$HTTP_PORT/health" >/dev/null 2>&1; then
			ready=1
			break
		fi
		sleep 1
	done
	if [ -z "$ready" ]; then
		bad "网关 30 秒内没应答，先看日志：docker logs $GATEWAY_NAME"
	else
		ok "网关已就绪"
	fi

	body=$(curl -fsS --max-time 5 "http://127.0.0.1:$HTTP_PORT/health" 2>/dev/null || true)
	if [ "$body" = "ok" ]; then
		ok "HTTP /health -> ok"
	else
		bad "HTTP /health -> '${body:-无应答}'"
	fi

	body=$(curl -fsS --max-time 5 "http://127.0.0.1:$HTTP_PORT/demo-api/api/hello" 2>/dev/null || true)
	case "$body" in
		*'"path":"/api/hello"'*)
			ok "strip 模式：前缀被剥掉，后端收到 /api/hello" ;;
		*)
			bad "strip 模式不对：后端收到 ${body:-无应答}" ;;
	esac

	body=$(curl -fsS --max-time 5 "http://127.0.0.1:$HTTP_PORT/demo-prefix/api/hello" 2>/dev/null || true)
	case "$body" in
		*'"path":"/demo-prefix/api/hello"'*)
			ok "prefix 模式：前缀原样透传，后端自己剥" ;;
		*)
			bad "prefix 模式不对：后端收到 ${body:-无应答}" ;;
	esac

	body=$(curl -fsSk --max-time 5 "https://127.0.0.1:$HTTPS_PORT/demo-api/api/hello" 2>/dev/null || true)
	case "$body" in
		*'"path":"/api/hello"'*)
			ok "TLS 入口（:$HTTPS_PORT）同样通" ;;
		*)
			bad "TLS 入口不通：${body:-无应答}" ;;
	esac

	# 隔离检查：后端不该有任何宿主机监听点
	if curl -fsS --max-time 3 "http://127.0.0.1:8080/" >/dev/null 2>&1; then
		bad "后端在宿主机上有监听点——它本来不该被直接访问"
	else
		ok "后端没有对外监听点（只有网关能访问）"
	fi

	echo
	if [ "$fail" -gt 0 ]; then
		echo "结果：$fail 项失败。排查顺序：docker logs $GATEWAY_NAME；docker logs demo-app"
		return 1
	fi
	echo "结果：全部通过"
	echo
	echo "清理：bash examples/demo-app/run.sh down"
}

cmd_down() {
	(cd "$WORK/gateway" 2>/dev/null && "$DOCKER" compose -p homelab-demo down >/dev/null 2>&1) || true
	"$DOCKER" compose -p demo-app -f "$DEMO_DIR/docker-compose.yml" down >/dev/null 2>&1 || true
	rm -rf "$WORK"
	echo "已清理（$WORK）"
}

case "${1:-up}" in
	up) cmd_up ;;
	down) cmd_down ;;
	*) echo "用法: $0 [up|down]" >&2; exit 1 ;;
esac
