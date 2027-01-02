#!/bin/bash
# 在 macOS 上安装分流 DNS（split-horizon DNS）。
#
# 必须装成 root LaunchDaemon：
#   1) 53 是特权端口
#   2) 它不能跑在 Docker 容器里 —— Docker Desktop 不转发局域网来源的 UDP 查询，
#      容器里的 DNS 服务家里设备一个查询都收不到，而且不报任何错。
#
# 用法：
#   sudo sh install-macos.sh                     # 用 homelab.env 里的值
#   sudo sh install-macos.sh <hosts文件> <上游DNS,逗号分隔> [监听地址]
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
KIT_DIR="$(cd "$SCRIPT_DIR/../.." && pwd)"

HOSTS_SRC="${1:-}"
UPSTREAM="${2:-}"
LISTEN="${3:-:53}"

if [ -z "$HOSTS_SRC" ]; then
    # 从 homelab.env 取
    ENV_FILE="$KIT_DIR/homelab.env"
    if [ -f "$ENV_FILE" ]; then
        set -a; . "$ENV_FILE"; set +a
        HOSTS_SRC="${DNS_HOSTS_FILE:-}"
        UPSTREAM="${DNS_UPSTREAM:-}"
        LISTEN="${DNS_LISTEN:-:53}"
    fi
fi

if [ -z "$HOSTS_SRC" ]; then
    echo "找不到覆盖表。传参：install-macos.sh <hosts文件> <上游DNS> [监听地址]" >&2
    exit 1
fi
if [ ! -f "$HOSTS_SRC" ]; then
    echo "覆盖表不存在: $HOSTS_SRC" >&2
    exit 1
fi

BIN_SRC="$SCRIPT_DIR/lan-dns"
if [ ! -x "$BIN_SRC" ]; then
    echo "== 编译 lan-dns =="
    command -v go >/dev/null || { echo "没装 Go，先装 Go 1.21+" >&2; exit 1; }
    (cd "$SCRIPT_DIR" && go build -o lan-dns .)
fi

PREFIX=/usr/local
INSTALL_DIR="$PREFIX/bin"
CONFIG_DIR="$PREFIX/etc/homelab"
LOG_DIR=/var/log

echo "== 安装 =="
install -d -m 755 "$INSTALL_DIR"
install -d -m 755 "$CONFIG_DIR"
install -m 755 "$BIN_SRC" "$INSTALL_DIR/homelab-lan-dns"

# 覆盖表已存在就备份
if [ -f "$CONFIG_DIR/lan-dns.hosts" ]; then
    cp "$CONFIG_DIR/lan-dns.hosts" "$CONFIG_DIR/lan-dns.hosts.bak.$(date +%Y%m%d-%H%M%S)"
fi
install -m 644 "$HOSTS_SRC" "$CONFIG_DIR/lan-dns.hosts"

PLIST=/Library/LaunchDaemons/com.homelab.lan-dns.plist
echo "== 写 LaunchDaemon =="
cat > "$PLIST" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>Label</key>
	<string>com.homelab.lan-dns</string>

	<key>ProgramArguments</key>
	<array>
		<string>$INSTALL_DIR/homelab-lan-dns</string>
		<string>-listen</string>
		<string>$LISTEN</string>
		<string>-hosts</string>
		<string>$CONFIG_DIR/lan-dns.hosts</string>
		<string>-upstream</string>
		<string>$UPSTREAM</string>
		<string>-log</string>
		<string>$LOG_DIR/homelab-lan-dns.log</string>
	</array>

	<key>RunAtLoad</key>
	<true/>

	<!-- 端口被占时进程会立刻退出，靠 launchd 兜住重试；ThrottleInterval 防刷屏 -->
	<key>KeepAlive</key>
	<true/>
	<key>ThrottleInterval</key>
	<integer>10</integer>

	<key>StandardErrorPath</key>
	<string>$LOG_DIR/homelab-lan-dns.err</string>

	<key>WorkingDirectory</key>
	<string>/var/root</string>
</dict>
</plist>
PLIST_EOF
chmod 644 "$PLIST"

echo "== 加载 =="
# 先停掉旧的，避免两个实例抢 53 端口
launchctl bootout system/com.homelab.lan-dns 2>/dev/null || true
launchctl bootstrap system "$PLIST"
launchctl enable system/com.homelab.lan-dns 2>/dev/null || true

sleep 1
echo "== 验证 =="
launchctl print system/com.homelab.lan-dns 2>/dev/null | grep -E '^\s*(state|pid) ' || true
if pgrep -x homelab-lan-dns >/dev/null 2>&1; then
    echo "进程在跑"
else
    echo "进程没起来，看 $LOG_DIR/homelab-lan-dns.err" >&2
    exit 1
fi

echo
echo "下一步："
echo "  1) 在路由器 DHCP 服务器里把首选 DNS 设成这台机器的局域网 IP"
echo "  2) 跑自检：cd $SCRIPT_DIR/clientcheck && go build -o clientcheck . && ./clientcheck <本机IP> <域名>"
echo "     期望 IP 不用给，它会从覆盖表 $CONFIG_DIR/lan-dns.hosts 里查"
echo "  3) 等真实设备查一次，日志 $LOG_DIR/homelab-lan-dns.log 里出现非本机来源的查询才算成"
