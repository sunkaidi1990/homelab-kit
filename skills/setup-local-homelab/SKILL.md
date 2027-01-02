---
name: setup-local-homelab
description: 在自己家里的常开机器（Mac mini / 台式机 / 笔记本，macOS / Windows / Linux）上搭建一套对外可达的自托管服务：Docker 化的应用栈、nginx 单域名路径前缀网关、自建 HTTPS 证书、DDNS、公网端口映射、需要时的分流 DNS、开机自启，并逐级验收。当用户说「搭个本地服务器」「让家里服务能从外网访问」「自建 HTTPS」「把服务暴露到公网」「本地部署 + 公网入口」「home server」「自托管」「homelab」「端口映射做公网访问」时使用。
---

# 在本机搭建自托管的本地服务器

> 中文 · [English](SKILL.en.md)

## 这个技能要产出什么

一套跑在用户自己机器上的、对公网可达的服务栈，以及一份可复现的配置。
**架构是固定的，环境相关的值全部由 Agent 按用户环境填进 `homelab.env`。**

产出物：

```
$HOME/homelab/          # 运行目录
├── gateway/            # nginx 网关（compose + 配置）
├── apps/<app>/         # 各应用的 compose + 数据 + 日志
├── config/             # 证书、凭据、路由表
├── data/               # 数据库文件、对象存储数据
├── logs/               # 服务日志
└── scripts/            # DDNS、证书续期、自愈
```

## 四条硬性纪律

### 1. 改配置 ≠ 修好了

**验收必须附一条非本机来源的实测证据。**
本机 curl 通不算数——「本机通、局域网不通」在实际中极常见且不报错。
证据链：DNS 查询日志（设备确实查了）→ 网关访问日志（请求到了且 200）→ 业务数据。

### 2. 路径前缀、域名、证书一旦定下来就别改

客户端的 base URL 是**编译进安装包**的。
改前缀 = 所有用户都得升级，而旧版本会**静默指向错误路径**（用户看到 404，不是「地址变了」）。

### 3. 涉及外部系统的改动，先读出来给用户确认

改路由器设置、装系统服务、创建账号、签发证书、切 DNS 记录——
这些动作影响用户家里的网络，**必须先把要做的改动用文字读出来给用户确认**，再动手。
不要用「我打算这么做」代替用户授权。

### 4. 缺什么先补什么，别把用户当说明书

用户身上缺的环境、工具、账号，**能自己弄的主动去弄**：
没装 Docker 就装 Docker，没建库就建库，密码随机生成好写进 600 权限文件。

只有用户才能给的东西（域名、后台密码、Token、要去点的界面），
**一次性提出来，并写清「为什么需要 → 你具体做什么 → 完成后怎么验证」**，
不要挤牙膏，也不要猜密码。

有替代方案时（缺域名、缺 Cloudflare 账号、机器在 CGNAT 后面），
把代价说清楚让用户选，别替用户决定暴露面。

详见 `references/00-prerequisites.md`。

---

## 执行流程

按顺序执行，**每个阶段的判定条件没过就不要进入下一阶段**。
每一步的详细操作见 `references/` 对应文件。

### 阶段 0：前置条件盘点、决策与配置

1. **先盘点缺口，再动手装**。跑 `scripts/prereq-check.sh`
   （Windows：`powershell -File scripts\prereq-check.ps1`）拿到判定结果，
   再对照 `references/00-prerequisites.md` 分流：
   - **A 类（自己能补）**：Docker、Go、MySQL、acme.sh、目录、共享网络、随机密码 →
     **直接做，做完自检**，不要问用户「要不要装」
   - **B 类（只有用户能给）**：域名、后台密码、DNS Token、要点的界面 →
     **一次性列清**「为什么需要 → 你具体做什么 → 完成后怎么验证」，同时继续做不依赖它的部分
   - **C 类（有替代）**：缺域名 / 缺 Cloudflare 账号 / CGNAT →
     说清代价，让用户选，不替用户决定暴露面
2. 跑 `scripts/probe-env.sh`（Windows：`powershell -File scripts\probe-env.ps1`），
   收集：操作系统、架构、内存、默认网卡与 IP、公网 IP、已占用端口、磁盘空间。
3. 读 `docs/architecture.md` 的三张决策树，确定三个值：
   - **入口方案** `direct`（自建直连）/ `tunnel`（Cloudflare Tunnel）
   - **是否分流 DNS** `true` / `false`
   - **证书方式** `letsencrypt-dns01` / `http01` / `selfsigned`
4. 复制并填写配置：
   ```bash
   cp templates/homelab.env.example homelab.env
   cp templates/routes.tsv.example routes.tsv
   ```
   **所有 TODO 必须清空**。详见 `references/02-config.md`。
5. 填一份**前置条件清单**给用户：
   哪些已自动补齐、哪些还差他一步、他不做的话有什么替代。
   模板按用户语言选一份：中文用 `templates/prereq-checklist.template.md`，
   英文用 `templates/prereq-checklist.template.en.md`。

**判定**：清单里 A 类全部自检通过；B 类每条要么已拿到、要么用户明确不做并已记录降级方案；
`homelab.env` 里没有 TODO，`DOMAIN`、`LAN_IP`、`PUBLIC_IP`、
`DOCKER_BIN`、`GATEWAY_HTTPS_PORT` 五项有值。

### 阶段 1：宿主机基础

Docker 运行时、MySQL、电源与睡眠设置。
详见 `references/01-probe.md` 与 `docs/os-setup.md`。

**判定**：`docker info` 成功；MySQL 能登录；睡眠为 0 且没有意外进程在顶睡眠断言。

### 阶段 2：网关

1. 建共享网络（只建一次，Gateway 和所有后端都要用）：
   ```bash
   docker network create homelab-net
   ```
   网关和后端两个 compose 项目**都要**写 `external: true`，
   否则网络名会被加上项目名前缀，两边连不上（坑 47）。
2. `scripts/render-templates.sh` 从 `homelab.env` + `routes.tsv` 生成 nginx 配置。
3. **先在一次性容器里 `nginx -t` 预校验**，别让网关因为一个分号停机。
   预校验容器要接 `homelab-net`——nginx 启动时要解析 upstream 域名（坑 46）。
4. `scripts/issue-cert.sh` 签发证书（DNS-01）。脚本会确认网关实际吐出这张证书
   才写 `cert-ready` 标记。
5. 起网关，`nginx -t` 再验一次。
   **后端容器要先起**：网关启动时要解析 upstream 名字，后端没起来网关也起不来。

**判定**：`http://127.0.0.1:<GATEWAY_HTTP_PORT>/healthz` 返回 200。
（容器显示 Started 不等于 nginx 已经能应答，验之前先轮询等就绪，坑 48。）

### 阶段 3：公网入口

1. DNS 记录：direct 模式是 **DNS-only A 记录**（同名 CNAME 要**先删再写**，是类型替换）；
   tunnel 模式是在 Cloudflare Dashboard 加一条 Published application 路由。
2. 路由器端口映射：`公网端口` → `<LAN_IP>:<GATEWAY_HTTPS_PORT>`。
   双重 NAT 时**光猫也要配**。同时给这台机器设 **DHCP 静态绑定**。
3. `scripts/ddns-update.py` 持续更新 A 记录（受 `cert-ready` 标记保护）。

**判定**：`dig +short @<公网DNS> <DOMAIN> A` 等于当前公网 IP。

### 阶段 4：分流 DNS（仅当 `SPLIT_DNS_ENABLED=true`）

**只有「双重 NAT 且上级不支持 NAT 回环」时才需要。**
装了它就要保证它跑在**宿主机**上——Docker 不转发局域网来源的 UDP，
容器里的 DNS 服务家里设备一个查询都收不到，而且不报错。

安装：`templates/lan-dns/install-macos.sh` 或 `install-windows.ps1`。
然后在路由器 DHCP 里把首选 DNS 设成 `<LAN_IP>`。

**判定**：DNS 日志里出现**非本机来源**的查询。这一条才算「家里设备在用」。

### 阶段 5：开机自启与电源

四层依赖，缺一层就全断：

```
① 自动登录 → ② 运行时自启 → ③ 容器 restart policy → ④ 宿主服务
```

**必须如实告知用户**：全盘加密（FileVault / BitLocker）开着时，
开机停在磁盘解锁界面，OS 没启动、没有网络，**无人值守恢复做不到**。
自动登录只是前提之一，且代价是任何碰到屏幕的人都能直接进桌面。

**判定**：`launchctl list` 里 PID 不是 `-` / 计划任务状态是「正在运行」。
然后**真重启一次**验证，10 分钟后从家里以外打公网入口。

### 阶段 6：接入应用

每个应用：`routes.tsv` 加一行（前缀、upstream 名、目标、模式；
要自动部署就再填产物路径和健康端点）→ 放 compose 和 `.env` → 重新渲染 →
**重建网关容器** → 客户端 base URL = `https://<DOMAIN>:<HTTPS_PORT><前缀>`。

**模式别搞混**：后端自带 context-path → `prefix`（`proxy_pass` 无尾斜杠）；
后端没有 → `strip`（`proxy_pass` 有尾斜杠）。混用会 404 或路径重复。

应用**已经在跑**、只是改完代码要发新版本时，别重走这个阶段：
跑 `scripts/deploy-app.sh <app> <新产物路径>`（Agent 手动触发），
它会换产物、重建容器、探活、失败自动回滚。详见 `references/09-redeploy.md`。

### 阶段 7：验收

`scripts/verify-home-path.sh` + `docs/verification.md` 的 L0–L5。
改过 `.ps1` 的话，先跑 `scripts/verify-ps-syntax.sh` 与 `scripts/verify-ps-parity.sh`。

**最终判定**：从**家里以外**的机器（云主机 / 异地 NAS / 手机流量）
能打开公网入口，返回 200，证书有效。

### 阶段 8：备份与监控

备份必须**验证过恢复**，不只是验证过备份。
监控必须**从外面打**，本机监控只能证明本机活着。

---

## 常见失败 → 去哪查

`docs/pitfalls.md` 是主索引。按现象定位：

| 现象 | 坑号 |
|---|---|
| 外网打不开，内网正常 | 6, 9, 10, 19 |
| 内网也打不开 | 11, 12 |
| 家里设备打不开，外网正常 | 1, 5, 8 |
| 改完配置没生效 | 11（单文件 bind mount 改内容不生效） |
| 网关 404 / 路径重复 | 12 |
| 流式接口卡住 | 15 |
| 证书签发脚本莫名失败 | 17 |
| 切 DNS 后老客户端全挂 | 20 |
| 容器里连不上宿主机服务 | 21 |
| 断电后彻底起不来 | 29, 30 |
| 半夜全断 | 35 |
| Docker 界面打不开 | 36 |
| 「配了但不工作」 | 43, 44 |
| `nginx -t` 报 host not found in upstream | 46（预校验容器要接共享网络） |
| 网关报 duplicate upstream 起不来 | 47（同名 upstream 只声明一次） |
| 刚启动就验收，拿到「无应答」 | 48（等 nginx 真正 listening 再验） |
| 容器名 Conflict | 49（容器名/端口要错开） |
| 发版脚本报 404，每次都误回滚 | 52（健康端点要写经过网关的完整路径） |
| 容器重建了但应用还是老版本 | 53（compose 服务名要和容器名一致） |
| 回滚退的不是刚才那一版 | 54（就地构建时的回滚语义） |

## 参考文件

| 文件 | 内容 |
|---|---|
| `references/00-prerequisites.md` | 前置条件盘点：哪些自己补、哪些要用户配合、缺了怎么降级 |
| `references/01-probe.md` | 环境探测：每项怎么测、怎么判 |
| `references/02-config.md` | `homelab.env` / `routes.tsv` 逐字段说明 |
| `references/03-gateway.md` | 网关渲染、两种 proxy_pass 模式、流式与 WebSocket |
| `references/04-tls-ddns.md` | 证书签发与续期、DDNS、记录类型替换 |
| `references/05-split-dns.md` | 分流 DNS 的原理、源码、安装与自检 |
| `references/06-autostart.md` | 四层自启、电源策略、全盘加密的边界 |
| `references/07-verify.md` | 分层验收清单与证据要求 |
| `references/08-app.md` | 接入一个应用的完整步骤 |
| `references/09-redeploy.md` | 应用改完代码后发新版本：换产物、探活、失败自动回滚 |
