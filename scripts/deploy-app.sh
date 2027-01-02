#!/bin/bash
# 部署一个已经接入的应用：换产物 → 重建容器 → 轮询健康端点 → 失败自动回滚。
#
# 用法：
#   bash scripts/deploy-app.sh <app> <新产物路径> [--dry-run] [--timeout <秒>]
#
# <app> 怎么认：在 routes.tsv 里找 upstream 名为 <app>_backend 的那一行，
#        或者前缀是 /<app>-api/ 的那一行。
#
# 它从 routes.tsv 读三样东西：
#   第 3 列 目标        容器名:容器内端口 → 决定重建哪个服务
#   第 5 列 产物路径   宿主侧部署位置（相对 $HOMELAB_ROOT 或绝对路径）
#   第 6 列 健康端点   从网关访问的完整路径，例如 /app-api/healthz
#
# 第 5、6 列没填的 app 走不了自动部署——那属于首次接入，走 references/08-app.md。
#
# 退出码：0 = 部署成功；1 = 失败（能回滚就回滚了，原因写在日志里）
set -uo pipefail

KIT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
ENV_FILE="${HOMELAB_ENV:-$KIT_DIR/homelab.env}"
ROUTES_FILE="${HOMELAB_ROUTES:-$KIT_DIR/routes.tsv}"

APP=""
SRC=""
DRY=0
TIMEOUT=90

while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY=1 ;;
        --timeout) shift; TIMEOUT="${1:-90}" ;;
        -h|--help) sed -n '2,20p' "$0"; exit 0 ;;
        *)
            if [ -z "$APP" ]; then APP="$1"
            elif [ -z "$SRC" ]; then SRC="$1"
            else echo "参数太多：$1" >&2; exit 1
            fi
            ;;
    esac
    shift
done

if [ -z "$APP" ] || [ -z "$SRC" ]; then
    echo "用法：bash scripts/deploy-app.sh <app> <新产物路径> [--dry-run] [--timeout <秒>]" >&2
    exit 1
fi

# ---------------------------------------------------------------- 配置

[ -f "$ENV_FILE" ] || { echo "找不到 $ENV_FILE，先 cp templates/homelab.env.example homelab.env" >&2; exit 1; }
set -a; . "$ENV_FILE"; set +a

[ -f "$ROUTES_FILE" ] || { echo "找不到 $ROUTES_FILE，先 cp templates/routes.tsv.example routes.tsv" >&2; exit 1; }

HOMELAB_ROOT="${HOMELAB_ROOT:-$HOME/homelab}"
GATEWAY_HTTP_PORT="${GATEWAY_HTTP_PORT:-8082}"

DOCKER_BIN="${DOCKER_BIN:-}"
if [ -z "$DOCKER_BIN" ] && command -v docker >/dev/null 2>&1; then DOCKER_BIN="$(command -v docker)"; fi
if [ -z "$DOCKER_BIN" ]; then
    echo "找不到 docker 命令。" >&2
    echo "桌面版 Docker 的命令行工具默认不在 PATH 里，在 homelab.env 里填 DOCKER_BIN 的绝对路径。" >&2
    exit 1
fi
if [ ! -x "$DOCKER_BIN" ] && ! command -v "$DOCKER_BIN" >/dev/null 2>&1; then
    echo "homelab.env 里的 DOCKER_BIN 指向的文件不存在：$DOCKER_BIN" >&2
    exit 1
fi

LOG_DIR="$HOMELAB_ROOT/logs"
mkdir -p "$LOG_DIR" 2>/dev/null || true
LOG_FILE="$LOG_DIR/deploy-$APP-$(date +%Y%m%d-%H%M%S).log"

say() { printf '%s\n' "$*"; }
step() { printf '== %s\n' "$*"; }
die() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }

# ---------------------------------------------------------------- 找路由

# 渲染器按空白切分、只取前 4 列；这里多取第 5、6 列（产物路径、健康端点），
# 第 7 列及以后忽略。路径里不能有空格。
parse_line() {
    awk '{print $1"\t"$2"\t"$3"\t"$4"\t"$5"\t"$6}' <<< "$1"
}

ROUTE=""
while IFS= read -r line || [ -n "$line" ]; do
    line="${line%%#*}"
    [ -z "${line// /}" ] && continue
    parsed="$(parse_line "$line")"
    IFS=$'\t' read -r f1 f2 f3 f4 f5 f6 <<< "$parsed"
    [ -n "$f1" ] || continue
    if [ "$f2" = "${APP}_backend" ] || [ "$f1" = "/${APP}-api/" ] || [ "$f1" = "/${APP}/" ]; then
        ROUTE="$parsed"
        break
    fi
done < "$ROUTES_FILE"

if [ -z "$ROUTE" ]; then
    echo "routes.tsv 里没有 app「$APP」的路由。可用的是：" >&2
    while IFS= read -r line || [ -n "$line" ]; do
        line="${line%%#*}"
        [ -z "${line// /}" ] && continue
        parsed="$(parse_line "$line")"
        IFS=$'\t' read -r f1 f2 f3 f4 f5 f6 <<< "$parsed"
        [ -n "$f2" ] && echo "  $f2（前缀 $f1）" >&2
    done < "$ROUTES_FILE"
    exit 1
fi

IFS=$'\t' read -r PREFIX UPSTREAM TARGET MODE ARTIFACT HEALTH <<< "$ROUTE"

[ -n "$ARTIFACT" ] || die "routes.tsv 里 $UPSTREAM 这行第 5 列（产物路径）没填，无法自动部署。先按 references/08-app.md 完成首次接入。"
[ -n "$HEALTH" ] || die "routes.tsv 里 $UPSTREAM 这行第 6 列（健康端点）没填，无法自动部署。填从网关访问的完整路径，例如 /${APP}-api/healthz"

case "$TARGET" in
    *:*) CONTAINER="${TARGET%%:*}" ;;
    *)   die "目标「$TARGET」没有端口，格式应该是 容器名:容器内端口" ;;
esac

case "$CONTAINER" in
    host.docker.internal|localhost)
        die "目标「$TARGET」是宿主机上的原生服务，不是 compose 起的容器，本脚本管不了。手动重启服务后跑 scripts/verify-home-path.sh。"
        ;;
esac

# 产物路径：相对 $HOMELAB_ROOT 或绝对
case "$ARTIFACT" in
    /*) DEST="$ARTIFACT" ;;
    *)  DEST="$HOMELAB_ROOT/$ARTIFACT" ;;
esac
APP_DIR="$(dirname "$DEST")"
BACKUP_DIR="$APP_DIR/.deploy"
BACKUP="$BACKUP_DIR/previous-$(basename "$DEST")"

HEALTH_URL="http://127.0.0.1:${GATEWAY_HTTP_PORT}${HEALTH}"

# ---------------------------------------------------------------- 找 compose 服务

[ -f "$APP_DIR/docker-compose.yml" ] || die "$APP_DIR 下没有 docker-compose.yml，这个 app 不像是按 templates/app/ 接进来的"

SERVICE=""
SERVICES="$(cd "$APP_DIR" && "$DOCKER_BIN" compose config --services 2>/dev/null)"
if printf '%s\n' "$SERVICES" | grep -qx "$CONTAINER"; then
    SERVICE="$CONTAINER"
else
    SVC_COUNT="$(printf '%s\n' "$SERVICES" | grep -c .)"
    if [ "$SVC_COUNT" = "1" ]; then
        SERVICE="$(printf '%s\n' "$SERVICES" | head -1)"
    else
        die "compose 里的服务名和容器名对不上：容器是 $CONTAINER，compose 服务是 [$(printf '%s\n' "$SERVICES" | tr '\n' ' ' | sed 's/ *$//')]。把 compose 里的服务名改成和容器名一致。"
    fi
fi

# ---------------------------------------------------------------- 计划

if [ "$DRY" = "1" ]; then
    step "部署计划（dry-run，不动任何东西）"
    say "  app        : $APP"
    say "  路由       : $PREFIX  →  $UPSTREAM  →  $TARGET  （$MODE）"
    say "  新产物     : $SRC"
    say "  部署位置   : $DEST"
    say "  回滚备份   : $BACKUP"
    say "  compose    : $APP_DIR/docker-compose.yml  服务 $SERVICE"
    say "  健康检查   : $HEALTH_URL"
    say "  超时       : ${TIMEOUT}s"
    [ -f "$SRC" ] && say "  新产物存在 ✓" || say "  新产物不存在 ✗"
    exit 0
fi

# ---------------------------------------------------------------- 真部署

exec > >(tee -a "$LOG_FILE") 2>&1

step "部署 $APP"
say "时间：$(date '+%F %T')"
say "日志：$LOG_FILE"
say "新产物：$SRC"
say "部署位置：$DEST"
say "健康检查：$HEALTH_URL"

[ -f "$SRC" ] || die "新产物不存在：$SRC"

mkdir -p "$BACKUP_DIR"

# 换产物之前先备份，失败时才有得退。
# 新产物和部署位置是同一个文件时，这次没有旧版可退——那就用上一次部署留下的备份。
src_abs="$SRC"
[ -d "$(dirname "$SRC")" ] && src_abs="$(cd "$(dirname "$SRC")" && pwd)/$(basename "$SRC")"
dest_abs="$DEST"
[ -d "$(dirname "$DEST")" ] && dest_abs="$(cd "$(dirname "$DEST")" && pwd)/$(basename "$DEST")"

if [ -f "$DEST" ] && [ "$src_abs" != "$dest_abs" ]; then
    cp "$DEST" "$BACKUP"
    say "已备份旧产物 → $BACKUP"
else
    say "注意：新产物和部署位置是同一个文件，这次没有旧版可退（回滚会用上一次部署留下的 $BACKUP）"
fi

cp "$SRC" "$DEST"
say "已替换产物"

recreate() {
    (cd "$APP_DIR" && "$DOCKER_BIN" compose up -d --force-recreate "$SERVICE" 2>&1)
}

step "重建容器"
recreate || die "docker compose 重建失败"

step "等健康端点"
deadline=$(( $(date +%s) + TIMEOUT ))
ok=0
while [ "$(date +%s)" -lt "$deadline" ]; do
    code="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$HEALTH_URL" 2>/dev/null)"
    state="$("$DOCKER_BIN" inspect -f '{{.State.Status}}' "$CONTAINER" 2>/dev/null)"
    case "$code" in
        2*)
            ok=1
            say "健康检查通过：HTTP $code（容器状态 $state）"
            break
            ;;
    esac
    if [ "$state" = "restarting" ]; then
        say "容器在反复重启，先看日志：$DOCKER_BIN logs --tail 50 $CONTAINER"
        break
    fi
    sleep 2
done

if [ "$ok" != "1" ]; then
    say "健康检查没通过（最后一次 HTTP ${code:-无应答}）"
    if [ -f "$BACKUP" ]; then
        step "回滚"
        cp "$BACKUP" "$DEST"
        recreate
        say "已退回上一版产物并重建容器"
    else
        say "没有备份可退（$BACKUP 不存在），产物保持现在的状态，需要你手动处理"
    fi
    say "排查顺序：$DOCKER_BIN logs --tail 100 $CONTAINER → 容器内自检 → routes.tsv 模式对不对 → 网关有没有重建"
    exit 1
fi

step "完成"
say "app「$APP」已更新并通过健康检查"
exit 0
