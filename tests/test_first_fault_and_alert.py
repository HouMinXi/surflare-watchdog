#!/usr/bin/env python3
"""Unit and wiring tests for first-fault capture and alert hardening."""

from concurrent.futures import ThreadPoolExecutor
import hashlib
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import tempfile
import threading
import time
import unittest
from urllib.parse import parse_qs


ROOT = Path(__file__).resolve().parent.parent
WATCHDOG = Path(os.environ.get("FIRST_FAULT_WATCHDOG", str(ROOT / "surflare_watchdog.sh"))).resolve()


def run_watchdog_bash(body: str, env_overrides: dict[str, str] | None = None, umask_val: int = 0o022) -> subprocess.CompletedProcess[str]:
    script = f"""set -u
_SOURCE_ONLY=1
. "{WATCHDOG}"
umask {umask_val:03o}
{body}
"""
    env = {"PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", "LC_ALL": "C"}
    if env_overrides:
        env.update(env_overrides)
    return subprocess.run(["/bin/bash", "-c", script], capture_output=True, text=True, env=env, timeout=25)


class _RecordingServer:
    def __init__(self, handler_fn):
        self.requests: list[dict] = []
        self.lock = threading.Lock()
        outer = self

        class Handler(BaseHTTPRequestHandler):
            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                raw = self.rfile.read(length) if length > 0 else b""
                with outer.lock:
                    idx = len(outer.requests)
                    req = {
                        "idx": idx,
                        "path": self.path,
                        "headers": {k.lower(): v for k, v in self.headers.items()},
                        "body": raw.decode("utf-8", errors="replace"),
                    }
                    outer.requests.append(req)
                status, payload = handler_fn(req)
                data = json.dumps(payload).encode("utf-8") if isinstance(payload, dict) else payload.encode("utf-8")
                self.send_response(status)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(data)))
                self.end_headers()
                self.wfile.write(data)

            def log_message(self, fmt, *args):
                pass

        self.httpd = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.httpd.server_address[1]
        self.thread = threading.Thread(target=self.httpd.serve_forever, daemon=True)

    def __enter__(self):
        self.thread.start()
        return self

    def __exit__(self, exc_type, exc, tb):
        self.httpd.shutdown()
        self.httpd.server_close()


class FirstFaultAndAlertTests(unittest.TestCase):
    def setUp(self) -> None:
        self.tmp = Path(tempfile.mkdtemp(prefix="ff-unit-"))
        self.addCleanup(shutil.rmtree, self.tmp, True)

    def test_deliver_alert_json_noproxy_sc_code_and_concurrent_cap(self) -> None:
        bridge_mode = {"mode": "ok"}
        sc_mode = {"mode": "ok"}

        def bridge_handler(req):
            m = bridge_mode["mode"]
            if m == "ok":
                return 200, {"status": "ok"}
            if m == "suppressed":
                return 200, {"status": "suppressed", "key": "test", "suppressed_count": 1}
            if m == "empty_200":
                return 200, ""
            if m == "bad_payload":
                return 200, {"error": "gateway down"}
            return 502, {"status": "error", "message": "upstream 502"}

        def sc_handler(req):
            if sc_mode["mode"] == "api_error":
                return 200, {"code": 40001, "message": "invalid sendkey"}
            if sc_mode["mode"] == "neg_code":
                return 200, {"code": -1, "message": "negative code"}
            if sc_mode["mode"] == "neg_errno":
                return 200, {"errno": -2, "errmsg": "negative errno"}
            if sc_mode["mode"] == "html_200":
                return 200, "<html><head><title>502 Captive</title></head></html>"
            if sc_mode["mode"] == "empty_200":
                return 200, ""
            if sc_mode["mode"] == "missing_zero":
                return 200, {"message": "ambiguous ok without zero status"}
            if sc_mode["mode"] == "errno_zero":
                return 200, {"errno": 0, "errmsg": "success"}
            return 200, {"code": 0, "data": {"pushid": "1"}}

        with _RecordingServer(bridge_handler) as br, _RecordingServer(sc_handler) as sc:
            tok = self.tmp / "bridge.tok"
            tok.write_text("tok-secret\n", encoding="utf-8")
            conf = self.tmp / "wechat.conf"
            conf.write_text('SENDKEY="SCT_TEST_KEY"\n', encoding="utf-8")
            sc_count = self.tmp / "sc_count"
            base_env = {
                "ALERT_BRIDGE_URL": f"http://127.0.0.1:{br.port}/alert",
                "ALERT_BRIDGE_TOKEN_FILE": str(tok),
                "ALERT_BRIDGE_TIMEOUT": "3",
                "ALERT_WECHAT_CONF": str(conf),
                "SERVERCHAN_COUNT_FILE": str(sc_count),
                "SERVERCHAN_URL_BASE": f"http://127.0.0.1:{sc.port}",
                "SERVERCHAN_TIMEOUT": "3",
                "SERVERCHAN_DAILY_CAP": "3",
                # Poisoned proxies must never intercept independent alert routes.
                "HTTP_PROXY": "http://127.0.0.1:9",
                "HTTPS_PROXY": "http://127.0.0.1:9",
                "http_proxy": "http://127.0.0.1:9",
                "https_proxy": "http://127.0.0.1:9",
                "ALL_PROXY": "http://127.0.0.1:9",
            }

            # 1. Valid JSON escaping with backslash/quotes/CR/LF/tab despite poisoned HTTP_PROXY.
            r = run_watchdog_bash(
                r'''_deliver_alert 'title "q" \ slash' $'line1\tcol2\r\nline2 "quoted" \\ end' 'yes' 'fault:esc' ''',
                base_env,
            )
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(len(br.requests), 1)
            self.assertEqual(len(sc.requests), 0)
            payload = json.loads(br.requests[0]["body"])
            self.assertEqual(payload["title"], 'title "q" \\ slash')
            self.assertEqual(payload["body"], 'line1 col2\nline2 "quoted" \\ end')
            self.assertEqual(payload["class"], "fault:esc")

            # 2. Bridge "suppressed" status succeeds without touching ServerChan.
            bridge_mode["mode"] = "suppressed"
            r = run_watchdog_bash('_deliver_alert "deduped" "body" "yes" "fault:x"', base_env)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(len(sc.requests), 0)

            # 2b. Empty HTTP 200 bridge body is rejected and falls back to ServerChan.
            bridge_mode["mode"] = "empty_200"
            r = run_watchdog_bash('_deliver_alert "empty-bridge" "empty 200 test" "yes" "fault:eb"', base_env)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(len(sc.requests), 1)
            self.assertEqual(sc_count.read_text(encoding="utf-8").split()[0], "1")
            sc_count.unlink()
            sc.requests.clear()

            # 3. Unexpected 200 payload from bridge triggers ServerChan fallback.
            bridge_mode["mode"] = "bad_payload"
            r = run_watchdog_bash('_deliver_alert "fallback" "bad payload test" "yes" "fault:bad"', base_env)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(len(sc.requests), 1)
            self.assertIn("/SCT_TEST_KEY.send", sc.requests[0]["path"])
            self.assertEqual(sc_count.read_text(encoding="utf-8").split()[0], "1")
            self.assertEqual(stat.S_IMODE(sc_count.stat().st_mode), 0o600)

            # 4. ServerChan HTTP 200 with non-zero code/errno, HTML, empty body, or missing zero status fails + rolls back quota.
            bridge_mode["mode"] = "fail"
            for bad_mode in ("api_error", "neg_code", "neg_errno", "html_200", "empty_200", "missing_zero"):
                sc_mode["mode"] = bad_mode
                r = run_watchdog_bash(f'_deliver_alert "err-{bad_mode}" "must fail" "yes" "fault:{bad_mode}"', base_env)
                self.assertNotEqual(r.returncode, 0, bad_mode)
                self.assertEqual(sc_count.read_text(encoding="utf-8").split()[0], "1", bad_mode)

            # Legacy ServerChan errno:0 succeeds and consumes quota.
            sc_mode["mode"] = "errno_zero"
            r = run_watchdog_bash('_deliver_alert "legacy-ok" "errno zero ok" "yes" "fault:ez"', base_env)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(sc_count.read_text(encoding="utf-8").split()[0], "2")

            # Leading-zero corrupted counter ("08 <today>") parses safely in base-10 without bash octal errors.
            today = time.strftime("%Y-%m-%d")
            sc_count.write_text(f"08 {today}\n", encoding="utf-8")
            sc_mode["mode"] = "ok"
            r = run_watchdog_bash('_deliver_alert "octal-safe" "cap 10" "yes" "fault:oct"', dict(base_env, SERVERCHAN_DAILY_CAP="10"))
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(sc_count.read_text(encoding="utf-8").split()[0], "9")
            self.assertNotIn("value too great for base", r.stderr)

            # Symlinked sc_count target must never be overwritten (best-effort warning / zero target corruption).
            sym_sc = self.tmp / "sym_sc_count"
            victim_sc = self.tmp / "victim_sc"
            victim_sc.write_text("0 1999-01-01\n", encoding="utf-8")
            sym_sc.symlink_to(victim_sc)
            r = run_watchdog_bash('_deliver_alert "sym-sc" "must not touch symlink" "yes" "fault:sym"', dict(base_env, SERVERCHAN_COUNT_FILE=str(sym_sc)))
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(victim_sc.read_text(encoding="utf-8"), "0 1999-01-01\n")

            # Trailing-slash symlink directory for SERVERCHAN_COUNT_FILE must be stripped before -L check.
            sym_sc_dir = self.tmp / "sym_sc_dir"
            victim_sc_dir = self.tmp / "victim_sc_dir"
            victim_sc_dir.mkdir()
            sym_sc_dir.symlink_to(victim_sc_dir)
            r_sym_dir = run_watchdog_bash(
                '_deliver_alert "sym-sc-dir" "must not write lock into symlink dir" "yes" "fault:symd"',
                dict(base_env, SERVERCHAN_COUNT_FILE=f"{sym_sc_dir}///"),
            )
            self.assertEqual(r_sym_dir.returncode, 0, r_sym_dir.stderr)
            self.assertEqual(list(victim_sc_dir.iterdir()), [])

            # _sc_fallback=no, missing bridge token, and missing SENDKEY fail cleanly without calling ServerChan.
            sc.requests.clear()
            r_nofb = run_watchdog_bash('! _deliver_alert "nofb" "no fallback" "no" "fault:nf"', base_env)
            self.assertEqual(r_nofb.returncode, 0, r_nofb.stderr)
            self.assertEqual(sc.requests, [])

            r_notok = run_watchdog_bash(
                '! _deliver_alert "notok" "missing token and sendkey" "yes" "fault:nt"',
                dict(base_env, ALERT_BRIDGE_TOKEN_FILE=str(self.tmp / "absent-tok"), ALERT_WECHAT_CONF=str(self.tmp / "absent-wc")),
            )
            self.assertEqual(r_notok.returncode, 0, r_notok.stderr)
            self.assertIn("bridge token missing", r_notok.stderr)
            self.assertIn("not found", r_notok.stderr)
            self.assertEqual(sc.requests, [])

            bad_wc = self.tmp / "empty-sendkey.conf"
            bad_wc.write_text("OTHER=1\nSENDKEY=\"\"\n", encoding="utf-8")
            r_nokey = run_watchdog_bash(
                '! _deliver_alert "nokey" "empty sendkey" "yes" "fault:nk"',
                dict(base_env, ALERT_WECHAT_CONF=str(bad_wc)),
            )
            self.assertEqual(r_nokey.returncode, 0, r_nokey.stderr)
            self.assertIn("SENDKEY empty", r_nokey.stderr)
            self.assertEqual(sc.requests, [])

            # Non-flock ServerChan cap fallback must still enforce cap and persist counter.
            unlk_sc = self.tmp / "unlk_sc_count"
            sc.requests.clear()
            sc_mode["mode"] = "ok"
            r_unlk = run_watchdog_bash(
                '''
flock() { return 1; }
_deliver_alert "unlk-1" "body-1" "yes" "fault:u1" || exit 1
_deliver_alert "unlk-2" "body-2" "yes" "fault:u2" || exit 1
! _deliver_alert "unlk-3" "body-3" "yes" "fault:u3" || exit 1
''',
                dict(base_env, SERVERCHAN_COUNT_FILE=str(unlk_sc), SERVERCHAN_DAILY_CAP="2"),
            )
            self.assertEqual(r_unlk.returncode, 0, r_unlk.stderr)
            self.assertEqual(len(sc.requests), 2, sc.requests)
            self.assertEqual(unlk_sc.read_text(encoding="utf-8").split()[0], "2")
            self.assertIn("counter lock unavailable", r_unlk.stderr)

    def test_first_fault_pre_recovery_retention_clock_cap_and_guards(self) -> None:
        ff_dir = self.tmp / "ff"
        diag_file = self.tmp / "diag_state.json"
        zoro_req = self.tmp / "zoro.req"
        zoro_req.write_text("off\n", encoding="utf-8")

        bin_dir = self.tmp / "bin"
        bin_dir.mkdir()
        nft_state = self.tmp / "nft.state"
        ip_state = self.tmp / "ip.state"
        nft_state.write_text("surflare\nsw_lan_tproxy\nkillswitch\ncn_dns_direct\nfw4\nsurflare_moat\n", encoding="utf-8")
        ip_state.write_text("2\n1\n", encoding="utf-8")

        (bin_dir / "nft").write_text(
            f'''#!/bin/bash
state="{nft_state}"
if [ "${{1:-}}" = "list" ] && [ "${{2:-}}" = "table" ]; then
	grep -qx "${{4:-}}" "$state" && exit 0 || exit 1
fi
if [ "${{1:-}}" = "list" ] && [ "${{2:-}}" = "chain" ] && [ "${{4:-}}" = "fw4" ]; then
	grep -qx "fw4" "$state" && {{ echo "masquerade"; exit 0; }} || exit 1
fi
if [ "${{1:-}}" = "list" ] && [ "${{2:-}}" = "chain" ] && [ "${{4:-}}" = "sw_lan_tproxy" ]; then
	echo 'iifname "br-lan" tproxy ip to :10800'
	exit 0
fi
exit 1
''',
            encoding="utf-8",
        )
        (bin_dir / "ip").write_text(
            f'''#!/bin/bash
state="{ip_state}"
if [ "${{1:-}}" = "rule" ] && [ "${{2:-}}" = "show" ]; then
	echo "0: from all lookup local"
	echo "100: from all fwmark 0x1 lookup 100"
	echo "101: from all fwmark 0x1 lookup 100"
	exit 0
fi
if [ "${{1:-}}" = "route" ] && [ "${{2:-}}" = "show" ]; then
	if [ "${{4:-}}" = "100" ]; then
		grep -qx "1" <(head -n1 "$state") 2>/dev/null || true
		echo "default dev lo table 100"
	elif [ "${{4:-}}" = "101" ]; then
		echo "local default dev lo table 101"
	fi
	exit 0
fi
exit 0
''',
            encoding="utf-8",
        )
        (bin_dir / "nft").chmod(0o755)
        (bin_dir / "ip").chmod(0o755)

        env = {
            "PATH": f"{bin_dir}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
            "LC_ALL": "C",
            "FIRST_FAULT_DIR": str(ff_dir),
            "FIRST_FAULT_RETENTION_S": "86400",
            "FIRST_FAULT_MAX_RECORDS": "3",
            "FIRST_FAULT_LEDGER_MAX_LINES": "4",
            "DIAG_STATE_FILE": str(diag_file),
            "ZORO_STATE_FILE": str(zoro_req),
        }

        s503_f = self.tmp / "r1_503"
        perr_f = self.tmp / "r1_perr"
        s503_f.write_text("4 1700000990 1700000995\n", encoding="utf-8")
        perr_f.write_text("2 1700000990\n", encoding="utf-8")
        zoro_req.write_text("on\n", encoding="utf-8")

        # 1. Pre-recovery LOCAL_FAIL capture (including live proxy /proc/<pid>/fd + table 101 + diag/vpn) -> cleanup -> OK export.
        r1 = run_watchdog_bash(
            f'''
PLATFORM=router
STORM_503_STATE="{s503_f}"
PROXY_ERR_STATE="{perr_f}"
ZORO_STATE_FILE="{zoro_req}"
_active_node="Chicago"
_sess_node="Chicago"
_sess_exit="US"
_sess_transit="Tokyo"
_sess_connect_s=1700000100
_diag_conclusion="UPSTREAM_UNREACHABLE"
_diag_out=5
_diag_in=2
_diag_syn_out=4
_diag_syn_ack=1
_diag_sack_pct=25
_diag_rst_in=3
sleep 30 &
_fake_proxy=$!
_pids_by_comm() {{ echo "$_fake_proxy"; }}
date() {{ if [ "${{1:-}}" = "+%s" ]; then echo 1700001000; else echo "2026-11-25T00:00:00Z"; fi; }}
_capture_first_fault "LOCAL_FAIL" "vpn" "local_vpn_state_lost"
kill "$_fake_proxy" 2>/dev/null || true
wait "$_fake_proxy" 2>/dev/null || true
_pids_by_comm() {{ return 0; }}
# Simulate cleanup mutating state right after capture:
grep -vx "surflare" "{nft_state}" > "{nft_state}.new" && mv -f "{nft_state}.new" "{nft_state}"
cat <<'EOF' > "{bin_dir}/ip"
#!/bin/bash
[ "${{1:-}}" = "rule" ] && [ "${{2:-}}" = "show" ] && echo "0: from all lookup local" && exit 0
exit 0
EOF
chmod +x "{bin_dir}/ip"
_export_diag_state "LOCAL_FAIL"
# Cascade faults in unresolved episode must not overwrite first_fault or current_episode:
_capture_first_fault "TCP_BLOCK" "vpn" "cascade"
_capture_first_fault "PROXY_BROKEN" "vpn" "cascade"
# Independent plane (fw4) starts ep 2 in current_episode, leaving first_fault intact:
date() {{ if [ "${{1:-}}" = "+%s" ]; then echo 1700001060; else echo "2026-11-25T00:01:00Z"; fi; }}
_capture_first_fault "FW4_MASQUERADE_MISSING" "fw4" "srcnat_missing"
# Healthy latest-state export must NOT overwrite first_fault.json:
_export_diag_state "OK"
''',
            env,
            umask_val=0o022,
        )
        self.assertEqual(r1.returncode, 0, r1.stderr)
        pinned_p = ff_dir / "first_fault.json"
        cur_p = ff_dir / "current_episode.json"
        ledger_p = ff_dir / "incidents.jsonl"
        self.assertTrue(pinned_p.is_file())
        self.assertTrue(cur_p.is_file())
        self.assertTrue(ledger_p.is_file())
        self.assertTrue(diag_file.is_file())
        self.assertEqual(stat.S_IMODE(ff_dir.stat().st_mode), 0o700)
        self.assertEqual(stat.S_IMODE((ff_dir / "incidents").stat().st_mode), 0o700)
        self.assertEqual(stat.S_IMODE(pinned_p.stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE(ledger_p.stat().st_mode), 0o600)

        pinned = json.loads(pinned_p.read_text(encoding="utf-8"))
        self.assertEqual(pinned.get("trigger"), "LOCAL_FAIL", "FIRST_FAULT_MISSING_TRIGGER")
        self.assertEqual(pinned["plane"], "vpn")
        self.assertEqual(pinned["seq"], 1)
        self.assertTrue(pinned["proxy"]["alive"])
        self.assertGreater(pinned["proxy"]["pid"], 0)
        self.assertGreaterEqual(pinned["fd"]["count"], 3)
        self.assertGreater(pinned["fd"]["limit"], 0)
        self.assertGreaterEqual(pinned["conntrack"]["max"], 1)
        self.assertEqual(
            pinned["nftables"],
            {
                "surflare": True,
                "sw_lan_tproxy": True,
                "killswitch": True,
                "cn_dns_direct": True,
                "fw4_masquerade": True,
                "surflare_moat": True,
                "zoro_rule_present": False,
            },
        )
        self.assertEqual(pinned["routing"]["fwmark_0x1_rules"], 2)
        self.assertEqual(pinned["routing"]["table_100_routes"], 1)
        self.assertEqual(pinned["routing"]["table_101_routes"], 1)
        self.assertEqual(pinned["vpn"]["node"], "Chicago")
        self.assertEqual(pinned["vpn"]["sess_node"], "Chicago")
        self.assertEqual(pinned["vpn"]["exit"], "US")
        self.assertEqual(pinned["vpn"]["transit"], "Tokyo")
        self.assertEqual(pinned["vpn"]["sess_connect_s"], 1700000100)
        self.assertEqual(pinned["zoro"]["requested"], "on")
        self.assertEqual(
            pinned["diag"],
            {
                "conclusion": "UPSTREAM_UNREACHABLE",
                "out": 5,
                "in": 2,
                "syn_out": 4,
                "syn_ack": 1,
                "sack_pct": 25,
                "rst_in": 3,
                "503s": 4,
                "proxy_errors": 2,
            },
        )

        cur = json.loads(cur_p.read_text(encoding="utf-8"))
        self.assertEqual(cur["trigger"], "FW4_MASQUERADE_MISSING")
        self.assertEqual(cur["seq"], 2)

        latest = json.loads(diag_file.read_text(encoding="utf-8"))
        self.assertEqual(latest["vpn"]["health"], "OK")
        pinned_sha = hashlib.sha256(pinned_p.read_bytes()).hexdigest()

        # Corrupt incident without captured_epoch must be cleaned so it never steals a retention cap slot.
        corrupt_inc = ff_dir / "incidents" / "incident-corrupt.json"
        corrupt_inc.write_text('{"corrupt":true}\n', encoding="utf-8")

        # 2. Simulated daemon restart + recovery + new episode + archive cap preservation + backward clock + ledger cap.
        r2 = run_watchdog_bash(
            '''
PLATFORM=router
_NOW=1700001100
_pids_by_comm() { return 0; }
date() { if [ "${1:-}" = "+%s" ]; then echo "$_NOW"; else echo "2026-11-25T00:01:40Z"; fi; }
_resolve_first_fault_episode "vpn"
_resolve_first_fault_episode "fw4"
# Inject 3rd episode inside retention -> hits FIRST_FAULT_MAX_RECORDS=3 after writing incident 3:
_NOW=1700001200
_capture_first_fault "CN_EXIT" "vpn" "ep3"
_resolve_first_fault_episode "vpn"
# 4th episode within retention -> must NOT evict existing 3 incidents!
_NOW=1700001300
_capture_first_fault "PROBE_TIMEOUT" "vpn" "ep4_capped"
_resolve_first_fault_episode "vpn"
# Synthetic _INJECT_FAULT must NEVER write into first-fault dir:
_INJECT_FAULT=CN_EXIT _capture_first_fault "CN_EXIT" "vpn" "synthetic_ignored"
# Backward NTP clock step (clock moves BEFORE pinned 1700001000) must NOT expire first_fault.json!
_NOW=1699990000
_capture_first_fault "TCP_BLOCK" "vpn" "clock_skew"
''',
            env,
            umask_val=0o077,
        )
        self.assertEqual(r2.returncode, 0, r2.stderr)
        self.assertIn("retention cap", r2.stderr)
        self.assertIn("removing corrupt first-fault incident", r2.stderr)
        self.assertFalse(corrupt_inc.exists())
        self.assertEqual(hashlib.sha256(pinned_p.read_bytes()).hexdigest(), pinned_sha)
        incidents = sorted((ff_dir / "incidents").iterdir())
        self.assertEqual(len(incidents), 3)
        self.assertTrue(any("LOCAL_FAIL" in p.name for p in incidents))
        self.assertFalse(any("synthetic_ignored" in p.read_text(encoding="utf-8") for p in incidents))
        cur2 = json.loads(cur_p.read_text(encoding="utf-8"))
        self.assertEqual(cur2["trigger"], "TCP_BLOCK")
        ledger_lines = [json.loads(line) for line in ledger_p.read_text(encoding="utf-8").splitlines() if line.strip()]
        self.assertEqual(len(ledger_lines), 4)
        self.assertEqual([row["event"] for row in ledger_lines], ["resolved", "fault", "resolved", "fault"])
        self.assertEqual(ledger_lines[-1]["trigger"], "TCP_BLOCK")

        # 3. Leading-zero captured_epoch values ("08") do not trigger bash octal errors, and expiry past 86400s rotates.
        (ff_dir / "incidents" / "incident-08-octal.json").write_text('{"captured_epoch":08}\n', encoding="utf-8")
        r3 = run_watchdog_bash(
            '''
PLATFORM=router
_pids_by_comm() { return 0; }
date() { if [ "${1:-}" = "+%s" ]; then echo 1700100000; else echo "2026-11-26T04:00:00Z"; fi; }
_resolve_first_fault_episode "vpn"
_capture_first_fault "AUTH_EXPIRED" "vpn" "after_retention"
_resolve_first_fault_episode "vpn"
''',
            dict(env, FIRST_FAULT_LEDGER_MAX_LINES="00"),
        )
        self.assertEqual(r3.returncode, 0, r3.stderr)
        self.assertNotIn("value too great for base", r3.stderr)
        pinned_rot = json.loads(pinned_p.read_text(encoding="utf-8"))
        self.assertEqual(pinned_rot["trigger"], "AUTH_EXPIRED")
        incidents_after = sorted((ff_dir / "incidents").iterdir())
        self.assertEqual(len(incidents_after), 1)
        self.assertIn("AUTH_EXPIRED", incidents_after[0].name)
        r3_ledger = [json.loads(line) for line in ledger_p.read_text(encoding="utf-8").splitlines() if line.strip()]
        self.assertGreaterEqual(len(r3_ledger), 3)
        self.assertEqual(r3_ledger[-1]["event"], "resolved")
        self.assertEqual(r3_ledger[-2]["event"], "fault")
        self.assertEqual(r3_ledger[-2]["trigger"], "AUTH_EXPIRED")

        # 3b. Right-aligned BusyBox wc -l leading/trailing spaces normalize cleanly via _norm_uint.
        pad_dir = self.tmp / "ff_padded"
        r_pad = run_watchdog_bash(
            f'''
PLATFORM=router
FIRST_FAULT_DIR="{pad_dir}"
_pids_by_comm() {{ echo 1; }}
wc() {{ if [ "${{1:-}}" = "-l" ]; then printf '   7\\n'; else command wc "$@"; fi; }}
date() {{ if [ "${{1:-}}" = "+%s" ]; then echo 1700100010; else echo "2026-11-26T04:00:10Z"; fi; }}
_capture_first_fault "PROBE_TIMEOUT" "vpn" "padded_wc"
''',
            env,
        )
        self.assertEqual(r_pad.returncode, 0, r_pad.stderr)
        pad_snap = json.loads((pad_dir / "first_fault.json").read_text(encoding="utf-8"))
        self.assertEqual(pad_snap["fd"]["count"], 7)
        self.assertEqual(pad_snap["routing"]["table_100_routes"], 7)
        self.assertEqual(pad_snap["routing"]["table_101_routes"], 7)

        # 4. Unwritable storage (0500) warns and fails cleanly without leftover .tmp files.
        ff_dir.chmod(0o500)
        try:
            r4 = run_watchdog_bash(
                '''
PLATFORM=router
_pids_by_comm() { return 0; }
date() { if [ "${1:-}" = "+%s" ]; then echo 1700100060; else echo "2026-11-26T04:01:00Z"; fi; }
_capture_first_fault "PROXY_BROKEN" "vpn" "readonly_dir"
''',
                env,
            )
            self.assertNotEqual(r4.returncode, 0)
            self.assertIn("WARN:", r4.stderr)
            self.assertEqual([p.name for p in ff_dir.iterdir() if ".tmp." in p.name], [])
        finally:
            ff_dir.chmod(0o700)

        # 5. Symlink refusal guard (including trailing slash FIRST_FAULT_DIR=/path/to/sym/).
        sym_dir = self.tmp / "sym_ff"
        sym_victim = self.tmp / "victim"
        sym_victim.mkdir()
        sentinel = sym_victim / "sentinel"
        sentinel.write_text("keep-me\n", encoding="utf-8")
        sym_dir.symlink_to(sym_victim)
        r5 = run_watchdog_bash(
            '_capture_first_fault "LOCAL_FAIL" "vpn" "symlink_test"',
            dict(env, FIRST_FAULT_DIR=f"{sym_dir}///"),
        )
        self.assertNotEqual(r5.returncode, 0)
        self.assertIn("symlink", r5.stderr)
        self.assertEqual(sentinel.read_text(encoding="utf-8"), "keep-me\n")
        self.assertFalse((sym_victim / "first_fault.json").exists())

    def assertTraceOrder(self, trace: str, first: str, second: str, msg: str = "") -> None:
        p1 = trace.find(first)
        p2 = trace.find(second)
        self.assertGreaterEqual(p1, 0, f"missing {first!r} ({msg})\ntrace:\n{trace}")
        self.assertGreaterEqual(p2, 0, f"missing {second!r} ({msg})\ntrace:\n{trace}")
        self.assertLess(p1, p2, f"{first!r} ({p1}) not before {second!r} ({p2}) ({msg})\ntrace:\n{trace}")

    def test_main_loop_pre_recovery_and_non_ok_zoro_wiring(self) -> None:
        src = WATCHDOG.read_text(encoding="utf-8")
        loop_idx = src.find("\nwhile true; do\n")
        self.assertGreater(loop_idx, 0)
        loop_body = src[loop_idx:]
        # Replace `while true; do` .. `done` with single-iteration body driven in-process.
        inner_start = loop_body.find("\n", 1) + 1
        inner_end = loop_body.rfind("\ndone")
        self.assertGreater(inner_end, inner_start)
        single_iter = loop_body[inner_start:inner_end]
        # Strip bottom sleep wait in unit harness while preserving reconnect + _poll_zoro_monitors_once.
        tail_idx = single_iter.find("# Adaptive interval")
        self.assertGreater(tail_idx, 0)
        iter_no_sleep = single_iter[:tail_idx]

        # Ensure every onset path triggers capture before recovery/diag mutation and polls Zoro on non-OK health.
        scenarios = [
            "LOCAL_FAIL",
            "TCP_BLOCK",
            "PROXY_BROKEN_HOLD",
            "PROXY_BROKEN_RECONNECT",
            "CN_NONSTORM",
            "CN_STORM",
            "PROBE_TIMEOUT",
            "AUTH_EXPIRED",
            "EXIT_COUNTRY_BLOCKED",
            "TPROXY_503_DEGRADED",
            "WIFI_CRASH_CASCADE",
            "WIFI_CRASH_STILL",
            "WIFI_CRASH_RECOVER",
            "WIFI_CRASH_STORM",
            "RATE_LIMIT",
            "SUBSCRIPTION_SLEEP",
            "RECONNECT_ANOMALOUS",
            "CONNECT_FAILURE",
            "OK_STEADY_AND_FW4_RESOLVE",
            "SHARED_RECONNECT_RESOLVE",
        ]
        for scen in scenarios:
            with self.subTest(scen=scen):
                case_dir = self.tmp / f"case_{scen}"
                case_dir.mkdir(exist_ok=True)
                ff_dir = case_dir / "ff"
                if scen == "OK_STEADY_AND_FW4_RESOLVE":
                    ff_dir.mkdir(mode=0o700, exist_ok=True)
                    (ff_dir / "first_fault.json").write_text('{"captured_epoch":1700000900,"trigger":"PRE_SEEDED"}\n', encoding="utf-8")
                    (ff_dir / "episode.state").write_text(
                        "seq=2\nvpn_active=1\nzoro_uplink_active=0\nzoro_mode_active=0\nfw4_active=1\n",
                        encoding="utf-8",
                    )
                diag_file = case_dir / "diag.json"
                trace_log = case_dir / "trace.log"
                trace_log.write_text("", encoding="utf-8")
                auth_flag = case_dir / "auth.expired"
                sig_file = case_dir / "auth_fail_sig"
                nh_file = case_dir / "no_nh.json"
                iter_script = iter_no_sleep.replace("/run/surflare_auth_fail_signal", str(sig_file))

                if scen == "AUTH_EXPIRED":
                    auth_flag.write_text("1\n", encoding="utf-8")
                if scen == "TPROXY_503_DEGRADED":
                    nh_file.write_text('{"tproxy":{"categories":{"http_503":6}}}\n', encoding="utf-8")
                    os.utime(nh_file, (1700000950, 1700000950))

                vpn_health_val = {
                    "LOCAL_FAIL": "LOCAL_FAIL",
                    "TCP_BLOCK": "TCP_BLOCK",
                    "PROXY_BROKEN_HOLD": "PROXY_BROKEN",
                    "PROXY_BROKEN_RECONNECT": "PROXY_BROKEN",
                    "CN_NONSTORM": "CN",
                    "CN_STORM": "CN",
                    "PROBE_TIMEOUT": "",
                    "AUTH_EXPIRED": "OK",
                    "EXIT_COUNTRY_BLOCKED": "OK",
                    "TPROXY_503_DEGRADED": "OK",
                    "WIFI_CRASH_CASCADE": "OK",
                    "WIFI_CRASH_STILL": "OK",
                    "WIFI_CRASH_RECOVER": "OK",
                    "WIFI_CRASH_STORM": "OK",
                    "RATE_LIMIT": "LOCAL_FAIL",
                    "SUBSCRIPTION_SLEEP": "LOCAL_FAIL",
                    "RECONNECT_ANOMALOUS": "LOCAL_FAIL",
                    "CONNECT_FAILURE": "LOCAL_FAIL",
                    "OK_STEADY_AND_FW4_RESOLVE": "OK",
                    "SHARED_RECONNECT_RESOLVE": "LOCAL_FAIL",
                }[scen]
                pb_grace_init = "1700000000" if scen == "PROXY_BROKEN_RECONNECT" else "0"
                ecb_init = 1 if scen == "EXIT_COUNTRY_BLOCKED" else 0
                nodes_init = '("Chicago" "Miami")' if scen == "CN_NONSTORM" else '("Chicago")'
                rw_count_init = "3" if scen == "RATE_LIMIT" else "0"
                rc_init = "2" if scen in ("WIFI_CRASH_STORM", "RECONNECT_ANOMALOUS", "CONNECT_FAILURE") else "0"
                wifi_120_rc = "0" if scen.startswith("WIFI_CRASH_") else "1"
                wifi_10_rc = "0" if scen == "WIFI_CRASH_STILL" else "1"
                crash_exc_rc = "0" if scen == "WIFI_CRASH_CASCADE" else "1"
                conn_rc = "0" if scen in ("WIFI_CRASH_RECOVER", "RECONNECT_ANOMALOUS", "AUTH_EXPIRED", "SHARED_RECONNECT_RESOLVE") else "1"
                post_conn_health = "LOCAL_FAIL" if scen == "RECONNECT_ANOMALOUS" else "OK"
                fw4_check_init = "0" if scen == "OK_STEADY_AND_FW4_RESOLVE" else "1700001000"
                write_sub_sig = "1" if scen == "SUBSCRIPTION_SLEEP" else "0"

                setup = f'''
set -u
_SOURCE_ONLY=1
. "{WATCHDOG}"
PLATFORM=router
FIRST_FAULT_DIR="{ff_dir}"
DIAG_STATE_FILE="{diag_file}"
AUTH_EXPIRED_FILE="{auth_flag}"
NODE_HEALTH_FILE="{nh_file}"
STORM_503_STATE="{case_dir}/no_s503"
DNS_STUCK_FILE="{case_dir}/no_dns_stuck"
STATS_REPORT_INTERVAL=21600
FW4_CHECK_INTERVAL=300
FW4_RESTART_COOLDOWN=900
FAILBACK_THRESHOLD=3
STORM_MAX=3
RECONNECT_RATE_WINDOW=600
RECONNECT_RATE_MAX=3
TPROXY_503_ROTATE_THRESHOLD=5
NODE_HEALTH_WINDOW=600
_fw4_last_restart_ts=0
_alert_last_ts=0
_SURFLARE_PROBE_FAILS=0
_ded_pin_pending=0
_ded_pin_deadline=0
_node_idx=0
_killswitch_armed=1
_exit_country_blocked={ecb_init}
NODE_CANDIDATES={nodes_init}
_active_node="Chicago"
_sess_connect_s=1700000500
_stats_start_ts=1700000000
_stats_last_report=1700001000
_stats_reconnects=0
_stats_rotations=0
_stats_degraded=""
_upgrade_last_probe=1700001000
_fw4_last_check={fw4_check_init}
last_heartbeat=1700001000
_diag_mode=0
_cn_direct_mtime=9999999999
fail_count=0
reconnect_count={rc_init}
transient_count=0
auth_fail_count=0
_cn_consecutive=0
_healthy_consecutive=0
_reconnect_window_start=1700000900
_reconnect_window_count={rw_count_init}
_line_congested_active=0
_line_congested_since=0
_pb_grace_since={pb_grace_init}
_storm_hold_active=0
_hold_exit_node=0
_skip_reconnect_this_cycle=0
_export_diag_pending=0
_tproxy_503_cooldown_until=0
_tproxy_503_rotate_ts=0
_node_err_cooldown_until=0
_node_err_consecutive=0
_prev_active_node=""
_dwell_storm_active=0
run_health_check_now=0
_zoro_polled_this_cycle=0
BYPASS_LAN_MACS_FILE="{case_dir}/nobypass"
ZORO_STATE_FILE="{case_dir}/zoro.req"
echo "on" > "$ZORO_STATE_FILE"
TRACE="{trace_log}"
_sf_present=1
_did_connect=0
date() {{ if [ "${{1:-}}" = "+%s" ]; then echo 1700001000; else echo "2026-11-25T00:00:00Z"; fi; }}
sleep() {{
	if [ "${{1:-}}" = "3600" ]; then
		echo "EVENT:SUBSCRIPTION_SLEEP" >> "$TRACE"
	fi
}}
jq() {{ echo 6; }}
_pids_by_comm() {{ return 0; }}
log() {{ echo "LOG:$*" >> "$TRACE"; }}
_patch_surflare_self_dial_guard() {{ :; }}
_probe_active() {{ return 1; }}
_cn_domain_guard_due() {{ return 1; }}
recent_wifi_crash() {{
	if [ "${{1:-}}" = "120" ]; then return {wifi_120_rc}; fi
	if [ "${{1:-}}" = "10" ]; then return {wifi_10_rc}; fi
	return 1
}}
record_crash() {{ echo "EVENT:CRASH_RECORD" >> "$TRACE"; }}
crash_rate_exceeded() {{ return {crash_exc_rc}; }}
_reconcile_rotation_with_live_session() {{ :; }}
_maybe_retry_ded_pin() {{ :; }}
_pin_in_progress() {{ return 1; }}
_backfill_session_identity() {{ :; }}
_in_dwell_storm() {{ return 1; }}
check_vpn_health() {{
	if [ "$_did_connect" -eq 1 ]; then
		echo "{post_conn_health}"
	else
		echo "{vpn_health_val}"
	fi
}}
_remove_surflare_table() {{ _sf_present=0; echo "EVENT:REMOVE_SURFLARE" >> "$TRACE"; return 0; }}
ip() {{
	if [ "${{1:-}}" = "-6" ] || [ "${{1:-}}" = "-4" ]; then
		shift
	fi
	if [ "${{1:-}}" = "rule" ] && [ "${{2:-}}" = "show" ]; then
		[ "$_sf_present" -eq 1 ] && echo "100: from all fwmark 0x1 lookup 100"
		return 0
	fi
	if [ "${{1:-}}" = "rule" ] && [ "${{2:-}}" = "del" ]; then
		echo "EVENT:IP_RULE_DEL" >> "$TRACE"
		return 1
	fi
	return 0
}}
nft() {{
	if [ "${{1:-}}" = "list" ] && [ "${{2:-}}" = "table" ] && [ "${{4:-}}" = "surflare" ]; then
		[ "$_sf_present" -eq 1 ] && return 0 || return 1
	fi
	return 1
}}
_control_probe() {{ return 0; }}
_diagnose_tunnel_failure() {{ _diag_conclusion="UPSTREAM_UNREACHABLE"; }}
_record_disconnect() {{ echo "EVENT:RECORD_DISCONNECT" >> "$TRACE"; }}
_detect_blocked_domains() {{ :; }}
_export_diag_state() {{ echo "EVENT:EXPORT_DIAG:${{1:-}}" >> "$TRACE"; }}
_run_advisory_diagnosis() {{ :; }}
_send_diagnosis_alert() {{ :; }}
_line_congested() {{ return 1; }}
_route_updater_active() {{ return 1; }}
_send_alert() {{ :; }}
_deliver_alert() {{ :; }}
_rotate_node() {{ :; }}
_enter_storm_cooldown() {{ echo "EVENT:STORM_COOLDOWN:$1" >> "$TRACE"; }}
connect_vpn() {{
	_did_connect=1
	echo "EVENT:CONNECT_VPN auth_present=$([ -f "{auth_flag}" ] && echo 1 || echo 0)" >> "$TRACE"
	rm -f "{auth_flag}"
	if [ "{write_sub_sig}" -eq 1 ]; then
		echo "subscription" > "{sig_file}"
	fi
	return {conn_rc}
}}
_block_unreachable_doh() {{ :; }}
maybe_reprobe_transit() {{ :; }}
_manage_trace() {{ :; }}
_check_trace_alive() {{ :; }}
_run_observability_probes() {{ :; }}
_reconcile_bypass_ipv6() {{ :; }}
_sync_dns_enforce_bypass() {{ :; }}
_check_fw4_health() {{ return 0; }}
_remove_dns_fallback() {{ :; }}
_update_server_endpoint() {{ :; }}
_patch_surflare_icmp_lan() {{ :; }}
_lan_tproxy_needs_restore() {{ return 1; }}
_killswitch_needs_install() {{ return 1; }}
_ensure_gmail_smtp_ks() {{ :; }}
_ensure_surflare_control_ks() {{ :; }}
_install_cn_dns_direct() {{ :; }}
_update_killswitch_server_ips() {{ :; }}
_restore_tproxy() {{ :; }}
_update_bypass_devices() {{ :; }}
_record_connect() {{ :; }}
_start_proxy_log_monitor() {{ :; }}
start_packet_trace() {{ :; }}
stop_packet_trace() {{ :; }}
_handle_proactive_node_rotation() {{ :; }}
_zoro_uplink_alert() {{ echo "EVENT:ZORO_UPLINK:${{1:-}}" >> "$TRACE"; }}
_zoro_mode_loss_alert() {{ echo "EVENT:ZORO_MODE:${{1:-}}" >> "$TRACE"; }}
for _once in 1; do
{iter_script}
done
'''
                proc = subprocess.run(["/bin/bash", "-c", setup], capture_output=True, text=True, timeout=20)
                self.assertEqual(proc.returncode, 0, f"{scen} failed: {proc.stderr}")
                trace = trace_log.read_text(encoding="utf-8")
                ff_file = ff_dir / "first_fault.json"
                self.assertTrue(ff_file.is_file(), f"{scen} did not create {ff_file}\ntrace:\n{trace}")
                ff_data = json.loads(ff_file.read_text(encoding="utf-8"))

                if scen == "LOCAL_FAIL":
                    self.assertEqual(ff_data["trigger"], "LOCAL_FAIL")
                    self.assertTrue(ff_data["nftables"]["surflare"])
                    self.assertTraceOrder(trace, "First fault captured:", "EVENT:REMOVE_SURFLARE", scen)
                    self.assertIn("EVENT:ZORO_UPLINK:degraded", trace)
                    self.assertIn("EVENT:ZORO_MODE:degraded", trace)
                elif scen == "TCP_BLOCK":
                    self.assertEqual(ff_data["trigger"], "TCP_BLOCK")
                    self.assertTraceOrder(trace, "First fault captured:", "EVENT:RECORD_DISCONNECT", scen)
                    self.assertIn("EVENT:ZORO_UPLINK:degraded", trace)
                elif scen == "PROXY_BROKEN_HOLD":
                    self.assertEqual(ff_data["trigger"], "PROXY_BROKEN")
                    self.assertTraceOrder(trace, "First fault captured:", "EVENT:EXPORT_DIAG:PROXY_BROKEN", scen)
                    self.assertNotIn("EVENT:CONNECT_VPN", trace)
                    self.assertIn("EVENT:ZORO_UPLINK:degraded", trace)
                elif scen == "PROXY_BROKEN_RECONNECT":
                    self.assertEqual(ff_data["trigger"], "PROXY_BROKEN")
                    self.assertTraceOrder(trace, "First fault captured:", "EVENT:CONNECT_VPN", scen)
                    self.assertIn("EVENT:ZORO_UPLINK:degraded", trace)
                elif scen == "CN_NONSTORM":
                    self.assertEqual(ff_data["trigger"], "CN_EXIT")
                    self.assertTraceOrder(trace, "First fault captured:", "EVENT:EXPORT_DIAG:CN", scen)
                    self.assertNotIn("EVENT:STORM_COOLDOWN", trace)
                    self.assertEqual(trace.count("EVENT:ZORO_UPLINK:degraded"), 1)
                    self.assertEqual(trace.count("EVENT:ZORO_MODE:degraded"), 1)
                elif scen == "CN_STORM":
                    self.assertEqual(ff_data["trigger"], "CN_EXIT")
                    self.assertEqual(trace.count("EVENT:ZORO_UPLINK:degraded"), 1)
                    self.assertEqual(trace.count("EVENT:ZORO_MODE:degraded"), 1)
                    self.assertTraceOrder(trace, "EVENT:ZORO_UPLINK:degraded", "EVENT:STORM_COOLDOWN:cn-exit-all-nodes", scen)
                    self.assertTraceOrder(trace, "EVENT:ZORO_MODE:degraded", "EVENT:STORM_COOLDOWN:cn-exit-all-nodes", scen)
                elif scen == "PROBE_TIMEOUT":
                    self.assertEqual(ff_data["trigger"], "PROBE_TIMEOUT")
                    self.assertIn("EVENT:ZORO_UPLINK:degraded", trace)
                elif scen == "AUTH_EXPIRED":
                    self.assertEqual(ff_data["trigger"], "AUTH_EXPIRED")
                    self.assertTraceOrder(trace, "First fault captured:", "EVENT:CONNECT_VPN", scen)
                    self.assertTraceOrder(trace, "First fault captured:", "First-fault episode resolved: plane=vpn", scen)
                    self.assertIn("vpn_active=0", (ff_dir / "episode.state").read_text(encoding="utf-8"))
                    self.assertEqual(trace.count("EVENT:ZORO_UPLINK:"), 1)
                    self.assertEqual(trace.count("EVENT:ZORO_MODE:"), 1)
                elif scen == "OK_STEADY_AND_FW4_RESOLVE":
                    ep_txt = (ff_dir / "episode.state").read_text(encoding="utf-8")
                    self.assertIn("First-fault episode resolved: plane=vpn", trace, "OK_STEADY_VPN_NOT_RESOLVED")
                    self.assertIn("First-fault episode resolved: plane=fw4", trace, "OK_STEADY_FW4_NOT_RESOLVED")
                    self.assertIn("vpn_active=0", ep_txt)
                    self.assertIn("fw4_active=0", ep_txt)
                elif scen == "SHARED_RECONNECT_RESOLVE":
                    self.assertEqual(ff_data["trigger"], "LOCAL_FAIL")
                    self.assertTraceOrder(trace, "First fault captured:", "EVENT:CONNECT_VPN", scen)
                    self.assertTraceOrder(trace, "EVENT:CONNECT_VPN", "First-fault episode resolved: plane=vpn", scen)
                    self.assertIn("vpn_active=0", (ff_dir / "episode.state").read_text(encoding="utf-8"))
                elif scen == "EXIT_COUNTRY_BLOCKED":
                    self.assertEqual(ff_data["trigger"], "EXIT_COUNTRY_BLOCKED")
                    self.assertEqual(trace.count("EVENT:ZORO_UPLINK:"), 1)
                    self.assertEqual(trace.count("EVENT:ZORO_MODE:"), 1)
                elif scen == "TPROXY_503_DEGRADED":
                    self.assertEqual(ff_data["trigger"], "TPROXY_503_DEGRADED")
                    self.assertTraceOrder(trace, "First fault captured:", "EVENT:CONNECT_VPN", scen)
                elif scen == "WIFI_CRASH_CASCADE":
                    self.assertEqual(ff_data["trigger"], "WIFI_CRASH")
                    self.assertTraceOrder(trace, "First fault captured:", "EVENT:CRASH_RECORD", scen)
                    self.assertEqual(trace.count("EVENT:ZORO_UPLINK:degraded"), 1)
                    self.assertEqual(trace.count("EVENT:ZORO_MODE:degraded"), 1)
                    self.assertNotIn("EVENT:CONNECT_VPN", trace)
                elif scen == "WIFI_CRASH_STILL":
                    self.assertEqual(ff_data["trigger"], "WIFI_CRASH")
                    self.assertEqual(trace.count("EVENT:ZORO_UPLINK:degraded"), 1)
                    self.assertEqual(trace.count("EVENT:ZORO_MODE:degraded"), 1)
                    self.assertNotIn("EVENT:CONNECT_VPN", trace)
                elif scen == "WIFI_CRASH_RECOVER":
                    self.assertEqual(ff_data["trigger"], "WIFI_CRASH")
                    self.assertTraceOrder(trace, "First fault captured:", "EVENT:CONNECT_VPN", scen)
                    self.assertTraceOrder(trace, "EVENT:CONNECT_VPN", "First-fault episode resolved: plane=vpn", scen)
                    self.assertIn("vpn_active=0", (ff_dir / "episode.state").read_text(encoding="utf-8"))
                    self.assertEqual(trace.count("EVENT:ZORO_UPLINK:degraded"), 1)
                elif scen == "WIFI_CRASH_STORM":
                    self.assertEqual(trace.count("EVENT:ZORO_UPLINK:degraded"), 1)
                    self.assertEqual(trace.count("EVENT:ZORO_MODE:degraded"), 1)
                    self.assertTraceOrder(trace, "EVENT:ZORO_UPLINK:degraded", "EVENT:STORM_COOLDOWN:post-crash", scen)
                elif scen == "RATE_LIMIT":
                    self.assertEqual(trace.count("EVENT:ZORO_UPLINK:degraded"), 1)
                    self.assertEqual(trace.count("EVENT:ZORO_MODE:degraded"), 1)
                    self.assertTraceOrder(trace, "EVENT:ZORO_UPLINK:degraded", "EVENT:STORM_COOLDOWN:reconnect-rate-limit", scen)
                elif scen == "SUBSCRIPTION_SLEEP":
                    self.assertEqual(trace.count("EVENT:ZORO_UPLINK:degraded"), 1)
                    self.assertTraceOrder(trace, "EVENT:ZORO_UPLINK:degraded", "EVENT:SUBSCRIPTION_SLEEP", scen)
                elif scen == "RECONNECT_ANOMALOUS":
                    self.assertEqual(trace.count("EVENT:ZORO_UPLINK:degraded"), 1)
                    self.assertTraceOrder(trace, "EVENT:ZORO_UPLINK:degraded", "EVENT:STORM_COOLDOWN:reconnect-health-anomalous", scen)
                elif scen == "CONNECT_FAILURE":
                    self.assertEqual(trace.count("EVENT:ZORO_UPLINK:degraded"), 1)
                    self.assertTraceOrder(trace, "EVENT:ZORO_UPLINK:degraded", "EVENT:STORM_COOLDOWN:connect-failure", scen)

        # Verify _enter_storm_cooldown itself polls _zoro_uplink_alert & _zoro_mode_loss_alert on wake cycles.
        cool_case = self.tmp / "case_enter_storm"
        cool_case.mkdir()
        r_cool = run_watchdog_bash(
            f'''
STORM_COOLING=60
run_health_check_now=0
reconnect_count=3
_diag_server_ips=""
date() {{ echo 1700001000; }}
sleep() {{ :; }}
log() {{ :; }}
_send_alert() {{ :; }}
_tombstone_tproxy() {{ :; }}
stop_packet_trace() {{ :; }}
_remove_dns_fallback() {{ :; }}
_restore_tproxy() {{ :; }}
nft() {{ return 0; }}
surflare() {{ return 1; }}
pgrep() {{ return 0; }}
_zoro_uplink_alert() {{ echo "COOL_ZU:$1" >> "{cool_case}/trace"; }}
_zoro_mode_loss_alert() {{ echo "COOL_ZM:$1" >> "{cool_case}/trace"; }}
_enter_storm_cooldown "unit-test" 2>/dev/null || true
''',
        )
        self.assertEqual(r_cool.returncode, 0, r_cool.stderr)
        cool_trace = (cool_case / "trace").read_text(encoding="utf-8")
        self.assertIn("COOL_ZU:degraded", cool_trace)
        self.assertIn("COOL_ZM:degraded", cool_trace)

        # Also test _recover_fw4 captures BEFORE `/etc/init.d/firewall reload` and resolves when recovered.
        fw4_case = self.tmp / "case_fw4"
        fw4_case.mkdir()
        r_fw4 = run_watchdog_bash(
            f'''
PLATFORM=router
FIRST_FAULT_DIR="{fw4_case}/ff"
FW4_RESTART_COOLDOWN=300
_fw4_last_restart_ts=0
_fw4_ok=0
_trace="{fw4_case}/fw4.trace"
_pids_by_comm() {{ return 0; }}
log() {{ echo "LOG:$*" >> "$_trace"; }}
_send_alert() {{ echo "ALERT:$1" >> "$_trace"; }}
_check_fw4_health() {{ [ "$_fw4_ok" -eq 1 ]; }}
nft() {{ return 1; }}
ip() {{ return 0; }}
timeout() {{
	shift
	if [ "$1" = "/etc/init.d/firewall" ] && [ "$2" = "reload" ]; then
		echo "EVENT:FW4_RELOAD" >> "$_trace"
		_fw4_ok=1
		return 0
	fi
	return 1
}}
_recover_fw4
''',
        )
        self.assertEqual(r_fw4.returncode, 0, r_fw4.stderr)
        fw4_trace = (fw4_case / "fw4.trace").read_text(encoding="utf-8")
        self.assertIn("EVENT:FW4_RELOAD", fw4_trace)
        self.assertTrue((fw4_case / "ff" / "first_fault.json").is_file(), "FW4_CAPTURE_ABSENT_AFTER_RELOAD")
        fw4_ff = json.loads((fw4_case / "ff" / "first_fault.json").read_text(encoding="utf-8"))
        self.assertEqual(fw4_ff["trigger"], "FW4_MASQUERADE_MISSING")
        self.assertEqual(fw4_ff["plane"], "fw4")
        self.assertTraceOrder(fw4_trace, "First fault captured:", "EVENT:FW4_RELOAD", "fw4")
        self.assertIn("First-fault episode resolved: plane=fw4", fw4_trace)
        self.assertIn("fw4_active=0", (fw4_case / "ff" / "episode.state").read_text(encoding="utf-8"))

        # Test _recover_fw4 full-restart fallback when reload fails.
        fw4_rst = self.tmp / "case_fw4_restart"
        fw4_rst.mkdir()
        r_fw4_rst = run_watchdog_bash(
            f'''
PLATFORM=router
FIRST_FAULT_DIR="{fw4_rst}/ff"
FW4_RESTART_COOLDOWN=300
_fw4_last_restart_ts=0
_fw4_ok=0
_trace="{fw4_rst}/fw4.trace"
_pids_by_comm() {{ return 0; }}
log() {{ echo "LOG:$*" >> "$_trace"; }}
_send_alert() {{ echo "ALERT:$1" >> "$_trace"; }}
_check_fw4_health() {{ [ "$_fw4_ok" -eq 1 ]; }}
nft() {{ return 1; }}
ip() {{ return 0; }}
timeout() {{
	shift
	if [ "$1" = "/etc/init.d/firewall" ] && [ "$2" = "reload" ]; then
		echo "EVENT:FW4_RELOAD_FAIL" >> "$_trace"
		return 1
	fi
	if [ "$1" = "/etc/init.d/firewall" ] && [ "$2" = "restart" ]; then
		echo "EVENT:FW4_RESTART" >> "$_trace"
		_fw4_ok=1
		return 0
	fi
	return 1
}}
_recover_fw4
''',
        )
        self.assertEqual(r_fw4_rst.returncode, 0, r_fw4_rst.stderr)
        fw4_rst_trace = (fw4_rst / "fw4.trace").read_text(encoding="utf-8")
        self.assertTraceOrder(fw4_rst_trace, "First fault captured:", "EVENT:FW4_RELOAD_FAIL", "fw4_restart")
        self.assertTraceOrder(fw4_rst_trace, "EVENT:FW4_RELOAD_FAIL", "EVENT:FW4_RESTART", "fw4_restart")
        self.assertIn("First-fault episode resolved: plane=fw4", fw4_rst_trace)
        self.assertIn("fw4_active=0", (fw4_rst / "ff" / "episode.state").read_text(encoding="utf-8"))

    def test_zoro_monitors_capture_first_fault_and_resolve(self) -> None:
        canonical_rule = 'iifname "br-lan" meta nfproto ipv4 meta l4proto tcp tproxy ip to :7895 meta mark set 0x00000002 ct mark set 0x00000200 accept comment "zoro-exit"'
        zm_case = self.tmp / "case_zm"
        zu_case = self.tmp / "case_zu"
        zm_case.mkdir()
        zu_case.mkdir()
        zoro_bin = self.tmp / "zoro-exit"
        zoro_bin.write_text(
            f'''#!/bin/bash
if [ "${{1:-}}" = "status" ]; then
	if [ -f "{zm_case}/ok" ]; then
		printf 'mode=on\\ndns=ok\\nroute=ok\\norder=ok\\nxray_listening=yes\\n'
		exit 0
	fi
	printf 'mode=lost\\ndns=missing\\nroute=ok\\norder=missing\\nxray_listening=yes\\n'
	exit 1
fi
if [ "${{1:-}}" = "ensure" ]; then
	echo "EVENT:ZORO_ENSURE" >> "{zm_case}/trace"
	touch "{zm_case}/ok"
	printf 'health=repaired\\nreason=none\\n'
	exit 0
fi
exit 1
''',
            encoding="utf-8",
        )
        zoro_bin.chmod(0o755)
        r_zm = run_watchdog_bash(
            f'''
PLATFORM=router
FIRST_FAULT_DIR="{zm_case}/ff"
ZORO_STATE_FILE="{zm_case}/zoro.req"
ZORO_ALERT_STAMP_DIR="{zm_case}/stamps"
ZORO_EXIT_BIN="{zoro_bin}"
echo "on" > "$ZORO_STATE_FILE"
_pids_by_comm() {{ return 0; }}
log() {{ echo "LOG:$*" >> "{zm_case}/trace"; }}
_deliver_alert() {{ return 0; }}
_zoro_mode_loss_alert
_zoro_mode_loss_alert
[ ! -e "{zm_case}/stamps/zoro_mode_restore.stamp" ] || {{ echo "HEALTHY_LEFT_RSTAMP"; exit 1; }}
rm -f "{zm_case}/ok"
_zoro_mode_loss_alert
''',
        )
        self.assertEqual(r_zm.returncode, 0, r_zm.stdout + r_zm.stderr)
        zm_trace = (zm_case / "trace").read_text(encoding="utf-8")
        self.assertIn("EVENT:ZORO_ENSURE", zm_trace)
        self.assertTrue((zm_case / "ff" / "first_fault.json").is_file(), "MODE_CAPTURE_ABSENT_AFTER_ENSURE")
        zm_ff = json.loads((zm_case / "ff" / "first_fault.json").read_text(encoding="utf-8"))
        self.assertEqual(zm_ff["trigger"], "ZORO_MODE_LOST")
        self.assertEqual(zm_ff["plane"], "zoro_mode")
        self.assertTraceOrder(zm_trace, "First fault captured:", "EVENT:ZORO_ENSURE", "zoro_mode")
        self.assertIn("First-fault episode resolved: plane=zoro_mode", zm_trace)
        self.assertEqual(zm_trace.splitlines().count("EVENT:ZORO_ENSURE"), 2)

        r_zu = run_watchdog_bash(
            f'''
PLATFORM=router
SESSION_MODE=retired
FIRST_FAULT_DIR="{zu_case}/ff"
ZORO_STATE_FILE="{zu_case}/zoro.req"
ZORO_ALERT_STAMP_DIR="{zu_case}/stamps"
ZORO_UPLINK_INTERVAL=0
echo "on" > "$ZORO_STATE_FILE"
_pids_by_comm() {{ return 0; }}
_probe_code=000
_probe_rc=7
log() {{ echo "LOG:$*" >> "{zu_case}/trace"; }}
nft() {{
	echo '{canonical_rule}'
	return 0
}}
curl() {{
	printf '%s' "$_probe_code"
	return "$_probe_rc"
}}
_deliver_alert() {{
	echo "DELIVER:$1|$2" >> "{zu_case}/trace"
	return 0
}}
_zoro_uplink_alert
wait
_probe_code=204
_probe_rc=0
_zoro_uplink_alert
''',
        )
        self.assertEqual(r_zu.returncode, 0, r_zu.stderr)
        zu_trace = (zu_case / "trace").read_text(encoding="utf-8")
        self.assertIn("DELIVER:surflare: Zoro uplink down", zu_trace)
        self.assertTrue((zu_case / "ff" / "first_fault.json").is_file(), "UPLINK_CAPTURE_ABSENT_AFTER_DELIVERY")
        zu_ff = json.loads((zu_case / "ff" / "first_fault.json").read_text(encoding="utf-8"))
        self.assertEqual(zu_ff["trigger"], "ZORO_UPLINK_DOWN")
        self.assertEqual(zu_ff["plane"], "zoro_uplink")
        self.assertIn("SESSION_MODE=retired", zu_trace)
        self.assertIn("First-fault episode resolved: plane=zoro_uplink", zu_trace)

        # Operator running `zoro-exit off` (or rule loss for zoro_uplink) must clear active Zoro latches
        # so re-enabling Zoro later records a fresh episode instead of staying suppressed indefinitely.
        off_case = self.tmp / "case_zoro_off"
        off_case.mkdir()
        r_off = run_watchdog_bash(
            f'''
PLATFORM=router
FIRST_FAULT_DIR="{off_case}/ff"
ZORO_STATE_FILE="{off_case}/zoro.req"
ZORO_ALERT_STAMP_DIR="{off_case}/stamps"
ZORO_EXIT_BIN="{self.tmp}/nonexistent-zoro"
ZORO_UPLINK_INTERVAL=0
ZORO_UPLINK_SUPPRESS=0
ZORO_MODE_LOSS_SUPPRESS=0
ZORO_MODE_RESTORE_SUPPRESS=0
_pids_by_comm() {{ return 0; }}
_nft_rule='{canonical_rule}'
_nft_rc=0
log() {{ echo "LOG:$*" >> "{off_case}/trace"; }}
nft() {{
	[ "$_nft_rc" -eq 0 ] || return 1
	[ -n "$_nft_rule" ] && echo "$_nft_rule"
	return 0
}}
curl() {{ printf '000'; return 7; }}
_deliver_alert() {{ return 0; }}
echo "on" > "$ZORO_STATE_FILE"
_zoro_uplink_alert; wait
_zoro_mode_loss_alert; wait
grep -q '^zoro_uplink_active=1$' "{off_case}/ff/episode.state"
grep -q '^zoro_mode_active=1$' "{off_case}/ff/episode.state"
# Unreadable nft must NOT clear zoro_uplink_active:
_nft_rc=1
_zoro_uplink_alert
grep -q '^zoro_uplink_active=1$' "{off_case}/ff/episode.state"
# Rule absent clears zoro_uplink_active:
_nft_rc=0; _nft_rule=""
_zoro_uplink_alert
grep -q '^zoro_uplink_active=0$' "{off_case}/ff/episode.state"
# Re-trigger both, then operator sets zoro-exit off -> both latches clear cleanly:
_nft_rule='{canonical_rule}'
_zoro_uplink_alert; wait
grep -q '^zoro_uplink_active=1$' "{off_case}/ff/episode.state"
echo "off" > "$ZORO_STATE_FILE"
_zoro_uplink_alert
_zoro_mode_loss_alert
grep -q '^zoro_uplink_active=0$' "{off_case}/ff/episode.state"
grep -q '^zoro_mode_active=0$' "{off_case}/ff/episode.state"
# Re-enable Zoro and fail again -> fresh seq=4 (zoro_uplink) and seq=5 (zoro_mode) episodes recorded:
rm -f "{off_case}/stamps/zoro_mode_restore.stamp"
echo "on" > "$ZORO_STATE_FILE"
_zoro_uplink_alert; wait
_zoro_mode_loss_alert; wait
''',
        )
        self.assertEqual(r_off.returncode, 0, r_off.stdout + r_off.stderr)
        cur_after_off = json.loads((off_case / "ff" / "current_episode.json").read_text(encoding="utf-8"))
        self.assertEqual(cur_after_off["trigger"], "ZORO_MODE_LOST")
        self.assertEqual(cur_after_off["seq"], 5)

        # Concurrent cross-channel delivery: blocked _zoro_uplink_alert MUST NOT block _zoro_mode_loss_alert,
        # while two concurrent _zoro_mode_loss_alert workers serialize on zoro_mode_lost.stamp.lock (with suppress=0).
        conc_case = self.tmp / "case_cross_conc"
        conc_case.mkdir()
        r_conc = run_watchdog_bash(
            f'''
PLATFORM=router
FIRST_FAULT_DIR="{conc_case}/ff"
ZORO_STATE_FILE="{conc_case}/zoro.req"
ZORO_ALERT_STAMP_DIR="{conc_case}/stamps"
ZORO_EXIT_BIN="{self.tmp}/nonexistent-zoro"
ZORO_UPLINK_INTERVAL=0
ZORO_MODE_LOSS_SUPPRESS=0
echo "on" > "$ZORO_STATE_FILE"
_pids_by_comm() {{ return 0; }}
log() {{ echo "LOG:$*" >> "{conc_case}/trace"; }}
nft() {{ echo '{canonical_rule}'; return 0; }}
curl() {{ printf '000'; return 7; }}
_deliver_alert() {{
	if [ "$1" = "surflare: Zoro uplink down" ]; then
		: > "{conc_case}/zu.started"
		for _i in $(seq 1 200); do
			[ -f "{conc_case}/zm.done" ] && break
			sleep 0.02
		done
	elif [ "$1" = "surflare: Zoro primary mode lost" ]; then
		: > "{conc_case}/zm.started"
		for _i in $(seq 1 200); do
			[ -f "{conc_case}/zm.release" ] && break
			sleep 0.02
		done
	fi
	echo "DELIVER:$1" >> "{conc_case}/delivered"
	[ "$1" = "surflare: Zoro primary mode lost" ] && : > "{conc_case}/zm.done"
	return 0
}}
_zoro_uplink_alert
for _i in $(seq 1 200); do [ -f "{conc_case}/zu.started" ] && break; sleep 0.01; done
_zoro_mode_loss_alert
for _i in $(seq 1 200); do [ -f "{conc_case}/zm.started" ] && break; sleep 0.01; done
_zoro_mode_loss_alert
sleep 0.25
if [ -e "{conc_case}/stamps/zoro_mode_lost.stamp" ]; then
	echo "STAMP_BEFORE_RELEASE" >> "{conc_case}/delivered"
fi
: > "{conc_case}/zm.release"
wait
''',
        )
        self.assertEqual(r_conc.returncode, 0, r_conc.stderr)
        conc_deliv = (conc_case / "delivered").read_text(encoding="utf-8").splitlines()
        self.assertNotIn("STAMP_BEFORE_RELEASE", conc_deliv)
        self.assertEqual(conc_deliv.count("DELIVER:surflare: Zoro primary mode lost"), 1, conc_deliv)
        self.assertEqual(conc_deliv.count("DELIVER:surflare: Zoro uplink down"), 1, conc_deliv)
        self.assertTrue((conc_case / "stamps" / "zoro_mode_lost.stamp").is_file())

        # Failed _deliver_alert in _zoro_mode_loss_alert with executable zoro-exit leaves no lost stamp and
        # retries on next tick even while zoro_mode_restore.stamp throttles ensure (<300s).
        zml_retry = self.tmp / "case_zml_retry"
        zml_retry.mkdir()
        zoro_fail_bin = zml_retry / "zoro-exit"
        zoro_fail_bin.write_text(
            f'''#!/bin/bash
if [ "${{1:-}}" = "status" ]; then
	printf 'mode=lost\\ndns=ok\\nroute=ok\\norder=ok\\nxray_listening=yes\\n'
	exit 1
fi
if [ "${{1:-}}" = "ensure" ]; then
	echo "ENSURE_CALL" >> "{zml_retry}/ensure.calls"
	printf 'health=failed\\nreason=mock_fail\\n'
	exit 1
fi
exit 1
''',
            encoding="utf-8",
        )
        zoro_fail_bin.chmod(0o755)
        r_zml_retry = run_watchdog_bash(
            f'''
PLATFORM=router
FIRST_FAULT_DIR="{zml_retry}/ff"
ZORO_STATE_FILE="{zml_retry}/zoro.req"
ZORO_ALERT_STAMP_DIR="{zml_retry}/stamps"
ZORO_EXIT_BIN="{zoro_fail_bin}"
echo "on" > "$ZORO_STATE_FILE"
_pids_by_comm() {{ return 0; }}
_deliver_rc=1
log() {{ echo "LOG:$*" >> "{zml_retry}/trace"; }}
_deliver_alert() {{
	echo "DELIVER:$1|rc=$_deliver_rc" >> "{zml_retry}/trace"
	return "$_deliver_rc"
}}
_zoro_mode_loss_alert
wait
[ -e "{zml_retry}/stamps/zoro_mode_lost.stamp" ] && echo "BAD_EARLY_STAMP" && exit 1
[ -e "{zml_retry}/stamps/zoro_mode_restore.stamp" ] || {{ echo "MISSING_RESTORE_STAMP"; exit 1; }}
_deliver_rc=0
_zoro_mode_loss_alert
wait
[ -e "{zml_retry}/stamps/zoro_mode_lost.stamp" ] || {{ echo "MISSING_STAMP"; exit 1; }}
''',
        )
        self.assertEqual(r_zml_retry.returncode, 0, r_zml_retry.stdout + r_zml_retry.stderr)
        zml_trace = (zml_retry / "trace").read_text(encoding="utf-8")
        self.assertIn("DELIVER:surflare: Zoro primary mode lost|rc=1", zml_trace)
        self.assertIn("DELIVER:surflare: Zoro primary mode lost|rc=0", zml_trace)
        self.assertIn("Zoro restore suppressed", zml_trace)
        self.assertEqual((zml_retry / "ensure.calls").read_text(encoding="utf-8").splitlines().count("ENSURE_CALL"), 1)

        future_m = self.tmp / "case_zm_future"
        future_m.mkdir()
        (future_m / "stamps").mkdir()
        zm_stamp_p = future_m / "stamps" / "zoro_mode_lost.stamp"
        zm_stamp_p.write_text("", encoding="utf-8")
        future_ts = time.time() + 7200
        os.utime(zm_stamp_p, (future_ts, future_ts))
        r_zm_fut = run_watchdog_bash(
            f'''
PLATFORM=router
FIRST_FAULT_DIR="{future_m}/ff"
ZORO_STATE_FILE="{future_m}/zoro.req"
ZORO_ALERT_STAMP_DIR="{future_m}/stamps"
ZORO_EXIT_BIN="{self.tmp}/nonexistent-zoro"
ZORO_MODE_LOSS_SUPPRESS=3600
echo "on" > "$ZORO_STATE_FILE"
_pids_by_comm() {{ return 0; }}
log() {{ echo "$*" >> "{future_m}/log"; }}
_deliver_alert() {{ echo "ZM_FUTURE_DELIVERED" > "{future_m}/delivered"; return 0; }}
_zoro_mode_loss_alert
wait
''',
        )
        self.assertEqual(r_zm_fut.returncode, 0, r_zm_fut.stderr)
        self.assertTrue((future_m / "delivered").is_file())

        # Obstructed ZORO_ALERT_STAMP_DIR warns and still delivers without crashing or creating stamp.
        obs_m = self.tmp / "case_zm_obstructed"
        obs_m.mkdir()
        (obs_m / "stamps").write_text("not-a-dir\n", encoding="utf-8")
        r_zm_obs = run_watchdog_bash(
            f'''
PLATFORM=router
FIRST_FAULT_DIR="{obs_m}/ff"
ZORO_STATE_FILE="{obs_m}/zoro.req"
ZORO_ALERT_STAMP_DIR="{obs_m}/stamps"
ZORO_EXIT_BIN="{self.tmp}/nonexistent-zoro"
echo "on" > "$ZORO_STATE_FILE"
_pids_by_comm() {{ return 0; }}
log() {{ echo "$*" >> "{obs_m}/log"; }}
_deliver_alert() {{ echo "OBS_DELIVERED" > "{obs_m}/delivered"; return 0; }}
_zoro_mode_loss_alert
wait
''',
        )
        self.assertEqual(r_zm_obs.returncode, 0, r_zm_obs.stderr)
        self.assertTrue((obs_m / "delivered").is_file())
        self.assertIn("delivery will not be suppressed", (obs_m / "log").read_text(encoding="utf-8"))

        future_u = self.tmp / "case_zu_future"
        future_u.mkdir()
        (future_u / "stamps").mkdir()
        stamp_p = future_u / "stamps" / "zoro_uplink_down.stamp"
        stamp_p.write_text("", encoding="utf-8")
        os.utime(stamp_p, (future_ts, future_ts))
        r_zu_fut = run_watchdog_bash(
            f'''
PLATFORM=router
FIRST_FAULT_DIR="{future_u}/ff"
ZORO_STATE_FILE="{future_u}/zoro.req"
ZORO_ALERT_STAMP_DIR="{future_u}/stamps"
ZORO_UPLINK_INTERVAL=0
ZORO_UPLINK_SUPPRESS=3600
echo "on" > "$ZORO_STATE_FILE"
_pids_by_comm() {{ return 0; }}
log() {{ :; }}
nft() {{ echo '{canonical_rule}'; }}
curl() {{ printf '000'; return 7; }}
_deliver_alert() {{ echo "FUTURE_DELIVERED" > "{future_u}/delivered"; return 0; }}
_zoro_uplink_alert
wait
''',
        )
        self.assertEqual(r_zu_fut.returncode, 0, r_zu_fut.stderr)
        self.assertTrue((future_u / "delivered").is_file())

        # _zoro_mode_loss_alert SESSION_MODE=retired emits fail-closed message (never Surflare fallback).
        zm_ret = self.tmp / "case_zm_retired"
        zm_ret.mkdir()
        r_zm_ret = run_watchdog_bash(
            f'''
PLATFORM=router
SESSION_MODE=retired
FIRST_FAULT_DIR="{zm_ret}/ff"
ZORO_STATE_FILE="{zm_ret}/zoro.req"
ZORO_ALERT_STAMP_DIR="{zm_ret}/stamps"
ZORO_EXIT_BIN="{self.tmp}/nonexistent-zoro"
echo "on" > "$ZORO_STATE_FILE"
_pids_by_comm() {{ return 0; }}
log() {{ :; }}
_deliver_alert() {{ printf '%s\\n%s\\n' "$1" "$2" > "{zm_ret}/alert.txt"; return 0; }}
_zoro_mode_loss_alert
wait
''',
        )
        self.assertEqual(r_zm_ret.returncode, 0, r_zm_ret.stderr)
        zm_ret_txt = (zm_ret / "alert.txt").read_text(encoding="utf-8")
        self.assertIn("SESSION_MODE=retired", zm_ret_txt)
        self.assertIn("fail-closed", zm_ret_txt)
        self.assertNotIn("Surflare :10800", zm_ret_txt)

        # Multi-trailing-slash ZORO_ALERT_STAMP_DIR symlink refusal + symlinked stamp refusal + umask 022 0600 mode.
        zsym = self.tmp / "case_zoro_symlinks"
        zsym.mkdir()
        sym_target = zsym / "victim_dir"
        sym_target.mkdir()
        (sym_target / "sentinel").write_text("intact\n", encoding="utf-8")
        sym_link = zsym / "sym_dir"
        sym_link.symlink_to(sym_target)
        r_sym_dir = run_watchdog_bash(
            f'''
PLATFORM=router
FIRST_FAULT_DIR="{zsym}/ff"
ZORO_STATE_FILE="{zsym}/zoro.req"
ZORO_ALERT_STAMP_DIR="{sym_link}///"
ZORO_EXIT_BIN="{self.tmp}/nonexistent-zoro"
ZORO_UPLINK_INTERVAL=0
echo "on" > "$ZORO_STATE_FILE"
_pids_by_comm() {{ return 0; }}
log() {{ echo "$*" >> "{zsym}/log"; }}
nft() {{ echo '{canonical_rule}'; }}
curl() {{ printf '000'; return 7; }}
_deliver_alert() {{ echo "DELIV:$1" >> "{zsym}/deliv"; return 0; }}
_zoro_mode_loss_alert
_zoro_uplink_alert
wait
''',
            umask_val=0o022,
        )
        self.assertEqual(r_sym_dir.returncode, 0, r_sym_dir.stderr)
        self.assertEqual(sorted(p.name for p in sym_target.iterdir()), ["sentinel"])
        self.assertEqual((sym_target / "sentinel").read_text(encoding="utf-8"), "intact\n")
        sym_deliv = (zsym / "deliv").read_text(encoding="utf-8")
        self.assertIn("DELIV:surflare: Zoro primary mode lost", sym_deliv)
        self.assertIn("DELIV:surflare: Zoro uplink down", sym_deliv)

        # Symlinked stamp files refused per-channel (preserving victim mtimes) + normal stamps written as 0600 under umask 022.
        zstamp_sym = self.tmp / "case_stamp_file_sym"
        (zstamp_sym / "stamps").mkdir(parents=True)
        (zstamp_sym / "norm_stamps").mkdir(parents=True)
        vic_m = zstamp_sym / "victim_m"
        vic_u = zstamp_sym / "victim_u"
        vic_m.write_text("m", encoding="utf-8")
        vic_u.write_text("u", encoding="utf-8")
        vic_m_mtime = vic_m.stat().st_mtime_ns
        vic_u_mtime = vic_u.stat().st_mtime_ns
        (zstamp_sym / "stamps" / "zoro_mode_lost.stamp").symlink_to(vic_m)
        (zstamp_sym / "stamps" / "zoro_uplink_down.stamp").symlink_to(vic_u)
        r_stamp_sym = run_watchdog_bash(
            f'''
PLATFORM=router
FIRST_FAULT_DIR="{zstamp_sym}/ff"
ZORO_STATE_FILE="{zstamp_sym}/zoro.req"
ZORO_ALERT_STAMP_DIR="{zstamp_sym}/stamps"
ZORO_EXIT_BIN="{self.tmp}/nonexistent-zoro"
ZORO_UPLINK_INTERVAL=0
echo "on" > "$ZORO_STATE_FILE"
_pids_by_comm() {{ return 0; }}
log() {{ echo "$*" >> "{zstamp_sym}/log"; }}
nft() {{ echo '{canonical_rule}'; }}
curl() {{ printf '000'; return 7; }}
_deliver_alert() {{ echo "SYM_DELIV:$1" >> "{zstamp_sym}/deliv"; return 0; }}
_zoro_mode_loss_alert
_zoro_uplink_alert
wait
ZORO_ALERT_STAMP_DIR="{zstamp_sym}/norm_stamps"
_zoro_uplink_last=0
_zoro_mode_loss_alert
_zoro_uplink_alert
wait
''',
            umask_val=0o022,
        )
        self.assertEqual(r_stamp_sym.returncode, 0, r_stamp_sym.stderr)
        self.assertEqual((zstamp_sym / "log").read_text(encoding="utf-8").count("Zoro alert state unavailable"), 2)
        self.assertEqual(vic_m.stat().st_mtime_ns, vic_m_mtime)
        self.assertEqual(vic_u.stat().st_mtime_ns, vic_u_mtime)
        self.assertFalse((zstamp_sym / "stamps" / "zoro_mode_lost.stamp.lock").exists())
        self.assertEqual(stat.S_IMODE((zstamp_sym / "norm_stamps" / "zoro_mode_lost.stamp").stat().st_mode), 0o600)
        self.assertEqual(stat.S_IMODE((zstamp_sym / "norm_stamps" / "zoro_uplink_down.stamp").stat().st_mode), 0o600)

        # Executable zoro-exit refuses trailing-slash symlink stamp dir and symlinked restore/busy files.
        zsym_exec = self.tmp / "case_exec_symlinks"
        zsym_exec.mkdir()
        (zsym_exec / "vdir").mkdir()
        (zsym_exec / "vdir" / "sentinel").write_text("keep", encoding="utf-8")
        (zsym_exec / "sdir").symlink_to(zsym_exec / "vdir")
        (zsym_exec / "rdir").mkdir()
        vic_r = zsym_exec / "vic_r"
        vic_b = zsym_exec / "vic_b"
        vic_r.write_text("orig-r\n", encoding="utf-8")
        vic_b.write_text("orig-b\n", encoding="utf-8")
        (zsym_exec / "rdir" / "zoro_mode_restore.stamp").symlink_to(vic_r)
        (zsym_exec / "rdir" / "zoro_busy.count").symlink_to(vic_b)
        zexec_bin = zsym_exec / "zoro-exit"
        zexec_bin.write_text(
            f'''#!/bin/bash
if [ "${{1:-}}" = "status" ]; then
	printf 'mode=lost\\ndns=ok\\nroute=ok\\norder=ok\\nxray_listening=yes\\n'
	exit 1
fi
echo "EXEC_CALL:$*" >> "{zsym_exec}/exec.log"
printf 'health=deferred\\nreason=no-table\\n'
exit 4
''',
            encoding="utf-8",
        )
        zexec_bin.chmod(0o755)
        r_zsym_exec = run_watchdog_bash(
            f'''
PLATFORM=router
FIRST_FAULT_DIR="{zsym_exec}/ff"
ZORO_STATE_FILE="{zsym_exec}/zoro.req"
ZORO_EXIT_BIN="{zexec_bin}"
echo "on" > "$ZORO_STATE_FILE"
_pids_by_comm() {{ return 0; }}
log() {{ echo "$*" >> "{zsym_exec}/log"; }}
_deliver_alert() {{ echo "DELIV:$1" >> "{zsym_exec}/deliv"; return 0; }}
ZORO_ALERT_STAMP_DIR="{zsym_exec}/sdir///"
_zoro_mode_loss_alert
wait
ZORO_ALERT_STAMP_DIR="{zsym_exec}/rdir"
_zoro_mode_loss_alert
wait
''',
        )
        self.assertEqual(r_zsym_exec.returncode, 0, r_zsym_exec.stderr)
        self.assertFalse((zsym_exec / "exec.log").exists())
        self.assertEqual(sorted(p.name for p in (zsym_exec / "vdir").iterdir()), ["sentinel"])
        self.assertEqual(vic_r.read_text(encoding="utf-8"), "orig-r\n")
        self.assertEqual(vic_b.read_text(encoding="utf-8"), "orig-b\n")

        # Mid-restore off/cleaned and on --repair health=off resolve zoro_mode_active and remove zoro_mode_restore.stamp.
        zm_off = self.tmp / "case_zm_mid_off"
        zm_off.mkdir()
        zm_off_bin = zm_off / "zoro-exit"
        zm_off_bin.write_text(
            f'''#!/bin/bash
if [ "${{1:-}}" = "status" ]; then
	printf 'mode=lost\\ndns=ok\\nroute=ok\\norder=ok\\nxray_listening=yes\\n'
	exit 1
fi
mode=$(cat "{zm_off}/mode.txt")
if [ "$mode" = "ensure_off" ] && [ "${{1:-}}" = "ensure" ]; then
	printf 'health=off\\nreason=none\\n'; exit 0
elif [ "$mode" = "ensure_cleaned" ] && [ "${{1:-}}" = "ensure" ]; then
	printf 'health=cleaned\\nreason=none\\n'; exit 0
elif [ "$mode" = "repair_off" ] && [ "${{1:-}}" = "ensure" ]; then
	printf 'health=deferred\\nreason=xray\\n'; exit 4
elif [ "$mode" = "repair_off" ] && [ "${{1:-}}" = "on" ]; then
	printf 'health=off\\n'; exit 0
elif [ "$mode" = "ensure_invalid" ] && [ "${{1:-}}" = "ensure" ]; then
	printf 'health=bogus\\nreason=none\\n'; exit 0
fi
exit 1
''',
            encoding="utf-8",
        )
        zm_off_bin.chmod(0o755)
        for mname in ("ensure_off", "ensure_cleaned", "repair_off", "ensure_invalid"):
            mdir = zm_off / mname
            (mdir / "ff").mkdir(parents=True)
            (mdir / "stamps").mkdir(parents=True)
            (mdir / "ff" / "episode.state").write_text(
                "seq=1\nvpn_active=0\nzoro_uplink_active=0\nzoro_mode_active=1\nfw4_active=0\n",
                encoding="utf-8",
            )
            (zm_off / "mode.txt").write_text(mname, encoding="utf-8")
            rm_res = run_watchdog_bash(
                f'''
PLATFORM=router
FIRST_FAULT_DIR="{mdir}/ff"
ZORO_STATE_FILE="{mdir}/zoro.req"
ZORO_ALERT_STAMP_DIR="{mdir}/stamps"
ZORO_EXIT_BIN="{zm_off_bin}"
echo "on" > "$ZORO_STATE_FILE"
_pids_by_comm() {{ return 0; }}
log() {{ :; }}
_deliver_alert() {{ echo "UNEXPECTED_ALERT" >> "{mdir}/alert"; return 0; }}
_zoro_mode_loss_alert
''',
            )
            self.assertEqual(rm_res.returncode, 0, rm_res.stderr)
            expected_active = "zoro_mode_active=1" if mname == "ensure_invalid" else "zoro_mode_active=0"
            self.assertIn(expected_active, (mdir / "ff" / "episode.state").read_text(encoding="utf-8"), mname)
            self.assertFalse((mdir / "stamps" / "zoro_mode_restore.stamp").exists(), mname)
            self.assertFalse((mdir / "alert").exists(), mname)

        # Successful ensure leaves ok restore stamp so second rebuild <300s never fires false mode-loss page,
        # and off -> on clears restore stamp so ensure runs immediately (<300s).
        zml_ok = self.tmp / "case_zml_ok_then_loss"
        zml_ok.mkdir()
        ok_bin = zml_ok / "zoro-exit"
        ok_bin.write_text(
            f'''#!/bin/bash
if [ "${{1:-}}" = "status" ]; then
	printf 'mode=lost\\ndns=ok\\nroute=ok\\norder=ok\\nxray_listening=yes\\n'
	exit 1
fi
if [ "${{1:-}}" = "ensure" ]; then
	echo "OK_ENSURE" >> "{zml_ok}/ensure.calls"
	printf 'health=repaired\\nreason=none\\n'
	exit 0
fi
exit 1
''',
            encoding="utf-8",
        )
        ok_bin.chmod(0o755)
        r_ok_loss = run_watchdog_bash(
            f'''
PLATFORM=router
FIRST_FAULT_DIR="{zml_ok}/ff"
ZORO_STATE_FILE="{zml_ok}/zoro.req"
ZORO_ALERT_STAMP_DIR="{zml_ok}/stamps"
ZORO_EXIT_BIN="{ok_bin}"
echo "on" > "$ZORO_STATE_FILE"
_pids_by_comm() {{ return 0; }}
log() {{ echo "$*" >> "{zml_ok}/log"; }}
_deliver_alert() {{ echo "FALSE_ALERT" >> "{zml_ok}/alerts"; return 0; }}
_zoro_mode_loss_alert
_zoro_mode_loss_alert
wait
[ -e "{zml_ok}/alerts" ] && {{ echo "FIRED_FALSE_ALERT"; exit 1; }}
[ "$(cat "{zml_ok}/stamps/zoro_mode_restore.stamp")" = "ok" ] || {{ echo "EXPECTED_OK_RSTAMP"; exit 1; }}
echo "off" > "$ZORO_STATE_FILE"
_zoro_mode_loss_alert
[ -e "{zml_ok}/stamps/zoro_mode_restore.stamp" ] && {{ echo "OFF_LEFT_RSTAMP"; exit 1; }}
echo "on" > "$ZORO_STATE_FILE"
_zoro_mode_loss_alert
''',
        )
        self.assertEqual(r_ok_loss.returncode, 0, r_ok_loss.stdout + r_ok_loss.stderr)
        self.assertEqual((zml_ok / "ensure.calls").read_text(encoding="utf-8").splitlines().count("OK_ENSURE"), 2)

        # Successful on --repair (after ensure deferred:xray) also overwrites restore stamp with ok so <300s rebuilds do not false-alert.
        zml_rep = self.tmp / "case_zml_repair_then_loss"
        zml_rep.mkdir()
        rep_bin = zml_rep / "zoro-exit"
        rep_bin.write_text(
            f'''#!/bin/bash
if [ "${{1:-}}" = "status" ]; then
	printf 'mode=lost\\ndns=ok\\nroute=ok\\norder=ok\\nxray_listening=yes\\n'
	exit 1
fi
if [ "${{1:-}}" = "ensure" ]; then
	echo "REP_ENSURE" >> "{zml_rep}/calls"
	printf 'health=deferred\\nreason=xray\\n'
	exit 4
fi
if [ "${{1:-}}" = "on" ] && [ "${{2:-}}" = "--repair" ]; then
	echo "REP_ON_REPAIR" >> "{zml_rep}/calls"
	printf 'health=repaired\\n'
	exit 0
fi
exit 1
''',
            encoding="utf-8",
        )
        rep_bin.chmod(0o755)
        r_rep_loss = run_watchdog_bash(
            f'''
PLATFORM=router
FIRST_FAULT_DIR="{zml_rep}/ff"
ZORO_STATE_FILE="{zml_rep}/zoro.req"
ZORO_ALERT_STAMP_DIR="{zml_rep}/stamps"
ZORO_EXIT_BIN="{rep_bin}"
echo "on" > "$ZORO_STATE_FILE"
_pids_by_comm() {{ return 0; }}
log() {{ echo "$*" >> "{zml_rep}/log"; }}
_deliver_alert() {{ echo "FALSE_ALERT" >> "{zml_rep}/alerts"; return 0; }}
_zoro_mode_loss_alert
_zoro_mode_loss_alert
wait
[ -e "{zml_rep}/alerts" ] && {{ echo "FIRED_FALSE_ALERT"; exit 1; }}
[ "$(cat "{zml_rep}/stamps/zoro_mode_restore.stamp")" = "ok" ] || {{ echo "EXPECTED_OK_RSTAMP"; exit 1; }}
''',
        )
        self.assertEqual(r_rep_loss.returncode, 0, r_rep_loss.stdout + r_rep_loss.stderr)
        rep_calls = (zml_rep / "calls").read_text(encoding="utf-8").splitlines()
        self.assertEqual(rep_calls.count("REP_ENSURE"), 1)
        self.assertEqual(rep_calls.count("REP_ON_REPAIR"), 1)

        # Unreadable nft in _zoro_uplink_alert must leave zoro_uplink_active=1 latched.
        zu_unr = self.tmp / "case_zu_unreadable_nft"
        (zu_unr / "ff").mkdir(parents=True)
        (zu_unr / "ff" / "episode.state").write_text(
            "seq=1\nvpn_active=0\nzoro_uplink_active=1\nzoro_mode_active=0\nfw4_active=0\n",
            encoding="utf-8",
        )
        r_zu_unr = run_watchdog_bash(
            f'''
PLATFORM=router
FIRST_FAULT_DIR="{zu_unr}/ff"
ZORO_STATE_FILE="{zu_unr}/zoro.req"
echo "on" > "$ZORO_STATE_FILE"
log() {{ echo "$*" >> "{zu_unr}/log"; }}
nft() {{ return 1; }}
_zoro_uplink_alert
''',
        )
        self.assertEqual(r_zu_unr.returncode, 0, r_zu_unr.stderr)
        self.assertIn("zoro_uplink_active=1", (zu_unr / "ff" / "episode.state").read_text(encoding="utf-8"))
        self.assertIn("Zoro uplink unknown", (zu_unr / "log").read_text(encoding="utf-8"))

    def test_deliver_alert_concurrent_quota_cap(self) -> None:
        states = self.tmp / "worker-states"
        states.mkdir()
        token = self.tmp / "bridge-token"
        token.write_text("fixture-only\n", encoding="utf-8")
        conf = self.tmp / "serverchan.conf"
        conf.write_text('SENDKEY="FIXTURE_ONLY"\n', encoding="utf-8")
        counter = self.tmp / "quota_sc_count"
        counter.write_text("3 1999-01-01\n", encoding="utf-8")
        keys = {f"quota-{i}" for i in range(1, 9)}
        released = threading.Event()
        expired = threading.Event()

        def fallback(_req):
            if not released.wait(10):
                expired.set()
                return 503, {"code": 1}
            return 200, {"code": 0}

        def titles(receiver, decoder):
            with receiver.lock:
                return [decoder(x["body"]) for x in receiver.requests]

        def chan_titles(receiver):
            return titles(receiver, lambda s: parse_qs(s, strict_parsing=True)["title"][0])

        body = r'''
for n in 1 2 3 4 5 6 7 8; do
	(
		name=quota-$n
		status=0
		_deliver_alert "$name" fixture yes fault:quota || status=$?
		printf '%s\n' "$status" > "$WORKER_STATES/.$name"
		mv -- "$WORKER_STATES/.$name" "$WORKER_STATES/$name"
	) &
done
wait
'''
        expected_today = run_watchdog_bash("date +%Y-%m-%d").stdout.strip()
        seen: list[str] = []
        settled: set[str] = set()
        ready = False
        with _RecordingServer(lambda _req: (502, {"status": "error"})) as br, _RecordingServer(fallback) as sc:
            env = {
                "ALERT_BRIDGE_URL": f"http://127.0.0.1:{br.port}/alert",
                "ALERT_BRIDGE_TOKEN_FILE": str(token),
                "ALERT_BRIDGE_TIMEOUT": "5",
                "ALERT_WECHAT_CONF": str(conf),
                "SERVERCHAN_COUNT_FILE": str(counter),
                "SERVERCHAN_URL_BASE": f"http://127.0.0.1:{sc.port}",
                "SERVERCHAN_TIMEOUT": "15",
                "SERVERCHAN_DAILY_CAP": "3",
                "WORKER_STATES": str(states),
            }
            with ThreadPoolExecutor(max_workers=1) as pool:
                job = pool.submit(run_watchdog_bash, body, env)
                deadline = time.monotonic() + 10
                try:
                    while time.monotonic() < deadline:
                        seen = chan_titles(sc)
                        settled = {p.name for p in states.iterdir() if not p.name.startswith(".")}
                        if set(seen) | settled == keys:
                            ready = True
                            break
                        time.sleep(0.01)
                finally:
                    released.set()
                proc = job.result()
            incoming = chan_titles(sc)
            bridged = titles(br, lambda s: json.loads(s)["title"])

        statuses = {k: int((states / k).read_text(encoding="utf-8")) for k in keys}
        refusal = {k for k in keys if re.search(rf"daily cap reached \(3/3\), skipping: {k}$", proc.stderr, re.M)}
        stored = counter.read_text(encoding="utf-8").strip().split()
        witness_path = os.environ.get("FF_QUOTA_WITNESS_PATH", "")
        if witness_path:
            witness = {
                "ready_before_replies": ready,
                "receiver_deadline_reached": expired.is_set(),
                "fallback_before_replies": sorted(seen),
                "settled_before_replies": sorted(settled),
                "bridge_titles": sorted(bridged),
                "fallback_titles": sorted(incoming),
                "worker_statuses": statuses,
                "cap_refusals": sorted(refusal),
                "stored_quota": stored,
            }
            Path(witness_path).write_text(json.dumps(witness, sort_keys=True) + "\n", encoding="utf-8")

        self.assertTrue(ready and not expired.is_set(), "fixture did not see all eight inputs before releasing responses")
        self.assertEqual(proc.returncode, 0, proc.stderr)
        self.assertCountEqual(bridged, keys, "each worker must first reach the bridge receiver")
        self.assertEqual(len(incoming), 3, f"QUOTA_RECEIVER_LIMIT: expected 3 SC calls, got {len(incoming)}")
        self.assertEqual(set(incoming), {k for k, rc in statuses.items() if rc == 0})
        self.assertEqual(refusal, keys - set(incoming), "remaining workers must be refused by quota, not transport")
        self.assertEqual(incoming, seen, "no additional fallback requests may appear after release")
        self.assertEqual(stored, ["3", expected_today])
        self.assertEqual([p.name for p in self.tmp.iterdir() if ".tmp." in p.name], [])

    def test_retired_main_loop_fw4_episode_resolution(self) -> None:
        src = WATCHDOG.read_text(encoding="utf-8")
        matches = re.findall(r"\n(\tif _session_mode_is_retired; then\n\t\thealth=\"retired\"\n.*?\n\t\tcontinue\n\tfi)\n", src, re.S)
        self.assertEqual(len(matches), 1)
        retired_block = matches[0]
        self.assertTrue(retired_block.endswith("\n\t\tcontinue\n\tfi"))
        retired_tick = retired_block[: -len("\n\t\tcontinue\n\tfi")] + "\n\t\t:\n\tfi"

        ret_fw4 = self.tmp / "case_retired_fw4_loop"
        ret_fw4.mkdir()
        mode_conf = ret_fw4 / "mode.conf"
        mode_conf.write_text('MODE="rule"\nSESSION_MODE="retired"\n', encoding="utf-8")
        zoro_req = ret_fw4 / "zoro.req"
        zoro_req.write_text("off\n", encoding="utf-8")
        trace_log = ret_fw4 / "ret.trace"

        r_ret = run_watchdog_bash(
            f'''
PLATFORM=router
FIRST_FAULT_DIR="{ret_fw4}/ff"
ZORO_STATE_FILE="{zoro_req}"
FW4_CHECK_INTERVAL=300
FW4_RESTART_COOLDOWN=300
FIRST_FAULT_RETENTION_S=86400
HEARTBEAT_INTERVAL=0
STATS_REPORT_INTERVAL=21600
CHECK_INTERVAL=1
BYPASS_LAN_MACS_FILE="{ret_fw4}/nobypass"
last_heartbeat=0
_stats_start_ts=1700000000
_stats_last_report=1700001000
_export_diag_pending=0
_fw4_last_check=0
_fw4_last_restart_ts=0
run_health_check_now=0
storm_sleep_pid=""
fail_count=0
reconnect_count=0
transient_count=0
_killswitch_armed=1
health="retired"
_cn_direct_fail_mtime=""
_cn_direct_fail_at=0
_now_epoch=1700001000
_fw4_ok=0
TRACE="{trace_log}"
_pids_by_comm() {{ return 0; }}
log() {{ echo "LOG:$*" >> "$TRACE"; }}
date() {{ if [ "${{1:-}}" = "+%s" ]; then echo "$_now_epoch"; else echo "2026-11-26T00:00:00Z"; fi; }}
sleep() {{ :; }}
_remove_dns_fallback() {{ :; }}
_killswitch_needs_install() {{ return 1; }}
_ensure_gmail_smtp_ks() {{ :; }}
_ensure_surflare_control_ks() {{ :; }}
nft() {{ [ "${{1:-}}" = "list" ] && [ "${{2:-}}" = "table" ] && [ "${{3:-}}" = "inet" ] && [ "${{4:-}}" = "cn_dns_direct" ]; }}
_install_cn_dns_direct() {{ :; }}
_ensure_retired_substrate() {{ :; }}
_lan_tproxy_needs_restore() {{ return 1; }}
_tproxy_cn_direct_needs_load() {{ return 1; }}
_zoro_uplink_alert() {{ :; }}
_zoro_mode_loss_alert() {{ :; }}
_report_stats() {{ :; }}
_export_diag_state() {{ :; }}
_check_fw4_health() {{ [ "$_fw4_ok" -eq 1 ]; }}
_send_alert() {{ echo "ALERT:$1" >> "$TRACE"; }}
timeout() {{ return 1; }}; ip() {{ return 0; }}
_run_observability_probes() {{ :; }}
_reconcile_bypass_ipv4() {{ return 0; }}
_reconcile_bypass_ipv6() {{ :; }}

# Tick 1: unrecovered fw4 failure captures FW4_MASQUERADE_MISSING (fw4_active=1, seq=1).
{retired_tick}
cp "{ret_fw4}/ff/episode.state" "{ret_fw4}/t1.state"

# Tick 2: external recovery restores _check_fw4_health -> must resolve fw4_active=0.
_now_epoch=1700001400
_fw4_ok=1
{retired_tick}
cp "{ret_fw4}/ff/episode.state" "{ret_fw4}/t2.state"

# Tick 3: subsequent independent fw4 outage after cooldown must capture seq=2.
_now_epoch=1700001800
_fw4_ok=0
{retired_tick}
cp "{ret_fw4}/ff/episode.state" "{ret_fw4}/t3.state"
''',
            {"SURFLARE_MODE_CONF": str(mode_conf)},
        )
        self.assertEqual(r_ret.returncode, 0, r_ret.stderr)
        ep_t1 = (ret_fw4 / "t1.state").read_text(encoding="utf-8")
        ep_t2 = (ret_fw4 / "t2.state").read_text(encoding="utf-8")
        ep_t3 = (ret_fw4 / "t3.state").read_text(encoding="utf-8")
        ret_trace = trace_log.read_text(encoding="utf-8")
        self.assertIn("fw4_active=1", ep_t1)
        self.assertIn("seq=1", ep_t1)
        self.assertIn("fw4_active=0", ep_t2, "RETIRED_FW4_NOT_RESOLVED")
        self.assertIn("First-fault episode resolved: plane=fw4", ret_trace)
        self.assertIn("seq=2", ep_t3, "RETIRED_FW4_EPISODE2_SUPPRESSED")
        self.assertIn("fw4_active=1", ep_t3)

        bb = Path(os.environ.get("BUSYBOX", "/usr/bin/busybox"))
        self.assertTrue(bb.is_file(), f"busybox binary required for BusyBox flock check: {bb}")
        bb_bin = self.tmp / "bb_flock_bin"
        bb_bin.mkdir()
        bb_flock = bb_bin / "flock"
        bb_flock.write_text(f'#!/bin/sh\nexec "{bb}" flock "$@"\n', encoding="utf-8")
        bb_flock.chmod(0o755)
        bb_path = f"{bb_bin}:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
        bb_ff = self.tmp / "bb_ff"
        bb_ff.mkdir(mode=0o700)
        bb_diag = self.tmp / "bb_diag.json"
        bb_zreq = self.tmp / "bb_zoro.req"
        bb_zreq.write_text("off\n", encoding="utf-8")
        bb_env = {
            "PATH": bb_path,
            "FIRST_FAULT_DIR": str(bb_ff),
            "DIAG_STATE_FILE": str(bb_diag),
            "ZORO_STATE_FILE": str(bb_zreq),
        }
        r_bb_cap = run_watchdog_bash(
            f'''
PLATFORM=router
_pids_by_comm() {{ return 0; }}
nft() {{ return 0; }}
ip() {{ return 0; }}
log() {{ echo "LOG:$*" >&2; }}
( exec 8<"{bb_ff}"; flock -n 8 && touch "{bb_ff}/.hold1" && sleep 0.15 ) &
_hp=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -f "{bb_ff}/.hold1" ] && break; sleep 0.01; done
_capture_first_fault "LOCAL_FAIL" "vpn" "bb_contended"
wait "$_hp"
''',
            bb_env,
        )
        self.assertEqual(r_bb_cap.returncode, 0, r_bb_cap.stderr)
        self.assertTrue((bb_ff / "first_fault.json").is_file(), r_bb_cap.stderr)
        self.assertIn("vpn_active=1", (bb_ff / "episode.state").read_text(encoding="utf-8"))

        r_bb_res = run_watchdog_bash(
            f'''
PLATFORM=router
log() {{ echo "LOG:$*" >&2; }}
( exec 8<"{bb_ff}"; flock -n 8 && touch "{bb_ff}/.hold2" && sleep 0.15 ) &
_hp=$!
for _ in 1 2 3 4 5 6 7 8 9 10; do [ -f "{bb_ff}/.hold2" ] && break; sleep 0.01; done
_resolve_first_fault_episode "vpn"
wait "$_hp"
''',
            bb_env,
        )
        self.assertEqual(r_bb_res.returncode, 0, r_bb_res.stderr)
        self.assertIn("vpn_active=0", (bb_ff / "episode.state").read_text(encoding="utf-8"))
        self.assertIn('"event":"resolved"', (bb_ff / "incidents.jsonl").read_text(encoding="utf-8"))

        bb_sc_state = {"mode": "ok", "hold": False}
        bb_sc_count = self.tmp / "bb_sc_count"
        bb_sc_lock = Path(f"{bb_sc_count}.lock")
        bb_hold_ready = self.tmp / "bb_sc_hold.ready"
        bb_holders: list[subprocess.Popen[str]] = []
        bb_tok = self.tmp / "bb_tok"
        bb_tok.write_text("bb-tok\n", encoding="utf-8")
        bb_wc = self.tmp / "bb_wc.conf"
        bb_wc.write_text('SENDKEY="BB_TEST_KEY"\n', encoding="utf-8")

        def bb_sc_handler(_req):
            if bb_sc_state["hold"]:
                bb_hold_ready.unlink(missing_ok=True)
                p = subprocess.Popen(
                    [
                        "/bin/sh",
                        "-c",
                        f'exec 8>>"{bb_sc_lock}"; /usr/bin/busybox flock -n 8 && touch "{bb_hold_ready}" && sleep 0.12',
                    ],
                    text=True,
                )
                bb_holders.append(p)
                deadline = time.monotonic() + 1.0
                while time.monotonic() < deadline and not bb_hold_ready.exists():
                    time.sleep(0.01)
            if bb_sc_state["mode"] == "ok":
                return 200, {"code": 0, "data": {"pushid": "1"}}
            return 200, {"code": 40001, "message": "api_error"}

        try:
            with _RecordingServer(lambda _req: (502, {"status": "error"})) as bb_br, _RecordingServer(bb_sc_handler) as bb_sc:
                bb_sc_env = {
                    "PATH": bb_path,
                    "ALERT_BRIDGE_URL": f"http://127.0.0.1:{bb_br.port}/alert",
                    "ALERT_BRIDGE_TOKEN_FILE": str(bb_tok),
                    "ALERT_BRIDGE_TIMEOUT": "3",
                    "ALERT_WECHAT_CONF": str(bb_wc),
                    "SERVERCHAN_COUNT_FILE": str(bb_sc_count),
                    "SERVERCHAN_URL_BASE": f"http://127.0.0.1:{bb_sc.port}",
                    "SERVERCHAN_TIMEOUT": "3",
                    "SERVERCHAN_DAILY_CAP": "3",
                }
                r_bb_sc1 = run_watchdog_bash('_deliver_alert "bb-ok" "body" "yes" "fault:bb"', bb_sc_env)
                self.assertEqual(r_bb_sc1.returncode, 0, r_bb_sc1.stderr)
                self.assertNotIn("counter lock unavailable", r_bb_sc1.stderr)
                self.assertEqual(bb_sc_count.read_text(encoding="utf-8").split()[0], "1")

                bb_sc_state["mode"] = "err"
                bb_sc_state["hold"] = True
                r_bb_sc2 = run_watchdog_bash('_deliver_alert "bb-refund" "body" "yes" "fault:bbr"', bb_sc_env)
                self.assertNotEqual(r_bb_sc2.returncode, 0)
                self.assertNotIn("counter lock unavailable", r_bb_sc2.stderr)
                self.assertEqual(bb_sc_count.read_text(encoding="utf-8").split()[0], "1")
        finally:
            for p in bb_holders:
                p.wait(timeout=2)

        sym_target = self.tmp / "sc_sym_cap_target"
        sym_target.write_text(f"99 {time.strftime('%Y-%m-%d')}\n", encoding="utf-8")
        sym_sc = self.tmp / "sc_sym_unreserved"
        with _RecordingServer(lambda _req: (502, {"status": "error"})) as sym_br, _RecordingServer(
            lambda _req: (200, {"code": 0, "data": {"pushid": "sym1"}})
        ) as sym_srv:
            sym_env = {
                "_FLOCK_WAIT_TICKS": "1",
                "ALERT_BRIDGE_URL": f"http://127.0.0.1:{sym_br.port}/alert",
                "ALERT_BRIDGE_TOKEN_FILE": str(bb_tok),
                "ALERT_BRIDGE_TIMEOUT": "3",
                "ALERT_WECHAT_CONF": str(bb_wc),
                "SERVERCHAN_COUNT_FILE": str(sym_sc),
                "SERVERCHAN_URL_BASE": f"http://127.0.0.1:{sym_srv.port}",
                "SERVERCHAN_TIMEOUT": "3",
                "SERVERCHAN_DAILY_CAP": "2",
            }
            r_sym = run_watchdog_bash(
                f'''
flock() {{ ln -sf "{sym_target}" "$SERVERCHAN_COUNT_FILE"; return 1; }}
_deliver_alert "sym-unreserved" "body" "yes" "fault:sym"
''',
                sym_env,
            )
            self.assertEqual(r_sym.returncode, 0, r_sym.stderr)
            self.assertIn("counter lock unavailable", r_sym.stderr)
            self.assertEqual(len(sym_srv.requests), 1)
            self.assertEqual(sym_target.read_text(encoding="utf-8").split()[0], "99")


if __name__ == "__main__":
    unittest.main(verbosity=2)
