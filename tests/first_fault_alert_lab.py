#!/usr/bin/env python3
"""Isolated first-fault and alert delivery lab."""

import argparse
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import shutil
import socket
import ssl
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time
from typing import Any
from urllib.parse import parse_qs


ROOT = Path(__file__).resolve().parent.parent
WATCHDOG_PATH = ROOT / "surflare_watchdog.sh"

ROUTER_LAN_IP = "192.168.100.1"
W1_IP = "192.168.100.10"
W1_BRIDGE_PORT = 8377
W1_GW_PORT = 8642

WAN_GW_IP = "10.77.0.1"
ROUTER_WAN_IP = "10.77.0.2"
MEXIT_GW_IP = "10.79.0.1"
ROUTER_MEXIT_IP = "10.79.0.2"

WAN_DNS_IP = "223.5.5.5"
WECHAT_WITNESS_IP = "203.0.113.20"
SERVERCHAN_WITNESS_IP = "203.0.113.30"
WITNESS_PORT = 8443


def cmd(*args: str, check: bool = True, input_text: str | None = None) -> subprocess.CompletedProcess[str]:
    return subprocess.run(list(args), text=True, input=input_text, capture_output=True, check=check)


def ns_prefix(pid: int) -> list[str]:
    return ["/usr/bin/nsenter", "-t", str(pid), "-n"]


def wait_for(pred, timeout: float = 5.0, interval: float = 0.05) -> bool:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if pred():
            return True
        time.sleep(interval)
    return False


def _build_dns_a_reply(req: bytes, domain_ip: str) -> tuple[str, int, bytes]:
    idx = 12
    labels = []
    while idx < len(req):
        ln = req[idx]
        idx += 1
        if ln == 0:
            break
        labels.append(req[idx : idx + ln].decode("ascii", errors="replace"))
        idx += ln
    qtype = struct.unpack(">H", req[idx : idx + 2])[0] if idx + 4 <= len(req) else 0
    qname = ".".join(labels).lower()
    if len(req) < 12 or idx + 4 > len(req):
        return qname, qtype, req
    question = req[12 : idx + 4]
    if qtype == 1 and qname == "sctapi.ftqq.com":
        rdata = socket.inet_pton(socket.AF_INET, domain_ip)
        header = req[:2] + struct.pack(">5H", 0x8180, 1, 1, 0, 0)
        ans = b"\xc0\x0c" + struct.pack(">HHIH", 1, 1, 60, len(rdata)) + rdata
        return qname, qtype, header + question + ans
    header = req[:2] + struct.pack(">5H", 0x8180, 1, 0, 0, 0)
    return qname, qtype, header + question


def run_wan_services(ctrl_dir: Path) -> None:
    dns_log = ctrl_dir / "dns-arrivals.jsonl"
    wechat_log = ctrl_dir / "wechat-arrivals.jsonl"
    sc_log = ctrl_dir / "sc-arrivals.jsonl"
    sc_mode_file = ctrl_dir / "sc-mode.txt"
    cert_p = ctrl_dir / "sc-cert.pem"
    key_p = ctrl_dir / "sc-key.pem"
    ready_p = ctrl_dir / "wan.ready"

    def serve_dns_udp():
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.bind((WAN_DNS_IP, 53))
        while True:
            data, addr = sock.recvfrom(4096)
            qname, qtype, rep = _build_dns_a_reply(data, SERVERCHAN_WITNESS_IP)
            with dns_log.open("a", encoding="utf-8") as fp:
                fp.write(json.dumps({"qname": qname, "qtype": qtype, "peer": addr[0], "proto": "udp"}) + "\n")
            sock.sendto(rep, addr)

    def serve_dns_tcp():
        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind((WAN_DNS_IP, 53))
        srv.listen(32)
        while True:
            conn, addr = srv.accept()
            with conn:
                conn.settimeout(2.0)
                lp = conn.recv(2)
                if len(lp) < 2:
                    continue
                ln = struct.unpack(">H", lp)[0]
                data = conn.recv(ln)
                qname, qtype, rep = _build_dns_a_reply(data, SERVERCHAN_WITNESS_IP)
                with dns_log.open("a", encoding="utf-8") as fp:
                    fp.write(json.dumps({"qname": qname, "qtype": qtype, "peer": addr[0], "proto": "tcp"}) + "\n")
                conn.sendall(struct.pack(">H", len(rep)) + rep)

    class WeChatWitnessHandler(BaseHTTPRequestHandler):
        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length) if length > 0 else b"{}"
            payload = json.loads(raw.decode("utf-8", errors="replace"))
            row = {"peer": self.client_address[0], "path": self.path, "payload": payload}
            with wechat_log.open("a", encoding="utf-8") as fp:
                fp.write(json.dumps(row) + "\n")
            body = json.dumps({"success": True, "witness": "wechat"}).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, fmt, *args):
            pass

    class ServerChanWitnessHandler(BaseHTTPRequestHandler):
        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length).decode("utf-8", errors="replace")
            form = {k: v[0] for k, v in parse_qs(raw, keep_blank_values=True).items()}
            mode = sc_mode_file.read_text(encoding="utf-8").strip() if sc_mode_file.is_file() else "ok"
            row = {"peer": self.client_address[0], "path": self.path, "mode": mode, "form": form}
            with sc_log.open("a", encoding="utf-8") as fp:
                fp.write(json.dumps(row) + "\n")
            if mode == "http_503":
                status, payload = 503, {"error": "injected 503"}
            elif mode == "api_error":
                status, payload = 200, {"code": 40001, "message": "injected api error"}
            else:
                status, payload = 200, {"code": 0, "data": {"pushid": "lab-1"}}
            body = json.dumps(payload).encode("utf-8")
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, fmt, *args):
            pass

    wechat_srv = ThreadingHTTPServer((WECHAT_WITNESS_IP, WITNESS_PORT), WeChatWitnessHandler)
    sc_srv = ThreadingHTTPServer((SERVERCHAN_WITNESS_IP, WITNESS_PORT), ServerChanWitnessHandler)
    ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    ctx.load_cert_chain(certfile=str(cert_p), keyfile=str(key_p))
    sc_srv.socket = ctx.wrap_socket(sc_srv.socket, server_side=True)

    threading.Thread(target=serve_dns_udp, daemon=True).start()
    threading.Thread(target=serve_dns_tcp, daemon=True).start()
    threading.Thread(target=wechat_srv.serve_forever, daemon=True).start()
    threading.Thread(target=sc_srv.serve_forever, daemon=True).start()
    ready_p.write_text("ready\n", encoding="utf-8")
    while True:
        time.sleep(3600)


def run_w1_gw_server(ctrl_dir: Path) -> None:
    import urllib.error
    import urllib.request

    gw_mode_file = ctrl_dir / "gw-mode.txt"
    gw_log = ctrl_dir / "w1-gw.jsonl"
    ready_p = ctrl_dir / "w1gw.ready"

    class W1GwHandler(BaseHTTPRequestHandler):
        def do_POST(self):
            length = int(self.headers.get("Content-Length", "0"))
            raw = self.rfile.read(length) if length > 0 else b"{}"
            mode = gw_mode_file.read_text(encoding="utf-8").strip() if gw_mode_file.is_file() else "ok"
            with gw_log.open("a", encoding="utf-8") as fp:
                fp.write(json.dumps({"path": self.path, "mode": mode}) + "\n")
            if self.path != "/api/weixin/send" or mode != "ok":
                body = json.dumps({"success": False, "error": f"gw mode={mode}"}).encode("utf-8")
                self.send_response(502)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
                return
            req = urllib.request.Request(
                f"http://{WECHAT_WITNESS_IP}:{WITNESS_PORT}/wechat/inbound",
                data=raw,
                headers={"Content-Type": "application/json"},
                method="POST",
            )
            try:
                with urllib.request.urlopen(req, timeout=4.0) as resp:
                    _ = resp.read()
                body = json.dumps({"success": True}).encode("utf-8")
                status = 200
            except (urllib.error.URLError, OSError) as exc:
                body = json.dumps({"success": False, "error": str(exc)}).encode("utf-8")
                status = 502
            self.send_response(status)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, fmt, *args):
            pass

    srv = ThreadingHTTPServer(("127.0.0.1", W1_GW_PORT), W1GwHandler)
    ready_p.write_text("ready\n", encoding="utf-8")
    srv.serve_forever()


def _nft_read_mexit_packets(mexit_pid: int) -> int:
    out = cmd(*ns_prefix(mexit_pid), "/usr/bin/nft", "list", "table", "inet", "mexit_witness").stdout
    m = re.search(r"counter packets (\d+) bytes (\d+)", out)
    if not m:
        raise RuntimeError(f"missing mexit_witness counter:\n{out}")
    return int(m.group(1))


def _nft_read_counter(chain_args: list[str], pattern: str) -> int:
    out = cmd("/usr/bin/nft", "list", *chain_args).stdout
    for line in out.splitlines():
        if pattern in line:
            m = re.search(r"counter packets (\d+) bytes (\d+)", line)
            if m:
                return int(m.group(1))
    raise RuntimeError(f"counter pattern {pattern!r} not found in:\n{out}")


def _run_watchdog_snippet(
    repo_dir: Path,
    snippet: str,
    env_vars: dict[str, str],
    umask_val: int = 0o022,
    timeout_s: int = 30,
) -> subprocess.CompletedProcess[str]:
    wd_path = repo_dir / "surflare_watchdog.sh"
    script = f"""set -u
_SOURCE_ONLY=1
. "{wd_path}"
if ! declare -F _filter_prefixes >/dev/null 2>&1; then
	eval "$(awk '/^_filter_prefixes\\(\\) \\{{/ {{ i=1 }} i {{ print }} i && /^\\}}$/ {{ exit }}' "{wd_path}")"
fi
umask {umask_val:03o}
_pids_by_comm() {{ return 0; }}
STATS_REPORT_INTERVAL="${{STATS_REPORT_INTERVAL:-21600}}"
FW4_CHECK_INTERVAL="${{FW4_CHECK_INTERVAL:-300}}"
FW4_RESTART_COOLDOWN="${{FW4_RESTART_COOLDOWN:-900}}"
_fw4_last_restart_ts="${{_fw4_last_restart_ts:-0}}"
_alert_last_ts="${{_alert_last_ts:-0}}"
_stats_start_ts="${{_stats_start_ts:-1700000000}}"
_stats_last_report="${{_stats_last_report:-0}}"
_stats_reconnects="${{_stats_reconnects:-0}}"
_stats_rotations="${{_stats_rotations:-0}}"
_stats_degraded="${{_stats_degraded:-}}"
{snippet}
wait
"""
    return subprocess.run(
        ["/bin/bash", "-c", script],
        capture_output=True,
        text=True,
        env=env_vars,
        timeout=timeout_s,
    )


def _inner_orchestrator(args: argparse.Namespace) -> int:
    repo_dir = Path("/repo")
    ctrl_dir = Path("/tmp/lab_ctrl")
    ctrl_dir.mkdir(parents=True, exist_ok=True)
    results: dict[str, Any] = {"scenarios": {}}

    # Seed container config files (NOT touching host).
    etc_sf = Path("/etc/surflare")
    etc_sf.mkdir(parents=True, exist_ok=True)
    Path("/etc/openwrt_release").write_text("DISTRIB_ID='OpenWrt'\n", encoding="utf-8")
    Path("/etc/passwd").write_text("root:x:0:0:root:/root:/bin/sh\nnobody:x:65534:65534:nobody:/nonexistent:/bin/false\n", encoding="utf-8")
    Path("/etc/group").write_text("root:x:0:\nnogroup:x:65534:\n", encoding="utf-8")
    Path("/etc/nsswitch.conf").write_text("hosts: files dns\n", encoding="utf-8")
    Path("/etc/hosts").write_text("127.0.0.1 localhost\n", encoding="utf-8")
    Path("/etc/resolv.conf").write_text("nameserver 127.0.0.1\n", encoding="utf-8")
    (etc_sf / "cn_ipv4.txt").write_text("203.0.113.16/28\n223.5.5.0/24\n", encoding="utf-8")
    (etc_sf / "cn_ipv4_extra.txt").write_text("", encoding="utf-8")
    (etc_sf / "cn_ipv6.txt").write_text("", encoding="utf-8")
    (etc_sf / "mode.conf").write_text(f"SESSION_MODE={args.session_mode or 'surflare'}\n", encoding="utf-8")
    (etc_sf / "wechat.conf").write_text('SENDKEY="SCT_LAB_KEY"\n', encoding="utf-8")
    shutil.copy2(repo_dir / "router" / "rule" / "surflare-lan-tproxy.nft", Path("/etc/surflare-lan-tproxy.nft"))
    Path("/etc/zoro-exit.requested").write_text("on\n", encoding="utf-8")
    Path("/var/log/surflare").mkdir(parents=True, exist_ok=True)
    Path("/var/lock").mkdir(parents=True, exist_ok=True)
    Path("/etc/init.d").mkdir(parents=True, exist_ok=True)
    Path("/etc/init.d/firewall").write_text(
        f'#!/bin/sh\nif [ "${{1:-}}" = "reload" ]; then\n  nft add rule inet fw4 srcnat_wan oifname "wan0" counter masquerade 2>/dev/null || true\n  echo "reloaded" >> "{ctrl_dir}/fw4.reloads"\nfi\n',
        encoding="utf-8",
    )
    Path("/etc/init.d/firewall").chmod(0o755)
    # Dev kmsg may be RO or restricted inside container; test harness overrides log in snippets,
    # while verifying script source compatibility.

    # Generate ephemeral CA + TLS cert for https://sctapi.ftqq.com:8443 on 203.0.113.30.
    ext_cfg = ctrl_dir / "san.cnf"
    ext_cfg.write_text(
        "[req]\ndistinguished_name=dn\nx509_extensions=v3_ext\nprompt=no\n"
        "[dn]\nCN=sctapi.ftqq.com\n"
        "[v3_ext]\nsubjectAltName=DNS:sctapi.ftqq.com,IP:203.0.113.30\n",
        encoding="utf-8",
    )
    cmd(
        "/usr/bin/openssl", "req", "-x509", "-newkey", "rsa:2048", "-nodes",
        "-keyout", str(ctrl_dir / "sc-key.pem"),
        "-out", str(ctrl_dir / "sc-cert.pem"),
        "-days", "1", "-config", str(ext_cfg),
    )

    stack: list[subprocess.Popen[str]] = []
    dnsmasq_proc: subprocess.Popen[str] | None = None
    try:
        wan_ns = subprocess.Popen(["/usr/bin/unshare", "--net", "/bin/sleep", "3600"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        w1_ns = subprocess.Popen(["/usr/bin/unshare", "--net", "/bin/sleep", "3600"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        mexit_ns = subprocess.Popen(["/usr/bin/unshare", "--net", "/bin/sleep", "3600"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        stack.extend([wan_ns, w1_ns, mexit_ns])
        assert wait_for(lambda: all(Path(f"/proc/{p.pid}/ns/net").exists() for p in stack), 5.0)

        # Router br-lan + wan0 + mexit0
        cmd("/usr/bin/ip", "link", "set", "lo", "up")
        cmd("/usr/bin/ip", "link", "add", "br-lan", "type", "bridge")
        cmd("/usr/bin/ip", "addr", "add", f"{ROUTER_LAN_IP}/24", "dev", "br-lan")
        cmd("/usr/bin/ip", "link", "set", "br-lan", "up")

        cmd("/usr/bin/ip", "link", "add", "lan_w1", "type", "veth", "peer", "name", "eth0")
        cmd("/usr/bin/ip", "link", "set", "lan_w1", "master", "br-lan")
        cmd("/usr/bin/ip", "link", "set", "lan_w1", "up")
        cmd("/usr/bin/ip", "link", "set", "eth0", "netns", str(w1_ns.pid))
        cmd(*ns_prefix(w1_ns.pid), "/usr/bin/ip", "link", "set", "lo", "up")
        cmd(*ns_prefix(w1_ns.pid), "/usr/bin/ip", "addr", "add", f"{W1_IP}/24", "dev", "eth0")
        cmd(*ns_prefix(w1_ns.pid), "/usr/bin/ip", "link", "set", "eth0", "up")
        cmd(*ns_prefix(w1_ns.pid), "/usr/bin/ip", "route", "add", "default", "via", ROUTER_LAN_IP)

        cmd("/usr/bin/ip", "link", "add", "wan0", "type", "veth", "peer", "name", "wan_r")
        cmd("/usr/bin/ip", "addr", "add", f"{ROUTER_WAN_IP}/24", "dev", "wan0")
        cmd("/usr/bin/ip", "link", "set", "wan0", "up")
        cmd("/usr/bin/ip", "link", "set", "wan_r", "netns", str(wan_ns.pid))
        cmd(*ns_prefix(wan_ns.pid), "/usr/bin/ip", "link", "set", "lo", "up")
        cmd(*ns_prefix(wan_ns.pid), "/usr/bin/ip", "addr", "add", f"{WAN_GW_IP}/24", "dev", "wan_r")
        for vip in (WAN_DNS_IP, WECHAT_WITNESS_IP, SERVERCHAN_WITNESS_IP):
            cmd(*ns_prefix(wan_ns.pid), "/usr/bin/ip", "addr", "add", f"{vip}/32", "dev", "lo")
        cmd(*ns_prefix(wan_ns.pid), "/usr/bin/ip", "link", "set", "wan_r", "up")
        # Deliberately NO route on wan_ns for 192.168.100.0/24 or 10.79.0.0/24 -> fw4 masquerade required.

        cmd("/usr/bin/ip", "link", "add", "mexit0", "type", "veth", "peer", "name", "m_peer")
        cmd("/usr/bin/ip", "addr", "add", f"{ROUTER_MEXIT_IP}/24", "dev", "mexit0")
        cmd("/usr/bin/ip", "link", "set", "mexit0", "up")
        cmd("/usr/bin/ip", "link", "set", "m_peer", "netns", str(mexit_ns.pid))
        cmd(*ns_prefix(mexit_ns.pid), "/usr/bin/ip", "link", "set", "lo", "up")
        cmd(*ns_prefix(mexit_ns.pid), "/usr/bin/ip", "addr", "add", f"{MEXIT_GW_IP}/24", "dev", "m_peer")
        cmd(*ns_prefix(mexit_ns.pid), "/usr/bin/ip", "link", "set", "m_peer", "up")
        cmd(*ns_prefix(mexit_ns.pid), "/usr/bin/ip", "route", "add", "default", "via", ROUTER_MEXIT_IP, "dev", "m_peer")
        Path("/proc/sys/net/ipv4/ip_forward").write_text("1\n", encoding="utf-8")
        Path("/proc/sys/net/ipv6/conf/mexit0/disable_ipv6").write_text("1\n", encoding="utf-8")
        cmd(*ns_prefix(mexit_ns.pid), "/bin/sh", "-c", "echo 1 >/proc/sys/net/ipv6/conf/all/disable_ipv6; echo 0 >/proc/sys/net/ipv4/conf/all/rp_filter; echo 0 >/proc/sys/net/ipv4/conf/m_peer/rp_filter")

        cmd("/usr/bin/ip", "route", "add", "default", "via", WAN_GW_IP, "dev", "wan0")
        cmd("/usr/bin/ip", "rule", "add", "pref", "100", "fwmark", "0x1", "lookup", "100")
        cmd("/usr/bin/ip", "route", "add", "default", "via", MEXIT_GW_IP, "dev", "mexit0", "table", "100")
        cmd("/usr/bin/ip", "rule", "add", "pref", "1000", "fwmark", "0x2", "lookup", "101")
        cmd("/usr/bin/ip", "route", "add", "default", "via", MEXIT_GW_IP, "dev", "mexit0", "table", "101")

        # mexit blackhole counter
        mexit_nft = (
            "table inet mexit_witness {\n"
            "  chain prerouting {\n"
            "    type filter hook prerouting priority -300; policy accept;\n"
            '    iifname "m_peer" meta nfproto ipv4 counter drop\n'
            "  }\n"
            "}\n"
        )
        subprocess.run(ns_prefix(mexit_ns.pid) + ["/usr/bin/nft", "-f", "-"], input=mexit_nft, text=True, check=True)
        assert _nft_read_mexit_packets(mexit_ns.pid) == 0

        # Start WAN witness servers
        wan_proc = subprocess.Popen(
            ns_prefix(wan_ns.pid) + ["/usr/bin/python3", "-I", "-B", f"/repo/tests/{Path(__file__).name}", "--wan-srv", "--out-dir", str(ctrl_dir)],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        stack.append(wan_proc)
        assert wait_for(lambda: (ctrl_dir / "wan.ready").is_file(), 5.0), "wan services failed to become ready"

        # Start W1 gateway witness + unmodified SHA-256-verified deploy/x500/alert-bridge.py
        (ctrl_dir / "gw-mode.txt").write_text("ok\n", encoding="utf-8")
        w1_gw_proc = subprocess.Popen(
            ns_prefix(w1_ns.pid) + ["/usr/bin/python3", "-I", "-B", f"/repo/tests/{Path(__file__).name}", "--w1-gw", "--out-dir", str(ctrl_dir)],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        stack.append(w1_gw_proc)
        assert wait_for(lambda: (ctrl_dir / "w1gw.ready").is_file(), 5.0), "w1 gw failed"

        w1_home = ctrl_dir / "w1_home"
        w1_app = ctrl_dir / "w1_app"
        w1_home.mkdir(parents=True, exist_ok=True)
        w1_app.mkdir(parents=True, exist_ok=True)
        orig_bridge = repo_dir / "deploy" / "x500" / "alert-bridge.py"
        copied_bridge = w1_app / "alert-bridge.py"
        shutil.copy2(orig_bridge, copied_bridge)
        orig_sha = hashlib.sha256(orig_bridge.read_bytes()).hexdigest()
        copy_sha = hashlib.sha256(copied_bridge.read_bytes()).hexdigest()
        assert orig_sha == copy_sha
        bridge_token = "lab-bridge-secret-token"
        (w1_home / ".surflare-bridge-token").write_text(bridge_token + "\n", encoding="utf-8")
        (w1_home / ".surflare-bridge-creds").write_text(
            f"GATEWAY_URL=http://127.0.0.1:{W1_GW_PORT}\n"
            "GATEWAY_API_KEY=lab-gw-key\n"
            "WEIXIN_CHAT_ID=ops@im.wechat\n",
            encoding="utf-8",
        )
        bridge_env = {"PATH": "/usr/bin:/bin", "HOME": str(w1_home), "PYTHONUNBUFFERED": "1"}
        bridge_proc = subprocess.Popen(
            ns_prefix(w1_ns.pid) + ["/usr/bin/python3", "-u", str(copied_bridge)],
            env=bridge_env,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        stack.append(bridge_proc)
        assert wait_for(
            lambda: ":8377" in cmd(*ns_prefix(w1_ns.pid), "/usr/bin/ss", "-ltn", check=False).stdout,
            5.0,
        ), "alert-bridge failed to listen on 192.168.100.10:8377"

        # Start real router dnsmasq forwarding only via WAN_DNS_IP (223.5.5.5)
        dnsmasq_proc = subprocess.Popen(
            [
                "/usr/bin/dnsmasq",
                "--no-daemon",
                "--conf-file=/dev/null",
                "--port=53",
                "--listen-address=127.0.0.1",
                "--bind-interfaces",
                "--no-hosts",
                "--no-resolv",
                f"--server={WAN_DNS_IP}#53",
                "--user=root",
                "--group=root",
            ],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        stack.append(dnsmasq_proc)
        time.sleep(0.25)
        assert dnsmasq_proc.poll() is None

        # Base router nft setup using real templates + watchdog functions
        ff_dir = ctrl_dir / "first-fault"
        diag_file = ctrl_dir / "diag_state.json"
        stamp_dir = ctrl_dir / "run_surflare"
        stamp_dir.mkdir(parents=True, exist_ok=True)
        sc_count_file = ctrl_dir / "sc_count"
        router_tok_file = ctrl_dir / "router-bridge-token"
        router_tok_file.write_text(bridge_token + "\n", encoding="utf-8")
        ev_log = ctrl_dir / "surflare_events.jsonl"
        ev_log.write_text('{"event":"connect","node":"Chicago","ts":"2026-11-25T00:00:00Z"}\n', encoding="utf-8")
        ev_sha_before = hashlib.sha256(ev_log.read_bytes()).hexdigest()

        zoro_ok_bin = ctrl_dir / "zoro-exit-ok"
        zoro_ok_bin.write_text(
            "#!/bin/sh\n"
            'if [ "${1:-}" = "status" ]; then\n'
            '  printf "mode=on\\ndns=ok\\nroute=ok\\norder=ok\\nxray_listening=yes\\n"\n'
            "  exit 0\n"
            "fi\n"
            'printf "health=ok\\nreason=none\\n"\n',
            encoding="utf-8",
        )
        zoro_ok_bin.chmod(0o755)
        if Path("/usr/bin/busybox").is_file():
            Path("/usr/local/bin").mkdir(parents=True, exist_ok=True)
            bb_flock = Path("/usr/local/bin/flock")
            bb_flock.write_text('#!/bin/sh\nexec /usr/bin/busybox flock "$@"\n', encoding="utf-8")
            bb_flock.chmod(0o755)
        base_env = {
            "PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
            "LC_ALL": "C",
            "PLATFORM": "router",
            "SESSION_MODE": args.session_mode or "surflare",
            "FIRST_FAULT_DIR": str(ff_dir),
            "DIAG_STATE_FILE": str(diag_file),
            "EVENT_LOG": str(ev_log),
            "ZORO_STATE_FILE": "/etc/zoro-exit.requested",
            "ZORO_ALERT_STAMP_DIR": str(stamp_dir),
            "ZORO_UPLINK_INTERVAL": "0",
            "ZORO_UPLINK_SUPPRESS": "3600",
            "ZORO_MODE_LOSS_SUPPRESS": "3600",
            "ZORO_EXIT_BIN": str(zoro_ok_bin),
            "ALERT_BRIDGE_URL": f"http://{W1_IP}:{W1_BRIDGE_PORT}/alert",
            "ALERT_BRIDGE_TOKEN_FILE": str(router_tok_file),
            "ALERT_BRIDGE_TIMEOUT": "4",
            "ALERT_WECHAT_CONF": "/etc/surflare/wechat.conf",
            "SERVERCHAN_URL_BASE": f"https://sctapi.ftqq.com:{WITNESS_PORT}",
            "SERVERCHAN_COUNT_FILE": str(sc_count_file),
            "SERVERCHAN_TIMEOUT": "4",
            "SERVERCHAN_DAILY_CAP": "3",
            "CURL_CA_BUNDLE": str(ctrl_dir / "sc-cert.pem"),
            # Poison ALL proxy env vars pointing directly into dead monitored exit!
            "HTTP_PROXY": f"http://{MEXIT_GW_IP}:10800",
            "HTTPS_PROXY": f"http://{MEXIT_GW_IP}:10800",
            "http_proxy": f"http://{MEXIT_GW_IP}:10800",
            "https_proxy": f"http://{MEXIT_GW_IP}:10800",
            "ALL_PROXY": f"http://{MEXIT_GW_IP}:10800",
        }

        setup_nft = """
nft -f /etc/surflare-lan-tproxy.nft
nft add rule inet sw_lan_tproxy prerouting iifname "br-lan" meta nfproto ipv4 meta l4proto tcp counter tproxy ip to :7895 meta mark set 0x00000002 ct mark set 0x00000200 accept comment "zoro-exit"
nft add element inet sw_lan_tproxy cn_direct { 203.0.113.16/28, 223.5.5.0/24 }
nft add rule inet sw_lan_tproxy prerouting iifname "br-lan" ip daddr @cn_direct counter return
_install_killswitch
nft insert rule inet killswitch output meta mark 0x00000002 accept
nft add element inet killswitch bypass_ipv4 { 203.0.113.16/28, 223.5.5.0/24 }
_install_cn_dns_direct
nft -f - <<'FW4EOF'
destroy table inet fw4
table inet fw4 {
	chain srcnat_wan {
		type nat hook postrouting priority srcnat; policy accept;
		oifname "wan0" counter masquerade
	}
}
FW4EOF
"""
        if args.session_mode == "retired":
            setup_nft += "_ensure_retired_substrate force\n"
        else:
            setup_nft += """
nft -f - <<'SFEOF'
destroy table inet surflare
table inet surflare {
	set cn_output { type ipv4_addr; flags interval; }
	chain output {
		type route hook output priority mangle; policy accept;
		oifname "lo" accept
		meta mark 0x000000ff accept
		fib daddr type local accept
		ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 } accept
		meta nfproto ipv4 meta l4proto tcp meta mark set 0x00000001 accept
	}
}
SFEOF
_exempt_cn_output
"""
        r_nft = _run_watchdog_snippet(repo_dir, setup_nft, base_env, umask_val=args.umask)
        assert r_nft.returncode == 0, f"router nft init failed:\nSTDOUT:{r_nft.stdout}\nSTDERR:{r_nft.stderr}"
        assert _nft_read_mexit_packets(mexit_ns.pid) == 0

        # Scenario 1: Pre-recovery first-fault capture BEFORE recovery tears down monitored-exit state
        s1 = _run_watchdog_snippet(
            repo_dir,
            '_capture_first_fault "LOCAL_FAIL" "vpn" "local_vpn_state_lost"; '
            '_remove_surflare_table; '
            'ip rule del fwmark 0x1 lookup 100 2>/dev/null || true; '
            '_export_diag_state "LOCAL_FAIL"',
            base_env,
            umask_val=args.umask,
        )
        assert s1.returncode == 0, s1.stderr
        assert stat.S_IMODE(ff_dir.stat().st_mode) == 0o700
        assert stat.S_IMODE((ff_dir / "incidents").stat().st_mode) == 0o700
        ff_p = ff_dir / "first_fault.json"
        assert stat.S_IMODE(ff_p.stat().st_mode) == 0o600
        s1_ff = json.loads(ff_p.read_text(encoding="utf-8"))
        s1_diag = json.loads(diag_file.read_text(encoding="utf-8"))
        assert s1_ff["trigger"] == "LOCAL_FAIL"
        assert s1_ff["nftables"]["surflare"] is True
        assert s1_ff["nftables"]["sw_lan_tproxy"] is True
        assert s1_ff["nftables"]["killswitch"] is True
        assert s1_ff["nftables"]["cn_dns_direct"] is True
        assert s1_ff["nftables"]["fw4_masquerade"] is True
        assert s1_ff["nftables"]["surflare_moat"] is False
        assert s1_ff["nftables"]["zoro_rule_present"] is True
        assert s1_ff["zoro"]["requested"] == "on"
        if args.session_mode == "retired":
            assert s1_ff["routing"]["fwmark_0x1_rules"] == 0
            assert s1_ff["routing"]["fwmark_0x2_rules"] == 1
        else:
            assert s1_ff["routing"]["fwmark_0x1_rules"] == 1
            assert s1_ff["routing"]["fwmark_0x2_rules"] == 1
        assert s1_ff["routing"]["table_100_routes"] >= 1, s1_ff["routing"]
        assert s1_ff["routing"]["table_101_routes"] >= 1, s1_ff["routing"]
        assert s1_diag["vpn"]["health"] == "LOCAL_FAIL"
        assert hashlib.sha256(ev_log.read_bytes()).hexdigest() == ev_sha_before
        s1_sha = hashlib.sha256(ff_p.read_bytes()).hexdigest()
        results["scenarios"]["s1_pre_recovery_first_fault"] = {
            "ff_trigger": s1_ff["trigger"],
            "pre_teardown_surflare": s1_ff["nftables"]["surflare"],
            "event_log_untouched": True,
        }

        # Re-arm table + rule + route for outbound surflare tests before Route 1 / Route 2 checks
        rearm_snippet = """
ip rule add pref 100 fwmark 0x1 lookup 100 2>/dev/null || true
""" + (
            "_ensure_retired_substrate force\n"
            if args.session_mode == "retired"
            else """
nft -f - <<'SFEOF'
table inet surflare {
	set cn_output { type ipv4_addr; flags interval; }
	chain output {
		type route hook output priority mangle; policy accept;
		oifname "lo" accept
		meta mark 0x000000ff accept
		fib daddr type local accept
		ip daddr { 10.0.0.0/8, 172.16.0.0/12, 192.168.0.0/16 } accept
		meta nfproto ipv4 meta l4proto tcp meta mark set 0x00000001 accept
	}
}
SFEOF
_exempt_cn_output
"""
        )
        r_rearm = _run_watchdog_snippet(repo_dir, rearm_snippet, base_env, umask_val=args.umask)
        assert r_rearm.returncode == 0, r_rearm.stderr

        # Positive calibration: verify a non-CN/monitored-exit probe hits mexit_witness (>= 1 packet).
        subprocess.run(
            ["/usr/bin/curl", "-sS", "--noproxy", "*", "--connect-timeout", "1", "--max-time", "1", "http://198.51.100.99:80"],
            capture_output=True,
            text=True,
            check=False,
        )
        mexit_baseline = _nft_read_mexit_packets(mexit_ns.pid)
        assert mexit_baseline >= 1, f"mexit_witness calibration failed: got {mexit_baseline} packets"
        results["mexit_calibration_pkts"] = mexit_baseline

        # Scenario 2: Route 1 -- N100 -> W1 alert-bridge -> N100 @cn_direct fw4 masquerade -> WAN WeChat witness
        fw4_before = _nft_read_counter(["chain", "inet", "fw4", "srcnat_wan"], "masquerade")
        s2 = _run_watchdog_snippet(
            repo_dir,
            '_zoro_uplink_alert\nwait',
            base_env,
            umask_val=args.umask,
        )
        assert s2.returncode == 0, s2.stderr
        wechat_rows = [json.loads(line) for line in (ctrl_dir / "wechat-arrivals.jsonl").read_text(encoding="utf-8").splitlines() if line.strip()]
        assert len(wechat_rows) == 1, wechat_rows
        assert wechat_rows[0]["peer"] == ROUTER_WAN_IP
        assert "surflare: Zoro uplink down" in wechat_rows[0]["payload"]["message"]
        if args.session_mode == "retired":
            assert "SESSION_MODE=retired" in wechat_rows[0]["payload"]["message"]
            assert "fail-closed" in wechat_rows[0]["payload"]["message"]
        assert (stamp_dir / "zoro_uplink_down.stamp").exists()
        fw4_after = _nft_read_counter(["chain", "inet", "fw4", "srcnat_wan"], "masquerade")
        assert fw4_after > fw4_before
        assert _nft_read_mexit_packets(mexit_ns.pid) - mexit_baseline == 0
        results["scenarios"]["s2_route1_w1_bridge_receipt"] = {
            "wechat_peer": wechat_rows[0]["peer"],
            "bridge_sha256": orig_sha,
            "fw4_masquerade_pkts_delta": fw4_after - fw4_before,
            "monitored_exit_packets": _nft_read_mexit_packets(mexit_ns.pid) - mexit_baseline,
        }

        # Scenario 3: Route 2 -- W1 returns 502 -> N100 resolves via 127.0.0.1->223.5.5.5 -> @cn_output -> TLS ServerChan witness
        (ctrl_dir / "gw-mode.txt").write_text("fail\n", encoding="utf-8")
        # Trigger mode-loss by removing the zoro-exit rule from sw_lan_tproxy while /etc/zoro-exit.requested=on
        cmd("/usr/bin/nft", "flush", "chain", "inet", "sw_lan_tproxy", "prerouting")
        dns_before = _nft_read_counter(["chain", "inet", "cn_dns_direct", "output"], "udp dport 53")
        s3 = _run_watchdog_snippet(
            repo_dir,
            '_zoro_mode_loss_alert\nwait',
            dict(base_env, ZORO_EXIT_BIN=str(ctrl_dir / "nonexistent-zoro")),
            umask_val=args.umask,
        )
        assert s3.returncode == 0, s3.stderr
        sc_arr_p = ctrl_dir / "sc-arrivals.jsonl"
        if not sc_arr_p.is_file():
            w1gw_txt = (ctrl_dir / "w1-gw.jsonl").read_text(encoding="utf-8") if (ctrl_dir / "w1-gw.jsonl").is_file() else ""
            dns_txt = (ctrl_dir / "dns-arrivals.jsonl").read_text(encoding="utf-8") if (ctrl_dir / "dns-arrivals.jsonl").is_file() else ""
            dm_chk = subprocess.run(["/usr/bin/curl", "-sv", "--noproxy", "*", "--max-time", "3", "--cacert", str(ctrl_dir / "sc-cert.pem"), f"https://sctapi.ftqq.com:{WITNESS_PORT}/SCT_LAB_KEY.send", "-d", "title=dbg&desp=dbg"], capture_output=True, text=True)
            rs_txt = cmd("/usr/bin/nft", "list", "ruleset", check=False).stdout
            mex_pkts = _nft_read_mexit_packets(mexit_ns.pid) - mexit_baseline
            raise AssertionError(f"sc-arrivals missing! mexit={mex_pkts}\ns3.stderr:\n{s3.stderr}\nw1gw:\n{w1gw_txt}\ndns:\n{dns_txt}\ndbg_curl_rc={dm_chk.returncode}:\n{dm_chk.stderr}\nnft:\n{rs_txt}")
        sc_rows = [json.loads(line) for line in sc_arr_p.read_text(encoding="utf-8").splitlines() if line.strip()]
        assert len(sc_rows) == 1, sc_rows
        assert sc_rows[0]["peer"] == ROUTER_WAN_IP
        assert sc_rows[0]["path"] == "/SCT_LAB_KEY.send"
        assert sc_rows[0]["form"].get("title") == "surflare: Zoro primary mode lost"
        if args.session_mode == "retired":
            sc_desp = sc_rows[0]["form"].get("desp", "")
            assert "SESSION_MODE=retired" in sc_desp, sc_desp
            assert "fail-closed" in sc_desp, sc_desp
            assert "Surflare :10800" not in sc_desp, sc_desp
        assert (stamp_dir / "zoro_mode_lost.stamp").exists()
        assert sc_count_file.read_text(encoding="utf-8").split()[0] == "1"
        assert stat.S_IMODE(sc_count_file.stat().st_mode) == 0o600
        dns_rows = [json.loads(line) for line in (ctrl_dir / "dns-arrivals.jsonl").read_text(encoding="utf-8").splitlines() if line.strip()]
        assert any(r["qname"] == "sctapi.ftqq.com" and r["peer"] == ROUTER_WAN_IP for r in dns_rows), dns_rows
        dns_after = _nft_read_counter(["chain", "inet", "cn_dns_direct", "output"], "udp dport 53")
        assert dns_after > dns_before
        assert _nft_read_mexit_packets(mexit_ns.pid) - mexit_baseline == 0
        results["scenarios"]["s3_route2_serverchan_fallback_receipt"] = {
            "dns_queries": len(dns_rows),
            "cn_dns_direct_pkts_delta": dns_after - dns_before,
            "sc_peer": sc_rows[0]["peer"],
            "sc_count": sc_count_file.read_text(encoding="utf-8").strip(),
            "monitored_exit_packets": _nft_read_mexit_packets(mexit_ns.pid) - mexit_baseline,
        }

        # Scenario 4: Both routes fail (W1 502 + ServerChan API error) -> no stamp, quota rolled back -> immediate retry succeeds
        (w1_app / "alert-bridge-dedup.json").unlink(missing_ok=True)
        (ctrl_dir / "sc-mode.txt").write_text("api_error\n", encoding="utf-8")
        cmd("/usr/bin/nft", "add", "rule", "inet", "sw_lan_tproxy", "prerouting", "iifname", "br-lan", "ip", "daddr", "@cn_direct", "counter", "return")
        cmd(
            "/usr/bin/nft", "add", "rule", "inet", "sw_lan_tproxy", "prerouting",
            "iifname", "br-lan", "meta", "nfproto", "ipv4", "meta", "l4proto", "tcp",
            "tproxy", "ip", "to", ":7895", "meta", "mark", "set", "0x00000002",
            "ct", "mark", "set", "0x00000200", "accept", "comment", "zoro-exit",
        )
        (stamp_dir / "zoro_uplink_down.stamp").unlink(missing_ok=True)
        s4_fail = _run_watchdog_snippet(
            repo_dir,
            '_zoro_uplink_alert\nwait',
            base_env,
            umask_val=args.umask,
        )
        assert s4_fail.returncode == 0, s4_fail.stderr
        if (stamp_dir / "zoro_uplink_down.stamp").exists():
            sc_txt = (ctrl_dir / "sc-arrivals.jsonl").read_text(encoding="utf-8") if (ctrl_dir / "sc-arrivals.jsonl").is_file() else ""
            raise AssertionError(f"unexpected stamp created on s4_fail! s4.stderr:\n{s4_fail.stderr}\nsc:\n{sc_txt}\ncount={sc_count_file.read_text(encoding='utf-8') if sc_count_file.is_file() else 'missing'}")
        assert sc_count_file.read_text(encoding="utf-8").split()[0] == "1", "ServerChan quota must roll back on code!=0"
        assert _nft_read_mexit_packets(mexit_ns.pid) - mexit_baseline == 0

        (ctrl_dir / "sc-mode.txt").write_text("ok\n", encoding="utf-8")
        s4_retry = _run_watchdog_snippet(
            repo_dir,
            '_zoro_uplink_alert\nwait',
            base_env,
            umask_val=args.umask,
        )
        assert s4_retry.returncode == 0, s4_retry.stderr
        sc_rows_4 = [json.loads(line) for line in (ctrl_dir / "sc-arrivals.jsonl").read_text(encoding="utf-8").splitlines() if line.strip()]
        assert len(sc_rows_4) == 3, sc_rows_4
        assert sc_rows_4[-1]["form"].get("title") == "surflare: Zoro uplink down"
        assert (stamp_dir / "zoro_uplink_down.stamp").exists()
        assert sc_count_file.read_text(encoding="utf-8").split()[0] == "2"
        assert _nft_read_mexit_packets(mexit_ns.pid) - mexit_baseline == 0
        results["scenarios"]["s4_dual_route_down_retry_and_quota_rollback"] = {
            "stamp_absent_on_fail": True,
            "quota_after_rollback": 1,
            "quota_after_retry": 2,
            "monitored_exit_packets": _nft_read_mexit_packets(mexit_ns.pid) - mexit_baseline,
        }

        # Scenario 5: Recovery + healthy diag_state export + restart cleanup + 2nd episode + backward clock preserve first_fault.json
        cmd("/usr/bin/nft", "flush", "chain", "inet", "fw4", "srcnat_wan")
        s5 = _run_watchdog_snippet(
            repo_dir,
            '_resolve_first_fault_episode "vpn"\n'
            '_resolve_first_fault_episode "zoro_uplink"\n'
            '_resolve_first_fault_episode "zoro_mode"\n'
            '_export_diag_state "OK"\n'
            'RESTART_MARKER=/run/surflare_restart DWELL_HISTORY=/run/dwell PIDFILE=/run/watchdog.pid _cleanup_on_startup\n'
            '_recover_fw4\n'
            'date() { if [ "${1:-}" = "+%s" ]; then echo 1600000000; else echo "2020-09-13T12:26:40Z"; fi; }\n'
            '_capture_first_fault "CN_EXIT" "vpn" "backward_clock"\n',
            base_env,
            umask_val=args.umask,
        )
        assert s5.returncode == 0, s5.stdout + s5.stderr
        assert (ctrl_dir / "fw4.reloads").is_file()
        assert "masquerade" in cmd("/usr/bin/nft", "list", "chain", "inet", "fw4", "srcnat_wan").stdout
        assert "fw4_active=0" in (ff_dir / "episode.state").read_text(encoding="utf-8")
        assert hashlib.sha256(ff_p.read_bytes()).hexdigest() == s1_sha
        s5_cur = json.loads((ff_dir / "current_episode.json").read_text(encoding="utf-8"))
        s5_diag = json.loads(diag_file.read_text(encoding="utf-8"))
        assert s5_cur["trigger"] == "CN_EXIT"
        assert s5_diag["vpn"]["health"] == "OK"
        assert hashlib.sha256(ev_log.read_bytes()).hexdigest() == ev_sha_before
        assert _nft_read_mexit_packets(mexit_ns.pid) - mexit_baseline == 0
        results["scenarios"]["s5_preservation_across_recovery_restart_and_second_episode"] = {
            "first_fault_sha256_preserved": True,
            "current_episode_trigger": s5_cur["trigger"],
            "diag_latest_health": s5_diag["vpn"]["health"],
            "monitored_exit_packets": _nft_read_mexit_packets(mexit_ns.pid) - mexit_baseline,
        }

        report = {
            "status": "PASS",
            "watchdog_sha256": hashlib.sha256((repo_dir / "surflare_watchdog.sh").read_bytes()).hexdigest(),
            "session_mode": args.session_mode or "surflare",
            "umask": f"{args.umask:03o}",
            **results,
        }
        print(json.dumps(report, indent=2, sort_keys=True))
        if args.out_json:
            Path(args.out_json).write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        return 0
    finally:
        for p in stack:
            if p.poll() is None:
                p.terminate()
                try:
                    p.wait(timeout=1.5)
                except subprocess.TimeoutExpired:
                    p.kill()


def run_bwrap_lab(args: argparse.Namespace) -> dict[str, Any]:
    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    mode = args.session_mode
    out_json = Path(args.out_json) if args.out_json else out_dir / f"lab-{mode}-umask-{args.umask:03o}.json"
    bwrap_cmd = [
        "/usr/bin/bwrap",
        "--unshare-user", "--uid", "0", "--gid", "0",
        "--cap-add", "ALL",
        "--unshare-net", "--unshare-pid",
        "--die-with-parent",
        "--ro-bind", "/usr", "/usr",
        "--symlink", "usr/bin", "/bin",
        "--symlink", "usr/bin", "/sbin",
        "--symlink", "usr/lib", "/lib",
        "--symlink", "usr/lib64", "/lib64",
        "--tmpfs", "/etc",
        "--tmpfs", "/var",
        "--tmpfs", "/run",
        "--tmpfs", "/tmp",
        "--tmpfs", "/root",
        "--tmpfs", "/usr/local",
        "--ro-bind", str(ROOT), "/repo",
        "--proc", "/proc",
        "--dev", "/dev",
        "/usr/bin/python3", "-I", "-B", f"/repo/tests/{Path(__file__).name}",
        "--inner",
        "--umask", f"{args.umask:03o}",
    ]
    bwrap_cmd.extend(["--session-mode", mode])

    proc = subprocess.run(bwrap_cmd, text=True, capture_output=True, timeout=120)
    if proc.returncode != 0:
        raise RuntimeError(f"bwrap lab failed ({proc.returncode}):\nSTDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}")
    data = json.loads(proc.stdout)
    if data["watchdog_sha256"] != hashlib.sha256(WATCHDOG_PATH.read_bytes()).hexdigest():
        raise RuntimeError("lab watchdog bytes differ from the source checkout")
    out_json.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return data


def run_bug_injections(out_dir: Path, out_json: Path | None = None) -> dict[str, Any]:
    out_dir.mkdir(parents=True, exist_ok=True)
    base_src = WATCHDOG_PATH.read_text(encoding="utf-8")

    specs = [
        ("ff1", "Remove pre-recovery LOCAL_FAIL first-fault capture",
         '\t\t\tif declare -F _capture_first_fault >/dev/null 2>&1; then\n\t\t\t\t_capture_first_fault "LOCAL_FAIL" "vpn" "local_vpn_state_lost"\n\t\t\tfi\n',
         "", "py", "test_main_loop_pre_recovery_and_non_ok_zoro_wiring"),
        ("ff2", "Remove pre-recovery TCP_BLOCK first-fault capture",
         '\t\t\tif declare -F _capture_first_fault >/dev/null 2>&1; then\n\t\t\t\t_capture_first_fault "TCP_BLOCK" "vpn" "diag=${_diag_conclusion:-no_diag}"\n\t\t\tfi\n',
         "", "py", "test_main_loop_pre_recovery_and_non_ok_zoro_wiring"),
        ("ff3", "Remove pre-recovery PROXY_BROKEN first-fault capture",
         '\t\tif declare -F _capture_first_fault >/dev/null 2>&1; then\n\t\t\t_capture_first_fault "PROXY_BROKEN" "vpn" "proxy_10800_not_forwarding"\n\t\tfi\n',
         "", "py", "test_main_loop_pre_recovery_and_non_ok_zoro_wiring"),
        ("ff4", "Remove pre-recovery CN_EXIT first-fault capture",
         '\t\tif declare -F _capture_first_fault >/dev/null 2>&1; then\n\t\t\t_capture_first_fault "CN_EXIT" "vpn" "cn_consecutive=$((_cn_consecutive + 1))"\n\t\tfi\n',
         "", "py", "test_main_loop_pre_recovery_and_non_ok_zoro_wiring"),
        ("ff5", "Remove pre-recovery PROBE_TIMEOUT first-fault capture",
         '\t\t\tif declare -F _capture_first_fault >/dev/null 2>&1; then\n\t\t\t\t_capture_first_fault "PROBE_TIMEOUT" "vpn" "all_external_probes_timed_out"\n\t\t\tfi\n',
         "", "py", "test_main_loop_pre_recovery_and_non_ok_zoro_wiring"),
        ("ff6", "Remove pre-recovery AUTH_EXPIRED first-fault capture",
         '\t\tif declare -F _capture_first_fault >/dev/null 2>&1; then\n\t\t\t_capture_first_fault "AUTH_EXPIRED" "vpn" "auth_expired_signal"\n\t\tfi\n',
         "", "py", "test_main_loop_pre_recovery_and_non_ok_zoro_wiring"),
        ("ff7", "Remove pre-recovery FW4_MASQUERADE_MISSING first-fault capture",
         '\tif declare -F _capture_first_fault >/dev/null 2>&1; then\n\t\t_capture_first_fault "FW4_MASQUERADE_MISSING" "fw4" "srcnat_wan_masquerade_missing"\n\tfi\n',
         "", "py", "test_main_loop_pre_recovery_and_non_ok_zoro_wiring"),
        ("ff8", "Remove pre-repair ZORO_MODE_LOST first-fault capture",
         '\tdeclare -F _capture_first_fault >/dev/null 2>&1 && _capture_first_fault "ZORO_MODE_LOST" "zoro_mode" "missing=${_zoro_missing}"\n',
         "", "py", "test_zoro_monitors_capture_first_fault_and_resolve"),
        ("ff9", "Remove pre-alert ZORO_UPLINK_DOWN first-fault capture",
         '\tif declare -F _capture_first_fault >/dev/null 2>&1; then\n\t\t_capture_first_fault "ZORO_UPLINK_DOWN" "zoro_uplink" "$_result"\n\tfi\n',
         "", "py", "test_zoro_monitors_capture_first_fault_and_resolve"),
        ("ff10", "Disable retention pin guard letting later episodes overwrite first_fault.json",
         '\t\t\t\tif [ "$_pin_age" -lt "$_ret_s" ]; then\n\t\t\t\t\t_write_pinned=0\n\t\t\t\tfi',
         '\t\t\t\tif [ "$_pin_age" -lt "$_ret_s" ]; then\n\t\t\t\t\t_write_pinned=1\n\t\t\t\tfi',
         "py", "test_first_fault_pre_recovery_retention_clock_cap_and_guards"),
        ("ff11", "Bypass active-plane cascade guard so cascade faults overwrite episode",
         '\t\tvpn)\n\t\t\t[ "$_va" -eq 1 ] && exit 0\n\t\t\t_va=1\n\t\t\t;;',
         '\t\tvpn) _va=1 ;;',
         "py", "test_first_fault_pre_recovery_retention_clock_cap_and_guards"),
        ("ff12", "Drop backward-clock guard on zoro_uplink_down.stamp age comparison",
         '\t\t\tif [ "$_age" -ge 0 ] && [ "$_age" -lt "${ZORO_UPLINK_SUPPRESS:-3600}" ]; then',
         '\t\t\tif [ "$_age" -lt "${ZORO_UPLINK_SUPPRESS:-3600}" ]; then',
         "py", "test_zoro_monitors_capture_first_fault_and_resolve"),
        ("ff13", "Disable FIRST_FAULT_MAX_RECORDS retention cap",
         '\t\tif [ "$_inc_count" -ge "$_max_rec" ]; then',
         '\t\tif false; then',
         "py", "test_first_fault_pre_recovery_retention_clock_cap_and_guards"),
        ("ff14", "Allow synthetic _INJECT_FAULT diagnostics into first-fault archive",
         '_capture_first_fault() {\n\t[ -n "${_INJECT_FAULT:-}" ] && return 0',
         '_capture_first_fault() {\n\t:',
         "py", "test_first_fault_pre_recovery_retention_clock_cap_and_guards"),
        ("ff15", "Conflate diag_state.json export with first_fault.json",
         '\t\tlog "diag_state.json updated ($(wc -c < "$_diag_file" 2>/dev/null || echo 0) bytes)"',
         '\t\tcp -f "$_diag_file" "${FIRST_FAULT_DIR:-/var/log/surflare/first-fault}/first_fault.json" 2>/dev/null || true\n\t\tlog "diag_state.json updated ($(wc -c < "$_diag_file" 2>/dev/null || echo 0) bytes)"',
         "py", "test_first_fault_pre_recovery_retention_clock_cap_and_guards"),
        ("ff16", "Create zoro_uplink_down.stamp before delivery succeeds",
         '\t\tlog "WARN: Zoro uplink probe ${_result}; rule left in place"',
         '\t\ttouch "$_stamp" 2>/dev/null || true\n\t\tlog "WARN: Zoro uplink probe ${_result}; rule left in place"',
         "sh", "tests/test_zoro_uplink_alert.sh"),
        ("ff17", "Create zoro_mode_lost.stamp before delivery succeeds",
         '\t\tlog "WARN: Zoro primary mode lost after tproxy rebuild; re-run zoro-exit on"',
         '\t\ttouch "$_stamp" 2>/dev/null || true\n\t\tlog "WARN: Zoro primary mode lost after tproxy rebuild; re-run zoro-exit on"',
         "py", "test_zoro_monitors_capture_first_fault_and_resolve"),
        ("ff18", "Let stale HTTP code mask non-zero curl_exit in _zoro_uplink_alert",
         '\t[ "$_curl_exit" -eq 0 ] || _code=000',
         '\t:',
         "sh", "tests/test_zoro_uplink_alert.sh"),
        ("ff19", "Drop _poll_zoro_monitors_once at shared main-loop tail",
         '\t\tfi\t\t# closes rate-check else\n\tfi\n\t_poll_zoro_monitors_once "${health:-unknown}"',
         '\t\tfi\t\t# closes rate-check else\n\tfi',
         "py", "test_main_loop_pre_recovery_and_non_ok_zoro_wiring"),
        ("ff20", "Remove --noproxy * from bridge curl in _deliver_alert",
         "\t\t_bridge_resp=$(curl -sSf --noproxy '*' --max-time \"$_bridge_timeout\" \\",
         "\t\t_bridge_resp=$(curl -sSf --max-time \"$_bridge_timeout\" \\",
         "py", "test_deliver_alert_json_noproxy_sc_code_and_concurrent_cap"),
        ("ff21", "Ignore ServerChan non-zero code/errno/HTML payload errors in _deliver_alert",
         "\t\tif [ -z \"$_sc_resp\" ] || printf '%s' \"$_sc_resp\" | grep -qiE '<html|<title|\"code\"[[:space:]]*:[[:space:]]*-?[1-9][0-9]*|\"errno\"[[:space:]]*:[[:space:]]*-?[1-9][0-9]*' || ! printf '%s' \"$_sc_resp\" | grep -qE '\"(code|errno)\"[[:space:]]*:[[:space:]]*0([^0-9]|$)'; then",
         "\t\tif false; then",
         "py", "test_deliver_alert_json_noproxy_sc_code_and_concurrent_cap"),
        ("ff22", "Bypass ServerChan flock daily-cap reservation allowing concurrent over-quota sends",
         '\tif [ ! -L "$_sc_file" ] && [ ! -L "$_sc_lock" ] && command -v flock >/dev/null 2>&1; then',
         '\tif false; then',
         "py", "test_deliver_alert_concurrent_quota_cap"),
        ("ff23", "Remove pre-recovery WIFI_CRASH first-fault capture and cooldown Zoro poll",
         '\t\tif declare -F _capture_first_fault >/dev/null 2>&1; then\n\t\t\t_capture_first_fault "WIFI_CRASH" "vpn" "iwlwifi_crash_detected"\n\t\tfi',
         "", "py", "test_main_loop_pre_recovery_and_non_ok_zoro_wiring"),
        ("ff24", "Remove pre-recovery TPROXY_503_DEGRADED first-fault capture",
         '\t\t\t\t\tif declare -F _capture_first_fault >/dev/null 2>&1; then\n\t\t\t\t\t\t_capture_first_fault "TPROXY_503_DEGRADED" "vpn" "http_503=${_tproxy_503}"\n\t\t\t\t\tfi',
         "", "py", "test_main_loop_pre_recovery_and_non_ok_zoro_wiring"),
        ("ff25", "Share ZORO_ALERT_STAMP_DIR directory lock between _zoro_mode_loss_alert and _zoro_uplink_alert",
         '\t\tif [ ! -L "$_stamp_dir" ] && [ ! -L "$_stamp_lock" ] && [ ! -L "$_stamp" ] && mkdir -p "$_stamp_dir" 2>/dev/null && command -v flock >/dev/null 2>&1; then\n\t\t\tif { exec 7>>"$_stamp_lock"; } 2>/dev/null; then',
         '\t\tif mkdir -p "$_stamp_dir" 2>/dev/null && command -v flock >/dev/null 2>&1; then\n\t\t\tif { exec 7<"$_stamp_dir"; } 2>/dev/null; then',
         "py", "test_zoro_monitors_capture_first_fault_and_resolve"),
        ("ff26", "Leave zoro_uplink_active latched when ZORO_STATE_FILE != on",
         '\tif [ ! -s "$ZORO_STATE_FILE" ] || [ "$(tr -d \' \\r\' < "$ZORO_STATE_FILE")" != on ]; then\n\t\tdeclare -F _resolve_first_fault_episode >/dev/null 2>&1 && _resolve_first_fault_episode "zoro_uplink"\n\t\treturn 0\n\tfi',
         '\t[ -s "$ZORO_STATE_FILE" ] || return 0\n\t[ "$(tr -d \' \\r\' < "$ZORO_STATE_FILE")" = on ] || return 0',
         "py", "test_zoro_monitors_capture_first_fault_and_resolve"),
        ("ff27", "Leave zoro_mode_active latched when ZORO_STATE_FILE != on",
         '\tif [ ! -s "$ZORO_STATE_FILE" ] || [ "$(tr -d \' \\r\' < "$ZORO_STATE_FILE")" != on ]; then\n\t\t[ -L "$_stamp_dir" ] || [ -L "$_stamp_dir/zoro_mode_restore.stamp" ] || rm -f "$_stamp_dir/zoro_mode_restore.stamp" 2>/dev/null || true\n\t\tdeclare -F _resolve_first_fault_episode >/dev/null 2>&1 && _resolve_first_fault_episode "zoro_mode"\n\t\treturn 0\n\tfi',
         '\t[ -s "$ZORO_STATE_FILE" ] || return 0\n\t[ "$(tr -d \' \\r\' < "$ZORO_STATE_FILE")" = on ] || return 0',
         "py", "test_zoro_monitors_capture_first_fault_and_resolve"),
        ("ff28", "Replace canonical _zoro_uplink_alert rule check with comment-only grep",
         "\t}' | grep -Fx \"$_expect\" >/dev/null 2>&1 || {",
         "\t}' >/dev/null 2>&1; printf '%s\\n' \"$_zoro_chain\" | grep -F 'comment \"zoro-exit\"' >/dev/null 2>&1 || {",
         "sh", "tests/test_zoro_uplink_alert.sh"),
        ("ff29", "Query unused table 202 instead of table 101 in _capture_first_fault",
         '\t_t101=$(ip route show table "${ZORO_ROUTE_TABLE:-101}" 2>/dev/null | wc -l || echo 0)',
         '\t_t101=$(ip route show table 202 2>/dev/null | wc -l || echo 0)',
         "py", "test_first_fault_pre_recovery_retention_clock_cap_and_guards"),
        ("ff30", "Accept empty HTTP 200 bridge payload in _deliver_alert",
         "\t\t\tif [ -z \"$_bridge_resp\" ] || ! printf '%s' \"$_bridge_resp\" | grep -qE '\"status\"[[:space:]]*:[[:space:]]*\"(ok|suppressed|deduped)\"'; then",
         "\t\t\tif [ -n \"$_bridge_resp\" ] && ! printf '%s' \"$_bridge_resp\" | grep -qE '\"status\"[[:space:]]*:[[:space:]]*\"(ok|suppressed|deduped)\"'; then",
         "py", "test_deliver_alert_json_noproxy_sc_code_and_concurrent_cap"),
        ("ff31", "Drop pre-cooldown _poll_zoro_monitors_once before cn-exit-all-nodes storm",
         '\t\tif [ "$_cn_consecutive" -ge "${#NODE_CANDIDATES[@]}" ]; then\n\t\t\t_poll_zoro_monitors_once "$health"\n\t\t\t_enter_storm_cooldown "cn-exit-all-nodes"',
         '\t\tif [ "$_cn_consecutive" -ge "${#NODE_CANDIDATES[@]}" ]; then\n\t\t\t_enter_storm_cooldown "cn-exit-all-nodes"',
         "py", "test_main_loop_pre_recovery_and_non_ok_zoro_wiring"),
        ("ff32", "Remove trailing-slash strip on FIRST_FAULT_DIR before symlink guard",
         '\twhile [ "$_ff_dir" != "/" ] && [ "${_ff_dir%/}" != "$_ff_dir" ]; do\n\t\t_ff_dir="${_ff_dir%/}"\n\tdone\n\tlocal _ret_s="${FIRST_FAULT_RETENTION_S:-86400}"',
         '\tlocal _ret_s="${FIRST_FAULT_RETENTION_S:-86400}"',
         "py", "test_first_fault_pre_recovery_retention_clock_cap_and_guards"),
        ("ff33", "Remove pre-recovery EXIT_COUNTRY_BLOCKED first-fault capture",
         '\t\t\tif declare -F _capture_first_fault >/dev/null 2>&1; then\n\t\t\t\t_capture_first_fault "EXIT_COUNTRY_BLOCKED" "vpn" "exit=${health}"\n\t\t\tfi',
         "", "py", "test_main_loop_pre_recovery_and_non_ok_zoro_wiring"),
        ("ff34", "Drop post-crash healthy resolve",
         '\t\t\t\tif declare -F _resolve_first_fault_episode >/dev/null 2>&1; then\n\t\t\t\t\t_resolve_first_fault_episode "vpn"\n\t\t\t\tfi\n\t\t\t\tfail_count=0',
         '\t\t\t\tfail_count=0', "py", "test_main_loop_pre_recovery_and_non_ok_zoro_wiring"),
        ("ff35", "Drop cascade WIFI_CRASH _poll_zoro_monitors_once",
         '\t\t\tlog "Crash cascade: ${CRASH_MAX_PER_WINDOW} crashes in ${CRASH_WINDOW}s, cooldown ${CRASH_EXTENDED_COOLDOWN}s"\n\t\t\t_poll_zoro_monitors_once "WIFI_CRASH"',
         '\t\t\tlog "Crash cascade: ${CRASH_MAX_PER_WINDOW} crashes in ${CRASH_WINDOW}s, cooldown ${CRASH_EXTENDED_COOLDOWN}s"',
         "py", "test_main_loop_pre_recovery_and_non_ok_zoro_wiring"),
        ("ff36", "Drop reconnect-rate-limit cooldown _poll_zoro_monitors_once",
         '\t\t\tlog "Reconnect rate exceeded (${_reconnect_window_count}/${RECONNECT_RATE_MAX} in ${RECONNECT_RATE_WINDOW}s)"\n\t\t\t_poll_zoro_monitors_once "${health:-unknown}"',
         '\t\t\tlog "Reconnect rate exceeded (${_reconnect_window_count}/${RECONNECT_RATE_MAX} in ${RECONNECT_RATE_WINDOW}s)"',
         "py", "test_main_loop_pre_recovery_and_non_ok_zoro_wiring"),
        ("ff37", "Drop subscription cooldown _poll_zoro_monitors_once",
         '\t\t\t\t\tlog "Subscription expired, entering 1h cooldown (reconnect will not help)"\n\t\t\t\t\t_poll_zoro_monitors_once "${health:-unknown}"',
         '\t\t\t\t\tlog "Subscription expired, entering 1h cooldown (reconnect will not help)"',
         "py", "test_main_loop_pre_recovery_and_non_ok_zoro_wiring"),
        ("ff38", "Drop steady-state OK vpn episode resolution",
         '\t\t\t\t_healthy_consecutive=0\n\t\t\t\tif declare -F _resolve_first_fault_episode >/dev/null 2>&1; then\n\t\t\t\t\t_resolve_first_fault_episode "vpn"\n\t\t\t\tfi',
         '\t\t\t\t_healthy_consecutive=0',
         "py", "test_main_loop_pre_recovery_and_non_ok_zoro_wiring"),
        ("ff39", "Drop main-loop periodic fw4 episode resolution",
         '\t\tif _check_fw4_health; then\n\t\t\tif declare -F _resolve_first_fault_episode >/dev/null 2>&1; then\n\t\t\t\t_resolve_first_fault_episode "fw4"\n\t\t\tfi',
         '\t\tif _check_fw4_health; then\n\t\t\t:',
         "py", "test_main_loop_pre_recovery_and_non_ok_zoro_wiring"),
        ("ff40", "Drop shared-reconnect post-recovery vpn episode resolution",
         '\t\t\t\t\tif declare -F _resolve_first_fault_episode >/dev/null 2>&1; then\n\t\t\t\t\t\t_resolve_first_fault_episode "vpn"\n\t\t\t\t\tfi\n\t\t\t\t\tstop_packet_trace >/dev/null 2>&1',
         '\t\t\t\t\tstop_packet_trace >/dev/null 2>&1',
         "py", "test_main_loop_pre_recovery_and_non_ok_zoro_wiring"),
        ("ff41", "Bypass SESSION_MODE=retired message branch in _zoro_mode_loss_alert",
         '\tif [ "${SESSION_MODE:-surflare}" = "retired" ]; then\n\t\t_loss_msg=',
         '\tif false; then\n\t\t_loss_msg=',
         "py", "test_zoro_monitors_capture_first_fault_and_resolve"),
        ("ff42", "Bypass same-channel flock serialization in _zoro_mode_loss_alert",
         '\t\t\tif { exec 7>>"$_stamp_lock"; } 2>/dev/null; then',
         '\t\t\tif false; then',
         "py", "test_zoro_monitors_capture_first_fault_and_resolve"),
        ("ff43", "Restore early return 0 on zoro_mode_restore.stamp suppress in _zoro_mode_loss_alert",
         '\t\tif [ "$_zoro_rage" -lt 300 ]; then\n\t\t\tlog "Zoro restore suppressed (${_zoro_rage}s < 300s)"\n\t\t\t[ "$(cat "$_zoro_rstamp" 2>/dev/null)" = "failed" ] || return 0',
         '\t\tif [ "$_zoro_rage" -lt 300 ]; then\n\t\t\tlog "Zoro restore suppressed (${_zoro_rage}s < 300s)"\n\t\t\treturn 0',
         "py", "test_zoro_monitors_capture_first_fault_and_resolve"),
        ("ff44", "Fire false mode-loss alert within 300s of successful ensure repair",
         '\t\t\tlog "Zoro restore suppressed (${_zoro_rage}s < 300s)"\n\t\t\t[ "$(cat "$_zoro_rstamp" 2>/dev/null)" = "failed" ] || return 0',
         '\t\t\tlog "Zoro restore suppressed (${_zoro_rage}s < 300s)"',
         "py", "test_zoro_monitors_capture_first_fault_and_resolve"),
        ("ff45", "Leave zoro_mode_restore.stamp behind on off/cleaned verdict or off transition",
         '\t\t\t\tif [ "$_zoro_health" = off ] || [ "$_zoro_health" = cleaned ]; then\n\t\t\t\t\t[ -L "$_stamp_dir" ] || [ -L "$_zoro_rstamp" ] || rm -f "$_zoro_rstamp" 2>/dev/null || true\n\t\t\t\telse',
         '\t\t\t\tif false; then\n\t\t\t\t\t:',
         "py", "test_zoro_monitors_capture_first_fault_and_resolve"),
        ("ff46", "Skip writing ok zoro_mode_restore.stamp on on --repair health=repaired branch",
         '\t\t\t\t\t\t*health=repaired*)\n\t\t\t\t\t\t\t[ -L "$_stamp_dir" ] || [ -L "$_zoro_rstamp" ] || printf \'ok\\n\' >"$_zoro_rstamp" 2>/dev/null || true\n\t\t\t\t\t\t\tlog "Zoro listener recovered through on --repair"',
         '\t\t\t\t\t\t*health=repaired*)\n\t\t\t\t\t\t\tlog "Zoro listener recovered through on --repair"',
         "py", "test_zoro_monitors_capture_first_fault_and_resolve"),
        ("ff47", "Leave stale zoro_mode_restore.stamp behind on healthy branch",
         '\t\t[ -L "$_stamp_dir" ] || { [ -L "$_stamp_dir/zoro_busy.count" ] || rm -f "$_stamp_dir/zoro_busy.count" 2>/dev/null; [ -L "$_stamp_dir/zoro_mode_restore.stamp" ] || rm -f "$_stamp_dir/zoro_mode_restore.stamp" 2>/dev/null; } || true',
         '\t\t[ -L "$_stamp_dir" ] || [ -L "$_stamp_dir/zoro_busy.count" ] || rm -f "$_stamp_dir/zoro_busy.count" 2>/dev/null || true',
         "py", "test_zoro_monitors_capture_first_fault_and_resolve"),
        ("ff48", "Leave zoro_mode_restore.stamp behind on invalid ensure verdict",
         '\t\t\t\t*) [ -L "$_stamp_dir" ] || [ -L "$_zoro_rstamp" ] || rm -f "$_zoro_rstamp" 2>/dev/null || true; log "WARN: invalid ensure verdict; leaving state unknown"; return 0 ;;',
         '\t\t\t\t*) log "WARN: invalid ensure verdict; leaving state unknown"; return 0 ;;',
         "py", "test_zoro_monitors_capture_first_fault_and_resolve"),
        ("ff49", "Remove trailing-slash strip loop on SERVERCHAN_COUNT_FILE in _deliver_alert",
         '\tlocal _sc_file="${SERVERCHAN_COUNT_FILE:-/run/surflare_serverchan_count}"\n\twhile [ "$_sc_file" != "/" ] && [ "${_sc_file%/}" != "$_sc_file" ]; do\n\t\t_sc_file="${_sc_file%/}"\n\tdone',
         '\tlocal _sc_file="${SERVERCHAN_COUNT_FILE:-/run/surflare_serverchan_count}"',
         "py", "test_deliver_alert_json_noproxy_sc_code_and_concurrent_cap"),
        ("ff50", "Drop SESSION_MODE=retired main-loop periodic fw4 episode resolution",
         '\t\t\tif _check_fw4_health; then\n\t\t\t\tif declare -F _resolve_first_fault_episode >/dev/null 2>&1; then\n\t\t\t\t\t_resolve_first_fault_episode "fw4"\n\t\t\t\tfi',
         '\t\t\tif _check_fw4_health; then\n\t\t\t\t:',
         "py", "test_retired_main_loop_fw4_episode_resolution"),
    ]

    required_markers = {
        "ff7": "FW4_CAPTURE_ABSENT_AFTER_RELOAD",
        "ff8": "MODE_CAPTURE_ABSENT_AFTER_ENSURE",
        "ff9": "UPLINK_CAPTURE_ABSENT_AFTER_DELIVERY",
        "ff15": "FIRST_FAULT_MISSING_TRIGGER",
        "ff22": "QUOTA_RECEIVER_LIMIT",
        "ff38": "OK_STEADY_VPN_NOT_RESOLVED",
        "ff39": "OK_STEADY_FW4_NOT_RESOLVED",
        "ff50": "RETIRED_FW4_NOT_RESOLVED",
    }

    rows = []
    with tempfile.TemporaryDirectory() as tmp:
        td = Path(tmp)
        for inj_id, desc, target, repl, kind, test_target in specs:
            cnt = base_src.count(target)
            if cnt != 1:
                raise RuntimeError(f"injection {inj_id} expected count=1, got {cnt}")
            mut_p = td / f"watchdog_{inj_id}.sh"
            mut_p.write_text(base_src.replace(target, repl, 1), encoding="utf-8")
            syn = subprocess.run(["/bin/bash", "-n", str(mut_p)], capture_output=True, text=True, timeout=15)
            if syn.returncode != 0:
                raise RuntimeError(f"injection {inj_id} failed bash -n: {syn.stderr}")
            env = dict(os.environ, FIRST_FAULT_WATCHDOG=str(mut_p), WD=str(mut_p))
            if kind == "py":
                res = subprocess.run(
                    ["/usr/bin/python3", "-I", "-B", str(ROOT / "tests" / "test_first_fault_and_alert.py"), f"FirstFaultAndAlertTests.{test_target}"],
                    capture_output=True,
                    text=True,
                    env=env,
                    timeout=35,
                )
                killed = (
                    res.returncode != 0
                    and "FAILED (failures=" in res.stderr
                    and "errors=" not in res.stderr
                )
                marker = required_markers.get(inj_id)
                if marker:
                    killed = killed and (marker in res.stderr)
            else:
                res = subprocess.run(
                    ["/bin/bash", str(ROOT / test_target)],
                    capture_output=True,
                    text=True,
                    env=env,
                    timeout=35,
                )
                killed = res.returncode != 0
            rows.append({"id": inj_id, "desc": desc, "count": cnt, "killed": killed})
            if not killed:
                raise AssertionError(f"bug injection survived: {inj_id} ({desc})\nSTDOUT:\n{res.stdout}\nSTDERR:\n{res.stderr}")

    report = {"status": "PASS", "killed": len(rows), "total": len(specs), "injections": rows}
    target_json = out_json or (out_dir / "first-fault-injections.json")
    target_json.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    return report


def _parse_umask(s: str) -> int:
    return int(s, 8)


def main() -> int:
    p = argparse.ArgumentParser(description="First-fault and alert delivery checks")
    p.add_argument("--all", action="store_true")
    p.add_argument("--lab", action="store_true")
    p.add_argument("--injections", action="store_true")
    p.add_argument("--inner", action="store_true")
    p.add_argument("--wan-srv", action="store_true")
    p.add_argument("--w1-gw", action="store_true")
    p.add_argument("--session-mode", choices=("surflare", "retired"), default="surflare")
    p.add_argument("--umask", type=_parse_umask, default=0o022)
    p.add_argument("--out-dir", default="")
    p.add_argument("--out-json", default="")
    args = p.parse_args()
    if not (args.all or args.lab or args.injections or args.inner or args.wan_srv or args.w1_gw):
        p.error("select --all, --lab, or --injections")

    out_dir = Path(args.out_dir) if args.out_dir else Path(tempfile.mkdtemp(prefix="ff-lab-"))
    args.out_dir = str(out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)

    if args.wan_srv:
        run_wan_services(out_dir)
        return 0
    if args.w1_gw:
        run_w1_gw_server(out_dir)
        return 0
    if args.inner:
        return _inner_orchestrator(args)

    summary: dict[str, Any] = {"status": "PASS"}
    if args.all:
        for mode, mask in (("surflare", 0o022), ("surflare", 0o077), ("retired", 0o077)):
            arm = argparse.Namespace(**(vars(args) | {"session_mode": mode, "umask": mask, "out_json": ""}))
            summary[f"lab_{mode}_{mask:03o}"] = run_bwrap_lab(arm)
    elif args.lab:
        summary["lab"] = run_bwrap_lab(args)
    if args.injections:
        summary["injections"] = run_bug_injections(out_dir, Path(args.out_json) if args.out_json else None)

    print(json.dumps(summary, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
