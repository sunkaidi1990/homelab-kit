# 04 · 证书与 DDNS

> 中文 · [English](04-tls-ddns.en.md)

---

## 证书

### 为什么默认用 DNS-01

| 验证方式 | 要求 | 适用 |
|---|---|---|
| HTTP-01 | 80 端口从公网可达 | 运营商不封 80 时 |
| TLS-ALPN-01 | 443 端口从公网可达 | 运营商不封 443 时 |
| **DNS-01** | **能改 DNS 记录** | **任何情况都行** |

家用宽带的 80/443 经常被线路级封禁，所以 DNS-01 是默认选择。
它需要一个 DNS 服务商的 API 凭据。

### DNS 服务商凭据

acme.sh 内置了很多 DNS API：

| 服务商 | 环境变量 |
|---|---|
| Cloudflare | `CF_Token` + `CF_Account_ID`（或 `CF_Key`） |
| 阿里云 | `Ali_Key` + `Ali_Secret` |
| 腾讯云 | `Tencent_Secret_Id` + `Tencent_Secret_Key` |
| 腾讯云 DNSPod | `DP_Id` + `DP_Token` |
| Gandi | `GANDI_API_KEY` |
| NameSilo | `NSILO_API_KEY` |

完整列表：`acme.sh/dnsapi/` 目录。

**最小权限原则**：Token 只需要 `Zone:DNS:Edit` + `Zone:Zone:Read`，
范围限定到你那一个域名。

### 签发

```bash
export CF_Token="xxxx"
export CF_Account_ID="yyyy"
acme.sh --issue --dns dns_cf -d "$DOMAIN" --keylength ec-256
```

脚本 `scripts/issue-cert.sh` 会：
1. 装/更新 acme.sh
2. 签发
3. **用 `openssl s_client` 确认网关实际吐出的是这张证书**
4. 确认了才写 `cert-ready` 标记

**`cert-ready` 标记是 DDNS 脚本的保护条件**——
证书没签好之前不许把 DNS 记录切过去，否则会把域名指到一个没证书的入口上。

### 坑

- **acme.sh 在「证书已存在且未到续期时间」时返回退出码 2，不是失败。**
  脚本里写 `|| exit 1` 会误判（坑 17）。
- 换证书后要重载 nginx：`$DOCKER exec homelab-gateway nginx -s reload`。
- 证书目录要挂进容器。改挂载路径必须重建容器。

### 续期

acme.sh 会在证书到期前自动续期。续期后要重载 nginx，
在 acme.sh 的 `--reloadcmd` 里写：

```bash
--reloadcmd "$DOCKER exec homelab-gateway nginx -s reload"
```

**必须写 docker 的绝对路径**，cron/launchd 环境下找不到 `/usr/bin/docker`。

---

## DNS 记录

### direct 模式：DNS-only A 记录

```
类型: A
名称: <DOMAIN>
内容: <PUBLIC_IP>
代理: 仅 DNS（灰云）
```

**为什么必须 DNS-only**：Cloudflare 边缘**不代理 9443**，
橙云会让走 9443 的请求直接失败（坑 19）。

### 记录是类型替换，不是新增

同名 CNAME（指向隧道）和 A 记录**不能共存**。
切换顺序：**先删 CNAME → 等 TTL 过期 → 写 A**（坑 18）。

### tunnel 模式

Cloudflare Dashboard → Networking → Tunnels → 选中隧道 → 路由 →
「+ 添加路由」→「已发布的应用程序」→ 填子域名 + Service URL。

> `--token` 模式下本地 `config.yml` **不生效**，所有路由必须在 Dashboard 管理。
> 免费版 Tunnel 最多 2 个 connector。

---

## DDNS

家用宽带的公网 IP 会变。DDNS 脚本定期比对当前公网 IP 与 DNS 记录，
不一样就更新 A 记录。

```bash
scripts/ddns-update.py          # 手动跑一次
```

要点：

- **受 `cert-ready` 标记保护**，证书没签好不切记录。
- 查公网 IP **要用境内服务**（`myip.ipip.net` / `ip.3322.net`），
  境外服务在这条线路上会显示透明代理的地址（坑 6）。
- 更新用 **PUT/PATCH 覆盖整条记录**，而不是追加。
- 要能把域名解析到局域网 IP 的用户，走分流 DNS，**不受 DDNS 影响**
  （覆盖表优先）。

### 更可靠的 IP 来源

脚本支持从光猫 / ONT 的 WAN 口信息读 IP（比第三方查 IP 服务准）。
在 `homelab.env` 里配 `ONT_IP` / `ONT_USER` / `ONT_PASS`。

---

## 验证

```bash
# 公网解析
dig +short @<公网DNS> <DOMAIN> A

# 证书链（从家里以外打）
openssl s_client -connect <DOMAIN>:<HTTPS_PORT> -servername <DOMAIN> </dev/null 2>/dev/null \
  | openssl x509 -noout -subject -issuer -dates
```

**判定**：
- 解析结果 == 当前公网 IP
- issuer 是 Let's Encrypt
- `notAfter` 在未来
- 实际服务的那张证书和 `cert-ready` 记录的一致
