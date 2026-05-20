<#
.SYNOPSIS
    CodeBuddy 流量监控 · Windows 一键管理脚本（PowerShell 版）

.DESCRIPTION
    cbm.sh 的 Windows 等价物。子命令完全对应。

.EXAMPLE
    .\cbm.ps1 install        首次部署（创建 venv + 装依赖）
    .\cbm.ps1 start          启动监控（管理员权限）
    .\cbm.ps1 stop           停止监控
    .\cbm.ps1 restart        重启
    .\cbm.ps1 status         查看运行状态
    .\cbm.ps1 logs           查看 server 日志
    .\cbm.ps1 proxy-start    启动 mitmproxy
    .\cbm.ps1 proxy-stop     停止 mitmproxy
    .\cbm.ps1 cert-info      显示根证书路径与手动信任步骤
    .\cbm.ps1 open           打开监控页面
    .\cbm.ps1 analyze        离线分析磁盘日志
    .\cbm.ps1 clean          清缓存
    .\cbm.ps1 purge          完全卸载
    .\cbm.ps1 doctor         环境自检

.NOTES
    设计原则：
    • 自动化：venv 安装、server 进程管理、mitmproxy 启停
    • 手动化：根证书的信任、IDE 代理配置（这两件事改动系统状态，建议自己掌握节奏）
#>

[CmdletBinding()]
param(
    [Parameter(Position=0)]
    [ValidateSet('install','start','stop','restart','status','logs',
                 'proxy-start','proxy-stop','cert-info','open',
                 'analyze','clean','purge','doctor','help','')]
    [string]$Command = 'help'
)

$ErrorActionPreference = 'Stop'

# ---------- 路径与配置 ----------
$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $ScriptDir

$VenvDir   = Join-Path $ScriptDir '.venv'
$Py        = Join-Path $VenvDir   'Scripts\python.exe'
$Pip       = Join-Path $VenvDir   'Scripts\pip.exe'
$ServerPy  = Join-Path $ScriptDir 'server.py'
$LogFile   = $env:CBM_SERVER_LOG;   if (-not $LogFile)  { $LogFile  = Join-Path $env:TEMP 'cbm_server.log' }
$PidFile   = $env:CBM_PID_FILE;     if (-not $PidFile)  { $PidFile  = Join-Path $env:TEMP 'cbm_server.pid' }
$NdjsonLog = $env:CBM_LOG_FILE;     if (-not $NdjsonLog){ $NdjsonLog= Join-Path $env:TEMP 'cbm_requests.ndjson' }

$WebPort    = if ($env:CBM_WEB_PORT)   { [int]$env:CBM_WEB_PORT }   else { 8765 }
$ProxyPort  = if ($env:CBM_PROXY_PORT) { [int]$env:CBM_PROXY_PORT } else { 8090 }

$CertPem = Join-Path $env:USERPROFILE '.mitmproxy\mitmproxy-ca-cert.pem'
$CertCer = Join-Path $env:USERPROFILE '.mitmproxy\mitmproxy-ca-cert.cer'
$CertP12 = Join-Path $env:USERPROFILE '.mitmproxy\mitmproxy-ca.p12'

# ---------- 输出工具 ----------
function Write-Ok    { param($Msg) Write-Host "✓ $Msg" -ForegroundColor Green }
function Write-Warn  { param($Msg) Write-Host "! $Msg" -ForegroundColor Yellow }
function Write-Err   { param($Msg) Write-Host "✗ $Msg" -ForegroundColor Red }
function Write-Info  { param($Msg) Write-Host "… $Msg" -ForegroundColor DarkGray }
function Write-Title { param($Msg) Write-Host "`n== $Msg ==" -ForegroundColor Cyan }

# ---------- 工具函数 ----------
function Test-AdminRights {
    $current = [Security.Principal.WindowsPrincipal]::new(
        [Security.Principal.WindowsIdentity]::GetCurrent())
    return $current.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
}

function Ensure-Admin {
    if (-not (Test-AdminRights)) {
        Write-Err "需要管理员权限运行。请右键 PowerShell → 以管理员身份运行 → 重新执行此脚本"
        exit 1
    }
}

function Test-PortListening { param([int]$Port)
    try {
        $conn = Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue
        return [bool]$conn
    } catch { return $false }
}

function Get-PortPids { param([int]$Port)
    try {
        Get-NetTCPConnection -LocalPort $Port -State Listen -ErrorAction SilentlyContinue |
            Select-Object -ExpandProperty OwningProcess -Unique
    } catch { @() }
}

function Test-HttpOk { param([string]$Path = '')
    try {
        $r = Invoke-WebRequest -Uri "http://localhost:$WebPort/$Path" -UseBasicParsing -TimeoutSec 2 -ErrorAction Stop
        return [int]$r.StatusCode
    } catch { return 0 }
}

function Test-IsRunning {
    if ((Test-HttpOk 'api/snapshot') -eq 200) { return $true }
    if (Test-PortListening -Port $WebPort)    { return $true }
    return $false
}

# ============================================================
# 子命令
# ============================================================

function Invoke-Install {
    Write-Title "首次部署"

    if (-not (Get-Command python -ErrorAction SilentlyContinue) -and
        -not (Get-Command python3 -ErrorAction SilentlyContinue)) {
        Write-Err "未找到 python，请先安装 Python 3.9+ (https://python.org)"
        exit 1
    }
    $pythonExe = Get-Command python -ErrorAction SilentlyContinue
    if (-not $pythonExe) { $pythonExe = Get-Command python3 }

    if (-not (Test-Path $VenvDir)) {
        Write-Info "创建 venv: $VenvDir"
        & $pythonExe.Source -m venv $VenvDir
    } else {
        Write-Ok "venv 已存在"
    }

    Write-Info "升级 pip"
    & $Py -m pip install --quiet --upgrade pip

    Write-Info "安装依赖（这一步较慢）"
    & $Pip install --quiet -r (Join-Path $ScriptDir 'requirements.txt')

    Write-Info "验证依赖"
    & $Py -c "import fastapi, uvicorn, scapy.all, psutil, mitmproxy.tools.dump; print('dependencies ok')"
    Write-Ok "依赖安装完成"

    if (-not (Test-Path $CertPem)) {
        Write-Warn "mitmproxy 根证书还未生成（首次启动代理后会生成于 $CertPem）"
        Write-Info "之后执行: .\cbm.ps1 cert-info  来查看信任证书的方法"
    }

    Invoke-Doctor
}

function Invoke-Start {
    if (-not (Test-Path $Py)) {
        Write-Err "未安装，请先执行: .\cbm.ps1 install"; exit 1
    }
    if (Test-IsRunning) {
        Write-Warn "服务已在运行"
        Write-Ok   "页面: http://localhost:$WebPort"
        return
    }
    Ensure-Admin
    Write-Title "启动监控服务"

    # 清理端口占用
    $busyPids = Get-PortPids -Port $WebPort
    if ($busyPids) {
        Write-Warn "$WebPort 端口被占用 (PID: $($busyPids -join ',')), 尝试清理"
        $busyPids | ForEach-Object { Stop-Process -Id $_ -Force -ErrorAction SilentlyContinue }
        Start-Sleep -Milliseconds 500
    }

    Write-Info "启动 server.py（后台运行）"
    if (Test-Path $LogFile) { Clear-Content $LogFile }
    $proc = Start-Process -FilePath $Py -ArgumentList "`"$ServerPy`"" `
        -WorkingDirectory $ScriptDir `
        -WindowStyle Hidden `
        -RedirectStandardOutput $LogFile `
        -RedirectStandardError  "$LogFile.err" `
        -PassThru
    $proc.Id | Out-File $PidFile -Encoding ascii

    # 等端口就绪（5 秒超时）
    for ($i = 0; $i -lt 50; $i++) {
        if ((Test-HttpOk 'api/snapshot') -eq 200) {
            Write-Ok "服务已启动 (PID=$($proc.Id))"
            Write-Ok "页面: http://localhost:$WebPort"
            return
        }
        Start-Sleep -Milliseconds 100
    }
    Write-Err "服务启动超时，最近日志："
    if (Test-Path $LogFile) { Get-Content $LogFile -Tail 30 }
    if (Test-Path "$LogFile.err") { Get-Content "$LogFile.err" -Tail 30 }
    exit 1
}

function Invoke-Stop {
    Write-Title "停止监控服务"

    # 1) 通过 API 关代理
    if ((Test-HttpOk 'api/proxy/status') -eq 200) {
        Write-Info "停止 mitmproxy"
        try {
            Invoke-WebRequest -Uri "http://localhost:$WebPort/api/proxy/stop" `
                -Method POST -UseBasicParsing -TimeoutSec 2 | Out-Null
        } catch {}
    }

    # 2) 收集所有相关 PID
    $pids = @()
    if (Test-Path $PidFile) {
        $pids += (Get-Content $PidFile -ErrorAction SilentlyContinue) -as [int]
    }
    $pids += Get-PortPids -Port $WebPort
    $pids += Get-CimInstance Win32_Process -Filter "Name='python.exe'" `
        | Where-Object { $_.CommandLine -match 'server\.py|cbmonitoring|upload' } `
        | Select-Object -ExpandProperty ProcessId
    $pids = $pids | Where-Object { $_ -gt 0 } | Sort-Object -Unique

    if ($pids) {
        Write-Info "找到进程: $($pids -join ',')"
        $pids | ForEach-Object { Stop-Process -Id $_ -Force -ErrorAction SilentlyContinue }
        Start-Sleep -Milliseconds 500
    }

    Remove-Item $PidFile -ErrorAction SilentlyContinue

    # 3) 验证
    if (Test-IsRunning) {
        Write-Err "停止失败！HTTP 仍可访问，请人工检查"
        return
    }
    Write-Ok "已停止（端口 $WebPort 已释放）"
}

function Invoke-Restart {
    try { Invoke-Stop } catch {}
    Start-Sleep -Milliseconds 300
    Invoke-Start
}

function Invoke-Status {
    Write-Title "服务状态"
    $httpRoot  = Test-HttpOk
    $httpSnap  = Test-HttpOk 'api/snapshot'
    $httpProxy = Test-HttpOk 'api/proxy/status'

    if ($httpSnap -eq 200) {
        Write-Ok "服务运行中（HTTP 探活通过）"
    } else {
        Write-Warn "服务未运行"
    }
    Write-Info "Web /            → HTTP $httpRoot"
    Write-Info "API snapshot     → HTTP $httpSnap"
    Write-Info "API proxy/status → HTTP $httpProxy"

    if ($httpProxy -eq 200) {
        Write-Host "----- /api/proxy/status -----"
        try {
            Invoke-WebRequest -Uri "http://localhost:$WebPort/api/proxy/status" -UseBasicParsing |
                Select-Object -ExpandProperty Content | ConvertFrom-Json | ConvertTo-Json
        } catch {}
    }

    Write-Host ""
    Write-Info "端口监听:"
    foreach ($p in @($WebPort, $ProxyPort)) {
        $conn = Get-NetTCPConnection -LocalPort $p -State Listen -ErrorAction SilentlyContinue
        if ($conn) {
            $conn | ForEach-Object {
                $proc = Get-Process -Id $_.OwningProcess -ErrorAction SilentlyContinue
                Write-Host "    :$p  PID=$($_.OwningProcess)  $($proc.ProcessName)"
            }
        } else {
            Write-Host "    :$p  (无监听)"
        }
    }
}

function Invoke-Logs {
    if (-not (Test-Path $LogFile)) {
        Write-Err "日志文件不存在: $LogFile"; exit 1
    }
    Get-Content $LogFile -Tail 100 -Wait
}

function Invoke-CertInfo {
    Write-Title "mitmproxy 根证书 · 手动操作指引"

    if (Test-Path $CertPem) {
        Write-Ok "证书已生成: $CertPem"
    } else {
        Write-Warn "证书还未生成"
        Write-Host ""
        Write-Host "首次启动 mitmproxy 后会自动生成。流程："
        Write-Host "  1) .\cbm.ps1 start"
        Write-Host "  2) 浏览器打开 http://localhost:$WebPort → HTTPS 解密 Tab → 点「启动代理」"
        Write-Host "  3) 回到终端再执行 .\cbm.ps1 cert-info 查看"
        return
    }

    # 检查证书是否已在受信任的根证书颁发机构中
    $imported = Get-ChildItem -Path Cert:\LocalMachine\Root |
        Where-Object { $_.Subject -match 'mitmproxy' -or $_.FriendlyName -match 'mitmproxy' }
    if ($imported) {
        Write-Ok "证书已加入「本地计算机\受信任的根证书颁发机构」"
    } else {
        Write-Warn "证书还未加入系统证书存储"
    }

    Write-Host ""
    Write-Host "── 信任根证书（手动执行，需管理员权限）──" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "方式 A · PowerShell（推荐）:" -ForegroundColor Cyan
    Write-Host "  Import-Certificate -FilePath `"$CertCer`" \" -ForegroundColor Green
    Write-Host "    -CertStoreLocation Cert:\LocalMachine\Root" -ForegroundColor Green
    Write-Host ""
    Write-Host "  注：mitmproxy 默认生成 .pem，需先转 .cer："
    Write-Host "  Copy-Item `"$CertPem`" `"$CertCer`""
    Write-Host ""
    Write-Host "方式 B · certutil (CMD/PowerShell 都行):"
    Write-Host "  certutil -addstore -f Root `"$CertPem`"" -ForegroundColor Green
    Write-Host ""
    Write-Host "方式 C · MMC GUI:"
    Write-Host "  win+R → mmc → 文件 → 添加/删除管理单元 → 证书 → 计算机账户"
    Write-Host "  → 受信任的根证书颁发机构 → 证书 → 右键 所有任务 → 导入 → 选择 $CertPem"
    Write-Host ""
    Write-Host "── 取消信任 ──" -ForegroundColor Cyan
    Write-Host "  certutil -delstore Root mitmproxy" -ForegroundColor Green
    Write-Host ""
    Write-Host "── 文件位置 ──" -ForegroundColor Cyan
    Write-Host "  PEM:  $CertPem"
    Write-Host "  P12:  $CertP12"
}

function Invoke-ProxyStart {
    if (-not (Test-IsRunning)) { Invoke-Start }
    Write-Title "启动 mitmproxy（仅启动监听，不修改系统代理）"

    Write-Info "启动 mitmproxy 监听 :$ProxyPort"
    $body = @{ port = $ProxyPort } | ConvertTo-Json
    try {
        $resp = Invoke-WebRequest -Uri "http://localhost:$WebPort/api/proxy/start" `
            -Method POST -ContentType 'application/json' `
            -Body $body -UseBasicParsing
        $resp.Content | ConvertFrom-Json | ConvertTo-Json
        if (($resp.Content | ConvertFrom-Json).status -eq 'running') {
            Write-Ok "mitmproxy 已在 :$ProxyPort 监听"
        } else {
            Write-Err "启动失败，看上面错误信息"
            return
        }
    } catch {
        Write-Err "启动失败: $_"
        return
    }

    Write-Host ""
    Write-Host "── 接下来手动配置（任选一种）──" -ForegroundColor Cyan
    Write-Host ""
    Write-Host "方式 1 · 只让 CodeBuddy IDE 走代理（推荐，最干净）:" -ForegroundColor Cyan
    Write-Host "  IDE 设置 (Ctrl+,) → 搜 proxy → http.proxy 填:"
    Write-Host "    http://127.0.0.1:$ProxyPort" -ForegroundColor Green
    Write-Host "  然后完全退出 IDE 再打开"
    Write-Host ""
    Write-Host "方式 2 · 命令行带环境变量启动 IDE:" -ForegroundColor Cyan
    Write-Host '  $env:HTTP_PROXY  = "http://127.0.0.1:' + $ProxyPort + '"' -ForegroundColor Green
    Write-Host '  $env:HTTPS_PROXY = "http://127.0.0.1:' + $ProxyPort + '"' -ForegroundColor Green
    Write-Host '  Start-Process "C:\Path\To\CodeBuddy.exe"' -ForegroundColor Green
    Write-Host ""
    Write-Host "方式 3 · 整机系统代理（影响所有 App，用完记得关）:" -ForegroundColor Cyan
    Write-Host "  Set-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' \" -ForegroundColor Green
    Write-Host "    ProxyEnable 1; \" -ForegroundColor Green
    Write-Host "  Set-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' \" -ForegroundColor Green
    Write-Host "    ProxyServer '127.0.0.1:$ProxyPort'" -ForegroundColor Green
    Write-Host "  关闭：把 ProxyEnable 改为 0" -ForegroundColor Green
    Write-Host ""
    Write-Host "── 第一次还需要信任根证书 ──" -ForegroundColor Cyan
    Write-Host "  .\cbm.ps1 cert-info"
    Write-Host ""
    Write-Host "打开监控页面: http://localhost:$WebPort" -ForegroundColor Cyan
}

function Invoke-ProxyStop {
    Write-Title "停止 mitmproxy（不动系统代理设置）"
    if ((Test-HttpOk 'api/proxy/status') -eq 200) {
        try {
            Invoke-WebRequest -Uri "http://localhost:$WebPort/api/proxy/stop" `
                -Method POST -UseBasicParsing | Out-Null
            Write-Ok "已停止"
        } catch {
            Write-Warn "调用失败: $_"
        }
    } else {
        Write-Warn "server 未运行或代理 API 不可用"
    }

    # 检查系统代理是否还开着
    $reg = Get-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' `
        -Name ProxyEnable -ErrorAction SilentlyContinue
    if ($reg.ProxyEnable -eq 1) {
        Write-Host ""
        Write-Warn "检测到系统代理仍开启，如不再需要请手动关闭："
        Write-Host "  Set-ItemProperty 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings' ProxyEnable 0" -ForegroundColor Green
    }
}

function Invoke-Open {
    if (-not (Test-IsRunning)) {
        Write-Warn "服务未运行，先启动"
        Invoke-Start
    }
    Start-Process "http://localhost:$WebPort"
}

function Invoke-Analyze {
    if (-not (Test-Path $NdjsonLog) -or (Get-Item $NdjsonLog).Length -eq 0) {
        Write-Err "日志文件不存在或为空: $NdjsonLog"; exit 1
    }
    & $Py (Join-Path $ScriptDir 'analyze_requests.py') $NdjsonLog
}

function Invoke-Clean {
    Write-Title "清理（保留代码与 venv）"
    try { Invoke-Stop } catch {}
    Remove-Item $LogFile, "$LogFile.err", $PidFile, $NdjsonLog -ErrorAction SilentlyContinue
    Write-Ok "已清理日志与 PID 文件"
}

function Invoke-Purge {
    Write-Title "卸载（保留代码、保留根证书）"
    try { Invoke-Stop } catch {}

    $ans = Read-Host "确认删除 venv + 所有日志? [y/N]"
    if ($ans -notmatch '^[yY]$') { Write-Warn "已取消"; return }

    Remove-Item -Recurse -Force $VenvDir -ErrorAction SilentlyContinue
    Remove-Item $LogFile, "$LogFile.err", $PidFile, $NdjsonLog -ErrorAction SilentlyContinue
    Write-Ok "已卸载"

    Write-Host ""
    Write-Host "代码文件保留在 $ScriptDir"
    Write-Host "mitmproxy 根证书保留在 $env:USERPROFILE\.mitmproxy"
    Write-Host "如需移除根证书，手动执行（管理员）:"
    Write-Host "  certutil -delstore Root mitmproxy" -ForegroundColor Green
    Write-Host "  Remove-Item -Recurse $env:USERPROFILE\.mitmproxy" -ForegroundColor Green
}

function Invoke-Doctor {
    Write-Title "环境自检"
    $okAll = $true

    $py = Get-Command python -ErrorAction SilentlyContinue
    if (-not $py) { $py = Get-Command python3 -ErrorAction SilentlyContinue }
    if ($py) { Write-Ok "python: $((& $py.Source --version 2>&1) -replace '`r','')" }
    else { Write-Err "未找到 python"; $okAll = $false }

    if (Test-Path $Py) {
        Write-Ok "venv: $(& $Py --version 2>&1)"
    } else {
        Write-Warn "venv 未创建，运行: .\cbm.ps1 install"; $okAll = $false
    }

    if (Test-Path $Py) {
        try {
            & $Py -c "import fastapi, uvicorn, scapy.all, psutil, mitmproxy.tools.dump" 2>$null
            if ($LASTEXITCODE -eq 0) { Write-Ok "Python 依赖完整" }
            else { Write-Err "Python 依赖缺失，运行: .\cbm.ps1 install"; $okAll = $false }
        } catch { Write-Err "依赖检查失败"; $okAll = $false }
    }

    if (Test-Path $CertPem) {
        Write-Ok "mitmproxy 根证书已生成: $CertPem"
        $imported = Get-ChildItem -Path Cert:\LocalMachine\Root -ErrorAction SilentlyContinue |
            Where-Object { $_.Subject -match 'mitmproxy' }
        if ($imported) { Write-Ok "根证书已加入系统受信任根" }
        else { Write-Warn "根证书未信任，运行: .\cbm.ps1 cert-info" }
    } else {
        Write-Warn "根证书未生成（首次启动代理后会自动生成）"
    }

    if (Test-PortListening -Port $WebPort) {
        Write-Ok "Web 端口 $WebPort 已监听"
    } else {
        Write-Warn "Web 端口 $WebPort 未监听（服务未启动）"
    }
    if (Test-PortListening -Port $ProxyPort) {
        Write-Ok "代理端口 $ProxyPort 已监听"
    } else {
        Write-Info "代理端口 $ProxyPort 空闲（代理未启动）"
    }

    Write-Ok "管理员权限: $(if (Test-AdminRights){'是'}else{'否（启动 server 需要管理员）'})"

    if ($okAll) { Write-Ok "自检通过" } else { Write-Warn "自检发现问题，按上面提示修复" }
}

function Invoke-Help {
    @'
==============================================================================
CodeBuddy 流量监控 · Windows 一键管理脚本（PowerShell）
------------------------------------------------------------------------------
用法:
  .\cbm.ps1 install        首次部署（创建 venv + 装依赖）
  .\cbm.ps1 start          启动监控（管理员）
  .\cbm.ps1 stop           停止监控
  .\cbm.ps1 restart        重启
  .\cbm.ps1 status         查看运行状态
  .\cbm.ps1 logs           查看 server 日志（tail -f 风格）
  .\cbm.ps1 proxy-start    启动 mitmproxy（不自动改任何代理设置）
  .\cbm.ps1 proxy-stop     停止 mitmproxy
  .\cbm.ps1 cert-info      显示根证书路径与手动信任步骤
  .\cbm.ps1 open           打开监控页面（默认浏览器）
  .\cbm.ps1 analyze        离线分析磁盘日志
  .\cbm.ps1 clean          停服务 + 清缓存日志
  .\cbm.ps1 purge          完全卸载（含 venv、日志；不动根证书）
  .\cbm.ps1 doctor         环境自检：依赖、端口、权限、证书

设计原则：
  • 自动化：venv 安装、server 进程管理、mitmproxy 启停
  • 手动化：根证书的信任 / 取消信任、IDE 或系统代理的开/关

注意:
  • 启动 server 与系统操作需管理员权限。右键 PowerShell → 以管理员身份运行
  • 第一次执行需要先放开脚本签名限制：
      Set-ExecutionPolicy -Scope CurrentUser -ExecutionPolicy RemoteSigned
==============================================================================
'@
}

# ============================================================
# 入口
# ============================================================
switch ($Command) {
    'install'      { Invoke-Install }
    'start'        { Invoke-Start }
    'stop'         { Invoke-Stop }
    'restart'      { Invoke-Restart }
    'status'       { Invoke-Status }
    'logs'         { Invoke-Logs }
    'proxy-start'  { Invoke-ProxyStart }
    'proxy-stop'   { Invoke-ProxyStop }
    'cert-info'    { Invoke-CertInfo }
    'open'         { Invoke-Open }
    'analyze'      { Invoke-Analyze }
    'clean'        { Invoke-Clean }
    'purge'        { Invoke-Purge }
    'doctor'       { Invoke-Doctor }
    default        { Invoke-Help }
}
