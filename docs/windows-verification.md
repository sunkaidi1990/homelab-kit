# Windows 侧验证

> 本项目有 5 个 PowerShell 脚本。Windows 特有的行为（注册计划任务、绑 53 端口、
> 防火墙规则、PowerShell 5.1 的编码）**只能在 Windows 上验证**。
>
> 这一页分三层说清楚：**在哪台机器上、跑什么命令、看到什么算过。**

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

---

## 二、L1 · 语法解析

### 不装 PowerShell（macOS / Linux / 任何有 Docker 的机器）

```bash
bash scripts/verify-ps-syntax.sh
```

它在官方 PowerShell 容器里跑解析器，输出类似：

```
OK    prereq-check.ps1           BOM  token 1767
OK    probe-env.ps1              BOM  token 2121
OK    render-templates.ps1       BOM  token 2107
OK    verify-home-path.ps1       BOM  token 2156
OK    install-windows.ps1        BOM  token 505

结果: 5 个文件, 失败 0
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
比对三个产物（`nginx-gateway.conf` / `nginx-gateway-locations.conf` / `docker-compose.yml`）：

```
逐字节对拍：
  两份产物完全一致
```

**这一层过了，说明「Windows 版不是另写一套逻辑」，只是换了个语法。**
它证明不了 Windows 专属行为——那些必须上真机。

---

## 四、L3 · 真机验收

### 4.0 先确认 PowerShell 版本

| 版本 | 怎么来的 | 注意 |
|---|---|---|
| **5.1** | Windows 自带（`powershell.exe`） | 默认不启用 TLS 1.2（脚本里已显式设置）；中文文件要 BOM；输出编码默认 ANSI |
| **7.x** | `winget install Microsoft.PowerShell` | 默认 UTF-8 无 BOM；`pwsh` 不是 `powershell` |

**脚本在两个版本下都要能跑。** 先用自带的 5.1 跑一遍（那是别人机器上的默认），
有条件再用 7 跑一遍。

### 4.1 `scripts\probe-env.ps1`

```powershell
powershell -ExecutionPolicy Bypass -File scripts\probe-env.ps1
```

**期望**：输出操作系统 / 架构 / 默认网卡与 IP / 公网 IP / 监听端口 / 磁盘内存 /
反向代理痕迹 / 电源与睡眠 / 自动登录状态，末尾是「需要你决定的」清单。

- **判定**：出口 IP 与浏览器查的一致；网卡 IP 是 `192.168.x.x`，不是 `169.254.x.x`（那是没拿到租约）
- **常见失败**：`Get-NetRoute` 在精简版系统上不存在 → 用 `route print 0.0.0.0` 手动看
- **副作用**：加 `-Write` 会把探测到的值写回 `homelab.env`（原文件会留 `.bak`）

### 4.2 `scripts\render-templates.ps1`

```powershell
powershell -ExecutionPolicy Bypass -File scripts\render-templates.ps1
```

**期望**：在 `C:\ProgramData\homelab\gateway\` 下生成三个文件。

- **判定**：`nginx-gateway.conf` 里 `server_name` 是你的域名；
  `ssl_certificate` 是 `/etc/letsencrypt/live/<域名>/fullchain.pem`——
  **容器内路径，不是宿主路径**，填成宿主路径 nginx 起不来
- **常见失败**：模板文件被记事本另存过 → 变成 ANSI → 占位符 `@@DOMAIN@@` 匹配不上

### 4.3 `scripts\prereq-check.ps1`

```powershell
powershell -ExecutionPolicy Bypass -File scripts\prereq-check.ps1
```

**期望**：markdown 三段——A 类自检表 / B 类待用户配合 / C 类降级方案。

- **判定**：Docker 那行是 ✅；B 段里不该出现你已经提供了的东西
- **常见失败**：`-Write` 写的清单路径下有同名目录 → 先删旧文件

### 4.4 `scripts\verify-home-path.ps1`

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

### 4.5 `templates\lan-dns\install-windows.ps1`

**必须管理员权限**（53 是特权端口）：

```powershell
powershell -ExecutionPolicy Bypass -File templates\lan-dns\install-windows.ps1 `
  -HostsFile C:\ProgramData\homelab\config\lan-dns.hosts `
  -Upstream "223.5.5.5:53,119.29.29.29:53"
```

**期望**：任务计划程序里出现 `Homelab LanDns`，状态「正在运行」。

**判定**（打开任务计划程序逐项看）：

- [ ] 触发器是「**计算机启动时**」，不是「登录时」——注册错了就是重启后没人登录就不起
- [ ] 勾了「**不管用户是否登录都运行**」——没勾的话注销一次就没了
- [ ] 「如果任务失败，按每 1 分钟重新启动」勾上
- [ ] 日志文件在 `C:\ProgramData\homelab\logs\lan-dns.log`

**功能验证**（在**另一台**局域网设备上做，不要在本机）：

```powershell
nslookup home.example.com 192.168.1.12     # 应返回你的内网 IP
nslookup zzz-nonexistent-homelab-test.invalid 192.168.1.12   # 应 NXDOMAIN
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

跑完之后把结果贴进 issue 或 PR：

```
$ bash scripts/verify-ps-syntax.sh
结果: 5 个文件, 失败 0

$ bash scripts/verify-ps-parity.sh
两份产物完全一致

$ powershell -ExecutionPolicy Bypass -File scripts\verify-home-path.ps1
  OK   ...
  FAIL ...
结果：1 项失败，2 项待验证
```

Windows 版本号（`$PSVersionTable.PSVersion`）和系统版本也一并贴上——
同一个脚本在 5.1 和 7 上行为不同是常事。

---

## 相关

- [验收方法论](verification.md) —— 证据链与 L0–L5 的定义
- [macOS / Windows 落地对照](os-setup.md) —— 每个平台怎么装、怎么注册服务
- [踩坑库](pitfalls.md) —— 按现象定位
