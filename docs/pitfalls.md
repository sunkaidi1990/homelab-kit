# 踩坑库

> 每一条都是真实踩过的故障，写清楚**现象、根因、怎么判定、怎么修**。
> 格式固定，方便 Agent 直接检索。

---

## 一、网络与 DNS

### 1. Docker 不转发局域网来源的 UDP

**现象**：容器里的 DNS 服务配置全对、监听 `0.0.0.0:53`、
宿主机 `dig @127.0.0.1` 也能解析，但**家里任何设备都解析不了**，
换 5G 就能用。不报任何错。

**根因**：Docker Desktop 的端口转发器对 **TCP** 能转发局域网来源，
对 **UDP 不转发**。容器化 dnsmasq 收不到家里设备的查询。

**判定**：
```bash
# 宿主机自己 dig 得到答案，但日志里没有局域网设备的查询
grep 'from 192\.168\.0\.' /var/log/lan-dns.log | grep -v 'from <本机IP>:'
# 空的 → 局域网设备从来没到过这台 DNS
```

**修法**：**家里设备要用的服务一律上宿主机**（root LaunchDaemon / Windows 服务），
不要放 Docker。

---

### 2. 自写 DNS 应答被解析器判成 malformed

**现象**：手机直接解析失败，桌面 `dig` 却正常。

**根因**：`dig` 宽容，浏览器的 stub resolver 和 Go 的解析器不宽容。
带 EDNS OPT 的查询 `ARCOUNT=1`，自造应答里没把 NSCOUNT/ARCOUNT 清零。

**修法**：应答里把 `out[8..9]`（NSCOUNT）和 `out[10..11]`（ARCOUNT）清零。

---

### 3. 自写 DNS 返回 `opcode: RESERVED8`，严格客户端直接丢包

**现象**：DNS 应答回来了，但客户端当无效包丢掉，表现为「一直转圈」。

**根因**：把 RD 位当成了 `0x40` 写进了 octet2。
`out[2]` 是 `QR(0x80) | opcode(0x78) | AA(0x04) | TC(0x02) | RD(0x01)`，
**RD 是 `0x01`**。`0x40` 是 opcode 区里的保留位。

**修法**：只改 QR（`out[2] |= 0x80`）和 RA（`out[3] |= 0x80`），
其余位原样保留，别碰 opcode 那几位。

---

### 4. 宿主机 `dig @自己的LANIP` 53 端口不应答

**现象**：本机用局域网地址查自己的 DNS 查不到，换 `127.0.0.1` 就行。

**根因**：本机 → 自身 LAN IP 的转发路径问题。

**重要**：**这不代表局域网设备不通**。改路由器 DNS 前必须用真实设备验证，
别因为本机查不通就判定服务有问题。

---

### 5. 光猫（ONT）不支持 NAT 回环

**现象**：家里设备访问自家公网 IP 映射的端口超时，外网访问正常。

**根因**：双重 NAT，光猫不做 hairpin NAT。

**修法**：分流 DNS——让家里设备把域名解析成局域网 IP。
见坑 1。

---

### 6. 查到的公网 IP 打不通

**现象**：DNS 记录指向一个 IP，但那个 IP 不是你家的。

**根因**：某些线路的境外出口走透明代理，源 IP 显示的是代理地址。

**判定**：用境内服务查（`myip.ipip.net`、`ip.3322.net`），
或者直接读光猫 / ONT 的 WAN 口信息。**不要信境外查 IP 服务。**

---

### 7. 路由器「WAN 口首选 DNS」填局域网 IP 存不进去

**根因**：部分家用路由器固件禁止 WAN DNS 与 LAN 网段同网段。

**修法**：只改 DHCP 服务器的 DNS 字段，别碰 WAN 口 DNS。

---

### 8. 改了路由器 DHCP 的 DNS，设备还是用旧的

**根因**：DHCP 租期 120 分钟，设备要续租才拿到新 DNS。

**修法**：手机上关开一次 Wi-Fi 强制续租。

---

### 9. 双 NAT 下端口映射只做了一层

**现象**：外网打不开，路由器后台规则看起来是对的。

**根因**：光猫也在做 NAT，路由器的映射目标在光猫那一层不可达。

**修法**：**光猫和路由器两层都要配**。常见做法是在光猫上把入站端口
DMAT 到路由器，再由路由器映射到内网机器。

---

### 10. 端口转发写死内网 IP，DHCP 漂移后彻底失效

**现象**：某次断电重启后，公网入口和内网入口全断，但服务本身完全正常。

**根因**：路由器的端口转发规则写死了内网 IP（如 `192.0.2.11`），
而 DHCP 在断电重启后给这台机器分了另一个地址（如 `192.0.2.12`）。
规则还在，指向的却已经不是这台机器。

**判定**：
```bash
ipconfig getifaddr en0    # 当前实际地址
```
跟路由器的端口转发目标、DHCP 静态绑定三处比对。

**修法（按优先级）**：
1. 在路由器上给这台机器设 **DHCP 静态绑定**（MAC → 固定 IP），从根上消除漂移；
2. 端口转发目标也用同一个静态 IP；
3. 或者把转发规则改走路由器的 UPnP / 自动化接口，按当前 IP 动态更新；
4. 再加一条 IP 变化后自动重写转发规则的自愈脚本。

> **注意**：Wi-Fi 的「私有 Wi-Fi地址（随机 MAC）」会让 MAC 本身变成随机值，
> 静态绑定就绑不住了。要保留静态绑定就必须把随机 MAC 关掉，
> 代价是牺牲一点隐私（macOS 会显示「隐私警告」，那是预期的）。

---

---

## 二、网关与 nginx

### 11. 改了挂载的 nginx 配置文件，容器里还是旧的

**现象**：宿主文件已经改了，容器里 `wc -l` 却少了十几行，
停在半个词上（`ssl_sessio`），`nginx -t` 报 `unexpected end of file`，
而行号指向一行根本没坏的内容。

**根因**：Docker Desktop 上**单个文件**的 bind mount 与目录挂载行为不同。
目录挂载实时同步，单文件挂载在宿主侧原地改写后，容器里可能仍是一份半截的旧副本。
`cp` 到新文件再 `mv` 覆盖（换 inode）也**没用**。

**判定**（别猜，直接比行数）：
```bash
$DOCKER exec homelab-gateway wc -l /etc/nginx/nginx.conf
wc -l ./nginx-gateway.conf
```

**修法**：**重建容器**让挂载重新建立。
```bash
$DOCKER compose up -d --force-recreate gateway
```
重建后先 `nginx -t` 确认读到的是完整文件。代价是网关短暂中断几秒，
所以改配置前先在一次性容器里 `nginx -t` 预校验。

---

### 12. 网关 404 或路径重复

**根因**：`proxy_pass` 尾部斜杠与后端有没有 context-path 没对上。

| 后端情况 | location | proxy_pass | 效果 |
|---|---|---|---|
| 自带 context-path（如 `/api`） | `location /app`（无尾斜杠） | `proxy_pass http://upstream;`（**无尾斜杠**） | 前缀原样透传 |
| 没有 context-path | `location /app/`（**有尾斜杠**） | `proxy_pass http://upstream/;`（**有尾斜杠**） | 前缀被剥掉 |

**两个斜杠必须同时有或同时没有。**
`proxy_pass` 带 URI 部分时，nginx 用它替换掉匹配到的 location 前缀；
只给 `proxy_pass` 加尾斜杠而 location 不带，前缀替换后会多出一个斜杠：

```
/app/api/hello  ->  后端收到 //api/hello   （后端通常不认，直接 404）
```

**判定**：让后端回显它收到的路径（`$request_uri`），看双斜杠在不在。

**修法**：跟后端实际配置对上，不要凭猜。

---

### 13. nginx 绝对重定向把端口丢了

**现象**：浏览器访问 `https://host:9443/app` 被跳到 `https://host/app`，
然后卡住。

**根因**：nginx 的 301/308 绝对重定向会丢掉非标准端口。

**修法**：对外路径用 `location = /prefix` + `location /prefix/` 两条都写，
**不要 301 到带斜杠的版本**。

---

### 14. 改路径前缀后，浏览器用缓存里的旧 301

**现象**：已经改了配置，浏览器还是跳老地方。

**根因**：301/308 默认会被浏览器长期缓存。

**修法**：登录态相关的路径显式关缓存：
```nginx
proxy_hide_header Cache-Control;
add_header Cache-Control "no-store" always;
```

---

### 15. AI 流式接口看起来卡死

**现象**：逐字返回的接口，前端一直转圈，最后一次性出全部内容。

**根因**：nginx 默认 `proxy_buffering on`，把回答攒到结束才吐。

**修法**：
```nginx
proxy_buffering off;
proxy_cache off;
chunked_transfer_encoding off;
proxy_read_timeout 300s;
```

**验收不能只看状态码，要看首字节时间**：真流式应该是首字节几十毫秒、
之后持续增量、总耗时等于模型生成耗时。如果首字节时间等于总耗时，说明还在缓冲。

---

### 16. WebSocket 把普通请求也当成升级

**根因**：直接写 `proxy_set_header Connection "upgrade"`。

**修法**：用 map，httpt 层的 `map` 提供变量：
```nginx
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}
```
然后 `proxy_set_header Connection $connection_upgrade;`

---

---

## 三、证书与 DNS 记录

### 17. acme.sh 莫名失败退出

**现象**：续期脚本报错退出，但证书其实已经是最新的。

**根因**：acme.sh 在「证书已存在且未到续期时间」时返回**退出码 2**，
不是失败。

**修法**：不要写 `|| exit 1`，显式区分 0 和 2。

---

### 18. 切 A 记录被挡

**现象**：想在同一个域名上加 A 记录，DNS 服务商报错。

**根因**：已有一个同名 CNAME（指向隧道）。DNS 记录是**类型替换**，
同名 CNAME 必须**先删**再写 A。

**修法**：删掉 CNAME → 等 TTL 过期 → 写 DNS-only 的 A 记录。

---

### 19. Cloudflare 边缘不代理 9443

**现象**：域名切到 DNS-only 的 A 记录后，走 443 访问不通，
走 9443 反而正常。

**根因**：Cloudflare 边缘只代理标准端口。9443 必须 DNS-only 直连。

**修法**：「橙云 CNAME → 隧道」和「DNS-only A → 公网 IP」
**在同一域名下互斥**，二选一。

---

### 20. 切 DNS 后所有旧客户端全挂

**现象**：换了域名记录，家里所有人的 App 同时连不上。

**根因**：客户端地址写的是 `https://domain:9443`，
域名含义变了（从隧道 CNAME 变成 A 记录）但旧包不会更新。

**修法（顺序不能反）**：
1. 先出新包（base URL 指向新地址）；
2. 等用户装完；
3. 再切 DNS 记录。

过渡期想保住老包，就额外留一条老入口，确认没人用旧包再拆。

---

---

## 四、存储

### 21. 容器里访问宿主机的服务不通

**根因**：容器里 `127.0.0.1` 是容器自己，不是宿主机。

**修法**：用 `host.docker.internal`。
Docker Desktop（macOS / Windows）原生可用；
Linux 版 Docker Engine 需要 `extra_hosts: ["host.docker.internal:host-gateway"]`。

---

### 22. S3 客户端直连对象存储返回 403

**现象**：请求到了、也要求鉴权，但用原来的 SDK 就是通不过。

**根因**：签名方式不兼容。SeaweedFS 只实现 SigV2 / SigV4，
**不支持阿里云 OSS 的 V1（HMAC-SHA1）签名**。

**修法**：换 S3 SDK（boto3 / aws-sdk-java v2），region 填 `us-east-1`，
addressing style 用 `path`。

---

### 23. 对象存储的端口其实监听了所有网卡

**现象**：S3 端点从局域网其他机器也能连上，只有凭据挡着。

**根因**：`weed mini -ip=127.0.0.1` **只改对外声明的地址**，
实际 bind 所有网卡。

**修法**：在防火墙上限制来源 IP，不要指望启动参数。

---

### 24. 从 OSS 迁到本地后文件对不上

**判定**：逐行比对磁盘文件的 sha256 与数据库里记录的 sha256。

**修法**：迁移分两段，中间用对象存储承接：
`OSS --(oss2 读 → S3 SDK SigV4 写)--> S3 --(按 objectKey 落盘 + sha256 对账)--> 本地磁盘`。
objectKey 规则要保持一致，迁过去的文件才能被应用直接认领。

---

---

## 五、运行时与系统

### 25. 图形界面启动的进程调 Tailscale CLI 失败

**现象**：终端里 `tailscale status` 正常，
GUI 应用（SwiftUI 应用、LaunchAgent、后台任务）里调用却报
「Tailscale GUI failed to start」，调用方就认为「Tailscale 没运行」。

**根因**：macOS 的 Tailscale CLI 在缺少 `TERM` 环境变量时，
**不去连接本地守护进程，而是尝试拉起 GUI 并失败**。
GUI 应用由 LaunchServices/Finder 启动，环境里没有 `TERM`；终端永远有。

**修法**：子进程环境里显式补上：
```swift
if (env["TERM"] ?? "").isEmpty { env["TERM"] = "xterm-256color" }
```

**验证方法**（不要用终端里的 `open` 验证，那会把终端的 `TERM` 传进去）：
```bash
env -u TERM open /Applications/YourApp.app
ps -Eww -p <pid> | tr ' ' '\n' | grep -c '^TERM='   # 应该是 0
```

---

### 26. Swift `Process` 永久挂起 / 管道死锁

**现象**：调外部命令的函数永远不返回。

**根因**（两个独立问题）：
1. **先读 stdout 到 EOF、再 `waitUntilExit()`，且没有超时**——
   如果子进程要写 stderr，stderr 管道写满就阻塞，子进程不退出，stdout 永远不 EOF。
2. stdout 和 stderr **顺序读**而不是并发读——任一管道写满 64KB 就互相死锁。

**修法**：stdout / stderr **并发读**，加看门狗超时，
超时先 `terminate()` 再隔 2 秒 `SIGKILL`。

---

### 27. 菜单栏网络图标变成异常状态，但网络其实通

**现象**：Wi-Fi 图标变成带感叹号/天线形状，系统设置里显示「已连接」。

**根因**：网卡上残留了一个旧的 IP 别名（`ifconfig en0 -alias` 的残留）。
DHCP 续租**不会清掉**它。系统优先用那个旧地址、又找不到对应网关，
于是判定「无 IP 地址」。

**判定**：
```bash
ifconfig en0 | grep 'inet '
```

**修法**：
```bash
sudo ifconfig en0 -alias <残留IP>
# 必要时再让 DHCP 重新申请
sudo ipconfig set en0 DHCP
```

---

### 28. `networksetup -getairportnetwork` 谎报「未连接到无线网络」

**根因**：macOS 在没有「位置」权限时会对 SSID 脱敏，命令返回误导性结果。

**修法**：用 `system_profiler SPAirPortDataType` 看真实状态。

---

### 29. 断电重启后完全起不来

**现象**：机器通电了，但 SSH、远程控制全都连不上，像根本没开机。

**根因**：全盘加密（FileVault / BitLocker）开着，开机停在磁盘解锁界面，
**操作系统根本没启动**，没有网络也没有任何服务。

**修法**：只能现场输密码。**这条不能靠配置绕过。**
要在文档里如实写明：全盘加密开启时，「断电后无人值守恢复」做不到。

---

### 30. 以为开了自动登录就等于无人值守

**根因**：全盘加密开启时，自动登录只省掉第二次输入，
磁盘解锁那步仍然免不掉。

**修法**：汇报时如实说明边界。
「断电后自动开机 + 自动登录」只在**磁盘未加密**时才是真正的无人值守。

---

### 31. 登录了但 DDNS、端口自愈、对象存储都没跑

**根因**：macOS 上用户级 `~/Library/LaunchAgents/` 里的东西，
**不登录就不加载**。

**修法**：开自动登录，或把必须开机就跑的服务搬进 `/Library/LaunchDaemons/`。

---

### 32. 容器一个都没起来

**根因**：没开自动登录 → Docker Desktop 是 GUI 应用，不启动 → 引擎不启动。

**修法**：先开自动登录，再看容器。

---

### 33. 数据库起了又退，日志反复报端口被占

**现象**：日志里反复出现 bind 失败。

**根因**：手敲启动的实例还活着，新的服务管理器又拉了一个，两个抢同一个端口。

**修法**：先正常关掉旧进程，再让服务管理器接管。
顺序不能反——直接让管理器接管会留下一个占着端口的孤儿实例。

---

### 34. 服务管理器里显示 `-`

**根因**：定义文件写了，但**没执行加载命令**。

**修法**：执行加载（macOS: `launchctl bootstrap`；
Windows: `Register-ScheduledTask`），然后确认列表里 PID 不是 `-`。

---

### 35. 半夜之后外网全断

**现象**：早上起来全家服务都访问不了，机器本身还活着。

**根因**（两个都查）：
- 电源策略里睡眠没关；
- 有别的进程（IDE、远程控制软件）挂着 `NoIdleSleepAssertion`，
  **那个进程一退机器就睡**。

**判定**：
```bash
pmset -g custom | grep sleep
pmset -g assertions
```
```powershell
powercfg /requests
```

---

### 36. Docker 界面打不开，但容器全在跑

**现象**：菜单栏图标点了没反应，家人以为全家服务都挂了。

**根因**：Docker Desktop 的 **GUI 假死**。特征是
**没有 Renderer 子进程**（只剩 GPU 和 NetworkService 两个 helper）。

**判定**（先分层确认服务没挂，再判断只是 dashboard 坏了）：
```bash
$DOCKER ps                                  # 容器在不在
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8082/healthz
pgrep -f "Helper (Renderer)"                # 空 = 页面进程没了 = GUI 假死
```

**修法**（代价从小到大）：
| 办法 | 结果 |
|---|---|
| 菜单栏图标 → Dashboard | 走 tray 路径，零风险，值得先试 |
| `open -a Docker` | **实测无效**，卡住的实例不理 |
| `open -n ".../Docker Desktop.app"` | **实测无效**，Electron 单实例锁让第二实例立刻退出 |
| `kill -9 <dashboard pid>` | 只回收 GUI，引擎不受影响，随后 `open -a Docker` |
| `$DOCKER desktop restart` | 引擎级重启，约 15 秒全量自愈，代价是这 15 秒全家不可用 |

**杀 GUI 之前必须确认父子关系**：`com.docker.backend` 是引擎根进程，
GUI 是它的孙子，杀 GUI 不牵连容器。用 `kill -9` 而不是 SIGTERM，
避免走 GUI 自己的退出流程连带停引擎。

---

### 37. 备份传到 NAS 后文件数翻倍

**现象**：NAS 上多出一倍 `._` 旁文件。

**根因**：macOS 的 `bsdtar` 会带 xattr。

**修法**：打包加 `COPYFILE_DISABLE=1 --no-xattrs`。

---

### 38. NAS 备份连不上

**三个独立的坑**：
- DSM 的用户**没有 home 目录**，装不了公钥 → 只能用 expect + 密码；
- DSM 没开 SFTP subsystem → `scp` 必须加 `-O`；
- 异地 NAS 休眠时**家里唤不醒它**（唤醒靠 L2 魔术包，不在同一广播域）→
  备份任务要能重试，不能一次失败就放弃。

---

### 39. `find -newermt` 在 BSD 上不生效

**根因**：BSD 的 `find` 只认带 `T` 的 ISO8601（`2026-11-05T00:00:00`），
`1970-01-01` 那种解析不了。

**修法**：时间戳一律带 `T`。

---

### 40. expect 脚本在子进程已退出后报 `spawn id not open`

**根因**：单独写一句 `expect eof`。

**修法**：把 `expect eof` 写进同一个 expect 块里。

---

### 41. 国内 Docker 镜像源全部失效

**现象**：`docker pull` 直连 Docker Hub 超时，各国内加速器全部 denied。

**修法**：走镜像站中转，或用 `mirrors.aliyun.com` 拉 apk。
注意这是政策/上游变动，不是配置错误。

---

### 42. 云主机上 curl 自己的域名超时

**根因**：云主机的 DNS 解析器没有可用上游。

**修法**：用 `--resolve host:port:ip` 钉住 IP，或直接写 IP。

---

---

## 六、验收

### 43. 「配置正确」不等于「修好了」

**现象**：路由器 DHCP 配好了、容器监听 `0.0.0.0:53`、
文档写完、配置全对——实际链路是断的。

**判定**：配置层和通路层是两件事。验收必须**附一条非本机来源的实测证据**。

**修法**：三层证据，缺一不可：
```
DNS 查询日志（证明设备确实查了）
  → 网关访问日志（证明请求到了，200）
     → 业务数据（证明结果正确）
```

只看配置不算数。只看本机 `curl` 通也不算数。

---

### 44. 本机测公网入口必然超时

**根因**：宿主机首选 DNS 是光猫，域名解析到公网 IP，
而光猫无 NAT 回环。

**修法**：本机测必须钉内网 IP：
```bash
curl -s -o /dev/null -w '%{http_code}\n' \
  --resolve home.example.com:9443:192.0.2.12 \
  https://home.example.com:9443/healthz
```
**真正的公网端到端必须从家里以外的机器打**（另一台云主机、异地 NAS、
手机流量）。家里测不出公网路径。

---

### 45. 改完网络入口不跑验收脚本

**修法**：每次改完网络/入口，跑一次 `scripts/verify-home-path.sh`。
它检查四件事：宿主机分流 DNS、从另一个网络栈探宿主发布端口、
DNS 日志里有没有非本机来源的查询、网关健康。

---

### 46. `nginx -t` 报 `host not found in upstream`

**现象**：预校验命令报错，网关起不来。

```
nginx: [emerg] host not found in upstream "demo-app:8080"
```

**根因**：nginx 在**解析配置时**就要把 upstream 的名字解析成 IP。
预校验容器如果用 `--network none`，容器名当然解析不了——
即使语法完全正确也会报这个错。

**判定**：
```bash
docker run --rm --network none -v "$PWD/nginx-gateway.conf:/etc/nginx/nginx.conf:ro" \
  nginx:alpine nginx -t
```
报错且提示 host not found，就是这个坑（不是语法错）。

**修法**：预校验容器接上共享网络：
```bash
docker run --rm --network homelab-net \
  -v "$PWD/nginx-gateway.conf:/etc/nginx/nginx.conf:ro" \
  -v "$PWD/nginx-gateway-locations.conf:/etc/nginx/gateway-locations.conf:ro" \
  -v "$CERT_DIR:/etc/letsencrypt:ro" nginx:alpine nginx -t
```

**推论**：网关启动时后端容器必须在跑。
后端没起来时，网关也会因为解析不了 upstream 而起不来——
**顺序是：后端先起，网关再起**。

---

### 47. 两条路由共用一个 upstream 名，网关起不来

**现象**：
```
nginx: [emerg] duplicate upstream "demo_app" in /etc/nginx/nginx.conf:46
```

**根因**：生成器按路由行逐条输出 `upstream` 块，
两行路由写了同一个 upstream 名就产生了重复声明。

**判定**：`grep -c "upstream <名字> {" nginx-gateway.conf` 大于 1 就是。

**修法**：同一个 upstream 名只声明一次，多条路由共用它。
（改渲染器时别忘了去重，否则换个人写路由表就会撞上。）

---

### 48. 容器显示 Started 就去验收，其实 nginx 还没 listening

**现象**：`docker compose up -d` 刚返回就 curl，得到「无应答」，
但过两秒再 curl 又好了。

**根因**：`up -d` 只保证容器进程起来了，
nginx 还要读配置、绑端口、起 worker，这中间有个时间差。

**判定**：连着 curl 两次，间隔几秒，第一次失败第二次成功 = 这个坑。

**修法**：验收前先轮询等就绪，别把「刚启动」当成「能服务」：
```bash
for i in $(seq 1 30); do
  curl -fsS --max-time 2 http://127.0.0.1:8082/health && break
  sleep 1
done
```

---

### 49. 容器名撞车：demo 或第二套实例把真实部署挤掉

**现象**：
```
Conflict. The container name "/homelab-gateway" is already in use
```

**根因**：`container_name` 写死，同一台机器上不能有两个同名容器。
端口也会撞。

**判定**：`docker ps -a --filter name=homelab-gateway` 看是不是自己的。

**修法**：容器名和端口都做成可配的（`GATEWAY_CONTAINER_NAME`），
跑第二套实例时错开。**动手前先看 `docker ps` 有没有已经在跑的东西。**

---

## 七、Windows 专属

### 50. Windows PowerShell 5.1 上空路径参数会把整个脚本带崩

**现象**：
```powershell
powershell -ExecutionPolicy Bypass -File scripts\prereq-check.ps1
# 只打印一行退出码 1，什么都没打印，看不出哪一步炸了
```

**根因**：5.1 的 `Test-Path -LiteralPath ""` 会抛参数绑定错误
（`ValidateNotNullOrEmpty`），而 7.4 返回 `$false`。
脚本开头是 `$ErrorActionPreference = "Stop"`，这个错误就成了终止性错误 → 退出码 1。
凡是「路径可能为空」的分支都要先短路：

```powershell
if ($MySqlBin -and -not (Test-Path -LiteralPath $MySqlBin)) { ... }
```

**判定**：`pwsh` 跑同一个脚本过了、`powershell` 挂了，就是这个坑。

**修法**：所有 `.ps1` 开头都加 `trap`，把没接住的错误打成人话再退出：

```powershell
trap {
    [Console]::Error.WriteLine("prereq-check 内部错误: " + $_.Exception.Message)
    [Console]::Error.WriteLine("  第 $($_.InvocationInfo.ScriptLineNumber) 行")
    exit 1
}
```

还有一处同类的：`Join-Path "C:/ProgramData/homelab" "gateway"`
会去解析盘符 `C:`，在没有该盘符的机器上直接抛错。
路径拼接一律用字符串拼接：`"$root/gateway"`。

### 51. Windows 上中文输出重定向到文件后读回来是乱码

**现象**：脚本在控制台看着正常，但父进程把 stdout 存到文件再读出来全是乱码，
或者配置文件里的中文注释被读成乱码。

**根因**：两件事叠加。
中文 Windows 的默认代码页是 936，`powershell` 把输出写进管道/文件时用的就是这个代码页，
而读文件的一方按 UTF-8 读 → 乱码。
另外 5.1 读无 BOM 的 UTF-8 文件时默认按 ANSI 解码 → 文件里的中文直接坏掉。

**判定**：控制台直接跑正常、重定向后乱码，是编码问题；
配置里的中文在脚本里打印出来是乱码，是读取方式问题。

**修法**：输出强制 UTF-8，读配置也强制 UTF-8：

```powershell
[Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false)

# 读配置：显式按 UTF-8 读，别用 Get-Content（5.1 会按 ANSI 解）
$text = [System.IO.File]::ReadAllText($EnvFile, (New-Object System.Text.UTF8Encoding($false)))
```

`.ps1` 脚本文件本身也要带 UTF-8 BOM —— 5.1 没有 BOM 就按 ANSI 解析，
中文注释会坏，解析也可能直接报错。

---

## 八、发版与回滚

### 52. 健康端点写成了后端自己的路径，每次发版都误判失败

**现象**：发版脚本每次都判失败，产物被退回去，日志里写「最后一次 HTTP 404」。
但应用明明起来了，浏览器里也能打开。

**根因**：`routes.tsv` 第 6 列填的是后端自己的路径（比如 `/actuator/health`），
而健康检查打的是**网关**（`http://127.0.0.1:<GATEWAY_HTTP_PORT><第 6 列>`），
网关上没有这个路径 → 404 → 脚本认定失败 → 自动回滚。

**判定**：
```bash
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:<GATEWAY_HTTP_PORT><第 6 列>
# 返回 404 = 路径写错了
```

**修法**：第 6 列写**经过网关的完整路径**。
后端是 `/actuator/health`、对外前缀是 `/demo-api/` → 写 `/demo-api/actuator/health`。
拿不准就直接用浏览器里那个能打开的地址。

### 53. compose 里有多个服务，服务名和容器名对不上

**现象**：发版脚本报「compose 里的服务名和容器名对不上」，
或者重建了容器但应用还是老版本。

**根因**：脚本从 `routes.tsv` 第 3 列的目标（`容器名:端口`）取出容器名，
再去 compose 里找同名服务。compose 里服务叫 `backend`、容器叫 `demo-backend` 时就找不到。
（compose 里只有一个服务时脚本会自动用它，所以只有多服务时才会撞上。）

**判定**：
```bash
cd <应用目录> && docker compose config --services   # 服务名
docker ps --format '{{.Names}}'                      # 容器名
```

**修法**：把 compose 里的服务名改成和容器名一致——
`templates/app/docker-compose.yml.template` 里服务名和 `container_name` 本来就写成一样的，
照着模板抄就不会撞。

### 54. 就地构建时，回滚退的不是你以为的那一版

**现象**：回滚之后版本不对——退到了一个不是刚才那版的产物。

**根因**：新产物和部署位置是同一个文件（就地构建，jar 直接构建到部署目录），
这次没有独立的旧版可备份，脚本回滚用的是**上一次部署**留下的 `.deploy/previous-*`。

**判定**：看 `.deploy/previous-<文件名>` 的修改时间——是不是上一次部署留下的。

**修法**：把构建产物放到别的目录，再让脚本复制过去。
或者接受这个语义：回滚退的是「上一个成功版本」，不是「刚才那一版」。

