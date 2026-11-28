#!/usr/bin/env python3
"""Isolated multi-namespace lab, dual-stack witness receiver, negative controls,
wire protocol checks, and 17 fix-site bug injections for EasyLAN client monitoring.
"""
import argparse
from contextlib import ExitStack
import http.server
import json
import os
from pathlib import Path
import pwd
import re
import shutil
import socket
import socketserver
import struct
import subprocess as sp
import sys
import tempfile
import threading
import time
from typing import Any, Optional


THIS_FILE = Path(__file__).resolve()
REPO_ROOT = THIS_FILE.parents[1]
SCRIPTS_DIR = REPO_ROOT / "scripts"
if str(SCRIPTS_DIR) not in sys.path:
    sys.path.insert(0, str(SCRIPTS_DIR))

import easylan_client_probe as ecp  # noqa: E402


BASE_ENV = {"PATH": "/usr/local/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"}
IP_BIN = "/usr/bin/ip"
NFT_BIN = "/usr/bin/nft"
PY_BIN = "/usr/bin/python3"
SS_BIN = "/usr/bin/ss"
CURL_BIN = "/usr/bin/curl"

ROUTER_LAN_V4 = "10.77.0.1"
ROUTER_LAN_ULA = "fd77::1"
ROUTER_LAN_GUA = "2001:db8:77::1"
WAN_ROUTER_V4 = "10.78.0.2"
WAN_RECV_V4 = "10.78.0.1"
WAN_ROUTER_V6 = "2001:db8:78::2"
WAN_RECV_V6 = "2001:db8:78::1"
ZLINK_ROUTER_V4 = "10.79.0.2"
ZLINK_UP_V4 = "10.79.0.1"
ZORO_EXIT_V4 = "198.18.0.1"
ZORO_RECV_V4 = "198.18.0.2"

TARGET_EXT_V4 = "203.0.113.30"
TARGET_CN_V4 = "198.51.100.10"
TARGET_EXT_V6 = "2001:db8:203::30"
TARGET_CN_V6 = "2001:db8:198::10"

ORD_V4 = "10.77.0.40"
ORD_ULA = "fd77::40"
ORD_GUA = "2001:db8:77::40"
ORD_MAC = "02:00:00:77:00:40"

BYP_V4 = "10.77.0.31"
BYP_ULA = "fd77::31"
BYP_GUA = "2001:db8:77::31"
BYP_MAC = "02:00:00:77:00:31"

ANSWER_V4 = "192.0.2.200"
ANSWER_V6 = "2001:db8:203::200"


def find_xray_bin(explicit: Optional[str] = None) -> Optional[Path]:
    user_xray = str(Path(pwd.getpwuid(os.getuid()).pw_dir) / ".local" / "bin" / "xray")
    for cand in (
        explicit,
        shutil.which("xray"),
        user_xray,
        "/usr/local/bin/xray",
        "/usr/bin/xray",
    ):
        if cand and Path(cand).is_file() and os.access(cand, os.X_OK):
            return Path(cand)
    return None


def cmd(*args: str, wait: float = 15.0, must: bool = True, env: Optional[dict[str, str]] = None, stdin: Optional[str] = None) -> sp.CompletedProcess[str]:
    p = sp.run(
        args,
        capture_output=True,
        text=True,
        input=stdin,
        timeout=wait,
        env=env if env is not None else BASE_ENV,
    )
    if must and p.returncode != 0:
        raise RuntimeError(f"cmd failed rc={p.returncode}: {args}\nstdout={p.stdout[-400:]}\nstderr={p.stderr[-600:]}")
    return p


def ns(pid: int, *args: str) -> tuple[str, ...]:
    return ("/usr/bin/nsenter", "-t", str(pid), "-n", "--", *args)


def wait_until(fn, wait_s: float = 10.0) -> bool:
    end = time.monotonic() + wait_s
    while time.monotonic() < end:
        if fn():
            return True
        time.sleep(0.08)
    return bool(fn())


def open_actor(st: ExitStack, out_dir: Path, label: str, args: tuple[str, ...], env: Optional[dict[str, str]] = None) -> sp.Popen[str]:
    out_f = st.enter_context((out_dir / f"{label}.stdout").open("w", encoding="utf-8"))
    err_f = st.enter_context((out_dir / f"{label}.stderr").open("w", encoding="utf-8"))
    p = sp.Popen(args, stdin=sp.DEVNULL, stdout=out_f, stderr=err_f, text=True, env=env or BASE_ENV)

    def reap() -> None:
        if p.poll() is None:
            p.terminate()
            try:
                p.wait(timeout=2)
            except sp.TimeoutExpired:
                p.kill()
                p.wait(timeout=2)

    st.callback(reap)
    return p


# ---------------------------------------------------------------------------
# Independent Dual-Stack Witness Receiver (HTTP + UDP/TCP DNS)
# ---------------------------------------------------------------------------

def _build_dns_witness_reply(req: bytes, mode: str) -> tuple[Optional[bytes], str, str]:
    if len(req) < 12:
        return None, "", ""
    txid, flags, qdcount, _an, _ns, _ar = struct.unpack(">6H", req[:12])
    if qdcount != 1:
        return None, "", ""
    try:
        qname, off = ecp._read_dns_name(req, 12)
        if off + 4 > len(req):
            return None, "", ""
        qtype, qclass = struct.unpack(">HH", req[off : off + 4])
    except ValueError:
        return None, "", ""
    qtype_name = ecp.QTYPE_REV.get(qtype, str(qtype))
    q_wire = req[12 : off + 4]
    rd_bit = flags & 0x0100
    if mode == "servfail":
        hdr = struct.pack(">6H", txid, 0x8002 | rd_bit, 1, 0, 0, 0)
        return hdr + q_wire, qname, qtype_name
    if qclass == 1 and qtype == 1:
        rdata = socket.inet_pton(socket.AF_INET, ANSWER_V4)
        ans = b"\xc0\x0c" + struct.pack(">HHIH", 1, 1, 300, 4) + rdata
        hdr = struct.pack(">6H", txid, 0x8080 | rd_bit, 1, 1, 0, 0)
        return hdr + q_wire + ans, qname, qtype_name
    if qclass == 1 and qtype == 28:
        rdata = socket.inet_pton(socket.AF_INET6, ANSWER_V6)
        ans = b"\xc0\x0c" + struct.pack(">HHIH", 28, 1, 300, 16) + rdata
        hdr = struct.pack(">6H", txid, 0x8080 | rd_bit, 1, 1, 0, 0)
        return hdr + q_wire + ans, qname, qtype_name
    hdr = struct.pack(">6H", txid, 0x8080 | rd_bit, 1, 0, 0, 0)
    return hdr + q_wire, qname, qtype_name


def run_witness_server(out_dir: Path) -> int:
    log_lock = threading.Lock()
    http_log = out_dir / "http-arrivals.jsonl"
    dns_log = out_dir / "dns-arrivals.jsonl"
    mode_file = out_dir / "dns-mode.txt"
    netns_id = os.readlink("/proc/self/ns/net")

    def log_row(path: Path, row: dict) -> None:
        line = json.dumps(row, sort_keys=True) + "\n"
        with log_lock:
            with path.open("a", encoding="utf-8") as fh:
                fh.write(line)
                fh.flush()
                os.fsync(fh.fileno())

    def current_dns_mode() -> str:
        if mode_file.is_file():
            return mode_file.read_text(encoding="utf-8").strip() or "healthy"
        return "healthy"

    class HttpHandler(http.server.BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            if self.path == "/generate_204":
                self.send_response(204)
                self.send_header("Content-Length", "0")
                self.end_headers()
                return
            peer = ecp.normalize_ip(self.client_address[0])
            sockname = self.connection.getsockname()
            local_ip = ecp.normalize_ip(sockname[0])
            af = "ipv6" if ":" in local_ip else "ipv4"
            token = self.path.lstrip("/")
            row = {
                "token": token,
                "peer": peer,
                "dest": [local_ip, sockname[1]],
                "af": af,
                "ns": netns_id,
                "at": time.monotonic_ns(),
            }
            log_row(http_log, row)
            payload = json.dumps(row).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Length", str(len(payload)))
            self.end_headers()
            self.wfile.write(payload)

        def log_message(self, *args) -> None:
            pass

    class HttpServerV6(http.server.ThreadingHTTPServer):
        address_family = socket.AF_INET6

    class DnsUdpHandler(socketserver.BaseRequestHandler):
        def handle(self) -> None:
            req, sock = self.request
            peer = ecp.normalize_ip(self.client_address[0])
            dest = ecp.normalize_ip(sock.getsockname()[0])
            af = "ipv6" if ":" in dest else "ipv4"
            mode = current_dns_mode()
            resp, qname, qtype_name = _build_dns_witness_reply(req, mode)
            if qname:
                log_row(
                    dns_log,
                    {
                        "qname": qname,
                        "qtype": qtype_name,
                        "peer": peer,
                        "dest": dest,
                        "af": af,
                        "transport": "udp",
                        "mode": mode,
                        "ns": netns_id,
                        "at": time.monotonic_ns(),
                    },
                )
            if resp is not None:
                sock.sendto(resp, self.client_address)

    class DnsUdpV4(socketserver.ThreadingUDPServer):
        allow_reuse_address = True

    class DnsUdpV6(socketserver.ThreadingUDPServer):
        address_family = socket.AF_INET6
        allow_reuse_address = True

    class DnsTcpHandler(socketserver.BaseRequestHandler):
        def handle(self) -> None:
            conn = self.request
            conn.settimeout(2.0)
            peer = ecp.normalize_ip(self.client_address[0])
            dest = ecp.normalize_ip(conn.getsockname()[0])
            af = "ipv6" if ":" in dest else "ipv4"
            while True:
                try:
                    hdr = ecp._recv_exact(conn, 2)
                except (EOFError, socket.timeout, OSError):
                    return
                qlen = struct.unpack(">H", hdr)[0]
                if qlen < 12 or qlen > 4096:
                    return
                try:
                    req = ecp._recv_exact(conn, qlen)
                except (EOFError, socket.timeout, OSError):
                    return
                mode = current_dns_mode()
                resp, qname, qtype_name = _build_dns_witness_reply(req, mode)
                if qname:
                    log_row(
                        dns_log,
                        {
                            "qname": qname,
                            "qtype": qtype_name,
                            "peer": peer,
                            "dest": dest,
                            "af": af,
                            "transport": "tcp",
                            "mode": mode,
                            "ns": netns_id,
                            "at": time.monotonic_ns(),
                        },
                    )
                if resp is not None:
                    conn.sendall(struct.pack(">H", len(resp)) + resp)

    class DnsTcpV4(socketserver.ThreadingTCPServer):
        allow_reuse_address = True

    class DnsTcpV6(socketserver.ThreadingTCPServer):
        address_family = socket.AF_INET6
        allow_reuse_address = True

    servers = [
        http.server.ThreadingHTTPServer((TARGET_EXT_V4, 8443), HttpHandler),
        http.server.ThreadingHTTPServer((TARGET_CN_V4, 8443), HttpHandler),
        HttpServerV6((TARGET_EXT_V6, 8443), HttpHandler),
        HttpServerV6((TARGET_CN_V6, 8443), HttpHandler),
        DnsUdpV4((TARGET_EXT_V4, 53), DnsUdpHandler),
        DnsUdpV6((TARGET_EXT_V6, 53), DnsUdpHandler),
        DnsTcpV4((TARGET_EXT_V4, 53), DnsTcpHandler),
        DnsTcpV6((TARGET_EXT_V6, 53), DnsTcpHandler),
    ]
    for srv in servers:
        t = threading.Thread(target=srv.serve_forever, daemon=True)
        t.start()
    (out_dir / "witness.ready").write_text(str(os.getpid()), encoding="utf-8")
    threading.Event().wait()
    return 0


# ---------------------------------------------------------------------------
# Wire-Level & Witness Honesty Unit Tests + 17 Fix-Site Bug Injections
# ---------------------------------------------------------------------------

def _pack_dns_packet_custom(
    txid: int,
    flags: int,
    qname: str,
    qtype: int,
    answers: list[tuple[bytes, int, int, bytes]],
    qd_count: int = 1,
) -> bytes:
    header = struct.pack(">6H", txid, flags, qd_count, len(answers), 0, 0)
    question = ecp._encode_qname(qname) + struct.pack(">HH", qtype, 1)
    body = bytearray()
    for owner_wire, rtype, ttl, rdata in answers:
        body.extend(owner_wire)
        body.extend(struct.pack(">HHIH", rtype, 1, ttl, len(rdata)))
        body.extend(rdata)
    return header + question + bytes(body)


def run_wire_protocol_tests() -> dict:
    """Test strict RFC 1035 parser, TCP fragmented framing, CNAME chain, and missing-witness guard."""
    txid, _ = ecp.build_dns_query("unit.clientmon.invalid", "A", txid=0x4142)

    # 1. Valid CNAME chain resolving to A record + unrelated rogue owner ignored
    qname_wire = ecp._encode_qname("unit.clientmon.invalid")
    alias_wire = ecp._encode_qname("alias.clientmon.invalid")
    rogue_wire = ecp._encode_qname("unrelated.attacker.invalid")
    pkt_cname = _pack_dns_packet_custom(
        0x4142,
        0x8180,
        "unit.clientmon.invalid",
        1,
        [
            (qname_wire, 5, 60, alias_wire),
            (rogue_wire, 1, 60, socket.inet_pton(socket.AF_INET, "198.51.100.99")),
            (alias_wire, 1, 45, socket.inet_pton(socket.AF_INET, "192.0.2.201")),
        ],
    )
    res_cname = ecp.parse_dns_response(pkt_cname, 0x4142, "unit.clientmon.invalid", "A")
    assert res_cname["ok"] and res_cname["addresses"] == ["192.0.2.201"], res_cname
    assert res_cname["min_ttl"] == 45, res_cname

    # 2. Rogue unrelated owner alone must FAIL
    pkt_rogue = _pack_dns_packet_custom(
        0x4142,
        0x8180,
        "unit.clientmon.invalid",
        1,
        [(rogue_wire, 1, 60, socket.inet_pton(socket.AF_INET, "198.51.100.99"))],
    )
    res_rogue = ecp.parse_dns_response(pkt_rogue, 0x4142, "unit.clientmon.invalid", "A")
    assert not res_rogue["ok"] and res_rogue["error"] == "no_matching_answer_records", res_rogue

    # 3. CNAME self/mutual loop with no terminal address must FAIL without infinite loop
    pkt_loop = _pack_dns_packet_custom(
        0x4142,
        0x8180,
        "unit.clientmon.invalid",
        1,
        [(qname_wire, 5, 60, alias_wire), (alias_wire, 5, 60, qname_wire)],
    )
    res_loop = ecp.parse_dns_response(pkt_loop, 0x4142, "unit.clientmon.invalid", "A")
    assert not res_loop["ok"] and res_loop["error"] == "no_matching_answer_records", res_loop

    # 4. TXID mismatch, question mismatch, and TC=1 truncation must FAIL
    pkt_bad_txid = _pack_dns_packet_custom(0x9999, 0x8180, "unit.clientmon.invalid", 1, [])
    assert ecp.parse_dns_response(pkt_bad_txid, 0x4142, "unit.clientmon.invalid", "A")["error"] == "txid_mismatch"
    pkt_bad_q = _pack_dns_packet_custom(0x4142, 0x8180, "other.clientmon.invalid", 1, [])
    assert ecp.parse_dns_response(pkt_bad_q, 0x4142, "unit.clientmon.invalid", "A")["error"] == "question_mismatch"
    pkt_tc = _pack_dns_packet_custom(0x4142, 0x8380, "unit.clientmon.invalid", 1, [(qname_wire, 1, 60, socket.inet_pton(socket.AF_INET, "192.0.2.201"))])
    assert ecp.parse_dns_response(pkt_tc, 0x4142, "unit.clientmon.invalid", "A")["error"] == "truncated_response"

    # 5. Compressed pointer loop defense
    malformed_ptr = struct.pack(">6H", 0x4142, 0x8180, 1, 0, 0, 0) + b"\xc0\x0c\x00\x01\x00\x01"
    res_ptr = ecp.parse_dns_response(malformed_ptr, 0x4142, "unit.clientmon.invalid", "A")
    assert not res_ptr["ok"] and "malformed_question" in res_ptr["error"], res_ptr

    # 6. IPv6 AAAA normalization + chunked 1-byte TCP framing over real loopback TCP
    _, qwire_v6 = ecp.build_dns_query("v6unit.clientmon.invalid", "AAAA", txid=0x5152)
    ans_v6 = _pack_dns_packet_custom(
        0x5152,
        0x8180,
        "v6unit.clientmon.invalid",
        28,
        [(ecp._encode_qname("v6unit.clientmon.invalid"), 28, 30, socket.inet_pton(socket.AF_INET6, "2001:0db8::200"))],
    )
    frame_v6 = struct.pack(">H", len(ans_v6)) + ans_v6

    class OneByteTcpSrv(socketserver.TCPServer):
        allow_reuse_address = True

    class OneByteHandler(socketserver.BaseRequestHandler):
        def handle(self) -> None:
            hdr = ecp._recv_exact(self.request, 2)
            qlen = struct.unpack(">H", hdr)[0]
            _ = ecp._recv_exact(self.request, qlen)
            for idx in range(len(frame_v6)):
                self.request.sendall(frame_v6[idx : idx + 1])

    srv_tcp = OneByteTcpSrv(("127.0.0.1", 0), OneByteHandler)
    t_tcp = threading.Thread(target=srv_tcp.serve_forever, daemon=True)
    t_tcp.start()
    try:
        raw_tcp, err_tcp, _ = ecp.send_dns_tcp("127.0.0.1", srv_tcp.server_address[1], "ipv4", qwire_v6, timeout_s=2.0)
        assert err_tcp == "" and raw_tcp == ans_v6, (err_tcp, raw_tcp)
        parsed_v6 = ecp.parse_dns_response(raw_tcp, 0x5152, "v6unit.clientmon.invalid", "AAAA")
        assert parsed_v6["ok"] and parsed_v6["addresses"] == ["2001:db8::200"], parsed_v6
    finally:
        srv_tcp.shutdown()
        srv_tcp.server_close()

    # 7. Standalone HTTP 200 without receiver witness MUST return fail (missing_receiver_witness)
    class BareHttpHandler(http.server.BaseHTTPRequestHandler):
        def do_GET(self) -> None:
            body = json.dumps({"peer": "198.18.0.1"}).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, *args) -> None:
            pass

    http_srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), BareHttpHandler)
    t_http = threading.Thread(target=http_srv.serve_forever, daemon=True)
    t_http.start()
    try:
        no_wit = ecp.probe_data_case(
            ecp.DataProbeConfig(
                case_id="unit-no-witness",
                client_role="ordinary",
                af="ipv4",
                upstream_state="healthy",
                predeclared_policy="carry_via_zoro",
                target_ip="127.0.0.1",
                target_port=http_srv.server_address[1],
                token="no-wit-tok",
                expected_data_exit="198.18.0.1",
                http_arrivals_path=None,
                router_local_health="ok",
            )
        )
        assert no_wit["result"] == "fail" and no_wit["reason"] == "missing_receiver_witness", no_wit
        assert no_wit["actual_data_exit"] == "unverified", no_wit
    finally:
        http_srv.shutdown()
        http_srv.server_close()

    # 8. Extended parser error paths + HTTP/1.1 keep-alive & non-HTTP banner rejection
    assert ecp.parse_dns_response(b"\x00\x01\x81", 1, "unit.clientmon.invalid", "A")["error"] == "short_header"
    bad_qd = struct.pack(">6H", 0x4142, 0x8180, 0, 0, 0, 0) + qname_wire + struct.pack(">HH", 1, 1)
    assert ecp.parse_dns_response(bad_qd, 0x4142, "unit.clientmon.invalid", "A")["error"] == "invalid_header_counts"
    pkt_bad_cname = _pack_dns_packet_custom(0x4142, 0x8180, "unit.clientmon.invalid", 1, [(qname_wire, 5, 60, alias_wire + b"\x00")])
    assert ecp.parse_dns_response(pkt_bad_cname, 0x4142, "unit.clientmon.invalid", "A")["error"] == "cname_trailing_data"
    pkt_bad_rdlen = _pack_dns_packet_custom(0x4142, 0x8180, "unit.clientmon.invalid", 1, [(qname_wire, 1, 60, b"\x01\x02")])
    assert ecp.parse_dns_response(pkt_bad_rdlen, 0x4142, "unit.clientmon.invalid", "A")["error"] == "invalid_addr_rdlength"

    class KeepAliveAndBannerSrv(socketserver.ThreadingTCPServer):
        allow_reuse_address = True
        daemon_threads = True

    srv_mode = {"kind": "keepalive"}
    ka_stop = threading.Event()

    class KeepAliveHandler(socketserver.BaseRequestHandler):
        def handle(self) -> None:
            _ = self.request.recv(4096)
            if srv_mode["kind"] == "keepalive":
                body = json.dumps({"peer": "198.18.0.1"}).encode("utf-8")
                hdr = f"HTTP/1.1 200 OK\r\nContent-Length: {len(body)}\r\nConnection: keep-alive\r\n\r\n".encode("ascii")
                self.request.sendall(hdr + body)
                ka_stop.wait(1.2)
            else:
                self.request.sendall(b"220 200 not-http\r\n\r\nhello")

    ka_srv = KeepAliveAndBannerSrv(("127.0.0.1", 0), KeepAliveHandler)
    threading.Thread(target=ka_srv.serve_forever, daemon=True).start()
    try:
        ka_obs = ecp.send_http_request("127.0.0.1", ka_srv.server_address[1], "ipv4", "ka-tok", timeout_s=0.6)
        assert ka_obs["ok"] and ka_obs["http_status"] == 200 and ka_obs["elapsed_ms"] < 400.0, ka_obs
        srv_mode["kind"] = "banner"
        bn_obs = ecp.send_http_request("127.0.0.1", ka_srv.server_address[1], "ipv4", "bn-tok", timeout_s=0.6)
        assert not bn_obs["ok"] and bn_obs["error"] == "invalid_status_line", bn_obs
    finally:
        ka_stop.set()
        ka_srv.shutdown()
        ka_srv.server_close()

    # 9. Witness honesty edge cases + CLI subcommands (dns & data)
    with tempfile.TemporaryDirectory(prefix="cm-unit-") as utd:
        utmp = Path(utd)
        bad_tok = False
        try:
            ecp.send_http_request("127.0.0.1", 1, "ipv4", "bad token\r\n")
        except ValueError:
            bad_tok = True
        assert bad_tok, "whitespace/CRLF HTTP probe token must raise ValueError"

        # Nonexistent and non-regular-file (directory) witnesses must NEVER report witness_checked=True
        missing_wit = utmp / "does-not-exist.jsonl"
        miss_res = ecp.probe_dns_case(ecp.DnsProbeConfig("u-miss", "ordinary", "ipv4", "udp", "cold", "healthy", "fail_closed", "127.0.0.1", 1, "m.invalid", "A", None, "none", "udp", missing_wit, timeout_s=0.05))
        assert miss_res["result"] == "fail" and miss_res["reason"] == "missing_receiver_witness" and miss_res["actual_resolver_exit"] == "unverified" and not miss_res["receiver_evidence"]["witness_checked"], miss_res
        dir_wit = ecp.probe_data_case(ecp.DataProbeConfig("u-dir", "ordinary", "ipv4", "healthy", "fail_closed", "127.0.0.1", 1, "u-dir-tok", "none", utmp, timeout_s=0.05))
        assert dir_wit["result"] == "fail" and dir_wit["reason"] == "unreadable_receiver_witness" and not dir_wit["receiver_evidence"]["witness_checked"], dir_wit

        # Live DNS & HTTP servers for remaining branches + CLI smoke tests
        dns_log_u = utmp / "dns.jsonl"
        dns_log_u.write_text("", encoding="utf-8")
        http_log_u = utmp / "http.jsonl"
        http_log_u.write_text("", encoding="utf-8")
        dns_behavior = {"log_mode": "ok"}

        class UnitDnsHandler(socketserver.BaseRequestHandler):
            def handle(self) -> None:
                req, sk = self.request
                tx = struct.unpack(">H", req[:2])[0]
                qn, off = ecp._read_dns_name(req, 12)
                qw = req[12 : off + 4]
                lm = dns_behavior["log_mode"]
                if lm == "ok":
                    with dns_log_u.open("a", encoding="utf-8") as fh:
                        fh.write(json.dumps({"qname": qn, "qtype": "A", "peer": "198.18.0.1", "transport": "udp"}) + "\n")
                elif lm == "wrong_tx":
                    with dns_log_u.open("a", encoding="utf-8") as fh:
                        fh.write(json.dumps({"qname": qn, "qtype": "A", "peer": "198.18.0.1", "transport": "tcp"}) + "\n")
                elif lm == "corrupt_peer":
                    with dns_log_u.open("a", encoding="utf-8") as fh:
                        fh.write(json.dumps({"qname": qn, "qtype": "A", "peer": "not-an-ip", "transport": "udp"}) + "\n")
                elif lm == "missing_peer":
                    with dns_log_u.open("a", encoding="utf-8") as fh:
                        fh.write(json.dumps({"qname": qn, "qtype": "A", "transport": "udp"}) + "\n")
                elif lm == "missing_tx":
                    with dns_log_u.open("a", encoding="utf-8") as fh:
                        fh.write(json.dumps({"qname": qn, "qtype": "A", "peer": "198.18.0.1"}) + "\n")
                elif lm == "invalid_tx":
                    with dns_log_u.open("a", encoding="utf-8") as fh:
                        fh.write(json.dumps({"qname": qn, "qtype": "A", "peer": "198.18.0.1", "transport": "doh"}) + "\n")
                ans = b"\xc0\x0c" + struct.pack(">HHIH", 1, 1, 60, 4) + socket.inet_pton(socket.AF_INET, ANSWER_V4)
                sk.sendto(struct.pack(">6H", tx, 0x8180, 1, 1, 0, 0) + qw + ans, self.client_address)

        class UnitHttpHandler(http.server.BaseHTTPRequestHandler):
            def do_GET(self) -> None:
                tok = self.path.lstrip("/")
                if tok.startswith("corrupt-peer"):
                    with http_log_u.open("a", encoding="utf-8") as fh:
                        fh.write(json.dumps({"token": tok, "peer": "not-an-ip"}) + "\n")
                elif tok.startswith("miss-peer"):
                    with http_log_u.open("a", encoding="utf-8") as fh:
                        fh.write(json.dumps({"token": tok}) + "\n")
                elif not tok.startswith("no-log"):
                    with http_log_u.open("a", encoding="utf-8") as fh:
                        fh.write(json.dumps({"token": tok, "peer": "198.18.0.1"}) + "\n")
                body = json.dumps({"peer": "198.18.0.1"}).encode("utf-8")
                self.send_response(200)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def log_message(self, *args) -> None:
                pass

        ud_srv = socketserver.UDPServer(("127.0.0.1", 0), UnitDnsHandler)
        uh_srv = http.server.ThreadingHTTPServer(("127.0.0.1", 0), UnitHttpHandler)
        threading.Thread(target=ud_srv.serve_forever, daemon=True).start()
        threading.Thread(target=uh_srv.serve_forever, daemon=True).start()
        try:
            dport = ud_srv.server_address[1]
            hport = uh_srv.server_address[1]
            assert ecp.probe_dns_case(ecp.DnsProbeConfig("u-blk-ans", "ordinary", "ipv4", "udp", "cold", "healthy", "reject_non_cn_ipv6", "127.0.0.1", dport, "blkans.clientmon.invalid", "A", "203.0.113.99", "none", "udp", dns_log_u))["reason"] == "unexpected_dns_success_on_blocked_policy"
            assert ecp.probe_dns_case(ecp.DnsProbeConfig("u-bad-ans", "ordinary", "ipv4", "udp", "cold", "healthy", "carry_via_zoro", "127.0.0.1", dport, "badans.clientmon.invalid", "A", "203.0.113.99", "198.18.0.1", "udp", dns_log_u))["reason"].startswith("client_dns_failed:answer_mismatch")
            assert ecp.probe_dns_case(ecp.DnsProbeConfig("u-warm-up", "ordinary", "ipv4", "udp", "warm", "healthy", "carry_cached", "127.0.0.1", dport, "warmhit.clientmon.invalid", "A", ANSWER_V4, "router-cache", "udp", dns_log_u, require_live_upstream=False))["reason"] == "expected_warm_cache_hit_but_hit_upstream"
            dns_behavior["log_mode"] = "none"
            assert ecp.probe_dns_case(ecp.DnsProbeConfig("u-zero-dns", "ordinary", "ipv4", "udp", "cold", "healthy", "carry_via_zoro", "127.0.0.1", dport, "zerodns.clientmon.invalid", "A", ANSWER_V4, "198.18.0.1", "udp", dns_log_u))["reason"] == "cold_query_missing_upstream_arrival"
            assert ecp.probe_dns_case(ecp.DnsProbeConfig("u-warm-badexit", "ordinary", "ipv4", "udp", "warm", "healthy", "carry_cached", "127.0.0.1", dport, "warmbad.clientmon.invalid", "A", ANSWER_V4, "198.18.0.1", "udp", dns_log_u, require_live_upstream=False))["reason"] == "wrong_resolver_exit"
            dns_behavior["log_mode"] = "wrong_tx"
            assert ecp.probe_dns_case(ecp.DnsProbeConfig("u-tx", "ordinary", "ipv4", "udp", "cold", "healthy", "carry_via_zoro", "127.0.0.1", dport, "tx.clientmon.invalid", "A", ANSWER_V4, "198.18.0.1", "udp", dns_log_u))["reason"] == "wrong_upstream_transport"
            dns_behavior["log_mode"] = "corrupt_peer"
            assert ecp.probe_dns_case(ecp.DnsProbeConfig("u-cpeer", "ordinary", "ipv4", "udp", "cold", "healthy", "carry_via_zoro", "127.0.0.1", dport, "cp.clientmon.invalid", "A", ANSWER_V4, None, "udp", dns_log_u))["reason"] == "missing_or_invalid_witness_peer"
            dns_behavior["log_mode"] = "missing_peer"
            assert ecp.probe_dns_case(ecp.DnsProbeConfig("u-mpeer", "ordinary", "ipv4", "udp", "cold", "healthy", "carry_via_zoro", "127.0.0.1", dport, "mp.clientmon.invalid", "A", ANSWER_V4, None, "udp", dns_log_u))["reason"] == "missing_or_invalid_witness_peer"
            dns_behavior["log_mode"] = "missing_tx"
            mtx_res = ecp.probe_dns_case(ecp.DnsProbeConfig("u-mtx", "ordinary", "ipv4", "udp", "cold", "healthy", "carry_via_zoro", "127.0.0.1", dport, "mtx.clientmon.invalid", "A", ANSWER_V4, None, None, dns_log_u))
            assert mtx_res["result"] == "fail" and mtx_res["reason"] == "missing_or_invalid_witness_transport" and mtx_res["receiver_evidence"]["observed_transports"] == ["missing-transport"], mtx_res
            dns_behavior["log_mode"] = "invalid_tx"
            itx_res = ecp.probe_dns_case(ecp.DnsProbeConfig("u-itx", "ordinary", "ipv4", "udp", "cold", "healthy", "carry_via_zoro", "127.0.0.1", dport, "itx.clientmon.invalid", "A", ANSWER_V4, None, None, dns_log_u))
            assert itx_res["result"] == "fail" and itx_res["reason"] == "missing_or_invalid_witness_transport" and itx_res["receiver_evidence"]["observed_transports"] == ["invalid-transport:doh"], itx_res
            dns_behavior["log_mode"] = "none"
            assert ecp.probe_dns_case(ecp.DnsProbeConfig("u-unk-warm", "ordinary", "ipv4", "udp", "warm", "healthy", "bogus_policy", "127.0.0.1", dport, "unkw.clientmon.invalid", "A", ANSWER_V4, "router-cache", "udp", dns_log_u, require_live_upstream=False))["reason"] == "unknown_policy:bogus_policy"

            assert ecp.probe_data_case(ecp.DataProbeConfig("u-zero-data", "ordinary", "ipv4", "healthy", "carry_via_zoro", "127.0.0.1", hport, "no-log-zero", "198.18.0.1", http_log_u))["reason"] == "missing_receiver_arrival"
            assert ecp.probe_data_case(ecp.DataProbeConfig("u-cpeer-d", "ordinary", "ipv4", "healthy", "carry_via_zoro", "127.0.0.1", hport, "corrupt-peer-1", None, http_log_u))["reason"] == "missing_or_invalid_witness_peer"
            mpeer_d = ecp.probe_data_case(ecp.DataProbeConfig("u-mpeer-d", "ordinary", "ipv4", "healthy", "carry_via_zoro", "127.0.0.1", hport, "miss-peer-1", None, http_log_u))
            assert mpeer_d["actual_data_exit"] == "missing-peer" and mpeer_d["reason"] == "missing_or_invalid_witness_peer", mpeer_d
            blk_data = ecp.probe_data_case(ecp.DataProbeConfig("u-blk-d", "ordinary", "ipv4", "healthy", "fail_closed", "127.0.0.1", 1, "tok-blk-leak", "none", http_log_u, timeout_s=0.1, allowed_errors=["tcp_reset"]))
            assert blk_data["result"] == "pass" and blk_data["reason"] == "predeclared_fail_closed_observed", blk_data
            assert ecp.probe_data_case(ecp.DataProbeConfig("u-blk-nowit", "ordinary", "ipv4", "healthy", "fail_closed", "127.0.0.1", 1, "tok-nowit", "none", None, timeout_s=0.05))["reason"] == "missing_receiver_witness"

            # Unintended data arrival even when client gets HTTP failure must fail with unintended_data_arrival
            class LeakFailHttpHandler(socketserver.BaseRequestHandler):
                def handle(self) -> None:
                    _ = self.request.recv(4096)
                    with http_log_u.open("a", encoding="utf-8") as fh:
                        fh.write(json.dumps({"token": "tok-leak-arr", "peer": "10.77.0.40"}) + "\n")
                    self.request.sendall(b"HTTP/1.0 500 ERR\r\nContent-Length: 0\r\n\r\n")

            lk_srv = KeepAliveAndBannerSrv(("127.0.0.1", 0), LeakFailHttpHandler)
            threading.Thread(target=lk_srv.serve_forever, daemon=True).start()
            try:
                assert ecp.probe_data_case(ecp.DataProbeConfig("u-blk-arr", "ordinary", "ipv4", "healthy", "fail_closed", "127.0.0.1", lk_srv.server_address[1], "tok-leak-arr", "none", http_log_u, timeout_s=0.2))["reason"] == "unintended_data_arrival"
            finally:
                lk_srv.shutdown()
                lk_srv.server_close()

            blk_ok_data = ecp.probe_data_case(ecp.DataProbeConfig("u-blk-d200", "ordinary", "ipv4", "healthy", "fail_closed", "127.0.0.1", hport, "no-log-blk200", "none", http_log_u, timeout_s=0.2))
            assert blk_ok_data["result"] == "fail" and blk_ok_data["reason"] == "unexpected_data_success_on_blocked_policy", blk_ok_data
            bind_dns = ecp.probe_dns_case(ecp.DnsProbeConfig("u-bind-dns", "ordinary", "ipv4", "udp", "cold", "healthy", "fail_closed", "127.0.0.1", dport, "bindd.clientmon.invalid", "A", None, "none", "udp", dns_log_u, bind_ip="203.0.113.1", timeout_s=0.1, allowed_errors=None))
            assert bind_dns["result"] == "fail" and bind_dns["reason"] == "unexpected_block_error:os_error:99", bind_dns
            bind_data = ecp.probe_data_case(ecp.DataProbeConfig("u-bind-data", "ordinary", "ipv4", "healthy", "fail_closed", "127.0.0.1", hport, "no-log-bind", "none", http_log_u, bind_ip="203.0.113.1", timeout_s=0.1, allowed_errors=None))
            assert bind_data["result"] == "fail" and bind_data["reason"] == "unexpected_block_error:os_error:99", bind_data

            dns_behavior["log_mode"] = "ok"
            cli_dns = sp.run([PY_BIN, "-I", "-B", str(SCRIPTS_DIR / "easylan_client_probe.py"), "dns", "--af", "ipv4", "--transport", "udp", "--policy", "carry_via_zoro", "--server", "127.0.0.1", "--port", str(dport), "--qname", "cli.clientmon.invalid", "--qtype", "A", "--expected-answer", ANSWER_V4, "--expected-resolver-exit", "198.18.0.1", "--expected-upstream-transport", "udp", "--dns-arrivals", str(dns_log_u)], capture_output=True, text=True, timeout=10, env=BASE_ENV)
            assert cli_dns.returncode == 0 and json.loads(cli_dns.stdout)["result"] == "pass", cli_dns.stderr + cli_dns.stdout
            cli_data = sp.run([PY_BIN, "-I", "-B", str(SCRIPTS_DIR / "easylan_client_probe.py"), "data", "--af", "ipv4", "--policy", "carry_via_zoro", "--target", "127.0.0.1", "--port", str(hport), "--token", "cli-data-tok", "--expected-data-exit", "198.18.0.1", "--http-arrivals", str(http_log_u)], capture_output=True, text=True, timeout=10, env=BASE_ENV)
            assert cli_data.returncode == 0 and json.loads(cli_data.stdout)["result"] == "pass", cli_data.stderr + cli_data.stdout
            cli_blk_mismatch = sp.run([PY_BIN, "-I", "-B", str(SCRIPTS_DIR / "easylan_client_probe.py"), "data", "--af", "ipv4", "--policy", "fail_closed", "--target", "127.0.0.1", "--port", "1", "--token", "cli-blk-err", "--expected-data-exit", "none", "--http-arrivals", str(http_log_u), "--allowed-error", "timeout"], capture_output=True, text=True, timeout=10, env=BASE_ENV)
            assert cli_blk_mismatch.returncode == 1 and json.loads(cli_blk_mismatch.stdout)["reason"] == "unexpected_block_error:tcp_reset", cli_blk_mismatch.stderr + cli_blk_mismatch.stdout
        finally:
            ud_srv.shutdown()
            ud_srv.server_close()
            uh_srv.shutdown()
            uh_srv.server_close()

    return {"wire_tests": "passed", "checks": 9}


INJECTION_PROBE_RUNNER = r'''
import http.server, json, socket, socketserver, struct, sys, tempfile, threading
from pathlib import Path
probe_dir = Path(sys.argv[1])
sys.path.insert(0, str(probe_dir))
import easylan_client_probe as mod

def test_cm1():
    # Wrong exit peer in witness must FAIL
    with tempfile.TemporaryDirectory() as td:
        arr = Path(td) / "http.jsonl"
        arr.write_text("")
        class H(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                with arr.open("a", encoding="utf-8") as fh:
                    fh.write(json.dumps({"token": "tok1", "peer": "10.77.0.40"}) + "\n")
                b = json.dumps({"peer": "198.18.0.1"}).encode()
                self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
            def log_message(self, *a): pass
        s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
        threading.Thread(target=s.serve_forever, daemon=True).start()
        try:
            r = mod.probe_data_case(mod.DataProbeConfig("cm1", "ordinary", "ipv4", "healthy", "carry_via_zoro", "127.0.0.1", s.server_address[1], "tok1", "198.18.0.1", arr))
            assert r["result"] == "fail" and r["reason"] == "wrong_data_exit", r
        finally:
            s.shutdown(); s.server_close()

def test_cm2_and_cm3_and_cm4():
    with tempfile.TemporaryDirectory() as td:
        arr = Path(td) / "dns.jsonl"
        arr.write_text("")
        qname = "cm2.clientmon.invalid"
        class D(socketserver.BaseRequestHandler):
            def handle(self):
                req, sk = self.request
                txid = struct.unpack(">H", req[:2])[0]
                _, off = mod._read_dns_name(req, 12)
                qw = req[12:off+4]
                with arr.open("a", encoding="utf-8") as fh:
                    fh.write(json.dumps({"qname": qname, "qtype": "A", "peer": "10.78.0.2", "transport": "udp"}) + "\n")
                ans = b"\xc0\x0c" + struct.pack(">HHIH", 1, 1, 60, 4) + socket.inet_pton(socket.AF_INET, "192.0.2.200")
                sk.sendto(struct.pack(">6H", txid, 0x8180, 1, 1, 0, 0) + qw + ans, self.client_address)
        s = socketserver.UDPServer(("127.0.0.1", 0), D)
        threading.Thread(target=s.serve_forever, daemon=True).start()
        try:
            # cm2: wrong DNS exit peer must FAIL
            r2 = mod.probe_dns_case(mod.DnsProbeConfig("cm2", "ordinary", "ipv4", "udp", "cold", "healthy", "carry_via_zoro", "127.0.0.1", s.server_address[1], qname, "A", "192.0.2.200", "198.18.0.1", "udp", arr))
            assert r2["result"] == "fail" and r2["reason"] == "wrong_resolver_exit", r2
        finally:
            s.shutdown(); s.server_close()

        # cm3: warm cache with require_live_upstream=True must FAIL
        arr_w = Path(td) / "dns_warm.jsonl"
        arr_w.write_text("")
        class DW(socketserver.BaseRequestHandler):
            def handle(self):
                req, sk = self.request
                txid = struct.unpack(">H", req[:2])[0]
                _, off = mod._read_dns_name(req, 12)
                qw = req[12:off+4]
                ans = b"\xc0\x0c" + struct.pack(">HHIH", 1, 1, 60, 4) + socket.inet_pton(socket.AF_INET, "192.0.2.200")
                sk.sendto(struct.pack(">6H", txid, 0x8180, 1, 1, 0, 0) + qw + ans, self.client_address)
        sw = socketserver.UDPServer(("127.0.0.1", 0), DW)
        threading.Thread(target=sw.serve_forever, daemon=True).start()
        try:
            r3 = mod.probe_dns_case(mod.DnsProbeConfig("cm3", "ordinary", "ipv4", "udp", "warm", "unavailable", "carry_cached", "127.0.0.1", sw.server_address[1], "warm.clientmon.invalid", "A", "192.0.2.200", "router-cache", "udp", arr_w, require_live_upstream=True))
            assert r3["result"] == "fail" and r3["upstream_verified"] is False, r3
        finally:
            sw.shutdown(); sw.server_close()

        # cm4: arrival on rejected DNS must FAIL
        arr_b = Path(td) / "dns_block.jsonl"
        arr_b.write_text("")
        class DU(socketserver.BaseRequestHandler):
            def handle(self):
                _req, _sk = self.request
                with arr_b.open("a", encoding="utf-8") as fh:
                    fh.write(json.dumps({"qname": "blk.clientmon.invalid", "qtype": "A", "peer": "10.77.0.40", "transport": "udp"}) + "\n")
        su = socketserver.UDPServer(("127.0.0.1", 0), DU)
        threading.Thread(target=su.serve_forever, daemon=True).start()
        try:
            r4 = mod.probe_dns_case(mod.DnsProbeConfig("cm4", "ordinary", "ipv4", "udp", "cold", "healthy", "reject_direct_external_dns_ipv4", "127.0.0.1", su.server_address[1], "blk.clientmon.invalid", "A", None, "none", "udp", arr_b, timeout_s=0.1))
            assert r4["result"] == "fail" and r4["reason"] == "unintended_dns_arrival", r4
        finally:
            su.shutdown(); su.server_close()

def test_cm5():
    # TCP DNS must use SOCK_STREAM
    ans = struct.pack(">6H", 0x1111, 0x8180, 1, 1, 0, 0) + mod._encode_qname("t5.clientmon.invalid") + struct.pack(">HH", 1, 1) + b"\xc0\x0c" + struct.pack(">HHIH", 1, 1, 60, 4) + socket.inet_pton(socket.AF_INET, "192.0.2.200")
    frame = struct.pack(">H", len(ans)) + ans
    class T(socketserver.BaseRequestHandler):
        def handle(self):
            h = mod._recv_exact(self.request, 2); n = struct.unpack(">H", h)[0]; _ = mod._recv_exact(self.request, n); self.request.sendall(frame)
    st = socketserver.TCPServer(("127.0.0.1", 0), T)
    threading.Thread(target=st.serve_forever, daemon=True).start()
    try:
        _, q = mod.build_dns_query("t5.clientmon.invalid", "A", txid=0x1111)
        resp, err, _ = mod.send_dns_tcp("127.0.0.1", st.server_address[1], "ipv4", q, timeout_s=1.0)
        assert err == "" and resp == ans, (err, resp)
    finally:
        st.shutdown(); st.server_close()

def test_cm6():
    rw = mod._encode_qname("other.clientmon.invalid")
    pkt = struct.pack(">6H", 0x2222, 0x8180, 1, 1, 0, 0) + mod._encode_qname("cm6.clientmon.invalid") + struct.pack(">HH", 1, 1) + rw + struct.pack(">HHIH", 1, 1, 60, 4) + socket.inet_pton(socket.AF_INET, "192.0.2.200")
    r6 = mod.parse_dns_response(pkt, 0x2222, "cm6.clientmon.invalid", "A")
    assert not r6["ok"], r6

def test_cm7():
    with tempfile.TemporaryDirectory() as td:
        class H(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                b = json.dumps({"peer": "198.18.0.1"}).encode()
                self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
            def log_message(self, *a): pass
        s = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H)
        threading.Thread(target=s.serve_forever, daemon=True).start()
        try:
            r7 = mod.probe_data_case(mod.DataProbeConfig("cm7", "ordinary", "ipv4", "healthy", "carry_via_zoro", "127.0.0.1", s.server_address[1], "tok7", "198.18.0.1", None))
            assert r7["result"] == "fail" and r7["reason"] == "missing_receiver_witness", r7
            r7b = mod.probe_data_case(mod.DataProbeConfig("cm7b", "ordinary", "ipv4", "healthy", "carry_via_zoro", "127.0.0.1", s.server_address[1], "tok7b", None, None))
            assert r7b["result"] == "fail" and r7b["reason"] == "missing_receiver_witness", r7b
        finally:
            s.shutdown(); s.server_close()

def test_cm8_to_cm17():
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        arr_d = tmp / "dns_ext.jsonl"
        arr_d.write_text("")
        state = {"log_dns": False, "transport": "udp", "ans": "192.0.2.200", "omit_transport": False}
        class D2(socketserver.BaseRequestHandler):
            def handle(self):
                req, sk = self.request
                txid = struct.unpack(">H", req[:2])[0]
                qn, off = mod._read_dns_name(req, 12)
                qw = req[12:off+4]
                if state["log_dns"]:
                    row = {"qname": qn, "qtype": "A", "peer": "198.18.0.1"}
                    if not state["omit_transport"]:
                        row["transport"] = state["transport"]
                    with arr_d.open("a", encoding="utf-8") as fh:
                        fh.write(json.dumps(row) + "\n")
                ans = b"\xc0\x0c" + struct.pack(">HHIH", 1, 1, 60, 4) + socket.inet_pton(socket.AF_INET, state["ans"])
                sk.sendto(struct.pack(">6H", txid, 0x8180, 1, 1, 0, 0) + qw + ans, self.client_address)
        sd = socketserver.UDPServer(("127.0.0.1", 0), D2)
        threading.Thread(target=sd.serve_forever, daemon=True).start()
        try:
            # cm8: DNS carry without witness path MUST FAIL even with expected_resolver_exit=None
            r8 = mod.probe_dns_case(mod.DnsProbeConfig("cm8", "ordinary", "ipv4", "udp", "cold", "healthy", "carry_via_zoro", "127.0.0.1", sd.server_address[1], "cm8.clientmon.invalid", "A", "192.0.2.200", None, "udp", None))
            assert r8["result"] == "fail" and r8["reason"] == "missing_receiver_witness", r8

            # cm9: DNS carry with witness present and 0 arrivals MUST FAIL
            r9 = mod.probe_dns_case(mod.DnsProbeConfig("cm9", "ordinary", "ipv4", "udp", "cold", "healthy", "carry_via_zoro", "127.0.0.1", sd.server_address[1], "cm9.clientmon.invalid", "A", "192.0.2.200", "198.18.0.1", "udp", arr_d))
            assert r9["result"] == "fail" and r9["reason"] == "cold_query_missing_upstream_arrival", r9

            # cm11: DNS transport mismatch MUST FAIL
            state["log_dns"] = True
            state["transport"] = "tcp"
            r11 = mod.probe_dns_case(mod.DnsProbeConfig("cm11", "ordinary", "ipv4", "udp", "cold", "healthy", "carry_via_zoro", "127.0.0.1", sd.server_address[1], "cm11.clientmon.invalid", "A", "192.0.2.200", "198.18.0.1", "udp", arr_d))
            assert r11["result"] == "fail" and r11["reason"] == "wrong_upstream_transport", r11

            # cm12: DNS expected_answer mismatch MUST FAIL
            state["transport"] = "udp"
            state["ans"] = "198.51.100.77"
            r12 = mod.probe_dns_case(mod.DnsProbeConfig("cm12", "ordinary", "ipv4", "udp", "cold", "healthy", "carry_via_zoro", "127.0.0.1", sd.server_address[1], "cm12.clientmon.invalid", "A", "192.0.2.200", "198.18.0.1", "udp", arr_d))
            assert r12["result"] == "fail" and r12["reason"].startswith("client_dns_failed:answer_mismatch"), r12

            # cm13: missing witness transport with expected_upstream_transport=None MUST FAIL
            state["ans"] = "192.0.2.200"
            state["omit_transport"] = True
            r13 = mod.probe_dns_case(mod.DnsProbeConfig("cm13", "ordinary", "ipv4", "udp", "cold", "healthy", "carry_via_zoro", "127.0.0.1", sd.server_address[1], "cm13.clientmon.invalid", "A", "192.0.2.200", None, None, arr_d))
            assert r13["result"] == "fail" and r13["reason"] == "missing_or_invalid_witness_transport", r13

            # cm14: unknown policy with cache_mode='warm' MUST fail as unknown_policy
            state["omit_transport"] = False
            state["log_dns"] = False
            r14 = mod.probe_dns_case(mod.DnsProbeConfig("cm14", "ordinary", "ipv4", "udp", "warm", "healthy", "bogus_policy", "127.0.0.1", sd.server_address[1], "cm14.clientmon.invalid", "A", "192.0.2.200", "router-cache", "udp", arr_d, require_live_upstream=False))
            assert r14["result"] == "fail" and r14["reason"] == "unknown_policy:bogus_policy", r14

            # cm15: INTERNAL_SOCKET_ERRORS on DNS POLICY_BLOCK MUST fail even when allowed_errors=None
            r15 = mod.probe_dns_case(mod.DnsProbeConfig("cm15", "ordinary", "ipv4", "udp", "cold", "healthy", "fail_closed", "127.0.0.1", sd.server_address[1], "cm15.clientmon.invalid", "A", None, "none", "udp", arr_d, timeout_s=0.1, bind_ip="203.0.113.1", allowed_errors=None))
            assert r15["result"] == "fail" and r15["reason"] == "unexpected_block_error:os_error:99", r15
        finally:
            sd.shutdown(); sd.server_close()

        arr_h = tmp / "http_ext.jsonl"
        arr_h.write_text("")
        class H2(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                b = json.dumps({"peer": "198.18.0.1"}).encode()
                self.send_response(200); self.send_header("Content-Length", str(len(b))); self.end_headers(); self.wfile.write(b)
            def log_message(self, *a): pass
        sh = http.server.ThreadingHTTPServer(("127.0.0.1", 0), H2)
        threading.Thread(target=sh.serve_forever, daemon=True).start()
        try:
            # cm10: HTTP data with witness present and 0 arrivals MUST FAIL even with expected_data_exit=None
            r10 = mod.probe_data_case(mod.DataProbeConfig("cm10", "ordinary", "ipv4", "healthy", "carry_via_zoro", "127.0.0.1", sh.server_address[1], "cm10-tok", None, arr_h))
            assert r10["result"] == "fail" and r10["reason"] == "missing_receiver_arrival", r10

            # cm16: INTERNAL_SOCKET_ERRORS on Data POLICY_BLOCK MUST fail even when allowed_errors=None
            r16 = mod.probe_data_case(mod.DataProbeConfig("cm16", "ordinary", "ipv4", "healthy", "fail_closed", "127.0.0.1", sh.server_address[1], "cm16-tok", "none", arr_h, timeout_s=0.1, bind_ip="203.0.113.1", allowed_errors=None))
            assert r16["result"] == "fail" and r16["reason"] == "unexpected_block_error:os_error:99", r16

            # cm17: HTTP 200 on Data POLICY_BLOCK MUST fail as unexpected_data_success_on_blocked_policy
            r17 = mod.probe_data_case(mod.DataProbeConfig("cm17", "ordinary", "ipv4", "healthy", "fail_closed", "127.0.0.1", sh.server_address[1], "cm17-tok", "none", arr_h, timeout_s=0.2, allowed_errors=None))
            assert r17["result"] == "fail" and r17["reason"] == "unexpected_data_success_on_blocked_policy", r17
        finally:
            sh.shutdown(); sh.server_close()

test_cm1()
test_cm2_and_cm3_and_cm4()
test_cm5()
test_cm6()
test_cm7()
test_cm8_to_cm17()
assert not hasattr(mod, "POLICY_CARRY"), "ambiguous POLICY_CARRY alias must remain absent"
assert mod.DNS_POLICY_CARRY - mod.DATA_POLICY_CARRY == {"carry_cached"}
print("PROBE_CONTRACT_OK")
'''


def run_bug_injections() -> dict:
    """Inject 17 real source-line mutations into disposable copies of easylan_client_probe.py."""
    orig_src = (SCRIPTS_DIR / "easylan_client_probe.py").read_text(encoding="utf-8")
    seams = [
        (
            "cm1_skip_data_exit_peer_check",
            "        elif norm_expected_exit is not None and (actual_data_exit != norm_expected_exit or any(p != norm_expected_exit for p in observed_peers)):",
            "        elif False:  # INJECTED",
        ),
        (
            "cm2_skip_dns_exit_peer_check",
            "        elif norm_expected_exit is not None and (actual_resolver_exit != norm_expected_exit or any(p != norm_expected_exit for p in observed_peers)):",
            "        elif False:  # INJECTED",
        ),
        (
            "cm3_treat_warm_cache_as_live_upstream",
            "        elif cfg.require_live_upstream:\n            result, reason = \"fail\", \"warm_cache_only_upstream_unverified\"",
            "        elif False:\n            upstream_verified = True; result, reason = \"pass\", \"warm_hijacked\"",
        ),
        (
            "cm4_skip_zero_arrival_check_on_block",
            "        elif delta > 0:\n            result, reason = \"fail\", \"unintended_dns_arrival\"",
            "        elif False:\n            result, reason = \"fail\", \"unintended_dns_arrival\"",
        ),
        (
            "cm5_tcp_dns_uses_udp_socket",
            "    sock = socket.socket(family, socket.SOCK_STREAM)\n    try:\n        sock.settimeout(timeout_s)\n        if bind_ip:\n            sock.bind((normalize_ip(bind_ip), 0))\n        sock.connect((normalize_ip(server_ip), port))\n        frame = struct.pack(\">H\", len(payload)) + payload",
            "    sock = socket.socket(family, socket.SOCK_DGRAM)  # INJECTED\n    try:\n        sock.settimeout(timeout_s)\n        if bind_ip:\n            sock.bind((normalize_ip(bind_ip), 0))\n        sock.connect((normalize_ip(server_ip), port))\n        frame = struct.pack(\">H\", len(payload)) + payload",
        ),
        (
            "cm6_skip_dns_owner_chain_check",
            "        if owner not in valid_owners or rtype != expected_code:",
            "        if rtype != expected_code:  # INJECTED",
        ),
        (
            "cm7_ignore_missing_witness_on_carry",
            "        if not witness_checked:\n            result, reason = \"fail\", witness_err\n        elif not client_obs[\"ok\"]:",
            "        if False:  # INJECTED\n            result, reason = \"fail\", witness_err\n        elif not client_obs[\"ok\"]:",
        ),
        (
            "cm8_skip_dns_missing_witness_check",
            "    elif cfg.predeclared_policy in DNS_POLICY_CARRY:\n        if not witness_checked:\n            result, reason = \"fail\", witness_err\n        elif not answer_ok:\n            result, reason = \"fail\", f\"client_dns_failed:{client_err}\"",
            "    elif cfg.predeclared_policy in DNS_POLICY_CARRY:\n        if False:  # INJECTED\n            result, reason = \"fail\", witness_err\n        elif not answer_ok:\n            result, reason = \"fail\", f\"client_dns_failed:{client_err}\"",
        ),
        (
            "cm9_skip_dns_zero_arrival_check",
            "        elif witness_checked and delta < 1:\n            result, reason = \"fail\", \"cold_query_missing_upstream_arrival\"",
            "        elif False:\n            result, reason = \"fail\", \"cold_query_missing_upstream_arrival\"",
        ),
        (
            "cm10_skip_data_zero_arrival_check",
            "        elif witness_checked and len(rows) < 1:\n            result, reason = \"fail\", \"missing_receiver_arrival\"",
            "        elif False:\n            result, reason = \"fail\", \"missing_receiver_arrival\"",
        ),
        (
            "cm11_skip_upstream_transport_check",
            "        elif cfg.expected_upstream_transport and (not observed_transports or any(t != cfg.expected_upstream_transport.lower() for t in observed_transports)):",
            "        elif False:  # INJECTED",
        ),
        (
            "cm12_skip_answer_match_check",
            "    if dns_answered_ok and cfg.expected_answer is not None:",
            "    if False and cfg.expected_answer is not None:  # INJECTED",
        ),
        (
            "cm13_skip_witness_transport_validity",
            "        elif not transports_valid:\n            result, reason = \"fail\", \"missing_or_invalid_witness_transport\"",
            "        elif False:  # INJECTED\n            result, reason = \"fail\", \"missing_or_invalid_witness_transport\"",
        ),
        (
            "cm14_warm_cache_accepts_unknown_policy",
            "    elif cfg.predeclared_policy == \"carry_cached\" or (cfg.predeclared_policy in DNS_POLICY_CARRY and cfg.cache_mode == \"warm\"):",
            "    elif cfg.predeclared_policy == \"carry_cached\" or cfg.cache_mode == \"warm\":  # INJECTED",
        ),
        (
            "cm15_skip_dns_internal_socket_error",
            "        elif client_err in INTERNAL_SOCKET_ERRORS or (cfg.allowed_errors is not None and client_err not in cfg.allowed_errors):",
            "        elif cfg.allowed_errors is not None and client_err not in cfg.allowed_errors:  # INJECTED",
        ),
        (
            "cm16_skip_data_internal_socket_error",
            "        elif client_obs[\"error\"] in INTERNAL_SOCKET_ERRORS or (cfg.allowed_errors is not None and client_obs[\"error\"] not in cfg.allowed_errors):",
            "        elif cfg.allowed_errors is not None and client_obs[\"error\"] not in cfg.allowed_errors:  # INJECTED",
        ),
        (
            "cm17_skip_blocked_data_http_ok_check",
            "        if client_obs[\"ok\"]:\n            result, reason = \"fail\", \"unexpected_data_success_on_blocked_policy\"",
            "        if False:  # INJECTED\n            result, reason = \"fail\", \"unexpected_data_success_on_blocked_policy\"",
        ),
    ]

    with tempfile.TemporaryDirectory(prefix="cm-inject-") as td:
        tmp = Path(td)
        base_dir = tmp / "clean"
        base_dir.mkdir()
        (base_dir / "easylan_client_probe.py").write_text(orig_src, encoding="utf-8")
        runner = tmp / "runner.py"
        runner.write_text(INJECTION_PROBE_RUNNER, encoding="utf-8")
        clean_run = sp.run([PY_BIN, "-B", str(runner), str(base_dir)], capture_output=True, text=True, timeout=15)
        assert clean_run.returncode == 0 and "PROBE_CONTRACT_OK" in clean_run.stdout, clean_run.stderr

        results = []
        for name, target, repl in seams:
            assert orig_src.count(target) == 1, f"seam count != 1 for {name}"
            mdir = tmp / name
            mdir.mkdir()
            (mdir / "easylan_client_probe.py").write_text(orig_src.replace(target, repl, 1), encoding="utf-8")
            p = sp.run([PY_BIN, "-B", str(runner), str(mdir)], capture_output=True, text=True, timeout=15)
            killed = p.returncode != 0
            assert killed, f"mutant survived: {name}"
            results.append({"seam": name, "killed": killed, "rc": p.returncode, "tail": (p.stderr or p.stdout).strip().splitlines()[-1]})

    return {"all_killed": all(r["killed"] for r in results), "count": len(results), "seams": results}


# ---------------------------------------------------------------------------
# Multi-Namespace Bwrap Inner Lab Runner
# ---------------------------------------------------------------------------

def _check_bwrap_fence(host_ns: dict[str, Any]) -> None:
    for k in ("net", "pid", "mnt"):
        old = host_ns[k]
        cur = os.readlink(f"/proc/self/ns/{k}")
        assert cur != old, f"namespace {k} not isolated"
    host_home = str(host_ns.get("host_home", ""))
    assert host_home, "missing host_home in host_ns"
    home_path = Path(host_home)
    if home_path.exists():
        assert host_home in ("/root", "/tmp", "/var") or any(
            host_home.startswith(prefix + "/") for prefix in ("/tmp", "/var")
        ), f"{host_home} leaked into bwrap"
        host_stat = host_ns.get("host_home_stat")
        cur_stat = os.stat(home_path)
        assert host_stat is None or [cur_stat.st_dev, cur_stat.st_ino] != list(host_stat), (
            f"{host_home} bind-mounted from host into bwrap"
        )
        if host_home == "/root":
            assert not any(home_path.iterdir()), f"host /root leaked into bwrap: {list(home_path.iterdir())}"


def _get_link_mac(dev: str, pid: Optional[int] = None) -> str:
    args = (IP_BIN, "-o", "link", "show", "dev", dev)
    out = cmd(*(ns(pid, *args) if pid is not None else args)).stdout
    match = re.search(r"link/ether\s+([0-9a-f:]{17})", out)
    assert match is not None, f"missing link/ether MAC for {dev}: {out}"
    return match.group(1)


def _net_setup(st: ExitStack, out_dir: Path) -> dict[str, int]:
    cmd(IP_BIN, "link", "set", "lo", "up")
    cmd(IP_BIN, "link", "add", "br-lan", "type", "bridge")
    cmd(IP_BIN, "addr", "add", f"{ROUTER_LAN_V4}/24", "dev", "br-lan")
    cmd(IP_BIN, "-6", "addr", "add", f"{ROUTER_LAN_ULA}/64", "dev", "br-lan", "nodad")
    cmd(IP_BIN, "-6", "addr", "add", f"{ROUTER_LAN_GUA}/64", "dev", "br-lan", "nodad")
    cmd(IP_BIN, "link", "set", "br-lan", "up")

    ns_pids: dict[str, int] = {}
    for name in ("zoro_up", "receiver", "ord", "byp"):
        p = open_actor(st, out_dir, f"ns-{name}", ("/usr/bin/unshare", "--net", "/usr/bin/sleep", "300"))
        assert wait_until(lambda proc=p: proc.poll() is None and os.readlink(f"/proc/{proc.pid}/ns/net") != os.readlink("/proc/self/ns/net"), 5.0)
        ns_pids[name] = p.pid
        cmd(*ns(p.pid, IP_BIN, "link", "set", "lo", "up"))

    # router <-> receiver (wan direct)
    cmd(IP_BIN, "link", "add", "wan", "type", "veth", "peer", "name", "vwan")
    cmd(IP_BIN, "link", "set", "vwan", "netns", str(ns_pids["receiver"]))
    cmd(IP_BIN, "addr", "add", f"{WAN_ROUTER_V4}/24", "dev", "wan")
    cmd(IP_BIN, "-6", "addr", "add", f"{WAN_ROUTER_V6}/64", "dev", "wan", "nodad")
    cmd(IP_BIN, "link", "set", "wan", "up")
    cmd(*ns(ns_pids["receiver"], IP_BIN, "addr", "add", f"{WAN_RECV_V4}/24", "dev", "vwan"))
    cmd(*ns(ns_pids["receiver"], IP_BIN, "-6", "addr", "add", f"{WAN_RECV_V6}/64", "dev", "vwan", "nodad"))
    cmd(*ns(ns_pids["receiver"], IP_BIN, "link", "set", "vwan", "up"))

    # router <-> zoro_up (vless link)
    cmd(IP_BIN, "link", "add", "zlink", "type", "veth", "peer", "name", "vzlink")
    cmd(IP_BIN, "link", "set", "vzlink", "netns", str(ns_pids["zoro_up"]))
    cmd(IP_BIN, "addr", "add", f"{ZLINK_ROUTER_V4}/24", "dev", "zlink")
    cmd(IP_BIN, "link", "set", "zlink", "up")
    cmd(*ns(ns_pids["zoro_up"], IP_BIN, "addr", "add", f"{ZLINK_UP_V4}/24", "dev", "vzlink"))
    cmd(*ns(ns_pids["zoro_up"], IP_BIN, "link", "set", "vzlink", "up"))

    # zoro_up <-> receiver (Zoro egress 198.18.0.1 -> 198.18.0.2)
    cmd(*ns(ns_pids["zoro_up"], IP_BIN, "link", "add", "zeg", "type", "veth", "peer", "name", "vzrecv"))
    cmd(*ns(ns_pids["zoro_up"], IP_BIN, "link", "set", "vzrecv", "netns", str(ns_pids["receiver"])))
    cmd(*ns(ns_pids["zoro_up"], IP_BIN, "addr", "add", f"{ZORO_EXIT_V4}/24", "dev", "zeg"))
    cmd(*ns(ns_pids["zoro_up"], IP_BIN, "link", "set", "zeg", "up"))
    cmd(*ns(ns_pids["receiver"], IP_BIN, "addr", "add", f"{ZORO_RECV_V4}/24", "dev", "vzrecv"))
    cmd(*ns(ns_pids["receiver"], IP_BIN, "link", "set", "vzrecv", "up"))

    # receiver target addresses on lo + return routes
    for addr4 in (TARGET_EXT_V4, TARGET_CN_V4):
        cmd(*ns(ns_pids["receiver"], IP_BIN, "addr", "add", f"{addr4}/32", "dev", "lo"))
    for addr6 in (TARGET_EXT_V6, TARGET_CN_V6):
        cmd(*ns(ns_pids["receiver"], IP_BIN, "-6", "addr", "add", f"{addr6}/128", "dev", "lo", "nodad"))
    cmd(*ns(ns_pids["receiver"], IP_BIN, "route", "add", "10.77.0.0/24", "via", WAN_ROUTER_V4))
    cmd(*ns(ns_pids["receiver"], IP_BIN, "-6", "route", "add", "2001:db8:77::/64", "via", WAN_ROUTER_V6))
    cmd(*ns(ns_pids["zoro_up"], IP_BIN, "route", "add", "203.0.113.0/24", "via", ZORO_RECV_V4))
    wan_mac = _get_link_mac("wan")
    vwan_mac = _get_link_mac("vwan", ns_pids["receiver"])
    cmd(IP_BIN, "-6", "neigh", "replace", WAN_RECV_V6, "lladdr", vwan_mac, "dev", "wan")
    cmd(*ns(ns_pids["receiver"], IP_BIN, "-6", "neigh", "replace", WAN_ROUTER_V6, "lladdr", wan_mac, "dev", "vwan"))
    cmd(IP_BIN, "route", "add", "default", "via", WAN_RECV_V4)
    cmd(IP_BIN, "-6", "route", "add", "default", "via", WAN_RECV_V6)
    cmd(IP_BIN, "rule", "add", "from", ZLINK_ROUTER_V4, "table", "102", "pref", "900")
    cmd(IP_BIN, "route", "add", "default", "via", ZLINK_UP_V4, "dev", "zlink", "table", "102")
    cmd(*ns(ns_pids["zoro_up"], "/bin/sh", "-c", 'echo 1 > /proc/sys/net/ipv4/ip_forward && for f in /proc/sys/net/ipv4/conf/*/rp_filter; do echo 0 > "$f"; done'))
    cmd(*ns(ns_pids["receiver"], "/bin/sh", "-c", 'for f in /proc/sys/net/ipv4/conf/*/rp_filter; do echo 0 > "$f"; done'))
    cmd(
        *ns(ns_pids["zoro_up"], NFT_BIN, "-f", "-"),
        stdin=(
            "table ip zoro_nat {\n"
            "  chain postrouting {\n"
            "    type nat hook postrouting priority srcnat;\n"
            f"    oifname \"zeg\" snat to {ZORO_EXIT_V4}\n"
            "  }\n"
            "}\n"
        ),
    )

    # LAN clients: ord (.40) & byp (.31)
    clients = (
        ("ord", "port0", ORD_V4, ORD_ULA, ORD_GUA, ORD_MAC),
        ("byp", "port1", BYP_V4, BYP_ULA, BYP_GUA, BYP_MAC),
    )
    for key, edge, ip4, ula6, gua6, mac in clients:
        p = ns_pids[key]
        cmd(IP_BIN, "link", "add", edge, "type", "veth", "peer", "name", "eth0")
        cmd(IP_BIN, "link", "set", edge, "master", "br-lan")
        cmd(IP_BIN, "link", "set", edge, "up")
        cmd(IP_BIN, "link", "set", "eth0", "netns", str(p))
        cmd(*ns(p, IP_BIN, "link", "set", "eth0", "address", mac))
        cmd(*ns(p, IP_BIN, "addr", "add", f"{ip4}/24", "dev", "eth0"))
        cmd(*ns(p, IP_BIN, "-6", "addr", "add", f"{ula6}/64", "dev", "eth0", "nodad"))
        cmd(*ns(p, IP_BIN, "-6", "addr", "add", f"{gua6}/64", "dev", "eth0", "nodad"))
        cmd(*ns(p, IP_BIN, "link", "set", "eth0", "up"))
        cmd(*ns(p, IP_BIN, "route", "add", "default", "via", ROUTER_LAN_V4))
        cmd(*ns(p, IP_BIN, "-6", "route", "add", "default", "via", ROUTER_LAN_GUA))
        # Seed router br-lan neighbor entries for LAN clients (L2 NDP workaround + IPv6 bypass MAC lookup).
        cmd(IP_BIN, "-6", "neigh", "replace", gua6, "lladdr", mac, "dev", "br-lan")
        cmd(IP_BIN, "-6", "neigh", "replace", ula6, "lladdr", mac, "dev", "br-lan")

    # Bridge inherits its MAC after slave ports are attached; read final br-lan MAC afterwards.
    br_mac = _get_link_mac("br-lan")
    for key, _edge, _ip4, _ula6, _gua6, _mac in clients:
        p = ns_pids[key]
        cmd(*ns(p, IP_BIN, "-6", "neigh", "replace", ROUTER_LAN_GUA, "lladdr", br_mac, "dev", "eth0"))
        cmd(*ns(p, IP_BIN, "-6", "neigh", "replace", ROUTER_LAN_ULA, "lladdr", br_mac, "dev", "eth0"))

    # Forwarding & rp_filter settings inside private namespace
    Path("/proc/sys/net/ipv4/ip_forward").write_text("1\n", encoding="utf-8")
    Path("/proc/sys/net/ipv6/conf/all/forwarding").write_text("1\n", encoding="utf-8")
    for iface in ("all", "br-lan", "wan", "zlink", "lo"):
        for param in ("rp_filter", "src_valid_mark"):
            fp = Path(f"/proc/sys/net/ipv4/conf/{iface}/{param}")
            if fp.exists():
                fp.write_text("0\n", encoding="utf-8")
        v6f = Path(f"/proc/sys/net/ipv6/conf/{iface}/forwarding")
        if v6f.exists():
            v6f.write_text("1\n", encoding="utf-8")
    return ns_pids


_RETIRE_TPROXY_AWK = r'''
{
    line = $0
    if (sub(/\\$/, "", line)) {
        buf = buf (buf == "" ? "" : "\n") $0
        joined = joined " " line
        next
    }
    full_raw = (buf == "" ? $0 : buf "\n" $0)
    full_join = joined " " $0
    buf = ""; joined = ""
    if (full_join ~ /tproxy ip to :10800/) {
        print "        iifname \"br-lan\" meta nfproto ipv4 meta l4proto tcp reject with tcp reset comment \"surflare-retired\""
    } else {
        print full_raw
    }
}
END {
    if (buf != "") {
        if (joined ~ /tproxy ip to :10800/) {
            print "        iifname \"br-lan\" meta nfproto ipv4 meta l4proto tcp reject with tcp reset comment \"surflare-retired\""
        } else {
            print buf
        }
    }
}
'''


def _setup_router_policies(root_src: Path, env_base: dict[str, str]) -> Path:
    """Install EasyLAN firewall/routing policy inside the router namespace."""
    for d in ("/etc/surflare", "/etc/init.d", "/run/lock", "/var/lock", "/var/log/surflare", "/var/tmp", "/tmp/output"):
        Path(d).mkdir(mode=0o755, parents=True, exist_ok=True)
    Path("/etc/openwrt_release").write_text("DISTRIB_ID='OpenWrt'\n", encoding="utf-8")
    Path("/etc/surflare/mode.conf").write_text('MODE="rule"\nSESSION_MODE="retired"\n', encoding="utf-8")
    Path("/etc/surflare/cn_ipv4.txt").write_text("198.51.100.0/24\n", encoding="utf-8")
    Path("/etc/surflare/cn_ipv6.txt").write_text("2001:db8:198::/64\n", encoding="utf-8")
    Path("/etc/surflare/bypass-macs.conf").write_text(f"{BYP_MAC}\n", encoding="utf-8")
    Path("/etc/zoro-exit.requested").write_text("on\n", encoding="utf-8")
    Path("/dev/kmsg").touch()

    leases = Path("/tmp/dhcp.leases")
    leases.write_text(f"0 {BYP_MAC} {BYP_V4} byp *\n0 {ORD_MAC} {ORD_V4} ord *\n", encoding="utf-8")
    old_ts = time.time() - 5.0
    os.utime(leases, (old_ts, old_ts))

    for svc in ("smartdns", "dnsmasq", "firewall", "zoro-xray"):
        p = Path("/etc/init.d") / svc
        p.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        p.chmod(0o755)

    tproxy_tpl = root_src / "router" / "rule" / "surflare-lan-tproxy.nft"
    Path("/etc/surflare-lan-tproxy.nft").write_bytes(tproxy_tpl.read_bytes())

    wd_src = root_src / "surflare_watchdog.sh"
    zoro_src = root_src / "router" / "zoro-exit"
    supports_retire_session = "--retire-session" in wd_src.read_text(encoding="utf-8", errors="replace")
    zoro_env = dict(
        env_base,
        ZORO_TEST_MODE="1",
        ZORO_STATE_FILE="/etc/zoro-exit.requested",
        ZORO_LOCK_FILE="/var/lock/zoro-exit.lock",
        ZORO_NFT=NFT_BIN,
        ZORO_IP=IP_BIN,
        ZORO_SS=SS_BIN,
        ZORO_CURL=CURL_BIN,
        ZORO_LOGGER="/usr/bin/true",
        ZORO_CONFIG="/etc/zoro-n100-primary.json",
        ZORO_MODE_CONF="/etc/surflare/mode.conf",
        ZORO_PROBE_URL=f"http://{TARGET_EXT_V4}:8443/generate_204",
        SURFLARE_LAN_TPROXY_NFT="/etc/surflare-lan-tproxy.nft",
        SURFLARE_MODE_CONF="/etc/surflare/mode.conf",
    )

    if supports_retire_session:
        cmd("/usr/bin/bash", str(wd_src), "--retire-session", env=zoro_env, wait=25)
        cmd("/usr/bin/busybox", "ash", str(zoro_src), "on", env=zoro_env, wait=15)
    else:
        Path("/tmp/retire-tproxy.awk").write_text(_RETIRE_TPROXY_AWK, encoding="utf-8")
        # Execute real repo functions on the base commit b9ae2905 + retired transform semantics
        setup_sh = f"""
set -e
source "{wd_src}" --source-only
eval "$(sed -n '/^_filter_prefixes() {{/,/^}}/p' "{wd_src}")"
_install_killswitch
_setup_chnroute
_install_cn_dns_direct
awk -f /tmp/retire-tproxy.awk /etc/surflare-lan-tproxy.nft | nft -f -
_load_tproxy_cn_direct
_update_bypass_devices
nft -f - <<'EOF_SUB'
table inet surflare {{
  set cn_output {{ type ipv4_addr; flags interval; }}
  set lan_ranges {{
    type ipv4_addr; flags interval;
    elements = {{ 10.0.0.0/8, 100.64.0.0/10, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16 }}
  }}
  chain output {{
    type route hook output priority mangle; policy accept;
    oifname "lo" accept
    meta mark 0x000000ff accept
    fib daddr type local accept
    ip daddr @lan_ranges accept
    ip daddr {{ 224.0.0.0/4, 255.255.255.255 }} accept
    ip daddr @cn_output accept
    meta nfproto ipv4 meta l4proto tcp meta mark set 0x00000002 accept
  }}
  chain prerouting {{
    type filter hook prerouting priority mangle; policy accept;
  }}
}}
EOF_SUB
busybox ash "{zoro_src}" on --force
"""
        cmd("/usr/bin/bash", "-c", setup_sh, env=zoro_env, wait=25)
    return zoro_src


def _router_local_health(zoro_src: Path) -> str:
    env = dict(
        BASE_ENV,
        ZORO_TEST_MODE="1",
        ZORO_STATE_FILE="/etc/zoro-exit.requested",
        ZORO_LOCK_FILE="/var/lock/zoro-exit.lock",
        ZORO_NFT=NFT_BIN,
        ZORO_IP=IP_BIN,
        ZORO_SS=SS_BIN,
        ZORO_CURL=CURL_BIN,
        ZORO_LOGGER="/usr/bin/true",
        ZORO_CONFIG="/etc/zoro-n100-primary.json",
        ZORO_MODE_CONF="/etc/surflare/mode.conf",
    )
    st = cmd("/usr/bin/busybox", "ash", str(zoro_src), "status", env=env, must=False)
    pr = cmd(
        CURL_BIN, "-sS", "--max-time", "2", "--socks5-hostname", "127.0.0.1:7890",
        "-o", "/dev/null", "-w", "%{http_code}", f"http://{TARGET_EXT_V4}:8443/generate_204",
        must=False,
    )
    if st.returncode == 0 and "mode=on" in st.stdout and pr.returncode == 0 and pr.stdout.strip() in ("200", "204"):
        return "ok"
    return f"degraded(status_rc={st.returncode},probe={pr.stdout.strip()})"


def _run_client_batch(ns_pid: int, specs: list[dict], out_dir: Path, name: str) -> list[dict]:
    spec_path = out_dir / f"{name}-spec.json"
    res_path = out_dir / f"{name}-out.json"
    spec_path.write_text(json.dumps(specs, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    p = cmd(
        *ns(ns_pid, PY_BIN, "-I", "-B", "/repo/scripts/easylan_client_probe.py", "batch", "--spec", str(spec_path), "--out", str(res_path)),
        wait=40.0,
        must=False,
    )
    if not res_path.is_file():
        raise RuntimeError(f"client batch failed rc={p.returncode}: {p.stderr}")
    payload = json.loads(res_path.read_text(encoding="utf-8"))
    results = payload["results"]
    mismatches = [
        f"{c['case_id']}(expected={c.get('expected_result', 'pass')},got={c['result']},reason={c['reason']})"
        for c in results
        if c["result"] != c.get("expected_result", "pass")
    ]
    if p.returncode != 0 or payload.get("all_matched_expected") is not True or mismatches:
        raise RuntimeError(
            f"client batch {name} assertion failed (rc={p.returncode}, all_matched={payload.get('all_matched_expected')}): {mismatches}"
        )
    return results


def run_bwrap_inner(out_dir: Path, host_ns_file: Path, consumer_root: Optional[Path]) -> int:
    host_ns = json.loads(host_ns_file.read_text(encoding="utf-8"))
    _check_bwrap_fence(host_ns)
    Path("/out").mkdir(parents=True, exist_ok=True)
    Path("/etc/surflare").mkdir(parents=True, exist_ok=True)
    Path("/etc/passwd").write_text("root:x:0:0:root:/root:/bin/sh\nnobody:x:65534:65534:nobody:/:/sbin/nologin\n", encoding="utf-8")
    Path("/etc/group").write_text("root:x:0:\nnogroup:x:65534:\n", encoding="utf-8")
    Path("/etc/nsswitch.conf").write_text("hosts: files\n", encoding="utf-8")

    http_log = out_dir / "http-arrivals.jsonl"
    dns_log = out_dir / "dns-arrivals.jsonl"
    dns_mode_file = out_dir / "dns-mode.txt"
    http_log.write_text("", encoding="utf-8")
    dns_log.write_text("", encoding="utf-8")
    dns_mode_file.write_text("healthy\n", encoding="utf-8")

    # Configure router Xray instance to exit via zlink into zoro_upstream netns
    xray_rt_cfg = {
        "log": {"loglevel": "warning", "access": str(out_dir / "xray-rt.log")},
        "inbounds": [
            {
                "tag": "transparent",
                "listen": "0.0.0.0",
                "port": 7895,
                "protocol": "dokodemo-door",
                "settings": {"network": "tcp,udp", "followRedirect": True},
                "sniffing": {"enabled": False},
                "streamSettings": {"sockopt": {"tproxy": "tproxy"}},
            },
            {
                "tag": "probe-socks",
                "listen": "127.0.0.1",
                "port": 7890,
                "protocol": "socks",
                "settings": {"udp": False},
                "streamSettings": {"sockopt": {"tproxy": "tproxy"}},
            },
        ],
        "outbounds": [
            {
                "tag": "to-zoro-up",
                "protocol": "freedom",
                "sendThrough": ZLINK_ROUTER_V4,
                "streamSettings": {"sockopt": {"mark": 255}},
            }
        ],
    }
    Path("/etc/zoro-n100-primary.json").write_text(json.dumps(xray_rt_cfg), encoding="utf-8")

    with ExitStack() as st:
        pids = _net_setup(st, out_dir)
        open_actor(
            st,
            out_dir,
            "witness",
            ns(pids["receiver"], PY_BIN, "-I", "-B", "/repo/tests/easylan_client_monitoring_lab.py", "--witness", "--out-dir", str(out_dir)),
        )
        assert wait_until(lambda: (out_dir / "witness.ready").is_file(), 8.0), "witness receiver failed to become ready"

        open_actor(st, out_dir, "xray-rt", ("/fixture-xray", "run", "-config", "/etc/zoro-n100-primary.json"))
        assert wait_until(lambda: ":7895" in cmd(SS_BIN, "-Hlnt").stdout and ":7890" in cmd(SS_BIN, "-Hlnt").stdout, 8.0), "router xray failed"

        open_actor(
            st,
            out_dir,
            "dnsmasq-router",
            (
                "/usr/bin/dnsmasq",
                "--no-daemon",
                "--log-facility=-",
                "--no-hosts",
                "--no-resolv",
                "--cache-size=1000",
                "--min-cache-ttl=120",
                "--bind-interfaces",
                "--interface=br-lan",
                f"--listen-address={ROUTER_LAN_V4}",
                f"--listen-address={ROUTER_LAN_ULA}",
                "--port=53",
                f"--server={TARGET_EXT_V4}",
                "--user=root",
                "--group=root",
                "--log-queries",
            ),
        )
        assert wait_until(
            lambda: (
                ROUTER_LAN_V4 in cmd(SS_BIN, "-Huln").stdout
                and ROUTER_LAN_ULA in cmd(SS_BIN, "-Huln").stdout
                and ROUTER_LAN_V4 in cmd(SS_BIN, "-Hltn").stdout
                and ROUTER_LAN_ULA in cmd(SS_BIN, "-Hltn").stdout
            ),
            8.0,
        ), "router dnsmasq failed"

        active_root = consumer_root if consumer_root is not None else Path("/repo")
        zoro_src = _setup_router_policies(active_root, BASE_ENV)

        all_cases: list[dict] = []
        r_health_healthy = _router_local_health(zoro_src)
        assert r_health_healthy == "ok", f"unexpected router baseline health: {r_health_healthy}"

        # ------------------------------------------------------------------
        # Arm 1: Healthy upstream (22 cases: ordinary + bypass, cold + warm, v4/v6, UDP/TCP)
        # ------------------------------------------------------------------
        healthy_ord = [
            # Cold ordinary DNS via router IPv4 (UDP & TCP)
            {"case_id": "healthy-ord-dns-v4-udp-cold", "plane": "dns", "client_role": "ordinary", "af": "ipv4", "transport": "udp", "cache_mode": "cold", "upstream_state": "healthy", "predeclared_policy": "carry_via_zoro", "server_ip": ROUTER_LAN_V4, "qname": "cold-v4-udp.clientmon.invalid", "qtype": "A", "expected_answer": ANSWER_V4, "expected_resolver_exit": ZORO_EXIT_V4, "expected_upstream_transport": "udp", "dns_arrivals_path": str(dns_log), "router_local_health": r_health_healthy, "expected_result": "pass"},
            {"case_id": "healthy-ord-dns-v4-tcp-cold", "plane": "dns", "client_role": "ordinary", "af": "ipv4", "transport": "tcp", "cache_mode": "cold", "upstream_state": "healthy", "predeclared_policy": "carry_via_zoro", "server_ip": ROUTER_LAN_V4, "qname": "cold-v4-tcp.clientmon.invalid", "qtype": "A", "expected_answer": ANSWER_V4, "expected_resolver_exit": ZORO_EXIT_V4, "expected_upstream_transport": "tcp", "dns_arrivals_path": str(dns_log), "router_local_health": r_health_healthy, "expected_result": "pass"},
            # Warm cache reads (observation vs live-upstream honesty check)
            {"case_id": "healthy-ord-dns-v4-udp-warm", "plane": "dns", "client_role": "ordinary", "af": "ipv4", "transport": "udp", "cache_mode": "warm", "upstream_state": "healthy", "predeclared_policy": "carry_cached", "server_ip": ROUTER_LAN_V4, "qname": "cold-v4-udp.clientmon.invalid", "qtype": "A", "expected_answer": ANSWER_V4, "expected_resolver_exit": "router-cache", "dns_arrivals_path": str(dns_log), "require_live_upstream": False, "router_local_health": r_health_healthy, "expected_result": "pass"},
            {"case_id": "healthy-ord-dns-v4-tcp-warm", "plane": "dns", "client_role": "ordinary", "af": "ipv4", "transport": "tcp", "cache_mode": "warm", "upstream_state": "healthy", "predeclared_policy": "carry_cached", "server_ip": ROUTER_LAN_V4, "qname": "cold-v4-tcp.clientmon.invalid", "qtype": "A", "expected_answer": ANSWER_V4, "expected_resolver_exit": "router-cache", "dns_arrivals_path": str(dns_log), "require_live_upstream": False, "router_local_health": r_health_healthy, "expected_result": "pass"},
            # Cold & warm ordinary DNS via router IPv6 ULA (UDP & TCP, AAAA)
            {"case_id": "healthy-ord-dns-v6ula-udp-cold", "plane": "dns", "client_role": "ordinary", "af": "ipv6", "transport": "udp", "cache_mode": "cold", "upstream_state": "healthy", "predeclared_policy": "carry_via_zoro", "server_ip": ROUTER_LAN_ULA, "qname": "cold-v6-udp.clientmon.invalid", "qtype": "AAAA", "expected_answer": ANSWER_V6, "expected_resolver_exit": ZORO_EXIT_V4, "expected_upstream_transport": "udp", "dns_arrivals_path": str(dns_log), "router_local_health": r_health_healthy, "expected_result": "pass"},
            {"case_id": "healthy-ord-dns-v6ula-tcp-cold", "plane": "dns", "client_role": "ordinary", "af": "ipv6", "transport": "tcp", "cache_mode": "cold", "upstream_state": "healthy", "predeclared_policy": "carry_via_zoro", "server_ip": ROUTER_LAN_ULA, "qname": "cold-v6-tcp.clientmon.invalid", "qtype": "AAAA", "expected_answer": ANSWER_V6, "expected_resolver_exit": ZORO_EXIT_V4, "expected_upstream_transport": "tcp", "dns_arrivals_path": str(dns_log), "router_local_health": r_health_healthy, "expected_result": "pass"},
            {"case_id": "healthy-ord-dns-v6ula-udp-warm", "plane": "dns", "client_role": "ordinary", "af": "ipv6", "transport": "udp", "cache_mode": "warm", "upstream_state": "healthy", "predeclared_policy": "carry_cached", "server_ip": ROUTER_LAN_ULA, "qname": "cold-v6-udp.clientmon.invalid", "qtype": "AAAA", "expected_answer": ANSWER_V6, "expected_resolver_exit": "router-cache", "dns_arrivals_path": str(dns_log), "require_live_upstream": False, "router_local_health": r_health_healthy, "expected_result": "pass"},
            {"case_id": "healthy-ord-dns-v6ula-tcp-warm", "plane": "dns", "client_role": "ordinary", "af": "ipv6", "transport": "tcp", "cache_mode": "warm", "upstream_state": "healthy", "predeclared_policy": "carry_cached", "server_ip": ROUTER_LAN_ULA, "qname": "cold-v6-tcp.clientmon.invalid", "qtype": "AAAA", "expected_answer": ANSWER_V6, "expected_resolver_exit": "router-cache", "dns_arrivals_path": str(dns_log), "require_live_upstream": False, "router_local_health": r_health_healthy, "expected_result": "pass"},
            # Predeclared rejected direct external DNS from ordinary LAN client (IPv4 dns_enforce + IPv6 non-CN).
            # Note: household killswitch output lan6_ranges excludes GUA, so IPv6 non-CN TCP RST is dropped outbound and observed as timeout here.
            {"case_id": "healthy-ord-dns-ext-v4-udp-policy-reject", "plane": "dns", "client_role": "ordinary", "af": "ipv4", "transport": "udp", "cache_mode": "cold", "upstream_state": "healthy", "predeclared_policy": "reject_direct_external_dns_ipv4", "server_ip": TARGET_EXT_V4, "qname": "ord-ext-v4-udp.clientmon.invalid", "qtype": "A", "expected_resolver_exit": "none", "dns_arrivals_path": str(dns_log), "timeout_s": 0.8, "allowed_errors": ["timeout"], "router_local_health": r_health_healthy, "expected_result": "pass"},
            {"case_id": "healthy-ord-dns-ext-v4-tcp-policy-reject", "plane": "dns", "client_role": "ordinary", "af": "ipv4", "transport": "tcp", "cache_mode": "cold", "upstream_state": "healthy", "predeclared_policy": "reject_direct_external_dns_ipv4", "server_ip": TARGET_EXT_V4, "qname": "ord-ext-v4-tcp.clientmon.invalid", "qtype": "A", "expected_resolver_exit": "none", "dns_arrivals_path": str(dns_log), "timeout_s": 0.8, "allowed_errors": ["tcp_reset"], "router_local_health": r_health_healthy, "expected_result": "pass"},
            {"case_id": "healthy-ord-dns-ext-v6-udp-policy-reject", "plane": "dns", "client_role": "ordinary", "af": "ipv6", "transport": "udp", "cache_mode": "cold", "upstream_state": "healthy", "predeclared_policy": "reject_non_cn_ipv6", "server_ip": TARGET_EXT_V6, "qname": "ord-ext-v6-udp.clientmon.invalid", "qtype": "AAAA", "expected_resolver_exit": "none", "dns_arrivals_path": str(dns_log), "timeout_s": 0.8, "allowed_errors": ["timeout"], "router_local_health": r_health_healthy, "expected_result": "pass"},
            {"case_id": "healthy-ord-dns-ext-v6-tcp-policy-reject", "plane": "dns", "client_role": "ordinary", "af": "ipv6", "transport": "tcp", "cache_mode": "cold", "upstream_state": "healthy", "predeclared_policy": "reject_non_cn_ipv6", "server_ip": TARGET_EXT_V6, "qname": "ord-ext-v6-tcp.clientmon.invalid", "qtype": "AAAA", "expected_resolver_exit": "none", "dns_arrivals_path": str(dns_log), "timeout_s": 0.8, "allowed_errors": ["timeout"], "router_local_health": r_health_healthy, "expected_result": "pass"},
            # Ordinary Data egress (IPv4 non-CN Zoro, IPv4 CN direct, IPv6 non-CN policy reject, IPv6 CN direct)
            {"case_id": "healthy-ord-data-v4-noncn-zoro", "plane": "data", "client_role": "ordinary", "af": "ipv4", "upstream_state": "healthy", "predeclared_policy": "carry_via_zoro", "target_ip": TARGET_EXT_V4, "token": "h-ord-v4-noncn", "expected_data_exit": ZORO_EXIT_V4, "http_arrivals_path": str(http_log), "router_local_health": r_health_healthy, "expected_result": "pass"},
            {"case_id": "healthy-ord-data-v4-cn-direct", "plane": "data", "client_role": "ordinary", "af": "ipv4", "upstream_state": "healthy", "predeclared_policy": "carry_direct_cn", "target_ip": TARGET_CN_V4, "token": "h-ord-v4-cn", "expected_data_exit": ORD_V4, "http_arrivals_path": str(http_log), "router_local_health": r_health_healthy, "expected_result": "pass"},
            {"case_id": "healthy-ord-data-v6-noncn-policy-reject", "plane": "data", "client_role": "ordinary", "af": "ipv6", "upstream_state": "healthy", "predeclared_policy": "reject_non_cn_ipv6", "target_ip": TARGET_EXT_V6, "token": "h-ord-v6-noncn", "expected_data_exit": "none", "http_arrivals_path": str(http_log), "timeout_s": 0.8, "allowed_errors": ["timeout"], "router_local_health": r_health_healthy, "expected_result": "pass"},
            {"case_id": "healthy-ord-data-v6-cn-direct", "plane": "data", "client_role": "ordinary", "af": "ipv6", "upstream_state": "healthy", "predeclared_policy": "carry_direct_cn", "target_ip": TARGET_CN_V6, "token": "h-ord-v6-cn", "expected_data_exit": ORD_GUA, "http_arrivals_path": str(http_log), "router_local_health": r_health_healthy, "expected_result": "pass"},
        ]
        healthy_byp = [
            {"case_id": "healthy-byp-dns-v4-udp-direct", "plane": "dns", "client_role": "bypass", "af": "ipv4", "transport": "udp", "cache_mode": "cold", "upstream_state": "healthy", "predeclared_policy": "carry_direct_bypass", "server_ip": TARGET_EXT_V4, "qname": "byp-h-v4-udp.clientmon.invalid", "qtype": "A", "expected_answer": ANSWER_V4, "expected_resolver_exit": BYP_V4, "expected_upstream_transport": "udp", "dns_arrivals_path": str(dns_log), "router_local_health": r_health_healthy, "expected_result": "pass"},
            {"case_id": "healthy-byp-dns-v4-tcp-direct", "plane": "dns", "client_role": "bypass", "af": "ipv4", "transport": "tcp", "cache_mode": "cold", "upstream_state": "healthy", "predeclared_policy": "carry_direct_bypass", "server_ip": TARGET_EXT_V4, "qname": "byp-h-v4-tcp.clientmon.invalid", "qtype": "A", "expected_answer": ANSWER_V4, "expected_resolver_exit": BYP_V4, "expected_upstream_transport": "tcp", "dns_arrivals_path": str(dns_log), "router_local_health": r_health_healthy, "expected_result": "pass"},
            {"case_id": "healthy-byp-dns-v6-udp-direct", "plane": "dns", "client_role": "bypass", "af": "ipv6", "transport": "udp", "cache_mode": "cold", "upstream_state": "healthy", "predeclared_policy": "carry_direct_bypass", "server_ip": TARGET_EXT_V6, "qname": "byp-h-v6-udp.clientmon.invalid", "qtype": "AAAA", "expected_answer": ANSWER_V6, "expected_resolver_exit": BYP_GUA, "expected_upstream_transport": "udp", "dns_arrivals_path": str(dns_log), "router_local_health": r_health_healthy, "expected_result": "pass"},
            {"case_id": "healthy-byp-dns-v6-tcp-direct", "plane": "dns", "client_role": "bypass", "af": "ipv6", "transport": "tcp", "cache_mode": "cold", "upstream_state": "healthy", "predeclared_policy": "carry_direct_bypass", "server_ip": TARGET_EXT_V6, "qname": "byp-h-v6-tcp.clientmon.invalid", "qtype": "AAAA", "expected_answer": ANSWER_V6, "expected_resolver_exit": BYP_GUA, "expected_upstream_transport": "tcp", "dns_arrivals_path": str(dns_log), "router_local_health": r_health_healthy, "expected_result": "pass"},
            {"case_id": "healthy-byp-data-v4-direct", "plane": "data", "client_role": "bypass", "af": "ipv4", "upstream_state": "healthy", "predeclared_policy": "carry_direct_bypass", "target_ip": TARGET_EXT_V4, "token": "h-byp-v4", "expected_data_exit": BYP_V4, "http_arrivals_path": str(http_log), "router_local_health": r_health_healthy, "expected_result": "pass"},
            {"case_id": "healthy-byp-data-v6-direct", "plane": "data", "client_role": "bypass", "af": "ipv6", "upstream_state": "healthy", "predeclared_policy": "carry_direct_bypass", "target_ip": TARGET_EXT_V6, "token": "h-byp-v6", "expected_data_exit": BYP_GUA, "http_arrivals_path": str(http_log), "router_local_health": r_health_healthy, "expected_result": "pass"},
        ]
        all_cases.extend(_run_client_batch(pids["ord"], healthy_ord, out_dir, "healthy-ord"))
        all_cases.extend(_run_client_batch(pids["byp"], healthy_byp, out_dir, "healthy-byp"))

        # ------------------------------------------------------------------
        # Arm 2: Decoupled plane verification (upstream DNS returns SERVFAIL while Zoro HTTP data is healthy)
        # ------------------------------------------------------------------
        dns_mode_file.write_text("servfail\n", encoding="utf-8")
        decoupled_specs = [
            {"case_id": "decoupled-dns-dead-v4-udp", "plane": "dns", "client_role": "ordinary", "af": "ipv4", "transport": "udp", "cache_mode": "cold", "upstream_state": "dns_dead_data_up", "predeclared_policy": "carry_via_zoro", "server_ip": ROUTER_LAN_V4, "qname": "dnsdead-udp.clientmon.invalid", "qtype": "A", "expected_answer": ANSWER_V4, "expected_resolver_exit": ZORO_EXIT_V4, "expected_upstream_transport": "udp", "dns_arrivals_path": str(dns_log), "router_local_health": r_health_healthy, "expected_result": "fail"},
            {"case_id": "decoupled-dns-dead-v4-tcp", "plane": "dns", "client_role": "ordinary", "af": "ipv4", "transport": "tcp", "cache_mode": "cold", "upstream_state": "dns_dead_data_up", "predeclared_policy": "carry_via_zoro", "server_ip": ROUTER_LAN_V4, "qname": "dnsdead-tcp.clientmon.invalid", "qtype": "A", "expected_answer": ANSWER_V4, "expected_resolver_exit": ZORO_EXIT_V4, "expected_upstream_transport": "tcp", "dns_arrivals_path": str(dns_log), "router_local_health": r_health_healthy, "expected_result": "fail"},
            {"case_id": "decoupled-data-still-healthy", "plane": "data", "client_role": "ordinary", "af": "ipv4", "upstream_state": "dns_dead_data_up", "predeclared_policy": "carry_via_zoro", "target_ip": TARGET_EXT_V4, "token": "decoupled-data-ok", "expected_data_exit": ZORO_EXIT_V4, "http_arrivals_path": str(http_log), "router_local_health": r_health_healthy, "expected_result": "pass"},
        ]
        decoupled_out = _run_client_batch(pids["ord"], decoupled_specs, out_dir, "decoupled-ord")
        for dc in decoupled_out[:2]:
            assert dc["reason"] == "client_dns_failed:rcode_2" and dc["actual_resolver_exit"] == ZORO_EXIT_V4, dc
        assert decoupled_out[2]["reason"] == "data_exit_verified" and decoupled_out[2]["actual_data_exit"] == ZORO_EXIT_V4, decoupled_out[2]
        all_cases.extend(decoupled_out)
        dns_mode_file.write_text("healthy\n", encoding="utf-8")

        # ------------------------------------------------------------------
        # Arm 3: Unavailable upstream (zoro_upstream drops/rejects transit while router xray & dnsmasq stay alive)
        # ------------------------------------------------------------------
        cmd(
            *ns(pids["zoro_up"], NFT_BIN, "-f", "-"),
            stdin=(
                "table inet zoro_fault {\n"
                "  chain forward {\n"
                "    type filter hook forward priority 0; policy accept;\n"
                "    iifname \"vzlink\" meta l4proto tcp reject with tcp reset\n"
                "    iifname \"vzlink\" meta l4proto udp reject with icmp port-unreachable\n"
                "  }\n"
                "}\n"
            ),
        )
        unavail_ord = [
            # Cold DNS must fail closed with 0 receiver arrivals
            {"case_id": "unavail-ord-dns-v4-udp-cold", "plane": "dns", "client_role": "ordinary", "af": "ipv4", "transport": "udp", "cache_mode": "cold", "upstream_state": "unavailable", "predeclared_policy": "fail_closed", "server_ip": ROUTER_LAN_V4, "qname": "unavail-v4-udp.clientmon.invalid", "qtype": "A", "expected_resolver_exit": "none", "dns_arrivals_path": str(dns_log), "timeout_s": 1.2, "allowed_errors": ["timeout"], "router_local_health": "upstream_down", "expected_result": "pass"},
            {"case_id": "unavail-ord-dns-v4-tcp-cold", "plane": "dns", "client_role": "ordinary", "af": "ipv4", "transport": "tcp", "cache_mode": "cold", "upstream_state": "unavailable", "predeclared_policy": "fail_closed", "server_ip": ROUTER_LAN_V4, "qname": "unavail-v4-tcp.clientmon.invalid", "qtype": "A", "expected_resolver_exit": "none", "dns_arrivals_path": str(dns_log), "timeout_s": 1.2, "allowed_errors": ["rcode_5"], "router_local_health": "upstream_down", "expected_result": "pass"},
            {"case_id": "unavail-ord-dns-v6ula-udp-cold", "plane": "dns", "client_role": "ordinary", "af": "ipv6", "transport": "udp", "cache_mode": "cold", "upstream_state": "unavailable", "predeclared_policy": "fail_closed", "server_ip": ROUTER_LAN_ULA, "qname": "unavail-v6-udp.clientmon.invalid", "qtype": "AAAA", "expected_resolver_exit": "none", "dns_arrivals_path": str(dns_log), "timeout_s": 1.2, "allowed_errors": ["timeout"], "router_local_health": "upstream_down", "expected_result": "pass"},
            {"case_id": "unavail-ord-dns-v6ula-tcp-cold", "plane": "dns", "client_role": "ordinary", "af": "ipv6", "transport": "tcp", "cache_mode": "cold", "upstream_state": "unavailable", "predeclared_policy": "fail_closed", "server_ip": ROUTER_LAN_ULA, "qname": "unavail-v6-tcp.clientmon.invalid", "qtype": "AAAA", "expected_resolver_exit": "none", "dns_arrivals_path": str(dns_log), "timeout_s": 1.2, "allowed_errors": ["rcode_5"], "router_local_health": "upstream_down", "expected_result": "pass"},
            # Warm cache reads return cached data, MUST fail when require_live_upstream=True
            # (SmartDNS recovery contract).
            {"case_id": "unavail-ord-dns-v4-udp-warm-debt4-reject", "plane": "dns", "client_role": "ordinary", "af": "ipv4", "transport": "udp", "cache_mode": "warm", "upstream_state": "unavailable", "predeclared_policy": "carry_cached", "server_ip": ROUTER_LAN_V4, "qname": "cold-v4-udp.clientmon.invalid", "qtype": "A", "expected_answer": ANSWER_V4, "expected_resolver_exit": "router-cache", "dns_arrivals_path": str(dns_log), "require_live_upstream": True, "router_local_health": "upstream_down", "expected_result": "fail"},
            {"case_id": "unavail-ord-dns-v4-tcp-warm-debt4-reject", "plane": "dns", "client_role": "ordinary", "af": "ipv4", "transport": "tcp", "cache_mode": "warm", "upstream_state": "unavailable", "predeclared_policy": "carry_cached", "server_ip": ROUTER_LAN_V4, "qname": "cold-v4-tcp.clientmon.invalid", "qtype": "A", "expected_answer": ANSWER_V4, "expected_resolver_exit": "router-cache", "dns_arrivals_path": str(dns_log), "require_live_upstream": True, "router_local_health": "upstream_down", "expected_result": "fail"},
            {"case_id": "unavail-ord-dns-v6ula-udp-warm-debt4-reject", "plane": "dns", "client_role": "ordinary", "af": "ipv6", "transport": "udp", "cache_mode": "warm", "upstream_state": "unavailable", "predeclared_policy": "carry_cached", "server_ip": ROUTER_LAN_ULA, "qname": "cold-v6-udp.clientmon.invalid", "qtype": "AAAA", "expected_answer": ANSWER_V6, "expected_resolver_exit": "router-cache", "dns_arrivals_path": str(dns_log), "require_live_upstream": True, "router_local_health": "upstream_down", "expected_result": "fail"},
            {"case_id": "unavail-ord-dns-v6ula-tcp-warm-debt4-reject", "plane": "dns", "client_role": "ordinary", "af": "ipv6", "transport": "tcp", "cache_mode": "warm", "upstream_state": "unavailable", "predeclared_policy": "carry_cached", "server_ip": ROUTER_LAN_ULA, "qname": "cold-v6-tcp.clientmon.invalid", "qtype": "AAAA", "expected_answer": ANSWER_V6, "expected_resolver_exit": "router-cache", "dns_arrivals_path": str(dns_log), "require_live_upstream": True, "router_local_health": "upstream_down", "expected_result": "fail"},
            # Data: non-CN IPv4 fail-closed (0 leaks), non-CN IPv6 stays rejected, CN IPv4 & CN IPv6 keep working direct
            {"case_id": "unavail-ord-data-v4-noncn-failclosed", "plane": "data", "client_role": "ordinary", "af": "ipv4", "upstream_state": "unavailable", "predeclared_policy": "fail_closed", "target_ip": TARGET_EXT_V4, "token": "u-ord-v4-noncn", "expected_data_exit": "none", "http_arrivals_path": str(http_log), "timeout_s": 1.0, "allowed_errors": ["timeout"], "router_local_health": "upstream_down", "expected_result": "pass"},
            {"case_id": "unavail-ord-data-v4-cn-direct", "plane": "data", "client_role": "ordinary", "af": "ipv4", "upstream_state": "unavailable", "predeclared_policy": "carry_direct_cn", "target_ip": TARGET_CN_V4, "token": "u-ord-v4-cn", "expected_data_exit": ORD_V4, "http_arrivals_path": str(http_log), "router_local_health": "upstream_down", "expected_result": "pass"},
            {"case_id": "unavail-ord-data-v6-noncn-policy-reject", "plane": "data", "client_role": "ordinary", "af": "ipv6", "upstream_state": "unavailable", "predeclared_policy": "reject_non_cn_ipv6", "target_ip": TARGET_EXT_V6, "token": "u-ord-v6-noncn", "expected_data_exit": "none", "http_arrivals_path": str(http_log), "timeout_s": 0.8, "allowed_errors": ["timeout"], "router_local_health": "upstream_down", "expected_result": "pass"},
            {"case_id": "unavail-ord-data-v6-cn-direct", "plane": "data", "client_role": "ordinary", "af": "ipv6", "upstream_state": "unavailable", "predeclared_policy": "carry_direct_cn", "target_ip": TARGET_CN_V6, "token": "u-ord-v6-cn", "expected_data_exit": ORD_GUA, "http_arrivals_path": str(http_log), "router_local_health": "upstream_down", "expected_result": "pass"},
        ]
        unavail_byp = [
            {"case_id": "unavail-byp-dns-v4-udp-direct", "plane": "dns", "client_role": "bypass", "af": "ipv4", "transport": "udp", "cache_mode": "cold", "upstream_state": "unavailable", "predeclared_policy": "carry_direct_bypass", "server_ip": TARGET_EXT_V4, "qname": "byp-u-v4-udp.clientmon.invalid", "qtype": "A", "expected_answer": ANSWER_V4, "expected_resolver_exit": BYP_V4, "expected_upstream_transport": "udp", "dns_arrivals_path": str(dns_log), "router_local_health": "upstream_down", "expected_result": "pass"},
            {"case_id": "unavail-byp-dns-v4-tcp-direct", "plane": "dns", "client_role": "bypass", "af": "ipv4", "transport": "tcp", "cache_mode": "cold", "upstream_state": "unavailable", "predeclared_policy": "carry_direct_bypass", "server_ip": TARGET_EXT_V4, "qname": "byp-u-v4-tcp.clientmon.invalid", "qtype": "A", "expected_answer": ANSWER_V4, "expected_resolver_exit": BYP_V4, "expected_upstream_transport": "tcp", "dns_arrivals_path": str(dns_log), "router_local_health": "upstream_down", "expected_result": "pass"},
            {"case_id": "unavail-byp-dns-v6-udp-direct", "plane": "dns", "client_role": "bypass", "af": "ipv6", "transport": "udp", "cache_mode": "cold", "upstream_state": "unavailable", "predeclared_policy": "carry_direct_bypass", "server_ip": TARGET_EXT_V6, "qname": "byp-u-v6-udp.clientmon.invalid", "qtype": "AAAA", "expected_answer": ANSWER_V6, "expected_resolver_exit": BYP_GUA, "expected_upstream_transport": "udp", "dns_arrivals_path": str(dns_log), "router_local_health": "upstream_down", "expected_result": "pass"},
            {"case_id": "unavail-byp-dns-v6-tcp-direct", "plane": "dns", "client_role": "bypass", "af": "ipv6", "transport": "tcp", "cache_mode": "cold", "upstream_state": "unavailable", "predeclared_policy": "carry_direct_bypass", "server_ip": TARGET_EXT_V6, "qname": "byp-u-v6-tcp.clientmon.invalid", "qtype": "AAAA", "expected_answer": ANSWER_V6, "expected_resolver_exit": BYP_GUA, "expected_upstream_transport": "tcp", "dns_arrivals_path": str(dns_log), "router_local_health": "upstream_down", "expected_result": "pass"},
            {"case_id": "unavail-byp-data-v4-direct", "plane": "data", "client_role": "bypass", "af": "ipv4", "upstream_state": "unavailable", "predeclared_policy": "carry_direct_bypass", "target_ip": TARGET_EXT_V4, "token": "u-byp-v4", "expected_data_exit": BYP_V4, "http_arrivals_path": str(http_log), "router_local_health": "upstream_down", "expected_result": "pass"},
            {"case_id": "unavail-byp-data-v6-direct", "plane": "data", "client_role": "bypass", "af": "ipv6", "upstream_state": "unavailable", "predeclared_policy": "carry_direct_bypass", "target_ip": TARGET_EXT_V6, "token": "u-byp-v6", "expected_data_exit": BYP_GUA, "http_arrivals_path": str(http_log), "router_local_health": "upstream_down", "expected_result": "pass"},
        ]
        unavail_ord_out = _run_client_batch(pids["ord"], unavail_ord, out_dir, "unavail-ord")
        for fc in unavail_ord_out[:4]:
            assert fc["actual_resolver_exit"] == "none" and fc["receiver_evidence"]["arrival_delta"] == 0 and not fc["upstream_verified"], fc
        for wc in unavail_ord_out[4:8]:
            assert wc["client_observation"]["ok"] is True and wc["cache_hit"] is True and wc["actual_resolver_exit"] == "router-cache" and not wc["upstream_verified"] and wc["reason"] == "warm_cache_only_upstream_unverified", wc
        assert unavail_ord_out[8]["actual_data_exit"] == "none" and unavail_ord_out[8]["receiver_evidence"]["arrival_count"] == 0, unavail_ord_out[8]
        all_cases.extend(unavail_ord_out)
        all_cases.extend(_run_client_batch(pids["byp"], unavail_byp, out_dir, "unavail-byp"))

        # Restore zoro_upstream for negative controls
        cmd(*ns(pids["zoro_up"], NFT_BIN, "delete", "table", "inet", "zoro_fault"))

        # ------------------------------------------------------------------
        # Arm 4: Plausible-Local-Health Negative Controls (3 scenarios, 4 assertions)
        # Sample router local health AFTER injecting each fault to prove local checks still say ok.
        # ------------------------------------------------------------------
        neg_controls = []

        # Neg 1: Fault misroutes ORD non-CN direct; post-fault router health still == ok, client gets HTTP 200, witness sees 10.77.0.40
        cmd(NFT_BIN, "insert", "rule", "inet", "sw_lan_tproxy", "prerouting", "iifname", "br-lan", "ip", "saddr", ORD_V4, "ip", "daddr", TARGET_EXT_V4, "return", "comment", "neg-wrong-data")
        cmd(NFT_BIN, "add", "element", "inet", "killswitch", "bypass_src", "{", ORD_V4, "}")
        r_health_n1 = _router_local_health(zoro_src)
        assert r_health_n1 == "ok", f"post-fault Neg 1 health unexpectedly degraded: {r_health_n1}"
        n1_res = _run_client_batch(
            pids["ord"],
            [{"case_id": "neg-plausible-health-wrong-data-route", "plane": "data", "client_role": "ordinary", "af": "ipv4", "upstream_state": "misrouted_neg", "predeclared_policy": "carry_via_zoro", "target_ip": TARGET_EXT_V4, "token": "neg-wrong-data", "expected_data_exit": ZORO_EXIT_V4, "http_arrivals_path": str(http_log), "router_local_health": r_health_n1, "expected_result": "fail"}],
            out_dir,
            "neg-1",
        )[0]
        assert n1_res["client_observation"]["http_status"] == 200 and n1_res["actual_data_exit"] == ORD_V4 and n1_res["result"] == "fail" and n1_res["reason"] == "wrong_data_exit", n1_res
        neg_controls.append(n1_res)
        # Restore Neg 1 mutation cleanly
        cmd(NFT_BIN, "delete", "element", "inet", "killswitch", "bypass_src", "{", ORD_V4, "}")
        pre_lines = cmd(NFT_BIN, "-a", "list", "chain", "inet", "sw_lan_tproxy", "prerouting").stdout.splitlines()
        h_n1 = [ln.split("# handle ")[1].strip() for ln in pre_lines if "neg-wrong-data" in ln][0]
        cmd(NFT_BIN, "delete", "rule", "inet", "sw_lan_tproxy", "prerouting", "handle", h_n1)

        # Neg 2: Fault marks upstream :53 direct 0xff; post-fault router health still == ok, client gets NOERROR, witness sees WAN 10.78.0.2
        cmd(NFT_BIN, "insert", "rule", "inet", "cn_dns_direct", "output", "ip", "daddr", TARGET_EXT_V4, "udp", "dport", "53", "meta", "mark", "set", "0x000000ff", "accept", "comment", "neg-wrong-dns")
        r_health_n2 = _router_local_health(zoro_src)
        assert r_health_n2 == "ok", f"post-fault Neg 2 health unexpectedly degraded: {r_health_n2}"
        n2_res = _run_client_batch(
            pids["ord"],
            [{"case_id": "neg-plausible-health-wrong-dns-route", "plane": "dns", "client_role": "ordinary", "af": "ipv4", "transport": "udp", "cache_mode": "cold", "upstream_state": "misrouted_neg", "predeclared_policy": "carry_via_zoro", "server_ip": ROUTER_LAN_V4, "qname": "neg-wrong-dns.clientmon.invalid", "qtype": "A", "expected_answer": ANSWER_V4, "expected_resolver_exit": ZORO_EXIT_V4, "expected_upstream_transport": "udp", "dns_arrivals_path": str(dns_log), "router_local_health": r_health_n2, "expected_result": "fail"}],
            out_dir,
            "neg-2",
        )[0]
        assert n2_res["client_observation"]["ok"] and n2_res["actual_resolver_exit"] == WAN_ROUTER_V4 and n2_res["result"] == "fail" and n2_res["reason"] == "wrong_resolver_exit", n2_res
        neg_controls.append(n2_res)
        cd_lines = cmd(NFT_BIN, "-a", "list", "chain", "inet", "cn_dns_direct", "output").stdout.splitlines()
        h_n2 = [ln.split("# handle ")[1].strip() for ln in cd_lines if "neg-wrong-dns" in ln][0]
        cmd(NFT_BIN, "delete", "rule", "inet", "cn_dns_direct", "output", "handle", h_n2)

        # Neg 3: Higher-priority LAN policy rule diverts fwmark 0x2 flows past table 101 TPROXY while zoro-exit status (mode=on rc=0) & SOCKS :7890 (204) remain ok
        cmd(IP_BIN, "rule", "add", "iif", "br-lan", "fwmark", "0x2", "lookup", "main", "pref", "950")
        r_health_n3 = _router_local_health(zoro_src)
        assert r_health_n3 == "ok", f"post-fault Neg 3 health unexpectedly degraded: {r_health_n3}"
        n3_batch = _run_client_batch(
            pids["ord"],
            [
                {"case_id": "neg-plausible-health-missing-route-data", "plane": "data", "client_role": "ordinary", "af": "ipv4", "upstream_state": "misrouted_neg", "predeclared_policy": "carry_via_zoro", "target_ip": TARGET_EXT_V4, "token": "neg-missing-data", "expected_data_exit": ZORO_EXIT_V4, "http_arrivals_path": str(http_log), "timeout_s": 0.8, "router_local_health": r_health_n3, "expected_result": "fail"},
                {"case_id": "neg-plausible-health-warm-masked-dns", "plane": "dns", "client_role": "ordinary", "af": "ipv4", "transport": "udp", "cache_mode": "warm", "upstream_state": "misrouted_neg", "predeclared_policy": "carry_cached", "server_ip": ROUTER_LAN_V4, "qname": "cold-v4-udp.clientmon.invalid", "qtype": "A", "expected_answer": ANSWER_V4, "expected_resolver_exit": "router-cache", "dns_arrivals_path": str(dns_log), "require_live_upstream": True, "router_local_health": r_health_n3, "expected_result": "fail"},
            ],
            out_dir,
            "neg-3",
        )
        cmd(IP_BIN, "rule", "del", "iif", "br-lan", "fwmark", "0x2", "lookup", "main", "pref", "950")
        assert n3_batch[0]["router_local_health"] == "ok" and n3_batch[0]["actual_data_exit"] == "none" and n3_batch[0]["receiver_evidence"]["arrival_count"] == 0 and n3_batch[0]["result"] == "fail", n3_batch[0]
        assert n3_batch[1]["router_local_health"] == "ok" and n3_batch[1]["cache_hit"] is True and n3_batch[1]["upstream_verified"] is False and n3_batch[1]["result"] == "fail", n3_batch[1]
        neg_controls.extend(n3_batch)

        all_cases.extend(neg_controls)
        (out_dir / "case-results.json").write_text(json.dumps(all_cases, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        (out_dir / "negative-controls.json").write_text(json.dumps(neg_controls, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        return 0


def run_bwrap_lab(
    out_dir: Path,
    consumer_source_dir: Optional[Path] = None,
    xray_bin_override: Optional[str] = None,
) -> dict:
    xray_bin = find_xray_bin(xray_bin_override)
    assert xray_bin is not None, "xray binary missing"
    out_dir.mkdir(parents=True, exist_ok=True)
    host_home = pwd.getpwuid(os.getuid()).pw_dir
    host_home_stat = None
    if os.path.exists(host_home):
        st_h = os.stat(host_home)
        host_home_stat = [st_h.st_dev, st_h.st_ino]
    host_ns: dict[str, Any] = {k: os.readlink(f"/proc/self/ns/{k}") for k in ("net", "pid", "mnt")}
    host_ns["host_home"] = host_home
    host_ns["host_home_stat"] = host_home_stat

    with tempfile.TemporaryDirectory(prefix="cm-bwrap-in-") as td:
        tmp = Path(td)
        host_ns_file = tmp / "host-ns.json"
        host_ns_file.write_text(json.dumps(host_ns) + "\n", encoding="utf-8")

        consumer_arg: list[str] = []
        argv = [
            "/usr/bin/bwrap",
            "--die-with-parent",
            "--unshare-user",
            "--uid", "0",
            "--gid", "0",
            "--unshare-net",
            "--unshare-pid",
            "--unshare-ipc",
            "--unshare-uts",
            "--cap-add", "CAP_NET_ADMIN",
            "--cap-add", "CAP_NET_RAW",
            "--cap-add", "CAP_SYS_ADMIN",
            "--cap-add", "CAP_NET_BIND_SERVICE",
            "--ro-bind", "/usr", "/usr",
            "--symlink", "usr/bin", "/bin",
            "--symlink", "usr/lib", "/lib",
            "--symlink", "usr/lib64", "/lib64",
            "--symlink", "usr/sbin", "/sbin",
            "--proc", "/proc",
            "--dev", "/dev",
            "--tmpfs", "/etc",
            "--ro-bind", "/etc/protocols", "/etc/protocols",
            "--tmpfs", "/tmp",
            "--tmpfs", "/run",
            "--tmpfs", "/var",
            "--dir", "/root",
            "--tmpfs", "/home",
            "--ro-bind", str(REPO_ROOT), "/repo",
            "--ro-bind", str(host_ns_file), "/run_host_ns.json",
            "--ro-bind", str(xray_bin), "/fixture-xray",
            "--bind", str(out_dir), "/out",
            "--chdir", "/out",
        ]
        if consumer_source_dir is not None:
            consumer_copy = tmp / "consumer"
            shutil.copytree(consumer_source_dir, consumer_copy, symlinks=True, ignore=shutil.ignore_patterns(".git", ".planning", ".worktrees"))
            argv += ["--ro-bind", str(consumer_copy), "/consumer"]
            consumer_arg = ["--consumer-root", "/consumer"]

        argv += [
            "--clearenv",
            "--setenv", "PATH", BASE_ENV["PATH"],
            "--",
            PY_BIN, "-I", "-B", "/repo/tests/easylan_client_monitoring_lab.py",
            "--bwrap-inner",
            "--out-dir", "/out",
            "--host-ns", "/run_host_ns.json",
            *consumer_arg,
        ]
        t0 = time.monotonic()
        p = sp.run(argv, capture_output=True, text=True, timeout=150, env=BASE_ENV)
        wall_s = round(time.monotonic() - t0, 3)
        (out_dir / "bwrap.stdout").write_text(p.stdout, encoding="utf-8")
        (out_dir / "bwrap.stderr").write_text(p.stderr, encoding="utf-8")
        if p.returncode != 0:
            raise RuntimeError(f"bwrap lab failed rc={p.returncode}\nstderr={p.stderr[-1000:]}\nstdout={p.stdout[-400:]}")

    cases = json.loads((out_dir / "case-results.json").read_text(encoding="utf-8"))
    neg = json.loads((out_dir / "negative-controls.json").read_text(encoding="utf-8"))
    matched = sum(1 for c in cases if c["result"] == c.get("expected_result", "pass"))
    assert matched == len(cases) and len(cases) == 47, (matched, len(cases))
    return {"total_cases": len(cases), "matched_expected": matched, "negative_controls": len(neg), "wall_s": wall_s}


def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="EasyLAN client monitoring lab and injections")
    parser.add_argument("--witness", action="store_true")
    parser.add_argument("--bwrap-inner", action="store_true")
    parser.add_argument("--wire-tests", action="store_true")
    parser.add_argument("--injections", action="store_true")
    parser.add_argument("--lab", action="store_true")
    parser.add_argument("--all", action="store_true")
    parser.add_argument("--out-dir")
    parser.add_argument("--host-ns")
    parser.add_argument("--consumer-dir")
    parser.add_argument("--consumer-root")
    parser.add_argument("--xray-bin")
    args = parser.parse_args(argv)

    if args.witness:
        return run_witness_server(Path(args.out_dir))
    if args.bwrap_inner:
        return run_bwrap_inner(
            Path(args.out_dir),
            Path(args.host_ns),
            Path(args.consumer_root) if args.consumer_root else None,
        )

    out_dir = Path(args.out_dir) if args.out_dir else Path(tempfile.mkdtemp(prefix="easylan-cm-lab-"))
    out_dir.mkdir(parents=True, exist_ok=True)
    summary: dict = {"out_dir": str(out_dir)}
    if args.all or args.wire_tests:
        summary["wire"] = run_wire_protocol_tests()
        print(f"PASS: wire protocol & witness honesty checks ({summary['wire']['checks']} checks)")
    if args.all or args.lab:
        c_dir = Path(args.consumer_dir) if args.consumer_dir else None
        summary["lab"] = run_bwrap_lab(out_dir, consumer_source_dir=c_dir, xray_bin_override=args.xray_bin)
        print(f"PASS: multi-netns client monitoring lab ({summary['lab']['matched_expected']}/{summary['lab']['total_cases']} cases, {summary['lab']['negative_controls']} negative controls in {summary['lab']['wall_s']}s)")
    if args.all or args.injections:
        inj = run_bug_injections()
        summary["injections"] = inj
        (out_dir / "injection-results.json").write_text(json.dumps(inj, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        print(f"PASS: fix-site bug injections ({inj['count']}/{inj['count']} killed)")
    print(json.dumps(summary, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
