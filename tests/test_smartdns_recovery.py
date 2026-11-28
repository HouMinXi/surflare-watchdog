#!/usr/bin/env python3
"""Unit, wire-protocol, process-identity, config-restore, and budget tests
for SmartDNS automatic recovery in surflare_watchdog.sh.
"""
import json
import os
from pathlib import Path
import re
import signal
import socket
import socketserver
import stat
import struct
import subprocess
import tempfile
import threading
import time
import unittest
from typing import cast


ROOT = Path(__file__).resolve().parent.parent
SOURCE = Path(os.environ.get("SMARTDNS_WATCHDOG", ROOT / "surflare_watchdog.sh"))
QUESTION = bytes.fromhex("076578616d706c6503636f6d0000010001")
ANSWER = bytes.fromhex("c00c000100010000001e0004c0000235")


def record(owner: bytes, kind: int, data: bytes) -> bytes:
    return owner + struct.pack(">HHIH", kind, 1, 30, len(data)) + data


def answer_records(mode: str) -> tuple[int, bytes]:
    queried = bytes.fromhex("c00c")
    alias = b"\x05alias\x03com\x00"
    final = b"\x05final\x03com\x00"
    address = bytes.fromhex("c0000235")
    cname = record(queried, 5, b"\x05alias\xc0\x14")
    cases = {
        "literal-owner": (1, record(QUESTION[:-4], 1, address)),
        "uppercase-owner": (1, record(QUESTION[:-4].upper(), 1, address)),
        "unrelated-owner": (1, record(b"\x05other\x03com\x00", 1, address)),
        "root-owner": (1, record(b"\x00", 1, address)),
        "mid-label-pointer": (1, record(bytes.fromhex("c00d"), 1, address)),
        "header-pointer": (1, record(bytes.fromhex("c004"), 1, address)),
        "self-pointer": (1, record(bytes.fromhex("c01d"), 1, address)),
        "reserved-label": (1, record(b"\x40", 1, address)),
        "cname": (2, cname + record(bytes.fromhex("c029"), 1, address)),
        "cname-reversed": (2, record(alias, 1, address) + record(queried, 5, alias)),
        "cname-chain": (3, record(queried, 5, alias) + record(alias, 5, final)
                         + record(final, 1, address)),
        "cname-only": (1, cname),
        "cname-unrelated": (2, cname + record(b"\x05other\x03com\x00", 1, address)),
        "cname-loop": (2, cname + record(alias, 5, queried)),
        "cname-bad-target": (2, record(queried, 5, bytes.fromhex("c00d")) + ANSWER),
        "cname-trailing-data": (2, record(queried, 5, alias + b"x")
                                 + record(alias, 1, address)),
        "cname-conflict": (3, cname + record(queried, 5, final)
                           + record(final, 1, address)),
        "cname-with-address": (3, cname + ANSWER + record(alias, 1, address)),
        "declared-second-short": (2, ANSWER + ANSWER[:-1]),
        "answer-count-zero": (0, b""),
        "answer-count-max-short": (65535, ANSWER),
        "answer-count-two-short": (2, ANSWER),
        "answer-count-two-complete": (2, ANSWER + ANSWER),
        "answer-count-one-complete": (1, ANSWER),
        "short-owner": (1, b"\x07ab"),
        "short-pointer": (1, b"\xc0"),
        "short-record-header": (1, queried + bytes(9)),
        "oversized-label": (1, b"\x40" + b"a" * 64 + b"\x00"),
        "cname-pointer-chain": (3, record(queried, 5, alias)
                                + record(bytes.fromhex("c029"), 5, final)
                                + record(bytes.fromhex("c040"), 1, address)),
        "name-255": (2, record(queried, 5, b"\x3f" + b"a" * 63
                              + b"\x3f" + b"b" * 63 + b"\x3f" + b"c" * 63
                              + b"\x3d" + b"d" * 61 + b"\x00")
                     + record(bytes.fromhex("c029"), 1, address)),
        "name-256": (2, record(queried, 5, b"\x3f" + b"a" * 63
                              + b"\x3f" + b"b" * 63 + b"\x3f" + b"c" * 63
                              + b"\x3e" + b"d" * 62 + b"\x00")
                     + record(bytes.fromhex("c029"), 1, address)),
    }
    if mode in {"ok", "wrong-id", "wrong-question", "error", "truncated", "short-answer"}:
        return 1, ANSWER[:-1] if mode == "short-answer" else ANSWER
    return cases[mode]


def function(source: str, name: str) -> str:
    found = re.findall(rf"^{re.escape(name)}\(\) \{{\n.*?^\}}", source, re.M | re.S)
    if len(found) != 1:
        raise AssertionError(f"expected one definition of {name}, found {len(found)}")
    return found[0]


class Responder(socketserver.BaseRequestHandler):
    def handle(self) -> None:
        import struct

        query, sock = self.request
        server = cast(DNSServer, self.server)
        server.seen.append(query)
        mode = next(server.modes, server.default_mode)
        expected = b"\x01\x00\x00\x01" + bytes(6) + QUESTION
        if mode == "silent" or query[2:] != expected:
            return
        tid = query[:2]
        if mode == "wrong-id":
            tid = bytes([tid[0] ^ 1, tid[1]])
        flags = {"error": 0x8182, "truncated": 0x8380}.get(mode, 0x8180)
        question = QUESTION if mode != "wrong-question" else QUESTION[:-2] + b"\x00\x02"
        count, answer = answer_records(mode)
        sock.sendto(
            tid + struct.pack(">5H", flags, 1, count, 0, 0) + question + answer,
            self.client_address,
        )


class DNSServer(socketserver.UDPServer):
    def __init__(self, modes, default_mode: str = "silent"):
        self.seen: list[bytes] = []
        self.modes = iter(modes)
        self.default_mode = default_mode
        super().__init__(("127.0.0.1", 0), Responder)


def make_fake_proc_entry(
    proc_root: Path,
    pid: int,
    argv: list[str],
    comm: str = "smartdns",
    state: str = "S",
    ppid: int = 1,
    starttime: int = 12345,
) -> None:
    pdir = proc_root / str(pid)
    pdir.mkdir(parents=True, exist_ok=True)
    (pdir / "cmdline").write_bytes(b"".join(a.encode("utf-8") + b"\x00" for a in argv))
    rest = [state, str(ppid), str(pid), str(pid)] + ["0"] * 15 + [str(starttime), "100", "0"]
    (pdir / "stat").write_text(f"{pid} ({comm}) " + " ".join(rest) + "\n", encoding="utf-8")


class SmartDNSRecoveryTests(unittest.TestCase):
    def make_server(self, *modes, default_mode: str = "silent"):
        server = DNSServer(modes, default_mode=default_mode)
        worker = threading.Thread(target=server.serve_forever, args=(0.02,), daemon=True)
        worker.start()
        self.addCleanup(server.server_close)
        self.addCleanup(worker.join, 2)
        self.addCleanup(server.shutdown)
        return server

    def run_shell(self, script: str, timeout: int = 25, env: dict[str, str] | None = None):
        use_env = {"PATH": "/usr/local/bin:/usr/bin:/bin", "HOME": "/tmp"}
        if env:
            use_env.update(env)
        return subprocess.run(
            ["/bin/bash", "-uc", script],
            capture_output=True,
            text=True,
            timeout=timeout,
            env=use_env,
        )

    def harness_prelude(self, td: Path, port: int) -> str:
        source = SOURCE.read_text(encoding="utf-8")
        proc_root = td / "proc"
        proc_root.mkdir(parents=True, exist_ok=True)
        state_dir = td / "state"
        uci_conf = td / "etc_config_smartdns"
        conf_dir = td / "etc_smartdns"
        rendered_conf = td / "var_smartdns.conf"
        cache_file = td / "smartdns.cache"
        smartdns_init = td / "init_smartdns.sh"
        dnsmasq_init = td / "init_dnsmasq.sh"

        conf_dir.mkdir(parents=True, exist_ok=True)
        uci_conf.write_text(
            "config smartdns\n\toption enabled '1'\n\toption port '6053'\n",
            encoding="utf-8",
        )
        (conf_dir / "custom.conf").write_text(
            "# sample custom conf\nserver 223.5.5.5 -group domestic\n",
            encoding="utf-8",
        )
        os.chmod(conf_dir / "custom.conf", 0o644)
        rendered_conf.write_text(
            f"bind [::]:{port}\nbind-tcp [::]:{port}\nconf-file {conf_dir}/custom.conf\n",
            encoding="utf-8",
        )
        now_ns = max((uci_conf.stat().st_mtime_ns, (conf_dir / "custom.conf").stat().st_mtime_ns)) + 1_000_000
        os.utime(rendered_conf, ns=(now_ns, now_ns))

        fn_blocks = "\n".join(
            function(source, fn_name)
            for fn_name in (
                "_send_alert",
                "_ensure_smartdns_loader_fix",
                "_smartdns_live_identities",
                "_smartdns_pid_still_matches",
                "_smartdns_probe",
                "_smartdns_probe_with_fallback",
                "_smartdns_config_ctl",
                "_smartdns_purge_caches",
                "_smartdns_bounce_and_flush",
                "_smartdns_record_ledger",
                "_smartdns_exhausted_alert",
                "_manage_smartdns",
                "_run_observability_probes",
            )
        )
        return "\n".join(
            (
                "CLOCK=10000",
                "PLATFORM=router",
                "OBS_HEARTBEAT_EVERY=20",
                "_obs_run_count=0",
                "_alert_last_ts=0",
                "_SMARTDNS_RECOVERY_TIMES=''",
                "_smartdns_misses=0",
                "_smartdns_episode_attempts=0",
                "_smartdns_budget_exhausted=0",
                "_SMARTDNS_LAST_SIGKILL=0",
                "_SMARTDNS_LAST_DNSMASQ_OK=0",
                "_SMARTDNS_USED_DOMESTIC_FB=0",
                f"SMARTDNS_PORT={port}",
                "SMARTDNS_PROBE_DOMAIN=example.com",
                f"SMARTDNS_INIT_SCRIPT='{smartdns_init}'",
                f"DNSMASQ_INIT_SCRIPT='{dnsmasq_init}'",
                f"SMARTDNS_UCI_CONF='{uci_conf}'",
                f"SMARTDNS_CONF_DIR='{conf_dir}'",
                f"SMARTDNS_RENDERED_CONF='{rendered_conf}'",
                f"SMARTDNS_CACHE_FILES='{cache_file}'",
                f"SMARTDNS_STATE_DIR='{state_dir}'",
                f"SMARTDNS_PROC_ROOT='{proc_root}'",
                "SMARTDNS_MISS_THRESHOLD=2",
                "SMARTDNS_RECOVERY_MAX=3",
                "SMARTDNS_RECOVERY_WINDOW=600",
                "SMARTDNS_ALERT_SUPPRESS=3600",
                "SMARTDNS_INIT_TIMEOUT=5",
                "DNSMASQ_INIT_TIMEOUT=5",
                "SMARTDNS_SETTLE_TRIES=2",
                "SMARTDNS_SETTLE_SLEEP=0.01",
                "SMARTDNS_SETTLE_MAX_S=1",
                'date() { printf "%s\\n" "$CLOCK"; }',
                "_proc_alive() { return 0; }",
                "_pids_by_comm() { :; }",
                "nft() { return 0; }",
                'log() { printf "log:%s\\n" "$*"; }',
                '_deliver_alert() { printf "alert:%s\\n" "$*"; }',
                fn_blocks,
            )
        )

    def test_matching_and_invalid_wire_reply_matrix(self):
        probe = function(SOURCE.read_text(encoding="utf-8"), "_smartdns_probe")
        for mode, expected_rc in (
            ("ok", 0),
            ("silent", 1),
            ("wrong-id", 1),
            ("wrong-question", 1),
            ("error", 2),
            ("truncated", 2),
            ("short-answer", 2),
        ):
            with self.subTest(mode=mode):
                server = self.make_server(mode)
                script = (
                    f"SMARTDNS_PORT={server.server_address[1]}\n"
                    "SMARTDNS_PROBE_DOMAIN=example.com\n"
                    'log() { printf "log:%s\\n" "$*"; }\n'
                    + probe
                    + "\n_smartdns_probe\n"
                )
                result = self.run_shell(script)
                self.assertEqual(result.stderr, "", result.stderr)
                self.assertEqual(result.returncode, expected_rc, mode)
                self.assertEqual([q[12:] for q in server.seen], [QUESTION])

    def test_answer_owners_must_resolve_the_queried_name(self):
        outcomes = (
            ("literal-owner", 0), ("uppercase-owner", 0),
            ("unrelated-owner", 2), ("root-owner", 2),
            ("mid-label-pointer", 2), ("header-pointer", 2),
            ("self-pointer", 2), ("reserved-label", 2),
            ("cname", 0), ("cname-reversed", 0), ("cname-chain", 0),
            ("cname-only", 2), ("cname-unrelated", 2), ("cname-loop", 2),
            ("cname-bad-target", 2), ("cname-trailing-data", 2),
            ("cname-conflict", 2), ("cname-with-address", 2),
            ("declared-second-short", 2), ("short-owner", 2),
            ("short-pointer", 2), ("short-record-header", 2),
            ("oversized-label", 2), ("cname-pointer-chain", 0),
            ("name-255", 0), ("name-256", 2),
            ("answer-count-zero", 2), ("answer-count-max-short", 2),
            ("answer-count-two-short", 2), ("answer-count-two-complete", 0),
            ("answer-count-one-complete", 0),
        )
        probe = function(SOURCE.read_text(encoding="utf-8"), "_smartdns_probe")
        for mode, expected in outcomes:
            with self.subTest(mode=mode):
                server = self.make_server(mode)
                script = (
                    f"SMARTDNS_PORT={server.server_address[1]}\n"
                    "SMARTDNS_PROBE_DOMAIN=example.com\n"
                    'log() { printf "log:%s\\n" "$*"; }\n'
                    + probe
                    + "\n_smartdns_probe\n"
                )
                result = self.run_shell(script)
                self.assertEqual(result.stderr, "", result.stderr)
                self.assertEqual(result.returncode, expected, mode)
                self.assertEqual([q[12:] for q in server.seen], [QUESTION])

    def test_refuses_port_53_and_invalid_targets(self):
        probe = function(SOURCE.read_text(encoding="utf-8"), "_smartdns_probe")
        for port_arg, dom_arg in (("53", "example.com"), ("0", "example.com"), ("abc", "example.com"), ("6053", "")):
            with self.subTest(port=port_arg, domain=dom_arg):
                script = (
                    'log() { printf "log:%s\\n" "$*"; }\n'
                    + probe
                    + f'\n_smartdns_probe "{port_arg}" "{dom_arg}"\n'
                )
                res = self.run_shell(script)
                self.assertEqual(res.returncode, 3, res.stdout + res.stderr)
                if port_arg == "53":
                    self.assertIn("refusing SmartDNS probe", res.stdout)

        # Invalid/refused probe configs in _manage_smartdns must return 3 cleanly without
        # mutating _smartdns_misses, restarting services, purging cache, restoring config,
        # or firing recovery exhaustion alerts.
        with tempfile.TemporaryDirectory(prefix="sdns-refuse-") as tmp:
            td = Path(tmp)
            pre = self.harness_prelude(td, 6053)
            make_fake_proc_entry(td / "proc", 209, ["/usr/sbin/smartdns", "-f"], starttime=77)
            cache_p = td / "smartdns.cache"
            cache_p.write_text("preserve-me", encoding="utf-8")
            sd_log = td / "sd.log"
            dm_log = td / "dm.log"
            (td / "init_smartdns.sh").write_text(f'#!/bin/sh\necho "$1" >> "{sd_log}"\n', encoding="utf-8")
            (td / "init_dnsmasq.sh").write_text(f'#!/bin/sh\necho "$1" >> "{dm_log}"\n', encoding="utf-8")
            os.chmod(td / "init_smartdns.sh", 0o755)
            os.chmod(td / "init_dnsmasq.sh", 0o755)
            for proc_present in (True, False):
                proc_dir = td / "proc"
                for child in list(proc_dir.iterdir()):
                    __import__("shutil").rmtree(child, ignore_errors=True)
                if proc_present:
                    make_fake_proc_entry(proc_dir, 209, ["/usr/sbin/smartdns", "-f"], starttime=77)
                for override in ("SMARTDNS_PORT=53", "SMARTDNS_PORT=abc", 'SMARTDNS_PROBE_DOMAIN="bad..domain"'):
                    with self.subTest(proc_present=proc_present, override=override):
                        script = "\n".join(
                            (
                                pre,
                                override,
                                "rc1=0; _manage_smartdns OK || rc1=$?",
                                "rc2=0; _manage_smartdns OK || rc2=$?",
                                'printf "rcs=%s,%s misses=%s ep=%s ex=%s\\n" "$rc1" "$rc2" "$_smartdns_misses" "$_smartdns_episode_attempts" "$_smartdns_budget_exhausted"',
                            )
                        )
                        res = self.run_shell(script)
                        self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
                        self.assertIn("rcs=3,3 misses=0 ep=0 ex=0", res.stdout)
                        self.assertNotIn("alert:", res.stdout)
                        self.assertFalse(sd_log.exists())
                        self.assertFalse(dm_log.exists())
                        self.assertTrue(cache_p.exists())

    def test_live_identities_separation_and_stat_edge_cases(self):
        src = SOURCE.read_text(encoding="utf-8")
        fn_ident = function(src, "_smartdns_live_identities")
        fn_match = function(src, "_smartdns_pid_still_matches")
        with tempfile.TemporaryDirectory(prefix="sdns-proc-") as tmp:
            proc_root = Path(tmp) / "proc"
            # PID 1 must be ignored; zombie & shell/editor must be ignored.
            make_fake_proc_entry(proc_root, 1, ["/usr/sbin/smartdns"], comm="smartdns", state="S", starttime=1)
            make_fake_proc_entry(proc_root, 200, ["/usr/sbin/smartdns", "-f", "-c", "/var/etc/smartdns/smartdns.conf"], comm="smartdns", state="S", starttime=111)
            make_fake_proc_entry(
                proc_root,
                201,
                ["/usr/local/lib/smartdns/lib/ld-linux.so", "/usr/local/lib/smartdns/smartdns", "-f", "-c", "/var/etc/smartdns/smartdns.conf"],
                comm="ld-linux.so",
                state="S",
                starttime=222,
            )
            make_fake_proc_entry(
                proc_root,
                202,
                ["/lib/libc.so", "--library-path", "/usr/local/lib/smartdns/lib", "/usr/local/lib/smartdns/smartdns.real"],
                comm="evil ) name",
                state="T",
                starttime=333,
            )
            make_fake_proc_entry(proc_root, 203, ["/bin/sh", "/etc/rc.common", "/etc/init.d/smartdns", "restart"], comm="smartdns", state="S", starttime=444)
            make_fake_proc_entry(proc_root, 204, ["/usr/bin/vi", "/etc/smartdns/custom.conf"], comm="vi", state="S", starttime=555)
            make_fake_proc_entry(proc_root, 205, ["/usr/sbin/smartdns"], comm="smartdns", state="Z", starttime=666)

            script = "\n".join(
                (
                    f"SMARTDNS_PROC_ROOT='{proc_root}'",
                    fn_ident,
                    fn_match,
                    'ids=$(_smartdns_live_identities)',
                    'printf "ids=%s\\n" "$ids"',
                    '_smartdns_pid_still_matches 201 222 && echo "match201=yes" || echo "match201=no"',
                    '_smartdns_pid_still_matches 201 999 && echo "recycled=yes" || echo "recycled=no"',
                )
            )
            res = self.run_shell(script)
            self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
            self.assertIn("ids=200:111 201:222 202:333\n", res.stdout)
            self.assertIn("match201=yes", res.stdout)
            self.assertIn("recycled=no", res.stdout)

    def test_single_miss_absorbs_jitter_then_second_miss_recovers_and_closes_fds(self):
        with tempfile.TemporaryDirectory(prefix="sdns-recover-") as tmp:
            td = Path(tmp)
            srv = self.make_server("ok", "silent", "ok", "silent", "silent", "ok", "ok")
            pre = self.harness_prelude(td, srv.server_address[1])
            proc_root = td / "proc"
            make_fake_proc_entry(
                proc_root,
                200,
                ["/usr/local/lib/smartdns/lib/ld-linux.so", "/usr/local/lib/smartdns/smartdns"],
                comm="ld-linux.so",
                starttime=111,
            )
            fd_log = td / "fd_check.log"
            restarts_log = td / "restarts.log"
            dm_log = td / "dm.log"
            (td / "smartdns.cache").write_text("stale-cache", encoding="utf-8")

            (td / "init_smartdns.sh").write_text(
                f"""#!/bin/bash
echo "$*" >> "{restarts_log}"
for fd in 9 200; do
  if [ -e "/proc/$$/fd/$fd" ]; then
    echo "LEAK:$fd" >> "{fd_log}"
  else
    echo "CLOSED:$fd" >> "{fd_log}"
  fi
done
if [ "$1" = "stop" ]; then
  printf 'flushed-on-stop\\n' > "{td / "smartdns.cache"}"
  rm -rf "{proc_root}"/*
  exit 0
fi
rm -rf "{proc_root}"/*
cat <<'PY' | python3 - "{proc_root}"
import os, sys
from pathlib import Path
pr = Path(sys.argv[1]) / "210"
pr.mkdir(parents=True, exist_ok=True)
(pr / "cmdline").write_bytes(b"/usr/local/lib/smartdns/lib/ld-linux.so\\x00/usr/local/lib/smartdns/smartdns\\x00")
rest = ["S", "1", "210", "210"] + ["0"] * 15 + ["222", "100", "0"]
(pr / "stat").write_text("210 (ld-linux.so) " + " ".join(rest) + "\\n")
PY
""",
                encoding="utf-8",
            )
            (td / "init_dnsmasq.sh").write_text(
                f"""#!/bin/bash
echo "$*" >> "{dm_log}"
for fd in 9 200; do
  if [ -e "/proc/$$/fd/$fd" ]; then
    echo "DM_LEAK:$fd" >> "{fd_log}"
  else
    echo "DM_CLOSED:$fd" >> "{fd_log}"
  fi
done
""",
                encoding="utf-8",
            )
            os.chmod(td / "init_smartdns.sh", 0o755)
            os.chmod(td / "init_dnsmasq.sh", 0o755)

            script = "\n".join(
                (
                    f'exec 9>"{td}/l9" 200>"{td}/l200"',
                    pre,
                    "CLOCK=10000; _run_observability_probes; wait",
                    "CLOCK=10030; _run_observability_probes; wait",
                    'printf "after_miss1_misses=%s\\n" "$_smartdns_misses"',
                    "CLOCK=10060; _run_observability_probes; wait",
                    'printf "after_jitter_ok_misses=%s\\n" "$_smartdns_misses"',
                    "CLOCK=10090; _run_observability_probes; wait",
                    "CLOCK=10120; _run_observability_probes; wait",
                    'printf "after_recovery_misses=%s ep=%s win=%s\\n" "$_smartdns_misses" "$_smartdns_episode_attempts" "$_SMARTDNS_RECOVERY_TIMES"',
                )
            )
            res = self.run_shell(script)
            self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
            self.assertIn("after_miss1_misses=1", res.stdout)
            self.assertIn("after_jitter_ok_misses=0", res.stdout)
            self.assertIn("SmartDNS recovery succeeded (attempt 1/3, pid=210, sigkill=0, config_restored=0)", res.stdout)
            self.assertIn("after_recovery_misses=0 ep=0 win=10120", res.stdout)
            self.assertFalse((td / "smartdns.cache").exists())
            self.assertEqual(restarts_log.read_text().splitlines(), ["stop", "start"])
            self.assertEqual(dm_log.read_text().splitlines(), ["restart"])
            fd_txt = fd_log.read_text()
            self.assertNotIn("LEAK", fd_txt)
            self.assertIn("CLOSED:9", fd_txt)
            self.assertIn("DM_CLOSED:200", fd_txt)
            self.assertTrue((td / "state" / "last-good.tar.gz").is_file())
            ledger_rows = [json.loads(line) for line in (td / "state" / "recovery-ledger.jsonl").read_text().splitlines()]
            self.assertEqual(len(ledger_rows), 1)
            self.assertEqual(ledger_rows[0]["outcome"], "recovered")
            self.assertEqual(ledger_rows[0]["post_pids"], ["210:222"])
            self.assertTrue(ledger_rows[0]["dnsmasq_restarted"])

    def test_hung_process_ignoring_sigterm_escalates_to_verified_sigkill(self):
        # Launch a real background child whose real /proc/<pid>/cmdline argv[0] is
        # literally "smartdns" and which ignores SIGTERM, then verify watchdog escalates
        # with real SIGKILL against real /proc!
        stub = subprocess.Popen(
            [
                "/bin/bash",
                "-c",
                'exec -a smartdns /usr/bin/python3 -c "import signal,time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(30)"',
            ],
            stdout=subprocess.DEVNULL,
            stderr=subprocess.DEVNULL,
        )
        self.addCleanup(lambda: (stub.kill(), stub.wait()) if stub.poll() is None else None)
        time.sleep(0.2)
        self.assertIsNone(stub.poll())

        with tempfile.TemporaryDirectory(prefix="sdns-hung-") as tmp:
            td = Path(tmp)
            # Initially alive + silent x2, then post-SIGKILL settle probe succeeds.
            srv = self.make_server("silent", "silent", "ok", default_mode="ok")
            pre = self.harness_prelude(td, srv.server_address[1])
            restarts = td / "restarts.log"
            spawned_pid_file = td / "new_pid.txt"

            (td / "init_smartdns.sh").write_text(
                f"""#!/bin/bash
echo "$1" >> "{restarts}"
if [ "$1" = "stop" ]; then
  # Graceful stop tries SIGTERM on the hung process (ignored!) and returns without killing it.
  kill -TERM {stub.pid} 2>/dev/null || true
  exit 0
fi
# After SIGKILL killed {stub.pid}, start launches a clean replacement process in background.
/bin/bash -c 'exec -a smartdns /usr/bin/python3 -c "import time; time.sleep(15)"' </dev/null >/dev/null 2>&1 &
echo $! > "{spawned_pid_file}"
""",
                encoding="utf-8",
            )
            (td / "init_dnsmasq.sh").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            os.chmod(td / "init_smartdns.sh", 0o755)
            os.chmod(td / "init_dnsmasq.sh", 0o755)

            # Use REAL /proc with a genuine replacement process and safe restore no-op.
            pre_real_proc = pre.replace(f"SMARTDNS_PROC_ROOT='{td / 'proc'}'", "SMARTDNS_PROC_ROOT='/proc'")
            script = "\n".join(
                (
                    pre_real_proc,
                    "SMARTDNS_SETTLE_TRIES=30",
                    "SMARTDNS_SETTLE_SLEEP=0.05",
                    "SMARTDNS_SETTLE_MAX_S=4",
                    '_smartdns_config_ctl() { [ "$1" = "restore" ] && return 3; return 0; }',
                    "_manage_smartdns",
                    "_manage_smartdns",
                    "wait",
                )
            )
            try:
                res = self.run_shell(script)
                self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
                self.assertIsNotNone(stub.poll())
                self.assertEqual(stub.poll(), -signal.SIGKILL)
                self.assertIn(f"WARN: SmartDNS PID {stub.pid} survived graceful stop, escalating to SIGKILL", res.stdout)
                self.assertIn("sigkill=1", res.stdout)
                self.assertEqual(restarts.read_text().splitlines(), ["stop", "start"])
            finally:
                if spawned_pid_file.is_file():
                    try:
                        os.kill(int(spawned_pid_file.read_text().strip()), signal.SIGKILL)
                    except OSError:
                        pass

    def test_persistent_fault_caps_at_3_and_never_loops_even_across_windows(self):
        with tempfile.TemporaryDirectory(prefix="sdns-persist-") as tmp:
            td = Path(tmp)
            srv = self.make_server("ok", default_mode="error")
            pre = self.harness_prelude(td, srv.server_address[1])
            proc_root = td / "proc"
            make_fake_proc_entry(proc_root, 300, ["/usr/sbin/smartdns"], starttime=10)
            restarts = td / "restarts.log"
            dm_restarts = td / "dm.log"
            saved_proc = td / "proc_300_saved"
            # Mock init removes 300 on stop and restarts it with bumped starttime so stop/start avoids SIGKILL.
            (td / "init_smartdns.sh").write_text(
                f"""#!/bin/bash
echo "$1" >> "{restarts}"
if [ "$1" = "stop" ]; then
  [ -d "{proc_root}/300" ] && mv "{proc_root}/300" "{saved_proc}"
  exit 0
fi
[ -d "{saved_proc}" ] && mv "{saved_proc}" "{proc_root}/300"
cat <<'PY' | python3 - "{proc_root}/300/stat"
import sys
from pathlib import Path
p = Path(sys.argv[1])
parts = p.read_text().split()
parts[21] = str(int(parts[21]) + 1)
p.write_text(" ".join(parts) + "\\n")
PY
""",
                encoding="utf-8",
            )
            (td / "init_dnsmasq.sh").write_text(f'#!/bin/sh\necho "$1" >> "{dm_restarts}"\n', encoding="utf-8")
            os.chmod(td / "init_smartdns.sh", 0o755)
            os.chmod(td / "init_dnsmasq.sh", 0o755)

            script = "\n".join(
                (
                    pre,
                    "_alert_last_ts=10000",
                    "CLOCK=10000; _manage_smartdns",
                    "CLOCK=10030; _manage_smartdns",
                    "CLOCK=10060; _manage_smartdns || true",
                    "CLOCK=10090; _manage_smartdns || true",
                    "CLOCK=10120; _manage_smartdns || true",
                    "CLOCK=10150; _manage_smartdns || true",
                    "CLOCK=10800; _manage_smartdns || true",
                    "CLOCK=12000; _manage_smartdns || true",
                    "CLOCK=15000; _manage_smartdns || true",
                    "wait",
                    'printf "ep_before_clear=%s ex=%s\\n" "$_smartdns_episode_attempts" "$_smartdns_budget_exhausted"',
                )
            )
            res = self.run_shell(script)
            self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
            self.assertEqual(restarts.read_text().splitlines(), ["stop", "start"] * 3, res.stdout)
            self.assertEqual(res.stdout.count("alert:SmartDNS recovery budget exhausted"), 1, res.stdout)
            self.assertNotIn("Alert rate-limited", res.stdout)
            self.assertIn("ep_before_clear=3 ex=1", res.stdout)

            srv2 = self.make_server("ok", "error", "error", default_mode="ok")
            pre2 = self.harness_prelude(td, srv2.server_address[1])
            dm_restarts.unlink()
            restarts.unlink()
            script2 = "\n".join(
                (
                    pre2,
                    "_smartdns_episode_attempts=3; _smartdns_budget_exhausted=1; _smartdns_misses=2",
                    "CLOCK=15030; _manage_smartdns",
                    'printf "cleared_ep=%s cleared_ex=%s\\n" "$_smartdns_episode_attempts" "$_smartdns_budget_exhausted"',
                    "CLOCK=15060; _manage_smartdns",
                    "CLOCK=15090; _manage_smartdns",
                )
            )
            res2 = self.run_shell(script2)
            self.assertEqual(res2.returncode, 0, res2.stderr + res2.stdout)
            self.assertIn("cleared_ep=0 cleared_ex=0", res2.stdout)
            self.assertIn("SmartDNS recovery succeeded", res2.stdout)
            self.assertEqual(restarts.read_text().splitlines(), ["stop", "start"])
            self.assertEqual(len(dm_restarts.read_text().splitlines()), 2)

    def test_exhausted_alert_cooldown_expiry_and_backward_clock(self):
        with tempfile.TemporaryDirectory(prefix="sdns-alertcd-") as tmp:
            td = Path(tmp)
            pre = self.harness_prelude(td, 6053)
            deliver_log = td / "delivered.log"
            script = "\n".join(
                (
                    pre,
                    "SMARTDNS_ALERT_SUPPRESS=3600",
                    f'_deliver_alert() {{ printf "%s|%s|%s|%s\\n" "$1" "$2" "$3" "$4" >> "{deliver_log}"; }}',
                    "CLOCK=10000; _smartdns_exhausted_alert 'ep1'; wait",
                    "CLOCK=10500; _smartdns_exhausted_alert 'ep2_suppressed'; wait",
                    "CLOCK=13700; _smartdns_exhausted_alert 'ep3_expired'; wait",
                    "CLOCK=12000; _smartdns_exhausted_alert 'ep4_backclock'; wait",
                    f'rm -f "{td / "state" / "smartdns_exhausted.stamp"}"',
                    "SMARTDNS_ALERT_SUPPRESS=172800",
                    "CLOCK=20000; _smartdns_exhausted_alert 'ep5_long_first'; wait",
                    "CLOCK=25000; _smartdns_exhausted_alert 'ep6_long_suppressed'; wait",
                    "CLOCK=19000; _smartdns_exhausted_alert 'ep7_long_backclock'; wait",
                )
            )
            res = self.run_shell(script)
            self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
            self.assertIn("SmartDNS exhaustion alert suppressed (500s < 3600s)", res.stdout)
            self.assertIn("SmartDNS exhaustion alert suppressed (5000s < 172800s)", res.stdout)
            lines = deliver_log.read_text(encoding="utf-8").splitlines()
            self.assertEqual(len(lines), 5, lines)
            self.assertIn("ep1|yes|fault:smartdns", lines[0])
            self.assertIn("ep3_expired|yes|fault:smartdns", lines[1])
            self.assertIn("ep4_backclock|yes|fault:smartdns", lines[2])
            self.assertIn("ep5_long_first|yes|fault:smartdns", lines[3])
            self.assertIn("ep7_long_backclock|yes|fault:smartdns", lines[4])

    def test_flapping_budget_and_ntp_backward_clock_clamp(self):
        with tempfile.TemporaryDirectory(prefix="sdns-flap-") as tmp:
            td = Path(tmp)
            modes = [
                "error", "error", "ok",
                "error", "error", "ok",
                "error", "error", "ok",
                "error", "error",
                "error",
                "error", "ok",
            ]
            srv = self.make_server(*modes, default_mode="ok")
            pre = self.harness_prelude(td, srv.server_address[1])
            proc_root = td / "proc"
            make_fake_proc_entry(proc_root, 400, ["/usr/sbin/smartdns"], starttime=1)
            restarts = td / "restarts.log"
            saved_proc = td / "proc_400_saved"
            (td / "init_smartdns.sh").write_text(
                f"""#!/bin/bash
echo "$1" >> "{restarts}"
if [ "$1" = "stop" ]; then
  [ -d "{proc_root}/400" ] && mv "{proc_root}/400" "{saved_proc}"
  exit 0
fi
[ -d "{saved_proc}" ] && mv "{saved_proc}" "{proc_root}/400"
cat <<'PY' | python3 - "{proc_root}/400/stat"
import sys
from pathlib import Path
p = Path(sys.argv[1])
parts = p.read_text().split()
parts[21] = str(int(parts[21]) + 1)
p.write_text(" ".join(parts) + "\\n")
PY
""",
                encoding="utf-8",
            )
            (td / "init_dnsmasq.sh").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            os.chmod(td / "init_smartdns.sh", 0o755)
            os.chmod(td / "init_dnsmasq.sh", 0o755)

            script = "\n".join(
                (
                    pre,
                    "CLOCK=10000; _manage_smartdns; _manage_smartdns",
                    "CLOCK=10100; _manage_smartdns; _manage_smartdns",
                    "CLOCK=10200; _manage_smartdns; _manage_smartdns",
                    "CLOCK=10300; _manage_smartdns || true; _manage_smartdns || true",
                    "CLOCK=10050; _manage_smartdns || true",
                    "wait",
                    'printf "clamped_times=%s\\n" "$_SMARTDNS_RECOVERY_TIMES"',
                    "CLOCK=10605; _manage_smartdns",
                )
            )
            res = self.run_shell(script)
            self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
            self.assertEqual(restarts.read_text().splitlines(), ["stop", "start"] * 4, res.stdout)
            self.assertIn("clamped_times=10000 10050 10050", res.stdout)
            self.assertEqual(res.stdout.count("alert:SmartDNS recovery budget exhausted"), 1, res.stdout)
            self.assertIn("CRITICAL: SmartDNS recovery budget exhausted (episode=0/3, window=3/3 in 600s):", res.stdout)

    def test_config_ctl_guards_corrupt_tar_umask0177_and_atomic_restore(self):
        with tempfile.TemporaryDirectory(prefix="sdns-cfg-") as tmp:
            td = Path(tmp)
            pre = self.harness_prelude(td, 6053)
            conf_dir = td / "etc_smartdns"
            uci_conf = td / "etc_config_smartdns"
            rendered = td / "var_smartdns.conf"
            state_dir = td / "state"
            (conf_dir / "conf.d").mkdir(parents=True, exist_ok=True)
            (conf_dir / "conf.d" / "good.conf").write_text("domain-rules /good.test/ -address 1.2.3.4\n")
            (conf_dir / "keep.cache").write_text("runtime-cache")
            orig_ns = max(uci_conf.stat().st_mtime_ns, (conf_dir / "custom.conf").stat().st_mtime_ns, (conf_dir / "conf.d" / "good.conf").stat().st_mtime_ns) + 1_000_000
            os.utime(rendered, ns=(orig_ns, orig_ns))

            orig_custom = (conf_dir / "custom.conf").read_text()
            orig_uci = uci_conf.read_text()
            orig_rend = rendered.read_text()

            # 1. Snapshot under umask 0177
            res = self.run_shell("\n".join(("umask 0177", pre, '_smartdns_config_ctl snapshot "500:10" "10000"')))
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertIn("snapshotted", res.stdout)
            self.assertEqual(stat.S_IMODE(state_dir.stat().st_mode), 0o700)

            # 2. Unloaded edit with same proc_ids must NOT overwrite last-good (exit 4)
            (conf_dir / "custom.conf").write_text("broken syntax line\n")
            cur_src_ns = (conf_dir / "custom.conf").stat().st_mtime_ns
            os.utime(rendered, ns=(cur_src_ns + 5_000_000, cur_src_ns + 5_000_000))
            res2 = self.run_shell("\n".join(("umask 0177", pre, '_smartdns_config_ctl snapshot "500:10" "10030"')))
            self.assertEqual(res2.returncode, 4, res2.stdout + res2.stderr)
            self.assertIn("skipped_unloaded_same_proc", res2.stdout)

            # 3. Source edited newer than rendered -> even with NEW proc_ids, refuse snapshot (exit 4)
            t_src = rendered.stat().st_mtime_ns + 5_000_000
            os.utime(conf_dir / "custom.conf", ns=(t_src, t_src))
            res3 = self.run_shell("\n".join(("umask 0177", pre, '_smartdns_config_ctl snapshot "501:20" "10060"')))
            self.assertEqual(res3.returncode, 4, res3.stdout + res3.stderr)
            self.assertIn("skipped_source_newer_than_rendered", res3.stdout)

            # 4. Break UCI, delete rendered bind, add rogue file, then restore!
            uci_conf.write_text("config smartdns\n\toption enabled '0'\n")
            rendered.write_text("# missing bind\n")
            (conf_dir / "conf.d" / "rogue.conf").write_text("bogus\n")
            res4 = self.run_shell("\n".join(("umask 0177", pre, "_smartdns_config_ctl restore")))
            self.assertEqual(res4.returncode, 0, res4.stdout + res4.stderr)
            self.assertEqual((conf_dir / "custom.conf").read_text(), orig_custom)
            self.assertEqual(stat.S_IMODE((conf_dir / "custom.conf").stat().st_mode), 0o644)
            self.assertEqual(uci_conf.read_text(), orig_uci)
            self.assertEqual(rendered.read_text(), orig_rend)
            self.assertFalse((conf_dir / "conf.d" / "rogue.conf").exists())
            self.assertEqual((conf_dir / "keep.cache").read_text(), "runtime-cache")
            self.assertTrue((state_dir / "rejected-config" / "uci").is_file())
            self.assertTrue((state_dir / "rejected-config" / "conf" / "conf.d" / "rogue.conf").is_file())

            # 5. Re-running restore when matching returns 3 (already_matches)
            res5 = self.run_shell("\n".join((pre, "_smartdns_config_ctl restore")))
            self.assertEqual(res5.returncode, 3, res5.stdout + res5.stderr)

            # 6. Tampering tar fails closed with rc=2
            tar_p = state_dir / "last-good.tar.gz"
            saved_tar = tar_p.read_bytes()
            tar_p.write_bytes(b"corrupt")
            uci_conf.write_text("config smartdns\n\toption enabled '0'\n")
            res6 = self.run_shell("\n".join((pre, "_smartdns_config_ctl restore")))
            self.assertEqual(res6.returncode, 2, res6.stdout + res6.stderr)
            self.assertIn("tar_sha_mismatch", res6.stdout)
            tar_p.write_bytes(saved_tar)

    def test_precreated_permissive_state_dir_is_tightened_to_0700(self):
        with tempfile.TemporaryDirectory() as tmp:
            td = Path(tmp)
            pre = self.harness_prelude(td, 6053)
            state_dir = td / "state"
            state_dir.mkdir(mode=0o755, exist_ok=True)
            os.chmod(state_dir, 0o755)
            self.assertEqual(stat.S_IMODE(state_dir.stat().st_mode), 0o755)
            res = self.run_shell("\n".join((pre, '_smartdns_config_ctl snapshot "500:10" "10000"')))
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)
            self.assertEqual(stat.S_IMODE(state_dir.stat().st_mode), 0o700)

            os.chmod(state_dir, 0o755)
            res_rec = self.run_shell(
                "\n".join((
                    pre,
                    '_smartdns_config_ctl record-ledger 10001 "unit_test" "500:10" "501:20" 0 0 1 1 1 "recovered"',
                ))
            )
            self.assertEqual(res_rec.returncode, 0, res_rec.stdout + res_rec.stderr)
            self.assertEqual(stat.S_IMODE(state_dir.stat().st_mode), 0o700)

            os.chmod(state_dir, 0o755)
            (td / "etc_config_smartdns").write_text("config smartdns\n\toption enabled '0'\n")
            res_rst = self.run_shell("\n".join((pre, "_smartdns_config_ctl restore")))
            self.assertEqual(res_rst.returncode, 0, res_rst.stdout + res_rst.stderr)
            self.assertEqual(stat.S_IMODE(state_dir.stat().st_mode), 0o700)
            self.assertEqual(stat.S_IMODE((state_dir / "rejected-config").stat().st_mode), 0o700)

    def test_config_ctl_preflight_tar_safety_status_utf8_and_tmp_cleanup(self):
        import io
        import tarfile

        with tempfile.TemporaryDirectory() as tmp:
            td = Path(tmp)
            pre = self.harness_prelude(td, 6053)
            state_dir = td / "state"
            uci_conf = td / "etc_config_smartdns"
            conf_dir = td / "etc_smartdns"
            rendered_conf = td / "var_smartdns.conf"
            orig_uci = uci_conf.read_text(encoding="utf-8")
            orig_rend = rendered_conf.read_text(encoding="utf-8")

            r_has0 = self.run_shell("\n".join((pre, "_smartdns_config_ctl has-last-good")))
            self.assertEqual(r_has0.returncode, 1)
            self.assertIn("missing_last_good", r_has0.stdout)

            r_st0 = self.run_shell("\n".join((pre, "_smartdns_config_ctl status")))
            self.assertEqual(r_st0.returncode, 0)
            st0 = json.loads(r_st0.stdout)
            self.assertEqual(st0["last_good"], "missing_last_good")
            self.assertEqual(st0["last_good_digest"], "")

            for bad_uci, err_tok in (
                ("config smartdns\n\toption enabled '0'\n", "uci_disabled"),
                ("config smartdns\n\toption enabled 0 # disabled\n", "uci_disabled"),
                ("config smartdns\n\toption enabled '1'\n\toption port '53'\n", "invalid_uci_port"),
                ("config smartdns\n\toption enabled '1'\n\toption port 53 # dns\n", "invalid_uci_port"),
                ("config smartdns\n\toption enabled '1'\n\toption port 'bad'\n", "invalid_uci_port"),
                ("config server\n\toption ip '1.1.1.1'\n", "missing_smartdns_section"),
            ):
                uci_conf.write_text(bad_uci, encoding="utf-8")
                res = self.run_shell("\n".join((pre, '_smartdns_config_ctl snapshot "500:10" "10000"')))
                self.assertEqual(res.returncode, 1, res.stdout + res.stderr)
                self.assertIn(err_tok, res.stdout)

            # Unquoted UCI options with inline comments on enabled/port must parse cleanly.
            uci_conf.write_text(
                "config smartdns\n\toption enabled 1 # ok\n\toption port 6053 # custom port\n",
                encoding="utf-8",
            )
            now_ok_ns = max((uci_conf.stat().st_mtime_ns, (conf_dir / "custom.conf").stat().st_mtime_ns)) + 1_500_000
            os.utime(rendered_conf, ns=(now_ok_ns, now_ok_ns))
            r_comment_ok = self.run_shell("\n".join((pre, "_smartdns_config_ctl status")))
            self.assertEqual(r_comment_ok.returncode, 0, r_comment_ok.stdout + r_comment_ok.stderr)
            self.assertTrue(json.loads(r_comment_ok.stdout)["preflight_ok"], r_comment_ok.stdout)

            uci_conf.write_text(orig_uci, encoding="utf-8")
            rendered_conf.write_text("# no bind line\n", encoding="utf-8")
            r_nobind = self.run_shell("\n".join((pre, '_smartdns_config_ctl snapshot "500:10" "10000"')))
            self.assertEqual(r_nobind.returncode, 1)
            self.assertIn("missing_rendered_bind", r_nobind.stdout)

            uci_conf.unlink()
            rendered_conf.write_text(orig_rend, encoding="utf-8")
            r_nouci = self.run_shell("\n".join((pre, '_smartdns_config_ctl snapshot "500:10" "10000"')))
            self.assertEqual(r_nouci.returncode, 1)
            self.assertIn("missing_uci", r_nouci.stdout)
            uci_conf.write_text(orig_uci, encoding="utf-8")

            rendered_conf.unlink()
            r_norend = self.run_shell("\n".join((pre, '_smartdns_config_ctl snapshot "500:10" "10000"')))
            self.assertEqual(r_norend.returncode, 1)
            self.assertIn("missing_rendered", r_norend.stdout)
            rendered_conf.write_text(orig_rend, encoding="utf-8")

            # Leftover .tmp.<pid> staging files inside conf_dir must be skipped.
            (conf_dir / "custom.conf.tmp.99999").write_text("partial", encoding="utf-8")
            now_ns = max((uci_conf.stat().st_mtime_ns, (conf_dir / "custom.conf").stat().st_mtime_ns)) + 2_000_000
            os.utime(rendered_conf, ns=(now_ns, now_ns))
            r_snap = self.run_shell("\n".join((pre, '_smartdns_config_ctl snapshot "500:10" "10000"')))
            self.assertEqual(r_snap.returncode, 0, r_snap.stdout + r_snap.stderr)
            meta = json.loads((state_dir / "last-good.json").read_text(encoding="utf-8"))
            self.assertNotIn("conf/custom.conf.tmp.99999", meta["files"])
            self.assertEqual(self.run_shell("\n".join((pre, "_smartdns_config_ctl has-last-good"))).returncode, 0)
            st_ok = json.loads(self.run_shell("\n".join((pre, "_smartdns_config_ctl status"))).stdout)
            self.assertEqual(st_ok["last_good"], "ok")
            self.assertEqual(st_ok["last_good_digest"], meta["digest"])
            self.assertTrue(st_ok["preflight_ok"])

            # Non-UTF-8 corrupt last-good.json must be handled gracefully and healed on next snapshot.
            (state_dir / "last-good.json").write_bytes(b"\xff\xfe{corrupt")
            r_badutf = self.run_shell("\n".join((pre, "_smartdns_config_ctl has-last-good")))
            self.assertEqual(r_badutf.returncode, 1)
            self.assertIn("unreadable_last_good", r_badutf.stdout)
            self.assertEqual(self.run_shell("\n".join((pre, '_smartdns_config_ctl snapshot "500:10" "10001"'))).returncode, 0)
            self.assertEqual(self.run_shell("\n".join((pre, "_smartdns_config_ctl has-last-good"))).returncode, 0)

            # Crafted archives must fail tar safety checks cleanly.
            tar_p = state_dir / "last-good.tar.gz"
            meta_p = state_dir / "last-good.json"
            good_meta = meta_p.read_bytes()
            good_tar = tar_p.read_bytes()

            def write_crafted_tar(members, expected_map=None):
                buf = io.BytesIO()
                with tarfile.open(fileobj=buf, mode="w:gz") as tf:
                    for name, payload, sym_target in members:
                        ti = tarfile.TarInfo(name)
                        if sym_target is not None:
                            ti.type = tarfile.SYMTYPE
                            ti.linkname = sym_target
                            tf.addfile(ti)
                        else:
                            ti.size = len(payload)
                            tf.addfile(ti, io.BytesIO(payload))
                tb = buf.getvalue()
                tar_p.write_bytes(tb)
                m = json.loads(good_meta.decode("utf-8"))
                m["tar_sha256"] = __import__("hashlib").sha256(tb).hexdigest()
                if expected_map is not None:
                    m["files"] = expected_map
                meta_p.write_text(json.dumps(m), encoding="utf-8")

            uci_conf.write_text("config smartdns\n\toption enabled '0'\n", encoding="utf-8")
            write_crafted_tar([("uci", b"", "/etc/passwd"), ("rendered", orig_rend.encode(), None)])
            r_sym = self.run_shell("\n".join((pre, "_smartdns_config_ctl restore")))
            self.assertEqual(r_sym.returncode, 2)
            self.assertIn("unsafe_tar_member_type", r_sym.stdout)

            write_crafted_tar([("../escape", b"bad", None), ("rendered", orig_rend.encode(), None)])
            r_trav = self.run_shell("\n".join((pre, "_smartdns_config_ctl restore")))
            self.assertEqual(r_trav.returncode, 2)
            self.assertIn("unsafe_tar_member_path", r_trav.stdout)

            write_crafted_tar([("uci", orig_uci.encode(), None), ("rendered", orig_rend.encode(), None)])
            r_man = self.run_shell("\n".join((pre, "_smartdns_config_ctl restore")))
            self.assertEqual(r_man.returncode, 2)
            self.assertIn("tar_manifest_mismatch", r_man.stdout)

            bad_sha_files = json.loads(good_meta.decode("utf-8"))["files"]
            bad_sha_files["uci"] = {"sha256": "0" * 64, "mode": 0o600}
            write_crafted_tar(
                [
                    ("uci", orig_uci.encode(), None),
                    ("rendered", orig_rend.encode(), None),
                    ("conf/custom.conf", (conf_dir / "custom.conf").read_bytes(), None),
                ],
                expected_map=bad_sha_files,
            )
            r_msha = self.run_shell("\n".join((pre, "_smartdns_config_ctl restore")))
            self.assertEqual(r_msha.returncode, 2)
            self.assertIn("member_sha_mismatch", r_msha.stdout)

            meta_p.write_bytes(good_meta)
            tar_p.write_bytes(good_tar)

            # Failed atomic replace must clean up temporary .tmp.<pid> staging files.
            uci_conf.unlink()
            uci_conf.mkdir()
            r_tmpclean = self.run_shell("\n".join((pre, "_smartdns_config_ctl restore")))
            self.assertNotEqual(r_tmpclean.returncode, 0)
            self.assertEqual([p.name for p in td.iterdir() if ".tmp." in p.name], [])
            uci_conf.rmdir()
            uci_conf.write_text(orig_uci, encoding="utf-8")

    def test_vpn_outage_skips_restart_when_domestic_anchor_resolves_and_defaults_baidu(self):
        source = SOURCE.read_text(encoding="utf-8")
        self.assertIn('SMARTDNS_PROBE_DOMAIN="${SMARTDNS_PROBE_DOMAIN:-baidu.com}"', source)
        with tempfile.TemporaryDirectory() as tmp:
            td = Path(tmp)
            restarts = td / "restarts.log"
            dm_restarts = td / "dm.log"

            class SplitHandler(socketserver.BaseRequestHandler):
                def handle(self):
                    data, sock = self.request
                    txid = data[:2]
                    labels = []
                    pos = 12
                    while pos < len(data) and data[pos] != 0:
                        ln = data[pos]
                        labels.append(data[pos + 1:pos + 1 + ln].decode("ascii").lower())
                        pos += 1 + ln
                    qname = ".".join(labels)
                    end_q = pos + 5
                    if qname == "baidu.com" and not (td / "fail_domestic").exists():
                        hdr = txid + struct.pack(">5H", 0x8180, 1, 1, 0, 0)
                        ans = b"\xc0\x0c" + struct.pack(">HHIH", 1, 1, 60, 4) + socket.inet_pton(socket.AF_INET, "203.0.113.20")
                        sock.sendto(hdr + data[12:end_q] + ans, self.client_address)
                    else:
                        sock.sendto(txid + b"\x81\x82" + data[4:6] + b"\x00\x00\x00\x00\x00\x00" + data[12:], self.client_address)

            class ThreadedUDP(socketserver.ThreadingMixIn, socketserver.UDPServer):
                daemon_threads = True

            srv = ThreadedUDP(("127.0.0.1", 0), SplitHandler)
            threading.Thread(target=srv.serve_forever, daemon=True).start()
            try:
                pre = self.harness_prelude(td, srv.server_address[1])
                make_fake_proc_entry(td / "proc", 220, ["/usr/sbin/smartdns", "-f"], starttime=444)
                (td / "init_smartdns.sh").write_text(f'#!/bin/sh\necho "$1" >> "{restarts}"\n', encoding="utf-8")
                (td / "init_dnsmasq.sh").write_text(f'#!/bin/sh\necho "$1" >> "{dm_restarts}"\n', encoding="utf-8")
                os.chmod(td / "init_smartdns.sh", 0o755)
                os.chmod(td / "init_dnsmasq.sh", 0o755)

                script = "\n".join(
                    (
                        pre,
                        "CLOCK=10000; _run_observability_probes LOCAL_FAIL",
                        "CLOCK=10030; _run_observability_probes LOCAL_FAIL",
                        "CLOCK=10060; _run_observability_probes TCP_BLOCK",
                        "CLOCK=10090; _run_observability_probes CN",
                        "CLOCK=10120; _run_observability_probes PROXY_BROKEN",
                        'CLOCK=10150; _run_observability_probes ""',
                        'printf "vpn_down_misses=%s ep=%s\\n" "$_smartdns_misses" "$_smartdns_episode_attempts"',
                        "CLOCK=10180; _run_observability_probes",
                        'printf "unknown_misses=%s\\n" "$_smartdns_misses"',
                    )
                )
                res = self.run_shell(script)
                self.assertEqual(res.returncode, 0, res.stderr + res.stdout)
                self.assertIn("vpn_down_misses=0 ep=0", res.stdout)
                self.assertIn("unknown_misses=1", res.stdout)
                self.assertFalse(restarts.exists())
                self.assertFalse(dm_restarts.exists())
                self.assertFalse((td / "state" / "last-good.tar.gz").exists())

                script_latch = "\n".join(
                    (
                        pre,
                        "_smartdns_episode_attempts=3; _smartdns_budget_exhausted=1; _smartdns_misses=2",
                        "CLOCK=10210; _run_observability_probes LOCAL_FAIL",
                        'printf "cleared=%s,%s,%s\\n" "$_smartdns_episode_attempts" "$_smartdns_budget_exhausted" "$_smartdns_misses"',
                    )
                )
                res_latch = self.run_shell(script_latch)
                self.assertEqual(res_latch.returncode, 0, res_latch.stderr + res_latch.stdout)
                self.assertIn("cleared=0,0,0", res_latch.stdout)
                self.assertFalse(restarts.exists())
                self.assertEqual(dm_restarts.read_text().splitlines(), ["restart"])
                self.assertFalse((td / "state" / "last-good.tar.gz").exists())
                dm_restarts.unlink()

                # When SmartDNS crashes during a tunnel outage while SMARTDNS_PROBE_DOMAIN is foreign,
                # _smartdns_bounce_and_flush must also use domestic fallback to verify recovery cleanly
                # in a single stop+start without spurious config restore or budget failure.
                (td / "proc" / "220" / "stat").unlink()
                (td / "proc" / "220" / "cmdline").unlink()
                (td / "proc" / "220").rmdir()
                make_fake_proc_entry(td / "next_proc", 221, ["/usr/sbin/smartdns", "-f"], starttime=445)
                (td / "init_smartdns.sh").write_text(
                    f'#!/bin/sh\necho "$1" >> "{restarts}"\n'
                    f'if [ "$1" = "start" ]; then cp -r "{td / "next_proc"}/221" "{td / "proc"}/221"; fi\n',
                    encoding="utf-8",
                )
                os.chmod(td / "init_smartdns.sh", 0o755)
                script_dead = "\n".join(
                    (
                        pre,
                        'CLOCK=10240; _run_observability_probes ""',
                        'printf "dead_ep=%s dead_ex=%s dead_misses=%s\\n" "$_smartdns_episode_attempts" "$_smartdns_budget_exhausted" "$_smartdns_misses"',
                    )
                )
                res_dead = self.run_shell(script_dead)
                self.assertEqual(res_dead.returncode, 0, res_dead.stderr + res_dead.stdout)
                self.assertIn("dead_ep=0 dead_ex=0 dead_misses=0", res_dead.stdout)
                self.assertEqual(restarts.read_text().splitlines(), ["stop", "start"])
                self.assertEqual(dm_restarts.read_text().splitlines(), ["restart"])
                self.assertNotIn("restored last-verified", res_dead.stdout)
                self.assertFalse((td / "state" / "last-good.tar.gz").exists())

                # When SmartDNS crashes with corrupt config during a tunnel outage, post-restore
                # _smartdns_bounce_and_flush "$_vpn_health" must still settle via domestic fallback
                # without overwriting an existing pre-outage last-good snapshot.
                res_seed = self.run_shell("\n".join((pre, '_smartdns_config_ctl snapshot "200:111" "10250"')))
                self.assertEqual(res_seed.returncode, 0, res_seed.stderr + res_seed.stdout)
                uci_p = td / "etc_config_smartdns"
                uci_p.write_text("config smartdns\n\toption enabled '0'\n", encoding="utf-8")
                __import__("shutil").rmtree(td / "proc" / "221", ignore_errors=True)
                restarts.unlink()
                dm_restarts.unlink()
                (td / "init_smartdns.sh").write_text(
                    f'#!/bin/sh\necho "$1" >> "{restarts}"\n'
                    f'if [ "$1" = "start" ] && grep -q "enabled \'1\'" "{uci_p}"; then cp -r "{td / "next_proc"}/221" "{td / "proc"}/221"; fi\n',
                    encoding="utf-8",
                )
                os.chmod(td / "init_smartdns.sh", 0o755)
                script_restore_outage = "\n".join(
                    (
                        pre,
                        'CLOCK=10270; _run_observability_probes ""',
                        'printf "rst_ep=%s rst_ex=%s rst_misses=%s\\n" "$_smartdns_episode_attempts" "$_smartdns_budget_exhausted" "$_smartdns_misses"',
                    )
                )
                res_rst = self.run_shell(script_restore_outage)
                self.assertEqual(res_rst.returncode, 0, res_rst.stderr + res_rst.stdout)
                self.assertIn("rst_ep=0 rst_ex=0 rst_misses=0", res_rst.stdout)
                self.assertIn("restored last-verified", res_rst.stdout)
                self.assertEqual(restarts.read_text().splitlines(), ["stop", "start", "stop", "start"])
                self.assertEqual(dm_restarts.read_text().splitlines(), ["restart", "restart"])
                meta_after = json.loads((td / "state" / "last-good.json").read_text(encoding="utf-8"))
                self.assertEqual(meta_after["verified_proc"], ["200:111"])
                __import__("shutil").rmtree(td / "state", ignore_errors=True)

                # Reset fake proc 220 & logs for fail_domestic recovery test below.
                for ch in list((td / "proc").iterdir()):
                    __import__("shutil").rmtree(ch, ignore_errors=True)
                make_fake_proc_entry(td / "proc", 220, ["/usr/sbin/smartdns", "-f"], starttime=444)
                restarts.unlink()
                dm_restarts.unlink()

                # Default zero-arg _smartdns_probe must query domestic baidu.com.
                probe_fn = function(source, "_smartdns_probe")
                r_def_ok = self.run_shell(
                    f"SMARTDNS_PORT={srv.server_address[1]}\n"
                    'log() { printf "log:%s\\n" "$*"; }\n'
                    + probe_fn
                    + "\n_smartdns_probe\n"
                )
                self.assertEqual(r_def_ok.returncode, 0, r_def_ok.stdout + r_def_ok.stderr)

                # When domestic resolution also fails during timeout (""), SmartDNS itself is broken and recovers.
                (td / "fail_domestic").write_text("1", encoding="utf-8")
                r_def_fail = self.run_shell(
                    f"SMARTDNS_PORT={srv.server_address[1]}\n"
                    'log() { printf "log:%s\\n" "$*"; }\n'
                    + probe_fn
                    + "\n_smartdns_probe\n"
                )
                self.assertEqual(r_def_fail.returncode, 2, r_def_fail.stdout + r_def_fail.stderr)

                make_fake_proc_entry(td / "next_proc", 221, ["/usr/sbin/smartdns", "-f"], starttime=445)
                (td / "init_smartdns.sh").write_text(
                    f'#!/bin/sh\necho "$1" >> "{restarts}"\n'
                    f'if [ "$1" = "stop" ]; then rm -f "{td / "fail_domestic"}"; rm -rf "{td / "proc"}/220"; exit 0; fi\n'
                    f'if [ "$1" = "start" ]; then cp -r "{td / "next_proc"}/221" "{td / "proc"}/221"; fi\n',
                    encoding="utf-8",
                )
                os.chmod(td / "init_smartdns.sh", 0o755)
                script2 = "\n".join(
                    (
                        pre,
                        "SMARTDNS_PROBE_DOMAIN=baidu.com",
                        'CLOCK=10000; _run_observability_probes ""',
                        'CLOCK=10030; _run_observability_probes ""',
                        'printf "post_misses=%s post_ep=%s\\n" "$_smartdns_misses" "$_smartdns_episode_attempts"',
                    )
                )
                res2 = self.run_shell(script2)
                self.assertEqual(res2.returncode, 0, res2.stderr + res2.stdout)
                self.assertIn("post_misses=0 post_ep=0", res2.stdout)
                self.assertEqual(restarts.read_text().splitlines(), ["stop", "start"])
            finally:
                srv.shutdown()
                srv.server_close()

    def test_dead_dnsmasq_restart_and_post_reconnect_dns_flush_wiring(self):
        source = SOURCE.read_text(encoding="utf-8")
        m_flush = re.search(
            r'if \[ "\$POST_RECONNECT_DNS_FLUSH" -eq 1 \] && \[ "\$PLATFORM" = "router" \]; then\n.*?\n\t\t\t\t\tfi',
            source,
            re.DOTALL,
        )
        self.assertIsNotNone(m_flush, "missing POST_RECONNECT_DNS_FLUSH block")
        flush_block = m_flush.group(0)

        with tempfile.TemporaryDirectory() as tmp:
            td = Path(tmp)
            srv = self.make_server("ok", default_mode="ok")
            pre = self.harness_prelude(td, srv.server_address[1])
            make_fake_proc_entry(td / "proc", 230, ["/usr/sbin/smartdns", "-f"], starttime=555)
            make_fake_proc_entry(td / "next_proc", 231, ["/usr/sbin/smartdns", "-f"], starttime=556)
            sd_log = td / "sd.log"
            dm_log = td / "dm.log"
            (td / "init_smartdns.sh").write_text(
                f'#!/bin/sh\necho "$1" >> "{sd_log}"\n'
                f'if [ "$1" = "stop" ]; then rm -rf "{td / "proc"}/230"; exit 0; fi\n'
                f'if [ "$1" = "start" ]; then cp -r "{td / "next_proc"}/231" "{td / "proc"}/231"; fi\n',
                encoding="utf-8",
            )
            (td / "init_dnsmasq.sh").write_text(f'#!/bin/sh\necho "$1" >> "{dm_log}"\n', encoding="utf-8")
            os.chmod(td / "init_smartdns.sh", 0o755)
            os.chmod(td / "init_dnsmasq.sh", 0o755)

            script_dm = "\n".join(
                (
                    pre,
                    '_proc_alive() { [ "${1:-}" = "dnsmasq" ] && return 1; return 0; }',
                    "PLATFORM=laptop; _run_observability_probes OK",
                    "PLATFORM=router; _run_observability_probes OK",
                )
            )
            res_dm = self.run_shell(script_dm)
            self.assertEqual(res_dm.returncode, 0, res_dm.stderr + res_dm.stdout)
            self.assertEqual(dm_log.read_text().splitlines(), ["restart"], res_dm.stdout)
            self.assertFalse(sd_log.exists())

            dm_log.unlink()
            script_flush = "\n".join(
                (
                    pre,
                    "POST_RECONNECT_DNS_FLUSH=1",
                    "PLATFORM=laptop",
                    flush_block,
                    "PLATFORM=router",
                    flush_block,
                )
            )
            res_fl = self.run_shell(script_flush)
            self.assertEqual(res_fl.returncode, 0, res_fl.stderr + res_fl.stdout)
            self.assertIn("DNS cache flushed after reconnect", res_fl.stdout)
            self.assertEqual(sd_log.read_text().splitlines(), ["stop", "start"])
            self.assertEqual(dm_log.read_text().splitlines(), ["restart"])

    def test_main_loop_wiring_and_no_legacy_dnsmasq_hup(self):
        source = SOURCE.read_text(encoding="utf-8")
        self.assertIn('\t_run_observability_probes "$health"\n', source)
        self.assertIn('\t\t_manage_smartdns "$_vpn_health" || true\n', source)
        self.assertNotIn("killall -HUP dnsmasq", source)
        self.assertNotIn("nslookup baidu.com 127.0.0.1", source)

    def test_busybox_non_fancy_sleep_fallback_and_sleep_validation(self):
        with tempfile.TemporaryDirectory(prefix="sdns-bb-sleep-") as tmp:
            td = Path(tmp)
            fake_bin = td / "fake_bin"
            fake_bin.mkdir(parents=True, exist_ok=True)
            sleep_log = td / "sleep_calls.log"
            stage_file = td / "stage.txt"
            kill_sent = td / "kill_sent"
            proc_root = td / "proc"
            next_proc = td / "next_proc"
            make_fake_proc_entry(next_proc, 911, ["/usr/sbin/smartdns", "-f"], starttime=778)

            fake_sleep = fake_bin / "sleep"
            fake_sleep.write_text(
                f"""#!/bin/sh
printf '%s\\n' "$*" >> "{sleep_log}"
if [ "${{FAKE_SLEEP_BROKEN:-0}}" = "1" ]; then
    printf "sleep: broken binary\\n" >&2
    exit 1
fi
case "${{1:-}}" in
    '' | *[!0-9]*)
        printf "sleep: invalid number '%s'\\n" "${{1:-}}" >&2
        exit 1
        ;;
esac
stage=""
[ -f "{stage_file}" ] && stage=$(cat "{stage_file}")
case "$stage" in
    subcase_a)
        if [ -f "{kill_sent}" ] && [ -d "{proc_root}/910" ] && [ "$1" = "1" ]; then
            rm -rf "{proc_root}/910"
        elif [ ! -d "{proc_root}/910" ] && [ ! -d "{proc_root}/911" ] && [ "$1" = "1" ]; then
            cp -r "{next_proc}/911" "{proc_root}/911"
        fi
        ;;
    subcase_b|subcase_c1)
        if [ ! -d "{proc_root}/911" ] && [ "$1" = "1" ]; then
            cp -r "{next_proc}/911" "{proc_root}/911"
        fi
        ;;
    subcase_c2)
        if [ -f "{kill_sent}" ] && [ -d "{proc_root}/910" ] && [ "$1" = "1" ]; then
            rm -rf "{proc_root}/910"
        elif [ ! -d "{proc_root}/910" ] && [ ! -d "{proc_root}/911" ] && [ "$1" = "2" ]; then
            cp -r "{next_proc}/911" "{proc_root}/911"
        fi
        ;;
esac
exit 0
""",
                encoding="utf-8",
            )
            os.chmod(fake_sleep, 0o755)
            path_env = {"PATH": f"{fake_bin}:/usr/local/bin:/usr/bin:/bin"}

            # Subcase A: Loop 1 SIGKILL PID drain + Loop 2 settle reuses _no_frac_sleep=1.
            srv_a = self.make_server("ok", default_mode="ok")
            pre_a = self.harness_prelude(td, srv_a.server_address[1])
            make_fake_proc_entry(proc_root, 910, ["/usr/sbin/smartdns", "-f"], starttime=777)
            start_check = td / "start_check.log"
            dm_log = td / "dm.log"
            (td / "init_smartdns.sh").write_text(
                f'#!/bin/sh\nif [ "$1" = "start" ]; then\n'
                f'  if [ -d "{proc_root}/910" ]; then echo "old_alive=1" >> "{start_check}"; '
                f'else echo "old_alive=0" >> "{start_check}"; fi\nfi\nexit 0\n',
                encoding="utf-8",
            )
            (td / "init_dnsmasq.sh").write_text(f'#!/bin/sh\necho "$1" >> "{dm_log}"\n', encoding="utf-8")
            os.chmod(td / "init_smartdns.sh", 0o755)
            os.chmod(td / "init_dnsmasq.sh", 0o755)
            stage_file.write_text("subcase_a", encoding="utf-8")
            script_a = "\n".join(
                (
                    pre_a,
                    "SMARTDNS_SETTLE_TRIES=4",
                    "SMARTDNS_SETTLE_SLEEP=0.2",
                    "SMARTDNS_SETTLE_MAX_S=4",
                    f'kill() {{ [ "${{1:-}}" = "-KILL" ] && [ "${{2:-}}" = "910" ] && : > "{kill_sent}"; return 0; }}',
                    "_smartdns_bounce_and_flush OK",
                    'printf "sigkill=%s dnsmasq=%s\\n" "$_SMARTDNS_LAST_SIGKILL" "$_SMARTDNS_LAST_DNSMASQ_OK"',
                )
            )
            res_a = self.run_shell(script_a, env=path_env)
            self.assertEqual(res_a.returncode, 0, res_a.stderr + res_a.stdout)
            self.assertEqual(res_a.stderr, "", res_a.stderr)
            self.assertIn("sigkill=1 dnsmasq=1", res_a.stdout)
            self.assertEqual(start_check.read_text(encoding="utf-8").splitlines(), ["old_alive=0"])
            self.assertEqual(sleep_log.read_text(encoding="utf-8").splitlines(), ["0.1", "1", "1"])

            # Subcase B: Graceful stop skips Loop 1 (_no_frac_sleep=0), then Loop 2 falls back across 2 polls.
            sleep_log.unlink()
            if (proc_root / "911").exists():
                for child in (proc_root / "911").iterdir():
                    child.unlink()
                (proc_root / "911").rmdir()
            make_fake_proc_entry(proc_root, 910, ["/usr/sbin/smartdns", "-f"], starttime=777)
            srv_b = self.make_server("silent", "ok", default_mode="ok")
            pre_b = self.harness_prelude(td, srv_b.server_address[1])
            (td / "init_smartdns.sh").write_text(
                f'#!/bin/sh\nif [ "$1" = "stop" ]; then rm -rf "{proc_root}/910"; fi\nexit 0\n',
                encoding="utf-8",
            )
            os.chmod(td / "init_smartdns.sh", 0o755)
            stage_file.write_text("subcase_b", encoding="utf-8")
            script_b = "\n".join(
                (
                    pre_b,
                    "SMARTDNS_SETTLE_TRIES=4",
                    "SMARTDNS_SETTLE_SLEEP=0.2",
                    "SMARTDNS_SETTLE_MAX_S=4",
                    "_smartdns_bounce_and_flush OK",
                )
            )
            res_b = self.run_shell(script_b, env=path_env)
            self.assertEqual(res_b.returncode, 0, res_b.stderr + res_b.stdout)
            self.assertEqual(res_b.stderr, "", res_b.stderr)
            self.assertEqual(sleep_log.read_text(encoding="utf-8").splitlines(), ["0.2", "1", "1"])

            # Subcase C1: Invalid or zero SMARTDNS_SETTLE_SLEEP sanitizes to 0.2 before BusyBox fallback.
            stage_file.write_text("subcase_c1", encoding="utf-8")
            for bad_val in ("0", "0.0", "bad", ".2", "0.", "1.2.3"):
                with self.subTest(bad_sleep=bad_val):
                    sleep_log.unlink(missing_ok=True)
                    if (proc_root / "911").exists():
                        for child in (proc_root / "911").iterdir():
                            child.unlink()
                        (proc_root / "911").rmdir()
                    make_fake_proc_entry(proc_root, 910, ["/usr/sbin/smartdns", "-f"], starttime=777)
                    srv_c1 = self.make_server("ok", default_mode="ok")
                    pre_c1 = self.harness_prelude(td, srv_c1.server_address[1])
                    (td / "init_smartdns.sh").write_text(
                        f'#!/bin/sh\nif [ "$1" = "stop" ]; then rm -rf "{proc_root}/910"; fi\nexit 0\n',
                        encoding="utf-8",
                    )
                    os.chmod(td / "init_smartdns.sh", 0o755)
                    script_c1 = "\n".join(
                        (
                            pre_c1,
                            "SMARTDNS_SETTLE_TRIES=2",
                            f"SMARTDNS_SETTLE_SLEEP='{bad_val}'",
                            "SMARTDNS_SETTLE_MAX_S=4",
                            "_smartdns_bounce_and_flush OK",
                        )
                    )
                    res_c1 = self.run_shell(script_c1, env=path_env)
                    self.assertEqual(res_c1.returncode, 0, res_c1.stderr + res_c1.stdout)
                    self.assertEqual(res_c1.stderr, "", res_c1.stderr)
                    self.assertEqual(sleep_log.read_text(encoding="utf-8").splitlines(), ["0.2", "1"])

            # Subcase C2: Explicit integer SMARTDNS_SETTLE_SLEEP=2 still executes even after _no_frac_sleep=1.
            sleep_log.unlink(missing_ok=True)
            kill_sent.unlink(missing_ok=True)
            if (proc_root / "911").exists():
                for child in (proc_root / "911").iterdir():
                    child.unlink()
                (proc_root / "911").rmdir()
            make_fake_proc_entry(proc_root, 910, ["/usr/sbin/smartdns", "-f"], starttime=777)
            srv_c2 = self.make_server("ok", default_mode="ok")
            pre_c2 = self.harness_prelude(td, srv_c2.server_address[1])
            (td / "init_smartdns.sh").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
            os.chmod(td / "init_smartdns.sh", 0o755)
            stage_file.write_text("subcase_c2", encoding="utf-8")
            script_c2 = "\n".join(
                (
                    pre_c2,
                    "SMARTDNS_SETTLE_TRIES=4",
                    "SMARTDNS_SETTLE_SLEEP=2",
                    "SMARTDNS_SETTLE_MAX_S=4",
                    f'kill() {{ [ "${{1:-}}" = "-KILL" ] && [ "${{2:-}}" = "910" ] && : > "{kill_sent}"; return 0; }}',
                    "_smartdns_bounce_and_flush OK",
                )
            )
            res_c2 = self.run_shell(script_c2, env=path_env)
            self.assertEqual(res_c2.returncode, 0, res_c2.stderr + res_c2.stdout)
            self.assertEqual(res_c2.stderr, "", res_c2.stderr)
            self.assertEqual(sleep_log.read_text(encoding="utf-8").splitlines(), ["0.1", "1", "2"])

            # Subcase C3: Completely broken sleep binary breaks cleanly without spin or stderr noise.
            sleep_log.unlink(missing_ok=True)
            kill_sent.unlink(missing_ok=True)
            if (proc_root / "911").exists():
                for child in (proc_root / "911").iterdir():
                    child.unlink()
                (proc_root / "911").rmdir()
            make_fake_proc_entry(proc_root, 910, ["/usr/sbin/smartdns", "-f"], starttime=777)
            srv_c3 = self.make_server("error", default_mode="error")
            pre_c3 = self.harness_prelude(td, srv_c3.server_address[1])
            script_c3 = "\n".join(
                (
                    pre_c3,
                    "SMARTDNS_SETTLE_TRIES=5",
                    "SMARTDNS_SETTLE_SLEEP=0.2",
                    "SMARTDNS_SETTLE_MAX_S=4",
                    "kill() { return 0; }",
                    "_smartdns_bounce_and_flush OK",
                )
            )
            res_c3 = self.run_shell(script_c3, timeout=5, env=path_env | {"FAKE_SLEEP_BROKEN": "1"})
            self.assertEqual(res_c3.returncode, 1, res_c3.stderr + res_c3.stdout)
            self.assertEqual(res_c3.stderr, "", res_c3.stderr)
            self.assertEqual(sleep_log.read_text(encoding="utf-8").splitlines(), ["0.1", "1", "1"])


if __name__ == "__main__":
    unittest.main(verbosity=2)
