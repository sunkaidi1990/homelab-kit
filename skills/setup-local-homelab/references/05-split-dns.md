# 05 · 分流 DNS

> 中文 · [English](05-split-dns.en.md)

> 目标：让**家里**的设备把域名解析成局域网 IP，直接走内网，
> 而不是解析到公网 IP 再撞在不支持 NAT 回环的光猫上。

---

## 什么时候需要

```
你的公网 IP 能不能从家里直接访问自己映射的端口？
├─ 能（单 NAT，或上级 NAT 支持 hairpin NAT）→ 不需要
└─ 不能 ↓
用 Cloudflare Tunnel 吗？
├─ 是 → 不需要（边缘会正确解析，家里走公网也没问题）
└─ 否 → 需要
```

**双重 NAT 是国内家庭宽带的常态**：光猫（ONT）做路由 + 路由器做路由。
光猫通常不支持 hairpin NAT。

---

## 硬性约束：必须跑在宿主机上

**Docker Desktop 的端口转发器对局域网来源的 UDP 查询不转发。**
（TCP 能转发，UDP 不行。）

放在容器里的后果：
- 宿主机 `dig @127.0.0.1` 正常
- 宿主机 `dig @<LAN_IP>` 可能通（走本机转发路径）
- **家里所有设备一个查询都收不到**
- **不报任何错**

这是本项目最容易踩的坑（坑 1）。

---

## 实现

`templates/lan-dns/main.go` —— 纯 Go 标准库，约 300 行，无外部依赖。

### 行为

- 覆盖表里的域名 → 直接答成局域网 IP，**不回上游**
- 覆盖表里的域名及其**子域**都命中（与 dnsmasq `address=` 同语义）
- 覆盖表外的查询 → **原样透传**给上游
- 非 A 记录（AAAA 等）→ 返回 NOERROR 空应答，**不要 NXDOMAIN**
  （NXDOMAIN 会让客户端认为域名不存在）
- 查询日志记录每一条来自哪个地址 —— **这是验收的唯一依据**

### 覆盖表格式

```
# 每行 域名=IPv4，# 开头是注释
home.example.com=192.168.1.12
```

### 自造应答的两个字节陷阱

**`RD` 是 `0x01`，不是 `0x40`。**

```
out[2] = QR(0x80) | opcode(0x78) | AA(0x04) | TC(0x02) | RD(0x01)
out[3] = RA(0x80) | Z | AD | CD | RCODE
```

自造应答时**只改 QR 和 RA**，保留查询里的 RD。
把 RD 写成 `0x40` 会改掉 opcode，严格客户端直接丢包（坑 3）。

**带 EDNS OPT 的查询 `ARCOUNT=1`**，应答里必须把 NSCOUNT 和 ARCOUNT 清零，
否则解析器判 `malformed message packet`，手机直接解析失败（坑 2）。

### AAAA 的处理

覆盖表里的域名被查 AAAA 时，返回 NOERROR 空应答。
用 Go 的解析器测：它会返回 "no such host" 而不是超时。

---

## 安装

### macOS

```bash
sudo sh templates/lan-dns/install-macos.sh
```

装成 root LaunchDaemon（`/Library/LaunchDaemons/`），
因为要绑 53 端口。

### Windows

```powershell
powershell -ExecutionPolicy Bypass -File templates\lan-dns\install-windows.ps1
```

以管理员身份装成计划任务（触发器：计算机启动时，
勾「不管用户是否登录都运行」），或用 NSSM 注册成 Windows 服务。

### 源码是跨平台的

```bash
cd templates/lan-dns
GOOS=windows GOARCH=amd64 go build -o lan-dns.exe .
GOOS=darwin  GOARCH=arm64 go build -o lan-dns .
```

业务逻辑一行不用改。

---

## 路由器侧

**DHCP 服务器** → 首选 DNS 填 `<LAN_IP>`，备用 DNS 填一个公共 DNS。

- 字段名因厂商而异（常见的一种叫 `dhcpDnsPri` / `dhcpDnsBak`）
- 租期一般 120 分钟，**设备要续租才拿到新 DNS**（手机关开一次 Wi-Fi）
- 回退：两个字段都填 `0.0.0.0`
- **不要动「WAN 口首选 DNS」**：多数固件禁止 WAN DNS 与 LAN 同网段（坑 7）

---

## 验收

### 用真实解析器，不要只用 dig

`dig` 很宽容，浏览器的 stub resolver 和 Go 的解析器不宽容。

`templates/lan-dns/clientcheck/` 是 Go 自检工具：

```bash
cd templates/lan-dns/clientcheck
go build -o clientcheck . && ./clientcheck <DNS_IP> <DOMAIN>
```

期望 IP 不用给：工具会从覆盖表里查（`-hosts <覆盖表>` 或环境变量 `LAN_DNS_HOSTS`
指定路径，默认找安装目录里的 `lan-dns.hosts` 和仓库里的 `lan-dns.hosts.template`）。
覆盖表里查不到这个域名就跳过覆盖检查，只跑透传与 NXDOMAIN 检查。

它验五件事：
1. 覆盖域名能解析
2. 子域名也能解析
3. A+AAAA 双查不报错
4. **覆盖表外的域名仍然能透传解析**（别把上游打挂了）
5. 不存在的域名报 `no such host`（说明 NXDOMAIN 透传对了）

### 三个层次的检查

```bash
# 1) 本机解析
dig +short +time=2 @127.0.0.1 <DOMAIN> A

# 2) 经局域网地址解析
dig +short +time=2 @<LAN_IP> <DOMAIN> A

# 3) 日志里有非本机来源的查询   ← 这一条才算「家里设备在用」
grep 'from <LAN网段>' $DNS_LOG | grep -v "from <本机IP>:"
```

**第 3 条必须排除本机自己 `dig` 产生的流量**，
否则会把「本机能解析」误当成「家里设备在用」。

> 本机 `dig @自己的LANIP` 53 端口不应答是**正常现象**（本机 → 自身 LAN IP
> 的转发路径问题），**不代表局域网设备不通**（坑 4）。
> 判定必须看真实设备的查询日志。

---

## 排障

| 现象 | 原因 |
|---|---|
| 家里设备解析不了，外网正常 | DNS 跑在容器里（坑 1）/ 没续租（坑 8）/ 路由器没改 |
| 手机提示解析失败但电脑正常 | 严格客户端（坑 2/3） |
| 覆盖表外的域名也解析不了 | 上游配错了，或上游被墙 |
| 覆盖表里的域名解析到公网 IP | 覆盖表没生效，或 TTL 没过期 |
| 53 端口冲突 | 容器还在发布 53，把容器的映射改成 5354 |
