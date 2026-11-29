#!/usr/bin/env bash
# End-to-end installed no-session cold boot and firewall reload verification:
#   1. Installs the real 6-file bundle onto "/" inside an isolated bwrap namespace
#      using scripts/surflare_deploy.sh --no-restart (verifying /etc/surflare/current
#      + /etc/surflare/releases/<rel>/.bundle-release + relative symlinks).
#   2. Executes installed S18 /etc/init.d/surflare-bootlock boot (via /etc/rc.common)
#      with SESSION_MODE=retired and no session file: proves LAN client forwarding is
#      fail-closed AND surflare_boot_lock is retained past BOOTLOCK_TIMEOUT.
#   3. Executes installed S95 /etc/init.d/surflare-watchdog start (without ZORO_EXIT_BIN
#      or SURFLARE_LAN_TPROXY_NFT overrides, proving /proc/$$/fd/* bundle self-pinning):
#      retires surflare_boot_lock, converges Zoro + sw_lan_tproxy + killswitch, and
#      routes LAN client non-CN TCP + DNS via real Xray (:7895) while CN goes direct.
#   4. Executes real firewall reload (nft delete table inet sw_lan_tproxy + installed
#      /etc/hotplug.d/nftables/20-surflare-lan-tproxy) AND unannounced table flush
#      recovery by the live watchdog loop, verifying continuous client TCP + DNS traffic.
#   5. Fix-site bug-injection teeth on S18 retired bootlock retention.
# shellcheck disable=SC2015  # ok/bad idiom
set -u
cd "$(dirname "$0")/.." || exit 1

pass=0
fail=0
ok() {
	echo "PASS: $1"
	pass=$((pass + 1))
}
bad() {
	echo "FAIL: $1"
	fail=$((fail + 1))
}

XRAY_BIN=""
_home_dir="${HOME:-}"
for _xc in "$(command -v xray 2>/dev/null || true)" "${_home_dir:+$_home_dir/.local/bin/xray}" /usr/local/bin/xray /usr/bin/xray; do
	if [ -n "$_xc" ] && [ -x "$_xc" ]; then
		XRAY_BIN="$_xc"
		break
	fi
done

for _req in bwrap unshare nsenter ip nft dnsmasq curl ss jq python3 busybox; do
	if ! command -v "$_req" >/dev/null 2>&1; then
		echo "SKIP: missing required tool $_req"
		exit 2
	fi
done
if [ -z "$XRAY_BIN" ]; then
	echo "SKIP: xray binary not found"
	exit 2
fi
if ! bwrap --unshare-user --uid 0 --gid 0 --unshare-net --ro-bind /usr /usr --symlink usr/bin /bin --symlink usr/lib /lib --symlink usr/lib64 /lib64 --proc /proc --dev /dev /bin/true >/dev/null 2>&1; then
	echo "SKIP: bwrap user/net namespaces unavailable in this environment"
	exit 2
fi

REPO_ROOT="$(pwd)"
TMP="$(mktemp -d)"
chmod 755 "$TMP"
cleanup() {
	rm -rf "$TMP" 2>/dev/null || true
}
trap cleanup EXIT

mkdir -p "$TMP/usr_bin" "$TMP/out"
: >"$TMP/kmsg.log"

python3 - "$REPO_ROOT" "$TMP" "$XRAY_BIN" <<'PYEOF'
import os
from pathlib import Path
import subprocess as sp
import sys

repo = Path(sys.argv[1]).resolve()
td = Path(sys.argv[2]).resolve()
xray_bin = Path(sys.argv[3]).resolve()
usr_bin = td / "usr_bin"
out_dir = td / "out"

for entry in Path("/usr/bin").iterdir():
    (usr_bin / entry.name).symlink_to(Path("/host_usr_bin") / entry.name)

driver = td / "coldboot_driver.py"
driver.write_text(
    r'''from contextlib import ExitStack
import json
import os
from pathlib import Path
import subprocess as sp
import sys
import time

O = Path("/out")
IP, NFT, PY = "/usr/bin/ip", "/usr/bin/nft", "/usr/bin/python3"
BASE_ENV = {"PATH": "/usr/local/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"}
CLIENT_IP = "10.77.0.40"
ROUTER_LAN = "10.77.0.1"
EXIT_IP = "10.78.0.1"
WAN_PEER = "10.78.0.2"
DEST_EXT = "203.0.113.30"
DEST_CN = "198.51.100.10"


def cmd(*args, wait=12, must=True, env=None, stdin=None):
    p = sp.run(
        args,
        capture_output=True,
        text=True,
        input=stdin,
        timeout=wait,
        env=env if env is not None else BASE_ENV,
    )
    if must and p.returncode != 0:
        raise RuntimeError((args, p.returncode, p.stderr[-500:], p.stdout[-300:]))
    return p


def ns(pid, *args):
    return ("/usr/bin/nsenter", "-t", str(pid), "-n", "--", *args)


def obs(fn, wait=10.0):
    end = time.monotonic() + wait
    while time.monotonic() < end:
        if fn():
            return True
        time.sleep(0.1)
    return bool(fn())


def open_actor(st, label, args, env=None):
    out_f = st.enter_context((O / f"{label}.stdout").open("w", encoding="utf-8"))
    err_f = st.enter_context((O / f"{label}.stderr").open("w", encoding="utf-8"))
    p = sp.Popen(args, stdin=sp.DEVNULL, stdout=out_f, stderr=err_f, text=True, env=env or BASE_ENV)

    def reap():
        if p.poll() is None:
            p.terminate()
            try:
                p.wait(timeout=2)
            except sp.TimeoutExpired:
                p.kill()
                p.wait(timeout=2)

    st.callback(reap)
    return p


def main():
    os.umask(0o022)
    for d in (
        "/etc/surflare",
        "/etc/init.d",
        "/etc/hotplug.d/nftables",
        "/usr/local/sbin",
        "/usr/local/bin",
        "/run/lock",
        "/var/lock",
        "/var/log/surflare",
        "/var/tmp",
        "/out/output",
        "/out/probe",
    ):
        Path(d).mkdir(mode=0o755, parents=True, exist_ok=True)

    Path("/etc/passwd").write_text("root:x:0:0:root:/root:/bin/sh\nnobody:x:65534:65534:nobody:/:/sbin/nologin\n", encoding="utf-8")
    Path("/etc/group").write_text("root:x:0:\nnogroup:x:65534:\n", encoding="utf-8")
    Path("/etc/nsswitch.conf").write_text("hosts: files\n", encoding="utf-8")
    Path("/etc/openwrt_release").write_text("DISTRIB_ID='OpenWrt'\n", encoding="utf-8")

    logger_bin = Path("/usr/local/bin/logger")
    logger_bin.write_text('#!/bin/sh\nprintf "%s\\n" "$*" >> /out/syslog.log\n', encoding="utf-8")
    logger_bin.chmod(0o755)

    rc_common = Path("/etc/rc.common")
    rc_common.write_text(
        """#!/bin/sh
initscript="$1"
action="${2:-help}"
shift 2 2>/dev/null || shift $#
USE_PROCD=0
_PROCD_CMD=""
procd_open_instance() { _PROCD_CMD=""; }
procd_set_param() {
    if [ "${1:-}" = "command" ]; then
        shift
        _PROCD_CMD="$*"
    fi
}
procd_close_instance() {
    if [ -n "$_PROCD_CMD" ]; then
        ( exec </dev/null >>/out/procd-watchdog.out 2>>/out/procd-watchdog.err; exec $_PROCD_CMD ) &
        printf '%s\n' "$!" >/run/procd_surflare_watchdog.pid
    fi
}
procd_kill() {
    if [ -f /run/procd_surflare_watchdog.pid ]; then
        _kp=$(cat /run/procd_surflare_watchdog.pid 2>/dev/null || true)
        rm -f /run/procd_surflare_watchdog.pid
        if [ -n "$_kp" ]; then
            kill "$_kp" 2>/dev/null || true
            _kw=0
            while [ "$_kw" -lt 30 ] && kill -0 "$_kp" 2>/dev/null; do
                if [ -r "/proc/$_kp/status" ] && grep -q '^State:[[:space:]]*Z' "/proc/$_kp/status" 2>/dev/null; then
                    break
                fi
                sleep 0.1 2>/dev/null || sleep 1
                _kw=$((_kw + 1))
            done
        fi
    fi
}
boot() { start "$@"; }
start() { start_service "$@"; }
stop() {
    if command -v stop_service >/dev/null 2>&1; then
        stop_service "$@"
    fi
    procd_kill
}
restart() {
    stop "$@"
    start "$@"
}
. "$initscript"
"$action" "$@"
""",
        encoding="utf-8",
    )
    rc_common.chmod(0o755)

    for svc in ("smartdns", "dnsmasq", "firewall", "zoro-xray"):
        p = Path("/etc/init.d") / svc
        p.write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
        p.chmod(0o755)

    wd_txt = Path("/repo/surflare_watchdog.sh").read_text(encoding="utf-8", errors="replace")
    node_ln = next((l for l in wd_txt.splitlines() if l.startswith("NODE=")), 'NODE=""')
    tr_ln = next((l for l in wd_txt.splitlines() if l.startswith("TRANSIT=")), 'TRANSIT=""')
    Path("/usr/local/sbin/surflare_watchdog.sh").write_text(
        f"#!/usr/bin/env bash\n{node_ln}\n{tr_ln}\n", encoding="utf-8"
    )
    Path("/usr/local/sbin/surflare_watchdog.sh").chmod(0o755)

    scp_shim = Path("/out/probe/scp")
    scp_shim.write_text('#!/bin/sh\nset -eu\ncp "$1" "${2#localbox:}"\n', encoding="utf-8")
    scp_shim.chmod(0o755)
    ssh_shim = Path("/out/probe/ssh")
    ssh_shim.write_text('#!/bin/sh\nset -eu\n[ "$1" = "-n" ] && shift\nshift\nexec /bin/sh -c "$1"\n', encoding="utf-8")
    ssh_shim.chmod(0o755)

    dep_env = dict(
        BASE_ENV,
        SSH_CMD=str(ssh_shim),
        SCP_CMD=str(scp_shim),
        N100="localbox",
        REMOTE_ROOT="",
        DEPLOY_WAIT="1",
        DEPLOY_CONFIRM_TIMEOUT="10",
    )
    dep = cmd("/bin/bash", "/repo/scripts/surflare_deploy.sh", "--repo", "/repo", "--mode", "rule", "--no-restart", env=dep_env, wait=25)
    rel_id = Path("/etc/surflare/bundle-version").read_text(encoding="utf-8").strip()
    rel_root = Path(f"/etc/surflare/releases/{rel_id}")
    install_layout_ok = (
        dep.returncode == 0
        and Path("/etc/surflare/current").is_symlink()
        and (rel_root / ".bundle-release").read_text(encoding="utf-8").strip() == rel_id
        and all(
            Path(p).is_symlink()
            for p in (
                "/usr/local/sbin/surflare_watchdog.sh",
                "/usr/bin/zoro-exit",
                "/etc/init.d/surflare-bootlock",
                "/etc/init.d/surflare-watchdog",
                "/etc/hotplug.d/nftables/20-surflare-lan-tproxy",
                "/etc/surflare-lan-tproxy.nft",
            )
        )
    )

    Path("/etc/surflare/mode.conf").write_text('MODE="rule"\nSESSION_MODE="retired"\n', encoding="utf-8")
    Path("/etc/surflare/cn_ipv4.txt").write_text("198.51.100.0/24\n", encoding="utf-8")
    Path("/etc/zoro-exit.requested").write_text("on\n", encoding="utf-8")
    xray_cfg = {
        "log": {"loglevel": "warning", "access": "/out/output/xray-access.log"},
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
                "tag": "real-kernel-direct",
                "protocol": "freedom",
                "streamSettings": {"sockopt": {"mark": 255}},
            }
        ],
    }
    Path("/etc/zoro-n100-primary.json").write_text(json.dumps(xray_cfg), encoding="utf-8")

    recv_py = Path("/out/receiver.py")
    recv_py.write_text(
        """import http.server, json, threading
from pathlib import Path

class H(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        body = json.dumps({"path": self.path, "peer": self.client_address[0], "local": self.connection.getsockname()[0]}).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)
    def log_message(self, *a):
        pass

for ip in ("203.0.113.30", "198.51.100.10"):
    srv = http.server.ThreadingHTTPServer((ip, 8443), H)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
Path("/out/recv.ready").write_text("1")
threading.Event().wait()
""",
        encoding="utf-8",
    )

    with ExitStack() as st:
        cmd(IP, "link", "set", "lo", "up")
        cmd(IP, "link", "add", "br-lan", "type", "bridge")
        cmd(IP, "addr", "add", f"{ROUTER_LAN}/24", "dev", "br-lan")
        cmd(IP, "link", "set", "br-lan", "up")

        wan_ns = open_actor(st, "ns-wan", ("/usr/bin/unshare", "--net", "/usr/bin/sleep", "300"))
        cli_ns = open_actor(st, "ns-cli", ("/usr/bin/unshare", "--net", "/usr/bin/sleep", "300"))
        time.sleep(0.2)

        cmd(IP, "link", "add", "wan", "type", "veth", "peer", "name", "vwan")
        cmd(IP, "link", "set", "vwan", "netns", str(wan_ns.pid))
        cmd(IP, "addr", "add", f"{EXIT_IP}/24", "dev", "wan")
        cmd(IP, "link", "set", "wan", "up")
        cmd(*ns(wan_ns.pid, IP, "link", "set", "lo", "up"))
        cmd(*ns(wan_ns.pid, IP, "addr", "add", f"{WAN_PEER}/24", "dev", "vwan"))
        cmd(*ns(wan_ns.pid, IP, "link", "set", "vwan", "up"))
        cmd(*ns(wan_ns.pid, IP, "addr", "add", f"{DEST_EXT}/32", "dev", "lo"))
        cmd(*ns(wan_ns.pid, IP, "addr", "add", f"{DEST_CN}/32", "dev", "lo"))
        cmd(*ns(wan_ns.pid, IP, "route", "add", "10.77.0.0/24", "via", EXIT_IP))
        cmd(IP, "route", "add", f"{DEST_EXT}/32", "via", WAN_PEER)
        cmd(IP, "route", "add", f"{DEST_CN}/32", "via", WAN_PEER)

        cmd(IP, "link", "add", "lan0", "type", "veth", "peer", "name", "eth0")
        cmd(IP, "link", "set", "lan0", "master", "br-lan")
        cmd(IP, "link", "set", "lan0", "up")
        cmd(IP, "link", "set", "eth0", "netns", str(cli_ns.pid))
        cmd(*ns(cli_ns.pid, IP, "link", "set", "lo", "up"))
        cmd(*ns(cli_ns.pid, IP, "addr", "add", f"{CLIENT_IP}/24", "dev", "eth0"))
        cmd(*ns(cli_ns.pid, IP, "link", "set", "eth0", "up"))
        cmd(*ns(cli_ns.pid, IP, "route", "add", "default", "via", ROUTER_LAN))

        Path("/proc/sys/net/ipv4/ip_forward").write_text("1\n", encoding="utf-8")
        for iface in ("all", "br-lan", "wan", "lo"):
            p_rp = Path(f"/proc/sys/net/ipv4/conf/{iface}/rp_filter")
            p_sv = Path(f"/proc/sys/net/ipv4/conf/{iface}/src_valid_mark")
            if p_rp.exists():
                p_rp.write_text("0\n", encoding="utf-8")
            if p_sv.exists():
                p_sv.write_text("0\n", encoding="utf-8")

        open_actor(st, "wan-http", ns(wan_ns.pid, PY, "-I", "-B", str(recv_py)))
        assert obs(lambda: (O / "recv.ready").exists(), 8.0), "WAN HTTP receiver failed"

        open_actor(
            st,
            "wan-dns",
            ns(
                wan_ns.pid,
                "/usr/bin/dnsmasq",
                "--no-daemon",
                "--log-facility=-",
                "--no-hosts",
                "--no-resolv",
                "--bind-interfaces",
                f"--listen-address={DEST_EXT}",
                "--user=root",
                "--group=root",
                "--address=/coldboot.invalid/192.0.2.200",
                "--log-queries",
            ),
        )
        assert obs(lambda: f"{DEST_EXT}:53" in cmd(*ns(wan_ns.pid, "/usr/bin/ss", "-Huln")).stdout, 8.0)

        open_actor(
            st,
            "lan-dns",
            (
                "/usr/bin/dnsmasq",
                "--no-daemon",
                "--log-facility=-",
                "--no-hosts",
                "--no-resolv",
                "--bind-interfaces",
                "--interface=br-lan",
                f"--listen-address={ROUTER_LAN}",
                "--port=53",
                f"--server={DEST_EXT}",
                "--user=root",
                "--group=root",
            ),
        )
        assert obs(lambda: f"{ROUTER_LAN}:53" in cmd("/usr/bin/ss", "-Huln").stdout, 8.0)

        open_actor(st, "xray", ("/fixture-xray", "run", "-config", "/etc/zoro-n100-primary.json"))
        assert obs(lambda: ":7895" in cmd("/usr/bin/ss", "-Hlnt").stdout, 8.0), "Xray failed to listen on :7895"

        def client_http(dst):
            r = cmd(*ns(cli_ns.pid, "/usr/bin/curl", "--noproxy", "*", "-fsS", "--max-time", "2", f"http://{dst}:8443/ping"), must=False)
            if r.returncode != 0:
                return None
            return json.loads(r.stdout).get("peer")

        def client_dns(qsub):
            r = cmd(*ns(cli_ns.pid, "/usr/bin/timeout", "-k", "1", "3", "/usr/bin/busybox", "nslookup", "-type=a", f"{qsub}.coldboot.invalid.", ROUTER_LAN), must=False)
            return r.returncode == 0 and "192.0.2.200" in r.stdout

        def xray_dns_hits():
            p = Path("/out/output/xray-access.log")
            if not p.is_file():
                return 0
            return p.read_text(encoding="utf-8", errors="replace").count(f"accepted udp:{DEST_EXT}:53")

        # Phase 1: Installed S18 /etc/init.d/surflare-bootlock boot
        b_env = dict(BASE_ENV, BOOTLOCK_TIMEOUT="2")
        cmd("/etc/init.d/surflare-bootlock", "boot", env=b_env)
        tbl_now = cmd(NFT, "list", "table", "inet", "surflare_boot_lock", must=False).returncode == 0
        blocked_initial = client_http(DEST_EXT) is None
        time.sleep(2.6)
        tbl_retained = cmd(NFT, "list", "table", "inet", "surflare_boot_lock", must=False).returncode == 0
        blocked_after_timer = client_http(DEST_EXT) is None
        syslog_txt = Path("/out/syslog.log").read_text(encoding="utf-8") if Path("/out/syslog.log").exists() else ""
        s18_bootlock_ok = tbl_now and blocked_initial and tbl_retained and blocked_after_timer and ("Boot lock retained" in syslog_txt)

        # Phase 2: Installed S95 /etc/init.d/surflare-watchdog start (no ZORO_EXIT_BIN / SURFLARE_LAN_TPROXY_NFT env)
        rt_env = dict(
            BASE_ENV,
            ZORO_TEST_MODE="1",
            ZORO_STATE_FILE="/etc/zoro-exit.requested",
            ZORO_LOCK_FILE="/var/lock/zoro-exit.lock",
            ZORO_NFT=NFT,
            ZORO_IP=IP,
            ZORO_SS="/usr/bin/ss",
            ZORO_LOGGER=str(logger_bin),
            ZORO_CONFIG="/etc/zoro-n100-primary.json",
            ZORO_MODE_CONF="/etc/surflare/mode.conf",
        )
        cmd("/etc/init.d/surflare-watchdog", "start", env=rt_env)

        converged = obs(
            lambda: (
                cmd(NFT, "list", "table", "inet", "surflare_boot_lock", must=False).returncode != 0
                and Path("/run/surflare_watchdog.bundle_pin").is_file()
                and "198.51.100.0/24" in cmd(NFT, "list", "set", "inet", "sw_lan_tproxy", "cn_direct", must=False).stdout
                and "zoro-exit" in cmd(NFT, "list", "chain", "inet", "sw_lan_tproxy", "prerouting", must=False).stdout
                and "dport 53" in cmd(NFT, "list", "chain", "inet", "surflare", "output", must=False).stdout
                and "tproxy ip to :7895" in cmd(NFT, "list", "chain", "inet", "surflare", "prerouting", must=False).stdout
                and 'comment "zoro-exit"' in cmd(NFT, "list", "chain", "inet", "killswitch", "output", must=False).stdout
                and "lookup 101" in cmd(IP, "rule", must=False).stdout
            ),
            30.0,
        )
        pin_txt = Path("/run/surflare_watchdog.bundle_pin").read_text(encoding="utf-8").strip() if Path("/run/surflare_watchdog.bundle_pin").is_file() else ""
        pin_fields = pin_txt.split("\t")
        pin_valid = len(pin_fields) == 3 and pin_fields[1] == rel_id and pin_fields[2] == str(rel_root)
        hits_p0 = xray_dns_hits()
        p2_dns_ok = client_dns("boot1")
        p2_xray_dns_ok = p2_dns_ok and obs(lambda: xray_dns_hits() > hits_p0, 3.0)
        hits_p2 = xray_dns_hits()
        s95_traffic_ok = (
            converged
            and pin_valid
            and client_http(DEST_EXT) == EXIT_IP
            and client_http(DEST_CN) == CLIENT_IP
            and p2_xray_dns_ok
        )

        # Phase 3: Real firewall reload via OpenWrt hotplug-call subshell sourcing under busybox ash
        cmd(NFT, "delete", "table", "inet", "sw_lan_tproxy")
        hp_env = dict(rt_env, ACTION="load")
        hp_res = cmd(
            "/usr/bin/busybox",
            "ash",
            "-c",
            'script=/etc/hotplug.d/nftables/20-surflare-lan-tproxy; ( [ -f "$script" ] && . "$script" )',
            env=hp_env,
            must=False,
        )
        tp_chain = cmd(NFT, "list", "chain", "inet", "sw_lan_tproxy", "prerouting", must=False).stdout
        p3_dns_ok = client_dns("reload2")
        p3_xray_dns_ok = p3_dns_ok and obs(lambda: xray_dns_hits() > hits_p2, 3.0)
        hits_p3 = xray_dns_hits()
        hotplug_reload_ok = (
            hp_res.returncode == 0
            and "zoro-exit" in tp_chain
            and ":10800" not in tp_chain
            and client_http(DEST_EXT) == EXIT_IP
            and client_http(DEST_CN) == CLIENT_IP
            and p3_xray_dns_ok
        )

        # Phase 4: Unannounced sw_lan_tproxy flush recovered by live watchdog loop
        cmd(NFT, "delete", "table", "inet", "sw_lan_tproxy")
        loop_repaired = obs(
            lambda: (
                "zoro-exit" in cmd(NFT, "list", "chain", "inet", "sw_lan_tproxy", "prerouting", must=False).stdout
                and "198.51.100.0/24" in cmd(NFT, "list", "set", "inet", "sw_lan_tproxy", "cn_direct", must=False).stdout
                and 'comment "zoro-exit"' in cmd(NFT, "list", "chain", "inet", "killswitch", "output", must=False).stdout
            ),
            38.0,
        )
        p4_dns_ok = client_dns("flush3")
        p4_xray_dns_ok = p4_dns_ok and obs(lambda: xray_dns_hits() > hits_p3, 3.0)
        hits_p4 = xray_dns_hits()
        flush_recover_ok = (
            loop_repaired
            and client_http(DEST_EXT) == EXIT_IP
            and p4_xray_dns_ok
        )

        # Phase 4.5: REMOTE_ROOT="" /proc fallback with dead pidfile, BusyBox flock, and deterministic EAGAIN instance.lock drain
        bb_dir = Path("/out/bb_ssh_bin")
        bb_dir.mkdir(parents=True, exist_ok=True)
        bb_flock = bb_dir / "flock"
        bb_flock.write_text(
            "#!/bin/sh\n/usr/bin/busybox flock \"$@\"\n_rc=$?\nif [ \"${1:-}\" = \"-n\" ] && [ \"${2:-}\" = \"8\" ] && [ \"$_rc\" -ne 0 ]; then\n    : > /out/flock_contended\nfi\nexit \"$_rc\"\n",
            encoding="utf-8",
        )
        bb_flock.chmod(0o755)
        rt_bb_env = dict(rt_env, PATH=f"{bb_dir}:{BASE_ENV['PATH']}")
        dep_bb_env = dict(dep_env, **rt_bb_env)

        saved_pin = Path("/run/surflare_watchdog.bundle_pin").read_text(encoding="utf-8")
        saved_pid = Path("/run/surflare_watchdog.pid").read_text(encoding="utf-8").strip()
        Path("/run/surflare_watchdog.pid").write_text("99999\n", encoding="utf-8")
        Path("/run/surflare_watchdog.bundle_pin").unlink()
        dep_unpin = cmd(
            "/bin/bash",
            "/repo/scripts/surflare_deploy.sh",
            "--repo",
            "/repo",
            "--mode",
            "rule",
            "--no-restart",
            env=dep_bb_env,
            wait=25,
            must=False,
        )
        unpinned_proc_refused = (
            dep_unpin.returncode != 0
            and "live unpinned watchdog running" in (dep_unpin.stderr + dep_unpin.stdout)
            and Path("/etc/surflare/bundle-version").read_text(encoding="utf-8").strip() == rel_id
        )

        Path("/run/surflare_watchdog.bundle_pin").write_text(saved_pin, encoding="utf-8")
        time.sleep(1.1)
        dep_upg = cmd(
            "/bin/bash",
            "/repo/scripts/surflare_deploy.sh",
            "--repo",
            "/repo",
            "--mode",
            "rule",
            env=dep_bb_env,
            stdin="y\n",
            wait=45,
            must=False,
        )
        rel2 = Path("/etc/surflare/bundle-version").read_text(encoding="utf-8").strip()
        new_pid = Path("/run/surflare_watchdog.pid").read_text(encoding="utf-8").strip() if Path("/run/surflare_watchdog.pid").is_file() else ""
        def pid_alive(pid_s):
            if not pid_s.isdigit():
                return False
            try:
                os.kill(int(pid_s), 0)
            except OSError:
                return False
            st_f = Path(f"/proc/{pid_s}/status")
            if st_f.is_file() and "State:\tZ" in st_f.read_text(encoding="utf-8", errors="replace"):
                return False
            return True

        proc_dead_pid_upgrade_ok = (
            dep_upg.returncode == 0
            and rel2 != rel_id
            and (Path(f"/etc/surflare/releases/{rel2}") == Path("/etc/surflare/current").resolve())
            and (Path(f"/etc/surflare/rollback-{rel2}/COMMITTED").is_file())
            and new_pid != saved_pid
            and new_pid != "99999"
            and pid_alive(new_pid)
        )

        # Clean stop of watchdog, then test deterministic EAGAIN contention handshake on instance.lock for both swap_all() and rollback.sh
        _wd_pid_pre_stop = Path("/run/surflare_watchdog.pid").read_text(encoding="utf-8").strip() if Path("/run/surflare_watchdog.pid").is_file() else ""
        cmd("/etc/init.d/surflare-watchdog", "stop", env=rt_bb_env, must=False)
        _wd_stopped_clean = not Path("/run/surflare_watchdog.pid").exists()
        if _wd_stopped_clean and _wd_pid_pre_stop.isdigit():
            _st_p = Path(f"/proc/{_wd_pid_pre_stop}/status")
            if _st_p.exists():
                try:
                    if "State:\tZ" not in _st_p.read_text(encoding="utf-8", errors="replace"):
                        _wd_stopped_clean = False
                except OSError:
                    pass

        def run_locked_with_witness(proc_args, proc_env, expected_cur_before, stdin_text=None):
            Path("/run/surflare_watchdog.instance.lock").touch()
            for p in ("/run/inst_lock_held", "/out/inst_lock_released", "/out/flock_contended"):
                Path(p).unlink(missing_ok=True)
            holder_code = (
                "import fcntl,pathlib,time\n"
                "f=open('/run/surflare_watchdog.instance.lock','a')\n"
                "fcntl.flock(f,fcntl.LOCK_EX)\n"
                "pathlib.Path('/run/inst_lock_held').write_text('1')\n"
                "deadline=time.monotonic()+15.0\n"
                "while time.monotonic()<deadline and not pathlib.Path('/out/flock_contended').is_file():\n"
                "    time.sleep(0.05)\n"
                "if pathlib.Path('/out/flock_contended').is_file():\n"
                "    time.sleep(0.5)\n"
                "pathlib.Path('/out/inst_lock_released').write_text('1')\n"
                "fcntl.flock(f,fcntl.LOCK_UN)\n"
            )
            lock_holder = sp.Popen([PY, "-c", holder_code], stdin=sp.DEVNULL, stdout=sp.DEVNULL, stderr=sp.DEVNULL)
            try:
                assert obs(lambda: Path("/run/inst_lock_held").is_file(), 3.0)
                p = sp.Popen(
                    proc_args,
                    stdin=sp.PIPE if stdin_text is not None else sp.DEVNULL,
                    stdout=sp.PIPE,
                    stderr=sp.PIPE,
                    text=True,
                    env=proc_env,
                )
                if stdin_text is not None:
                    p.stdin.write(stdin_text)
                    p.stdin.close()
                flipped_early = False
                rel_p = Path("/out/inst_lock_released")
                while lock_holder.poll() is None:
                    cur_tgt = os.readlink("/etc/surflare/current") if Path("/etc/surflare/current").is_symlink() else ""
                    if cur_tgt != expected_cur_before and not rel_p.exists():
                        flipped_early = True
                    time.sleep(0.05)
                lock_holder.wait(timeout=5)
                out_s, err_s = p.communicate(timeout=45)
                witnessed = Path("/out/flock_contended").is_file()
                return p.returncode, witnessed, flipped_early, out_s, err_s
            finally:
                if lock_holder.poll() is None:
                    lock_holder.kill()
                    lock_holder.wait(timeout=2)

        time.sleep(1.1)
        rc_l, wit_l, early_l, _, _ = run_locked_with_witness(
            ["/bin/bash", "/repo/scripts/surflare_deploy.sh", "--repo", "/repo", "--mode", "rule"],
            dep_bb_env,
            f"releases/{rel2}",
            stdin_text="y\n",
        )
        rel3 = Path("/etc/surflare/bundle-version").read_text(encoding="utf-8").strip()
        rel3_committed = Path(f"/etc/surflare/rollback-{rel3}/COMMITTED").is_file()
        cmd("/etc/init.d/surflare-watchdog", "stop", env=rt_bb_env, must=False)
        rc_rb_l, wit_rb_l, early_rb_l, _, _ = run_locked_with_witness(
            ["/bin/sh", f"/etc/surflare/rollback-{rel3}/rollback.sh"],
            rt_bb_env,
            f"releases/{rel3}",
        )
        instance_lock_drain_ok = (
            rc_l == 0
            and wit_l
            and not early_l
            and rel3 != rel2
            and rel3_committed
            and rc_rb_l == 0
            and wit_rb_l
            and not early_rb_l
            and not Path(f"/etc/surflare/rollback-{rel3}/COMMITTED").exists()
            and Path(f"/etc/surflare/rollback-{rel3}/ROLLED_BACK").is_file()
            and Path("/etc/surflare/bundle-version").read_text(encoding="utf-8").strip() == rel2
            and (os.readlink("/etc/surflare/current") == f"releases/{rel2}")
        )
        cmd("/etc/init.d/surflare-watchdog", "stop", env=rt_bb_env, must=False)
        cmd(NFT, "flush", "ruleset", must=False)

        # Phase 5: Fix-site bug-injection teeth on S18 retired retention
        inj_bl = Path("/run/bootlock_injected")
        bl_src = Path("/etc/init.d/surflare-bootlock").read_text(encoding="utf-8")
        needle = 'if [ "$_sm" = "retired" ] || [ "$_sm" = "unknown" ]; then'
        assert needle in bl_src, "bootlock retention guard missing"
        inj_bl.write_text(bl_src.replace(needle, "if false; then # INJECTED", 1), encoding="utf-8")
        inj_bl.chmod(0o755)
        cmd(str(inj_bl), "boot", env=dict(BASE_ENV, BOOTLOCK_TIMEOUT="1"))
        inj_armed_initially = cmd(NFT, "list", "table", "inet", "surflare_boot_lock", must=False).returncode == 0
        time.sleep(1.6)
        inj_self_destructed = inj_armed_initially and cmd(NFT, "list", "table", "inet", "surflare_boot_lock", must=False).returncode != 0

        wan_dns_log = (O / "wan-dns.stderr").read_text(encoding="utf-8", errors="replace") if (O / "wan-dns.stderr").is_file() else ""
        dns_saw_proxy_exit = (f"from {EXIT_IP}" in wan_dns_log) and (hits_p4 >= 3)

        (O / "results.json").write_text(
            json.dumps(
                {
                    "install_layout_ok": install_layout_ok,
                    "s18_bootlock_ok": s18_bootlock_ok,
                    "s95_handoff_and_traffic_ok": s95_traffic_ok and dns_saw_proxy_exit and _wd_stopped_clean,
                    "hotplug_reload_ok": hotplug_reload_ok,
                    "flush_recover_ok": flush_recover_ok,
                    "remote_root_empty_proc_and_lock_drain_ok": unpinned_proc_refused and proc_dead_pid_upgrade_ok and instance_lock_drain_ok,
                    "injection_caught": inj_self_destructed,
                },
                indent=2,
            )
            + "\n",
            encoding="utf-8",
        )


if __name__ == "__main__":
    main()
''',
    encoding="utf-8",
)

argv = [
    "/usr/bin/bwrap",
    "--die-with-parent",
    "--unshare-user",
    "--uid",
    "0",
    "--gid",
    "0",
    "--unshare-net",
    "--unshare-pid",
    "--unshare-ipc",
    "--unshare-uts",
    "--cap-add",
    "CAP_NET_ADMIN",
    "--cap-add",
    "CAP_NET_RAW",
    "--cap-add",
    "CAP_SYS_ADMIN",
    "--cap-add",
    "CAP_NET_BIND_SERVICE",
    "--ro-bind",
    "/usr",
    "/usr",
    "--ro-bind",
    "/usr/bin",
    "/host_usr_bin",
    "--symlink",
    "usr/bin",
    "/bin",
    "--symlink",
    "usr/lib",
    "/lib",
    "--symlink",
    "usr/lib64",
    "/lib64",
    "--symlink",
    "usr/sbin",
    "/sbin",
    "--proc",
    "/proc",
    "--dev",
    "/dev",
    "--bind",
    str(td / "kmsg.log"),
    "/dev/kmsg",
    "--tmpfs",
    "/etc",
    "--tmpfs",
    "/usr/local",
    "--bind",
    str(usr_bin),
    "/usr/bin",
    "--tmpfs",
    "/tmp",
    "--tmpfs",
    "/run",
    "--tmpfs",
    "/var",
    "--dir",
    "/root",
    "--tmpfs",
    "/home",
    "--ro-bind",
    str(repo),
    "/repo",
    "--ro-bind",
    str(driver),
    "/coldboot_driver.py",
    "--ro-bind",
    str(xray_bin),
    "/fixture-xray",
    "--bind",
    str(out_dir),
    "/out",
]
for host_etc in ("/etc/services", "/etc/protocols", "/etc/ld.so.cache"):
    if Path(host_etc).exists():
        argv += ["--ro-bind", host_etc, host_etc]
argv += [
    "--clearenv",
    "--setenv",
    "PATH",
    "/usr/local/sbin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
    "--",
    "/usr/bin/python3",
    "-I",
    "-B",
    "/coldboot_driver.py",
]

p = sp.run(argv, capture_output=True, text=True, timeout=150)
(out_dir / "bwrap.stdout").write_text(p.stdout, encoding="utf-8")
(out_dir / "bwrap.stderr").write_text(p.stderr, encoding="utf-8")
if p.returncode != 0:
    sys.stderr.write(p.stderr[-1500:])
    sys.exit(p.returncode)
PYEOF
_cb_rc=$?

if [ "$_cb_rc" -ne 0 ] || [ ! -f "$TMP/out/results.json" ]; then
	bad "installed cold-boot netns driver failed (rc=$_cb_rc)"
	echo "RESULT: $pass passed, $fail failed"
	exit 1
fi

check_field() {
	local key="$1" desc="$2"
	if python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d.get(sys.argv[2]) is True else 1)' "$TMP/out/results.json" "$key"; then
		ok "$desc"
	else
		bad "$desc ($(cat "$TMP/out/results.json"))"
	fi
}

check_field "install_layout_ok" "surflare_deploy.sh installs versioned release root and relative symlinks onto /"
check_field "s18_bootlock_ok" "installed S18 surflare-bootlock blocks LAN forwarding and retains lock past timeout in no-session retired mode"
check_field "s95_handoff_and_traffic_ok" "installed S95 surflare-watchdog self-pins, retires bootlock, and routes LAN TCP+DNS via Xray (:7895) with CN direct"
check_field "hotplug_reload_ok" "installed 20-surflare-lan-tproxy self-pins across firewall reload and preserves LAN TCP+DNS via Xray"
check_field "flush_recover_ok" "live pinned surflare_watchdog.sh recovers unannounced sw_lan_tproxy flush and restores client traffic"
check_field "remote_root_empty_proc_and_lock_drain_ok" "REMOTE_ROOT='' /proc fallback with dead pidfile, BusyBox flock, and instance.lock drain pass"
check_field "injection_caught" "injection (bootlock retired retention neutered) self-destructs lock on timeout -- teeth proven"

echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ] && [ "$pass" -eq 7 ]
