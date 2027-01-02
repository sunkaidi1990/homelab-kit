# Windows 侧验证

> 本项目有 6 个 PowerShell 脚本。Windows 特有的行为（注册计划任务、绑 53 端口、
> 防火墙规则、PowerShell 5.1 的编码）**只能在 Windows 上验证**。
>
> 这一页分三层说清楚：**在哪台机器上、跑什么命令、看到什么算过。**
>
> **只想快速知道结果？** 在 Windows 上跑这一条：
>
> ```powershell
> powershell -ExecutionPolicy Bypass -File scripts\verify-windows.ps1
> ```
>
> 它一次跑完全部六组检查，末尾给「通过 N 项 / 失败 N 项 / 跳过 N 项」的汇总，
> 并把完整输出写进 `verify-windows.log`。把那个日志贴回 issue 就行。

---

## 一、三层验证

| 层 | 在哪跑 | 能证明什么 | 证明不了什么 |
|---|---|---|---|
| **L1 语法解析** | 任何系统（有 Docker 就行） | 脚本能被 PowerShell 解析器读懂；有没有 UTF-8 BOM | 运行时行为 |
| **L2 逻辑对拍** | 任何系统（有 Docker 就行） | PowerShell 版与 bash 版**产出逐字节一致** | Windows 专属分支 |
| **L3 真机验收** | Windows | Windows 分支真的能用 | —— |

L1、L2 两条流水线已经进仓库，任何人都能复现：

```bash
bash scripts/verify-ps-syntax.sh     # L1：解析 + BOM 检查
bash scripts/verify-ps-parity.sh     # L2：两版渲染器对拍
```

L3 的检查也进仓库了，Windows 上跑 `scripts\verify-windows.ps1` 即可（见第四节）。

---

## 二、L1 · 语法解析

### 不装 PowerShell（macOS / Linux / 任何有 Docker 的机器）

```bash
bash scripts/verify-ps-syntax.sh
```

它在官方 PowerShell 容器里跑解析器，输出类似：

```
OK    deploy-app.ps1             BOM  token 2695
OK    prereq-check.ps1           BOM  token 2128
OK    probe-env.ps1              BOM  token 2252
OK    render-templates.ps1       BOM  token 2316
OK    verify-home-path.ps1       BOM  token 2156
OK    verify-windows.ps1         BOM  token 3685
OK    install-windows.ps1        BOM  token 508

结果: 7 个文件, 失败 0
```

**BOM 那一列必须全是 `BOM`**。PowerShell 5.1 读无 BOM 的中文文件会按 ANSI 解码，
注释和提示全变乱码，而且**不报错**——只有看输出才发现。

### Windows 本机（不用装任何东西，5.1 自带）

```powershell
Get-ChildItem -Recurse -Filter *.ps1 | ForEach-Object {
  $t = $null; $e = $null
  [System.Management.Automation.Language.Parser]::ParseFile($_.FullName, [ref]$t, [ref]$e) | Out-Null
  $b = [IO.File]::ReadAllBytes($_.FullName)
  $bom = ($b.Length -ge 3 -and $b[0] -eq 0xEF -and $b[1] -eq 0xBB -and $b[2] -eq 0xBF)
  if ($e.Count) { "FAIL  $($_.Name): $($e[0].Message)" }
  elseif (-not $bom) { "WARN  $($_.Name): 无 BOM，PS 5.1 会乱码" }
  else { "OK    $($_.Name)" }
}
```

---

## 三、L2 · 两版实现对拍

```bash
bash scripts/verify-ps-parity.sh
```

在同一份 `homelab.env` + `routes.tsv` 上分别跑 bash 版和 PowerShell 版渲染器，
比对三个产物（`nginx-gateway.conf` / `nginx-gateway-locations.conf` / `docker-compose.yml`）；
再拿同一个应用分别跑两版发版脚本的 `--dry-run`，比对发版计划：

```
逐字节对拍：
  两份产物完全一致

部署计划对拍：
  两份部署计划完全一致
```

**这一层过了，说明「Windows 版不是另写一套逻辑」，只是换了个语法。**
它证明不了 Windows 专属行为——那些必须上真机。

---

## 四、L3 · 真机验收

### 4.0 一条命令跑完

```powershell
powershell -ExecutionPolicy Bypass -File scripts\verify-windows.ps1
```

**不需要任何配置**：脚本自己造一份临时 `homelab.env` + `routes.tsv`（跑完删掉），
不碰你的真实配置，也不碰 `C:\ProgramData\homelab`。

它跑六组检查：

| 组 | 查什么 | 判定 |
|---|---|---|
| 1 语法 + BOM | 仓库里每个 `.ps1` 都能被解析器读懂，且带 UTF-8 BOM | 有解析错误或缺 BOM → FAIL |
| 2 probe-env | 环境探测脚本实跑 | 退出码非 0 → FAIL |
| 3 prereq-check | 前置条件盘点脚本实跑 | 退出码非 0 → FAIL |
| 4 渲染产物 | 用临时配置跑渲染器，逐条断言产物内容 | 见下 |
| 5 Windows 专属 | 计划任务触发器/身份/重启策略、UDP 53、网关端口、防火墙 | 见下 |
| 6 Docker | CLI、引擎、共享网络 `homelab-net` | 引擎没响应 → FAIL |

第 4 组断言的东西（都是踩过才知道的坑）：

- 三个产物都生成了
- 没有 `@@` 占位符残留
- 产物是 **UTF-8 无 BOM + LF**（BOM 和 CRLF 都会让 nginx 报错）
- `server_name` 是配置的域名
- `ssl_certificate` 是**容器内路径** `/etc/letsencrypt/live/<域名>/fullchain.pem`，
  不是宿主路径（填成宿主路径 nginx 直接起不来）
- `location` 与 `proxy_pass` 的尾斜杠**成对出现**（只给一边加斜杠，后端会收到 `//api/hello`）
- compose 里容器名、9443→443 端口映射、`external: true`、证书挂载路径都在

第 5 组在非 Windows 上会全部标 `SKIP`，所以这个脚本在 Linux/macOS 上也能当冒烟测试跑。

**第 5 组怎么判**：先看这台机器上到底装没装 lan-dns（计划任务注册了，或者 `lan-dns` 进程在跑）：

| 情况 | 判定 |
|---|---|
| 什么都没装 | 全部 `SKIP`，并提示「装完 `install-windows.ps1` 再跑一次」 |
| 装了，但计划任务没注册 / 触发器不对 / UDP 53 没监听 | `FAIL` —— 这才是真问题 |

**子脚本失败时，它自己的报错会直接打到控制台**，不用再去翻日志：
第 2、3、4 组都靠实跑子脚本得出结论，子脚本的输出会跟着打进这次验收的输出里，
所以「`prereq-check 退出码 1`」后面紧跟着的那几行才是根因。

**结果怎么读**：

```
  OK    全部 .ps1 可解析且带 BOM —— 7 个文件
  FAIL  触发器是「计算机启动时」—— 实际是 MSFT_TaskLogonTrigger —— 重启后没人登录就不会起
  SKIP  计划任务 Homelab LanDns —— 还没注册（跑 install-windows.ps1）

========================================
 结果：通过 14 项，失败 1 项，跳过 5 项
========================================
```

- `OK` —— 通过
- `FAIL` —— 真问题，按提示改
- `SKIP` —— 环境不具备（比如还没装 Docker、还没注册计划任务），不是错误

FAIL 后面通常还跟着几行缩进的内容 —— 那是子脚本自己打印的报错，
别只看「失败 1 项」这个数字，往下看那几行才是要改的地方。

完整输出同时写进 `verify-windows.log`（仓库根目录，已在 `.gitignore` 里）。
**把这个文件贴回 issue/PR**，比截图有用得多。

日志路径可以指定：

```powershell
powershell -ExecutionPolicy Bypass -File scripts\verify-windows.ps1 -LogFile D:\out\verify.log
```

### 4.1 PowerShell 版本

| 版本 | 怎么来的 | 注意 |
|---|---|---|
| **5.1** | Windows 自带（`powershell.exe`） | 默认不启用 TLS 1.2（脚本里已显式设置）；中文文件要 BOM；输出编码默认 ANSI |
| **7.x** | `winget install Microsoft.PowerShell` | 默认 UTF-8 无 BOM；`pwsh` 不是 `powershell` |

**脚本在两个版本下都要能跑。** 先用自带的 5.1 跑一遍（那是别人机器上的默认），
有条件再用 7 跑一遍：

```powershell
pwsh -ExecutionPolicy Bypass -File scripts\verify-windows.ps1
```

### 4.2 单项排查

`verify-windows.ps1` 已经覆盖了下面每项。手工单跑只用于定位具体哪一步挂了。

#### `scripts\probe-env.ps1`

```powershell
powershell -ExecutionPolicy Bypass -File scripts\probe-env.ps1
```

**期望**：输出操作系统 / 架构 / 默认网卡与 IP / 公网 IP / 监听端口 / 磁盘内存 /
反向代理痕迹 / 电源与睡眠 / 自动登录状态，末尾是「需要你决定的」清单。

- **判定**：出口 IP 与浏览器查的一致；网卡 IP 是 `192.168.x.x`，不是 `169.254.x.x`（那是没拿到租约）
- **常见失败**：`Get-NetRoute` 在精简版系统上不存在 → 用 `route print 0.0.0.0` 手动看
- **副作用**：加 `-Write` 会把探测到的值写回 `homelab.env`（原文件会留 `.bak`）

#### `scripts\render-templates.ps1`

```powershell
powershell -ExecutionPolicy Bypass -File scripts\render-templates.ps1
```

**期望**：在 `C:\ProgramData\homelab\gateway\` 下生成三个文件。

- **判定**：`nginx-gateway.conf` 里 `server_name` 是你的域名；
  `ssl_certificate` 是 `/etc/letsencrypt/live/<域名>/fullchain.pem`——
  **容器内路径，不是宿主路径**，填成宿主路径 nginx 起不来
- **常见失败**：模板文件被记事本另存过 → 变成 ANSI → 占位符 `@@DOMAIN@@` 匹配不上

#### `scripts\prereq-check.ps1`

```powershell
powershell -ExecutionPolicy Bypass -File scripts\prereq-check.ps1
```

**期望**：markdown 三段——A 类自检表 / B 类待用户配合 / C 类降级方案。

- **判定**：Docker 那行是 ✅；B 段里不该出现你已经提供了的东西
- **常见失败**：`-Write` 写的清单路径下有同名目录 → 先删旧文件

#### `scripts\verify-home-path.ps1`

```powershell
powershell -ExecutionPolicy Bypass -File scripts\verify-home-path.ps1
```

**期望**：按 1–6 六段打印（宿主机分流 DNS / 公网解析 / 端口可达 / 局域网设备是否在用 /
网关本身 / 还需要从外面验的），每条一行 `OK`、`FAIL` 或 `待验证`，末尾一句汇总。

- **判定**：没有 `FAIL`（`待验证` 是正常的——那几项本机测不出来，需要从家里以外验）
- **任一 FAIL**：按现象去 `docs/pitfalls.md` 查坑号（脚本本身会提示对应的坑号）
- **注意**：脚本用 `Write-Host` 输出（带颜色）。要存成文件得用重定向全流：
  `powershell -File scripts\verify-home-path.ps1 *>&1 | Out-File verify.txt`
  （只写 `> verify.txt` 在 5.1 上会拿到空文件）
- **前置**：这个脚本要读真实的 `homelab.env`（`DOMAIN` / `LAN_IP` 等），
  没填就退出。`verify-windows.ps1` 不跑它——它验的是部署结果，不是脚本本身。

#### `templates\lan-dns\install-windows.ps1`

**必须管理员权限**（53 是特权端口）：

```powershell
powershell -ExecutionPolicy Bypass -File templates\lan-dns\install-windows.ps1 `
  -HostsFile C:\ProgramData\homelab\config\lan-dns.hosts `
  -Upstream "223.5.5.5:53,119.29.29.29:53"
```

**期望**：任务计划程序里出现 `Homelab LanDns`，状态「正在运行」。

装完再跑一次 `verify-windows.ps1`，第 5 组会自动核这四项：

- [ ] 触发器是「**计算机启动时**」，不是「登录时」——注册错了就是重启后没人登录就不起
- [ ] 勾了「**不管用户是否登录都运行**」——没勾的话注销一次就没了
- [ ] 「如果任务失败，按每 1 分钟重新启动」勾上
- [ ] 日志文件在 `C:\ProgramData\homelab\logs\lan-dns.log`

**功能验证**（在**另一台**局域网设备上做，不要在本机）：

```powershell
nslookup home.example.com 192.0.2.12     # 应返回你的内网 IP
nslookup zzz-nonexistent-homelab-test.invalid 192.0.2.12   # 应 NXDOMAIN
```

---

## 五、Windows 专属的三个真机坑

这三个在容器里、在 macOS 上都验不出来，只能在 Windows 上确认：

### 1. 计划任务触发器类型

注册脚本写的是「计算机启动时」。打开任务计划程序确认一眼——
写成「登录时」意味着重启后只要没人登录，服务就不起来，而外部访问表现为「时好时坏」。

### 2. 53 端口的提权与运行身份

- 注册任务时要「不管用户是否登录都运行」，系统会要求存一次凭据
- 选错身份（只在「仅当用户登录时运行」且用户没登录）→ 家里设备一个查询都收不到，
  而且**不报任何错**（跟 Docker 不转发局域网 UDP 是同一类坑）

### 3. PowerShell 5.1 的中文编码

- 仓库里的 `.ps1` 全部是 UTF-8 **带 BOM**
- 用记事本打开再保存 → BOM 丢失 → 脚本里的中文注释和提示变乱码
- 改完 `.ps1` 记得确认 BOM 还在（`scripts/verify-ps-syntax.sh` 会检查）

---

## 六、验证记录留档

跑完之后把结果贴进 issue 或 PR。`verify-windows.ps1` 已经把 PowerShell 版本、
系统版本、全部检查结果写进 `verify-windows.log`，**直接贴那个文件**就行。

```
$ bash scripts/verify-ps-syntax.sh
结果: 7 个文件, 失败 0

$ bash scripts/verify-ps-parity.sh
两份产物完全一致

$ powershell -ExecutionPolicy Bypass -File scripts\verify-windows.ps1
  OK    全部 .ps1 可解析且带 BOM —— 7 个文件
  ...
  FAIL  ...
  SKIP  ...
结果：通过 14 项，失败 1 项，跳过 5 项
```

手工跑的输出按这个格式贴：

```
$ powershell -ExecutionPolicy Bypass -File scripts\verify-home-path.ps1
  OK   ...
  FAIL ...
结果：1 项失败，2 项待验证
```

Windows 版本号（`$PSVersionTable.PSVersion`）和系统版本也一并贴上——
同一个脚本在 5.1 和 7 上行为不同是常事。

### 已知的真机记录

这套脚本在真 Windows 机器上跑过，结论如下：

| 项 | 结果 |
|---|---|
| 平台 | Windows 10 22H2（build 22621）/ Windows PowerShell 5.1 / 非管理员 |
| L1 语法解析 + BOM | 6 个文件，全部可解析、全部带 BOM（当时仓库里只有 6 个 `.ps1`） |
| L2 与 bash 版对拍 | 两份产物逐字节一致（当时还没有发版计划对拍） |
| L3 真机验收 | 通过 14 项，失败 0 项，跳过 7 项 |

后来新增的 `deploy-app.ps1` 只在容器里过了 L1/L2，**没上过 Windows 真机**——
第一次在 Windows 上用它之前，先自己跑一遍 `verify-windows.ps1`。

跳过的那 7 项是「这台机器上还没装」造成的：lan-dns 没装（计划任务、进程、UDP 53、
防火墙 4 项），Docker 没装（CLI 1 项），网关没跑（端口 2 项）。
装上 lan-dns 与 Docker 之后再跑一次，这几项会从 SKIP 变成强制检查。

---

## 相关

- [验收方法论](verification.md) —— 证据链与 L0–L5 的定义
- [macOS / Windows 落地对照](os-setup.md) —— 每个平台怎么装、怎么注册服务
- [踩坑库](pitfalls.md) —— 按现象定位
