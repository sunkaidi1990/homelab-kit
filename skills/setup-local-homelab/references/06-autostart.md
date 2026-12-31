# 06 · 开机自启与电源

> 中文 · [English](06-autostart.en.md)

> 自启有四层依赖。**缺一层就全断**，而且失败方式各不相同。

---

## 四层模型

```
① 自动登录（GUI 会话）
   └─ ② 运行时自启（Docker Desktop / Docker Engine）
        └─ ③ 容器 restart policy（unless-stopped）
             └─ ④ 非容器宿主服务（MySQL / 分流 DNS / DDNS / 证书续期）
```

**只修 ②③④ 而不修 ①，断电重启后依然是全家不可用。**

Docker Desktop 是 GUI 应用，**没有登录会话就不会启动**。
macOS 上用户级的 `~/Library/LaunchAgents/`（DDNS、端口自愈、证书续期、
对象存储、Tailscale）**不登录就不加载**。

Windows 上同理：Docker Desktop 需要登录，计划任务里的
「不管用户是否登录都运行」才能在无人登录时也起来。

---

## 体检（先查，别猜）

```bash
# ① 自动登录
defaults read /Library/Preferences/com.apple.loginwindow autoLoginUser 2>&1 | head -2
ls /etc/kcpassword 2>&1 | head -1          # 有这个文件说明设过自动登录

# 断电后是否自动开机
pmset -g custom | grep -E "autorestart"     # 0 = 不会自动开机

# ① 的前置：全盘加密
fdesetup status | head -1                  # FileVault Enabled = On

# 默认路由走的是有线还是 Wi-Fi
route -n get default | grep interface

# ② Docker 自启（注意是 settings-store.json，不是 settings.json）
grep -o '"AutoStart": *[a-z]*' \
  ~/Library/"Group Containers/group.com.docker/settings-store.json"

# ③ 有没有漏网的容器
DOCKER=/Applications/Docker.app/Contents/Resources/bin/docker
for c in $($DOCKER ps -aq); do
  $DOCKER inspect -f '{{.Name}} {{.HostConfig.RestartPolicy.Name}}' "$c" |
    awk '$2 !~ /unless-stopped|always/'
done

# ④ 宿主进程归谁管：launchctl 里没有它 = 手敲起来的，重启即丢
launchctl list | grep -iE "homelab|docker|tailscale|cloudflared"
lsof -nP -iTCP:3306 -sTCP:LISTEN | head -3

# 睡眠
pmset -g custom | grep sleep                # 不是 0 就有人会睡
pmset -g assertions                         # 谁在顶 NoIdleSleepAssertion
```

Windows 对应：

```powershell
Get-NetTCPConnection -State Listen | Where-Object LocalPort -eq 3306
powercfg /requests                           # 谁在顶睡眠
Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon' |
  Select-Object AutoAdminLogon, DefaultUserName
```

---

## 各层修法

### ① 自动登录

**先说清代价**：任何物理接触这台机器屏幕的人都能直接进桌面——
凭据、`.ssh`、token、浏览器会话全在里面。

**更要紧的是全盘加密的边界**：

| | 全盘加密 关 | 全盘加密 开 |
|---|---|---|
| 断电后自动恢复 | 可以 | **做不到** |
| 磁盘被拿走 | 凭据可读 | 凭据不可读 |

FileVault / BitLocker 开着时，开机停在磁盘解锁界面，
**操作系统根本没启动、没有网络**，SSH 和远程控制全都连不上，
必须有人到机器前输密码。解锁之后通常还要再输一次登录密码。

> **这是取舍，不是单纯的「更好」。**
> 要无人值守就得关全盘加密（磁盘明文）；要数据安全就接受必须现场解锁。
> 汇报时如实说明，**不要把「自动登录 + 断电自动开机」说成无人值守方案**。

macOS：
```bash
sudo defaults write /Library/Preferences/com.apple.loginwindow autoLoginUser -string <用户名>
```

Windows：`netplwiz` 取消勾选「必须输入密码」；或注册表
`HKLM\SOFTWARE\Microsoft\Windows NT\CurrentVersion\Winlogon`
的 `AutoAdminLogon=1`、`DefaultUserName`、`DefaultPassword`
（**密码以明文存在注册表里**）。

### ② 运行时自启

- macOS：Docker Desktop → Settings → General → *Start Docker Desktop when you sign in*
- Windows：Docker Desktop → General → 同名开关

**注意退出时回写**：Docker Desktop 退出时会用内存里的配置回写
`settings-store.json`，所以**以 GUI 勾选为准**，
事后要确认 `AutoStart` 还是 `true`。

### ③ 容器 restart policy

compose 里每个服务都加：

```yaml
restart: unless-stopped
```

`no` / `never` 的容器重启后不会自己起。

### ④ 宿主服务

每个非容器服务都要有一个管理器条目。

**macOS**：用户级放 `~/Library/LaunchAgents/`，
需要 root 的（分流 DNS）放 `/Library/LaunchDaemons/`。

```bash
plutil -lint ~/Library/LaunchAgents/com.example.homelab.mydaemon.plist
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.example.homelab.mydaemon.plist
launchctl list | grep com.example.homelab.mydaemon   # 第一列是 PID，不是 - 才算起来
launchctl kickstart -k gui/$(id -u)/com.example.homelab.mydaemon
```

**Windows**：任务计划程序，触发器「计算机启动时」，
勾「不管用户是否登录都运行」，失败后每 1 分钟重试。

```powershell
Register-ScheduledTask -Xml (Get-Content .\mydaemon.xml) -TaskName "Homelab MyDaemon"
Restart-ScheduledTask -TaskName "Homelab MyDaemon"
```

---

## 常见坑

### 服务管理器里显示 `-`

plist/任务写了但**没执行加载命令**（坑 34）。

### 数据库起了又退，日志反复报端口被占

**已经在手敲运行的实例还活着**，管理器又拉了一个，两个抢同一个端口。

正确顺序（会有约 10 秒不可用）：

```bash
# 先正常关掉旧进程
mysqladmin --socket=<socket> -uroot shutdown
# 再让管理器接管
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.homelab.mysql.plist
```

反过来做会留下一个占着端口的孤儿实例，日志一片 bind 失败（坑 33）。

### 睡眠策略

**关睡眠**：macOS `sudo pmset -a sleep 0`；
Windows `powercfg /change standby-timeout-ac 0`。

**但要注意睡眠断言**：IDE、远程控制软件常挂 `NoIdleSleepAssertion`，
**那个进程一退机器就睡**，外网入口全断（坑 35）。
「半夜之后外网全断」的第一嫌疑。

### Docker 界面打不开但容器全在跑

**GUI 假死**，不是事故。先分层确认服务没挂，再判断 dashboard：

```bash
pgrep -f "Helper (Renderer)"     # 空 = 页面进程没了 = GUI 假死
```

修法代价从小到大见 `docs/pitfalls.md` 坑 36。

---

## 真实验证

**配置都对不代表重启后能用。**

挑一个不影响家人的时间点**真重启一次**，全程不碰键盘，
10 分钟后从**家里以外**打公网入口。

起不来就按四层从上往下查：

```bash
launchctl print gui/$(id -u)/com.homelab.mysql
docker logs <container>
tail -50 $HOMELAB_ROOT/logs/mysqld.err
```

Windows：

```powershell
Get-ScheduledTaskInfo -TaskName "Homelab MyDaemon"
Get-WinEvent -LogName System -MaxEvents 50
```
