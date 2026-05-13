#!/usr/bin/env python3
"""
分析 mitm_logger.py 产生的 NDJSON 日志，回答三个问题：
  1) 上行带宽都打到了哪些 host + path
  2) 单次最大上行的请求是什么
  3) 时间分布（每分钟上行字节）

用法：
  .venv/bin/python analyze_requests.py [/tmp/cbm_requests.ndjson]
"""
import json
import sys
from collections import defaultdict
from datetime import datetime
from pathlib import Path


def fmt_bytes(n: int) -> str:
    for unit in ("B", "KB", "MB", "GB"):
        if n < 1024:
            return f"{n:.1f} {unit}"
        n /= 1024
    return f"{n:.1f} TB"


def main(path: str):
    p = Path(path)
    if not p.exists():
        print(f"日志文件不存在: {p}")
        sys.exit(1)

    by_host = defaultdict(lambda: {"count": 0, "up": 0, "down": 0})
    by_endpoint = defaultdict(lambda: {"count": 0, "up": 0, "down": 0, "max_up": 0, "max_url": ""})
    by_minute = defaultdict(int)
    top_requests = []  # (up_size, host, path, ts)

    with p.open() as f:
        for line in f:
            try:
                r = json.loads(line)
            except Exception:
                continue
            if r.get("phase") != "response":
                continue
            host = r.get("host", "")
            path = r.get("path", "").split("?")[0]
            up = r.get("req_body_size", 0) or 0
            down = r.get("resp_body_size", 0) or 0
            ts = r.get("ts", 0)

            by_host[host]["count"] += 1
            by_host[host]["up"] += up
            by_host[host]["down"] += down

            ep = f"{host}{path}"
            e = by_endpoint[ep]
            e["count"] += 1
            e["up"] += up
            e["down"] += down
            if up > e["max_up"]:
                e["max_up"] = up
                e["max_url"] = r.get("url", "")

            minute = datetime.fromtimestamp(ts).strftime("%Y-%m-%d %H:%M")
            by_minute[minute] += up

            top_requests.append((up, host, path, ts, r.get("method", "")))

    print("=" * 80)
    print("【按 Host 聚合】")
    print(f"{'Host':<50}{'Reqs':>8}{'Up Total':>14}{'Down Total':>14}")
    print("-" * 80)
    for host, v in sorted(by_host.items(), key=lambda x: -x[1]["up"]):
        print(f"{host:<50}{v['count']:>8}{fmt_bytes(v['up']):>14}{fmt_bytes(v['down']):>14}")

    print()
    print("=" * 80)
    print("【按 Endpoint 聚合 · 上行 Top 20】")
    print(f"{'Host + Path':<70}{'Reqs':>6}{'Up Total':>14}{'Up/Req':>12}")
    print("-" * 80)
    items = sorted(by_endpoint.items(), key=lambda x: -x[1]["up"])[:20]
    for ep, v in items:
        avg = v["up"] / max(v["count"], 1)
        ep_show = ep if len(ep) < 70 else ep[:67] + "..."
        print(f"{ep_show:<70}{v['count']:>6}{fmt_bytes(v['up']):>14}{fmt_bytes(avg):>12}")

    print()
    print("=" * 80)
    print("【单次上行最大的 10 个请求】")
    top_requests.sort(reverse=True)
    for up, host, path, ts, method in top_requests[:10]:
        when = datetime.fromtimestamp(ts).strftime("%H:%M:%S")
        path_show = path if len(path) < 60 else path[:57] + "..."
        print(f"  {when}  {fmt_bytes(up):>12}  {method:<5} {host}{path_show}")

    print()
    print("=" * 80)
    print("【按分钟分布的上行字节】")
    for minute in sorted(by_minute.keys()):
        bar_len = int(by_minute[minute] / max(by_minute.values()) * 40) if by_minute else 0
        print(f"  {minute}  {fmt_bytes(by_minute[minute]):>12}  {'█' * bar_len}")


if __name__ == "__main__":
    main(sys.argv[1] if len(sys.argv) > 1 else "/tmp/cbm_requests.ndjson")
