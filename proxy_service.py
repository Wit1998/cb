"""
内嵌运行 mitmproxy 的代理服务，把抓到的 HTTPS 请求 push 到共享缓冲区。

用法：在 server.py 里 await ProxyService().start(port=8080)
"""
from __future__ import annotations

import asyncio
import json
import os
import threading
import time
from collections import deque
from dataclasses import asdict, dataclass, field
from pathlib import Path
from typing import Deque, List, Optional

from mitmproxy import http
from mitmproxy.options import Options
from mitmproxy.tools.dump import DumpMaster


DEFAULT_KEYWORDS = [
    "codebuddy", "code-buddy", "tencent", "claude", "openai", "anthropic",
    "llm", "copilot", "sentry", "github.copilot", "ai", "embedding",
]
BODY_PREVIEW = 4096   # 请求体预览字节
RING_SIZE = 500       # 内存里保留多少条最新请求
NDJSON_PATH = Path(os.getenv("CBM_LOG_FILE", "/tmp/cbm_requests.ndjson"))


@dataclass
class RequestRecord:
    id: int
    ts: float
    host: str
    port: int
    method: str
    scheme: str
    path: str          # 不含 query
    query: str
    url: str
    status: Optional[int] = None
    req_size: int = 0
    resp_size: int = 0
    req_content_type: str = ""
    resp_content_type: str = ""
    duration_ms: Optional[int] = None
    req_body_preview: str = ""
    req_headers: dict = field(default_factory=dict)
    pname: str = ""    # 进程名（mitmproxy 不易拿到，留空）


class RecordStore:
    """线程安全的环形缓冲，前端轮询/推送都从这里拿"""
    def __init__(self, size: int = RING_SIZE):
        self._buf: Deque[RequestRecord] = deque(maxlen=size)
        self._lock = threading.Lock()
        self._next_id = 1
        self._fp = None
        try:
            NDJSON_PATH.parent.mkdir(parents=True, exist_ok=True)
            self._fp = NDJSON_PATH.open("a", buffering=1)
        except Exception:
            self._fp = None
        # 累计统计
        self.total_count = 0
        self.total_up = 0
        self.total_down = 0

    def _next(self) -> int:
        with self._lock:
            i = self._next_id
            self._next_id += 1
            return i

    def add(self, rec: RequestRecord):
        with self._lock:
            self._buf.append(rec)
            self.total_count += 1
            self.total_up += rec.req_size
            self.total_down += rec.resp_size
        if self._fp:
            try:
                self._fp.write(json.dumps(asdict(rec), ensure_ascii=False) + "\n")
            except Exception:
                pass

    def list_since(self, since_id: int = 0, limit: int = 200) -> List[dict]:
        with self._lock:
            items = [asdict(r) for r in self._buf if r.id > since_id]
        return items[-limit:]

    def aggregate_by_host(self) -> List[dict]:
        with self._lock:
            agg = {}
            for r in self._buf:
                a = agg.setdefault(r.host, {"host": r.host, "count": 0, "up": 0, "down": 0, "paths": set()})
                a["count"] += 1
                a["up"] += r.req_size
                a["down"] += r.resp_size
                a["paths"].add(r.path)
            out = []
            for v in agg.values():
                v["paths_count"] = len(v["paths"])
                v["paths"] = list(sorted(v["paths"]))[:20]
                out.append(v)
            out.sort(key=lambda x: -x["up"])
            return out

    def stats(self) -> dict:
        with self._lock:
            return {
                "total_count": self.total_count,
                "total_up": self.total_up,
                "total_down": self.total_down,
                "buffer_size": len(self._buf),
                "next_id": self._next_id,
            }


class _Addon:
    """mitmproxy 插件：把每个 flow 转成 RequestRecord 并入库"""
    def __init__(self, store: RecordStore, get_keywords):
        self.store = store
        self.get_keywords = get_keywords  # 返回当前关键词列表（可动态调整）

    def _matched(self, host: str) -> bool:
        kws = self.get_keywords() or []
        if not kws:
            return True
        h = (host or "").lower()
        return any(kw in h for kw in kws)

    @staticmethod
    def _preview(body: bytes) -> str:
        if not body:
            return ""
        chunk = body[:BODY_PREVIEW]
        try:
            return chunk.decode("utf-8", errors="replace")
        except Exception:
            return chunk.hex()

    def response(self, flow: http.HTTPFlow):
        try:
            req = flow.request
            resp = flow.response
            host = req.pretty_host
            if not self._matched(host):
                return
            req_body = req.raw_content or b""
            resp_body = resp.raw_content or b""
            duration = None
            try:
                if resp.timestamp_end and req.timestamp_start:
                    duration = int((resp.timestamp_end - req.timestamp_start) * 1000)
            except Exception:
                pass
            path_only = req.path.split("?", 1)[0]
            query = req.path[len(path_only) + 1:] if "?" in req.path else ""
            rec = RequestRecord(
                id=self.store._next(),
                ts=time.time(),
                host=host,
                port=req.port,
                method=req.method,
                scheme=req.scheme,
                path=path_only,
                query=query,
                url=req.pretty_url,
                status=resp.status_code,
                req_size=len(req_body),
                resp_size=len(resp_body),
                req_content_type=req.headers.get("content-type", ""),
                resp_content_type=resp.headers.get("content-type", ""),
                duration_ms=duration,
                req_body_preview=self._preview(req_body),
                req_headers={k: v for k, v in req.headers.items() if k.lower() not in {"authorization", "cookie", "x-api-key", "proxy-authorization"}},
            )
            self.store.add(rec)
        except Exception:
            return


class ProxyService:
    """
    后台线程里跑一个 asyncio loop，loop 里跑 mitmproxy DumpMaster。
    支持启动/停止，外部可调整关键词。
    """
    def __init__(self):
        self.store = RecordStore()
        self._keywords: List[str] = list(DEFAULT_KEYWORDS)
        self._lock = threading.Lock()
        self._thread: Optional[threading.Thread] = None
        self._loop: Optional[asyncio.AbstractEventLoop] = None
        self._master: Optional[DumpMaster] = None
        self._port: Optional[int] = None
        self._status = "stopped"   # stopped | starting | running | error
        self._error: str = ""

    @property
    def status(self) -> dict:
        return {
            "status": self._status,
            "port": self._port,
            "error": self._error,
            "keywords": self._keywords,
            "stats": self.store.stats(),
        }

    def get_keywords(self) -> List[str]:
        with self._lock:
            return list(self._keywords)

    def set_keywords(self, kws: List[str]):
        with self._lock:
            self._keywords = [k.strip().lower() for k in kws if k and k.strip()]

    def start(self, port: int = 8080) -> dict:
        if self._status in ("running", "starting"):
            return self.status
        self._status = "starting"
        self._error = ""
        self._port = port

        async def amain():
            # mitmproxy 12 要求 DumpMaster 在 running loop 内构造
            opts = Options(listen_host="127.0.0.1", listen_port=port)
            master = DumpMaster(opts, with_termlog=False, with_dumper=False)
            master.addons.add(_Addon(self.store, self.get_keywords))
            self._master = master
            self._status = "running"
            try:
                await master.run()
            finally:
                self._status = "stopped"

        def runner():
            loop = asyncio.new_event_loop()
            asyncio.set_event_loop(loop)
            self._loop = loop
            try:
                loop.run_until_complete(amain())
            except Exception as e:
                self._status = "error"
                self._error = f"{type(e).__name__}: {e}"
            finally:
                self._status = "stopped"
                try:
                    loop.close()
                except Exception:
                    pass

        t = threading.Thread(target=runner, daemon=True, name="mitm-proxy")
        t.start()
        self._thread = t
        # 给一点时间让它绑定端口
        for _ in range(20):
            if self._status in ("running", "error"):
                break
            time.sleep(0.05)
        return self.status

    def stop(self) -> dict:
        if self._status != "running" or not self._master or not self._loop:
            self._status = "stopped"
            return self.status
        try:
            # mitmproxy 12: master.shutdown() 是同步、线程安全方法
            # （内部用 call_soon_threadsafe 触发 should_exit）
            self._master.shutdown()
        except Exception as e:
            self._error = f"shutdown: {e}"
        for _ in range(60):
            if self._status != "running":
                break
            time.sleep(0.05)
        return self.status
