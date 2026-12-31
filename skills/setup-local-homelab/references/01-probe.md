# 01 · 环境探测

> 中文 · [English](01-probe.en.md)

> 探测的目的不是收集信息，而是**确定配置里的每一个值**。
> 每个探测项都给出：命令、怎么判、以及它决定了 `homelab.env` 的哪一项。

自动探测脚本：`scripts/probe-env.sh`（Windows：`scripts\probe-env.ps1`）。
下面的内容是脚本没覆盖或需要人工判断的部分。

---

## 1. 操作系统与架构

```bash
uname -srm            # Linux
sw_vers               # macOS
systeminfo | head -5  # Windows
```

| 探测结果 | 决定 |
|---|---|
| macOS / Windows | 用 `scripts/*.ps1` 与 `templates/lan-dns/install-windows.ps1` |
| Linux | Docker Engine，`host.docker.internal` 需要 `extra_hosts` |

架构（`x86_64` / `arm64`）决定二进制下载哪个版本。

---

## 2. 默认网卡与本机局域网 IP

**这个值会漂。** DHCP 续租、断电重启、换 Wi-Fi 都可能变。
任何写死它的地方，迟早会在某次断电后失效（坑 10）。

```bash
# macOS
route -n get default | grep interface
ipconfig getifaddr en0

# Linux
ip route get 1.1.1.1 | grep -oP 'dev \K\S+'
hostname -I | awk '{print $1}'

# Windows
Get-NetRoute -DestinationPrefix '0.0.0.0/0' |
  Sort-Object RouteMetric |
  Select-Object -First 1 -ExpandProperty InterfaceAlias
Get-NetIPAddress -InterfaceAlias '<别名>' -AddressFamily IPv4 |
  Select-Object -First 1 -ExpandProperty IPAddress
```

**判定**：拿到的是 `192.168.x.x` 这类私有地址段，不是 `169.254.x.x`（那是没拿到租约）。

**决定**：`LAN_IP`、`LAN_IFACE`。

---

## 3. 公网出口 IP

**不要信境外查 IP 服务**——某些线路走透明代理，源 IP 显示的是代理地址（坑 6）。

```bash
curl -s --max-time 8 https://myip.ipip.net    | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -1
curl -s --max-time 8 http://ip.3322.net       | grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}' | head -1
```

更可靠的是直接读光猫 / ONT 的 WAN 口信息。

**决定**：`PUBLIC_IP`（DDNS 脚本会持续更新它）。

---

## 4. 已占用的端口

```bash
# macOS / Linux
lsof -nP -iTCP -sTCP:LISTEN | awk 'NR>1 {print $9}' | sort -u
docker ps --format "table {{.Names}}\t{{.Ports}}"

# Windows
Get-NetTCPConnection -State Listen | Select-Object LocalAddress, LocalPort
```

**必须避开**：
- 25, 80, 443, 445, 8080, 8443 —— 部分运营商线路级封禁
- 3306, 6379, 27017 —— 常见服务默认端口
- 53 —— 分流 DNS 要用
- 8080 —— 特别容易三方争用（业务后端、对象存储 volume、隧道 ingress 都可能想用）

**决定**：`GATEWAY_HTTP_PORT`、`GATEWAY_HTTPS_PORT`，
以及 `routes.tsv` 里各应用的本地端口。

---

## 5. 磁盘与内存

```bash
df -h ~                       # macOS / Linux
Get-PSDrive C                 # Windows
sysctl -n hw.memsize          # macOS
free -h                       # Linux
```

**决定**：能跑几个容器、数据库放哪、要不要外挂盘。
数据库 + 上传目录 + 对象存储加起来通常要预留 **50GB 以上**。

---

## 6. 现有反向代理 / 端口映射痕迹

```bash
docker ps --format '{{.Names}}\t{{.Ports}}' | grep -E '0\.0\.0\.0'
ps aux | grep -iE 'nginx|caddy|traefik|cloudflared'
```

家里可能已经有别的服务占着 80/443，或者已经有隧道在跑。
**这些必须先摸清楚**，否则阶段 2/3 会撞车。

---

## 7. 需要用户回答的问题

这些探测不到，必须问。**一次问完，不要挤牙膏。**

> 这几项属于 `00-prerequisites.md` 里的 **B 类（用户配合）**。
> 提问的写法、每条要带什么、凭据怎么交接，都在那一页，这里只列问题本身。

| 问题 | 决定 |
|---|---|
| 你有域名吗？NS 托管在哪家？ | `DOMAIN`、`DNS_PROVIDER` |
| 家里是几层 NAT？（光猫 + 路由器 = 2 层） | `SPLIT_DNS_ENABLED` |
| 路由器型号？后台管理地址？ | 端口映射怎么配 |
| 打算用自建直连还是 Cloudflare Tunnel？ | `ENTRY_MODE` |
| 公网 IP 是动态的吗？ | 要不要 DDNS |
| 80/443 从外面通不通？ | `TLS_MODE` |
| 要跑哪些应用？各自要不要鉴权？ | `routes.tsv` |
| 有没有异地备份目标？ | `BACKUP_*` |
| 磁盘加密开了吗？ | 能不能做无人值守 |

---

## 8. 探测结论怎么用

把结果写成 `homelab.env` 的初值，然后**把所有仍不确定的项标成 TODO**。
Agent 应当在开始执行前，把填好的配置读给用户看一遍再继续。
