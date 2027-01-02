#!/bin/bash
# bash 版与 PowerShell 版渲染器逐字节对拍。
#
# 证明的是「Windows 版和 macOS/Linux 版逻辑等价」——
# 两边用同一份 homelab.env + routes.tsv 生成网关配置，产物必须一个字节都不差。
#
# 注意：这验证不了 Windows 专属行为（注册计划任务、绑 53 端口、防火墙规则），
# 那些只能上真机，见 docs/windows-verification.md。
#
# 用法：bash scripts/verify-ps-parity.sh
set -uo pipefail

KIT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
IMAGE="${PWSH_IMAGE:-mcr.microsoft.com/powershell:7.4-ubuntu-22.04}"

command -v docker >/dev/null 2>&1 || { echo "没找到 docker" >&2; exit 2; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# 只带必要文件，容器里跑
cp -R "$KIT_DIR" "$WORK/kit" 2>/dev/null
rm -rf "$WORK/kit/.git"

cat > "$WORK/kit/homelab.env" <<'EOF'
HOMELAB_ROOT=/work/out
OS=linux
LAN_IFACE=eth0
LAN_IP=192.0.2.12
PUBLIC_IP=203.0.113.10
DOMAIN=home.example.com
TLS_MODE=letsencrypt-dns01
CERT_DIR=/work/out/data/certs
GATEWAY_HTTP_PORT=8082
GATEWAY_HTTPS_PORT=9443
GATEWAY_CONTAINER_NAME=homelab-gateway
DOCKER_BIN=/work/bin/docker-stub
COMPOSE_CMD="docker compose"
EOF

cat > "$WORK/kit/routes.tsv" <<'EOF'
/healthz       healthz          local                        strip
/api/          app_backend      host.docker.internal:3003    prefix
/sa-api/       sa_backend       host.docker.internal:4000    strip
/downloads/    static_files     host.docker.internal:9000    strip
/demo-api/     demo_backend     demo-backend:8080            prefix   apps/demo/demo.jar   /demo-api/healthz
EOF

# 部署脚本要用的东西：假的 docker、假的产物、假的 compose
mkdir -p "$WORK/demo" "$WORK/src" "$WORK/bin"
cat > "$WORK/demo/docker-compose.yml" <<'EOF'
services:
  demo-backend:
    image: demo:latest
EOF
: > "$WORK/src/demo.jar"

# 容器里没有 docker，部署脚本要问「compose 里有哪些服务」，这里用假命令顶替
cat > "$WORK/bin/docker-stub" <<'EOF'
#!/bin/bash
if [ "$1" = "compose" ] && [ "$2" = "config" ] && [ "$3" = "--services" ]; then
    echo "demo-backend"
    exit 0
fi
if [ "$1" = "inspect" ]; then
    echo "running"
    exit 0
fi
exit 0
EOF
chmod +x "$WORK/bin/docker-stub"

docker run --rm -v "$WORK:/work" "$IMAGE" bash -lc '
set -e
cd /work/kit
bash scripts/render-templates.sh > /work/bash.log 2>&1 || { echo "bash 渲染失败:"; cat /work/bash.log; exit 1; }
cp -r /work/out /work/out-bash
rm -rf /work/out
pwsh -NoProfile -File /work/kit/scripts/render-templates.ps1 > /work/ps.log 2>&1 || { echo "pwsh 渲染失败:"; cat /work/ps.log; exit 1; }
cp -r /work/out /work/out-ps
echo "产物清单："
find /work/out-ps -type f | sort | sed "s|/work/out-ps|  |"
echo ""
echo "逐字节对拍："
if diff -r /work/out-bash /work/out-ps; then
    echo "  两份产物完全一致"
else
    echo "  存在差异（见上）"
    exit 1
fi

echo ""
echo "部署计划对拍："
# 渲染那一步把 /work/out 重建过，演示应用的目录要重新摆一次
mkdir -p /work/out/apps/demo
cp /work/demo/docker-compose.yml /work/out/apps/demo/
: > /work/out/apps/demo/demo.jar
bash scripts/deploy-app.sh demo /work/src/demo.jar --dry-run > /work/deploy-bash.log 2>&1 || { echo "bash 部署计划失败:"; cat /work/deploy-bash.log; exit 1; }
pwsh -NoProfile -File /work/kit/scripts/deploy-app.ps1 demo /work/src/demo.jar -DryRun > /work/deploy-ps.log 2>&1 || { echo "pwsh 部署计划失败:"; cat /work/deploy-ps.log; exit 1; }
if diff /work/deploy-bash.log /work/deploy-ps.log; then
    echo "  两份部署计划完全一致"
else
    echo "  存在差异（见上）"
    exit 1
fi
'
exit $?
