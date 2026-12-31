# 07 · 验收

> 中文 · [English](07-verify.en.md)

> **验收的唯一标准：非本机来源的实测证据。**
> 本机 curl 通不算数。

---

## 证据链

```
第 1 层  配置层    文件里有正确的值
第 2 层  进程层    服务在跑、端口在听
第 3 层  本机层    本机 curl 得到预期响应
第 4 层  他机层    另一台设备/网络栈得到预期响应   ← 只有这层算数
```

第 4 层来源，按可信度：

| 来源 | 可信度 |
|---|---|
| DNS 日志里的非本机来源查询 | 高 |
| 网关访问日志里的局域网客户端请求 | 高 |
| 真实手机的浏览器 / App | 高 |
| 从另一个网络栈探宿主机端口 | 中 |
| 从家里以外打公网地址 | 高（唯一能验公网路径的） |

---

## 分层清单

### L0 环境

- [ ] 能上网，出口公网 IP 查得到（**用境内服务查**）
- [ ] 运行时引擎在跑（`docker info`）
- [ ] DNS 解析正常
- [ ] 睡眠已禁用，且没有意外进程在顶睡眠断言

### L1 宿主服务

- [ ] MySQL 在监听 3306，root 能登录
- [ ] 业务库和用户已建好，授权正确
- [ ] 对象存储（若用）在监听 S3 端口
- [ ] 分流 DNS（若需要）在监听 53
- [ ] 每项都用**功能探测**而不是「端口在不在」——
      守护进程是 root 起的，非 root 的 `lsof` 看不到它的 socket

### L2 网关（局域网明文）

```bash
curl -s -o /dev/null -w '%{http_code}\n' http://127.0.0.1:<GATEWAY_HTTP_PORT>/healthz
```

- [ ] 200
- [ ] 每个路径前缀都命中正确的后端
- [ ] 错误的后端没被串进来

### L3 分流 DNS（若启用）

```bash
dig +short +time=2 @127.0.0.1 <DOMAIN> A
dig +short +time=2 @<LAN_IP> <DOMAIN> A
grep 'from <LAN网段>' $DNS_LOG | grep -v "from <本机IP>:"
```

- [ ] 覆盖表解析到本机**实际** IP（IP 漂了这里会红）
- [ ] 日志里有**非本机来源**的查询 ← 这一条才算「家里设备在用」
- [ ] 子域名也命中
- [ ] 覆盖表外的域名能透传解析
- [ ] 不存在的域名返回 NXDOMAIN 而不是超时
- [ ] AAAA 返回 NOERROR 空应答而不是 NXDOMAIN

**用真实解析器验收**（`templates/lan-dns/clientcheck/`），
不要只用 `dig`。

### L4 局域网客户端

- [ ] 手机（关开一次 Wi-Fi 强制续租）能打开入口
- [ ] 手机走的是内网 IP（看网关访问日志里的客户端 IP）
- [ ] 能下载文件、上传文件、调带鉴权的接口

### L5 公网端到端

**必须从家里以外的机器打。**

```bash
# 在云主机 / 异地 NAS / 手机流量上
curl -s -o /dev/null -w '%{http_code}\n' https://<DOMAIN>:<HTTPS_PORT>/healthz
```

- [ ] 200
- [ ] 证书链有效、域名匹配、没过期
- [ ] 首字节时间合理（流式接口见坑 15）

---

## 脚本

```bash
bash scripts/verify-home-path.sh
```

它查四件事：
1. 宿主机分流 DNS：进程在跑吗？`dig @127.0.0.1` 和 `dig @<LAN_IP>` 解析一致吗？
   公网解析是公网 IP 吗（说明分流成立）？
2. **从容器网络栈探宿主发布端口**——近似模拟「外部局域网客户端」，
   能提前暴露「本机通、局域网不通」。
3. **DNS 日志里有没有非本机来源的查询**——
   必须排除本机自己 dig 产生的流量。
4. 网关健康。

退出码非 0 = 有硬失败。「待验证」= 证据不足，需要人工补。

---

## 两个必知的测量陷阱

### 本机测公网入口必然超时

宿主机首选 DNS 通常是路由器/光猫，域名解析到公网 IP，
而上级 NAT 不支持回环。

```bash
# 错：必然 code=000
curl -s -o /dev/null -w '%{http_code}\n' https://<DOMAIN>:<HTTPS_PORT>/healthz

# 对：钉住内网 IP
curl -s -o /dev/null -w '%{http_code}\n' \
  --resolve <DOMAIN>:<HTTPS_PORT>:<LAN_IP> \
  https://<DOMAIN>:<HTTPS_PORT>/healthz
```

**真正的公网端到端必须从家里以外打**（坑 44）。

### 本机 `dig @自己的LANIP` 不应答不代表局域网不通

本机 → 自身 LAN IP 的转发路径问题。
**改路由器 DNS 前必须用真实设备验证**（坑 4）。

---

## 改动 → 最小回归

| 改动 | 至少重跑 |
|---|---|
| 改 nginx 配置 | L2 + L4 |
| 改 DNS / 覆盖表 | L3 + L4 |
| 改端口映射 | L4 + L5 |
| 改域名记录 | L3 + L5（**且确认旧客户端的处置方案**） |
| 换证书 | L5 |
| 改后端 | L2 + L4 |
| 改自启 / 电源 | **真重启一次**，10 分钟后从家里以外打 L5 |

---

## 脚本本身的验证（跟部署无关）

改完 `.ps1` 之后，先证明它是对的，再谈部署：

```bash
bash scripts/verify-ps-syntax.sh    # 语法解析 + UTF-8 BOM 检查（不需要装 PowerShell）
bash scripts/verify-ps-parity.sh    # bash 版与 PowerShell 版渲染器逐字节对拍
```

**Windows 专属的行为（注册计划任务、绑 53 端口、防火墙规则）只能在真机上验。**
逐条命令见 `docs/windows-verification.md`。
