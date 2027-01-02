# 重新部署（应用改完代码后）

> 中文 · [English](09-redeploy.en.md)

## 什么时候用这个

应用**已经在**本地跑着，你改完代码、重新构建出了新产物，要把它换上去。

第一次把这个应用接进来（建库、写 compose、接网关）走 `08-app.md`，不走这里。

## 流程

```bash
bash scripts/deploy-app.sh <app> <新产物路径> --dry-run   # 先看计划，不动任何东西
bash scripts/deploy-app.sh <app> <新产物路径>              # 真部署
```

```powershell
# Windows
powershell -ExecutionPolicy Bypass -File scripts\deploy-app.ps1 <app> <新产物路径> -DryRun
powershell -ExecutionPolicy Bypass -File scripts\deploy-app.ps1 <app> <新产物路径>
```

`<app>` 怎么写：在 `routes.tsv` 里找 upstream 名为 `<app>_backend` 的那一行，
或者前缀是 `/<app>-api/` 的那一行。两个脚本行为一致，输出也一致。

容器起来慢的话加 `--timeout 120`（PowerShell 是 `-Timeout 120`），单位是秒。

## 脚本替你做了什么

1. 在 `routes.tsv` 里找到这个 app 那一行
2. 读第 5 列拿到产物该放哪儿，读第 6 列拿到健康端点
3. 把当前产物备份到 `<应用目录>/.deploy/previous-<文件名>`
4. 把新产物复制过去
5. `docker compose up -d --force-recreate <服务>` 重建容器
6. 轮询 `http://127.0.0.1:<GATEWAY_HTTP_PORT><健康端点>`，等到返回 2xx
7. 超时还没通 → 自动把旧产物复制回来、重建容器、退出码 1

整个过程写进 `$HOMELAB_ROOT/logs/deploy-<app>-<时间>.log`。

## routes.tsv 的后两列

| 列 | 填什么 | 例子 |
|---|---|---|
| 5 | 产物路径，相对 `$HOMELAB_ROOT` 写，也可以写绝对路径 | `apps/demo/demo.jar` |
| 6 | 健康端点，**写经过网关的完整路径** | `/demo-api/healthz` |

没填这两列的 app 走不了自动部署，脚本会直接报错，让你先去 `08-app.md` 完成首次接入。
渲染网关配置只读前 4 列，多出来的这两列不影响它。

第 6 列一定要写**经过网关**的路径，不要写后端自己的路径。
后端自己的健康接口可能是 `/actuator/health`，但健康检查是打网关的，
所以要写 `/demo-api/actuator/health`。

路径里不能有空格——路由表是按空白分列的。

## 什么情况下不用这个脚本

- **改的是网关配置**（前缀、目标、模式）→ 重新渲染 + **重建网关容器**，见 `03-gateway.md`
- **改的是数据库结构** → 先跑迁移，再部署
- **应用不是 compose 起的**（跑在宿主机上）→ 脚本管不了，手动重启后跑 `07-verify.md`

## 改了代码要不要重新出客户端包

**对外前缀没变就不用。**

客户端的 base URL 是编译进安装包的，只要对外路径前缀没动，老客户端连的还是同一个地址，
只是服务端换成了新版本。只有客户端自己功能变了才需要重新出包。

前缀一旦改了，老客户端会**静默指向错误路径**（用户看到 404，而不是「地址变了」），
所以前缀定下来就别改。

## 失败了怎么查

脚本失败时按这个顺序提示：

1. `docker logs --tail 100 <容器>` —— 容器为什么起不来
2. 容器内自检 —— 数据库连不上、端口不对、配置项名字写错
3. `routes.tsv` 的模式对不对 —— `prefix` / `strip` 混用会 404
4. 网关有没有重建 —— 改了路由但只 reload 了

先看日志文件：`$HOMELAB_ROOT/logs/deploy-<app>-<时间>.log`。

## 回滚的边界

| 情况 | 会发生什么 |
|---|---|
| 有备份（`.deploy/previous-<文件名>`） | 自动回滚：退回上一版产物并重建容器 |
| 新产物和部署位置是同一个文件 | 这次没有旧版可退，回滚用的是**上一次部署**留下的备份 |
| 第一次部署（还没有任何备份） | 没有可退的版本，脚本会明说，需要你手动处理 |

自动回滚只管**产物**。数据库已经跑过的迁移不会跟着退，
涉及改表结构的应用，回滚前先想清楚迁移能不能反过来做。
