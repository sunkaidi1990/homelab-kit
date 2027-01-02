# 00 · 前置条件盘点与补齐

> 中文 · [English](00-prerequisites.en.md)

> 部署中途停下来，最常见的原因不是技术难，而是**缺一样东西**：
> 没装 Docker、没有域名、不知道路由器密码、DNS API Token 没建、机器在 CGNAT 后面。
>
> 本页规定 Agent 遇到缺口时的动作：
> **能自己弄的自己弄完；必须用户配合的，一次性说清「为什么 / 你做什么 / 怎么算好了」。**
>
> 这条流程的产出物是一份**前置条件清单**（中文模板 `templates/prereq-checklist.template.md`，
> 英文模板 `templates/prereq-checklist.template.en.md`；按用户语言选一份），
> 阶段 0 结束时给用户看：哪些已经自动补齐，哪些还差他一步。

先跑一遍盘点脚本拿判定结果，别靠猜：

```bash
bash scripts/prereq-check.sh              # 打印
bash scripts/prereq-check.sh --write      # 写到 prereq-checklist.md
# Windows: powershell -ExecutionPolicy Bypass -File scripts\prereq-check.ps1 [-Write]
```

---

## 1. 三类缺口，三种动作

| 类 | 定义 | Agent 该做的 |
|---|---|---|
| **A · 自己补** | 解法确定、不需要用户参与 | **直接做，做完自检**，不要问用户 |
| **B · 用户配合** | 只有用户身上有：账号、密码、付费、动手操作 | 一次性列清，带步骤，带验收标准 |
| **C · 降级绕开** | 缺的东西有替代方案 | 说明代价，给出替代，**让用户选** |

**最容易犯的错是把 A 当成 B。**
用户说「我没装 Docker」，那不是让用户自己去装的理由——那是 Agent 去装的理由。
用户说「我不知道路由器密码」，那是需要用户配合（去查/去重置），不是 Agent 能猜的。

---

## 2. A 类：Agent 自己补齐

**前提**：装软件、改系统配置属于「影响用户机器的动作」，
按纪律 3 先把要装的东西读出来给用户确认。批量安装可以一次性读出来，不用逐个问。

| 项目 | 怎么装 | 判定 |
|---|---|---|
| Docker Desktop（macOS / Windows） | `brew install --cask docker-desktop`；Windows 用官方安装包 | `docker info` 能输出 |
| Docker Engine + compose 插件（Linux） | 发行版包管理器 | `docker compose version` |
| Docker 守护进程启动 | macOS：`open -a Docker`；Linux：`systemctl enable --now docker` | `docker info` 通 |
| Go 1.21+（编 lan-dns 用） | `brew install go` / 官方 tar 包 | `go version` |
| MySQL 原生实例 | 官方 tar/zip 包，`--initialize-insecure`，再注册系统服务 | `mysql -e 'select 1'` 通 |
| 业务库 + 账号 + 随机密码 | Agent 生成密码，建库建用户 | `mysql -e 'show databases'` 能看到库 |
| acme.sh | `curl https://get.acme.sh \| sh -s email=<你的邮箱>` | `acme.sh --version` |
| 运行目录结构 | `mkdir -p $HOMELAB_ROOT/{gateway,apps,config,data,logs,scripts}` | 目录存在 |
| 共享网络 `homelab-net` | `docker network create homelab-net`（只建一次） | `docker network ls \| grep homelab-net` |
| 随机密码 / token | `openssl rand -base64 24` | 写入 600 权限文件 |
| Windows 防火墙放行 | `New-NetFirewallRule`，**只放网关那一个端口**；**这条要管理员权限**，在「以管理员身份运行」的 PowerShell 里做 | 规则列表里能看到 |
| python3（DDNS 脚本要） | `brew install python3` / 官方安装包 | `python3 --version` |
| cloudflared（选 tunnel 模式才要） | `brew install cloudflared` / 官方安装包；装完 `cloudflared tunnel login` 在浏览器里授权 | `cloudflared --version` |
| 计划任务 / launchd 注册 | 见 `references/06-autostart.md` | 进程 PID 不是 `-` |

### 规则

1. **每装完一个，立刻跑一次判定**。判定不过就停下来查，不要叠着往下装。
2. **下载走国内镜像优先**。官方源超时是常态，
   优先试阿里云 / 华为云 / gitee 镜像，再退回官方源。
3. **Agent 能生成的凭据就自己生成**（数据库密码、S3 密钥、随机 token），
   写进 `chmod 600` 的文件，并把「密码在哪个文件、哪个字段」告诉用户——
   告诉**位置**，不要把密码本身打到终端、日志或对话里。
4. **不要把安装和业务部署混在一起**。先装运行时、装好、判定通过，再进下一阶段。

---

## 3. B 类：必须用户配合的

提问方式有硬要求，缺一条就会变成挤牙膏：

1. **一次问完**，按 3–5 条一批，别每解决一个才问下一个。
2. **每条都要写清三件事**：为什么需要它 → 你具体做什么 → 完成后怎么验证。
3. **不要让用户把密码发到对话里**。让用户自己填进指定文件，Agent 只读不打印。
4. **用户答完立刻写进配置并继续推进**，不要停在原地等下一个触发。

| 事项 | 为什么只有用户能做 | 给用户的具体步骤 | 验收 |
|---|---|---|---|
| 域名 | 要付钱、要注册 | 选购要点（便宜、支持 DNS API、能改 NS）+ 注册后先做的第一步 | `dig NS <域名>` 能查到 |
| Cloudflare 账号 + 改 NS | 要邮箱注册、可能要 2FA | Dashboard 里加站点 → 抄两条 NS → 到注册商处改 NS | `dig NS` 返回 Cloudflare 的 NS |
| DNS API Token | 要在后台建密钥 | 建一把只给「改 DNS」和「读域名」用的 Token（`Zone:DNS:Edit` + `Zone:Zone:Read`），**范围只给这一个域名**，不要 Global | `acme.sh --issue` 签发成功 |
| 路由器 / 光猫后台密码 | 只有用户知道 | 先试机身标签上的默认密码 → 登录后**改掉默认密码**并单独记住 | 能登录并保存一条规则 |
| 管理员权限 | 绑 53 端口、装系统服务/计划任务、放防火墙规则都要提权，密码只有用户知道 | macOS 用 `sudo`，Windows 用「以管理员身份运行」的 PowerShell；密码自己输，Agent 不代输 | 提权后的命令能跑通 |
| 公网 IP 是否真实 | 要看运营商给的是不是公网 | 光猫 WAN 口地址 vs 查 IP 服务，两者不一致通常是 CGNAT | 从外网能连上映射端口 |
| 80 / 443 是否被封 | 要从**外面**试 | 用手机流量或外部测速节点访问 `http://<域名>` / `https://<域名>` | 结论写进 `TLS_MODE` |
| 备份目标的凭据 | 用户自己的 NAS / 服务器 | 建最小权限账号，把 Agent 的公钥加进 `authorized_keys` | `ssh <user>@<host>` 免密能连 |
| 自动登录 / BIOS 断电自启 | 要在本机界面 / BIOS 里点 | 逐步指引（见 `references/06-autostart.md`） | 重启后服务自己起来 |
| 从家外面访问一次 | 验收必须从外面打，在家里 Wi-Fi 上测不作数 | 手机关掉 Wi-Fi 用流量访问一次；或用免注册的多地测速服务 | 外网访问返回 200 |

> 注意第 3 行的 Token 权限范围：**不要给 Global API Key**。
> 一个域名的 DNS 编辑权就够，范围限定到这个 zone，出事时影响面可控。

---

## 4. C 类：缺了也有替代方案

替代方案要**说清代价**，让用户选，不能替用户决定——尤其涉及暴露面的时候。

| 缺什么 | 替代 | 代价 | 怎么选 |
|---|---|---|---|
| 域名 | Cloudflare Tunnel 的临时域名 / 自签证书 + IP 访问 | 临时域名每次重启都变；自签证书客户端要手动信任 | 长期用就补域名 |
| 没有 Cloudflare 账号 | 阿里云 / 腾讯云 DNS API（`dns_ali` / `dns_tencent`）；或 HTTP-01 | 要另开一家账号；HTTP-01 要求 80 端口对外通 | 80 被封就用别家 DNS API |
| 公网 IP（CGNAT） | 只能走 Cloudflare Tunnel | 流量经过第三方边缘；Tunnel 断掉就全断 | 问一下运营商能不能改公网 IP |
| 路由器后台密码 | 用户自己配；或改走隧道（**不需要端口映射**） | 隧道方案没有端口映射的确定性 | 看用户更愿意做哪个 |
| 从家外面访问一次 | 手机流量（关 Wi-Fi）；或免注册多地测速 | 流量消耗 | 手机最省事 |

---

## 5. 凭据怎么交接

1. **不进版本库**：凭据文件放 `$HOMELAB_ROOT/config/`，`chmod 600`，
   并确保 `.gitignore` 覆盖到（见 `docs/security.md`）。
2. **不进对话、不进日志**：Agent 不 `echo` 密码；脚本不把密码写进日志文件。
3. **能自己生成的自己生成**：数据库密码、S3 密钥这类，Agent 生成后写进 600 文件，
   只把「文件路径 + 字段名」告诉用户。
4. **只有用户才知道的**（路由器密码、账号登录密码）：让用户自己填进指定文件，
   或者当场用完不落盘。**不要让用户把密码贴到对话里。**
5. **一个用途一个凭据**：路由器密码、数据库密码、Cloudflare Token 不要复用。
   密码复用等于一个凭据泄露就全线失守。

---

## 6. 盘点清单怎么用

阶段 0 结束时，Agent 产出一份填好的清单（模板见
`templates/prereq-checklist.template.md` / `.en.md`，按用户语言选一份），三段结构：

```
一、Agent 已自动补齐      —— 每项带「怎么做的」和「判定结果」
二、需要你配合（N 项）    —— 每项带「为什么 / 你做什么 / 怎么验证 / 填到哪」
三、降级方案              —— 缺的东西的替代与代价，等用户选
```

清单给完之后**立刻继续做能做的部分**，不要因为等用户回答就整体停摆。

---

## 7. 阶段 0 的判定

- 清单里 A 类全部「已做 + 已自检通过」
- B 类每一条要么「已拿到」，要么「用户明确说不做 + 已记录降级方案」
- 没有任何「卡着等用户但还没问出口」的状态
- `homelab.env` 里没有 TODO
