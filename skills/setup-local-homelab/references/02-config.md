# 02 · 配置契约

> 中文 · [English](02-config.en.md)

> 只有两个文件需要按环境修改：`homelab.env` 和 `routes.tsv`。
> 其余所有配置都由它们生成。

---

## homelab.env

完整注释见 `templates/homelab.env.example`。这里说明**每个字段会影响什么**，
以及**填错时的表现**。

| 字段 | 影响 | 填错的表现 |
|---|---|---|
| `OS` | 选脚本分支 | Windows 上跑 `.sh` |
| `HOMELAB_ROOT` | 所有数据的落盘位置 | 数据散落各处 |
| `DOCKER_BIN` | 所有 docker 调用 | command not found |
| `LAN_IP` | 分流 DNS 覆盖表、验收、路由器映射 | 家里设备解析到别的机器 |
| `GATEWAY_HTTP_PORT` | 局域网明文入口 | 局域网访问 8082 超时 |
| `GATEWAY_HTTPS_PORT` | 公网 TLS 入口 | 外网访问超时 |
| `ENTRY_MODE` | DDNS / 端口映射的走法 | 走错分支 |
| `PUBLIC_IP` | DDNS 的初值 | 记录指向旧 IP |
| `DOMAIN` | 证书、nginx server_name、DNS 记录 | 证书不匹配 / 502 |
| `TLS_MODE` | 签发方式 | HTTP-01 永远签不下来 |
| `CF_Token` / `CF_Account_ID` | DNS-01 验证 | 签发超时或权限错误 |
| `CERT_DIR` | nginx 挂载证书的路径 | nginx 找不到证书，起不来 |
| `SPLIT_DNS_ENABLED` | 是否装分流 DNS | 多余的 root 服务 / 该装的没装 |
| `DNS_LISTEN` | 分流 DNS 监听地址 | 端口冲突 |
| `DNS_HOSTS_FILE` | 覆盖表路径 | 覆盖表读不到，服务起不来 |
| `DNS_UPSTREAM` | 透传的上游 | 覆盖表外的域名解析不了 |
| `MYSQL_HOME` | mysql 客户端路径 | 建库脚本找不到 |
| `MYSQL_DATABASES` | 建库建用户 | 应用连不上库 |
| `STORAGE_MODE` | 落盘 or S3 | 应用存不了文件 |
| `AUTOLOGIN_ENABLED` | 自启第一层 | 断电后全挂 |
| `SLEEP_DISABLED` | 电源策略 | 半夜全断 |

### 几条填写规则

1. **路径要绝对**。`HOMELAB_ROOT` 用 `$HOME/homelab`，
   `MYSQL_HOME` 用绝对路径。脚本会在多处 `cd`，相对路径会指向不同地方。
2. **不要在值里写空格**，除非引号包住。compose 的环境变量解析对空格敏感。
3. **密码不要写 `!`**。yml 里 `!` 是标签起始符，会解析失败。
   用引号包住，或者生成不含特殊字符的密码。
4. **`PUBLIC_IP` 只是初值**，DDNS 脚本会覆盖它。

---

## routes.tsv

四列，制表符或多个空格分隔：

```
前缀        upstream 名     目标                          模式
```

| 列 | 规则 |
|---|---|
| 前缀 | 以 `/` 开头、以 `/` 结尾。**定下来就别改。** |
| upstream 名 | nginx upstream 块名，只能用字母数字下划线 |
| 目标 | `容器名:端口` 或 `host.docker.internal:端口` |
| 模式 | `prefix` 或 `strip` |

### 两种模式的判定

**唯一可靠的判定依据是后端自己有没有 context-path。**

```bash
# Spring Boot
grep -n 'context-path' $HOMELAB_ROOT/apps/<app>/application.yml

# 或直接看后端启动日志里有没有 "context path"
```

| 后端 | 模式 | nginx 里长什么样 |
|---|---|---|
| 自带 context-path（如 `/api`） | `prefix` | `location /app`（无尾斜杠）+ `proxy_pass http://upstream;`（**无尾斜杠**） |
| 没有 context-path | `strip` | `location /app/`（**有尾斜杠**）+ `proxy_pass http://upstream/;`（**有尾斜杠**） |

**两个斜杠必须同时有或同时没有。**
`proxy_pass` 带 URI 部分时 nginx 用它替换掉匹配到的 location 前缀，
只给 `proxy_pass` 加尾斜杠而 location 不带，后端会收到 `//api/hello` 这种双斜杠路径。

**混用会导致 404 或路径重复。** 拿不准就先按 `strip` 试，
返回 404 再看后端日志里它实际收到的路径是什么。

### 特殊前缀

- `/healthz` 由网关直接返回 200，不走后端。它是验收脚本的探针。
- `/downloads/` 通常配成静态目录（`alias`），不是 `proxy_pass`。

---

## 改了配置之后

```bash
bash scripts/render-templates.sh
```

**然后必须重建网关容器**，不能只 `nginx -s reload`：

```bash
cd $HOMELAB_ROOT/gateway && $DOCKER compose up -d --force-recreate gateway
```

原因见坑 11：单文件 bind mount 在宿主侧原地改写后，
容器里可能仍是一份半截的旧副本，`reload` 应用的是那份坏的。

改完跑验收：`bash scripts/verify-home-path.sh`。
