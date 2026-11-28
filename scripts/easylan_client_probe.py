#!/usr/bin/env python3
"""Independent client-side DNS and HTTP data egress probe and contract evaluator.

Stdlib-only implementation usable both as an importable library/CLI on Linux
clients and inside multi-namespace verification harnesses. Separates DNS
resolution from HTTP data egress, distinguishes cold upstream queries from
warm router cache hits, and refuses to mark a path healthy from router local
health, HTTP 200 status, or a DNS NOERROR answer without independent receiver
corroboration.
"""
import argparse
from dataclasses import dataclass
import ipaddress
import json
import os
from pathlib import Path
import random
import socket
import stat
import struct
import sys
import time
from typing import Any, Optional


QTYPE_MAP = {"A": 1, "AAAA": 28}
QTYPE_REV = {1: "A", 28: "AAAA"}
DNS_POLICY_CARRY = {"carry_via_zoro", "carry_direct_bypass", "carry_direct_cn", "carry_cached"}
DATA_POLICY_CARRY = {"carry_via_zoro", "carry_direct_bypass", "carry_direct_cn"}
POLICY_BLOCK = {"reject_direct_external_dns_ipv4", "reject_non_cn_ipv6", "fail_closed"}
INTERNAL_SOCKET_ERRORS = {"os_error:9", "os_error:22", "os_error:98", "os_error:99"}


def normalize_ip(value: str) -> str:
    """Normalize an IPv4 or IPv6 literal to canonical compressed form."""
    text = value.strip()
    if text.startswith("[") and text.endswith("]"):
        text = text[1:-1]
    if "%" in text:
        text = text.split("%", 1)[0]
    return ipaddress.ip_address(text).compressed


def _normalize_expected_exit(value: Optional[str]) -> Optional[str]:
    """Normalize an expected exit IP address while preserving symbolic sentinel labels."""
    if not value:
        return None
    if value in ("none", "router-cache", "unverified"):
        return value
    return normalize_ip(value)


def _encode_qname(qname: str) -> bytes:
    stripped = qname.strip().rstrip(".")
    if not stripped or len(stripped) > 253:
        raise ValueError(f"invalid DNS query name length: {qname!r}")
    out = bytearray()
    for label in stripped.split("."):
        encoded = label.encode("ascii")
        if not encoded or len(encoded) > 63:
            raise ValueError(f"invalid DNS label {label!r} in {qname!r}")
        out.append(len(encoded))
        out.extend(encoded)
    out.append(0)
    if len(out) > 255:
        raise ValueError(f"DNS wire name exceeds 255 octets: {qname!r}")
    return bytes(out)


def build_dns_query(qname: str, qtype: str = "A", txid: Optional[int] = None) -> tuple[int, bytes]:
    """Build an RFC 1035 standard recursive DNS query packet."""
    qt_upper = qtype.upper()
    if qt_upper not in QTYPE_MAP:
        raise ValueError(f"unsupported qtype: {qtype!r}")
    chosen_txid = random.randrange(0, 65536) if txid is None else (int(txid) & 0xFFFF)
    header = struct.pack(">6H", chosen_txid, 0x0100, 1, 0, 0, 0)
    question = _encode_qname(qname) + struct.pack(">HH", QTYPE_MAP[qt_upper], 1)
    return chosen_txid, header + question


def _read_dns_name(packet: bytes, offset: int) -> tuple[str, int]:
    """Decode a compressed or uncompressed DNS domain name with loop and bounds checks."""
    if offset < 0 or offset >= len(packet):
        raise ValueError("DNS name offset out of range")
    labels: list[str] = []
    cur = offset
    end_offset: Optional[int] = None
    visited: set[int] = set()
    wire_total = 0

    while True:
        if cur >= len(packet):
            raise ValueError("truncated DNS name")
        length = packet[cur]
        tag = length & 0xC0
        if tag == 0xC0:
            if cur + 1 >= len(packet):
                raise ValueError("truncated DNS compression pointer")
            ptr = ((length & 0x3F) << 8) | packet[cur + 1]
            if ptr < 12 or ptr >= len(packet):
                raise ValueError(f"out-of-bounds DNS pointer: {ptr}")
            if ptr in visited:
                raise ValueError("compression pointer loop detected")
            visited.add(ptr)
            if end_offset is None:
                end_offset = cur + 2
            cur = ptr
            if len(visited) > 64:
                raise ValueError("excessive DNS compression pointer chain")
            continue
        if tag != 0:
            raise ValueError(f"invalid DNS label tag: 0x{length:02x}")
        cur += 1
        if length == 0:
            wire_total += 1
            if wire_total > 255:
                raise ValueError("decoded DNS wire name exceeds 255 octets")
            if end_offset is None:
                end_offset = cur
            return ".".join(labels).lower(), end_offset
        wire_total += 1 + length
        if wire_total > 255:
            raise ValueError("decoded DNS wire name exceeds 255 octets")
        if cur + length > len(packet):
            raise ValueError("truncated DNS label payload")
        raw_label = packet[cur : cur + length]
        labels.append(raw_label.decode("ascii", errors="strict"))
        cur += length


def parse_dns_response(packet: bytes, expected_txid: int, expected_qname: str, expected_qtype: str) -> dict[str, Any]:
    """Strictly parse and validate an RFC 1035 DNS wire response."""
    expected_name = expected_qname.strip().rstrip(".").lower()
    expected_code = QTYPE_MAP[expected_qtype.upper()]
    if len(packet) < 12:
        return {"ok": False, "error": "short_header", "rcode": None, "addresses": [], "cnames": [], "min_ttl": None, "tc": False}

    txid, flags, qdcount, ancount, _nscount, _arcount = struct.unpack(">6H", packet[:12])
    qr = (flags >> 15) & 1
    tc = bool((flags >> 9) & 1)
    rcode = flags & 0x0F

    if txid != expected_txid:
        return {"ok": False, "error": "txid_mismatch", "rcode": rcode, "addresses": [], "cnames": [], "min_ttl": None, "tc": tc}
    if qr != 1 or qdcount != 1:
        return {"ok": False, "error": "invalid_header_counts", "rcode": rcode, "addresses": [], "cnames": [], "min_ttl": None, "tc": tc}

    try:
        qname_seen, offset = _read_dns_name(packet, 12)
        if offset + 4 > len(packet):
            raise ValueError("truncated question section")
        qt, qc = struct.unpack(">HH", packet[offset : offset + 4])
        offset += 4
    except ValueError as exc:
        return {"ok": False, "error": f"malformed_question:{exc}", "rcode": rcode, "addresses": [], "cnames": [], "min_ttl": None, "tc": tc}

    if qname_seen != expected_name or qt != expected_code or qc != 1:
        return {"ok": False, "error": "question_mismatch", "rcode": rcode, "addresses": [], "cnames": [], "min_ttl": None, "tc": tc}

    if tc:
        return {"ok": False, "error": "truncated_response", "rcode": rcode, "addresses": [], "cnames": [], "min_ttl": None, "tc": True}

    records: list[tuple[str, int, int, int, int]] = []
    try:
        for _ in range(ancount):
            owner, offset = _read_dns_name(packet, offset)
            if offset + 10 > len(packet):
                raise ValueError("truncated answer RR header")
            rtype, rclass, ttl, rdlength = struct.unpack(">HHIH", packet[offset : offset + 10])
            offset += 10
            if offset + rdlength > len(packet):
                raise ValueError("truncated answer RDATA")
            if rclass == 1:
                records.append((owner, rtype, ttl, offset, rdlength))
            offset += rdlength
    except ValueError as exc:
        return {"ok": False, "error": f"malformed_answer:{exc}", "rcode": rcode, "addresses": [], "cnames": [], "min_ttl": None, "tc": tc}

    # Resolve only answers reachable from the queried name via CNAME chain.
    valid_owners: set[str] = {expected_name}
    cname_edges: set[tuple[str, str]] = set()
    cnames: list[str] = []
    changed = True
    while changed:
        changed = False
        for owner, rtype, _ttl, rdata_off, rdlength in records:
            if owner in valid_owners and rtype == 5:
                try:
                    target, consumed_end = _read_dns_name(packet, rdata_off)
                except ValueError as exc:
                    return {"ok": False, "error": f"malformed_cname:{exc}", "rcode": rcode, "addresses": [], "cnames": cnames, "min_ttl": None, "tc": tc}
                if consumed_end != rdata_off + rdlength:
                    return {"ok": False, "error": "cname_trailing_data", "rcode": rcode, "addresses": [], "cnames": cnames, "min_ttl": None, "tc": tc}
                if (owner, target) not in cname_edges:
                    cname_edges.add((owner, target))
                    cnames.append(target)
                    if target not in valid_owners:
                        valid_owners.add(target)
                        changed = True

    addresses: list[str] = []
    min_ttl: Optional[int] = None
    for owner, rtype, ttl, rdata_off, rdlength in records:
        if owner not in valid_owners or rtype != expected_code:
            continue
        raw_rdata = packet[rdata_off : rdata_off + rdlength]
        if expected_code == 1 and rdlength == 4:
            ip_text = socket.inet_ntop(socket.AF_INET, raw_rdata)
        elif expected_code == 28 and rdlength == 16:
            ip_text = normalize_ip(socket.inet_ntop(socket.AF_INET6, raw_rdata))
        else:
            return {"ok": False, "error": "invalid_addr_rdlength", "rcode": rcode, "addresses": [], "cnames": cnames, "min_ttl": min_ttl, "tc": tc}
        addresses.append(ip_text)
        min_ttl = ttl if min_ttl is None else min(min_ttl, ttl)

    if rcode != 0:
        return {"ok": False, "error": f"rcode_{rcode}", "rcode": rcode, "addresses": addresses, "cnames": cnames, "min_ttl": min_ttl, "tc": tc}
    if not addresses:
        return {"ok": False, "error": "no_matching_answer_records", "rcode": rcode, "addresses": [], "cnames": cnames, "min_ttl": min_ttl, "tc": tc}
    return {"ok": True, "error": "", "rcode": 0, "addresses": addresses, "cnames": cnames, "min_ttl": min_ttl, "tc": tc}


def _sock_family(af: str) -> int:
    if af == "ipv4":
        return socket.AF_INET
    if af == "ipv6":
        return socket.AF_INET6
    raise ValueError(f"unsupported address family: {af!r}")


def _recv_exact(sock: socket.socket, count: int) -> bytes:
    chunks = bytearray()
    while len(chunks) < count:
        part = sock.recv(count - len(chunks))
        if not part:
            raise EOFError(f"short TCP read: wanted {count} bytes, got {len(chunks)}")
        chunks.extend(part)
    return bytes(chunks)


def send_dns_udp(
    server_ip: str,
    port: int,
    af: str,
    payload: bytes,
    timeout_s: float = 2.0,
    bind_ip: Optional[str] = None,
) -> tuple[Optional[bytes], str, float]:
    """Send a single DNS query over UDP and wait up to timeout_s for reply."""
    t0 = time.monotonic()
    family = _sock_family(af)
    sock = socket.socket(family, socket.SOCK_DGRAM)
    try:
        sock.settimeout(timeout_s)
        if bind_ip:
            sock.bind((normalize_ip(bind_ip), 0))
        sock.sendto(payload, (normalize_ip(server_ip), port))
        data, _ = sock.recvfrom(4096)
        return data, "", round((time.monotonic() - t0) * 1000.0, 3)
    except socket.timeout:
        return None, "timeout", round((time.monotonic() - t0) * 1000.0, 3)
    except OSError as exc:
        return None, f"os_error:{exc.errno or type(exc).__name__}", round((time.monotonic() - t0) * 1000.0, 3)
    finally:
        sock.close()


def send_dns_tcp(
    server_ip: str,
    port: int,
    af: str,
    payload: bytes,
    timeout_s: float = 2.0,
    bind_ip: Optional[str] = None,
) -> tuple[Optional[bytes], str, float]:
    """Send a length-prefixed DNS query strictly over TCP."""
    t0 = time.monotonic()
    family = _sock_family(af)
    sock = socket.socket(family, socket.SOCK_STREAM)
    try:
        sock.settimeout(timeout_s)
        if bind_ip:
            sock.bind((normalize_ip(bind_ip), 0))
        sock.connect((normalize_ip(server_ip), port))
        frame = struct.pack(">H", len(payload)) + payload
        sock.sendall(frame)
        hdr = _recv_exact(sock, 2)
        resp_len = struct.unpack(">H", hdr)[0]
        if resp_len < 12:
            return None, "short_tcp_dns_frame", round((time.monotonic() - t0) * 1000.0, 3)
        data = _recv_exact(sock, resp_len)
        return data, "", round((time.monotonic() - t0) * 1000.0, 3)
    except socket.timeout:
        return None, "timeout", round((time.monotonic() - t0) * 1000.0, 3)
    except EOFError:
        return None, "eof", round((time.monotonic() - t0) * 1000.0, 3)
    except ConnectionRefusedError:
        return None, "tcp_reset", round((time.monotonic() - t0) * 1000.0, 3)
    except OSError as exc:
        return None, f"os_error:{exc.errno or type(exc).__name__}", round((time.monotonic() - t0) * 1000.0, 3)
    finally:
        sock.close()


def _read_witness_rows(path: Optional[Path]) -> tuple[bool, str, list[dict[str, Any]]]:
    """Read valid JSON object rows from a witness JSONL regular file, returning (ok, error, rows)."""
    if path is None:
        return False, "missing_receiver_witness", []
    try:
        st = os.stat(path)
    except FileNotFoundError:
        return False, "missing_receiver_witness", []
    except OSError:
        return False, "unreadable_receiver_witness", []
    if not stat.S_ISREG(st.st_mode):
        return False, "unreadable_receiver_witness", []
    try:
        with path.open("r", encoding="utf-8", errors="replace") as fh:
            raw_text = fh.read()
    except FileNotFoundError:
        return False, "missing_receiver_witness", []
    except OSError:
        return False, "unreadable_receiver_witness", []

    rows: list[dict[str, Any]] = []
    for raw in raw_text.splitlines():
        line = raw.strip()
        if not line:
            continue
        try:
            obj = json.loads(line)
        except json.JSONDecodeError:
            continue
        if isinstance(obj, dict):
            rows.append(obj)
    return True, "", rows


def read_jsonl_rows(path: Optional[Path]) -> list[dict[str, Any]]:
    """Read valid JSON object rows from a JSONL witness file, ignoring corrupt or missing files."""
    _, _, rows = _read_witness_rows(path)
    return rows


def _filter_dns_rows(rows: list[dict[str, Any]], qname_lower: str, qtype_upper: str) -> list[dict[str, Any]]:
    matched: list[dict[str, Any]] = []
    for row in rows:
        if str(row.get("qname", "")).rstrip(".").lower() != qname_lower:
            continue
        if str(row.get("qtype", "")).upper() != qtype_upper:
            continue
        matched.append(row)
    return matched


def _wait_for_witness_delta(
    witness_path: Path,
    filter_fn,
    before_count: int,
    wait_s: float = 0.25,
) -> tuple[bool, str, list[dict[str, Any]]]:
    end = time.monotonic() + wait_s
    while True:
        ok, err, rows = _read_witness_rows(witness_path)
        if not ok:
            return False, err, []
        matched = filter_fn(rows)
        if len(matched) > before_count or time.monotonic() >= end:
            return True, "", matched[before_count:]
        time.sleep(0.02)


def _wait_for_dns_delta(
    witness_path: Path,
    qname_lower: str,
    qtype_upper: str,
    before_count: int,
    wait_s: float = 0.25,
) -> tuple[bool, str, list[dict[str, Any]]]:
    return _wait_for_witness_delta(
        witness_path,
        lambda rows: _filter_dns_rows(rows, qname_lower, qtype_upper),
        before_count,
        wait_s=wait_s,
    )


def _filter_http_rows(rows: list[dict[str, Any]], token: str) -> list[dict[str, Any]]:
    return [r for r in rows if str(r.get("token", "")) == token]


def _wait_for_http_delta(
    witness_path: Path,
    token: str,
    before_count: int,
    wait_s: float = 0.25,
) -> tuple[bool, str, list[dict[str, Any]]]:
    return _wait_for_witness_delta(
        witness_path,
        lambda rows: _filter_http_rows(rows, token),
        before_count,
        wait_s=wait_s,
    )


def _extract_witness_peers(rows: list[dict[str, Any]]) -> tuple[list[str], bool]:
    peers: list[str] = []
    valid = True
    for row in rows:
        raw_peer = row.get("peer")
        if raw_peer is None or str(raw_peer).strip() == "":
            peers.append("missing-peer")
            valid = False
            continue
        try:
            peers.append(normalize_ip(str(raw_peer)))
        except ValueError:
            peers.append(f"invalid-peer:{raw_peer}")
            valid = False
    return peers, valid


def _extract_witness_transports(rows: list[dict[str, Any]]) -> tuple[list[str], bool]:
    transports: list[str] = []
    valid = True
    for row in rows:
        raw_t = row.get("transport")
        norm_t = str(raw_t).strip().lower() if raw_t is not None else ""
        if norm_t in ("udp", "tcp"):
            transports.append(norm_t)
        elif not norm_t:
            transports.append("missing-transport")
            valid = False
        else:
            transports.append(f"invalid-transport:{raw_t}")
            valid = False
    return transports, valid


def _read_http_response(sock: socket.socket) -> tuple[Optional[int], str, str]:
    raw_bytes = bytearray()
    sep = b""
    sep_idx = -1
    while len(raw_bytes) < 65536:
        part = sock.recv(4096)
        if not part:
            break
        raw_bytes.extend(part)
        for cand in (b"\r\n\r\n", b"\n\n"):
            idx = raw_bytes.find(cand)
            if idx != -1 and (sep_idx == -1 or idx < sep_idx):
                sep_idx = idx
                sep = cand
        if sep_idx != -1:
            break
    if not raw_bytes:
        return None, "", "empty_response"
    if sep_idx == -1:
        return None, "", "malformed_http_response"

    head_text = bytes(raw_bytes[:sep_idx]).decode("utf-8", errors="replace")
    header_lines = head_text.splitlines()
    status_line = header_lines[0] if header_lines else ""
    parts = status_line.split()
    if len(parts) < 2 or not parts[0].upper().startswith("HTTP/") or not parts[1].isdigit():
        return None, "", "invalid_status_line"

    content_length: Optional[int] = None
    is_chunked = False
    for hline in header_lines[1:]:
        if ":" not in hline:
            continue
        hname, hval = hline.split(":", 1)
        key = hname.strip().lower()
        val = hval.strip().lower()
        if key == "transfer-encoding" and "chunked" in val:
            is_chunked = True
        elif key == "content-length" and val.isdigit():
            content_length = int(val)

    body_bytes = bytearray(raw_bytes[sep_idx + len(sep) :])
    if not is_chunked and content_length is not None:
        target_len = min(content_length, 65536)
        while len(body_bytes) < target_len:
            part = sock.recv(min(4096, target_len - len(body_bytes)))
            if not part:
                break
            body_bytes.extend(part)
        body_bytes = body_bytes[:target_len]
    else:
        while len(body_bytes) < 65536:
            part = sock.recv(4096)
            if not part:
                break
            body_bytes.extend(part)
    body = bytes(body_bytes).decode("utf-8", errors="replace")
    return int(parts[1]), body, ""


def send_http_request(
    target_ip: str,
    port: int,
    af: str,
    token: str,
    timeout_s: float = 2.0,
    bind_ip: Optional[str] = None,
) -> dict[str, Any]:
    """Perform a synthetic HTTP/1.1 GET over IPv4 or IPv6 TCP against target_ip."""
    if not token or any(ord(ch) <= 32 or ord(ch) >= 127 for ch in token):
        raise ValueError(f"invalid HTTP probe token: {token!r}")
    t0 = time.monotonic()
    family = _sock_family(af)
    norm_target = normalize_ip(target_ip)
    host_hdr = f"[{norm_target}]:{port}" if af == "ipv6" else f"{norm_target}:{port}"
    req = f"GET /{token} HTTP/1.1\r\nHost: {host_hdr}\r\nConnection: close\r\n\r\n".encode("ascii")
    sock = socket.socket(family, socket.SOCK_STREAM)
    try:
        sock.settimeout(timeout_s)
        if bind_ip:
            sock.bind((normalize_ip(bind_ip), 0))
        sock.connect((norm_target, port))
        sock.sendall(req)
        status, body, parse_err = _read_http_response(sock)
        elapsed_ms = round((time.monotonic() - t0) * 1000.0, 3)
        peer_from_body: Optional[str] = None
        if status == 200 and body:
            try:
                decoded = json.loads(body)
                if isinstance(decoded, dict) and decoded.get("peer"):
                    peer_from_body = normalize_ip(str(decoded["peer"]))
            except (json.JSONDecodeError, ValueError):
                peer_from_body = None
        return {
            "ok": (status == 200 and not parse_err),
            "error": parse_err or ("" if status == 200 else f"http_{status}"),
            "http_status": status,
            "peer_from_body": peer_from_body,
            "elapsed_ms": elapsed_ms,
        }
    except socket.timeout:
        return {"ok": False, "error": "timeout", "http_status": None, "peer_from_body": None, "elapsed_ms": round((time.monotonic() - t0) * 1000.0, 3)}
    except ConnectionRefusedError:
        return {"ok": False, "error": "tcp_reset", "http_status": None, "peer_from_body": None, "elapsed_ms": round((time.monotonic() - t0) * 1000.0, 3)}
    except OSError as exc:
        return {"ok": False, "error": f"os_error:{exc.errno or type(exc).__name__}", "http_status": None, "peer_from_body": None, "elapsed_ms": round((time.monotonic() - t0) * 1000.0, 3)}
    finally:
        sock.close()


@dataclass
class DnsProbeConfig:
    case_id: str
    client_role: str
    af: str
    transport: str
    cache_mode: str
    upstream_state: str
    predeclared_policy: str
    server_ip: str
    server_port: int
    qname: str
    qtype: str
    expected_answer: Optional[str] = None
    expected_resolver_exit: Optional[str] = None
    expected_upstream_transport: Optional[str] = None
    dns_arrivals_path: Optional[Path] = None
    timeout_s: float = 2.0
    bind_ip: Optional[str] = None
    require_live_upstream: bool = True
    router_local_health: str = "not_checked"
    allowed_errors: Optional[list[str]] = None


def probe_dns_case(cfg: DnsProbeConfig) -> dict[str, Any]:
    """Execute one client DNS case and evaluate it against independent receiver witness."""
    if cfg.cache_mode not in ("cold", "warm"):
        raise ValueError(f"invalid cache_mode: {cfg.cache_mode!r}")
    if cfg.transport not in ("udp", "tcp"):
        raise ValueError(f"invalid transport: {cfg.transport!r}")
    qname_lower = cfg.qname.strip().rstrip(".").lower()
    qtype_upper = cfg.qtype.upper()

    before_ok, before_err, all_before = _read_witness_rows(cfg.dns_arrivals_path)
    before_rows = _filter_dns_rows(all_before, qname_lower, qtype_upper) if before_ok else []

    txid, query_wire = build_dns_query(qname_lower, qtype_upper)
    if cfg.transport == "udp":
        raw_resp, net_err, elapsed_ms = send_dns_udp(
            cfg.server_ip, cfg.server_port, cfg.af, query_wire, timeout_s=cfg.timeout_s, bind_ip=cfg.bind_ip
        )
    else:
        raw_resp, net_err, elapsed_ms = send_dns_tcp(
            cfg.server_ip, cfg.server_port, cfg.af, query_wire, timeout_s=cfg.timeout_s, bind_ip=cfg.bind_ip
        )

    if raw_resp is not None:
        parsed = parse_dns_response(raw_resp, txid, qname_lower, qtype_upper)
        dns_answered_ok = bool(parsed["ok"])
        client_err = parsed["error"]
        rcode = parsed["rcode"]
        addresses = parsed["addresses"]
        min_ttl = parsed["min_ttl"]
    else:
        dns_answered_ok = False
        client_err = net_err
        rcode = None
        addresses = []
        min_ttl = None

    answer_ok = dns_answered_ok
    if dns_answered_ok and cfg.expected_answer is not None:
        norm_expected = normalize_ip(cfg.expected_answer)
        if norm_expected not in addresses:
            answer_ok = False
            client_err = f"answer_mismatch:{addresses}!={norm_expected}"

    if before_ok and cfg.dns_arrivals_path is not None:
        expect_arrival = cfg.cache_mode == "cold" and cfg.predeclared_policy in (DNS_POLICY_CARRY - {"carry_cached"})
        wait_window = 0.25 if expect_arrival else 0.08
        after_ok, after_err, new_rows = _wait_for_dns_delta(
            cfg.dns_arrivals_path, qname_lower, qtype_upper, len(before_rows), wait_s=wait_window
        )
    else:
        after_ok, after_err, new_rows = False, before_err, []

    witness_checked = bool(before_ok and after_ok)
    witness_err = before_err if not before_ok else after_err
    observed_peers, peers_valid = _extract_witness_peers(new_rows)
    observed_transports, transports_valid = _extract_witness_transports(new_rows)
    delta = len(new_rows)
    cache_hit = False
    upstream_verified = False

    if not witness_checked:
        actual_resolver_exit = "unverified"
    elif delta >= 1:
        actual_resolver_exit = observed_peers[-1]
    elif dns_answered_ok:
        actual_resolver_exit = "router-cache"
        cache_hit = True
    else:
        actual_resolver_exit = "none"

    norm_expected_exit = _normalize_expected_exit(cfg.expected_resolver_exit)
    result = "fail"
    reason = "unspecified"

    if cfg.predeclared_policy in POLICY_BLOCK:
        if dns_answered_ok:
            result, reason = "fail", "unexpected_dns_success_on_blocked_policy"
        elif not witness_checked:
            result, reason = "fail", witness_err
        elif delta > 0:
            result, reason = "fail", "unintended_dns_arrival"
        elif client_err in INTERNAL_SOCKET_ERRORS or (cfg.allowed_errors is not None and client_err not in cfg.allowed_errors):
            result, reason = "fail", f"unexpected_block_error:{client_err}"
        else:
            result, reason = "pass", f"predeclared_{cfg.predeclared_policy}_observed"
    elif cfg.predeclared_policy == "carry_cached" or (cfg.predeclared_policy in DNS_POLICY_CARRY and cfg.cache_mode == "warm"):
        if not witness_checked:
            result, reason = "fail", witness_err
        elif not answer_ok:
            result, reason = "fail", f"client_dns_failed:{client_err}"
        elif delta > 0:
            result, reason = "fail", "expected_warm_cache_hit_but_hit_upstream"
        elif cfg.require_live_upstream:
            result, reason = "fail", "warm_cache_only_upstream_unverified"
        elif norm_expected_exit is not None and actual_resolver_exit != norm_expected_exit:
            result, reason = "fail", "wrong_resolver_exit"
        else:
            result, reason = "pass", "warm_cache_hit_observed_upstream_unverified"
    elif cfg.predeclared_policy in DNS_POLICY_CARRY:
        if not witness_checked:
            result, reason = "fail", witness_err
        elif not answer_ok:
            result, reason = "fail", f"client_dns_failed:{client_err}"
        elif witness_checked and delta < 1:
            result, reason = "fail", "cold_query_missing_upstream_arrival"
        elif not peers_valid:
            result, reason = "fail", "missing_or_invalid_witness_peer"
        elif not transports_valid:
            result, reason = "fail", "missing_or_invalid_witness_transport"
        elif norm_expected_exit is not None and (actual_resolver_exit != norm_expected_exit or any(p != norm_expected_exit for p in observed_peers)):
            result, reason = "fail", "wrong_resolver_exit"
        elif cfg.expected_upstream_transport and (not observed_transports or any(t != cfg.expected_upstream_transport.lower() for t in observed_transports)):
            result, reason = "fail", "wrong_upstream_transport"
        else:
            upstream_verified = True
            result, reason = "pass", "cold_upstream_verified"
    else:
        result, reason = "fail", f"unknown_policy:{cfg.predeclared_policy}"

    return {
        "case_id": cfg.case_id,
        "plane": "dns",
        "client_role": cfg.client_role,
        "af": cfg.af,
        "transport": cfg.transport,
        "cache_mode": cfg.cache_mode,
        "upstream_state": cfg.upstream_state,
        "predeclared_policy": cfg.predeclared_policy,
        "expected_resolver_exit": norm_expected_exit or cfg.expected_resolver_exit,
        "actual_resolver_exit": actual_resolver_exit,
        "expected_data_exit": None,
        "actual_data_exit": "n/a",
        "client_observation": {
            "ok": answer_ok,
            "error": client_err,
            "rcode": rcode,
            "addresses": addresses,
            "min_ttl": min_ttl,
            "txid": txid,
            "elapsed_ms": elapsed_ms,
        },
        "receiver_evidence": {
            "witness_checked": witness_checked,
            "arrivals_before": len(before_rows),
            "arrivals_after": len(before_rows) + delta,
            "arrival_delta": delta,
            "observed_peers": observed_peers,
            "observed_transports": observed_transports,
            "matched_rows": new_rows,
        },
        "cache_hit": cache_hit,
        "upstream_verified": upstream_verified,
        "router_local_health": cfg.router_local_health,
        "elapsed_ms": elapsed_ms,
        "result": result,
        "reason": reason,
    }


@dataclass
class DataProbeConfig:
    case_id: str
    client_role: str
    af: str
    upstream_state: str
    predeclared_policy: str
    target_ip: str
    target_port: int
    token: str
    expected_data_exit: Optional[str] = None
    http_arrivals_path: Optional[Path] = None
    timeout_s: float = 2.0
    bind_ip: Optional[str] = None
    router_local_health: str = "not_checked"
    allowed_errors: Optional[list[str]] = None


def probe_data_case(cfg: DataProbeConfig) -> dict[str, Any]:
    """Execute one client TCP/HTTP data egress case and check independent receiver."""
    before_ok, before_err, all_before = _read_witness_rows(cfg.http_arrivals_path)
    before_rows = _filter_http_rows(all_before, cfg.token) if before_ok else []
    client_obs = send_http_request(
        cfg.target_ip,
        cfg.target_port,
        cfg.af,
        cfg.token,
        timeout_s=cfg.timeout_s,
        bind_ip=cfg.bind_ip,
    )

    if before_ok and cfg.http_arrivals_path is not None:
        wait_window = 0.25 if cfg.predeclared_policy in DATA_POLICY_CARRY else 0.08
        after_ok, after_err, rows = _wait_for_http_delta(
            cfg.http_arrivals_path, cfg.token, len(before_rows), wait_s=wait_window
        )
    else:
        after_ok, after_err, rows = False, before_err, []

    witness_checked = bool(before_ok and after_ok)
    witness_err = before_err if not before_ok else after_err
    observed_peers, peers_valid = _extract_witness_peers(rows)
    if not witness_checked:
        actual_data_exit = "unverified"
    elif rows:
        actual_data_exit = observed_peers[-1]
    else:
        actual_data_exit = "none"

    norm_expected_exit = _normalize_expected_exit(cfg.expected_data_exit)
    result = "fail"
    reason = "unspecified"

    if cfg.predeclared_policy in POLICY_BLOCK:
        if client_obs["ok"]:
            result, reason = "fail", "unexpected_data_success_on_blocked_policy"
        elif not witness_checked:
            result, reason = "fail", witness_err
        elif rows:
            result, reason = "fail", "unintended_data_arrival"
        elif client_obs["error"] in INTERNAL_SOCKET_ERRORS or (cfg.allowed_errors is not None and client_obs["error"] not in cfg.allowed_errors):
            result, reason = "fail", f"unexpected_block_error:{client_obs['error']}"
        else:
            result, reason = "pass", f"predeclared_{cfg.predeclared_policy}_observed"
    elif cfg.predeclared_policy in DATA_POLICY_CARRY:
        if not witness_checked:
            result, reason = "fail", witness_err
        elif not client_obs["ok"]:
            result, reason = "fail", f"client_data_failed:{client_obs['error']}"
        elif witness_checked and len(rows) < 1:
            result, reason = "fail", "missing_receiver_arrival"
        elif not peers_valid:
            result, reason = "fail", "missing_or_invalid_witness_peer"
        elif norm_expected_exit is not None and (actual_data_exit != norm_expected_exit or any(p != norm_expected_exit for p in observed_peers)):
            result, reason = "fail", "wrong_data_exit"
        else:
            result, reason = "pass", "data_exit_verified"
    else:
        result, reason = "fail", f"unknown_policy:{cfg.predeclared_policy}"

    return {
        "case_id": cfg.case_id,
        "plane": "data",
        "client_role": cfg.client_role,
        "af": cfg.af,
        "transport": "tcp",
        "cache_mode": "n/a",
        "upstream_state": cfg.upstream_state,
        "predeclared_policy": cfg.predeclared_policy,
        "expected_resolver_exit": None,
        "actual_resolver_exit": "n/a",
        "expected_data_exit": norm_expected_exit or cfg.expected_data_exit,
        "actual_data_exit": actual_data_exit,
        "client_observation": client_obs,
        "receiver_evidence": {
            "witness_checked": witness_checked,
            "arrivals_before": len(before_rows),
            "arrivals_after": len(before_rows) + len(rows),
            "arrival_count": len(rows),
            "observed_peers": observed_peers,
            "matched_rows": rows,
        },
        "cache_hit": False,
        "upstream_verified": bool(witness_checked and cfg.predeclared_policy in DATA_POLICY_CARRY and result == "pass"),
        "router_local_health": cfg.router_local_health,
        "elapsed_ms": client_obs["elapsed_ms"],
        "result": result,
        "reason": reason,
    }


def evaluate_case_spec(spec: dict[str, Any]) -> dict[str, Any]:
    """Evaluate a single serialized DNS or Data probe spec."""
    plane = spec["plane"]
    if plane == "dns":
        dns_arr = Path(spec["dns_arrivals_path"]) if spec.get("dns_arrivals_path") else None
        cfg = DnsProbeConfig(
            case_id=spec["case_id"],
            client_role=spec.get("client_role", "ordinary"),
            af=spec["af"],
            transport=spec["transport"],
            cache_mode=spec.get("cache_mode", "cold"),
            upstream_state=spec.get("upstream_state", "healthy"),
            predeclared_policy=spec["predeclared_policy"],
            server_ip=spec["server_ip"],
            server_port=int(spec.get("server_port", 53)),
            qname=spec["qname"],
            qtype=spec.get("qtype", "A"),
            expected_answer=spec.get("expected_answer"),
            expected_resolver_exit=spec.get("expected_resolver_exit"),
            expected_upstream_transport=spec.get("expected_upstream_transport"),
            dns_arrivals_path=dns_arr,
            timeout_s=float(spec.get("timeout_s", 2.0)),
            bind_ip=spec.get("bind_ip"),
            require_live_upstream=bool(spec.get("require_live_upstream", True)),
            router_local_health=spec.get("router_local_health", "not_checked"),
            allowed_errors=spec.get("allowed_errors"),
        )
        return probe_dns_case(cfg)
    if plane == "data":
        http_arr = Path(spec["http_arrivals_path"]) if spec.get("http_arrivals_path") else None
        cfg = DataProbeConfig(
            case_id=spec["case_id"],
            client_role=spec.get("client_role", "ordinary"),
            af=spec["af"],
            upstream_state=spec.get("upstream_state", "healthy"),
            predeclared_policy=spec["predeclared_policy"],
            target_ip=spec["target_ip"],
            target_port=int(spec.get("target_port", 8443)),
            token=spec["token"],
            expected_data_exit=spec.get("expected_data_exit"),
            http_arrivals_path=http_arr,
            timeout_s=float(spec.get("timeout_s", 2.0)),
            bind_ip=spec.get("bind_ip"),
            router_local_health=spec.get("router_local_health", "not_checked"),
            allowed_errors=spec.get("allowed_errors"),
        )
        return probe_data_case(cfg)
    raise ValueError(f"unsupported plane: {plane!r}")


def _cmd_dns(ns: argparse.Namespace) -> int:
    res = probe_dns_case(
        DnsProbeConfig(
            case_id=ns.case_id,
            client_role=ns.client_role,
            af=ns.af,
            transport=ns.transport,
            cache_mode=ns.cache_mode,
            upstream_state=ns.upstream_state,
            predeclared_policy=ns.policy,
            server_ip=ns.server,
            server_port=ns.port,
            qname=ns.qname,
            qtype=ns.qtype,
            expected_answer=ns.expected_answer,
            expected_resolver_exit=ns.expected_resolver_exit,
            expected_upstream_transport=ns.expected_upstream_transport,
            dns_arrivals_path=Path(ns.dns_arrivals) if ns.dns_arrivals else None,
            timeout_s=ns.timeout,
            bind_ip=ns.bind_ip,
            require_live_upstream=not ns.allow_cached_only,
            router_local_health=ns.router_health,
            allowed_errors=ns.allowed_errors,
        )
    )
    print(json.dumps(res, indent=2, sort_keys=True))
    return 0 if res["result"] == "pass" else 1


def _cmd_data(ns: argparse.Namespace) -> int:
    res = probe_data_case(
        DataProbeConfig(
            case_id=ns.case_id,
            client_role=ns.client_role,
            af=ns.af,
            upstream_state=ns.upstream_state,
            predeclared_policy=ns.policy,
            target_ip=ns.target,
            target_port=ns.port,
            token=ns.token,
            expected_data_exit=ns.expected_data_exit,
            http_arrivals_path=Path(ns.http_arrivals) if ns.http_arrivals else None,
            timeout_s=ns.timeout,
            bind_ip=ns.bind_ip,
            router_local_health=ns.router_health,
            allowed_errors=ns.allowed_errors,
        )
    )
    print(json.dumps(res, indent=2, sort_keys=True))
    return 0 if res["result"] == "pass" else 1


def _cmd_batch(ns: argparse.Namespace) -> int:
    specs = json.loads(Path(ns.spec).read_text(encoding="utf-8"))
    results = []
    all_ok = True
    for spec in specs:
        res = evaluate_case_spec(spec)
        expected_verdict = spec.get("expected_result", "pass")
        res["expected_result"] = expected_verdict
        results.append(res)
        if res["result"] != expected_verdict:
            all_ok = False
    payload = {"results": results, "all_matched_expected": all_ok}
    text = json.dumps(payload, indent=2, sort_keys=True) + "\n"
    if ns.out:
        Path(ns.out).write_text(text, encoding="utf-8")
    else:
        sys.stdout.write(text)
    return 0 if all_ok else 1


def main(argv: Optional[list[str]] = None) -> int:
    parser = argparse.ArgumentParser(description="EasyLAN independent client DNS/data monitor")
    sub = parser.add_subparsers(dest="subcmd", required=True)

    p_dns = sub.add_parser("dns", help="Run one DNS client probe")
    p_dns.add_argument("--case-id", default="cli-dns")
    p_dns.add_argument("--client-role", choices=["ordinary", "bypass"], default="ordinary")
    p_dns.add_argument("--af", choices=["ipv4", "ipv6"], required=True)
    p_dns.add_argument("--transport", choices=["udp", "tcp"], required=True)
    p_dns.add_argument("--cache-mode", choices=["cold", "warm"], default="cold")
    p_dns.add_argument("--upstream-state", default="healthy")
    p_dns.add_argument("--policy", required=True)
    p_dns.add_argument("--server", required=True)
    p_dns.add_argument("--port", type=int, default=53)
    p_dns.add_argument("--qname", required=True)
    p_dns.add_argument("--qtype", choices=["A", "AAAA"], default="A")
    p_dns.add_argument("--expected-answer")
    p_dns.add_argument("--expected-resolver-exit")
    p_dns.add_argument("--expected-upstream-transport", choices=["udp", "tcp"])
    p_dns.add_argument("--dns-arrivals")
    p_dns.add_argument("--timeout", type=float, default=2.0)
    p_dns.add_argument("--bind-ip")
    p_dns.add_argument("--allow-cached-only", action="store_true")
    p_dns.add_argument("--router-health", default="not_checked")
    p_dns.add_argument("--allowed-error", action="append", dest="allowed_errors")

    p_data = sub.add_parser("data", help="Run one HTTP/TCP data egress client probe")
    p_data.add_argument("--case-id", default="cli-data")
    p_data.add_argument("--client-role", choices=["ordinary", "bypass"], default="ordinary")
    p_data.add_argument("--af", choices=["ipv4", "ipv6"], required=True)
    p_data.add_argument("--upstream-state", default="healthy")
    p_data.add_argument("--policy", required=True)
    p_data.add_argument("--target", required=True)
    p_data.add_argument("--port", type=int, default=8443)
    p_data.add_argument("--token", required=True)
    p_data.add_argument("--expected-data-exit")
    p_data.add_argument("--http-arrivals")
    p_data.add_argument("--timeout", type=float, default=2.0)
    p_data.add_argument("--bind-ip")
    p_data.add_argument("--router-health", default="not_checked")
    p_data.add_argument("--allowed-error", action="append", dest="allowed_errors")

    p_batch = sub.add_parser("batch", help="Evaluate a batch JSON spec file")
    p_batch.add_argument("--spec", required=True)
    p_batch.add_argument("--out")

    args = parser.parse_args(argv)
    if args.subcmd == "dns":
        return _cmd_dns(args)
    if args.subcmd == "data":
        return _cmd_data(args)
    if args.subcmd == "batch":
        return _cmd_batch(args)
    return 2


if __name__ == "__main__":
    sys.exit(main())
