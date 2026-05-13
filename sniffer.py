"""
基于 scapy 的轻量抓包器：
- 只看 IP/TCP 包头 + TLS ClientHello 的 SNI
- 按 (pid, 远端域名/IP) 聚合上行字节
- 不存储任何包载荷
"""
from __future__ import annotations

import socket
import struct
import threading
import time
from collections import defaultdict
from dataclasses import dataclass, field
from typing import Dict, Optional, Tuple

import psutil
from scapy.all import sniff
from scapy.layers.inet import IP, TCP
from scapy.layers.inet6 import IPv6


# ---------- 进程 <-> 连接 映射 ----------

@dataclass
class ConnKey:
    """五元组的远端部分，用于聚合"""
    laddr: str        # 本地 ip:port
    raddr: str        # 远端 ip:port

    def __hash__(self):
        return hash((self.laddr, self.raddr))


class ProcessConnIndex:
    """
    维护 「(本地端口) -> pid」 索引，定期刷新。
    macOS 上 psutil.net_connections() 需要 root；非 root 时会拿不到 pid，
    此时所有流量会被归到 pid=0。
    """
    def __init__(self, refresh_interval: float = 1.0):
        self.refresh_interval = refresh_interval
        self._lock = threading.Lock()
        # key: (laddr_ip, laddr_port) -> (pid, pname)
        self._idx: Dict[Tuple[str, int], Tuple[int, str]] = {}
        self._stop = False
        self._t = threading.Thread(target=self._loop, daemon=True)

    def start(self):
        self._t.start()

    def stop(self):
        self._stop = True

    def _loop(self):
        while not self._stop:
            try:
                self._refresh()
            except Exception as e:
                # 没权限时静默
                pass
            time.sleep(self.refresh_interval)

    def _refresh(self):
        new_idx: Dict[Tuple[str, int], Tuple[int, str]] = {}
        try:
            conns = psutil.net_connections(kind="inet")
        except (psutil.AccessDenied, PermissionError):
            return
        # 缓存 pid -> name
        pname_cache: Dict[int, str] = {}
        for c in conns:
            if not c.laddr or not c.pid:
                continue
            pid = c.pid
            if pid not in pname_cache:
                try:
                    pname_cache[pid] = psutil.Process(pid).name()
                except Exception:
                    pname_cache[pid] = f"pid-{pid}"
            new_idx[(c.laddr.ip, c.laddr.port)] = (pid, pname_cache[pid])
        with self._lock:
            self._idx = new_idx

    def lookup(self, ip: str, port: int) -> Tuple[int, str]:
        with self._lock:
            return self._idx.get((ip, port), (0, "unknown"))


# ---------- TLS SNI 解析 ----------

def parse_tls_sni(payload: bytes) -> Optional[str]:
    """
    从 TLS ClientHello 的 TCP payload 里抽 SNI。失败返回 None。
    只处理 TLS 1.x 的 ClientHello，足够覆盖现代 HTTPS。
    """
    try:
        if len(payload) < 5:
            return None
        # TLS Record: type(1) version(2) length(2)
        if payload[0] != 0x16:  # Handshake
            return None
        # Handshake: type(1) length(3) version(2) random(32) ...
        idx = 5
        if len(payload) < idx + 4:
            return None
        if payload[idx] != 0x01:  # ClientHello
            return None
        idx += 4  # handshake header
        idx += 2  # client version
        idx += 32  # random
        # session id
        if len(payload) < idx + 1:
            return None
        sid_len = payload[idx]
        idx += 1 + sid_len
        # cipher suites
        if len(payload) < idx + 2:
            return None
        cs_len = struct.unpack("!H", payload[idx:idx + 2])[0]
        idx += 2 + cs_len
        # compression methods
        if len(payload) < idx + 1:
            return None
        cm_len = payload[idx]
        idx += 1 + cm_len
        # extensions
        if len(payload) < idx + 2:
            return None
        ext_total = struct.unpack("!H", payload[idx:idx + 2])[0]
        idx += 2
        ext_end = idx + ext_total
        while idx + 4 <= ext_end and idx + 4 <= len(payload):
            ext_type = struct.unpack("!H", payload[idx:idx + 2])[0]
            ext_len = struct.unpack("!H", payload[idx + 2:idx + 4])[0]
            idx += 4
            if ext_type == 0x00:  # server_name
                # server_name list length(2) + name_type(1) + name_len(2) + name
                if idx + 5 > len(payload):
                    return None
                name_type = payload[idx + 2]
                if name_type != 0:
                    return None
                name_len = struct.unpack("!H", payload[idx + 3:idx + 5])[0]
                if idx + 5 + name_len > len(payload):
                    return None
                return payload[idx + 5:idx + 5 + name_len].decode("ascii", errors="replace")
            idx += ext_len
        return None
    except Exception:
        return None


# ---------- 主统计器 ----------

@dataclass
class FlowStat:
    pid: int
    pname: str
    raddr_ip: str
    raddr_port: int
    sni: str = ""             # 解析到的域名（HTTPS）
    up_bytes: int = 0         # 累计上行字节
    up_bytes_window: int = 0  # 当前 1s 窗口的上行字节
    last_seen: float = 0.0
    pkt_count: int = 0


class TrafficSniffer:
    def __init__(self, iface: Optional[str] = None):
        self.iface = iface
        self._lock = threading.Lock()
        # key: (pid, raddr_ip, raddr_port) -> FlowStat
        self.flows: Dict[Tuple[int, str, int], FlowStat] = {}
        # 端口 -> SNI 缓存（同一连接后续包没 SNI，需要查回去）
        self._sni_cache: Dict[Tuple[str, int, str, int], str] = {}
        # local_ips 用于判断方向
        self.local_ips = self._get_local_ips()
        self.proc_idx = ProcessConnIndex()
        self._stop = False
        self._t: Optional[threading.Thread] = None
        # 全局总上行
        self.total_up_bytes = 0

    @staticmethod
    def _get_local_ips() -> set:
        ips = {"127.0.0.1", "::1"}
        try:
            for _, addrs in psutil.net_if_addrs().items():
                for a in addrs:
                    if a.family in (socket.AF_INET, socket.AF_INET6):
                        ip = a.address.split("%")[0]
                        ips.add(ip)
        except Exception:
            pass
        return ips

    def start(self):
        self.proc_idx.start()
        self._t = threading.Thread(target=self._sniff_loop, daemon=True)
        self._t.start()

    def stop(self):
        self._stop = True
        self.proc_idx.stop()

    def _sniff_loop(self):
        # filter: 只看 TCP，避免 UDP/ICMP 噪音；如要看 UDP/QUIC 可改
        sniff(
            iface=self.iface,
            filter="tcp",
            prn=self._on_packet,
            store=False,
            stop_filter=lambda _: self._stop,
        )

    def _on_packet(self, pkt):
        try:
            if IP in pkt:
                ip_layer = pkt[IP]
                src, dst = ip_layer.src, ip_layer.dst
            elif IPv6 in pkt:
                ip_layer = pkt[IPv6]
                src, dst = ip_layer.src, ip_layer.dst
            else:
                return
            if TCP not in pkt:
                return
            tcp = pkt[TCP]
            sport, dport = int(tcp.sport), int(tcp.dport)

            # 判断方向：源是本机 → 上行
            if src not in self.local_ips:
                return  # 下行包不计入上行统计

            # 整个 IP 包长度作为上行字节（包含 IP/TCP 头，更接近网卡视角）
            pkt_len = len(pkt)

            # 关联进程
            pid, pname = self.proc_idx.lookup(src, sport)

            # 解析 SNI（仅对带 payload 的包尝试）
            sni = ""
            payload = bytes(tcp.payload) if tcp.payload else b""
            if payload:
                got = parse_tls_sni(payload)
                if got:
                    sni = got
                    self._sni_cache[(src, sport, dst, dport)] = got
                else:
                    sni = self._sni_cache.get((src, sport, dst, dport), "")

            key = (pid, dst, dport)
            now = time.time()
            with self._lock:
                fs = self.flows.get(key)
                if fs is None:
                    fs = FlowStat(pid=pid, pname=pname, raddr_ip=dst, raddr_port=dport)
                    self.flows[key] = fs
                if sni and not fs.sni:
                    fs.sni = sni
                if not fs.pname or fs.pname == "unknown":
                    fs.pname = pname
                fs.up_bytes += pkt_len
                fs.up_bytes_window += pkt_len
                fs.last_seen = now
                fs.pkt_count += 1
                self.total_up_bytes += pkt_len
        except Exception:
            return

    def snapshot_and_reset_window(self) -> dict:
        """取一次快照，并重置每秒窗口"""
        with self._lock:
            now = time.time()
            # 清理 30s 内没动静的
            stale = [k for k, v in self.flows.items() if now - v.last_seen > 30]
            for k in stale:
                self.flows.pop(k, None)

            flows = []
            window_total = 0
            for fs in self.flows.values():
                flows.append({
                    "pid": fs.pid,
                    "pname": fs.pname,
                    "raddr": f"{fs.raddr_ip}:{fs.raddr_port}",
                    "sni": fs.sni or "",
                    "up_bytes": fs.up_bytes,
                    "up_bps": fs.up_bytes_window,  # 1s 内字节，等价于 B/s
                    "pkts": fs.pkt_count,
                    "last_seen": fs.last_seen,
                })
                window_total += fs.up_bytes_window
                fs.up_bytes_window = 0

            flows.sort(key=lambda x: x["up_bps"], reverse=True)
            return {
                "ts": now,
                "total_up_bytes": self.total_up_bytes,
                "window_up_bps": window_total,
                "flows": flows,
            }
