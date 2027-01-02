# 部署 SOP

> 这是一份**可执行的**操作手册。每一步都有前置条件、命令、判定条件和失败排查。
> 面向人类和 Agent 都适用。

**贯穿全程的四条纪律**：

1. 改完任何东西，都要跑对应的验收项，**并附一条非本机来源的证据**。
2. 涉及改路由器设置、装系统服务、创建账号的动作，**先把要做的改动读出来给用户确认**。
3. 路径前缀、域名、证书一旦定下来**就别改**——客户端的地址是编译进安装包的，
   旧版本会静默指向错误路径。
4. **缺什么先补什么**：能自己弄的主动去弄；必须用户配合的一次性说清
   「为什么需要 → 你做什么 → 怎么算好了」；有替代方案的说清代价让用户选。

---

## 阶段 0：前置条件盘点、探测与决策

**前置条件**：一台常开的机器。Docker 装没装都行——没装是本阶段要补的缺口之一。

### 0.1 先盘点缺口

对照 `skills/setup-local-homelab/references/00-prerequisites.md`，
把缺的东西分成三类，分别处理：

| 类 | 例子 | 怎么做 |
|---|---|---|
| **A · 自己补** | Docker、Go、MySQL、acme.sh、目录、共享网络、随机密码 | **直接装、装完自检**，不要甩给用户 |
| **B · 用户配合** | 域名、路由器/光猫后台密码、DNS API Token、要点的界面 | **一次性列清**：为什么需要 → 你做什么 → 怎么算好了 |
| **C · 有替代** | 缺域名、缺 Cloudflare 账号、机器在 CGNAT 后面 | 说清代价，让用户选，不替他决定暴露面 |

装软件、改系统配置属于影响用户机器的动作：先把要装的东西读出来给用户确认，再动手。

盘点脚本已经把这些判定都写好了，先跑一遍拿结果：

```bash
bash scripts/prereq-check.sh              # 打印清单
bash scripts/prereq-check.sh --write      # 写到 prereq-checklist.md
# Windows: powershell -ExecutionPolicy Bypass -File scripts\prereq-check.ps1 [-Write]
```

### 0.2 跑环境探测

```bash
bash scripts/probe-env.sh
```

它会输出：操作系统、CPU 架构、内存、默认网卡与 IP、公网 IP、
已占用的端口、是否有反向代理/端口映射痕迹、磁盘剩余空间、
以及**需要你决定的开放问题清单**（例如：是否有域名、
DNS 服务商是谁、家里是不是双重 NAT）。

### 0.3 做三个决策

打开 `docs/architecture.md` 的三张决策树，逐个确定：

| 决策 | 取值 | 依据 |
|---|---|---|
| 入口方案 | `direct` / `tunnel` | 有没有域名、443 通不通、要不要独立子域名 |
| 是否分流 DNS | `true` / `false` | 家里能不能从内网访问自己的公网映射端口 |
| 证书方式 | `letsencrypt-dns01` / `http01` / `selfsigned` | 80/443 通不通 |

### 0.4 填配置

```bash
cp templates/homelab.env.example homelab.env
cp templates/routes.tsv.example routes.tsv
$EDITOR homelab.env routes.tsv
```

**把每一行 `TODO` 都解决掉再往下走。**
`homelab.env` 里没填的值会在后面某一步以很难看的方式失败。

**判定**：所有 TODO 消失，且 `DOMAIN`、`LAN_IP`、`PUBLIC_IP`、
`DOCKER_BIN`、`GATEWAY_HTTPS_PORT` 五项有值。

### 0.5 交一份前置条件清单

复制 `templates/prereq-checklist.template.md`（英文用户用
`templates/prereq-checklist.template.en.md`）填好，交给用户：
哪些已自动补齐（带判定结果）、哪些还差他一步（带步骤和验收）、
他不做的话有什么替代（带代价）。

**清单交出去之后继续做不依赖用户回答的部分**，不要因为等回复就整体停摆。

---

## 阶段 1：宿主机基础

### 1.1 容器运行时

```bash
$DOCKER info >/dev/null && echo "engine ok"
```

装不上再装（macOS / Windows 装 Docker Desktop，Linux 装 Docker Engine + compose 插件）。

**注意**：桌面版 Docker 的 CLI 不在 PATH 里，
`homelab.env` 里的 `DOCKER_BIN` 必须写绝对路径。

### 1.2 数据库

原生进程，不用容器（容器化的数据库更难备份和迁移）。

```bash
# macOS：官方 tar 包
mysqld --initialize-insecure --basedir=$MYSQL_HOME --datadir=$HOMELAB_ROOT/data/mysql
mysqld --daemonize --basedir=$MYSQL_HOME --datadir=$HOMELAB_ROOT/data/mysql --port=$MYSQL_PORT
```

```powershell
# Windows：官方 zip 版，直接注册成系统服务
& "$env:MYSQL_HOME\bin\mysqld.exe" --install MySQL --defaults-file="$env:HOMELAB_ROOT\config\my.ini"
Start-Service MySQL
```

建库建用户（每个应用一套）：

```sql
CREATE DATABASE IF NOT EXISTS <app>_app CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;
CREATE USER IF NOT EXISTS '<app>'@'localhost' IDENTIFIED BY '<强密码>';
GRANT ALL PRIVILEGES ON <app>_app.* TO '<app>'@'localhost';
FLUSH PRIVILEGES;
```

**判定**：
```bash
$MYSQL_HOME/bin/mysql -uroot -e "SHOW DATABASES;"
```

### 1.3 电源与睡眠

见 `docs/os-setup.md` 第 2 节。

**判定**：
```bash
pmset -g custom | grep sleep      # sleep 必须是 0
pmset -g assertions                # 看谁在顶睡眠
```

---

## 阶段 2：网关

### 2.1 渲染配置

```bash
bash scripts/render-templates.sh
```

它读 `homelab.env` + `routes.tsv`，生成到 `$HOMELAB_ROOT/gateway/`：
`nginx-gateway.conf`、`nginx-gateway-locations.conf`、`docker-compose.yml`、
以及 `$HOMELAB_ROOT/config/lan-dns.hosts`。

### 2.2 预校验 nginx 配置

**在重建容器之前**先验语法，别让网关因为一个分号停机：

```bash
cd $HOMELAB_ROOT/gateway
$DOCKER run --rm --network none \
  -v "$PWD/nginx-gateway.conf:/etc/nginx/nginx.conf:ro" \
  -v "$PWD/nginx-gateway-locations.conf:/etc/nginx/gateway-locations.conf:ro" \
  -v "$CERT_DIR:/etc/letsencrypt:ro" \
  nginx:alpine nginx -t
```

### 2.3 签发证书

```bash
bash scripts/issue-cert.sh
```

DNS-01 需要 DNS 服务商的 API 凭据（`homelab.env` 里的 `CF_Token` 等）。
脚本会在签发后用 `openssl s_client` 确认网关实际吐出的是这张证书，
**是了才写 `cert-ready` 标记**——DDNS 脚本受这个标记保护，
证书没签好之前不许切 DNS 记录。

**判定**：标记文件存在，且 `openssl s_client` 看到的 issuer 是 Let's Encrypt。

### 2.4 起网关

```bash
cd $HOMELAB_ROOT/gateway
$DOCKER compose up -d
$DOCKER exec homelab-gateway nginx -t
```

**判定**：
```bash
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:$GATEWAY_HTTP_PORT/healthz
```
返回 200。

---

## 阶段 3：公网入口

### 3.1 DNS 记录

**direct 模式**：把 `<DOMAIN>` 指向 `<PUBLIC_IP>`，**DNS-only**（灰云）。
同名记录是**类型替换**，不是新增——先删旧的 CNAME 再写 A。

**tunnel 模式**：在 Cloudflare Dashboard → Networking → Tunnels 里加一条
Published application 路由，填子域名 + Service URL `http://localhost:<port>`。

### 3.2 端口映射

在**路由器**上把 `公网端口` 映射到 `<LAN_IP>:<GATEWAY_HTTPS_PORT>`。

双重 NAT 时**光猫也要配**（见坑 9）。

**同时给这台机器设 DHCP 静态绑定**（MAC → 固定 IP），
端口映射目标用同一个 IP。否则 IP 一漂，映射就指向别的机器了（坑 10）。

### 3.3 DDNS

```bash
python3 scripts/ddns-update.py
```

定时更新 A 记录指向当前公网 IP。**受 `cert-ready` 标记保护**。

**判定**：
```bash
dig +short @<公网DNS> <DOMAIN> A     # 应等于当前公网 IP
```

---

## 阶段 4：分流 DNS（仅当 `SPLIT_DNS_ENABLED=true`）

### 4.1 装

```bash
bash templates/lan-dns/install-macos.sh
```

```powershell
powershell -ExecutionPolicy Bypass -File templates\lan-dns\install-windows.ps1
```

装完在**路由器 DHCP 服务器**里把首选 DNS 设成 `<LAN_IP>`，
备用 DNS 设成一个公共 DNS。

### 4.2 验

见 `docs/verification.md` 的 L3。

**判定**：DNS 日志里出现非本机来源的查询。

---

## 阶段 5：开机自启与守护

**四层依赖，缺一层就全断**：

```
① 自动登录（GUI 会话）
   └─ ② 运行时自启（Docker Desktop / Docker Engine）
        └─ ③ 容器 restart policy（unless-stopped）
             └─ ④ 非容器宿主服务（MySQL / 分流 DNS / DDNS / 证书续期）
```

**注意全盘加密**：开着 FileVault / BitLocker 时，
开机停在磁盘解锁界面，OS 没启动、没有网络——**无人值守恢复做不到**。
详见 `docs/os-setup.md` 第 3 节和 `docs/security.md` 第三节。

**判定**：
- macOS：`launchctl list | grep <label>` 第一列是 PID，不是 `-`
- Windows：任务管理器里任务是「正在运行」，且触发器是「计算机启动时」

**真重启一次验证**：挑一个不影响别人的时间点，
全程不碰键盘，10 分钟后从家里以外打公网入口。
起不来就按四层从上往下查。

---

## 阶段 6：接入应用

每个应用：

1. 在 `routes.tsv` 加一行（前缀、upstream 名、目标、模式；
   要自动发版就再填产物路径和健康端点）
2. 在 `$HOMELAB_ROOT/apps/<app>/` 放 compose 和 `.env`
3. 重新渲染模板并**重建网关容器**
   （单文件 bind mount 改内容可能不生效，见坑 11）
4. 客户端 base URL = `https://<DOMAIN>:<GATEWAY_HTTPS_PORT><前缀>`

**模式别搞混**（坑 12）：后端自带 context-path → `prefix`；
后端没有 → `strip`。

### 6.1 改完代码后发新版本

应用已经在跑、只是换了代码时，**不用重走阶段 6**。
给 `routes.tsv` 里这个 app 补上后两列（产物路径、健康端点），以后一条命令发版：

```bash
bash scripts/deploy-app.sh <app> <新产物路径> --dry-run   # 先看计划，不动任何东西
bash scripts/deploy-app.sh <app> <新产物路径>              # 真部署
```

```powershell
# Windows
powershell -ExecutionPolicy Bypass -File scripts\deploy-app.ps1 <app> <新产物路径> -DryRun
powershell -ExecutionPolicy Bypass -File scripts\deploy-app.ps1 <app> <新产物路径>
```

脚本会备份旧产物、换产物、重建容器、探活，**不通过就自动退回上一版**。

两个容易踩的点：
- 健康端点要写**经过网关的完整路径**（坑 52），不是后端自己的路径
- 对外前缀没变就不用重新出客户端包

细节见 `skills/setup-local-homelab/references/09-redeploy.md`。

---

## 阶段 7：验收

```bash
bash scripts/verify-home-path.sh
```

逐项过 `docs/verification.md` 的 L0–L5。

**最终判定**：从家里以外的机器（云主机 / 异地 NAS / 手机流量）
能打开公网入口，返回 200，证书有效。

---

## 阶段 8：备份与监控

### 备份

数据库 dump + 上传目录增量，送到异地目标。
**异地目标休眠时家里唤不醒它**（唤醒靠 L2 魔术包，不在同一广播域），
所以备份任务要能重试，不能一次失败就放弃。

**必须验证过恢复**，不只是验证过备份。

### 监控

至少 6 项，见 `docs/security.md` 第六节。
**监控必须从外面打**，本机监控只能证明本机活着。

---

## 排障入口

| 现象 | 先看 |
|---|---|
| 外网打不开 | `docs/pitfalls.md` 坑 6/9/10/19 |
| 内网打不开 | 坑 11/12 |
| 家里设备打不开、外网正常 | 坑 1/5/8 |
| 断电后彻底起不来 | 坑 29 |
| 半夜全断 | 坑 35 |
| 客户端突然全挂 | 坑 20 |
| 「配了但不工作」 | 坑 43/44 |
