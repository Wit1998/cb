# CodeBuddy 流量监控 · Windows 安装指南

> 把 macOS 的 `cbm.sh` 等价替换为 PowerShell 版 `cbm.ps1`。**所有功能完全对等**。

---

## 一、前置依赖（一次性安装）

### 1. Python 3.9+
- 官网下载：https://python.org/downloads/
- ⚠️ 安装时**勾选 "Add Python to PATH"**

```powershell
python --version    # 确认版本 ≥ 3.9
```

### 2. 允许 PowerShell 运行脚本
默认 Windows 会拒绝运行未签名的 `.ps1`。一次性放开：

```powershell
Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned
```

### 3. Wireshark（如果需要 TCP 层诊断）
- 官网：https://www.wireshark.org/
- 安装时**勾选 Npcap**（这是抓包驱动，必装）

---

## 二、30 秒上手

```powershell
# 在管理员 PowerShell 里执行（右键 PowerShell → 以管理员身份运行）
cd C:\path\to\cbmonitoring

.\cbm.ps1 install        # 装依赖（一次）
.\cbm.ps1 start          # 启动监控
.\cbm.ps1 proxy-start    # 启动 mitmproxy
.\cbm.ps1 open           # 浏览器打开 http://localhost:8765
```

首次还需**手动**做两件事（脚本会打印指引）：
1. **信任根证书** —— `.\cbm.ps1 cert-info` 看怎么做
2. **配 IDE 代理** —— 把 `http.proxy` 设为 `http://127.0.0.1:8090`，**完全退出 IDE 再打开**

用完：

```powershell
.\cbm.ps1 proxy-stop
.\cbm.ps1 stop
```

---

## 三、命令速查

| 命令 | 作用 |
|---|---|
| `.\cbm.ps1 install` | 创建 venv，装依赖 |
| `.\cbm.ps1 start` / `stop` / `restart` | 监控服务管理 |
| `.\cbm.ps1 status` / `doctor` / `logs` | 状态 · 自检 · 日志 |
| `.\cbm.ps1 proxy-start` / `proxy-stop` | 启停 mitmproxy |
| `.\cbm.ps1 cert-info` | 打印根证书路径与手动信任步骤 |
| `.\cbm.ps1 open` | 浏览器打开页面 |
| `.\cbm.ps1 analyze` | 离线分析 `%TEMP%\cbm_requests.ndjson` |
| `.\cbm.ps1 clean` / `purge` | 清缓存 / 卸载 |

---

## 四、信任根证书（手动）

代理首次启动后，证书会生成在 `%USERPROFILE%\.mitmproxy\mitmproxy-ca-cert.pem`。三种方式都行：

### 方式 A · PowerShell 一行（推荐）

```powershell
certutil -addstore -f Root "$env:USERPROFILE\.mitmproxy\mitmproxy-ca-cert.pem"
```

### 方式 B · 双击安装

1. 打开资源管理器到 `%USERPROFILE%\.mitmproxy\`
2. 双击 `mitmproxy-ca-cert.cer`（如果只有 `.pem`，复制一份改后缀为 `.cer`）
3. 点「安装证书」 → 「本地计算机」 → 「将所有的证书都放入下列存储」 → 「受信任的根证书颁发机构」 → 完成

### 方式 C · MMC GUI

1. `Win+R` → `mmc` → 文件 → 添加/删除管理单元
2. 证书 → 计算机账户 → 本地计算机
3. 受信任的根证书颁发机构 → 证书 → 右键 → 所有任务 → 导入
4. 选择 `mitmproxy-ca-cert.pem`

### 取消信任

```powershell
certutil -delstore Root mitmproxy
```

---

## 五、配 IDE 代理

### 方式 1 · IDE 设置面板（推荐）

`Ctrl+,` 打开设置，搜 `proxy`：

| 配置项 | 值 |
|---|---|
| `Http: Proxy` | `http://127.0.0.1:8090` |
| `Http: Proxy Strict SSL` | **取消勾选** |
| `Http: Proxy Support` | `override` |

**完全退出 IDE 再打开**（关窗口不行，必须杀进程；任务管理器里找 CodeBuddy 进程结束）。

### 方式 2 · PowerShell 带环境变量启动 IDE

```powershell
$env:HTTP_PROXY  = "http://127.0.0.1:8090"
$env:HTTPS_PROXY = "http://127.0.0.1:8090"
Start-Process "C:\Path\To\CodeBuddy.exe"
```

### 方式 3 · 整机系统代理（影响所有 App）

开：
```powershell
Set-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' ProxyEnable 1
Set-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' ProxyServer '127.0.0.1:8090'
```

关：
```powershell
Set-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' ProxyEnable 0
```

---

## 六、Windows 等价于 macOS 的 `fs_usage`

macOS 用 `fs_usage` 抓本地文件读写。Windows 上有几个等价工具：

### 选项 A · Process Monitor（Sysinternals · 推荐）

下载：https://learn.microsoft.com/sysinternals/downloads/procmon

1. 双击运行 `Procmon64.exe`
2. **Filter → Filter...** → 添加规则：`Process Name` `is` `CodeBuddy.exe` → Include
3. 同时筛掉噪音：`Operation` `is not` `Profile...` 之类
4. **File → Capture Events** 开始录制
5. 录够 30 分钟后 → **File → Save** → 保存为 `.PML`（Procmon 原生格式）或导出为 `.CSV`

`.PML` 文件就相当于 macOS 的 `fs_usage.log`，是客户交付物之一。

### 选项 B · PowerShell（轻量）

```powershell
# 用 .NET FileSystemWatcher 监听 CodeBuddy 数据目录
$paths = @(
    "$env:APPDATA\CodeBuddy",
    "$env:LOCALAPPDATA\CodeBuddy",
    "$env:USERPROFILE\.codebuddy"
) | Where-Object { Test-Path $_ }

$watchers = $paths | ForEach-Object {
    $w = New-Object IO.FileSystemWatcher $_, '*' -Property @{
        IncludeSubdirectories = $true
        EnableRaisingEvents   = $true
    }
    Register-ObjectEvent $w 'Changed' -Action {
        "$(Get-Date -Format HH:mm:ss.fff) $($Event.SourceEventArgs.ChangeType) $($Event.SourceEventArgs.FullPath)" |
            Out-File C:\temp\fs_watch.log -Append
    }
    $w
}
# 用完取消注册：Get-EventSubscriber | Unregister-Event
```

> Procmon 信息更全，给客户用首选 Procmon。

---

## 七、Wireshark（Windows 用法和 macOS 一样）

差别只在**网卡名**：

| macOS | Windows |
|---|---|
| 选 `en0` | 选 `Ethernet` 或 `Wi-Fi`（具体看你哪个有流量） |

Filter 表达式完全一样：
- Capture Filter: `tcp and not port 22`
- Display Filter: `tls.handshake.extensions_server_name matches "(?i)codebuddy|tencent|claude"`

---

## 八、客户交付物清单（Windows 版）

抓包结束后客户需提供：

```
cbm-onsite-yyyymmdd\
  ├─ traffic_work.pcapng        Wireshark 工作时段抓包
  ├─ traffic_work.ndjson        cbmonitoring 工作时段
  ├─ traffic_work.PML           Procmon 工作时段（替代 fs_usage.log）
  ├─ traffic_idle.pcapng        Wireshark 空闲时段
  ├─ traffic_idle.ndjson        cbmonitoring 空闲时段
  ├─ traffic_idle.PML           Procmon 空闲时段
  ├─ README.txt                 元数据
  └─ screenshots\               监控页面截图
```

---

## 九、常见问题

| 现象 | 解决 |
|---|---|
| `cbm.ps1 cannot be loaded because running scripts is disabled` | `Set-ExecutionPolicy -Scope CurrentUser RemoteSigned` |
| `python` 命令找不到 | 安装 Python 时勾选 "Add to PATH"，或重启 PowerShell |
| `.\cbm.ps1 start` 提示需要管理员 | 右键 PowerShell → 以管理员身份运行 |
| 启动报 `address already in use` | 端口冲突，改 `$env:CBM_PROXY_PORT='8091'` 重试 |
| Wireshark 看不到流量 | 装 Wireshark 时没装 Npcap，重新安装勾上 |
| IDE 报 SSL 证书错误 | 根证书没装好，`.\cbm.ps1 cert-info` 看怎么装 |

---

## 十、跟 macOS 版的差异速查

| macOS | Windows |
|---|---|
| `./cbm.sh xxx` | `.\cbm.ps1 xxx` |
| `sudo` | 管理员 PowerShell |
| `~/.mitmproxy/` | `%USERPROFILE%\.mitmproxy\` |
| `/tmp/cbm_*` | `%TEMP%\cbm_*` |
| `security add-trusted-cert ...` | `certutil -addstore -f Root ...` |
| `networksetup -setwebproxy ...` | `Set-ItemProperty 'HKCU:\...\Internet Settings'` |
| `fs_usage` | Process Monitor (`.PML`) |
| `pkill -9 ...` | `Stop-Process -Force` |
| `lsof -iTCP:8765` | `Get-NetTCPConnection -LocalPort 8765` |

---

代码与 SOP 一致，仅入口脚本不同。其余如 Web 页面、智能解读、筛选/排序/导出 等所有功能在 Windows 上**完全相同**。
