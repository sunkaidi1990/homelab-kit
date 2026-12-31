# 贡献指南

这个仓库的价值在于「别人照着能搭出来」，所以贡献的第一标准是：
**别人能不能在你改完之后，用同样的命令得到同样的结果。**

> English version: [CONTRIBUTING.en.md](CONTRIBUTING.en.md)

---

## 三条硬规则

### 1. 不提交任何真实环境信息

这个仓库是要公开发布的。以下内容**永远不能进版本库**：

| 类别 | 具体内容 |
|---|---|
| 域名 | 你自己的对外域名 |
| IP | 公网 IP、内网 IP、固定绑定 IP |
| 凭据 | Cloudflare token、数据库密码、S3 密钥、JWT 密钥、SSH 私钥路径 |
| 身份 | 用户名、家目录路径、Wi-Fi SSID、设备型号 |
| 拓扑 | 你的真实路由表、端口映射、DDNS 记录 |

`.gitignore` 已经挡掉大部分，但提交前请自己再扫一遍：

```bash
grep -rniE '([0-9]{1,3}\.){3}[0-9]{1,3}' --exclude-dir=.git .   # IP
grep -rniE 'token|password|secret|passwd|api[_-]?key' --exclude-dir=.git .
grep -rniE '/Users/|/home/[a-z]+/|C:\\\\Users' --exclude-dir=.git .  # 家目录
```

命中示例域名是允许的（`example.com`、`home.example.com`）；
命中真实域名一律删掉。

### 2. 文档必须双语同步

中文文档是 `docs/xxx.md`，英文是 `docs/xxx.en.md`。
技能文件同理：`skills/setup-local-homelab/SKILL.md` ↔ `SKILL.en.md`，
`references/xxx.md` ↔ `references/xxx.en.md`。
**改了一份就要改另一份**，否则英文读者会拿到过期信息——这比没有英文更糟。
英文版的内部链接要指向英文版文件（`docs/xxx.en.md`），脚本路径保持原样。

翻译时不要顺手改内容：代码块、命令、配置键名、坑号必须与中文版逐字对应，
英文版里 `坑 47` 写成 `pitfall 47`，`坑号` 写成 `Pitfall #`。

脚本和模板里的注释也请用中英双语（一行中文、一行英文），
因为读脚本的人经常只懂其中一种。

### 3. 新的坑要写成可复现的条目

`docs/pitfalls.md`（及 `docs/pitfalls.en.md`）是本仓库最值钱的部分。
新增条目必须用固定四段格式：

```
### N. 标题（一句话说清现象）

- **现象**：用户在界面上看到什么
- **根因**：真正的原因，不是表面症状
- **判定**：怎么用一条命令确认是这个坑，不是别的
- **修法**：具体命令或改法
```

「判定」这一段最容易被写成废话。
必须是一条**可执行的命令**，并且它的输出能区分这个坑和其他坑。
写不出判定命令，说明这个坑还没研究透，先别提交。

---

## 配置契约

整个仓库只有两个文件需要按环境改：

- `homelab.env` —— 所有环境相关值（域名、端口、路径、凭据）
- `routes.tsv` —— 路径前缀路由表

改动这两类东西时，请同步更新：

- `templates/homelab.env.example` —— 每个字段加一行说明
- `templates/routes.tsv.example` —— 模式（`prefix` / `strip`）的差别
- `docs/architecture.md` —— 如果改变了配置结构或路由语义

**不要**在脚本里写死环境相关的值。
如果一个值需要写死在代码里，先想清楚它是不是漏进了 `homelab.env`。

---

## 脚本约定

- POSIX shell 脚本：目标环境是 macOS 自带的 bash 3.2 加 `brew` 常用工具。
  不要用 `bash 4+` 独有的语法（`mapfile`、关联数组），macOS 上会直接报错。
- 涉及路径分隔符的地方，用 `scripts/render-templates.sh` 里的写法：
  macOS 和 Windows 的路径分隔符不同，模板用 `|` 作 sed 分隔符。
- Windows 侧脚本（`.ps1`）和 shell 脚本**功能必须对等**。
  只改一边等于引入了一个平台的 bug。
- 所有脚本必须能**在失败时给出下一步动作**，
  不要只打印错误就退出——用户看不懂「exit 1」是什么意思。

---

## 提交信息

```
<类型>: <一句话说明>

类型：feat / fix / docs / refactor / test / chore
```

例：

```
fix: 分流 DNS 应答清掉 ARCOUNT，否则带 EDNS 的客户端判畸形
```

---

## 提交流程

1. `git checkout -b feature/xxx`
2. 改代码，**同步改双语文档**
3. 跑一遍去敏 grep
4. 如果动了脚本，在 macOS 和 Windows 上各跑一次
5. 提 PR，在描述里写清楚：**改之前是什么样，改之后是什么样，怎么验证**

如果你的改动涉及某台具体机器的环境，
PR 里请**只贴现象和命令**，不要贴真实的域名、IP、密码。
