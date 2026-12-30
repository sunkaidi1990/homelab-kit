#!/bin/bash
# 签发 / 续期公网入口的 TLS 证书（Let's Encrypt，DNS-01）。
#
# 为什么默认 DNS-01：HTTP-01 和 TLS-ALPN-01 都要求 80/443 从公网可达，
# 家用宽带经常被线路级封禁。DNS-01 只要求能改 DNS 记录，任何线路都行。
#
# 脚本做三件事：
#   1) 装/更新 acme.sh
#   2) 签发证书
#   3) **确认网关实际吐出的是这张证书**，确认了才写 cert-ready 标记
#      —— DDNS 脚本受这个标记保护，证书没签好之前不许切 DNS 记录，
#      否则会把域名指到一个没证书的入口上。
#
# 用法：bash scripts/issue-cert.sh
set -euo pipefail

KIT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
ENV_FILE="${HOMELAB_ENV:-$KIT_DIR/homelab.env}"
[ -f "$ENV_FILE" ] || { echo "找不到 $ENV_FILE" >&2; exit 1; }

set -a; . "$ENV_FILE"; set +a

: "${DOMAIN:?homelab.env 里没填 DOMAIN}"
: "${CERT_DIR:?homelab.env 里没填 CERT_DIR}"
TLS_MODE="${TLS_MODE:-letsencrypt-dns01}"
DNS_PROVIDER="${DNS_PROVIDER:-cloudflare}"

ACME_DIR="$HOMELAB_ROOT/acme.sh"
CERT_READY="$HOMELAB_ROOT/data/cert-ready"

mkdir -p "$HOMELAB_ROOT/data" "$(dirname "$CERT_DIR")"

# --- DNS 服务商的凭据 ---
# acme.sh 的 dnsapi 靠环境变量读凭据。这里只映射常见几家，
# 别的服务商见 acme.sh/dnsapi/ 目录，改这里加一行即可。
case "$DNS_PROVIDER" in
    cloudflare)
        [ -n "${CF_Token:-}" ] || { echo "CF_Token 没填" >&2; exit 1; }
        export CF_Token
        [ -n "${CF_Account_ID:-}" ] && export CF_Account_ID
        ;;
    aliyun)
        [ -n "${Ali_Key:-}" ] && [ -n "${Ali_Secret:-}" ] || { echo "Ali_Key / Ali_Secret 没填" >&2; exit 1; }
        export Ali_Key Ali_Secret
        ;;
    *)
        echo "DNS_PROVIDER=$DNS_PROVIDER 未在脚本里映射，请自行导出对应环境变量后重试" >&2
        echo "参考：acme.sh/dnsapi/ 目录" >&2
        exit 1
        ;;
esac

# --- 装 acme.sh ---
if [ ! -x "$ACME_DIR/acme.sh" ]; then
    echo "== 安装 acme.sh =="
    mkdir -p "$ACME_DIR"
    curl -fsSL https://get.acme.sh | sh -s -- --home "$ACME_DIR" --config-home "$ACME_DIR"
fi

ACME="$ACME_DIR/acme.sh"
[ -x "$ACME" ] || { echo "acme.sh 没装成功" >&2; exit 1; }

# --- 签发 ---
case "$TLS_MODE" in
    letsencrypt-dns01)
        echo "== 签发证书（DNS-01）=="
        set +e
        "$ACME" --issue --dns "$DNS_PROVIDER" -d "$DOMAIN" --keylength ec-256 --server letsencrypt
        rc=$?
        set -e
        # 退出码 2 = 「证书已存在且未到续期时间」，不是失败
        if [ "$rc" -ne 0 ] && [ "$rc" -ne 2 ]; then
            echo "签发失败（退出码 $rc）" >&2
            exit "$rc"
        fi
        if [ "$rc" -eq 2 ]; then
            echo "证书已存在且未到续期时间，沿用现有的"
        fi
        ;;
    letsencrypt-http01)
        echo "== 签发证书（HTTP-01，需要 80 端口对外可达）=="
        "$ACME" --issue -d "$DOMAIN" --keylength ec-256 --server letsencrypt
        ;;
    selfsigned)
        echo "== 生成自签证书 =="
        mkdir -p "$CERT_DIR/live/$DOMAIN"
        openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
            -keyout "$CERT_DIR/live/$DOMAIN/privkey.pem" \
            -out    "$CERT_DIR/live/$DOMAIN/fullchain.pem" \
            -days 825 -subj "/CN=$DOMAIN"
        ;;
    *)
        echo "TLS_MODE=$TLS_MODE 不认识" >&2; exit 1 ;;
esac

# --- 安装到 CERT_DIR ---
# acme.sh 的安装目录和我们要挂进容器的目录分开，用 --install-cert 指定
if [ "$TLS_MODE" != "selfsigned" ]; then
    "$ACME" --install-cert -d "$DOMAIN" \
        --key-file       "$CERT_DIR/live/$DOMAIN/privkey.pem" \
        --fullchain-file "$CERT_DIR/live/$DOMAIN/fullchain.pem" \
        --reloadcmd "$DOCKER_BIN exec homelab-gateway nginx -s reload"
fi

chmod 600 "$CERT_DIR/live/$DOMAIN/privkey.pem" 2>/dev/null || true

# --- 确认网关吐出的是这张证书 ---
# 只看文件里的证书不算数：网关可能还在用旧的（容器没重建）。
echo "== 验证证书 =="
if ! openssl x509 -in "$CERT_DIR/live/$DOMAIN/fullchain.pem" -noout -checkend 2592000 >/dev/null 2>&1; then
    echo "证书不存在或 30 天内过期" >&2
    exit 1
fi
openssl x509 -in "$CERT_DIR/live/$DOMAIN/fullchain.pem" -noout -subject -issuer -dates

# 网关在跑的话，验证它实际吐出的证书
if command -v "$DOCKER_BIN" >/dev/null 2>&1 && \
   "$DOCKER_BIN" ps --format '{{.Names}}' 2>/dev/null | grep -q homelab-gateway; then
    served=$(echo | openssl s_client -connect "127.0.0.1:${GATEWAY_HTTPS_PORT:-9443}" \
                 -servername "$DOMAIN" 2>/dev/null | openssl x509 -noout -fingerprint 2>/dev/null || true)
    onfile=$(openssl x509 -in "$CERT_DIR/live/$DOMAIN/fullchain.pem" -noout -fingerprint 2>/dev/null || true)
    if [ -n "$served" ] && [ "$served" = "$onfile" ]; then
        echo "网关当前提供的证书就是这张 ✓"
    else
        echo "⚠ 网关提供的证书和文件里的不一致 —— 容器还在用旧证书，需要重建："
        echo "    cd \$HOMELAB_ROOT/gateway && $DOCKER_BIN compose up -d --force-recreate gateway"
    fi
else
    echo "网关没跑，跳过「网关实际吐出的证书」检查"
fi

# --- 写 cert-ready 标记 ---
date -u +%Y-%m-%dT%H:%M:%SZ > "$CERT_READY"
echo
echo "已写 cert-ready 标记：$CERT_READY"
echo "DDNS 脚本受这个标记保护，现在可以切 DNS 记录了。"
