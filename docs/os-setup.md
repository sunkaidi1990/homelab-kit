# macOS / Windows 落地对照

> 架构层面的东西与操作系统无关；这一页只列**必须按平台换掉的部分**。
> 所有命令都假定 `homelab.env` 已经填好并 `source` 过。

---

## 速查表

| 事项 | macOS | Windows |
|---|---|---|
| Docker CLI 路径 | `/Applications/Docker.app/Contents/Resources/bin/docker` | `"C:/Program Files/Docker/Docker/resources/bin/docker.exe"` |
| Docker 编排 | `docker compose`（v2 插件） | `docker compose`（v2 插件） |
| 宿主机访问容器内服务 | `host.docker.internal` | `host.docker.internal` |
| 禁止睡眠 | `sudo pmset -a sleep 0` | `powercfg /change standby-timeout-ac 0` |
| 断电自动开机 | `sudo pmset -a autorestart 1` | BIOS 里设 *Restore on AC Power Loss* |
| 自动登录 | `defaults write /Library/Preferences/com.apple.loginwindow autoLoginUser -string <用户>` | `netplwiz` 勾选，或注册表 `AutoAdminLogon` |
| 全盘加密 | FileVault | BitLocker |
| 注册系统服务 | launchd（plist） | 任务计划程序 / Windows 服务 |
| 绑定 53 端口 | root LaunchDaemon | 以管理员运行的计划任务 |
| MySQL 原生安装 | 官方 tar 包 + LaunchAgent | 官方 zip 包 + `mysqld --install` |
| 路径分隔符 | `/` | `\` 或 `/`（Node/PowerShell 都吃 `/`） |
| 路径大小写 | 默认不敏感 | 默认不敏感，但容器内 Linux 敏感 |

---

## 1. Docker

### macOS

Docker Desktop 的 CLI **不在系统 PATH 里**，脚本里必须写绝对路径：

```bash
DOCKER_BIN=/Applications/Docker.app/Contents/Resources/bin/docker
```

### Windows

```powershell
$DOCKER_BIN = "C:/Program Files/Docker/Docker/resources/bin/docker.exe"
```

### 两边都适用的坑

- **桌面版 Docker 是 GUI 应用**：没有登录会话就不会启动。
  「开机自启」的第一层是自动登录，不是 Docker 设置。
- **`host.docker.internal` 原生可用**（Docker Desktop for macOS / Windows 都一样）。
  只有 Linux 版 Docker Engine 才需要 `extra_hosts: ["host.docker.internal:host-gateway"]`。
- **单文件 bind mount 改完可能不生效**：宿主侧原地改写后，容器里可能仍是一份半截的旧副本。
  判定方法是比较行数，唯一可靠的修法是**重建容器**：

  ```bash
  $DOCKER exec homelab-gateway wc -l /etc/nginx/nginx.conf
  wc -l ./nginx-gateway.conf     # 两个数不一致 = 容器看到的是坏的
  $DOCKER compose up -d --force-recreate gateway
  ```

  改配置前先在一次性容器里 `nginx -t` 预校验，把语法错误挡在重建之前。

---

## 2. 电源与睡眠

服务器被睡眠打断是最常见的一类「半夜全家不可用」。

### macOS

```bash
sudo pmset -a sleep 0 displaysleep 10 disksleep 0
sudo pmset -a autorestart 1
```

查是不是有别的进程在顶着睡眠（IDE、远程控制软件常挂 `NoIdleSleepAssertion`）：

```bash
pmset -g assertions
```

### Windows

```powershell
powercfg /change standby-timeout-ac 0
powercfg /change hibernate-timeout-ac 0
powercfg /change monitor-timeout-ac 10
```

查是谁在顶：

```powershell
powercfg /requests
```

> 顶睡眠断言的那个进程一退，机器就睡，外网入口全断。
> 这是「半夜之后外网全断」的第一嫌疑。

---

## 3. 自动登录

**它不是可选项，是前置条件**：Docker Desktop 是 GUI 应用，不登录就不会启动；
用户级的自启项（DDNS、端口自愈、证书续期、对象存储）在 macOS 上同样是
「用户级 LaunchAgent」，不登录就不加载。

**但自动登录 ≠ 无人值守。** 全盘加密（FileVault / BitLocker）开着时，
开机先停在磁盘解锁界面，操作系统根本没起来、没有网络，
SSH 和远程控制全都连不上，必须有人到机器前输密码。
解锁之后通常还要再输一次登录密码。

| | 全盘加密 关 | 全盘加密 开 |
|---|---|---|
| 断电恢复 | 自动登录后自动恢复 | **做不到**，必须现场输密码 |
| 代价 | 磁盘明文，机器被拿走凭据可读 | 需要人在现场 |

要在文档和汇报里如实说明这一条，不要拿「自动登录 + 断电自动开机」
当无人值守方案。

### macOS

```bash
sudo defaults write /Library/Preferences/com.apple.loginwindow autoLoginUser -string <用户名>
```

### Windows

`netplwiz` 取消勾选「必须输入密码」并填两项密码；或写注册表：

```
HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon
  AutoAdminLogon = 1
  DefaultUserName = <用户名>
  DefaultPassword = <密码>      ← 密码以明文存在注册表里
```

---

## 4. 注册系统服务

### macOS：launchd

用户级（不登录不加载）放 `~/Library/LaunchAgents/`，
系统级（开机就加载，需要 root）放 `/Library/LaunchDaemons/`。

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>Label</key><string>com.example.homelab.mydaemon</string>
    <key>ProgramArguments</key>
    <array>
        <string>/absolute/path/to/daemon</string>
        <string>--flag</string>
        <string>value</string>
    </array>
    <key>RunAtLoad</key><true/>
    <key>KeepAlive</key>
    <dict><key>SuccessfulExit</key><false/></dict>
    <key>ThrottleInterval</key><integer>10</integer>
    <key>StandardOutPath</key><string>/var/log/example.log</string>
    <key>StandardErrorPath</key><string>/var/log/example.err</string>
</dict>
</plist>
```

加载与检查：

```bash
plutil -lint ~/Library/LaunchAgents/com.example.homelab.mydaemon.plist
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.example.homelab.mydaemon.plist
launchctl list | grep com.example.homelab.mydaemon   # 第一列是 PID，不是 - 才算起来
launchctl kickstart -k gui/$(id -u)/com.example.homelab.mydaemon
```

坑：

- `launchctl list` 显示 `-` = plist 写了但**没 bootstrap**。
- `KeepAlive.SuccessfulExit=false` 的语义：崩溃自动拉起，
  但正常退出（0）**不会偷偷复活**，便于维护。
- 不要给服务加 `--daemonize`：launchd 要前台进程，守护化会让它以为秒退并反复拉。
- **已经在手敲运行的进程不能直接 bootstrap**——第二个实例会抢同一个端口，
  错误日志一片。正确顺序是：先正常关掉旧进程，再 bootstrap。

### Windows：任务计划程序

用 XML 模板导入最省事（见 `templates/services/`）：

```powershell
Register-ScheduledTask -Xml (Get-Content .\mydaemon.xml) -TaskName "Homelab MyDaemon"
```

关键设置：

- 触发器：**计算机启动时**（不是登录时）
- 勾选「不管用户是否登录都运行」（Run whether user is logged on or not），
  勾了会要求存凭据
- 勾选「如果任务失败，按每 1 分钟重新启动」

也可以注册成 Windows 服务（更适合长期运行的后端）：

```powershell
sc.exe create HomelabMyDaemon binPath= "C:\ProgramData\homelab\mydaemon.exe --flag" start= auto
```

Windows 上没有 `launchctl kickstart` 的等价物，用：

```powershell
Restart-ScheduledTask -TaskName "Homelab MyDaemon"
```

---

## 5. 分流 DNS（需要绑 53 端口）

53 是特权端口，两个平台都得提权。

### macOS

装成 root LaunchDaemon：

```bash
sudo sh ./install-macos.sh
```

### Windows

以管理员身份运行计划任务，或用 NSSM 把二进制注册成服务：

```powershell
nssm install HomelabLanDns "C:\ProgramData\homelab\lan-dns.exe" -listen :53 -hosts "C:\ProgramData\homelab\config\lan-dns.hosts"
nssm set HomelabLanDns AppExit Default Restart
nssm start HomelabLanDns
```

> Go 源码是跨平台的，`GOOS=windows GOARCH=amd64 go build` 即可，
> 业务逻辑一行不用改。

---

## 6. MySQL

### macOS

官方 tar 包没有安装程序，要自己装并托管：

```bash
mysqld --initialize-insecure --basedir=$MYSQL_HOME --datadir=$HOMELAB_ROOT/data/mysql
```

再写一个 LaunchAgent 拉起它（模板见 `templates/services/`）。
注意 `KeepAlive.SuccessfulExit=false`，以及**不要**加 `--daemonize`。

### Windows

官方 zip 版可以直接注册成系统服务（开机自启，白送）：

```powershell
& "$env:MYSQL_HOME\bin\mysqld.exe" --install MySQL --defaults-file="$env:HOMELAB_ROOT\config\my.ini"
Start-Service MySQL
```

---

## 7. 证书签发

`acme.sh` 是 shell 脚本，macOS / Linux 直接跑；
**Windows 上需要在 WSL 或 Git Bash 里跑**，签发结果再拷回 Windows 给 nginx 用。

```bash
# DNS-01（80/443 不通时唯一可行方案）
export CF_Token="xxxx"
export CF_Account_ID="yyyy"
acme.sh --issue --dns dns_cf -d "$DOMAIN" --keylength ec-256
```

其他 DNS 服务商见 `acme.sh/dnsapi/`：`dns_ali`、`dns_dp`、`dns_gandi`、
`dns_tencent`、`dns_namesilo` 等。

坑：

- **acme.sh 在「证书已存在且未到续期时间」时返回退出码 2，不是失败**。
  脚本里写 `|| exit 1` 会误判成签发失败。
- 换证书后要重载 nginx：`$DOCKER exec homelab-gateway nginx -s reload`。

---

## 8. 防火墙

### macOS

应用防火墙默认不拦入站，但 Docker 会自己往防火墙里塞规则。
如果发现某个端口从局域网访问不到，先看：

```bash
/usr/libexec/ApplicationFirewall/socketfilterfw --getglobalstate
```

### Windows

Docker Desktop 会提示「需要防火墙例外」，同意即可。
手动加规则：

```powershell
New-NetFirewallRule -DisplayName "homelab gateway https" -Direction Inbound -Protocol TCP -LocalPort 9443 -Action Allow
```

> **只放行网关那一个端口**。后端容器不要发布到 `0.0.0.0`，
> 否则局域网里所有设备（包括访客手机和 IoT）都能直连后端，绕过网关的所有规则。

---

## 9. 路径与大小写

- **Windows 上用正斜杠 `/`**：Node、PowerShell、Python 都接受，
  比 `\` 少一层转义麻烦。写进 compose 的 volume 路径尤其要小心 `\`。
- **容器内是 Linux，路径大小写敏感**。宿主上 `App/` 和 `app/` 是同一个目录，
  挂进容器后是两个。mount 的路径务必和镜像里的一致。
- **Windows 上 `C:/ProgramData/homelab`** 是个好选择：所有用户可读、
  不在用户目录下（不会随账号重建而丢）、不参与 OneDrive 同步。

---

## 10. 各平台特有的坑速查

### macOS

- 残留的网卡别名地址（`ifconfig en0 -alias` 的残留）不会被 DHCP 续租清掉，
  系统会优先用它、又找不到对应网关，于是菜单栏图标变成异常状态。
  清理：`sudo ifconfig en0 -alias <残留IP>`，然后必要时 `sudo ipconfig set en0 DHCP`。
- `networksetup -getairportnetwork` 在没有「位置」权限时会脱敏，
  谎报「未连接到无线网络」。用 `system_profiler SPAirPortDataType` 看真实状态。
- 图形界面启动的进程环境里**没有 `TERM`**。某些 CLI（Tailscale 的 macOS 版就是）
  缺 `TERM` 时不去连本地守护进程，而是尝试拉起 GUI 并失败——
  调用方就看到「服务没运行」。子进程环境里显式补上 `TERM=xterm-256color` 即可。
- 用 Swift `Process` 调外部命令时：**先读 stdout 到 EOF 再 `waitUntilExit()` 且没有超时**
  会永久挂起；stdout 和 stderr 必须**并发读**，否则任一管道写满 64KB 就互相死锁。

### Windows

- Docker Desktop 的 Linux 容器模式下，容器内 `127.0.0.1` 是容器自己，
  访问宿主服务必须用 `host.docker.internal`。
- 计划任务里跑相对路径脚本，工作目录不是脚本所在目录。命令行里写绝对路径。
- 文件名不能包含 `: * ? " < > |`，容器名和卷名也要避开。
- WSL 里的 `localhost` 转发和 Hyper-V 的动态 IP 在不同版本上行为不一致，
  验收脚本里别假设某个具体 IP。
