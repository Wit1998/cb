"""
FastAPI 后端：
- /                返回前端页面
- /ws              WebSocket，1Hz 推送流量快照（被动抓包）
- /api/snapshot    HTTP 兜底接口

[HTTPS 解密 / mitmproxy 部分]
- /api/proxy/status         查询代理状态
- /api/proxy/start (POST)   启动 mitmproxy（body: {port?, keywords?}）
- /api/proxy/stop (POST)    停止 mitmproxy
- /api/proxy/keywords (POST)  动态调整域名过滤关键词
- /api/proxy/requests       拉取请求列表（since_id）
- /ws/requests              请求列表 WebSocket（增量推送）
- /api/proxy/by-host        按 host 聚合
- /api/system-proxy         辅助：查看 / 设置 macOS 系统代理
"""
import asyncio
import json
import shutil
import subprocess
from pathlib import Path
from typing import Optional

from fastapi import FastAPI, WebSocket, WebSocketDisconnect
from fastapi.responses import FileResponse, JSONResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel

from sniffer import TrafficSniffer
from proxy_service import ProxyService

ROOT = Path(__file__).parent
WEB = ROOT / "web"

app = FastAPI(title="CodeBuddy Traffic Monitor")

sniffer = TrafficSniffer()
proxy = ProxyService()


@app.on_event("startup")
async def _startup():
    sniffer.start()


@app.on_event("shutdown")
async def _shutdown():
    sniffer.stop()
    try:
        proxy.stop()
    except Exception:
        pass


@app.get("/")
async def index():
    return FileResponse(WEB / "index.html")


@app.get("/api/snapshot")
async def snapshot():
    return JSONResponse(sniffer.snapshot_and_reset_window())


@app.websocket("/ws")
async def ws(ws: WebSocket):
    await ws.accept()
    try:
        while True:
            data = sniffer.snapshot_and_reset_window()
            await ws.send_text(json.dumps(data, ensure_ascii=False))
            await asyncio.sleep(1.0)
    except WebSocketDisconnect:
        return
    except Exception:
        try:
            await ws.close()
        except Exception:
            pass


# ---------- mitmproxy / HTTPS 解密 ----------

class StartProxyReq(BaseModel):
    port: int = 8080
    keywords: Optional[list[str]] = None


class KeywordsReq(BaseModel):
    keywords: list[str]


@app.get("/api/proxy/status")
async def proxy_status():
    return JSONResponse(proxy.status)


@app.post("/api/proxy/start")
async def proxy_start(req: StartProxyReq):
    if req.keywords is not None:
        proxy.set_keywords(req.keywords)
    return JSONResponse(proxy.start(port=req.port))


@app.post("/api/proxy/stop")
async def proxy_stop():
    return JSONResponse(proxy.stop())


@app.post("/api/proxy/keywords")
async def proxy_keywords(req: KeywordsReq):
    proxy.set_keywords(req.keywords)
    return JSONResponse({"keywords": proxy.get_keywords()})


@app.get("/api/proxy/requests")
async def proxy_requests(since_id: int = 0, limit: int = 200):
    return JSONResponse({
        "items": proxy.store.list_since(since_id=since_id, limit=limit),
        "stats": proxy.store.stats(),
    })


@app.get("/api/proxy/by-host")
async def proxy_by_host():
    return JSONResponse({"hosts": proxy.store.aggregate_by_host()})


@app.websocket("/ws/requests")
async def ws_requests(ws: WebSocket):
    await ws.accept()
    last_id = 0
    try:
        while True:
            items = proxy.store.list_since(since_id=last_id, limit=100)
            if items:
                last_id = max(it["id"] for it in items)
                await ws.send_text(json.dumps({
                    "type": "items",
                    "items": items,
                    "stats": proxy.store.stats(),
                    "status": proxy.status,
                }, ensure_ascii=False))
            else:
                await ws.send_text(json.dumps({
                    "type": "tick",
                    "stats": proxy.store.stats(),
                    "status": proxy.status,
                }, ensure_ascii=False))
            await asyncio.sleep(1.0)
    except WebSocketDisconnect:
        return
    except Exception:
        try:
            await ws.close()
        except Exception:
            pass


# ---------- 系统代理辅助（macOS） ----------

class SystemProxyReq(BaseModel):
    service: str = "Wi-Fi"
    enable: bool = True
    host: str = "127.0.0.1"
    port: int = 8080


@app.get("/api/system-proxy/services")
async def list_services():
    """列出 macOS 网络服务名称（供 UI 选择）"""
    if not shutil.which("networksetup"):
        return JSONResponse({"services": [], "error": "networksetup not found"})
    try:
        out = subprocess.check_output(
            ["networksetup", "-listallnetworkservices"],
            stderr=subprocess.STDOUT, text=True, timeout=3,
        )
        lines = [l.strip() for l in out.splitlines()
                 if l.strip() and not l.startswith("An asterisk")]
        return JSONResponse({"services": lines})
    except Exception as e:
        return JSONResponse({"services": [], "error": str(e)})


@app.post("/api/system-proxy")
async def system_proxy(req: SystemProxyReq):
    """
    需要 root；若 server.py 是 sudo 启动的，这个就能直接生效。
    设置/关闭 macOS HTTP/HTTPS 代理。
    """
    if not shutil.which("networksetup"):
        return JSONResponse({"ok": False, "error": "networksetup not found"})
    try:
        if req.enable:
            cmds = [
                ["networksetup", "-setwebproxy", req.service, req.host, str(req.port)],
                ["networksetup", "-setsecurewebproxy", req.service, req.host, str(req.port)],
                ["networksetup", "-setwebproxystate", req.service, "on"],
                ["networksetup", "-setsecurewebproxystate", req.service, "on"],
            ]
        else:
            cmds = [
                ["networksetup", "-setwebproxystate", req.service, "off"],
                ["networksetup", "-setsecurewebproxystate", req.service, "off"],
            ]
        for c in cmds:
            subprocess.check_output(c, stderr=subprocess.STDOUT, timeout=3)
        return JSONResponse({"ok": True})
    except subprocess.CalledProcessError as e:
        return JSONResponse({"ok": False, "error": e.output if hasattr(e, "output") else str(e)})
    except Exception as e:
        return JSONResponse({"ok": False, "error": str(e)})


# 静态资源
if WEB.exists():
    app.mount("/static", StaticFiles(directory=str(WEB)), name="static")


if __name__ == "__main__":
    import uvicorn
    print("=" * 60)
    print("CodeBuddy Traffic Monitor")
    print("Open: http://localhost:8765")
    print("Note: needs root to capture packets (sudo).")
    print("=" * 60)
    uvicorn.run(app, host="127.0.0.1", port=8765, log_level="warning")
