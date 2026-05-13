"""
mitmproxy 插件：只记录命中关键词的请求，输出 NDJSON 日志。

用法：
  .venv/bin/mitmdump -p 8080 -s mitm_logger.py

可选环境变量：
  CBM_HOST_KEYWORDS   逗号分隔的域名关键词，默认 "codebuddy,tencent,claude,openai,anthropic,llm,ai"
  CBM_LOG_FILE        日志文件，默认 /tmp/cbm_requests.ndjson
  CBM_BODY_PREVIEW    请求体预览字节数，默认 512；设 0 关闭
"""
import json
import os
import time
from pathlib import Path

from mitmproxy import http


KEYWORDS = [k.strip().lower() for k in os.getenv(
    "CBM_HOST_KEYWORDS",
    "codebuddy,tencent,claude,openai,anthropic,llm,ai,copilot,sentry"
).split(",") if k.strip()]
LOG_FILE = Path(os.getenv("CBM_LOG_FILE", "/tmp/cbm_requests.ndjson"))
BODY_PREVIEW = int(os.getenv("CBM_BODY_PREVIEW", "512"))

LOG_FILE.parent.mkdir(parents=True, exist_ok=True)
_fp = LOG_FILE.open("a", buffering=1)  # line-buffered


def _matched(host: str) -> bool:
    h = (host or "").lower()
    return any(kw in h for kw in KEYWORDS) if KEYWORDS else True


def _safe_preview(body: bytes, n: int) -> str:
    if not body or n <= 0:
        return ""
    chunk = body[:n]
    try:
        return chunk.decode("utf-8", errors="replace")
    except Exception:
        return chunk.hex()


def request(flow: http.HTTPFlow):
    if not _matched(flow.request.pretty_host):
        return
    req = flow.request
    body = req.raw_content or b""
    record = {
        "ts": time.time(),
        "phase": "request",
        "method": req.method,
        "scheme": req.scheme,
        "host": req.pretty_host,
        "port": req.port,
        "path": req.path,
        "url": req.pretty_url,
        "http_version": req.http_version,
        "req_body_size": len(body),
        "req_headers": dict(req.headers.items()),
        "req_body_preview": _safe_preview(body, BODY_PREVIEW),
    }
    _fp.write(json.dumps(record, ensure_ascii=False) + "\n")


def response(flow: http.HTTPFlow):
    if not _matched(flow.request.pretty_host):
        return
    req, resp = flow.request, flow.response
    req_body = req.raw_content or b""
    resp_body = resp.raw_content or b""
    record = {
        "ts": time.time(),
        "phase": "response",
        "method": req.method,
        "host": req.pretty_host,
        "path": req.path,
        "url": req.pretty_url,
        "status": resp.status_code,
        "req_body_size": len(req_body),
        "resp_body_size": len(resp_body),
        "duration_ms": int((flow.response.timestamp_end - flow.request.timestamp_start) * 1000)
            if flow.response.timestamp_end and flow.request.timestamp_start else None,
        "req_content_type": req.headers.get("content-type", ""),
        "resp_content_type": resp.headers.get("content-type", ""),
        "req_body_preview": _safe_preview(req_body, BODY_PREVIEW),
    }
    _fp.write(json.dumps(record, ensure_ascii=False) + "\n")


def done():
    try:
        _fp.flush()
        _fp.close()
    except Exception:
        pass
