# CodeBuddy 流量监控

> 看清 CodeBuddy 把多少流量、传到哪些域名、调了哪些接口、传了什么内容。

```
A 抓包: 速率 + 域名 + 进程
B 代理: 完整 URL + Body + 智能解读
C Wireshark: TCP 层诊断（可选）
```

---

## 🚀 快速开始

### macOS

```bash
./cbm.sh install     # 装依赖（一次）
./cbm.sh start       # 启动监控
./cbm.sh proxy-start # 启动 mitmproxy
./cbm.sh open        # 打开 http://localhost:8765
```

### Windows（PowerShell · 等价命令）

```powershell
.\cbm.ps1 install
.\cbm.ps1 start
.\cbm.ps1 proxy-start
.\cbm.ps1 open
```

> Windows 详细安装见 [`README_WINDOWS.md`](./README_WINDOWS.md)（含证书信任、IDE 代理、Procmon 替代 fs_usage 等）。

首次还需**手动**两步（脚本会打印指引）：

1. **信任根证书** —— `./cbm.sh cert-info` 看怎么做
2. **配 IDE 代理** —— 见下面 [⚙ 配 IDE 代理](#-配-ide-代理)

用完：

```bash
./cbm.sh proxy-stop
./cbm.sh stop
```

---

## ⚙ 配 IDE 代理

> 让 IDE 的所有 HTTPS 流量经过 mitmproxy。**这一步不配，请求列表永远是空的**。

### 通用原则（先记 3 条）

1. **代理地址**：`http://127.0.0.1:8090`（端口对应 `proxy-start` 监听的端口）
2. **改完一定要 `Cmd + Q` 完全退出 IDE 再重新打开**——光关窗口不行，进程没退就不会重新读代理设置
3. **VSCode / CodeBuddy 这类 Electron 应用**：内置 `http.proxy` 设置常常对**已经初始化的 fetch 客户端无效**，最稳的办法是用环境变量启动

### 方式 1 · 命令行带环境变量启动（最稳，**推荐**）

完全退出 IDE 后，在终端执行：

```bash
# 先彻底退出 IDE
osascript -e 'quit app "CodeBuddy"'

# 用代理环境变量重新启动
HTTP_PROXY=http://127.0.0.1:8090 \
HTTPS_PROXY=http://127.0.0.1:8090 \
NO_PROXY=localhost,127.0.0.1 \
open -a CodeBuddy
```

> 把 `CodeBuddy` 换成你实际的应用名：VSCode 用 `Visual Studio Code`，Cursor 用 `Cursor`，IntelliJ 用 `IntelliJ IDEA`。

应用名查看：

```bash
ls /Applications | grep -iE "code|cursor|buddy|jetbrains|intellij"
```

### 方式 2 · IDE 设置面板（VSCode / CodeBuddy / Cursor）

`Cmd + ,` 打开设置，搜索 `proxy`：

| 配置项 | 值 |
|---|---|
| `Http: Proxy` | `http://127.0.0.1:8090` |
| `Http: Proxy Strict SSL` | **取消勾选**（避免证书校验失败） |
| `Http: Proxy Support` | `override`（强制覆盖） |
| `Http: Proxy Authorization` | 留空 |

设置完毕，**`Cmd + Q` 退出，重新打开**。


### 验证代理是否生效

**方法 A · 命令行 1 秒测**

```bash
curl -x http://127.0.0.1:8090 -s -o /dev/null -w "%{http_code}\n" https://www.baidu.com
```

返回 `200` 即代理通；同时监控页面 **HTTPS 解密** Tab 应能看到一条 `www.baidu.com` 的请求。

**方法 B · 看监控页面**

操作 IDE（发一句话给 CodeBuddy / 让它读个文件），看：
- 顶部徽章 `已捕获 X reqs · 上行 X B` 数字开始增长
- 请求列表持续刷出新行



### 用完恢复 IDE 网络

| 方式 | 恢复方法 |
|---|---|
| 方式 1（环境变量） | 关掉那个终端窗口，`open -a CodeBuddy` 重新启动 |
| 方式 2（IDE 设置） | 把 `http.proxy` 清空，重启 IDE |
| 方式 3（JetBrains） | 改回 `No proxy`，重启 IDE |
| 方式 4（系统代理） | `sudo networksetup -setwebproxystate Wi-Fi off`（含 secure） |

---

## 🛠 命令表

| 命令 | 作用 |
|---|---|
| `install` | 装依赖 |
| `start` / `stop` / `restart` | server 进程管理 |
| `status` / `doctor` / `logs` | 状态 / 自检 / 日志 |
| `proxy-start` / `proxy-stop` | 启停 mitmproxy（不动系统代理） |
| `cert-info` | 打印证书路径与三种信任方式 |
| `open` | 浏览器打开页面 |
| `analyze` | 离线分析磁盘日志 |
| `clean` / `purge` | 清缓存 / 卸载 |

格式：`./cbm.sh <命令>` 或 `make <命令>`。

---

## 🖥 页面有什么

**Tab 1 · 实时流量**（无需配代理，开始就能看）

- 上行速率曲线（60s 滑窗，区分全局 vs 命中过滤进程）
- 按域名/IP 聚合的 Top 列表
- 原始连接表：PID · 进程 · SNI · 远端 · 速率 · 累计

**Tab 2 · HTTPS 解密**（要配代理 + 装证书）

- 实时请求列表，每行带**类型标签**
- 按 Host 聚合（含 path 列表）
- **点行**打开详情抽屉 → 智能解读 + Headers + Body 预览
- 顶栏：搜索 / ⬇ NDJSON / ⬇ CSV / 清空 · 抽屉支持复制 cURL

---

## 🤖 智能解读规则

每条 HTTPS 请求自动打标，**重点看 LLM 对话**：

| 标签 | 触发 | 抽屉解读字段 |
|---|---|---|
| 🗣 **LLM 对话** | path 含 `chat/messages/completions` 或 body 有 `messages[]` | 模型 · 消息数 · 累计字符 · **估算 token** · **tools 数量及占比** · 系统提示长度 · 最近 user 消息 |
| 🧮 **Embedding** | path 含 `embedding` | 模型 · 输入段数 · 累计字符 |
| ⌨️ **代码补全** | path 含 `completion/copilot` | prompt 长度与预览 |
| 📊 **遥测** | path/host 含 `telemetry/event/track` | Body 顶层字段名 |
| 🐞 **Sentry** | host 含 `sentry` | — |
| 🔑 **鉴权** | path 含 `login/token/auth` | — |
| 📦 **索引/同步** | path 含 `index/repo/sync/upload` | — |
| 🛠 **IDE 自身** | host 含 `marketplace/vscode/jetbrains` 或心跳 | — |

**附带优化建议**（💡），如：
- 单次 > 200KB → 提示"会话历史累积，新开会话"
- tools > 10 个 → 提示"减少 MCP / 关闭不用工具"
- Embedding → 提示"如不需全局搜索可关代码库索引"

---

## 🔬 用 Wireshark 联动（可选）

> 内置工具看不到 TCP 重传/RTT/握手延迟，这些用 Wireshark。

**Capture Filter（抓什么）**

```
tcp and not port 22 and not port 8765        # 通用
host 10.99.245.232                           # 锁定远端 IP（先去监控页查）
tcp port 8090                                # 抓 mitmproxy 解密后的明文
```

**Display Filter（看什么）**

```
tls.handshake.extensions_server_name matches "(?i)codebuddy|tencent|claude|openai"
tcp.stream eq 42                             # 整条流（先 Follow → TCP Stream）
tcp.len > 5000 and ip.src == 你的本机IP        # 上行大包
tcp.analysis.retransmission                  # 重传
```

**必做**：`Edit → Preferences → Columns → +` Custom · Field `tls.handshake.extensions_server_name`，把 SNI 当成默认列。

**联动**：监控页发现速率尖峰 → 查"原始连接表"记下远端 IP → Wireshark 用 `ip.addr == <IP>` 过滤 → IO Graph 看精细速率 → Conversations → TCP 找上行最大流。

---

## 🐛 排错速查

| 现象 | 解决 |
|---|---|
| `curl localhost:8765` 不通 | `./cbm.sh doctor` 自检；前台 `sudo .venv/bin/python server.py` 看报错 |
| `/api/proxy/*` 返回 404 | 跑的是老 server，`./cbm.sh restart` |
| 启动代理 `address already in use` | 端口冲突（8080 常被 Docker 占）；改 `CBM_PROXY_PORT=8091` |
| 代理徽章绿但请求列表空 | IDE 没真走代理；① 重启 IDE；② `HTTP_PROXY=... open -a CodeBuddy`；③ 用整机系统代理验证 |
| `./cbm.sh stop` 后页面还能访问 | 老脚本 bug，重新 `./cbm.sh stop` 即可（已修） |
| IDE 报 SSL 证书错误 | 根证书没装，`./cbm.sh cert-info` 看怎么装 |
| Body 全乱码 | 内容是 protobuf/gRPC/二进制，文本预览没意义 |

---

## 🔒 隐私边界

- 仅本机 `127.0.0.1`，不开公网
- 抓包**只读**包头与 SNI，**不解密、不存载荷**
- 主动代理需主动配代理 + 信任证书才生效
- Headers 中 `Authorization / Cookie / X-API-Key` 自动剔除
- Body 仅保留前 4 KB 预览
- 完整日志在 `/tmp/cbm_requests.ndjson`，分享前请脱敏
- 移除证书：`sudo security delete-certificate -c "mitmproxy" /Library/Keychains/System.keychain && rm -rf ~/.mitmproxy`

---

## 📝 调查报告模板

```
【环境】 IDE: CodeBuddy x.y.z  时间: HH:mm ~ HH:mm
【动作】 静坐 5min → 打开项目 → 发 5 句对话 → 切分支 → 静坐 5min
【上行总量】 X MB / 30min（前 5min 索引占 80%）

【按域名】
  api.codebuddy.tencent.com    12.4 MB  87 reqs   ← 主链路
  telemetry.codebuddy.com       120 KB 142 reqs   ← 埋点
  sentry.io                       8 KB   3 reqs

【按接口】
  /v1/chat/completions       11.8 MB  45 reqs · 268 KB/req
  /v1/embeddings              540 KB  32 reqs ·  17 KB/req

【单次最大】
  POST /v1/chat/completions  1.2 MB  → 消息 28 · tools 18 占 95%

【结论 & 优化】
  • 上行 95% = LLM 对话，主要被 tools(MCP) 重复传输占据
  • 索引仅在打开项目和切分支时密集；遥测/Sentry < 1%
  • 新开会话能把单次 1.2MB → < 100KB
  • 减少 MCP server，每去掉一个 ~5KB
```

---

## 📁 项目结构

```
upload/
├── cbm.sh / Makefile        一键管理
├── server.py                FastAPI 后端
├── sniffer.py               scapy 抓包 + SNI 解析
├── proxy_service.py         内嵌 mitmproxy
├── analyze_requests.py      离线分析
├── web/index.html           前端单文件
└── requirements.txt
```

**环境变量**（可选）：

```bash
CBM_WEB_PORT=8765           # 前端端口
CBM_PROXY_PORT=8090         # mitmproxy 端口
CBM_NET_SERVICE=Wi-Fi       # 系统代理服务名
CBM_LOG_FILE=/tmp/cbm_requests.ndjson
```
