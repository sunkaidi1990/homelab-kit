# homelab-kit

> 把「在自己家里的一台机器上搭一套对外可达的自托管服务」这件事，
> 变成任何 AI Agent 都能照着执行的标准化流程。
> macOS / Windows / Linux 通用。

[English](README.en.md) · [架构](docs/architecture.md) · [部署 SOP](docs/deployment-sop.md) · [踩坑库](docs/pitfalls.md) · [贡献指南](CONTRIBUTING.md)

---

## 它解决什么问题

绝大多数「在本地跑一个服务并让外面能访问」的教程都假设你有一台 VPS。
但家用宽带 + 一台常开的电脑其实也能做，而且更快、更便宜、不用备案。
难点不在技术，而在于**每个家庭的差异都藏在细节里**：

| 差异点 | 你家的情况 | 别人家的情况 |
|---|---|---|
| NAT 层数 | 光猫 + 路由器双重 NAT | 可能只有一层，支持 NAT 回环 |
| ISP 封端口 | 443/80 被封，只能用 9443 | 443 畅通 |
| 证书签发 | 80/443 不通，只能 DNS-01 | HTTP-01 就够 |
| 公网 IP | 动态、会变，要 DDNS | 可能静态 |
| 运行时 | Docker Desktop 在 `/Applications` 下，不在 PATH | 装在 `C:\Program Files` |
| 自启 | launchd LaunchAgent | 任务计划程序 / 服务 |

这些差异如果散落在几十个脚本和文档里，每换一个环境就要重新推导一遍。
**这个项目把它们全部收敛到一个配置文件 `homelab.env`**，再配一个生成器，
让 Agent 只需要做三件事：探测环境 → 填配置 → 执行步骤。

---

## 开始之前要准备什么

按「谁来准备」分成三类：**Agent 自己能补**、**只有你能提供**（一次性问清）、
**有替代方案**。

### 只有你能提供的

| 事项 | 说明 |
|---|---|
| 一个域名 | 证书、DNS 记录、客户端地址都要它。注册后把 NS 指到 Cloudflare（`dig NS <域名>` 能查到才算好） |
| Cloudflare 账号 | 有它最顺：DNS-01 签证书、DDNS 自动更新 IP、备用隧道入口都靠它。要邮箱注册，可能要 2FA。注册完在 Dashboard 里加站点，等域名状态变成 Active |
| 路由器的后台密码 | 端口映射要在后台配。先试机身标签上的默认密码，登录后改掉默认密码 |
| 80/443 从外面通不通 | 用手机流量（关 Wi-Fi）访问一次 `http://<域名>` 和 `https://<域名>`，把结论告诉 Agent，它据此决定 TLS_MODE |
| 公网 IP | 境内查：`myip.ipip.net` / `ip.3322.net`。境外服务在这条线路上会显示透明代理的地址。拿这个地址和光猫 WAN 口上的地址对一下——两个不一样，说明你大概率在 CGNAT 后面，没有真公网 IP |
| 本机局域网 IP | 默认路由那张网卡的地址。拿它做端口映射和 DHCP 静态绑定 |
| 管理员权限 | 绑 53 端口、装系统服务/计划任务、放防火墙规则都要提权。密码你自己在终端里输，Agent 不代输；macOS 用 `sudo`，Windows 用「以管理员身份运行」的 PowerShell |
| 断电后能不能自己起来 | Docker Desktop 是图形程序，**不登录就不启动**，整套服务跟着停。三件事要定：自动登录（代价：拿到屏幕的人能直接进桌面）、禁止睡眠、断电自动开机（BIOS 里设）。要真正无人值守就得关全盘加密——这是取舍，细节见 `skills/setup-local-homelab/references/06-autostart.md` |
| 备份目标（可选） | 异地 NAS 或服务器。建个最小权限账号，把 Agent 的公钥加进 `authorized_keys`，之后就能免密传 |
| DNS API Token | 给 Agent 用的「DNS 机器人钥匙」：签证书写 TXT 记录、DDNS 改 A 记录都靠它。开哪几项权限、能碰哪些域名，见下面「DNS Token 怎么开」 |
| 从外面访问一次 | 验收必须从家外面打一次才算数，在家里 Wi-Fi 上测不作数。具体怎么做，见下面「从外面访问一次」 |

**密码只由你在自己的浏览器或终端里输入，Agent 不代输。**
确实要写进配置的（`CF_Token` 这类），只写进 `homelab.env`
（已在 `.gitignore` 里，权限 600），别贴到对话里。

**Tailscale 这类组网工具不是必需品。** 本仓库的公网入口是「路由器端口映射」或
「Cloudflare Tunnel」，用不到组网工具。

#### DNS Token 怎么开（以 Cloudflare 为例）

Token 就是一把「只干某件事的钥匙」。Agent 拿它干两件事：签证书时往你的域名里塞一条
临时 TXT 记录（Let's Encrypt 看到这条记录，就认你是域名主人）；公网 IP 变了之后，把
A 记录改成新 IP（这就是 DDNS）。

1. Cloudflare 后台 → 右上角头像 → **My Profile** → **API Tokens** → **Create Token**
2. 权限列表里只勾两行：
   - `Zone` → `DNS` → `Edit`：允许增删改 DNS 记录（A / TXT / CNAME 等）
   - `Zone` → `Zone` → `Read`：允许读域名本身。Agent 得先靠它找到你这个域名对应的
     zone id，才知道往哪写记录，所以这行不能省
3. 往下滚到 **Zone Resources** → **Include**：
   - 选 **Specific zone**，在下拉里挑你那一个域名
   - 不要选 "All zones"（= 账号下所有域名），也不要用老页面上的
     **Global API Key**（= 整个账号的根凭据）
4. Create 之后拿到的那串字符就是 Token

范围限定到「一个域名」是什么意思，举个例：假设你 Cloudflare 里有三个域名
`blog.example.com`、`shop.example.com`、`home.example.com`。Token 只授权
`home.example.com` 的话，万一它泄露了，别人最多只能改这一个域名的解析；换成 Global，
等于把「改你账号里所有域名解析」的能力一起交出去了。

Token 只写进 `homelab.env`，别贴到对话里，也别提交进仓库。

#### 从外面访问一次怎么做

目的是确认「从公网到你这台机器这条路真的通」。在家里 Wi-Fi 上访问不算数：有的路由器
支持 NAT 回环（内网机器能用公网 IP 访问自己），家里测通了外面照样不通；反过来，你的光猫
加路由器这组合不一定支持回环，在家打不开但公网其实是好的。所以必须换一个家外面的网络
来打这一次。

两种做法，二选一：

- **手机流量**（最直接）：手机关掉 Wi-Fi，用 4G/5G 打开 `https://<域名>:<port>/healthz`
  （`<port>` 换成 `homelab.env` 里 `GATEWAY_HTTPS_PORT` 的值）。能返回 200 就说明公网这条路
  通了；打不开就是端口转发、运营商限制或证书这几处出了问题。
- **异地在线检测**：`https://www.itdog.cn/http/` 填 URL，从全国各地节点测；或
  `https://check-host.net/` 选 HTTP 检查。

结果告诉 Agent：通了它就按「公网直连」往下走；不通则先查端口转发和运营商限制，
或者改走隧道方案。

### Agent 自己能补的

Docker、Go 1.21+、MySQL、acme.sh、python3（DDNS 脚本要）、`homelab-net` 网络、运行目录骨架。
选 tunnel 入口的话还要装 `cloudflared`，并跑一次 `cloudflared tunnel login`（要在浏览器里授权）。
`bash scripts/prereq-check.sh` 会逐项判定，缺的直接装。

### 没有也能跑

| 缺什么 | 替代 | 代价 |
|---|---|---|
| 域名 | Cloudflare Tunnel 临时域名 / 自签证书 + IP 访问 | 临时域名会变；自签证书客户端要手动信任 |
| 没有 Cloudflare 账号 | 阿里云 / 腾讯云 DNS API，或 HTTP-01 | 要另开一家账号；HTTP-01 要求 80 端口对外通 |
| 公网 IP（CGNAT） | 只能走 Cloudflare Tunnel | 流量经过第三方边缘，隧道断了就全断 |
| 路由器后台密码 | 用户自己配，或改走隧道（不需要端口映射） | 隧道方案少了端口映射这一层确定性 |

---

## 三条核心原则

### 1. 配置正确 ≠ 通路真的通

这是整个项目最重要的一条。
「路由器 DHCP 已配好 + 容器监听 0.0.0.0:53」看起来全对，实际可能是断的——
Docker Desktop 的端口转发器**不转发来自局域网的 UDP 查询**，
容器里的 dnsmasq 收不到家里任何设备的请求，而且不报任何错。

所以本项目所有验收都强制要求**附一条非本机来源的实测证据**：

```
DNS 查询日志（证明设备确实查了）
   → 网关访问日志（证明请求确实到了，200）
      → 业务数据（证明结果正确）
```

### 2. 差异集中，逻辑共用

`homelab.env` + `routes.tsv` 是仅有的两处需要按环境修改的地方。
nginx 网关配置、compose 文件、自启服务定义都由 `scripts/render-templates.*` 从这两处生成。

### 3. 每个结论都要有证据

任何「已修好」都必须能回答：怎么验的？验的是不是同一个东西？
本项目的验收脚本不接受「我配了就是这样」，只接受实际探测结果。

---

## 快速开始（给人类）

```bash
git clone <this-repo> homelab-kit
cd homelab-kit

# 0) 先盘点缺什么 —— 能自己装的现在就装，别往后拖
bash scripts/prereq-check.sh                   # Windows: powershell -File scripts\prereq-check.ps1
bash scripts/prereq-check.sh --write           # 顺便写一份清单交给用户

# 1) 探测环境，生成一份填好的配置骨架
bash scripts/probe-env.sh                      # Windows: powershell -File scripts\probe-env.ps1
cp templates/homelab.env.example homelab.env   # Windows: copy
cp templates/routes.tsv.example routes.tsv
$EDITOR homelab.env routes.tsv                # 填掉所有 TODO

# 2) 生成配置
bash scripts/render-templates.sh               # Windows: powershell -File scripts\render-templates.ps1

# 3) 起服务
$COMPOSE_CMD -f $HOMELAB_ROOT/gateway/docker-compose.yml up -d

# 4) 验收（必须过）
bash scripts/verify-home-path.sh               # Windows: powershell -File scripts\verify-home-path.ps1

# 5) 以后改完代码发新版本：换产物 → 重建容器 → 探活 → 失败自动回滚
bash scripts/deploy-app.sh <app> <新产物路径>   # Windows: powershell -File scripts\deploy-app.ps1 <app> <新产物路径>
```

`deploy-app` 是发版脚本：先把旧产物备份，替换成新产物，重建该应用所在的容器，
然后按 `routes.tsv` 里写的健康端点探活；探活不通过就把旧产物换回去再重建一次，
不会留下一个起不来的版本。产物路径和健康端点写在 `routes.tsv` 的第 5、6 列。

`prereq-check` 会把缺口分成三类：**自己能补的直接补**（Docker、数据库、目录、
共享网络）、**必须用户配合的一次性列清**（域名、后台密码、API Token）、
**有替代方案的说明代价让用户选**（CGNAT、没域名）。
清单交出去之后继续做不依赖用户回复的部分，不要整体停摆。

分阶段的完整步骤见 [docs/deployment-sop.md](docs/deployment-sop.md)。

---

## 先跑一下 demo（30 秒）

不确定这套东西对你有没有用？先跑 demo。它会自己起一个假后端、一个网关，
把**路径前缀路由、TLS、后端隔离**三条真跑一遍并逐条验收：

```bash
bash examples/demo-app/run.sh up
```

```
  OK   网关已就绪
  OK   HTTP /health -> ok
  OK   strip 模式：前缀被剥掉，后端收到 /api/hello
  OK   prefix 模式：前缀原样透传，后端自己剥
  OK   TLS 入口（:19443）同样通
  OK   后端没有对外监听点（只有网关能访问）
```

demo 用的是 18082 / 19443 端口和独立的容器名，
**不会碰到你已经在跑的任何东西**。清理：`bash examples/demo-app/run.sh down`。

---

## 装完之后的验收顺序

装完不等于能用。验收是**从内往外一层层确认**，顺序不能反：

| 层 | 查什么 | 判定 |
|---|---|---|
| L0 环境 | Docker 在跑、磁盘内存够、睡眠已禁用 | `prereq-check` 的缺口都补上了 |
| L1 宿主机服务 | MySQL、分流 DNS 在监听且功能正常 | 进程在、端口在听、功能探测通过 |
| L2 网关 | 走局域网能打开，每个路径前缀命中正确后端 | HTTP 200，且没串后端 |
| L3 分流 DNS | 家里设备真的在用这台 DNS | **DNS 日志里有非本机来源的查询** |
| L4 局域网客户端 | 真实手机能访问 | 手机浏览器打开内网地址，返回 200 |
| L5 公网端到端 | 从家里以外能访问 | 返回 200，证书有效 |

**L0–L4 都是本机视角，只能证明「服务在跑」。**
L3 那一行要特别看：本机 `dig` 查出来的记录不算数，
必须排除本机来源，只认家里设备发来的查询。

**最终判定只有一个**：从家里以外的机器（云主机 / 异地 NAS / 手机流量）
打开 `https://<DOMAIN>:<GATEWAY_HTTPS_PORT>/`，返回 200，证书有效。
家里测不出公网路径——光猫没有 NAT 回环。

逐项清单、命令和「改完什么要重跑哪几层」见
[docs/verification.md](docs/verification.md)。

---

## 验证 PowerShell 脚本（不用装 PowerShell）

仓库里有 6 个 `.ps1`，分三层验。前两层在任何有 Docker 的机器上都能做：

```bash
bash scripts/verify-ps-syntax.sh    # L1 语法解析 + UTF-8 BOM 检查
bash scripts/verify-ps-parity.sh    # L2 bash 版与 PowerShell 版渲染器逐字节对拍
```

第三层是 Windows 真机（注册计划任务、绑 53 端口、防火墙规则），一条命令跑完全部六组检查：

```powershell
powershell -ExecutionPolicy Bypass -File scripts\verify-windows.ps1
```

末尾给「通过 N 项 / 失败 N 项 / 跳过 N 项」，完整输出写进 `verify-windows.log`。

**「跳过」不是「通过」**：跳过表示这台机器上还没装对应的东西——
lan-dns 没装 → 计划任务、53 端口、防火墙跳过；Docker 没装 → CLI 跳过；
网关没跑 → 端口检查跳过。装上之后重跑一次，这几项会变成强制检查。

真机跑过一次的结果（Windows 10 22H2 / PowerShell 5.1 / 非管理员）：
**通过 14 项，失败 0 项，跳过 7 项**，跳过的都是那台机器上没装的。
逐步命令见 [docs/windows-verification.md](docs/windows-verification.md)。

---

## 快速开始（给 Agent）

这个仓库里的技能目录装进你的 Agent 技能目录：

```
skills/setup-local-homelab/   →  ~/.qoder-cn/skills/setup-local-homelab/
                                或 ~/.claude/skills/setup-local-homelab/
                                或其他 Agent 的 skills 目录
```

技能有中英两个版本，**装哪个都行**，内容一一对应：

| 版本 | 文件 | 什么时候用 |
|---|---|---|
| 中文 | `skills/setup-local-homelab/SKILL.md` + `references/*.md` | 你的 Agent 或用户以中文为主 |
| English | `skills/setup-local-homelab/SKILL.en.md` + `references/*.en.md` | 你的 Agent 或用户以英文为主 |

> 英文版的 `SKILL.en.md` frontmatter 里同时留了中文触发短语，
> 所以中文用户说「搭个本地服务器」时英文版技能照样能被触发。

然后对 Agent 说：

> 用 setup-local-homelab 技能，在我的机器上搭一套本地服务器。

技能会引导 Agent 依次完成：前置条件盘点 → 环境探测 → 填 `homelab.env` →
选入口方案 → 起网关 → 签证书 → 配分流 DNS → 配自启 → 逐级验收。
每一步都有明确的判定条件和失败排查路径。

**缺什么会自己补**：用户缺 Docker、缺数据库、缺随机密码，Agent 直接装、直接建，
装完自检；只有域名、后台密码、API Token 这类只有用户能给的，
才会一次性提出来，并写清「为什么需要 → 你做什么 → 怎么算好了」。

**注意**：涉及改路由器设置、装系统服务、创建账号这些动作时，
Agent 应当把配置读出来给用户确认后再动手，而不是自己拍板。

---

## 仓库结构

```
homelab-kit/
├── README.md / README.en.md
├── CONTRIBUTING.md / CONTRIBUTING.en.md
├── LICENSE
├── docs/
│   ├── architecture.md        通用架构与入口方案决策树
│   ├── deployment-sop.md      分阶段部署 SOP（Agent 执行手册）
│   ├── os-setup.md            macOS / Windows 逐项落地对照
│   ├── pitfalls.md            踩坑库（真实故障，含成因与判定方法）
│   ├── verification.md        验收方法论
│   ├── windows-verification.md Windows 侧验证（语法 / 对拍 / 真机三层）
│   └── security.md            暴露面、自启与密钥的安全代价
│   （每个 .md 都有对应的 .en.md）
├── skills/setup-local-homelab/
│   ├── SKILL.md / SKILL.en.md  给 Agent 读的技能（中英两版）
│   └── references/             每个阶段的详细操作与排查（中英两版）
├── templates/
│   ├── homelab.env.example    唯一配置源
│   ├── routes.tsv.example     路径前缀路由表
│   ├── prereq-checklist.template.md / .en.md  前置条件清单（Agent 填给用户，按用户语言选一份）
│   ├── gateway/               nginx 网关模板
│   ├── app/                   compose / env 模板
│   ├── lan-dns/               分流 DNS 源码 + 双平台安装脚本
│   └── services/              macOS launchd / Windows 计划任务模板
├── scripts/
│   ├── probe-env.*            环境探测
│   ├── prereq-check.*         前置条件盘点（哪些自己能补、哪些要用户配合）
│   ├── render-templates.*     模板渲染
│   ├── deploy-app.*           发版：换产物 → 重建容器 → 探活 → 失败自动回滚
│   ├── verify-home-path.*     逐级验收
│   ├── verify-ps-syntax.*     PowerShell 脚本语法解析检查（不需要装 PowerShell）
│   ├── verify-ps-parity.*     bash 版与 PowerShell 版渲染器逐字节对拍
│   ├── verify-windows.ps1     Windows 真机验收（一条命令跑完六组检查）
│   ├── select-ports.*         端口选择
│   ├── issue-cert.sh          证书签发（acme.sh）
│   └── ddns-update.py         Cloudflare DDNS 更新
└── examples/demo-app/         最小可跑示例（一条命令验证全链路，README 中英双份）
```

---

## 架构一览

```
                    公网
                      │
              ┌───────┴────────┐
              │                │
        路由器端口映射      Cloudflare Tunnel（可选方案）
        公网IP:9443        边缘 → 本机
              │                │
              └───────┬────────┘
                      ▼
              本机 nginx 网关
              （单域名 + 路径前缀分发）
         ┌────────┬────────┬────────┐
         ▼        ▼        ▼        ▼
      /api/   /ai-api/  /sa-api/  /downloads/
         │        │        │        │
      业务后端  业务后端  业务后端  静态目录
                      │
              ┌───────┴────────┐
              ▼                ▼
        本地 MySQL        文件存储（落盘 / S3）
```

一个域名、多个应用，靠**路径前缀**区分，不再为每个应用申请子域名。
详见 [docs/architecture.md](docs/architecture.md)。

---

## 哪些部分跟操作系统无关

| 组件 | 可移植性 |
|---|---|
| 架构与决策树、路径前缀路由、nginx 配置 | 完全可移植 |
| 分流 DNS 的 Go 源码 | 跨平台编译即可（mac / windows / linux） |
| 验收方法论与踩坑库 | 完全可移植 |
| Docker Compose 结构 | 完全可移植 |
| 开机自启、电源管理、证书签发 | 需要按 [docs/os-setup.md](docs/os-setup.md) 换对应实现 |
| 分流 DNS 的系统服务注册 | 需要按平台换（launchd / 任务计划程序） |

---

## 贡献

欢迎补充你踩过的坑。提交前请跑一遍 `scripts/verify-home-path.sh`，
并确保**没有把你的域名、IP、密码、SSID、密钥路径写进任何文件**——
详见 [docs/security.md](docs/security.md) 的去敏清单。

## 免责声明

本项目只提供方法与脚本，不替你做任何决定。
公网暴露一个服务意味着把攻击面搬到了你家网络里，
请自行评估 [docs/security.md](docs/security.md) 里列出的每一项。

## License

MIT
