#!/usr/bin/env bash
# ==============================================================================
# CodeBuddy 流量监控 · 一键部署/管理脚本
# ------------------------------------------------------------------------------
# 用法:
#   ./cbm.sh install        首次部署（创建 venv + 装依赖）
#   ./cbm.sh start          启动监控（后台，sudo）
#   ./cbm.sh stop           停止监控
#   ./cbm.sh restart        重启
#   ./cbm.sh status         查看运行状态 + 验证 API
#   ./cbm.sh logs           查看 server 日志
#   ./cbm.sh proxy-start    启动 mitmproxy（不自动改任何代理设置）
#   ./cbm.sh proxy-stop     停止 mitmproxy
#   ./cbm.sh cert-info      显示根证书路径与手动信任步骤
#   ./cbm.sh open           打开监控页面
#   ./cbm.sh analyze        离线分析磁盘日志
#   ./cbm.sh clean          停服务 + 清缓存日志（保留代码与 venv）
#   ./cbm.sh purge          完全卸载（含 venv、日志；不动根证书）
#   ./cbm.sh doctor         环境自检：依赖、端口、权限、证书
#
# 设计原则：
#   • 自动化：venv 安装、server 进程管理、mitmproxy 启停
#   • 手动化：根证书的信任 / 取消信任、IDE 或系统代理的开/关
#     （这两件事改动系统状态，建议自己掌握节奏）
# ==============================================================================
set -euo pipefail

# ---------- 路径与配置 ----------
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

VENV_DIR="$SCRIPT_DIR/.venv"
PY="$VENV_DIR/bin/python"
PIP="$VENV_DIR/bin/pip"
SERVER="$SCRIPT_DIR/server.py"
LOG_FILE="${CBM_SERVER_LOG:-/tmp/cbm_server.log}"
PID_FILE="${CBM_PID_FILE:-/tmp/cbm_server.pid}"
NDJSON="${CBM_LOG_FILE:-/tmp/cbm_requests.ndjson}"

WEB_PORT="${CBM_WEB_PORT:-8765}"
PROXY_PORT="${CBM_PROXY_PORT:-8090}"
NET_SERVICE="${CBM_NET_SERVICE:-Wi-Fi}"

CERT_FILE="$HOME/.mitmproxy/mitmproxy-ca-cert.pem"

# ---------- 输出配色 ----------
if [[ -t 1 ]]; then
    C_OK="\033[32m"; C_WARN="\033[33m"; C_ERR="\033[31m"; C_DIM="\033[2m"; C_RST="\033[0m"; C_B="\033[1m"
else
    C_OK=""; C_WARN=""; C_ERR=""; C_DIM=""; C_RST=""; C_B=""
fi
ok()    { printf "${C_OK}✓${C_RST} %s\n" "$*"; }
warn()  { printf "${C_WARN}!${C_RST} %s\n" "$*"; }
err()   { printf "${C_ERR}✗${C_RST} %s\n" "$*" >&2; }
info()  { printf "${C_DIM}…${C_RST} %s\n" "$*"; }
title() { printf "\n${C_B}== %s ==${C_RST}\n" "$*"; }

# ---------- 工具函数 ----------
need_macos() {
    [[ "$(uname -s)" == "Darwin" ]] || { err "本脚本仅支持 macOS"; exit 1; }
}

require_python3() {
    command -v python3 >/dev/null 2>&1 || { err "未找到 python3，请先安装"; exit 1; }
}

is_running() {
    if [[ -f "$PID_FILE" ]]; then
        local pid; pid=$(cat "$PID_FILE" 2>/dev/null || true)
        if [[ -n "${pid:-}" ]] && sudo -n kill -0 "$pid" 2>/dev/null; then
            return 0
        fi
    fi
    # 兜底：看端口
    lsof -nP -iTCP:"$WEB_PORT" -sTCP:LISTEN >/dev/null 2>&1
}

http_ok() {
    curl -s -o /dev/null -w "%{http_code}" "http://localhost:$WEB_PORT/$1" 2>/dev/null || echo "000"
}

ensure_sudo() {
    # 一次性获取 sudo 票据，后续脚本里用 sudo -n
    if ! sudo -n true 2>/dev/null; then
        info "需要 sudo 权限（抓包/绑定本机端口/系统代理）"
        sudo -v || { err "未取得 sudo 权限"; exit 1; }
    fi
    # 在后台续期票据，直到本脚本结束
    ( while true; do sudo -n true; sleep 50; done ) 2>/dev/null &
    SUDO_KEEPALIVE_PID=$!
    trap 'kill "$SUDO_KEEPALIVE_PID" 2>/dev/null || true' EXIT
}

# ============================================================
# 子命令
# ============================================================

cmd_install() {
    need_macos
    require_python3
    title "首次部署"

    if [[ ! -d "$VENV_DIR" ]]; then
        info "创建 venv: $VENV_DIR"
        python3 -m venv "$VENV_DIR"
    else
        ok "venv 已存在"
    fi

    info "升级 pip"
    "$PIP" install --quiet --upgrade pip

    info "安装依赖（这一步较慢）"
    "$PIP" install --quiet -r "$SCRIPT_DIR/requirements.txt"

    "$PY" - <<'PY'
import importlib, sys
for m in ('fastapi', 'uvicorn', 'scapy.all', 'psutil', 'mitmproxy.tools.dump'):
    importlib.import_module(m)
print("dependencies ok")
PY
    ok "依赖安装完成"

    if [[ ! -f "$CERT_FILE" ]]; then
        warn "mitmproxy 根证书还未生成（首次启动代理后会生成于 $CERT_FILE）"
        info "之后执行: $0 trust-cert  来信任证书"
    fi

    cmd_doctor || true
}

cmd_start() {
    need_macos
    if [[ ! -x "$PY" ]]; then
        err "未安装，请先执行: $0 install"; exit 1
    fi

    if is_running; then
        warn "服务已在运行（PID=$(cat "$PID_FILE" 2>/dev/null || echo '?')）"
        ok "页面: http://localhost:$WEB_PORT"
        return 0
    fi

    title "启动监控服务"
    ensure_sudo

    # 清掉端口上残留的进程（比如挂起的 nohup）
    if lsof -nP -iTCP:"$WEB_PORT" -sTCP:LISTEN >/dev/null 2>&1; then
        warn "$WEB_PORT 端口被占用，尝试清理"
        sudo -n lsof -nP -iTCP:"$WEB_PORT" -sTCP:LISTEN -t 2>/dev/null \
            | xargs -I {} sudo -n kill -9 {} 2>/dev/null || true
        sleep 0.5
    fi

    info "启动 server.py（root，后台运行）"
    : > "$LOG_FILE"
    sudo -n bash -c "cd '$SCRIPT_DIR' && nohup '$PY' '$SERVER' >>'$LOG_FILE' 2>&1 & echo \$! > '$PID_FILE'"
    sudo -n chown "$USER" "$PID_FILE" "$LOG_FILE" 2>/dev/null || true

    # 等待端口就绪（最多 5 秒）
    for i in {1..50}; do
        if [[ "$(http_ok api/snapshot)" == "200" ]]; then
            ok "服务已启动（PID=$(cat "$PID_FILE" 2>/dev/null || echo '?')）"
            ok "页面: http://localhost:$WEB_PORT"
            return 0
        fi
        sleep 0.1
    done

    err "服务启动超时，最近日志："
    tail -n 30 "$LOG_FILE" 2>/dev/null || true
    exit 1
}

cmd_stop() {
    title "停止监控服务"
    ensure_sudo

    # 先尝试关代理 & 系统代理
    if [[ "$(http_ok api/proxy/status)" == "200" ]]; then
        info "停止 mitmproxy"
        curl -s -X POST "http://localhost:$WEB_PORT/api/proxy/stop" >/dev/null || true
    fi

    if [[ -f "$PID_FILE" ]]; then
        local pid; pid=$(cat "$PID_FILE" 2>/dev/null || true)
        if [[ -n "${pid:-}" ]]; then
            sudo -n kill "$pid" 2>/dev/null || true
            sleep 0.5
        fi
        rm -f "$PID_FILE"
    fi

    # 兜底
    sudo -n pkill -9 -f "upload/.venv/bin/python" 2>/dev/null || true
    sudo -n pkill -9 -f "upload/server.py" 2>/dev/null || true

    ok "已停止"
}

cmd_restart() { cmd_stop || true; sleep 0.3; cmd_start; }

cmd_status() {
    title "服务状态"
    if is_running; then
        ok "进程运行中（PID=$(cat "$PID_FILE" 2>/dev/null || echo '?')）"
    else
        warn "进程未运行"
    fi

    info "Web /        → HTTP $(http_ok '')"
    info "API snapshot → HTTP $(http_ok api/snapshot)"
    info "API proxy    → HTTP $(http_ok api/proxy/status)"

    if [[ "$(http_ok api/proxy/status)" == "200" ]]; then
        echo "----- /api/proxy/status -----"
        curl -s "http://localhost:$WEB_PORT/api/proxy/status" | python3 -m json.tool 2>/dev/null || true
    fi

    echo
    info "端口监听:"
    lsof -nP -iTCP:"$WEB_PORT" -sTCP:LISTEN 2>/dev/null | sed 's/^/    /' || true
    lsof -nP -iTCP:"$PROXY_PORT" -sTCP:LISTEN 2>/dev/null | sed 's/^/    /' || true
}

cmd_logs() {
    if [[ ! -f "$LOG_FILE" ]]; then
        err "日志文件不存在: $LOG_FILE"; exit 1
    fi
    tail -n 100 -f "$LOG_FILE"
}

cmd_cert_info() {
    title "mitmproxy 根证书 · 手动操作指引"

    if [[ -f "$CERT_FILE" ]]; then
        ok "证书已生成: $CERT_FILE"
    else
        warn "证书还未生成"
        echo
        echo "首次启动 mitmproxy 后会自动生成。流程："
        echo "  1) $0 start"
        echo "  2) 浏览器打开 http://localhost:$WEB_PORT → HTTPS 解密 Tab → 点「启动代理」"
        echo "  3) 回到终端再执行 $0 cert-info 查看"
        return 0
    fi

    if security find-certificate -c "mitmproxy" /Library/Keychains/System.keychain >/dev/null 2>&1; then
        ok "证书已在系统钥匙串中（如已被信任，IDE/浏览器即可正常用）"
    else
        warn "证书还未加入系统钥匙串"
    fi

    cat <<EOF

${C_B}── 信任根证书（手动执行）──${C_RST}
方式 A · 命令行（推荐）:
  ${C_OK}sudo security add-trusted-cert -d -r trustRoot \\
    -k /Library/Keychains/System.keychain \\
    "$CERT_FILE"${C_RST}

方式 B · 钥匙串访问 GUI:
  open ~/.mitmproxy/
  双击 mitmproxy-ca-cert.pem → 钥匙串选「系统」 → 添加
  钥匙串访问中找到 "mitmproxy" → 双击 → 信任 → "使用此证书时" 选 "始终信任"

方式 C · 移动设备:
  open ~/.mitmproxy/   （把 .pem 通过 AirDrop/邮件发到手机，按提示安装并到设置→通用→关于本机→证书信任设置 里启用）

${C_B}── 取消信任 ──${C_RST}
  ${C_OK}sudo security delete-certificate -c "mitmproxy" /Library/Keychains/System.keychain${C_RST}

${C_B}── 文件位置 ──${C_RST}
  PEM:  $CERT_FILE
  P12:  $HOME/.mitmproxy/mitmproxy-ca.p12
EOF
}

cmd_proxy_start() {
    is_running || cmd_start
    title "启动 mitmproxy（仅启动监听，不修改系统代理）"

    info "启动 mitmproxy 监听 :$PROXY_PORT"
    local resp
    resp=$(curl -s -X POST "http://localhost:$WEB_PORT/api/proxy/start" \
        -H 'Content-Type: application/json' \
        --data-raw "{\"port\":$PROXY_PORT}")
    echo "$resp" | python3 -m json.tool 2>/dev/null || echo "$resp"

    if echo "$resp" | grep -q '"status": *"running"'; then
        ok "mitmproxy 已在 :$PROXY_PORT 监听"
    else
        err "启动失败，看上面错误信息"
        return 1
    fi

    cat <<EOF

${C_B}── 接下来手动配置（任选一种）──${C_RST}

方式 1 · 只让 CodeBuddy IDE 走代理（推荐，最干净）:
  IDE 设置 (Cmd+,) → 搜 proxy → http.proxy 填:
    ${C_OK}http://127.0.0.1:$PROXY_PORT${C_RST}
  然后 Cmd+Q 完全退出再打开 IDE

方式 2 · Electron / VSCode 系，命令行带环境变量启动:
  ${C_OK}HTTP_PROXY=http://127.0.0.1:$PROXY_PORT HTTPS_PROXY=http://127.0.0.1:$PROXY_PORT \\
    open -a CodeBuddy${C_RST}

方式 3 · 整机系统代理（影响所有 App，用完记得关）:
  ${C_OK}sudo networksetup -setwebproxy       Wi-Fi 127.0.0.1 $PROXY_PORT
  sudo networksetup -setsecurewebproxy Wi-Fi 127.0.0.1 $PROXY_PORT${C_RST}
  关闭:
  ${C_OK}sudo networksetup -setwebproxystate       Wi-Fi off
  sudo networksetup -setsecurewebproxystate Wi-Fi off${C_RST}

${C_B}── 第一次还需要信任根证书 ──${C_RST}
  $0 cert-info

打开监控页面: http://localhost:$WEB_PORT
EOF
}

cmd_proxy_stop() {
    title "停止 mitmproxy（不动系统代理设置）"
    if [[ "$(http_ok api/proxy/status)" == "200" ]]; then
        local resp
        resp=$(curl -s -X POST "http://localhost:$WEB_PORT/api/proxy/stop")
        echo "$resp" | python3 -m json.tool 2>/dev/null || echo "$resp"
        ok "已停止"
    else
        warn "server 未运行或代理 API 不可用"
    fi

    if networksetup -getwebproxy Wi-Fi 2>/dev/null | grep -q "Enabled: Yes" \
       || networksetup -getsecurewebproxy Wi-Fi 2>/dev/null | grep -q "Enabled: Yes"; then
        cat <<EOF

${C_WARN}!${C_RST} 检测到 Wi-Fi 系统代理仍开启，如不再需要请手动关闭：
  ${C_OK}sudo networksetup -setwebproxystate       Wi-Fi off
  sudo networksetup -setsecurewebproxystate Wi-Fi off${C_RST}
EOF
    fi
}

cmd_open() {
    is_running || { warn "服务未运行，先启动"; cmd_start; }
    open "http://localhost:$WEB_PORT"
}

cmd_analyze() {
    if [[ ! -s "$NDJSON" ]]; then
        err "日志文件不存在或为空: $NDJSON"; exit 1
    fi
    "$PY" "$SCRIPT_DIR/analyze_requests.py" "$NDJSON"
}

cmd_clean() {
    title "清理（保留代码与 venv）"
    cmd_stop || true
    rm -f "$LOG_FILE" "$PID_FILE" "$NDJSON"
    ok "已清理日志与 PID 文件"
}

cmd_purge() {
    title "卸载（保留代码、保留根证书）"
    cmd_stop || true

    read -r -p "确认删除 venv + 所有日志? [y/N] " ans
    [[ "$ans" == "y" || "$ans" == "Y" ]] || { warn "已取消"; return 0; }

    rm -rf "$VENV_DIR"
    rm -f "$LOG_FILE" "$PID_FILE" "$NDJSON"
    ok "已卸载"
    cat <<EOF

代码文件保留在 $SCRIPT_DIR
mitmproxy 根证书保留在 $HOME/.mitmproxy/
如需移除根证书，手动执行:
  ${C_OK}sudo security delete-certificate -c "mitmproxy" /Library/Keychains/System.keychain${C_RST}
  ${C_OK}rm -rf $HOME/.mitmproxy${C_RST}
EOF
}

cmd_doctor() {
    title "环境自检"
    local ok_all=1

    if command -v python3 >/dev/null 2>&1; then
        ok "python3: $(python3 --version 2>&1)"
    else
        err "未找到 python3"; ok_all=0
    fi

    if [[ -x "$PY" ]]; then
        ok "venv: $("$PY" --version 2>&1)"
    else
        warn "venv 未创建，运行: $0 install"; ok_all=0
    fi

    if [[ -x "$PY" ]]; then
        if "$PY" -c "import fastapi, uvicorn, scapy.all, psutil, mitmproxy.tools.dump" 2>/dev/null; then
            ok "Python 依赖完整"
        else
            err "Python 依赖缺失，运行: $0 install"; ok_all=0
        fi
    fi

    if [[ -f "$CERT_FILE" ]]; then
        ok "mitmproxy 根证书已生成: $CERT_FILE"
        if security find-certificate -c "mitmproxy" /Library/Keychains/System.keychain >/dev/null 2>&1; then
            ok "根证书已加入系统钥匙串"
        else
            warn "根证书未信任，运行: $0 trust-cert"
        fi
    else
        warn "根证书未生成（首次启动代理后会自动生成）"
    fi

    if lsof -nP -iTCP:"$WEB_PORT" -sTCP:LISTEN >/dev/null 2>&1; then
        ok "Web 端口 $WEB_PORT 已监听"
    else
        warn "Web 端口 $WEB_PORT 未监听（服务未启动）"
    fi
    if lsof -nP -iTCP:"$PROXY_PORT" -sTCP:LISTEN >/dev/null 2>&1; then
        ok "代理端口 $PROXY_PORT 已监听"
    else
        info "代理端口 $PROXY_PORT 空闲（代理未启动）"
    fi

    if command -v networksetup >/dev/null 2>&1; then
        ok "networksetup 可用"
        local cur
        cur=$(networksetup -getwebproxy "$NET_SERVICE" 2>/dev/null | head -4 | tr '\n' ' ' || true)
        info "当前 $NET_SERVICE 代理: $cur"
    fi

    [[ "$ok_all" == "1" ]] && ok "自检通过" || warn "自检发现问题，按上面提示修复"
}

cmd_help() {
    sed -n '2,/^# ===/p' "$0" | sed 's/^# \{0,1\}//' | head -25
}

# ============================================================
# 入口
# ============================================================
SUB="${1:-help}"; shift || true

case "$SUB" in
    install)       cmd_install "$@" ;;
    start)         cmd_start "$@" ;;
    stop)          cmd_stop "$@" ;;
    restart)       cmd_restart "$@" ;;
    status)        cmd_status "$@" ;;
    logs)          cmd_logs "$@" ;;
    proxy-start)   cmd_proxy_start "$@" ;;
    proxy-stop)    cmd_proxy_stop "$@" ;;
    cert-info)     cmd_cert_info "$@" ;;
    open)          cmd_open "$@" ;;
    analyze)       cmd_analyze "$@" ;;
    clean)         cmd_clean "$@" ;;
    purge)         cmd_purge "$@" ;;
    doctor)        cmd_doctor "$@" ;;
    help|-h|--help) cmd_help ;;
    *)             err "未知命令: $SUB"; cmd_help; exit 1 ;;
esac
