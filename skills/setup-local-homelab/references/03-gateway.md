# 03 · 网关

> 中文 · [English](03-gateway.en.md)

> 网关是整个架构的中枢：单域名 + 路径前缀分发。
> 加一个应用不申请新域名、不加新端口映射，只改 `routes.tsv`。

---

## 为什么是单域名 + 路径前缀

多域名方案（每个应用一个子域名）的问题是：
DNS 记录数量爆炸、每个子域名都要签证书、CDN/缓存规则要配 N 遍、
客户端配置里要记 N 个域名。

单域名 + 路径前缀只有一个证书、一个 DNS 记录、一条端口映射。
代价是客户端要记住前缀——所以**前缀名要有语义**（`/api/` 而不是 `/tool/`），
而且**定下来就别改**（坑：旧客户端会静默指向错误路径）。

---

## 生成物

`scripts/render-templates.sh` 从 `homelab.env` + `routes.tsv` 生成：

```
$HOMELAB_ROOT/gateway/
├── nginx-gateway.conf            # http 级：map、upstream、两个 server 块
├── nginx-gateway-locations.conf  # 两个 server 块共用的 location 片段
└── docker-compose.yml            # nginx 容器 + 证书挂载 + 端口发布
```

### 两个 server 块

```nginx
# 局域网明文
server {
    listen 80;
    server_name _;
    include /etc/nginx/gateway-locations.conf;
}

# 公网 TLS
server {
    listen 443 ssl;
    server_name <DOMAIN>;
    ssl_certificate     /etc/letsencrypt/live/<DOMAIN>/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/<DOMAIN>/privkey.pem;
    ssl_protocols       TLSv1.2 TLSv1.3;
    ssl_ciphers         HIGH:!aNULL:!MD5;
    ssl_session_cache   shared:SSL:10m;
    include /etc/nginx/gateway-locations.conf;
}
```

### 端口发布

**公网端口只映射到 TLS 那个。局域网明文端口不映射到公网。**

```yaml
ports:
  - "127.0.0.1:8082:80"    # 局域网明文：只绑本机，网关自己用
  - "9443:443"             # 公网 TLS：绑所有网卡，路由器映射到这里
```

### 后端怎么被网关访问

**首选：后端容器加入同一个 `homelab-net` 网络，网关用容器名访问。**
后端在局域网里没有任何监听点，这是最干净的隔离。

```yaml
# 网关
networks:
  - homelab-net
networks:
  homelab-net:
    external: true

# 后端（另一个 compose 项目）
networks:
  - homelab-net
networks:
  homelab-net:
    external: true
```

`homelab-net` 由 `docker network create homelab-net` 建一次，所有 compose 项目共用。
**两边都写 `external: true`**——如果让网关用 compose 自管网络（`driver: bridge`），
网络名会被加上项目名前缀，后端的 `external: true` 就找不到它；
反过来手工建的网络又带着 compose 期望的标签，compose 自管也会报错。

`routes.tsv` 里的目标写 `容器名:端口`。

**例外：跑在宿主机上的原生服务**（不是容器）。
网关访问它只能用 `host.docker.internal:<port>`，
而这个地址**只在服务监听 `0.0.0.0` 时可达**——
这类服务必须额外用主机防火墙限制来源。

> 后端容器**确实需要从宿主机访问**时，绑 `127.0.0.1:<port>:<port>`。
> 绝对不要 `"<port>:<port>"`（绑 `0.0.0.0`）——
> 局域网里任何设备（含访客手机、IoT）都能直连后端，绕过网关的所有规则。
> 见 `docs/security.md` 第一节。

---

## location 片段

### 反向代理

两种模式，**尾斜杠要么都有要么都没有**：

```nginx
# prefix 模式：后端自带 context-path，前缀原样透传
location /<prefix> {
    proxy_pass http://<upstream>;
    ...
}

# strip 模式：后端没有 context-path，前缀被剥掉
location /<prefix>/ {
    proxy_pass http://<upstream>/;
    ...
}
```

`proxy_pass` 带 URI 部分时 nginx 用它替换掉匹配到的 location 前缀，
只给 `proxy_pass` 加尾斜杠会让后端收到 `//api/hello`（见坑 12）。

```nginx
location /<prefix> {
    proxy_pass http://<upstream>;          # prefix 模式：无尾斜杠
    proxy_set_header Host $host;
    proxy_set_header X-Real-IP $remote_addr;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_http_version 1.1;
    proxy_set_header Upgrade $http_upgrade;
    proxy_set_header Connection $connection_upgrade;
    proxy_read_timeout 3600s;
    proxy_send_timeout 60s;
    client_max_body_size 200M;
}
```

### 流式（SSE / 逐字返回）

**默认的 `proxy_buffering on` 会把回答攒到结束才吐**，客户端看起来像卡死。

```nginx
proxy_buffering off;
proxy_cache off;
chunked_transfer_encoding off;
proxy_read_timeout 300s;
proxy_send_timeout 300s;
```

**验收不能只看状态码，要看首字节时间**：真流式应该是首字节几十毫秒、
之后持续增量、总耗时等于模型生成耗时。
首字节时间等于总耗时 = 还在缓冲。

### WebSocket

**不能用 `proxy_set_header Connection "upgrade"`**——那会把普通请求也当升级。
必须用 http 级的 map：

```nginx
map $http_upgrade $connection_upgrade {
    default upgrade;
    ''      close;
}
```

### 静态目录

```nginx
location /downloads/ {
    alias /opt/static/;
    autoindex off;
    add_header Content-Disposition "attachment";
}
```

> **不要把 `.env`、数据库文件、备份目录放进静态目录。**

### 路径规范化

Next.js 这类框架的规范 URL **不带结尾斜杠**（`trailingSlash` 默认 false）。
`location = /prefix` 和 `location /prefix/` 两条都要写，
**不要 301 到带斜杠的版本**——nginx 的绝对重定向会丢掉非标准端口，
浏览器会跳到没开服务的 443 上（坑 13）。

登录态相关的路径还要显式关缓存（坑 14）：

```nginx
proxy_hide_header Cache-Control;
add_header Cache-Control "no-store" always;
```

---

## 预校验

**改配置时网关不能停。** 先在一次性容器里验语法：

```bash
cd $HOMELAB_ROOT/gateway
$DOCKER run --rm --network none \
  -v "$PWD/nginx-gateway.conf:/etc/nginx/nginx.conf:ro" \
  -v "$PWD/nginx-gateway-locations.conf:/etc/nginx/gateway-locations.conf:ro" \
  -v "$CERT_DIR:/etc/letsencrypt:ro" \
  nginx:alpine nginx -t
```

通过了再重建真容器。

---

## 重建与自愈

```bash
cd $HOMELAB_ROOT/gateway
$DOCKER compose up -d --force-recreate gateway
$DOCKER exec homelab-gateway nginx -t
```

**判定容器看到的是完整文件**（坑 11）：

```bash
$DOCKER exec homelab-gateway wc -l /etc/nginx/nginx.conf
wc -l $HOMELAB_ROOT/gateway/nginx-gateway.conf
```

两个数不一致 = 容器看到的是坏的，重建。

---

## 排障

| 现象 | 查什么 |
|---|---|
| 502 | 后端容器在跑吗？端口对吗？`docker exec homelab-gateway nc -z host.docker.internal <port>` |
| 404 | `proxy_pass` 尾斜杠和 context-path 对上了吗？（坑 12） |
| 路径重复 | 同上，两种模式混用了 |
| 证书报错 | `CERT_DIR` 挂进去了吗？证书是给这个域名的吗？ |
| 改了配置没生效 | 比行数，重建容器（坑 11） |
| 首字节时间和总耗时相等 | SSE 缓冲没关（坑 15） |
| WebSocket 连不上 | map 没定义，或用了固定 `Connection "upgrade"`（坑 16） |
| 容器日志有 `no live upstreams` | upstream 里的服务名解析不了，或宿主机服务没起 |
