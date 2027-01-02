# 08 · 接入一个应用

> 中文 · [English](08-app.en.md)

> 一个应用从零到能被外网访问的完整步骤。
>
> **应用已经在跑、这次只是改完代码要发新版本**：不要重走本文，
> 直接看 [09 · 重新部署](09-redeploy.md)。

---

## 0. 先定三件事

| 项 | 规则 | 例子 |
|---|---|---|
| 本地端口 | 从 3000–3099 / 4000–4099 / 5000+ 里挑没占用的 | 3004 |
| 对外路径前缀 | `/<app>-api/` 形式，**别用 `/tool/` 这种通用名** | `/tool-api/` |
| 数据库名 + 用户 | `<app>_app` / `<app>` | `tool_app` / `tool` |

**前缀定下来就别改。** base URL 编译进安装包，
旧版本会静默指向错误路径。

```bash
# 查端口有没有被占
$DOCKER ps --format "table {{.Names}}\t{{.Ports}}"
lsof -nP -iTCP:<port> -sTCP:LISTEN
```

---

## 1. 建目录与建库

```bash
mkdir -p $HOMELAB_ROOT/apps/<app>/{data,logs,backup}

MYSQL=$MYSQL_HOME/bin/mysql
$MYSQL -uroot <<SQL
CREATE DATABASE IF NOT EXISTS <app>_app CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci;
CREATE USER IF NOT EXISTS '<app>'@'localhost' IDENTIFIED BY '<强密码>';
GRANT ALL PRIVILEGES ON <app>_app.* TO '<app>'@'localhost';
FLUSH PRIVILEGES;
SQL
```

> 容器连进来的连接在 MySQL 侧显示为 `localhost`
> （Docker Desktop 的 host gateway 是 127.0.0.1），
> 所以 `'user'@'localhost'` 这一条授权就够，不用放开网段。

---

## 2. 写 .env

```bash
cat > $HOMELAB_ROOT/apps/<app>/.env <<'ENV'
SPRING_PROFILES_ACTIVE=prod
TZ=Asia/Shanghai

DB_HOST=host.docker.internal
DB_PORT=3306
DB_NAME=<app>_app
DB_USER=<app>
DB_PASSWORD=<强密码>

JWT_SECRET=<随机长串>
ENV
chmod 600 $HOMELAB_ROOT/apps/<app>/.env
```

**规则**：
- 变量名必须跟应用代码里的实际 key 一致（写错了会被静默忽略，
  应用就连 localhost 或用默认值）
- **端口必须带**：`https://domain:9443/prefix`，写 `https://domain` 会连 443
- 密码里不要有 `!`（yml 标签起始符），用引号包住
- `chmod 600`

---

## 3. 写 compose

```yaml
services:
  <app>-backend:
    image: eclipse-temurin:17-jre
    container_name: <app>-backend
    restart: unless-stopped
    env_file: .env
    ports:
      # 首选：不发布端口，网关通过 homelab-net 用容器名访问
      # 确实要从宿主机直连时才解注释，并只绑 127.0.0.1
      # - "127.0.0.1:<port>:8080"
    volumes:
      - ./<app>-app.jar:/opt/app.jar:ro
      - ./data/uploads:/app/uploads
      - ./logs:/app/logs
    command: ["java", "-jar", "/opt/app.jar"]
    extra_hosts:
      - "host.docker.internal:host-gateway"   # 只有 Linux 版 Docker 需要
    networks:
      - homelab-net

networks:
  homelab-net:
    external: true
```

**要点**：
- **不发布端口**是首选。网关和后端在 `homelab-net` 上用容器名通信，
  后端在局域网里没有任何监听点。
- 确实要发布就绑 `127.0.0.1`，**绝不绑 `0.0.0.0`**。
- `host.docker.internal` 在 Docker Desktop（macOS/Windows）原生可用，
  **不用 extra_hosts**；只有 Linux 版 Docker Engine 需要。
  注意它只能在宿主机服务监听 `0.0.0.0` 时可达，那种服务要配防火墙。
- 数据和日志挂到宿主目录，容器重建不丢。
- `restart: unless-stopped`。

---

## 4. 起服务

```bash
cd $HOMELAB_ROOT/apps/<app>
$DOCKER compose up -d
$DOCKER logs -f <app>-backend
```

**判定**：日志里没有启动异常，健康端点有响应。

```bash
$DOCKER exec <app>-backend sh -c 'nc -z host.docker.internal 3306 && echo DB_OK'
```

---

## 5. 接上网关

在 `routes.tsv` 加一行：

```
/<app>-api/	<app>_backend	<app>-backend:<port>	prefix
```

目标写**容器名:容器内端口**（容器在 `homelab-net` 上，不发布端口）。
如果后端是跑在宿主机上的原生服务，才写 `host.docker.internal:<port>`。

**模式选择**（唯一可靠的依据是后端有没有 context-path）：

```bash
grep -rn 'context-path' $HOMELAB_ROOT/apps/<app>/
```

| 后端 | 模式 | nginx 效果 |
|---|---|---|
| 自带 context-path | `prefix` | 前缀原样透传 |
| 没有 context-path | `strip` | 前缀被剥掉 |

**没有 context-path 但后端端点自带 `/api/`**（比如端点是 `/api/parse`），
对外应该配成 `/<app>-api/` + `strip`，这样
`/<app>-api/api/parse` → 后端 `/api/parse`。

---

## 6. 重新渲染并重建网关

```bash
bash scripts/render-templates.sh

cd $HOMELAB_ROOT/gateway
$DOCKER exec homelab-gateway nginx -t          # 先在现有容器里看一眼语法
$DOCKER compose up -d --force-recreate gateway  # 再重建
$DOCKER exec homelab-gateway nginx -t
```

**必须重建，不能只 `nginx -s reload`**（坑 11）：
单文件 bind mount 在宿主侧原地改写后，容器里可能仍是半截旧副本。

**判定容器看到的是完整文件**：

```bash
$DOCKER exec homelab-gateway wc -l /etc/nginx/nginx.conf
wc -l $HOMELAB_ROOT/gateway/nginx-gateway.conf
```

两个数不一致 = 重建。

---

## 7. 客户端地址

```
https://<DOMAIN>:<GATEWAY_HTTPS_PORT>/<app>-api
```

Flutter 打包：

```bash
flutter build apk --dart-define=API_BASE=https://<DOMAIN>:9443/<app>-api
```

> **变量名必须跟源码里的 key 一致。** 写成 `API_BASE_URL` 而源码读的是
> `API_BASE`，编译能过，但运行时会被静默忽略，客户端连 localhost。
> 各应用的变量名不同（有的用 `API_BASE`，有的用 `API_BASE_URL`），
> **不要照搬别的应用的写法**，去源码里确认。

---

## 8. 收尾

- [ ] 有上传目录 → 加进备份脚本的清单，否则文件不会备份
- [ ] 异地 NAS 会自动休眠 → 备份要能重试
- [ ] 加监控项
- [ ] 更新端口表和本文档
- [ ] 客户端重打包分发
- [ ] 跑验收：L2 + L4 + L5

---

## 存储选型

**先判断应用返回什么形式的 URL**：

| 应用返回 | 用哪层 | 客户端要不要改 |
|---|---|---|
| 相对路径（`/api/files/xxx`） | 落盘 | 不用改 |
| 绝对 OSS 预签名 URL | S3 兼容存储 | 要改成走应用自己的文件接口 |

见 `docs/architecture.md` 的「决策树三」。
