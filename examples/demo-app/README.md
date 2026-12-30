# demo：一条命令验证全链路

> English summary below.

这个 demo 用一个 nginx 冒充业务后端，把整条链路真跑一遍：

```
curl
 │
 ├─ http://127.0.0.1:18082/demo-api/api/hello       → 网关（明文入口）
 │     └─ strip  模式 → 前缀被剥掉 → demo-app:8080 收到 /api/hello
 │
 ├─ http://127.0.0.1:18082/demo-prefix/api/hello    → 网关（明文入口）
 │     └─ prefix 模式 → 前缀原样透传 → demo-app:8080 收到 /demo-prefix/api/hello
 │
 └─ https://127.0.0.1:19443/demo-api/api/hello     → 网关（TLS 入口）
       └─ 同 strip 模式
```

它验证的是**网关的行为**，不是后端的行为：
路径前缀怎么剥、TLS 有没有生效、后端有没有被直接暴露。
这三条恰恰是「配置对了但通路不通」最常出问题的地方。

demo 后端对**任何**路径都回显它收到的 `$request_uri`：

```json
{"ok":true,"service":"demo-app","path":"/api/hello"}
```

所以「前缀到底有没有被剥掉」是**后端亲口说的**，
不是网关自己报告的——证据来自链路另一端。

---

## 跑起来

```bash
bash examples/demo-app/run.sh up
```

脚本会自己：

1. 在临时目录（`$TMPDIR/homelab-kit-demo`）生成 `homelab.env` 和 `routes.tsv`
2. 生成一张自签证书（demo 用，所以 `curl` 需要 `-k`）
3. 建共享网络 `homelab-net`
4. 启动 demo 后端（**不发布端口**）
5. 调用 `scripts/render-templates.sh` 生成网关配置
6. 在一次性容器里跑 `nginx -t` 预校验
7. 启动网关，等它真正能应答
8. 逐条验收

**不碰仓库里的任何文件，也不碰你的真实配置。**

端口用 18082 / 19443，容器叫 `homelab-demo-gateway`——
**和真实部署错开**，所以你正在跑的那套网关完全不受影响。

清理：

```bash
bash examples/demo-app/run.sh down
```

---

## 验收项和它们各自证明什么

| 验收项 | 证明 |
|---|---|
| `HTTP /health -> ok` | 网关起来了，`local` 内置 location 生效 |
| strip 模式返回 `"path":"/api/hello"` | **前缀被剥掉了**（`proxy_pass` 带 URI 部分 + `location` 带尾斜杠） |
| prefix 模式返回 `"path":"/demo-prefix/api/hello"` | **前缀原样透传**（`proxy_pass` 不带 URI 部分，后端自己剥） |
| TLS 入口同样通 | 证书路径、挂载、SNI 都对 |
| `127.0.0.1:8080` 连不上 | 后端**没有对外监听点**，只能经网关访问 |

---

## 想改的话

| 想验证 | 改哪里 |
|---|---|
| 换端口 | `DEMO_HTTP_PORT` / `DEMO_HTTPS_PORT` 环境变量 |
| 换个工作目录 | `HOMELAB_DEMO_WORK` 环境变量 |
| 加一条路由 | `run.sh` 里的 `routes.tsv` 模板 |

改完 `routes.tsv` 要重新生成网关配置。
单文件 bind mount 在宿主侧原地改写后，容器里可能仍是半截旧副本——
**重建容器**（`docker compose up -d --force-recreate`），只 `reload` 会应用旧的坏副本。
这是 `docs/pitfalls.md` 里的一条，不是 demo 特有的问题。

---

## English summary

This demo runs the whole chain for real, using nginx as a stand-in application backend:

- `scripts/render-templates.sh` turns a demo `homelab.env` + `routes.tsv` into the real gateway config
- the backend joins the shared `homelab-net` network and **publishes no ports**
- the gateway terminates both a plaintext port (18082) and TLS (19443, self-signed cert)
- the backend echoes back the `$request_uri` it actually received, so the evidence for
  "was the prefix stripped?" comes from the far end of the chain

| Check | Proves |
|---|---|
| `/health -> ok` | the gateway is up |
| strip mode returns `"path":"/api/hello"` | prefix stripped |
| prefix mode returns `"path":"/demo-prefix/api/hello"` | prefix passed through |
| TLS port answers | certificates and mounts are right |
| backend port unreachable from the host | the backend is not directly exposed |

```bash
bash examples/demo-app/run.sh up    # start + verify
bash examples/demo-app/run.sh down  # clean up
```

Ports (18082 / 19443) and the container name are deliberately different from a real
deployment, so a running homelab gateway is never touched.
Everything happens in a temp directory; no repository file and no real configuration is touched.
