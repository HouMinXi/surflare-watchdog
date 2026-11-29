#!/usr/bin/env bash
# End-to-end management-plane recovery over real OpenSSH (sshd + ssh + scp) across
# isolated network/mount/PID namespaces connected by a veth pair:
#   1. Ordered mid-install SSH disconnect yields honest UNKNOWN OUTCOME (rc=3, never
#      claiming "previous release restored") while detached deadman rollback recovers
#      v0 bundle and daemon observed from an out-of-band console with link still down.
#   2. Restoring the veth link allows a fresh real OpenSSH login to verify recovered v0.
#   3. Uninterrupted real OpenSSH deploy commits v1, and surflare_deploy.sh --rollback
#      over real OpenSSH restores v0 and clears COMMITTED -> ROLLED_BACK.
#   4. Fix-site bug injection (neutering deadman launch) over the same real OpenSSH
#      disconnect leaves v1 unrecovered, proving test teeth.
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

SSHD_BIN=""
for _cand in /usr/sbin/sshd /usr/bin/sshd; do
	if [ -x "$_cand" ]; then
		SSHD_BIN="$_cand"
		break
	fi
done

for _req in unshare nsenter ip ssh scp ssh-keygen python3; do
	if ! command -v "$_req" >/dev/null 2>&1; then
		echo "SKIP: missing required tool $_req"
		exit 2
	fi
done
if [ -z "$SSHD_BIN" ]; then
	echo "SKIP: sshd binary not found"
	exit 2
fi
if [ "$(id -u)" -ne 0 ]; then
	for _req in newuidmap newgidmap; do
		if ! command -v "$_req" >/dev/null 2>&1; then
			echo "SKIP: missing $_req for unprivileged userns sshd"
			exit 2
		fi
	done
	if ! unshare -U true >/dev/null 2>&1; then
		echo "SKIP: unprivileged user namespaces unavailable in this environment"
		exit 2
	fi
fi

REPO_ROOT="$(pwd)"
TMP="$(mktemp -d)"
# TMPDIR here is a symlink into /var/tmp, and readlink -f canonicalises what it
# sees; comparing a canonical path against a symlinked one fails on strings that
# name the same directory. Keep every derived path canonical from the start.
TMP="$(cd "$TMP" && pwd -P)"
chmod 755 "$TMP"
cleanup() {
	rm -rf "$TMP" 2>/dev/null || true
}
trap cleanup EXIT

python3 - "$REPO_ROOT" "$TMP" "$SSHD_BIN" <<'PYEOF'
import getpass
import json
import os
from pathlib import Path
import subprocess as sp
import sys
import time

repo = Path(sys.argv[1]).resolve()
td = Path(sys.argv[2]).resolve()
sshd_bin = sys.argv[3]
results_path = td / "results.json"


def find_subid(path: Path, user: str, uid: int):
    if not path.is_file():
        return None
    for raw in path.read_text(encoding="utf-8", errors="replace").splitlines():
        parts = raw.strip().split(":")
        if len(parts) >= 3 and parts[0] in (user, str(uid)):
            try:
                start, count = int(parts[1]), int(parts[2])
                if count >= 100:
                    return start
            except ValueError:
                continue
    return None


inner_py = td / "inner_runner.py"
inner_py.write_text(
    r'''import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess as sp
import sys
import time

repo = Path(sys.argv[1])
td = Path(sys.argv[2])
sshd_bin = sys.argv[3]
out_json = Path(sys.argv[4])

rroot = td / "rroot"
v0_repo = td / "repo_v0"
v1_repo = td / "repo_v1"
v1_hold = td / "repo_v1_hold"
cli_home = td / "client_home"
etc_dir = td / "etc_sshd"
keys_dir = td / "keys"

for d in (rroot, cli_home / ".ssh", etc_dir, keys_dir):
    d.mkdir(parents=True, exist_ok=True)
(cli_home / ".ssh").chmod(0o700)

shutil.copytree(repo / "scripts", v0_repo / "scripts", symlinks=True)
shutil.copytree(repo / "router", v0_repo / "router", symlinks=True)
for line in (repo / "scripts" / "installed-files.list").read_text(encoding="utf-8").splitlines():
    if not line or line.startswith("#"):
        continue
    raw_src = line.split(":")[0]
    for mode_val in ("rule", "global"):
        s = raw_src.replace("@MODE@", mode_val)
        sp_src = repo / s
        dp_dst = v0_repo / s
        if sp_src.is_file() and not dp_dst.exists():
            dp_dst.parent.mkdir(parents=True, exist_ok=True)
            shutil.copy2(sp_src, dp_dst)

init_stub = """#!/bin/sh
R="${REMOTE_ROOT:-}"
_self_path=""
for _fd in /proc/$$/fd/*; do
    [ -e "$_fd" ] || continue
    _t=$(readlink "$_fd" 2>/dev/null) || continue
    case "$_t" in
        */etc/init.d/surflare-watchdog) _self_path="$_t"; break ;;
    esac
done
[ -n "$_self_path" ] || _self_path=$(readlink -f "$0" 2>/dev/null || true)
_broot=""
_bid=""
case "$_self_path" in
    */etc/init.d/surflare-watchdog)
        _cand="${_self_path%/etc/init.d/surflare-watchdog}"
        if [ -s "${_cand}/.bundle-release" ]; then
            _broot="$_cand"
            IFS= read -r _bid <"${_cand}/.bundle-release" || _bid=""
        fi
        ;;
esac
case "${1:-}" in
    stop)
        if [ -f "${R}/run/surflare_watchdog.pid" ]; then
            _old=$(cat "${R}/run/surflare_watchdog.pid" 2>/dev/null || true)
            [ -n "$_old" ] && kill "$_old" 2>/dev/null || true
        fi
        rm -f "${R}/run/surflare_watchdog.pid" "${R}/run/surflare_watchdog.bundle_pin"
        ;;
    start|restart)
        if [ -f "${R}/run/surflare_watchdog.pid" ]; then
            _old=$(cat "${R}/run/surflare_watchdog.pid" 2>/dev/null || true)
            [ -n "$_old" ] && kill "$_old" 2>/dev/null || true
        fi
        mkdir -p "${R}/run" "${R}/tmp"
        printf 'REV_TOKEN\\n' >"${R}/run/active_daemon_version"
        ( exec </dev/null >/dev/null 2>&1; exec sleep 300 ) &
        _pid=$!
        printf '%s\\n' "$_pid" >"${R}/run/surflare_watchdog.pid"
        if [ -n "$_broot" ] && [ -n "$_bid" ]; then
            printf '%s\\t%s\\t%s\\n' "$_pid" "$_bid" "$_broot" >"${R}/run/surflare_watchdog.bundle_pin"
        fi
        EXTRA_HOOK
        ;;
esac
exit 0
"""

(v0_repo / "router/services/procd/surflare-watchdog").write_text(
    init_stub.replace("REV_TOKEN", "v0").replace("EXTRA_HOOK", ":"), encoding="utf-8"
)
(v0_repo / "router/services/procd/surflare-watchdog").chmod(0o755)
(v0_repo / "surflare_watchdog.sh").write_text(
    '#!/usr/bin/env bash\nNODE="Seattle"\nTRANSIT="Tokyo"\nBUNDLE_REV="v0"\n', encoding="utf-8"
)
(v0_repo / "surflare_watchdog.sh").chmod(0o755)
for rel in (
    "router/zoro-exit",
    "router/services/procd/surflare-bootlock",
    "router/rule/hotplug-nftables-20-surflare-lan-tproxy",
    "router/rule/surflare-lan-tproxy.nft",
):
    with (v0_repo / rel).open("a", encoding="utf-8") as fh:
        fh.write("# v0-ssh-netns\n")

shutil.copytree(v0_repo, v1_repo, symlinks=True)
(v1_repo / "surflare_watchdog.sh").write_text(
    '#!/usr/bin/env bash\nNODE="Seattle"\nTRANSIT="Tokyo"\nBUNDLE_REV="v1"\n', encoding="utf-8"
)
(v1_repo / "surflare_watchdog.sh").chmod(0o755)
(v1_repo / "router/services/procd/surflare-watchdog").write_text(
    init_stub.replace("REV_TOKEN", "v1").replace("EXTRA_HOOK", ":"), encoding="utf-8"
)
(v1_repo / "router/services/procd/surflare-watchdog").chmod(0o755)
for rel in (
    "router/zoro-exit",
    "router/services/procd/surflare-bootlock",
    "router/rule/hotplug-nftables-20-surflare-lan-tproxy",
    "router/rule/surflare-lan-tproxy.nft",
):
    with (v1_repo / rel).open("a", encoding="utf-8") as fh:
        fh.write("# v1-ssh-netns\n")

shutil.copytree(v1_repo, v1_hold, symlinks=True)
hold_hook = ': > "${R}/tmp/mid_install_reached"; sleep 3'
(v1_hold / "router/services/procd/surflare-watchdog").write_text(
    init_stub.replace("REV_TOKEN", "v1").replace("EXTRA_HOOK", hold_hook), encoding="utf-8"
)
(v1_hold / "router/services/procd/surflare-watchdog").chmod(0o755)

CORE_DESTS = [
    ("/usr/local/sbin/surflare_watchdog.sh", "surflare_watchdog.sh", "755"),
    ("/usr/bin/zoro-exit", "router/zoro-exit", "755"),
    ("/etc/init.d/surflare-watchdog", "router/services/procd/surflare-watchdog", "755"),
    ("/etc/init.d/surflare-bootlock", "router/services/procd/surflare-bootlock", "755"),
    ("/etc/hotplug.d/nftables/20-surflare-lan-tproxy", "router/rule/hotplug-nftables-20-surflare-lan-tproxy", "755"),
    ("/etc/surflare-lan-tproxy.nft", "router/rule/surflare-lan-tproxy.nft", "644"),
]


def sha(p: Path) -> str:
    return hashlib.sha256(p.read_bytes()).hexdigest()


def core_matches(target_repo: Path) -> bool:
    for dest, src, mode in CORE_DESTS:
        p = rroot / dest.lstrip("/")
        if not p.is_file():
            return False
        if sha(p) != sha(target_repo / src):
            return False
        gm = oct(p.stat().st_mode & 0o777)[2:]
        if gm != mode:
            return False
    return True


(td / "empty_sshd").mkdir(mode=0o711, exist_ok=True)
(etc_dir / "passwd").write_text(
    f"root:x:0:0:root:{td}:/bin/sh\nsshd:x:74:74:sshd:{td}/empty_sshd:/sbin/nologin\n",
    encoding="utf-8",
)
(etc_dir / "group").write_text("root:x:0:\nsshd:x:74:\n", encoding="utf-8")
(etc_dir / "shadow").write_text("root:*:19000:0:99999:7:::\nsshd:!:19000:0:99999:7:::\n", encoding="utf-8")
(etc_dir / "shadow").chmod(0o600)

sp.run(["ssh-keygen", "-t", "ed25519", "-N", "", "-f", str(keys_dir / "host_key"), "-q"], check=True)
sp.run(["ssh-keygen", "-t", "ed25519", "-N", "", "-f", str(keys_dir / "client_key"), "-q"], check=True)
shutil.copy2(keys_dir / "client_key.pub", keys_dir / "authorized_keys")
(keys_dir / "authorized_keys").chmod(0o600)
(keys_dir / "host_key").chmod(0o600)
(keys_dir / "client_key").chmod(0o600)

sshd_cfg = td / "sshd_config"
sshd_cfg.write_text(
    f"Port 22222\n"
    f"ListenAddress 0.0.0.0\n"
    f"HostKey {keys_dir}/host_key\n"
    f"AuthorizedKeysFile {keys_dir}/authorized_keys\n"
    f"PasswordAuthentication no\n"
    f"KbdInteractiveAuthentication no\n"
    f"PubkeyAuthentication yes\n"
    f"PermitRootLogin yes\n"
    f"StrictModes no\n"
    f"PidFile {td}/sshd.pid\n"
    f"Subsystem sftp internal-sftp\n",
    encoding="utf-8",
)

(cli_home / ".ssh/config").write_text(
    f"Host 192.168.100.1\n"
    f"  HostName 192.168.100.1\n"
    f"  Port 22222\n"
    f"  User root\n"
    f"  IdentityFile {keys_dir}/client_key\n"
    f"  IdentitiesOnly yes\n"
    f"  StrictHostKeyChecking no\n"
    f"  UserKnownHostsFile /dev/null\n"
    f"  LogLevel ERROR\n"
    f"  ConnectTimeout 3\n"
    f"  ServerAliveInterval 1\n"
    f"  ServerAliveCountMax 1\n",
    encoding="utf-8",
)
(cli_home / ".ssh/config").chmod(0o600)

rtr_sh = td / "router_ns.sh"
rtr_sh.write_text(
    f"""#!/bin/sh
set -eu
ip link set lo up
mount --bind "{etc_dir}/passwd" /etc/passwd
mount --bind "{etc_dir}/group" /etc/group
mount --bind "{etc_dir}/shadow" /etc/shadow
if [ -d /usr/share/empty.sshd ]; then
    mount -t tmpfs -o mode=0711 tmpfs /usr/share/empty.sshd
fi
if [ -d /var/empty/sshd ]; then
    mount -t tmpfs -o mode=0711 tmpfs /var/empty/sshd
fi
"{sshd_bin}" -D -e -f "{sshd_cfg}" >"{td}/sshd.log" 2>&1 &
echo $! >"{td}/sshd_inner.pid"
: >"{td}/rtr_ns.ready"
while [ ! -f "{td}/stop_rtr" ]; do
    sleep 0.2
done
kill "$(cat "{td}/sshd_inner.pid" 2>/dev/null || true)" 2>/dev/null || true
""",
    encoding="utf-8",
)
rtr_sh.chmod(0o755)

rtr_proc = sp.Popen(["unshare", "-n", "-m", "-p", "-f", "--mount-proc", str(rtr_sh)])
try:
    for _ in range(50):
        if (td / "rtr_ns.ready").exists():
            break
        time.sleep(0.1)
    assert (td / "rtr_ns.ready").exists(), "router ns failed to start sshd"

    rtr_pid = None
    for p_entry in Path("/proc").iterdir():
        if not p_entry.name.isdigit():
            continue
        try:
            st_txt = (p_entry / "status").read_text(encoding="utf-8")
            ppid = next((l.split()[1] for l in st_txt.splitlines() if l.startswith("PPid:")), "")
            if ppid == str(rtr_proc.pid):
                rtr_pid = int(p_entry.name)
                break
        except OSError:
            continue
    assert rtr_pid is not None, "could not locate router init pid"

    sp.run(["ip", "link", "set", "lo", "up"], check=True)
    sp.run(["ip", "link", "add", "veth-cli", "type", "veth", "peer", "name", "veth-rtr"], check=True)
    sp.run(["ip", "link", "set", "veth-rtr", "netns", str(rtr_pid)], check=True)
    sp.run(["ip", "addr", "add", "192.168.100.2/24", "dev", "veth-cli"], check=True)
    sp.run(["ip", "link", "set", "veth-cli", "up"], check=True)
    sp.run(["nsenter", "-t", str(rtr_pid), "-n", "--", "ip", "addr", "add", "192.168.100.1/24", "dev", "veth-rtr"], check=True)
    sp.run(["nsenter", "-t", str(rtr_pid), "-n", "--", "ip", "link", "set", "veth-rtr", "up"], check=True)

    bin_dir = td / "cli_bin"
    bin_dir.mkdir(parents=True, exist_ok=True)
    ssh_wrap = bin_dir / "ssh"
    scp_wrap = bin_dir / "scp"
    ssh_wrap.write_text(f'#!/bin/sh\nexec /usr/bin/ssh -F "{cli_home}/.ssh/config" "$@"\n', encoding="utf-8")
    scp_wrap.write_text(f'#!/bin/sh\nexec /usr/bin/scp -F "{cli_home}/.ssh/config" "$@"\n', encoding="utf-8")
    ssh_wrap.chmod(0o755)
    scp_wrap.chmod(0o755)

    cli_env = dict(
        os.environ,
        HOME=str(cli_home),
        SSH_CMD=str(ssh_wrap),
        SCP_CMD=str(scp_wrap),
        N100="192.168.100.1",
        REMOTE_ROOT=str(rroot),
        PATH="/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin",
    )

    def rtr_console(script: str):
        return sp.run(
            ["nsenter", "-t", str(rtr_pid), "-m", "-n", "-p", "--", "/bin/sh", "-c", script],
            capture_output=True,
            text=True,
            timeout=10,
        )

    def seed_v0():
        seed_sh = f"""
set -eu
umask 022
if [ -f "{rroot}/run/surflare_watchdog.pid" ]; then
    _p=$(cat "{rroot}/run/surflare_watchdog.pid" 2>/dev/null || true)
    [ -n "$_p" ] && kill "$_p" 2>/dev/null || true
fi
rm -rf "{rroot}/usr" "{rroot}/etc" "{rroot}/run" "{rroot}/tmp"
REL_DIR="{rroot}/etc/surflare/releases/v0-release"
mkdir -p "{rroot}/run" "{rroot}/tmp" "{rroot}/etc/surflare" "$REL_DIR"
while IFS=: read -r raw_src dest mode; do
    [ -n "${{raw_src:-}}" ] || continue
    case "$raw_src" in \\#*) continue ;; esac
    src=$(printf '%s' "$raw_src" | sed 's/@MODE@/rule/g')
    rel=${{dest#/}}
    mkdir -p "$REL_DIR/$(dirname "$rel")" "{rroot}$(dirname "$dest")"
    cp -p "{v0_repo}/$src" "$REL_DIR/$rel"
    chmod "$mode" "$REL_DIR/$rel"
    _d=$(dirname "$dest")
    _up=""
    while [ "$_d" != "/" ] && [ -n "$_d" ]; do
        _up="../$_up"
        _d=$(dirname "$_d")
    done
    ln -s "${{_up}}etc/surflare/current/${{rel}}" "{rroot}${{dest}}"
done < "{v0_repo}/scripts/installed-files.list"
printf 'v0-release\\n' > "$REL_DIR/.bundle-release"
ln -s "releases/v0-release" "{rroot}/etc/surflare/current"
printf 'v0-release\\n' > "{rroot}/etc/surflare/bundle-version"
REMOTE_ROOT="{rroot}" "{rroot}/etc/init.d/surflare-watchdog" start
"""
        res = rtr_console(seed_sh)
        assert res.returncode == 0, res.stderr

    ssh_up = False
    for _ in range(30):
        probe = sp.run([str(ssh_wrap), "192.168.100.1", "echo SSH_READY"], env=cli_env, capture_output=True, text=True)
        if probe.returncode == 0 and "SSH_READY" in probe.stdout:
            ssh_up = True
            break
        time.sleep(0.2)
    if not ssh_up:
        # The message alone cannot say whether the daemon refused to start, started
        # and never listened, or listened and lost the veth path. sshd runs with -e
        # into td/sshd.log, so its own words belong in the failure.
        try:
            _dlog = (td / "sshd.log").read_text(errors="replace")[-1500:]
        except OSError as _e:
            _dlog = f"(sshd log unreadable: {_e})"
        raise AssertionError(
            "OpenSSH server did not accept veth connection\n"
            f"  last probe rc={probe.returncode} out={probe.stdout.strip()[:300]!r} "
            f"err={probe.stderr.strip()[:300]!r}\n"
            f"  daemon log tail:\n{_dlog}"
        )

    def sever_active_ssh_and_link():
        sp.run(["ip", "link", "set", "veth-cli", "down"], check=True)
        kill_children = f"""
master=$(cat "{td}/sshd_inner.pid" 2>/dev/null || true)
for p in /proc/[0-9]*; do
    pid=${{p#/proc/}}
    [ "$pid" = "$master" ] && continue
    ppid=$(awk '/^PPid:/{{print $2}}' "$p/status" 2>/dev/null || true)
    if [ "$ppid" = "$master" ]; then
        kill -9 "$pid" 2>/dev/null || true
    fi
done
"""
        rtr_console(kill_children)

    seed_v0()
    env1 = dict(cli_env, DEPLOY_REPO=str(v1_hold), DEPLOY_WAIT="2", DEPLOY_CONFIRM_TIMEOUT="4")
    p1 = sp.Popen(
        ["/bin/bash", str(repo / "scripts/surflare_deploy.sh"), "--mode", "rule"],
        env=env1,
        stdin=sp.PIPE,
        stdout=sp.PIPE,
        stderr=sp.STDOUT,
        text=True,
    )
    p1.stdin.write("y\n")
    p1.stdin.flush()
    p1.stdin.close()
    # The pipe is closed on purpose to prove the deploy does not need more input.
    # communicate() closes stdin again when it is still set, which raises
    # ValueError on an already-closed file, so drop the reference first.
    p1.stdin = None

    reached = False
    for _ in range(80):
        if (rroot / "tmp/mid_install_reached").exists():
            reached = True
            break
        time.sleep(0.1)
    assert reached, "deploy never reached mid-install checkpoint over real SSH"
    sever_active_ssh_and_link()
    out1, _ = p1.communicate(timeout=15)
    rc1 = p1.returncode

    honest_unknown = rc1 == 3 and "UNKNOWN OUTCOME" in out1 and "previous release restored" not in out1

    oob_recovered = False
    for _ in range(70):
        chk = rtr_console(
            f"""
[ -f "{rroot}/etc/surflare/bundle-version" ] &&
[ "$(cat "{rroot}/etc/surflare/bundle-version")" = "v0-release" ] &&
[ ! -e "{rroot}/run/surflare_deploy.pending" ] &&
ls "{rroot}"/etc/surflare/rollback-*/ROLLED_BACK >/dev/null 2>&1 &&
[ "$(cat "{rroot}/run/active_daemon_version" 2>/dev/null || true)" = "v0" ] &&
_wp=$(cat "{rroot}/run/surflare_watchdog.pid" 2>/dev/null || true) &&
[ -n "$_wp" ] && kill -0 "$_wp" 2>/dev/null &&
echo OOB_OK
"""
        )
        if "OOB_OK" in chk.stdout and core_matches(v0_repo):
            oob_recovered = True
            break
        time.sleep(0.2)

    sp.run(["ip", "link", "set", "veth-cli", "up"], check=True)
    fresh_ssh = sp.run(
        [
            str(ssh_wrap),
            "192.168.100.1",
            f'bv=$(cat "{rroot}/etc/surflare/bundle-version"); '
            f'dv=$(cat "{rroot}/run/active_daemon_version"); '
            f'wp=$(cat "{rroot}/run/surflare_watchdog.pid"); '
            f'kill -0 "$wp" && ls "{rroot}"/etc/surflare/rollback-*/ROLLED_BACK >/dev/null && '
            f'printf "%s:%s\\n" "$bv" "$dv"',
        ],
        env=cli_env,
        capture_output=True,
        text=True,
        timeout=10,
    )
    fresh_ssh_ok = fresh_ssh.returncode == 0 and fresh_ssh.stdout.strip() == "v0-release:v0"

    seed_v0()
    env3 = dict(cli_env, DEPLOY_REPO=str(v1_repo), DEPLOY_WAIT="1", DEPLOY_CONFIRM_TIMEOUT="8")
    d_ok = sp.run(
        ["/bin/bash", str(repo / "scripts/surflare_deploy.sh"), "--mode", "rule"],
        env=env3,
        input="y\n",
        capture_output=True,
        text=True,
        timeout=25,
    )
    rel_v1 = (
        (rroot / "etc/surflare/bundle-version").read_text(encoding="utf-8").strip()
        if (rroot / "etc/surflare/bundle-version").is_file()
        else ""
    )
    committed_before = (
        d_ok.returncode == 0
        and "Deploy OK" in d_ok.stdout
        and bool(rel_v1)
        and (rroot / f"etc/surflare/rollback-{rel_v1}/COMMITTED").is_file()
        and core_matches(v1_repo)
    )
    rb_cli = sp.run(
        ["/bin/bash", str(repo / "scripts/surflare_deploy.sh"), "--rollback"],
        env=env3,
        stdin=sp.DEVNULL,
        capture_output=True,
        text=True,
        timeout=15,
    )
    ssh_after_rb = sp.run(
        [str(ssh_wrap), "192.168.100.1", f'cat "{rroot}/etc/surflare/bundle-version"; cat "{rroot}/run/active_daemon_version"'],
        env=cli_env,
        capture_output=True,
        text=True,
        timeout=10,
    )
    post_commit_rb_ok = (
        committed_before
        and rb_cli.returncode == 0
        and "ROLLBACK VERIFIED" in rb_cli.stdout
        and not (rroot / f"etc/surflare/rollback-{rel_v1}/COMMITTED").exists()
        and (rroot / f"etc/surflare/rollback-{rel_v1}/ROLLED_BACK").is_file()
        and core_matches(v0_repo)
        and ssh_after_rb.stdout.splitlines() == ["v0-release", "v0"]
    )

    seed_v0()
    neut_deploy = td / "deploy_no_deadman.sh"
    src_txt = (repo / "scripts/surflare_deploy.sh").read_text(encoding="utf-8")
    n1 = r'setsid sh \"\${BAK}/deadman.sh\"'
    n2 = r'sh \"\${BAK}/deadman.sh\" \"\$TIMEOUT\"'
    assert n1 in src_txt and n2 in src_txt, "deadman needles missing"
    neut_deploy.write_text(src_txt.replace(n1, ": # INJECTED", 1).replace(n2, ": # INJECTED", 1), encoding="utf-8")
    neut_deploy.chmod(0o755)
    (rroot / "tmp/mid_install_reached").unlink(missing_ok=True)
    p4 = sp.Popen(
        ["/bin/bash", str(neut_deploy), "--mode", "rule"],
        env=env1,
        stdin=sp.PIPE,
        stdout=sp.PIPE,
        stderr=sp.STDOUT,
        text=True,
    )
    p4.stdin.write("y\n")
    p4.stdin.flush()
    p4.stdin.close()
    # The pipe is closed on purpose to prove the deploy does not need more input.
    # communicate() closes stdin again when it is still set, which raises
    # ValueError on an already-closed file, so drop the reference first.
    p4.stdin = None
    for _ in range(80):
        if (rroot / "tmp/mid_install_reached").exists():
            break
        time.sleep(0.1)
    sever_active_ssh_and_link()
    p4.communicate(timeout=15)
    time.sleep(5.0)
    inj_caught = not core_matches(v0_repo) and (rroot / "run/surflare_deploy.pending").is_file()
    sp.run(["ip", "link", "set", "veth-cli", "up"], check=True)

    out_json.write_text(
        json.dumps(
            {
                "case1_disconnect_unknown_and_oob_deadman": honest_unknown and oob_recovered,
                "case2_fresh_ssh_login_recovered": fresh_ssh_ok,
                "case3_ssh_commit_and_cli_rollback": post_commit_rb_ok,
                "case4_injection_neutered_deadman_caught": inj_caught,
                "details": {
                    "rc1": rc1,
                    "honest_unknown": honest_unknown,
                    "oob_recovered": oob_recovered,
                    "fresh_ssh_stdout": fresh_ssh.stdout.strip(),
                    "committed_before": committed_before,
                    "rb_cli_rc": rb_cli.returncode,
                    "inj_caught": inj_caught,
                },
            },
            indent=2,
        )
        + "\n",
        encoding="utf-8",
    )
finally:
    (td / "stop_rtr").write_text("1\n", encoding="utf-8")
    try:
        rtr_proc.wait(timeout=5)
    except sp.TimeoutExpired:
        rtr_proc.kill()
''',
    encoding="utf-8",
)

uid = os.getuid()
gid = os.getgid()
if uid == 0:
    sp.run(
        ["unshare", "-n", "-m", sys.executable, "-I", "-B", str(inner_py), str(repo), str(td), sshd_bin, str(results_path)],
        check=True,
    )
else:
    user = getpass.getuser()
    sub_u = find_subid(Path("/etc/subuid"), user, uid)
    sub_g = find_subid(Path("/etc/subgid"), user, gid)
    if sub_u is None or sub_g is None:
        results_path.write_text(json.dumps({"skip": "missing /etc/subuid or /etc/subgid range"}) + "\n", encoding="utf-8")
        sys.exit(0)
    c_r, p_w = os.pipe()
    os.set_inheritable(c_r, True)
    proc = sp.Popen(
        [
            "unshare",
            "-U",
            "-n",
            "-m",
            "-f",
            "sh",
            "-c",
            f'IFS= read -r _ <&{c_r}; exec "{sys.executable}" -I -B "{inner_py}" "{repo}" "{td}" "{sshd_bin}" "{results_path}"',
        ],
        pass_fds=(c_r,),
    )
    os.close(c_r)
    time.sleep(0.15)
    sp.run(["newuidmap", str(proc.pid), "0", str(uid), "1", "1", str(sub_u), "100"], check=True)
    sp.run(["newgidmap", str(proc.pid), "0", str(gid), "1", "1", str(sub_g), "100"], check=True)
    os.write(p_w, b"go\n")
    os.close(p_w)
    rc = proc.wait(timeout=120)
    if rc != 0:
        sys.exit(rc)
PYEOF
_py_rc=$?

if [ "$_py_rc" -ne 0 ] || [ ! -f "$TMP/results.json" ]; then
	bad "real OpenSSH netns runner exited non-zero (rc=$_py_rc)"
	echo "RESULT: $pass passed, $fail failed"
	exit 1
fi

if grep -q '"skip":' "$TMP/results.json"; then
	echo "SKIP: $(cat "$TMP/results.json")"
	exit 2
fi

check_field() {
	local key="$1" desc="$2"
	if python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); sys.exit(0 if d.get(sys.argv[2]) is True else 1)' "$TMP/results.json" "$key"; then
		ok "$desc"
	else
		bad "$desc ($(cat "$TMP/results.json"))"
	fi
}

check_field "case1_disconnect_unknown_and_oob_deadman" "ordered mid-install OpenSSH disconnect reports UNKNOWN OUTCOME (rc=3) and out-of-band console observes deadman v0 recovery"
check_field "case2_fresh_ssh_login_recovered" "restoring veth link allows fresh real OpenSSH login to verify recovered v0 bundle and live daemon"
check_field "case3_ssh_commit_and_cli_rollback" "real OpenSSH deploy commits v1 and surflare_deploy.sh --rollback restores v0 over SSH"
check_field "case4_injection_neutered_deadman_caught" "injection (deadman neutered) leaves disconnected real OpenSSH install unrecovered -- teeth proven"

echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ] && [ "$pass" -eq 4 ]
