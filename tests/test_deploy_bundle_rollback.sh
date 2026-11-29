#!/usr/bin/env bash
# End-to-end verification of versioned bundle deployment and rollback:
#   1. Rejects bare unbundled single-file positional arguments
#   2. Happy-path 6-file core bundle install + mode/hash/version checks + --all zero drift
#   3. Corrupt staged archive aborts before touching any live file
#   4. Mid-swap partial failure rolls back already-swapped files immediately
#   5. Post-restart daemon crash rolls back all bundle files and restores healthy v0 daemon
#   6. Mid-install SSH disconnect triggers detached deadman auto-rollback + daemon recovery
#   7. Inline bug-injection teeth on deadman launch and post-deploy manifest verification
# shellcheck disable=SC2015  # ok/bad idiom
set -u
cd "$(dirname "$0")/.." || exit 1
DEPLOY="scripts/surflare_deploy.sh"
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

TMP="$(mktemp -d)"
# TMPDIR here is a symlink into /var/tmp, and readlink -f canonicalises what it
# sees; comparing a canonical path against a symlinked one fails on strings that
# name the same directory. Keep every derived path canonical from the start.
TMP="$(cd "$TMP" && pwd -P)"
RROOT="$TMP/rootbox"
V0_REPO="$TMP/repo_v0"
V1_REPO="$TMP/repo_v1"
STUB="$TMP/bin"
mkdir -p "$RROOT" "$V0_REPO" "$V1_REPO" "$STUB"

cleanup() {
	local pid
	if [ -f "$RROOT/run/surflare_watchdog.pid" ]; then
		pid="$(cat "$RROOT/run/surflare_watchdog.pid" 2>/dev/null || true)"
		[ -n "$pid" ] && kill "$pid" 2>/dev/null || true
	fi
	if [ -f "$TMP/all_daemons.pids" ]; then
		while IFS= read -r pid; do
			[ -n "$pid" ] && kill "$pid" 2>/dev/null || true
		done <"$TMP/all_daemons.pids"
	fi
	rm -rf "$TMP"
}
trap cleanup EXIT

# Build V0 and V1 repositories from the real scripts/installed-files.list.
# Keep all files valid POSIX sh/bash/python/text with identical NODE=/TRANSIT= on watchdog.
build_repo_pair() {
	cp -rp scripts router surflare_watchdog.sh "$V0_REPO/"
	# Populate any extra files referenced by installed-files.list from main worktree.
	while IFS=: read -r raw_src dest mode; do
		[ -n "${raw_src:-}" ] || continue
		case "$raw_src" in \#*) continue ;; esac
		src="${raw_src//@MODE@/rule}"
		if [ -f "$src" ] && [ ! -f "$V0_REPO/$src" ]; then
			mkdir -p "$V0_REPO/$(dirname "$src")"
			cp -p "$src" "$V0_REPO/$src"
		fi
		src_g="${raw_src//@MODE@/global}"
		if [ -f "$src_g" ] && [ ! -f "$V0_REPO/$src_g" ]; then
			mkdir -p "$V0_REPO/$(dirname "$src_g")"
			cp -p "$src_g" "$V0_REPO/$src_g"
		fi
	done <scripts/installed-files.list

	# Install safe local test init.d/surflare-watchdog in V0 that tracks live PID under REMOTE_ROOT.
	cat >"$V0_REPO/router/services/procd/surflare-watchdog" <<'EOF'
#!/bin/sh
# v0 test daemon
R="${REMOTE_ROOT:-}"
_self_path=""
for _fd in /proc/$$/fd/*; do
	[ -e "$_fd" ] || continue
	_t=$(readlink "$_fd" 2>/dev/null) || continue
	case "$_t" in
	*/etc/init.d/surflare-watchdog)
		_self_path="$_t"
		break
		;;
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
start | restart)
	if [ -f "${R}/run/surflare_watchdog.pid" ]; then
		_old=$(cat "${R}/run/surflare_watchdog.pid" 2>/dev/null || true)
		[ -n "$_old" ] && kill "$_old" 2>/dev/null || true
	fi
	mkdir -p "${R}/run" "${R}/tmp"
	printf 'v0\n' >"${R}/run/active_daemon_version"
	sleep 600 >/dev/null 2>&1 &
	_pid=$!
	printf '%s\n' "$_pid" >"${R}/run/surflare_watchdog.pid"
	if [ -n "$_broot" ] && [ -n "$_bid" ]; then
		printf '%s\t%s\t%s\n' "$_pid" "$_bid" "$_broot" >"${R}/run/surflare_watchdog.bundle_pin"
	else
		rm -f "${R}/run/surflare_watchdog.bundle_pin"
	fi
	[ -n "${PID_TRACK_FILE:-}" ] && printf '%s\n' "$_pid" >>"${PID_TRACK_FILE}"
	;;
esac
exit 0
EOF
	chmod 755 "$V0_REPO/router/services/procd/surflare-watchdog"
	# Replace watchdog script cleanly so bash -n passes fast and versions differ distinctly.
	printf '#!/usr/bin/env bash\nNODE="Seattle"\nTRANSIT="Tokyo"\nBUNDLE_REV="v0"\n' >"$V0_REPO/surflare_watchdog.sh"
	chmod 755 "$V0_REPO/surflare_watchdog.sh"
	cp -p "$V0_REPO/router/zoro-exit" "$V0_REPO/router/zoro-exit.orig"
	printf '# v0-marker\n' >>"$V0_REPO/router/zoro-exit"
	printf '# v0-marker\n' >>"$V0_REPO/router/services/procd/surflare-bootlock"
	printf '# v0-marker\n' >>"$V0_REPO/router/rule/hotplug-nftables-20-surflare-lan-tproxy"
	printf '# v0-marker\n' >>"$V0_REPO/router/rule/surflare-lan-tproxy.nft"

	cp -rp "$V0_REPO/." "$V1_REPO/"
	sed -i 's/BUNDLE_REV="v0"/BUNDLE_REV="v1"/' "$V1_REPO/surflare_watchdog.sh"
	sed 's/v0 test daemon/v1 test daemon/; s/printf '\''v0\\n'\''/printf '\''v1\\n'\''/' \
		"$V0_REPO/router/services/procd/surflare-watchdog" >"$V1_REPO/router/services/procd/surflare-watchdog"
	chmod 755 "$V1_REPO/router/services/procd/surflare-watchdog"
	printf '# v1-marker\n' >>"$V1_REPO/router/zoro-exit"
	printf '# v1-marker\n' >>"$V1_REPO/router/services/procd/surflare-bootlock"
	printf '# v1-marker\n' >>"$V1_REPO/router/rule/hotplug-nftables-20-surflare-lan-tproxy"
	printf '# v1-marker\n' >>"$V1_REPO/router/rule/surflare-lan-tproxy.nft"
}

CORE_DESTS=(
	"/usr/local/sbin/surflare_watchdog.sh:surflare_watchdog.sh:755"
	"/usr/bin/zoro-exit:router/zoro-exit:755"
	"/etc/init.d/surflare-watchdog:router/services/procd/surflare-watchdog:755"
	"/etc/init.d/surflare-bootlock:router/services/procd/surflare-bootlock:755"
	"/etc/hotplug.d/nftables/20-surflare-lan-tproxy:router/rule/hotplug-nftables-20-surflare-lan-tproxy:755"
	"/etc/surflare-lan-tproxy.nft:router/rule/surflare-lan-tproxy.nft:644"
)

seed_v0_box() {
	local pid spec dest src mode raw_src _rel _rel_dir _d _up _link_val _prev_umask
	_prev_umask=$(umask)
	umask 022
	if [ -f "$RROOT/run/surflare_watchdog.pid" ]; then
		pid="$(cat "$RROOT/run/surflare_watchdog.pid" 2>/dev/null || true)"
		[ -n "$pid" ] && kill "$pid" 2>/dev/null || true
	fi
	rm -rf "${RROOT:?}/usr" "${RROOT:?}/etc" "${RROOT:?}/run" "${RROOT:?}/tmp"
	_rel_dir="$RROOT/etc/surflare/releases/v0-release"
	mkdir -p "$RROOT/run" "$RROOT/tmp" "$RROOT/etc/surflare" "$_rel_dir"
	while IFS=: read -r raw_src dest mode; do
		[ -n "${raw_src:-}" ] || continue
		case "$raw_src" in \#*) continue ;; esac
		src="${raw_src//@MODE@/rule}"
		_rel="${dest#/}"
		mkdir -p "$_rel_dir/$(dirname "$_rel")" "$RROOT$(dirname "$dest")"
		cp -p "$V0_REPO/$src" "$_rel_dir/$_rel"
		chmod "$mode" "$_rel_dir/$_rel"
		_d=$(dirname "$dest")
		_up=""
		while [ "$_d" != "/" ] && [ -n "$_d" ]; do
			_up="../$_up"
			_d=$(dirname "$_d")
		done
		_link_val="${_up}etc/surflare/current/${_rel}"
		ln -s "$_link_val" "$RROOT$dest"
	done <"$V0_REPO/scripts/installed-files.list"
	printf 'v0-release\n' >"$_rel_dir/.bundle-release"
	ln -s "releases/v0-release" "$RROOT/etc/surflare/current"
	printf 'v0-release\n' >"$RROOT/etc/surflare/bundle-version"
	REMOTE_ROOT="$RROOT" "$RROOT/etc/init.d/surflare-watchdog" start
	umask "$_prev_umask"
}

matches_repo_core() {
	local repo="$1" spec dest src mode s1 s2 gm
	for spec in "${CORE_DESTS[@]}"; do
		IFS=: read -r dest src mode <<<"$spec"
		[ -f "$RROOT$dest" ] || return 1
		s1=$(sha256sum "$repo/$src" | cut -d' ' -f1)
		s2=$(sha256sum "$RROOT$dest" | cut -d' ' -f1)
		[ "$s1" = "$s2" ] || return 1
		gm=$(stat -L -c '%a' "$RROOT$dest")
		[ "$gm" = "$mode" ] || return 1
	done
	return 0
}

cat >"$STUB/scp" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null 2>&1 || true
src="$1"
dst="${2#*:}"
mkdir -p "$(dirname "$dst")"
cp "$src" "$dst"
if [ "${STUB_CORRUPT_SCP:-0}" -eq 1 ]; then
	printf 'CORRUPTED_BYTES' >"$dst"
fi
EOF

cat >"$STUB/ssh" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "-n" ]; then shift; else cat >/dev/null 2>&1 || true; fi
shift
# The install payload now travels as a file (`sh '<path>'`) because the box refuses
# long command lines. Resolve it so these stubs keep keying on what the payload says
# instead of on argv text that no longer carries it.
case "$1" in
"sh '"*"'") _pf=$(printf '%s\n' "$1" | sed -e "s/^sh '//" -e "s/'$//") ;;
*) _pf="" ;;
esac
_pf_text=$(cat "$_pf" 2>/dev/null || true)
if [ "${STUB_DISCONNECT_ON_APPLY:-0}" -eq 1 ]; then
	case "$_pf_text" in
	*"APPLY_OK:"* | *"APPLY_NO_RESTART_OK:"*)
		# Simulate mid-swap SSH drop right after real deadman.sh is armed
		# and 2 files have been overwritten (before swap finishes or restarts).
		/bin/sh -c "
$(sed '/^swap_all()/,$d' "$_pf")
cp \"\${STAGE}/payload/usr/local/sbin/surflare_watchdog.sh\" \"\${R}/usr/local/sbin/surflare_watchdog.sh\"
cp \"\${STAGE}/payload/usr/bin/zoro-exit\" \"\${R}/usr/bin/zoro-exit\"
exit 255
"
		exit $?
		;;
	esac
fi
if [ -n "${STUB_CAPTURE_VERIFY:-}" ]; then
	case "$1" in
	*"VERIFIED_COMMITTED:"*) printf '%s\n' "$1" >"$STUB_CAPTURE_VERIFY" ;;
	esac
fi
if [ -n "${STUB_CAPTURE_APPLY:-}" ]; then
	case "$_pf_text" in
	*"APPLY_NO_RESTART_OK:"*)
		# Capture the payload itself, not the argv that runs it: the case below both
		# reads BAK out of this text and executes it as the install script.
		printf '%s\n' "$_pf_text" >"$STUB_CAPTURE_APPLY"
		[ "${STUB_CAPTURE_APPLY_ONLY:-0}" -eq 1 ] && exit 254
		;;
	esac
fi
exec /bin/sh -c "$1"
EOF

# SSH wrapper for surflare_drift_check.sh (translates /path -> $RROOT/path on md5sum).
cat >"$STUB/drift_ssh" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "-n" ]; then shift; fi
shift
# The install payload now travels as a file (`sh '<path>'`) because the box refuses
# long command lines. Resolve it so these stubs keep keying on what the payload says
# instead of on argv text that no longer carries it.
case "$1" in
"sh '"*"'") _pf=$(printf '%s\n' "$1" | sed -e "s/^sh '//" -e "s/'$//") ;;
*) _pf="" ;;
esac
_pf_text=$(cat "$_pf" 2>/dev/null || true)
cmd="$1"
# Re-prefix absolute router paths with REMOTE_ROOT and print router paths cleanly.
python3 - "$RROOT" "$cmd" <<'PYEOF'
import hashlib, os, sys
rroot, cmd = sys.argv[1], sys.argv[2]
assert cmd.startswith("md5sum ")
for p in cmd.split()[1:]:
    fp = rroot + p
    if os.path.isfile(fp):
        h = hashlib.md5(open(fp, "rb").read()).hexdigest()
        print(f"{h}  {p}")
PYEOF
EOF

chmod 755 "$STUB/scp" "$STUB/ssh" "$STUB/drift_ssh"
export PID_TRACK_FILE="$TMP/all_daemons.pids"
export SSH_CMD="$STUB/ssh"
export SCP_CMD="$STUB/scp"
export REMOTE_ROOT="$RROOT"

build_repo_pair

# 1. Reject bare unbundled positional file argument
seed_v0_box
if DEPLOY_REPO="$V1_REPO" bash "$DEPLOY" "$V1_REPO/surflare_watchdog.sh" >"$TMP/out1" 2>&1; then
	bad "bare unbundled file argument was accepted"
else
	if grep -q 'bare unbundled' "$TMP/out1" && matches_repo_core "$V0_REPO"; then
		ok "bare unbundled single-file deploy rejected without touching box"
	else
		bad "unexpected output or mutation on bare file rejection"
	fi
fi

# 2. Happy path 6-file bundle + --all full manifest with 0 drift
seed_v0_box
mkdir -p "$TMP/case2_tmp"
if printf 'y\n' | TMPDIR="$TMP/case2_tmp" DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" \
	bash "$DEPLOY" >"$TMP/out2" 2>&1; then
	_rel="$(cat "$RROOT/etc/surflare/bundle-version" 2>/dev/null || true)"
	if matches_repo_core "$V1_REPO" &&
		[ -n "$_rel" ] &&
		[ -f "$RROOT/etc/surflare/rollback-${_rel}/COMMITTED" ] &&
		[ ! -e "$RROOT/run/surflare_deploy.pending" ] &&
		[ -z "$(ls -A "$TMP/case2_tmp")" ] &&
		[ "$(cat "$RROOT/run/active_daemon_version")" = "v1" ]; then
		ok "happy-path 6-file bundle install, restart, mode/hash verify, and deadman disarm pass"
	else
		bad "happy-path post-state mismatch (rel=$_rel tmp=$(ls -A "$TMP/case2_tmp"))"
	fi
else
	bad "happy-path bundle deploy failed: $(cat "$TMP/out2")"
fi

# --all full manifest + surflare_drift_check.sh == 0
seed_v0_box
printf '# v1-extra\n' >>"$V1_REPO/router/surflare_route_updater.sh"
if printf 'y\n' | DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" \
	bash "$DEPLOY" --all >"$TMP/out2b" 2>&1 &&
	RROOT="$RROOT" SSH_CMD="$STUB/drift_ssh" sh "$V1_REPO/scripts/surflare_drift_check.sh" --mode rule >"$TMP/drift.out" 2>&1; then
	ok "--all bundle install leaves 0 drifted, 0 missing under surflare_drift_check.sh"
else
	bad "--all bundle install or drift check failed: $(cat "$TMP/out2b") $(cat "$TMP/drift.out")"
fi

# 3. Corrupt staged archive aborts during stage before mutating live files
seed_v0_box
if printf 'y\n' | STUB_CORRUPT_SCP=1 DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" \
	bash "$DEPLOY" >"$TMP/out3" 2>&1; then
	bad "corrupt staged payload succeeded"
else
	if matches_repo_core "$V0_REPO" && [ "$(cat "$RROOT/run/active_daemon_version")" = "v0" ]; then
		ok "corrupt staged payload aborts in staging with zero live mutations"
	else
		bad "corrupt staged payload altered live state"
	fi
fi

# 4. Mid-swap partial failure on 5th target (.new.$$ fails) rolls back files 1..4 cleanly
seed_v0_box
SWAP_FAIL_BIN="$TMP/swap_fail_bin"
mkdir -p "$SWAP_FAIL_BIN"
_real_ln="$(command -v ln)"
cat >"$SWAP_FAIL_BIN/ln" <<EOF
#!/usr/bin/env sh
case "\${3:-}" in
*/etc/hotplug.d/nftables/20-surflare-lan-tproxy.new.*) exit 1 ;;
esac
exec ${_real_ln} "\$@"
EOF
chmod 755 "$SWAP_FAIL_BIN/ln"
if printf 'y\n' | PATH="$SWAP_FAIL_BIN:$PATH" DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" \
	bash "$DEPLOY" >"$TMP/out4" 2>&1; then
	bad "mid-swap partial failure succeeded unexpectedly"
else
	if matches_repo_core "$V0_REPO" &&
		[ "$(cat "$RROOT/etc/surflare/bundle-version")" = "v0-release" ] &&
		ls "$RROOT"/etc/surflare/rollback-*/ROLLED_BACK >/dev/null 2>&1 &&
		[ ! -e "$RROOT/run/surflare_deploy.pending" ] &&
		grep -q 'rolling back immediately' "$TMP/out4" &&
		[ "$(cat "$RROOT/run/active_daemon_version")" = "v0" ]; then
		ok "mid-swap failure immediately rolls back already-swapped files and preserves v0 daemon"
	else
		bad "mid-swap rollback failed: $(cat "$TMP/out4")"
	fi
fi

# 5. Post-restart daemon crash rolls back all 6 files and recovers v0 daemon
seed_v0_box
V1_CRASH="$TMP/repo_v1_crash"
cp -rp "$V1_REPO" "$V1_CRASH"
cat >"$V1_CRASH/router/services/procd/surflare-watchdog" <<'EOF'
#!/bin/sh
R="${REMOTE_ROOT:-}"
mkdir -p "${R}/run"
printf '999999\n' >"${R}/run/surflare_watchdog.pid"
exit 0
EOF
chmod 755 "$V1_CRASH/router/services/procd/surflare-watchdog"
if printf 'y\n' | DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_CRASH" \
	bash "$DEPLOY" >"$TMP/out5" 2>&1; then
	bad "post-restart daemon crash reported deploy success"
else
	_pid5="$(cat "$RROOT/run/surflare_watchdog.pid" 2>/dev/null || true)"
	if matches_repo_core "$V0_REPO" &&
		[ "$(cat "$RROOT/etc/surflare/bundle-version")" = "v0-release" ] &&
		[ "$(cat "$RROOT/run/active_daemon_version")" = "v0" ] &&
		[ -n "$_pid5" ] && kill -0 "$_pid5" 2>/dev/null; then
		ok "post-restart crash triggers full rollback of all 6 files and restores live v0 daemon"
	else
		bad "post-restart crash rollback failed: $(cat "$TMP/out5")"
	fi
fi

# 6. Mid-install SSH disconnect triggers detached deadman auto-rollback + daemon recovery
seed_v0_box
if printf 'y\n' | STUB_DISCONNECT_ON_APPLY=1 DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=2 \
	DEPLOY_REPO="$V1_REPO" bash "$DEPLOY" >"$TMP/out6" 2>&1; then
	bad "disconnect-simulated apply exited 0 unexpectedly"
fi
# Wait for detached setsid deadman timer (2s) to fire and restore all files.
_rb_done=0
for _ in $(seq 1 40); do
	if [ -f "$RROOT/etc/surflare/bundle-version" ] &&
		[ "$(cat "$RROOT/etc/surflare/bundle-version")" = "v0-release" ] &&
		[ ! -e "$RROOT/run/surflare_deploy.pending" ] &&
		matches_repo_core "$V0_REPO"; then
		_rb_done=1
		break
	fi
	sleep 0.2
done
_pid6="$(cat "$RROOT/run/surflare_watchdog.pid" 2>/dev/null || true)"
if [ "$_rb_done" -eq 1 ] &&
	ls "$RROOT"/etc/surflare/rollback-*/ROLLED_BACK >/dev/null 2>&1 &&
	grep -q "ROLLBACK OK:" "$RROOT"/etc/surflare/rollback-*/deadman.log 2>/dev/null &&
	! ls "$RROOT"/tmp/surflare-deadman-*.log >/dev/null 2>&1 &&
	[ -n "$_pid6" ] && kill -0 "$_pid6" 2>/dev/null &&
	[ "$(cat "$RROOT/run/active_daemon_version")" = "v0" ]; then
	ok "mid-install SSH disconnect automatically triggers deadman rollback of all 6 files + v0 daemon recovery"
else
	bad "disconnect deadman rollback failed (rb=$_rb_done wd_ver=$(cat "$RROOT/run/active_daemon_version" 2>/dev/null) out6=$(cat "$TMP/out6" 2>/dev/null) dm=$(cat "$RROOT"/etc/surflare/rollback-*/deadman.log 2>/dev/null) pend=$(cat "$RROOT/run/surflare_deploy.pending" 2>/dev/null || echo none))"
fi

# 7a. Inline teeth injection: neuter deadman launch -> Case 6 fails to recover!
NEUT_DM="$TMP/deploy_no_deadman.sh"
if python3 - "$DEPLOY" "$NEUT_DM" <<'PYEOF'; then
import sys
text = open(sys.argv[1], encoding="utf-8").read()
needle1 = r'setsid sh \"\${BAK}/deadman.sh\"'
needle2 = r'sh \"\${BAK}/deadman.sh\" \"\$TIMEOUT\"'
assert needle1 in text and needle2 in text, "deadman launch lines not found"
text = text.replace(needle1, ': # INJECTED', 1)
text = text.replace(needle2, ': # INJECTED', 1)
open(sys.argv[2], "w", encoding="utf-8").write(text)
PYEOF
	:
else
	bad "failed generating deadman injection script"
fi
if [ ! -s "$NEUT_DM" ]; then
	bad "deadman injection script empty or missing"
else
	seed_v0_box
	printf 'y\n' | STUB_DISCONNECT_ON_APPLY=1 DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=2 \
		DEPLOY_REPO="$V1_REPO" bash "$NEUT_DM" >"$TMP/out7a" 2>&1 || true
	sleep 2.5
	if matches_repo_core "$V0_REPO"; then
		bad "neutered deadman still restored v0 -- teeth broken"
	else
		ok "injection (deadman neutered) leaves partial v1 state unrecovered -- teeth proven"
	fi
fi

# 7b. Inline teeth injection: neuter post-deploy sha256 verify -> tampered live target passes deploy!
NEUT_V="$TMP/deploy_no_verify.sh"
if python3 - "$DEPLOY" "$NEUT_V" <<'PYEOF'; then
import sys
text = open(sys.argv[1], encoding="utf-8").read()
needle = r'if [ \"\$got\" != \"\$sha\" ]; then'
assert needle in text, "post-deploy sha check not found"
text = text.replace(needle, 'if false; then # INJECTED', 1)
open(sys.argv[2], "w", encoding="utf-8").write(text)
PYEOF
	:
else
	bad "failed generating sha256 verify injection script"
fi
seed_v0_box
V1_TAMPER="$TMP/repo_v1_tamper"
cp -rp "$V1_REPO" "$V1_TAMPER"
cat >"$V1_TAMPER/router/services/procd/surflare-watchdog" <<'EOF'
#!/bin/sh
R="${REMOTE_ROOT:-}"
case "${1:-}" in
start | restart)
	# Tamper zoro-exit on disk right after swap before post-wait verify runs.
	printf '#!/bin/sh\necho tampered\n' >"${R}/usr/bin/zoro-exit"
	mkdir -p "${R}/run"
	sleep 60 >/dev/null 2>&1 &
	printf '%s\n' "$!" >"${R}/run/surflare_watchdog.pid"
	;;
esac
exit 0
EOF
chmod 755 "$V1_TAMPER/router/services/procd/surflare-watchdog"
if printf 'y\n' | DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_TAMPER" \
	bash "$DEPLOY" >"$TMP/out7b_real" 2>&1; then
	bad "real deploy accepted tampered zoro-exit after restart"
else
	if matches_repo_core "$V0_REPO" &&
		grep -q 'checksum drift on /usr/bin/zoro-exit' "$TMP/out7b_real"; then
		ok "real deploy detects post-restart checksum tampering and rolls back"
	else
		bad "real deploy missed tampered checksum rollback: $(cat "$TMP/out7b_real")"
	fi
fi
if [ ! -s "$NEUT_V" ]; then
	bad "verify injection script empty or missing"
else
	seed_v0_box
	if printf 'y\n' | DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_TAMPER" \
		bash "$NEUT_V" >"$TMP/out7b_inj" 2>&1; then
		ok "injection (post-deploy verify neutered) lets tampered file pass -- teeth proven"
	else
		bad "neutered verify still rejected tampered file: $(cat "$TMP/out7b_inj")"
	fi
fi

# 8. Missing/empty pidfile crash must NOT pass busybox ash `kill -0 ""` bug
seed_v0_box
V1_NOPID="$TMP/repo_v1_nopid"
cp -rp "$V1_REPO" "$V1_NOPID"
cat >"$V1_NOPID/router/services/procd/surflare-watchdog" <<'EOF'
#!/bin/sh
R="${REMOTE_ROOT:-}"
rm -f "${R}/run/surflare_watchdog.pid"
: >"${R}/run/surflare_watchdog.pid"
exit 0
EOF
chmod 755 "$V1_NOPID/router/services/procd/surflare-watchdog"
if printf 'y\n' | DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_NOPID" \
	bash "$DEPLOY" >"$TMP/out8" 2>&1; then
	bad "empty pidfile crash falsely committed deploy"
else
	if matches_repo_core "$V0_REPO" &&
		grep -q 'watchdog pid missing or invalid' "$TMP/out8" &&
		[ "$(cat "$RROOT/run/active_daemon_version")" = "v0" ]; then
		ok "missing/empty watchdog pidfile triggers rollback instead of busybox kill -0 '' success"
	else
		bad "empty pidfile rollback failed: $(cat "$TMP/out8")"
	fi
fi

# 9. Invalid DEPLOY_CONFIRM_TIMEOUT <= DEPLOY_WAIT rejected before mutating box
seed_v0_box
if DEPLOY_WAIT=2 DEPLOY_REPO="$V1_REPO" bash "$DEPLOY" --confirm-timeout 1 >"$TMP/out9" 2>&1; then
	bad "invalid confirm-timeout <= deploy-wait accepted"
else
	if matches_repo_core "$V0_REPO" && grep -q 'must be greater than DEPLOY_WAIT' "$TMP/out9"; then
		ok "rejects DEPLOY_CONFIRM_TIMEOUT <= DEPLOY_WAIT prior to staging"
	else
		bad "unexpected timeout validation failure: $(cat "$TMP/out9")"
	fi
fi

# 10a. --no-restart swaps cleanly, keeps daemon untouched, writes COMMITTED & clears pending
seed_v0_box
if DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" \
	bash "$DEPLOY" --no-restart >"$TMP/out10a" 2>&1; then
	_rel10="$(cat "$RROOT/etc/surflare/bundle-version" 2>/dev/null || true)"
	if matches_repo_core "$V1_REPO" &&
		[ -f "$RROOT/etc/surflare/rollback-${_rel10}/COMMITTED" ] &&
		[ ! -e "$RROOT/run/surflare_deploy.pending" ] &&
		[ "$(cat "$RROOT/run/active_daemon_version")" = "v0" ]; then
		ok "--no-restart commits bundle hashes/modes without restarting daemon"
	else
		bad "--no-restart state mismatch"
	fi
else
	bad "--no-restart failed: $(cat "$TMP/out10a")"
fi

# 10b. --mode global + fresh had_prev=0/had_no_bundle_version crash removal
rm -rf "${RROOT:?}/usr" "${RROOT:?}/etc" "${RROOT:?}/run" "${RROOT:?}/tmp"
mkdir -p "$RROOT/run" "$RROOT/tmp" "$RROOT/etc/surflare" "$RROOT/etc/init.d"
printf '#!/usr/bin/env bash\nNODE="Seattle"\nTRANSIT="Tokyo"\n' >"$RROOT/usr_empty_skip"
mkdir -p "$RROOT/usr/local/sbin"
printf '#!/usr/bin/env bash\nNODE="Seattle"\nTRANSIT="Tokyo"\nBUNDLE_REV="v0"\n' >"$RROOT/usr/local/sbin/surflare_watchdog.sh"
chmod 755 "$RROOT/usr/local/sbin/surflare_watchdog.sh"
if printf 'y\n' | DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_CRASH" \
	bash "$DEPLOY" --mode global >"$TMP/out10b" 2>&1; then
	bad "fresh crash deploy succeeded"
else
	if [ ! -e "$RROOT/usr/bin/zoro-exit" ] && [ ! -e "$RROOT/etc/surflare/bundle-version" ] &&
		[ ! -e "$RROOT/etc/surflare-lan-tproxy.nft" ]; then
		ok "crash rollback on fresh box deletes newly introduced files and bundle-version"
	else
		bad "had_prev=0 / had_no_bundle_version cleanup left files behind"
	fi
fi
# Now test --mode global happy path
seed_v0_box
if printf 'y\n' | DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" \
	bash "$DEPLOY" --mode global >"$TMP/out10b2" 2>&1; then
	s_gl=$(sha256sum "$V1_REPO/router/global/surflare-lan-tproxy.nft" | cut -d' ' -f1)
	d_gl=$(sha256sum "$RROOT/etc/surflare-lan-tproxy.nft" | cut -d' ' -f1)
	if [ "$s_gl" = "$d_gl" ]; then
		ok "--mode global installs global surflare-lan-tproxy.nft template cleanly"
	else
		bad "--mode global template hash mismatch"
	fi
else
	bad "--mode global happy path failed: $(cat "$TMP/out10b2")"
fi

# 10c. Pre-existing pending deploy recovered automatically before snapshotting prev/
seed_v0_box
STUB_DISCONNECT_ON_APPLY=1 DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=20 \
	bash -c 'printf "y\n" | DEPLOY_REPO="$1" bash "$2"' _ "$V1_REPO" "$DEPLOY" >"$TMP/out10c1" 2>&1 || true
# Remove deadman sleep so only pending file remains (partial v1 on disk), then re-deploy V1!
# Stage must recover pending rollback -> clean v0 BEFORE snapshotting prev/!
if printf 'y\n' | DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" \
	bash "$DEPLOY" >"$TMP/out10c2" 2>&1; then
	_new_rel="$(cat "$RROOT/etc/surflare/bundle-version")"
	_prev_z_sum=$(sha256sum "$RROOT/etc/surflare/rollback-${_new_rel}/prev/usr/bin/zoro-exit" | cut -d' ' -f1)
	_v0_z_sum=$(sha256sum "$V0_REPO/router/zoro-exit" | cut -d' ' -f1)
	if [ "$_prev_z_sum" = "$_v0_z_sum" ]; then
		ok "pre-existing pending deploy is rolled back before snapshotting next prev/ backup"
	else
		bad "pending deploy polluted next prev/ snapshot"
	fi
else
	bad "pending recovery deploy failed: $(cat "$TMP/out10c2")"
fi

# 10d. Mode drift on post-restart verify (non-zoro-exit target) + local syntax check abort
seed_v0_box
V1_MODEDRIFT="$TMP/repo_v1_modedrift"
cp -rp "$V1_REPO" "$V1_MODEDRIFT"
cat >"$V1_MODEDRIFT/router/services/procd/surflare-watchdog" <<'EOF'
#!/bin/sh
R="${REMOTE_ROOT:-}"
case "${1:-}" in
start | restart)
	chmod 755 "${R}/etc/surflare-lan-tproxy.nft"
	mkdir -p "${R}/run"
	sleep 60 >/dev/null 2>&1 &
	printf '%s\n' "$!" >"${R}/run/surflare_watchdog.pid"
	;;
esac
exit 0
EOF
chmod 755 "$V1_MODEDRIFT/router/services/procd/surflare-watchdog"
V1_BADSYN="$TMP/repo_v1_badsyn"
cp -rp "$V1_REPO" "$V1_BADSYN"
printf 'if true; then\n' >>"$V1_BADSYN/surflare_watchdog.sh"
if printf 'y\n' | DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_MODEDRIFT" \
	bash "$DEPLOY" >"$TMP/out10d1" 2>&1; then
	bad "mode drift passed post-deploy verify"
else
	if matches_repo_core "$V0_REPO" && grep -q 'mode drift on /etc/surflare-lan-tproxy.nft' "$TMP/out10d1"; then
		if DEPLOY_REPO="$V1_BADSYN" bash "$DEPLOY" >"$TMP/out10d2" 2>&1; then
			bad "local syntax error passed pre-flight"
		elif grep -q 'syntax check failed' "$TMP/out10d2"; then
			ok "post-deploy mode/exec drift triggers rollback and local syntax error aborts cleanly"
		else
			bad "syntax error message missing"
		fi
	else
		bad "mode drift rollback check failed: $(cat "$TMP/out10d1")"
	fi
fi

# 10e. Inline teeth injection: neuter stat -L -c '%a' check -> 755 template mode drift passes!
NEUT_MODE="$TMP/deploy_no_stat_mode.sh"
if python3 - "$DEPLOY" "$NEUT_MODE" <<'PYEOF'; then
import sys
text = open(sys.argv[1], encoding="utf-8").read()
needle = r'got_mode=\$(stat -L -c ' + "'%a'" + r' \"\$dst\" 2>/dev/null || true)'
assert needle in text, "post-deploy stat mode check not found"
text = text.replace(needle, 'got_mode=\"\" # INJECTED', 1)
open(sys.argv[2], "w", encoding="utf-8").write(text)
PYEOF
	:
else
	bad "failed generating mode check injection script"
fi
if [ ! -s "$NEUT_MODE" ]; then
	bad "mode injection script empty or missing"
else
	seed_v0_box
	if printf 'y\n' | DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_MODEDRIFT" \
		bash "$NEUT_MODE" >"$TMP/out10e_inj" 2>&1; then
		ok "injection (stat mode check neutered) lets 755 template mode drift pass -- teeth proven"
	else
		bad "neutered mode check still rejected mode drift: $(cat "$TMP/out10e_inj")"
	fi
fi

# 10f. Signal traps on HUP/INT/TERM must exit immediately instead of unlocking and resuming
RB_SIG="$TMP/rb_sig"
RB_BOX="$TMP/rb_box"
mkdir -p "$RB_SIG" "$RB_BOX/etc/init.d" "$RB_BOX/run"
: >"$RB_SIG/BACKUP_MANIFEST.tsv"
(
	# shellcheck disable=SC1090
	. "$DEPLOY"
	_write_rollback_script "$RB_SIG/rollback.sh"
)
cat >"$RB_BOX/etc/init.d/surflare-watchdog" <<'EOF'
#!/bin/sh
kill -TERM "$PPID" 2>/dev/null || true
exit 0
EOF
chmod 755 "$RB_BOX/etc/init.d/surflare-watchdog"
_sig_rc=0
REMOTE_ROOT="$RB_BOX" /bin/sh "$RB_SIG/rollback.sh" >"$TMP/out10f_sh" 2>&1 || _sig_rc=$?
_ash_ok=1
if command -v busybox >/dev/null 2>&1; then
	_ash_rc=0
	rm -f "$RB_SIG/ROLLED_BACK"
	rm -rf "$RB_SIG/.rb.lock"
	REMOTE_ROOT="$RB_BOX" busybox ash "$RB_SIG/rollback.sh" >"$TMP/out10f_ash" 2>&1 || _ash_rc=$?
	if [ "$_ash_rc" -eq 0 ] || [ -e "$RB_SIG/ROLLED_BACK" ] || [ -d "$RB_SIG/.rb.lock" ]; then
		_ash_ok=0
	fi
fi

# Capture the real remote verify script and execute it directly under HUP/INT/TERM.
seed_v0_box
CAP_V="$TMP/captured_verify.sh"
printf 'y\n' | STUB_CAPTURE_VERIFY="$CAP_V" DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" \
	bash "$DEPLOY" >"$TMP/out10f_cap" 2>&1 || true
_v_sig_ok=1
if [ ! -s "$CAP_V" ]; then
	_v_sig_ok=0
else
	_cap_bak=$(sed -n "s/.*BAK='\([^']*\)'.*/\1/p" "$CAP_V" | head -1)
	_v_shells=(/bin/sh)
	command -v busybox >/dev/null 2>&1 && _v_shells+=(busybox)
	for _vsh in "${_v_shells[@]}"; do
		for _sig in TERM HUP INT; do
			_vs="$TMP/verify_sig_${_vsh##*/}_${_sig}.sh"
			python3 - "$CAP_V" "$_vs" "$_sig" <<'PYEOF'
import sys
txt = open(sys.argv[1], encoding="utf-8").read()
sig = sys.argv[3]
needle = "trap 'exit 143' TERM\n"
assert needle in txt, "verify TERM trap missing"
open(sys.argv[2], "w", encoding="utf-8").write(txt.replace(needle, needle + f"kill -{sig} $$\n", 1))
PYEOF
			rm -f "${_cap_bak}/COMMITTED" "${_cap_bak}/ROLLED_BACK"
			rm -rf "${_cap_bak}/.rb.lock"
			_vrc=0
			case "$_sig" in
			TERM) _want_rc=143 ;;
			HUP) _want_rc=129 ;;
			INT) _want_rc=130 ;;
			esac
			if [ "$_vsh" = "busybox" ]; then
				python3 -c 'import signal, subprocess, sys; [signal.signal(s, signal.SIG_DFL) for s in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM)]; sys.exit(subprocess.call(sys.argv[1:]))' busybox ash "$_vs" >"$TMP/out10f_v_${_vsh}_${_sig}" 2>&1 || _vrc=$?
			else
				python3 -c 'import signal, subprocess, sys; [signal.signal(s, signal.SIG_DFL) for s in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM)]; sys.exit(subprocess.call(sys.argv[1:]))' "$_vsh" "$_vs" >"$TMP/out10f_v_${_vsh##*/}_${_sig}" 2>&1 || _vrc=$?
			fi
			if [ "$_vrc" -ne "$_want_rc" ] || [ -e "${_cap_bak}/COMMITTED" ] || [ -e "${_cap_bak}/ROLLED_BACK" ] || [ -d "${_cap_bak}/.rb.lock" ]; then
				_v_sig_ok=0
			fi
		done
	done
fi
if [ "$_sig_rc" -ne 0 ] &&
	[ ! -e "$RB_SIG/ROLLED_BACK" ] &&
	[ ! -d "$RB_SIG/.rb.lock" ] &&
	[ "$_ash_ok" -eq 1 ] &&
	[ "$_v_sig_ok" -eq 1 ]; then
	ok "rollback and verify signal traps exit on HUP/INT/TERM without resuming unlocked"
else
	bad "signal trap resumed unlocked (sh_rc=$_sig_rc ash_ok=$_ash_ok v_sig_ok=$_v_sig_ok)"
fi

# 10g. Non-zero surflare-watchdog restart during apply rolls back immediately
seed_v0_box
V1_RSTFAIL="$TMP/repo_v1_rstfail"
cp -rp "$V1_REPO" "$V1_RSTFAIL"
cat >"$V1_RSTFAIL/router/services/procd/surflare-watchdog" <<'EOF'
#!/bin/sh
exit 1
EOF
chmod 755 "$V1_RSTFAIL/router/services/procd/surflare-watchdog"
if printf 'y\n' | DEPLOY_WAIT=20 DEPLOY_CONFIRM_TIMEOUT=25 DEPLOY_REPO="$V1_RSTFAIL" \
	bash "$DEPLOY" >"$TMP/out10g" 2>&1; then
	bad "non-zero restart passed deploy"
else
	_pid10g="$(cat "$RROOT/run/surflare_watchdog.pid" 2>/dev/null || true)"
	if matches_repo_core "$V0_REPO" &&
		grep -q 'watchdog restart failed, rolling back' "$TMP/out10g" &&
		[ -n "$_pid10g" ] && kill -0 "$_pid10g" 2>/dev/null &&
		[ "$(cat "$RROOT/run/active_daemon_version")" = "v0" ]; then
		ok "non-zero restart during apply immediately rolls back and restores v0 daemon"
	else
		bad "non-zero restart rollback failed: $(cat "$TMP/out10g")"
	fi
fi

# 10h. --no-restart swap_all failure triggers rollback --no-restart preserving original v0 PID
seed_v0_box
_orig_pid10h="$(cat "$RROOT/run/surflare_watchdog.pid")"
if PATH="$SWAP_FAIL_BIN:$PATH" DEPLOY_REPO="$V1_REPO" \
	bash "$DEPLOY" --no-restart >"$TMP/out10h" 2>&1; then
	bad "--no-restart swap_all failure succeeded unexpectedly"
else
	_new_pid10h="$(cat "$RROOT/run/surflare_watchdog.pid" 2>/dev/null || true)"
	if matches_repo_core "$V0_REPO" &&
		[ "$_new_pid10h" = "$_orig_pid10h" ] &&
		ls "$RROOT"/etc/surflare/rollback-*/ROLLED_BACK >/dev/null 2>&1 &&
		[ ! -e "$RROOT/run/surflare_deploy.pending" ] &&
		grep -q 'rolling back immediately' "$TMP/out10h"; then
		ok "--no-restart swap_all failure rolls back files without restarting v0 daemon"
	else
		bad "--no-restart swap_all rollback failed (orig=$_orig_pid10h new=$_new_pid10h): $(cat "$TMP/out10h")"
	fi
fi

# 10i. .rb.lock contention yield on ROLLED_BACK + dead-PID stale lock recovery on rollback.sh & verify
seed_v0_box
STALE_V_SRC="$TMP/stale_v.sh"
printf 'y\n' | STUB_CAPTURE_VERIFY="$STALE_V_SRC" DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" \
	bash "$DEPLOY" >"$TMP/out10i_cap" 2>&1 || true
_lock_ok=1
if [ ! -s "$STALE_V_SRC" ]; then
	_lock_ok=0
else
	# Active lock contention yielding when ROLLED_BACK appears (rollback.sh + verify)
	_v_bak=$(sed -n "s/.*BAK='\([^']*\)'.*/\1/p" "$STALE_V_SRC" | head -1)
	_cont_rb="$TMP/cont_rb"
	cp -rp "$_v_bak" "$_cont_rb"
	rm -f "$_v_bak/COMMITTED" "$_v_bak/ROLLED_BACK" "$_cont_rb/COMMITTED" "$_cont_rb/ROLLED_BACK"
	mkdir -p "$_v_bak/.rb.lock" "$_cont_rb/.rb.lock"
	sleep 10 >/dev/null 2>&1 &
	_hold_pid=$!
	printf '%s\n' "$_hold_pid" >"$_v_bak/.rb.lock/pid"
	printf '%s\n' "$_hold_pid" >"$_cont_rb/.rb.lock/pid"
	# Verify also checks pre-existing ROLLED_BACK on lock acquisition.
	REMOTE_ROOT="$RROOT" /bin/sh "$_cont_rb/rollback.sh" --no-restart >"$TMP/out10i_crb" 2>&1 &
	_crb_p=$!
	/bin/sh "$STALE_V_SRC" >"$TMP/out10i_cv" 2>&1 &
	_cv_p=$!
	sleep 0.6
	: >"$_cont_rb/ROLLED_BACK"
	: >"$_v_bak/ROLLED_BACK"
	_crb_rc=0
	_cv_rc=0
	wait "$_crb_p" || _crb_rc=$?
	wait "$_cv_p" || _cv_rc=$?
	kill "$_hold_pid" 2>/dev/null || true
	wait "$_hold_pid" 2>/dev/null || true
	if [ "$_crb_rc" -ne 0 ] || [ "$_cv_rc" -eq 0 ] || ! grep -q 'deadman already rolled back' "$TMP/out10i_cv"; then
		_lock_ok=0
	fi

	# Dead-PID stale lock recovery in parallel across rollback.sh and verify (~31s).
	_st_rb="$TMP/stale_rb_dir"
	_st_v_root="$TMP/stale_v_root"
	mkdir -p "$_st_v_root"
	cp -rp "$RROOT/." "$_st_v_root/"
	_st_v_bak="$_st_v_root/etc/surflare/$(basename "$_v_bak")"
	cp -rp "$_v_bak" "$_st_rb"
	rm -f "$_st_rb/COMMITTED" "$_st_rb/ROLLED_BACK" "$_st_v_bak/COMMITTED" "$_st_v_bak/ROLLED_BACK"
	rm -rf "$_st_rb/.rb.lock" "$_st_v_bak/.rb.lock"
	mkdir -p "$_st_rb/.rb.lock" "$_st_v_bak/.rb.lock"
	printf '999999\n' >"$_st_rb/.rb.lock/pid"
	printf '999999\n' >"$_st_v_bak/.rb.lock/pid"
	_st_v_sh="$TMP/stale_verify_run.sh"
	python3 - "$STALE_V_SRC" "$_st_v_sh" "$RROOT" "$_st_v_root" <<'PYEOF'
import sys
txt = open(sys.argv[1], encoding="utf-8").read()
open(sys.argv[2], "w", encoding="utf-8").write(txt.replace(sys.argv[3], sys.argv[4]))
PYEOF
	REMOTE_ROOT="$RROOT" /bin/sh "$_st_rb/rollback.sh" --no-restart >"$TMP/out10i_srb" 2>&1 &
	_srb_p=$!
	/bin/sh "$_st_v_sh" >"$TMP/out10i_sv" 2>&1 &
	_sv_p=$!
	_srb_rc=0
	_sv_rc=0
	wait "$_srb_p" || _srb_rc=$?
	wait "$_sv_p" || _sv_rc=$?
	if [ "$_srb_rc" -ne 0 ] || [ ! -e "$_st_rb/ROLLED_BACK" ] ||
		[ "$_sv_rc" -ne 0 ] || [ ! -e "$_st_v_bak/COMMITTED" ] ||
		! grep -q 'VERIFIED_COMMITTED:' "$TMP/out10i_sv"; then
		_lock_ok=0
	fi
fi
if [ "$_lock_ok" -eq 1 ]; then
	ok ".rb.lock contention yield on ROLLED_BACK and dead-PID stale lock recovery pass"
else
	bad ".rb.lock contention or stale recovery failed"
fi

# 10j. --no-restart deadman rollback preserves v0 PID, and --no-restart commit honors .rb.lock + ROLLED_BACK
seed_v0_box
_orig_pid10j="$(cat "$RROOT/run/surflare_watchdog.pid")"
_nr_dm_ok=1
if STUB_DISCONNECT_ON_APPLY=1 DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=2 DEPLOY_REPO="$V1_REPO" \
	bash "$DEPLOY" --no-restart >"$TMP/out10j_dm" 2>&1; then
	_nr_dm_ok=0
else
	sleep 2.5
	_after_pid10j="$(cat "$RROOT/run/surflare_watchdog.pid" 2>/dev/null || true)"
	if ! matches_repo_core "$V0_REPO" ||
		[ "$_after_pid10j" != "$_orig_pid10j" ] ||
		[ "$(cat "$RROOT/run/active_daemon_version")" != "v0" ] ||
		! ls "$RROOT"/etc/surflare/rollback-*/ROLLED_BACK >/dev/null 2>&1 ||
		ls "$RROOT"/etc/surflare/rollback-*/COMMITTED >/dev/null 2>&1; then
		_nr_dm_ok=0
	fi
fi
seed_v0_box
CAP_A="$TMP/captured_apply_nr.sh"
STUB_CAPTURE_APPLY="$CAP_A" STUB_CAPTURE_APPLY_ONLY=1 DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=2 DEPLOY_REPO="$V1_REPO" \
	bash "$DEPLOY" --no-restart >"$TMP/out10j_cap" 2>&1 || true
_nr_lock_ok=1
if [ ! -s "$CAP_A" ]; then
	_nr_lock_ok=0
else
	_bak10j=$(sed -n "s/.*BAK='\([^']*\)'.*/\1/p" "$CAP_A" | head -1)
	mkdir -p "$_bak10j/.rb.lock"
	sleep 10 >/dev/null 2>&1 &
	_hold10j=$!
	printf '%s\n' "$_hold10j" >"$_bak10j/.rb.lock/pid"
	/bin/sh "$CAP_A" >"$TMP/out10j_lock" 2>&1 &
	_cap10j_p=$!
	sleep 0.8
	: >"$_bak10j/ROLLED_BACK"
	_cap10j_rc=0
	wait "$_cap10j_p" || _cap10j_rc=$?
	kill "$_hold10j" 2>/dev/null || true
	wait "$_hold10j" 2>/dev/null || true
	sleep 2.2
	if [ "$_cap10j_rc" -eq 0 ] ||
		[ -e "$_bak10j/COMMITTED" ] ||
		! grep -q 'deadman already rolled back' "$TMP/out10j_lock"; then
		_nr_lock_ok=0
	fi
fi
if [ "$_nr_dm_ok" -eq 1 ] && [ "$_nr_lock_ok" -eq 1 ]; then
	ok "--no-restart deadman honors no-restart rollback and commit yields on .rb.lock/ROLLED_BACK"
else
	bad "--no-restart deadman/lock failed (dm=$_nr_dm_ok lock=$_nr_lock_ok)"
fi

refresh_clone_pid() {
	local _croot="$1" _cpid _p1 _p2 _p3
	sleep 600 >/dev/null 2>&1 &
	_cpid=$!
	[ -n "${PID_TRACK_FILE:-}" ] && printf '%s\n' "$_cpid" >>"${PID_TRACK_FILE}"
	mkdir -p "${_croot}/run"
	printf '%s\n' "$_cpid" >"${_croot}/run/surflare_watchdog.pid"
	if [ -f "${_croot}/run/surflare_watchdog.bundle_pin" ]; then
		IFS=$'\t' read -r _p1 _p2 _p3 <"${_croot}/run/surflare_watchdog.bundle_pin" || true
		[ -n "${_p2:-}" ] && [ -n "${_p3:-}" ] &&
			printf '%s\t%s\t%s\n' "$_cpid" "$_p2" "$_p3" >"${_croot}/run/surflare_watchdog.bundle_pin"
	fi
}

# 10k. Uncontended post-acquire ROLLED_BACK guard (verify + apply --no-restart)
#      and concurrent same-directory dead-PID stale .rb.lock reclamation race.
seed_v0_box
CAP_A2="$TMP/captured_apply_unc.sh"
STUB_CAPTURE_APPLY="$CAP_A2" STUB_CAPTURE_APPLY_ONLY=1 DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=2 DEPLOY_REPO="$V1_REPO" \
	bash "$DEPLOY" --no-restart >"$TMP/out10k_cap_a" 2>&1 || true
_unc_ok=1
if [ ! -s "$CAP_A2" ]; then
	_unc_ok=0
else
	_unc_abak=$(sed -n "s/.*BAK='\([^']*\)'.*/\1/p" "$CAP_A2" | head -1)
	CAP_A2_RUN="$TMP/cap_a2_unc_run.sh"
	python3 - "$CAP_A2" "$CAP_A2_RUN" <<'PYEOF'
import sys
txt = open(sys.argv[1], encoding="utf-8").read()
needle = 'if [ "$NO_RESTART" -eq 1 ]; then\n'
assert needle in txt, "--no-restart block missing in CAP_A2"
txt = txt.replace(needle, ': > "${BAK}/ROLLED_BACK"\n' + needle, 1)
open(sys.argv[2], "w", encoding="utf-8").write(txt)
PYEOF
	rm -rf "$_unc_abak/.rb.lock" "$_unc_abak/COMMITTED" "$_unc_abak/ROLLED_BACK"
	_unc_a_rc=0
	/bin/sh "$CAP_A2_RUN" >"$TMP/out10k_unc_a" 2>&1 || _unc_a_rc=$?
	sleep 2.2
	if [ "$_unc_a_rc" -eq 0 ] ||
		[ -e "$_unc_abak/COMMITTED" ] ||
		[ -d "$_unc_abak/.rb.lock" ] ||
		! grep -q 'deadman already rolled back' "$TMP/out10k_unc_a"; then
		_unc_ok=0
	fi
fi
seed_v0_box
CAP_V2="$TMP/captured_verify_unc.sh"
printf 'y\n' | STUB_CAPTURE_VERIFY="$CAP_V2" DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" \
	bash "$DEPLOY" >"$TMP/out10k_cap_v" 2>&1 || true
_race_ok=1
_seen_com=0
_seen_rb=0
if [ ! -s "$CAP_V2" ]; then
	_unc_ok=0
	_race_ok=0
else
	_race_gold="$TMP/race_gold"
	mkdir -p "$_race_gold"
	cp -rp "$RROOT/." "$_race_gold/"
	_unc_vbak=$(sed -n "s/.*BAK='\([^']*\)'.*/\1/p" "$CAP_V2" | head -1)
	rm -rf "$_unc_vbak/.rb.lock" "$_unc_vbak/COMMITTED"
	: >"$_unc_vbak/ROLLED_BACK"
	_unc_v_rc=0
	/bin/sh "$CAP_V2" >"$TMP/out10k_unc_v" 2>&1 || _unc_v_rc=$?
	if [ "$_unc_v_rc" -eq 0 ] ||
		[ -e "$_unc_vbak/COMMITTED" ] ||
		[ -d "$_unc_vbak/.rb.lock" ] ||
		! grep -q 'deadman already rolled back' "$TMP/out10k_unc_v"; then
		_unc_ok=0
	fi
	_v_rel_bak=${_unc_vbak#"$RROOT"}
	_orig_10k_rroot="$RROOT"
	for _rr in v_slow1 v_slow2 rb_slow1 rb_slow2 fair1 fair2; do
		_rd="$TMP/race_run_${_rr}"
		_rv="$TMP/race_v_${_rr}.sh"
		_bdir="$TMP/race_bar_${_rr}"
		mkdir -p "$_rd" "$_bdir"
		cp -rp "$_race_gold/." "$_rd/"
		refresh_clone_pid "$_rd"
		_rbk="${_rd}${_v_rel_bak}"
		cat >"$_rbk/prev/etc/init.d/surflare-watchdog" <<'EOFW'
#!/bin/sh
sleep 0.3
exit 0
EOFW
		chmod 755 "$_rbk/prev/etc/init.d/surflare-watchdog"
		[ -f "$_rd/etc/surflare/releases/v0-release/etc/init.d/surflare-watchdog" ] &&
			cp -p "$_rbk/prev/etc/init.d/surflare-watchdog" "$_rd/etc/surflare/releases/v0-release/etc/init.d/surflare-watchdog"
		_rrb="${_rbk}/rollback_race.sh"
		rm -f "$_rbk/COMMITTED" "$_rbk/ROLLED_BACK"
		rm -rf "$_rbk/.rb.lock"*
		mkdir -p "$_rbk/.rb.lock"
		printf '999999\n' >"$_rbk/.rb.lock/pid"
		_stagger_arm="${_rr%%[0-9]*}"
		python3 - "$CAP_V2" "$_rbk/rollback.sh" "$_rv" "$_rrb" "$RROOT" "$_rd" "$_bdir" "$_stagger_arm" <<'PYEOF'
import sys
cap_v, rb_src, out_v, out_rb, old_r, new_r, bdir, arm = sys.argv[1:]
for role, src, dst in (("v", cap_v, out_v), ("rb", rb_src, out_rb)):
    txt = open(src, encoding="utf-8").read().replace(old_r, new_r)
    assert "_vi=0\n" in txt, f"_vi=0 missing in {src}"
    txt = txt.replace("_vi=0\n", "_vi=29\n", 1)
    needle = 'if ! _rb_pid_alive "$_hp"; then\n'
    assert needle in txt, f"pid_alive needle missing in {src}"
    if arm == "v_slow" and role == "v":
        stagger = "sleep 0.08\n"
    elif arm == "rb_slow" and role == "rb":
        stagger = "sleep 0.08\n"
    else:
        stagger = ""
    hook = (
        f'_bi="{bdir}/b_{role}"; : >"$_bi"; '
        f'_bw=0; while [ "$_bw" -lt 40 ] && [ "$(ls "{bdir}/b_"* 2>/dev/null | wc -l)" -lt 2 ]; do '
        f'_bw=$((_bw + 1)); sleep 0.02; done\n'
        + stagger
        + needle
    )
    txt = txt.replace(needle, hook, 1)
    open(dst, "w", encoding="utf-8").write(txt)
PYEOF
		chmod 755 "$_rrb"
		REMOTE_ROOT="$_rd" /bin/sh "$_rrb" --deadman >"$TMP/out10k_rrb_${_rr}" 2>&1 &
		_p_rrb=$!
		/bin/sh "$_rv" >"$TMP/out10k_rv_${_rr}" 2>&1 &
		_p_rv=$!
		_rc_rrb=0
		_rc_rv=0
		wait "$_p_rrb" || _rc_rrb=$?
		wait "$_p_rv" || _rc_rv=$?
		RROOT="$_rd"
		if [ -e "$_rbk/COMMITTED" ] && [ -e "$_rbk/ROLLED_BACK" ]; then
			_race_ok=0
		elif [ -e "$_rbk/COMMITTED" ]; then
			_seen_com=1
			if [ "$_rc_rv" -ne 0 ] || [ "$_rc_rrb" -ne 0 ] || ! matches_repo_core "$V1_REPO"; then
				_race_ok=0
			fi
		elif [ -e "$_rbk/ROLLED_BACK" ]; then
			_seen_rb=1
			[ "$_rc_rrb" -eq 0 ] && [ "$_rc_rv" -ne 0 ] || _race_ok=0
			[ "$(cat "$_rd/etc/surflare/bundle-version" 2>/dev/null || true)" = "v0-release" ] || _race_ok=0
			[ "$(sha256sum "$_rd/etc/init.d/surflare-watchdog" | cut -d' ' -f1)" = "$(sha256sum "$_rbk/prev/etc/init.d/surflare-watchdog" | cut -d' ' -f1)" ] || _race_ok=0
			for _spec10k in "${CORE_DESTS[@]}"; do
				IFS=: read -r _d10k _s10k _m10k <<<"$_spec10k"
				[ "$_d10k" = "/etc/init.d/surflare-watchdog" ] && continue
				if [ ! -f "${_rd}${_d10k}" ] ||
					[ "$(sha256sum "${_rd}${_d10k}" | cut -d' ' -f1)" != "$(sha256sum "${V0_REPO}/${_s10k}" | cut -d' ' -f1)" ] ||
					[ "$(stat -L -c '%a' "${_rd}${_d10k}")" != "$_m10k" ]; then
					_race_ok=0
				fi
			done
		else
			_race_ok=0
		fi
		RROOT="$_orig_10k_rroot"
		if ls -d "$_rbk"/.rb.lock* >/dev/null 2>&1; then
			_race_ok=0
		fi
	done
	[ "$_seen_com" -eq 1 ] && [ "$_seen_rb" -eq 1 ] || _race_ok=0
	# Subcheck A: missing and non-numeric .rb.lock/pid reclaim without active holder.
	_emp_ok=1
	for _ekind in empty nonnum; do
		_erd="$TMP/emp_${_ekind}"
		_erv="$TMP/emp_v_${_ekind}.sh"
		mkdir -p "$_erd"
		cp -rp "$_race_gold/." "$_erd/"
		refresh_clone_pid "$_erd"
		_ebk="${_erd}${_v_rel_bak}"
		_erb="${_ebk}/rollback_emp.sh"
		rm -f "$_ebk/COMMITTED" "$_ebk/ROLLED_BACK"
		rm -rf "$_ebk/.rb.lock"*
		mkdir -p "$_ebk/.rb.lock"
		[ "$_ekind" = "nonnum" ] && printf 'corrupt-pid\n' >"$_ebk/.rb.lock/pid"
		python3 - "$CAP_V2" "$_ebk/rollback.sh" "$_erv" "$_erb" "$RROOT" "$_erd" <<'PYEOF'
import sys
cap_v, rb_src, out_v, out_rb, old_r, new_r = sys.argv[1:]
for src, dst in ((cap_v, out_v), (rb_src, out_rb)):
    txt = open(src, encoding="utf-8").read().replace(old_r, new_r)
    assert "_vi=0\n" in txt, f"_vi=0 missing in {src}"
    open(dst, "w", encoding="utf-8").write(txt.replace("_vi=0\n", "_vi=29\n", 1))
PYEOF
		chmod 755 "$_erb"
		if [ "$_ekind" = "empty" ]; then
			if ! /bin/sh "$_erv" >"$TMP/out10k_emp_v" 2>&1 ||
				[ ! -e "$_ebk/COMMITTED" ] ||
				ls -d "$_ebk"/.rb.lock* >/dev/null 2>&1; then
				_emp_ok=0
			fi
		else
			if ! REMOTE_ROOT="$_erd" /bin/sh "$_erb" --no-restart >"$TMP/out10k_emp_rb" 2>&1 ||
				[ ! -e "$_ebk/ROLLED_BACK" ] ||
				ls -d "$_ebk"/.rb.lock* >/dev/null 2>&1; then
				_emp_ok=0
			fi
		fi
	done
	# Subcheck B: 1s grace deferral preserves lock when active holder writes live PID.
	_gr_ok=1
	_grd="$TMP/grace_run"
	_grv="$TMP/grace_v.sh"
	mkdir -p "$_grd"
	cp -rp "$_race_gold/." "$_grd/"
	refresh_clone_pid "$_grd"
	_gbk="${_grd}${_v_rel_bak}"
	rm -f "$_gbk/COMMITTED" "$_gbk/ROLLED_BACK"
	rm -rf "$_gbk/.rb.lock"*
	mkdir -p "$_gbk/.rb.lock"
	python3 - "$CAP_V2" "$_grv" "$RROOT" "$_grd" <<'PYEOF'
import sys
cap_v, out_v, old_r, new_r = sys.argv[1:]
txt = open(cap_v, encoding="utf-8").read().replace(old_r, new_r)
assert "_vi=0\n" in txt, "_vi=0 missing"
open(out_v, "w", encoding="utf-8").write(txt.replace("_vi=0\n", "_vi=29\n", 1))
PYEOF
	sleep 10 >/dev/null 2>&1 &
	_gr_live=$!
	/bin/sh "$_grv" >"$TMP/out10k_gr" 2>&1 &
	_gr_vp=$!
	_gr_seen_rec=0
	for _gw in $(seq 1 80); do
		if [ -d "$_gbk/.rb.lock/reclaim" ]; then
			_gr_seen_rec=1
			break
		fi
		sleep 0.05
	done
	printf '%s\n' "$_gr_live" >"$_gbk/.rb.lock/pid"
	sleep 1.2
	if [ "$_gr_seen_rec" -ne 1 ] ||
		[ ! -d "$_gbk/.rb.lock" ] ||
		[ "$(cat "$_gbk/.rb.lock/pid" 2>/dev/null || true)" != "$_gr_live" ]; then
		_gr_ok=0
	fi
	: >"$_gbk/ROLLED_BACK"
	_gr_rc=0
	wait "$_gr_vp" || _gr_rc=$?
	kill "$_gr_live" 2>/dev/null || true
	wait "$_gr_live" 2>/dev/null || true
	if [ "$_gr_rc" -eq 0 ] ||
		[ -e "$_gbk/COMMITTED" ] ||
		! grep -q 'deadman already rolled back' "$TMP/out10k_gr"; then
		_gr_ok=0
	fi
	[ "$_emp_ok" -eq 1 ] && [ "$_gr_ok" -eq 1 ] || _race_ok=0
fi
if [ "$_unc_ok" -eq 1 ] && [ "$_race_ok" -eq 1 ]; then
	ok "uncontended post-acquire ROLLED_BACK guard and concurrent stale .rb.lock race pass"
else
	bad "uncontended ROLLED_BACK or concurrent stale lock race failed (unc=$_unc_ok a_rc=${_unc_a_rc:-?} v_rc=${_unc_v_rc:-?} race=$_race_ok emp=${_emp_ok:-?} gr=${_gr_ok:-?})"
fi

# Test 10l: post-reclaim wait-window (_vi=0) and retry-budget (_stale_retry=0) reset on both stale branches
_rst_ok=1
for _mode in vi retry; do
	for _arm in dead emp; do
		if [ ! -d "${_race_gold:-}" ] || [ ! -s "${CAP_V2:-}" ]; then
			_rst_ok=0
			break 2
		fi
		_rd="$TMP/rst_${_mode}_${_arm}"
		_rv="$TMP/rst_${_mode}_${_arm}_v.sh"
		_rflag="$TMP/rst_${_mode}_${_arm}.trig"
		_rpidf="$TMP/rst_${_mode}_${_arm}.tpid"
		mkdir -p "$_rd"
		cp -rp "$_race_gold/." "$_rd/"
		refresh_clone_pid "$_rd"
		_rbk="${_rd}${_v_rel_bak}"
		rm -f "$_rbk/COMMITTED" "$_rbk/ROLLED_BACK"
		rm -rf "$_rbk/.rb.lock"*
		mkdir -p "$_rbk/.rb.lock"
		[ "$_arm" = "dead" ] && printf '999999\n' >"$_rbk/.rb.lock/pid"
		_rlive=""
		sleep 10 >/dev/null 2>&1 &
		_rlive=$!
		if ! python3 - "$CAP_V2" "$_rv" "$RROOT" "$_rd" "$_mode" "$_arm" "$_rflag" "$_rpidf" "${_rlive:-0}" <<'PYEOF'; then
import sys

cap_v, out_v, old_r, new_r, mode, arm, flag, pidf, live_pid = sys.argv[1:]
txt = open(cap_v, encoding="utf-8").read().replace(old_r, new_r)
assert "_vi=0\n" in txt, "_vi=0 missing"
txt = txt.replace("_vi=0\n", "_vi=29\n", 1)
if mode == "retry":
    assert "_stale_retry=0\n" in txt, "_stale_retry=0 missing"
    txt = txt.replace("_stale_retry=0\n", "_stale_retry=3\n", 1)
    loop_tail = "    _vi=$((_vi + 1))\n    sleep 1\n"
    assert txt.count(loop_tail) == 1, f"loop_tail count={txt.count(loop_tail)}"
    txt = txt.replace(loop_tail, "    _vi=$((_vi + 1))\n", 1)
if arm == "emp":
    anchor = (
        "                        ''|*[!0-9]*)\n"
        '                            if mv "$LOCK_DIR" "${LOCK_DIR}.stale.$$" 2>/dev/null; then\n'
        "                                _v_reclaim=0\n"
        '                                rm -rf "${LOCK_DIR}.stale.$$" 2>/dev/null || true\n'
    )
    ind = "                                "
else:
    anchor = (
        '                        if [ "$_cur_hp" = "$_hp" ] && ! _rb_pid_alive "$_cur_hp"; then\n'
        '                            if mv "$LOCK_DIR" "${LOCK_DIR}.stale.$$" 2>/dev/null; then\n'
        "                                _v_reclaim=0\n"
        '                                rm -rf "${LOCK_DIR}.stale.$$" 2>/dev/null || true\n'
    )
    ind = "                                "
assert txt.count(anchor) == 1, f"anchor mismatch for {mode}/{arm}: count={txt.count(anchor)}"
if mode == "vi":
    setup_lines = (
        f'{ind}    mkdir "$LOCK_DIR" 2>/dev/null || true\n'
        f'{ind}    printf "%s\\n" "{live_pid}" >"${{LOCK_DIR}}/pid"\n'
        f'{ind}    ( sleep 1.2; rm -rf "$LOCK_DIR" ) >/dev/null 2>&1 &\n'
    )
else:
    pid_line = (
        f'{ind}    printf "999999\\n" >"${{LOCK_DIR}}/pid"\n'
        if arm == "dead"
        else ""
    )
    setup_lines = (
        f'{ind}    mkdir "$LOCK_DIR" 2>/dev/null || true\n'
        f'{ind}    mkdir "${{LOCK_DIR}}/reclaim" 2>/dev/null || true\n'
        f'{ind}    printf "%s\\n" "{live_pid}" >"${{LOCK_DIR}}/reclaim/pid"\n'
        f'{pid_line}'
        f'{ind}    ( sleep 0.4; rm -rf "$LOCK_DIR" ) >/dev/null 2>&1 &\n'
    )
hook = (
    f'{ind}if [ ! -e "{flag}" ]; then\n'
    f'{ind}    : >"{flag}"\n'
    f'{setup_lines}'
    f'{ind}    printf "%s\\n" "$!" >"{pidf}"\n'
    f'{ind}fi\n'
)
open(out_v, "w", encoding="utf-8").write(txt.replace(anchor, anchor + hook, 1))
PYEOF
			if [ -n "$_rlive" ]; then
				kill "$_rlive" 2>/dev/null || true
				wait "$_rlive" 2>/dev/null || true
			fi
			_rst_ok=0
			continue
		fi
		_rrc=0
		/bin/sh "$_rv" >"$TMP/out10l_${_mode}_${_arm}" 2>&1 || _rrc=$?
		if [ -n "$_rlive" ]; then
			kill "$_rlive" 2>/dev/null || true
			wait "$_rlive" 2>/dev/null || true
		fi
		if [ -f "$_rpidf" ]; then
			_rtpid=$(cat "$_rpidf" 2>/dev/null || true)
			if [ -n "$_rtpid" ]; then
				for _pw in $(seq 1 40); do
					kill -0 "$_rtpid" 2>/dev/null || break
					sleep 0.05
				done
			fi
		fi
		if [ "$_rrc" -ne 0 ] ||
			[ ! -e "$_rflag" ] ||
			[ ! -e "$_rbk/COMMITTED" ] ||
			[ -d "$_rbk/.rb.lock" ] ||
			ls -d "$_rbk/.rb.lock.stale."* >/dev/null 2>&1; then
			_rst_ok=0
		fi
	done
done
if [ "$_rst_ok" -eq 1 ]; then
	ok "post-reclaim wait-window and retry-budget reset handle newly arriving holders on both stale branches"
else
	bad "post-reclaim wait-window reset failed on newly arriving live holder (rst=$_rst_ok)"
fi

# Test 10m: interrupted or orphaned .rb.lock/reclaim must not wedge deadman rollback
_rclean_ok=1
if [ ! -d "${_race_gold:-}" ] || [ ! -s "${CAP_V2:-}" ]; then
	_rclean_ok=0
else
	# 10m-A: HUP/TERM during 1s empty-PID reclaim cleans ${LOCK_DIR}/reclaim via trap
	# so subsequent rollback.sh completes normally.
	_m_shells=(/bin/sh)
	command -v busybox >/dev/null 2>&1 && _m_shells+=(busybox)
	for _msh in "${_m_shells[@]}"; do
		for _msig in HUP TERM; do
			_mrd="$TMP/rclean_sig_${_msh##*/}_${_msig}"
			_mrv="$TMP/rclean_sig_${_msh##*/}_${_msig}_v.sh"
			mkdir -p "$_mrd"
			cp -rp "$_race_gold/." "$_mrd/"
			_mrbk="${_mrd}${_v_rel_bak}"
			_mrb="${_mrbk}/rollback_sig.sh"
			rm -f "$_mrbk/COMMITTED" "$_mrbk/ROLLED_BACK"
			rm -rf "$_mrbk/.rb.lock"*
			mkdir -p "$_mrbk/.rb.lock"
			if ! python3 - "$CAP_V2" "$_mrbk/rollback.sh" "$_mrv" "$_mrb" "$RROOT" "$_mrd" "$_msig" <<'PYEOF'; then
import sys

cap_v, rb_src, out_v, out_rb, old_r, new_r, sig = sys.argv[1:]
vtxt = open(cap_v, encoding="utf-8").read().replace(old_r, new_r)
assert "_vi=0\n" in vtxt
vtxt = vtxt.replace("_vi=0\n", "_vi=29\n", 1)
needle = (
    '                if mkdir "${LOCK_DIR}/reclaim" 2>/dev/null; then\n'
    "                    _v_reclaim=1\n"
    '                    printf \'%s\\n\' "$$" > "${LOCK_DIR}/reclaim/pid" 2>/dev/null || true\n'
    "                    sleep 1\n"
)
assert vtxt.count(needle) == 1, f"needle count={vtxt.count(needle)}"
vtxt = vtxt.replace(needle, needle.replace("                    sleep 1\n", f"                    kill -{sig} $$\n                    sleep 1\n"), 1)
open(out_v, "w", encoding="utf-8").write(vtxt)
rbtxt = open(rb_src, encoding="utf-8").read().replace(old_r, new_r)
assert "_vi=0\n" in rbtxt
open(out_rb, "w", encoding="utf-8").write(rbtxt.replace("_vi=0\n", "_vi=29\n", 1))
PYEOF
				_rclean_ok=0
				continue
			fi
			chmod 755 "$_mrb"
			_mwant=129
			[ "$_msig" = "TERM" ] && _mwant=143
			_mvc=0
			if [ "$_msh" = "busybox" ]; then
				python3 -c 'import signal, subprocess, sys; [signal.signal(s, signal.SIG_DFL) for s in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM)]; sys.exit(subprocess.call(sys.argv[1:]))' busybox ash "$_mrv" >"$TMP/out10m_${_msh##*/}_${_msig}_v" 2>&1 || _mvc=$?
			else
				python3 -c 'import signal, subprocess, sys; [signal.signal(s, signal.SIG_DFL) for s in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM)]; sys.exit(subprocess.call(sys.argv[1:]))' "$_msh" "$_mrv" >"$TMP/out10m_${_msh##*/}_${_msig}_v" 2>&1 || _mvc=$?
			fi
			if [ "$_mvc" -ne "$_mwant" ] ||
				[ -d "$_mrbk/.rb.lock/reclaim" ] ||
				[ -e "$_mrbk/COMMITTED" ]; then
				_rclean_ok=0
			fi
			_mrbc=0
			REMOTE_ROOT="$_mrd" /bin/sh "$_mrb" --no-restart >"$TMP/out10m_${_msh##*/}_${_msig}_rb" 2>&1 || _mrbc=$?
			if [ "$_mrbc" -ne 0 ] ||
				[ ! -e "$_mrbk/ROLLED_BACK" ] ||
				[ -d "$_mrbk/.rb.lock" ] ||
				ls -d "$_mrbk"/.rb.lock* >/dev/null 2>&1; then
				_rclean_ok=0
			fi
		done
	done

	# 10m-B: orphaned .rb.lock/reclaim (dead reclaim PID or missing reclaim/pid,
	# e.g. after SIGKILL) is taken over atomically so rollback still succeeds.
	for _okind in dead empty; do
		_ord="$TMP/rclean_orphan_${_okind}"
		mkdir -p "$_ord"
		cp -rp "$_race_gold/." "$_ord/"
		_orbk="${_ord}${_v_rel_bak}"
		_orb="${_orbk}/rollback_orphan.sh"
		rm -f "$_orbk/COMMITTED" "$_orbk/ROLLED_BACK"
		rm -rf "$_orbk/.rb.lock"*
		mkdir -p "$_orbk/.rb.lock/reclaim"
		[ "$_okind" = "dead" ] && printf '999999\n' >"$_orbk/.rb.lock/reclaim/pid"
		python3 - "$_orbk/rollback.sh" "$_orb" "$RROOT" "$_ord" <<'PYEOF'
import sys
rb_src, out_rb, old_r, new_r = sys.argv[1:]
txt = open(rb_src, encoding="utf-8").read().replace(old_r, new_r)
assert "_vi=0\n" in txt
open(out_rb, "w", encoding="utf-8").write(txt.replace("_vi=0\n", "_vi=29\n", 1))
PYEOF
		chmod 755 "$_orb"
		_orc=0
		REMOTE_ROOT="$_ord" /bin/sh "$_orb" --no-restart >"$TMP/out10m_orphan_${_okind}" 2>&1 || _orc=$?
		if [ "$_orc" -ne 0 ] ||
			[ ! -e "$_orbk/ROLLED_BACK" ] ||
			ls -d "$_orbk"/.rb.lock* >/dev/null 2>&1; then
			_rclean_ok=0
		fi
	done

	# 10m-C: live PID holding .rb.lock/reclaim/pid must NOT be stolen.
	_lrd="$TMP/rclean_live_reclaim"
	mkdir -p "$_lrd"
	cp -rp "$_race_gold/." "$_lrd/"
	_lrbk="${_lrd}${_v_rel_bak}"
	_lrb="${_lrbk}/rollback_live.sh"
	rm -f "$_lrbk/COMMITTED" "$_lrbk/ROLLED_BACK"
	rm -rf "$_lrbk/.rb.lock"*
	mkdir -p "$_lrbk/.rb.lock/reclaim"
	sleep 10 >/dev/null 2>&1 &
	_lpid=$!
	printf '%s\n' "$_lpid" >"$_lrbk/.rb.lock/reclaim/pid"
	python3 - "$_lrbk/rollback.sh" "$_lrb" "$RROOT" "$_lrd" <<'PYEOF'
import sys
rb_src, out_rb, old_r, new_r = sys.argv[1:]
txt = open(rb_src, encoding="utf-8").read().replace(old_r, new_r)
loop_tail = "    _vi=$((_vi + 1))\n    sleep 1\n"
assert "_vi=0\n" in txt and "_stale_retry=0\n" in txt and txt.count(loop_tail) == 1
txt = (
    txt.replace("_vi=0\n", "_vi=29\n", 1)
    .replace("_stale_retry=0\n", "_stale_retry=2\n", 1)
    .replace(loop_tail, "    _vi=$((_vi + 1))\n", 1)
)
open(out_rb, "w", encoding="utf-8").write(txt)
PYEOF
	chmod 755 "$_lrb"
	_lrc=0
	REMOTE_ROOT="$_lrd" /bin/sh "$_lrb" --no-restart >"$TMP/out10m_live" 2>&1 || _lrc=$?
	kill "$_lpid" 2>/dev/null || true
	wait "$_lpid" 2>/dev/null || true
	if [ "$_lrc" -eq 0 ] ||
		[ -e "$_lrbk/ROLLED_BACK" ] ||
		[ ! -d "$_lrbk/.rb.lock/reclaim" ]; then
		_rclean_ok=0
	fi

	# 10m-D: HUP/TERM during _rb_reclaim_retry() takeover cleans .rb.lock/reclaim/takeover
	# via _v_takeover=1 trap so subsequent rollback still succeeds.
	for _tsh in "${_m_shells[@]}"; do
		for _tsig in HUP TERM; do
			_trd="$TMP/rclean_to_${_tsh##*/}_${_tsig}"
			_trv="$TMP/rclean_to_${_tsh##*/}_${_tsig}_v.sh"
			mkdir -p "$_trd"
			cp -rp "$_race_gold/." "$_trd/"
			_trbk="${_trd}${_v_rel_bak}"
			_trb="${_trbk}/rollback_to.sh"
			rm -f "$_trbk/COMMITTED" "$_trbk/ROLLED_BACK"
			rm -rf "$_trbk/.rb.lock"*
			mkdir -p "$_trbk/.rb.lock/reclaim"
			if ! python3 - "$CAP_V2" "$_trbk/rollback.sh" "$_trv" "$_trb" "$RROOT" "$_trd" "$_tsig" <<'PYEOF'; then
import sys

cap_v, rb_src, out_v, out_rb, old_r, new_r, sig = sys.argv[1:]
vtxt = open(cap_v, encoding="utf-8").read().replace(old_r, new_r)
assert "_vi=0\n" in vtxt
vtxt = vtxt.replace("_vi=0\n", "_vi=29\n", 1)
needle = (
    '            if mkdir "${LOCK_DIR}/reclaim/takeover" 2>/dev/null; then\n'
    "                _v_takeover=1\n"
    "                sleep 1\n"
)
assert vtxt.count(needle) == 1, f"takeover needle count={vtxt.count(needle)}"
vtxt = vtxt.replace(needle, needle.replace("                sleep 1\n", f"                kill -{sig} $$\n                sleep 1\n"), 1)
open(out_v, "w", encoding="utf-8").write(vtxt)
rbtxt = open(rb_src, encoding="utf-8").read().replace(old_r, new_r)
assert "_vi=0\n" in rbtxt
open(out_rb, "w", encoding="utf-8").write(rbtxt.replace("_vi=0\n", "_vi=29\n", 1))
PYEOF
				_rclean_ok=0
				continue
			fi
			chmod 755 "$_trb"
			_twant=129
			[ "$_tsig" = "TERM" ] && _twant=143
			_tvc=0
			if [ "$_tsh" = "busybox" ]; then
				python3 -c 'import signal, subprocess, sys; [signal.signal(s, signal.SIG_DFL) for s in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM)]; sys.exit(subprocess.call(sys.argv[1:]))' busybox ash "$_trv" >"$TMP/out10m_to_${_tsh##*/}_${_tsig}_v" 2>&1 || _tvc=$?
			else
				python3 -c 'import signal, subprocess, sys; [signal.signal(s, signal.SIG_DFL) for s in (signal.SIGHUP, signal.SIGINT, signal.SIGTERM)]; sys.exit(subprocess.call(sys.argv[1:]))' "$_tsh" "$_trv" >"$TMP/out10m_to_${_tsh##*/}_${_tsig}_v" 2>&1 || _tvc=$?
			fi
			if [ "$_tvc" -ne "$_twant" ] ||
				[ -d "$_trbk/.rb.lock/reclaim/takeover" ] ||
				[ ! -d "$_trbk/.rb.lock/reclaim" ] ||
				[ -e "$_trbk/COMMITTED" ]; then
				_rclean_ok=0
			fi
			_trbc=0
			REMOTE_ROOT="$_trd" /bin/sh "$_trb" --no-restart >"$TMP/out10m_to_${_tsh##*/}_${_tsig}_rb" 2>&1 || _trbc=$?
			if [ "$_trbc" -ne 0 ] ||
				[ ! -e "$_trbk/ROLLED_BACK" ] ||
				ls -d "$_trbk"/.rb.lock* >/dev/null 2>&1; then
				_rclean_ok=0
			fi
		done
	done

	# 10m-E: 1s takeover grace deferral preserves .rb.lock/reclaim when active reclaimer writes reclaim/pid.
	_grd2="$TMP/rclean_to_grace"
	_grv2="$TMP/rclean_to_grace_v.sh"
	mkdir -p "$_grd2"
	cp -rp "$_race_gold/." "$_grd2/"
	_grbk2="${_grd2}${_v_rel_bak}"
	rm -f "$_grbk2/COMMITTED" "$_grbk2/ROLLED_BACK"
	rm -rf "$_grbk2/.rb.lock"*
	mkdir -p "$_grbk2/.rb.lock/reclaim"
	python3 - "$CAP_V2" "$_grv2" "$RROOT" "$_grd2" <<'PYEOF'
import sys
cap_v, out_v, old_r, new_r = sys.argv[1:]
txt = open(cap_v, encoding="utf-8").read().replace(old_r, new_r)
assert "_vi=0\n" in txt
open(out_v, "w", encoding="utf-8").write(txt.replace("_vi=0\n", "_vi=29\n", 1))
PYEOF
	sleep 10 >/dev/null 2>&1 &
	_glpid2=$!
	/bin/sh "$_grv2" >"$TMP/out10m_to_grace" 2>&1 &
	_gvp2=$!
	_g_seen_to=0
	for _gw2 in $(seq 1 80); do
		if [ -d "$_grbk2/.rb.lock/reclaim/takeover" ]; then
			_g_seen_to=1
			break
		fi
		sleep 0.05
	done
	printf '%s\n' "$_glpid2" >"$_grbk2/.rb.lock/reclaim/pid"
	sleep 1.2
	if [ "$_g_seen_to" -ne 1 ] ||
		[ ! -d "$_grbk2/.rb.lock/reclaim" ] ||
		[ "$(cat "$_grbk2/.rb.lock/reclaim/pid" 2>/dev/null || true)" != "$_glpid2" ]; then
		_rclean_ok=0
	fi
	: >"$_grbk2/ROLLED_BACK"
	_g_rc2=0
	wait "$_gvp2" || _g_rc2=$?
	kill "$_glpid2" 2>/dev/null || true
	wait "$_glpid2" 2>/dev/null || true
	if [ "$_g_rc2" -eq 0 ] ||
		[ -e "$_grbk2/COMMITTED" ] ||
		! grep -q 'deadman already rolled back' "$TMP/out10m_to_grace"; then
		_rclean_ok=0
	fi
fi
if [ "$_rclean_ok" -eq 1 ]; then
	ok "interrupted or orphaned .rb.lock/reclaim recovers safely while live reclaimer stays protected"
else
	bad "orphan .rb.lock/reclaim cleanup or protection failed (rclean=$_rclean_ok)"
fi

# 10n. Atomic visibility (never mixed pair), unpinned --no-restart refusal, and live consumer pinning
_n_obs_bin="$TMP/obs_bin"
_n_obs_log="$TMP/obs_mv.log"
mkdir -p "$_n_obs_bin"
_real_mv="$(command -v mv)"
_v0_wd_sha=$(sha256sum "$V0_REPO/surflare_watchdog.sh" | cut -d' ' -f1)
_v0_ze_sha=$(sha256sum "$V0_REPO/router/zoro-exit" | cut -d' ' -f1)
_v1_wd_sha=$(sha256sum "$V1_REPO/surflare_watchdog.sh" | cut -d' ' -f1)
_v1_ze_sha=$(sha256sum "$V1_REPO/router/zoro-exit" | cut -d' ' -f1)
cat >"$_n_obs_bin/mv" <<EOF
#!/bin/sh
${_real_mv} "\$@"
_obs_rc=\$?
[ "\$_obs_rc" -eq 0 ] || exit \$_obs_rc
_last=""
for _arg in "\$@"; do
	_last="\$_arg"
done
case "\$_last" in
	*/usr/local/sbin/surflare_watchdog.sh|*/usr/bin/zoro-exit|*/etc/surflare/current)
		_box=""
		case "\$_last" in
			*/usr/local/sbin/surflare_watchdog.sh) _box="\${_last%/usr/local/sbin/surflare_watchdog.sh}" ;;
			*/usr/bin/zoro-exit) _box="\${_last%/usr/bin/zoro-exit}" ;;
			*/etc/surflare/current) _box="\${_last%/etc/surflare/current}" ;;
		esac
		[ -n "\$_box" ] || exit 0
		printf '%s %s %s\n' "\$_last" "\$(sha256sum "\${_box}/usr/local/sbin/surflare_watchdog.sh" | cut -d' ' -f1)" "\$(sha256sum "\${_box}/usr/bin/zoro-exit" | cut -d' ' -f1)" >> "${_n_obs_log}"
		;;
esac
EOF
chmod 755 "$_n_obs_bin/mv"
seed_v0_box
: >"$_n_obs_log"
_atomic_ok=1
if ! PATH="$_n_obs_bin:$PATH" DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" \
	bash "$DEPLOY" --no-restart >"$TMP/out10n_inst" 2>&1; then
	_atomic_ok=0
fi
_rel10n="$(cat "$RROOT/etc/surflare/bundle-version" 2>/dev/null || true)"
if [ "$(wc -l <"$_n_obs_log")" -ne 3 ] || ! grep -q "${RROOT}/etc/surflare/current " "$_n_obs_log"; then
	_atomic_ok=0
fi
while IFS=' ' read -r _p _ws _zs; do
	[ -n "$_p" ] || continue
	if [ "$_ws" = "$_v0_wd_sha" ] && [ "$_zs" = "$_v0_ze_sha" ]; then
		:
	elif [ "$_ws" = "$_v1_wd_sha" ] && [ "$_zs" = "$_v1_ze_sha" ]; then
		:
	else
		_atomic_ok=0
	fi
done <"$_n_obs_log"
matches_repo_core "$V1_REPO" || _atomic_ok=0
: >"$_n_obs_log"
if ! PATH="$_n_obs_bin:$PATH" REMOTE_ROOT="$RROOT" /bin/sh "$RROOT/etc/surflare/rollback-${_rel10n}/rollback.sh" --no-restart >"$TMP/out10n_rb" 2>&1; then
	_atomic_ok=0
fi
if [ "$(wc -l <"$_n_obs_log")" -lt 2 ]; then
	_atomic_ok=0
fi
while IFS=' ' read -r _p _ws _zs; do
	[ -n "$_p" ] || continue
	if [ "$_ws" = "$_v0_wd_sha" ] && [ "$_zs" = "$_v0_ze_sha" ]; then
		:
	else
		_atomic_ok=0
	fi
done <"$_n_obs_log"
matches_repo_core "$V0_REPO" || _atomic_ok=0

# Unpinned regular-file box with live watchdog: --no-restart refuses before mutation,
# restart stops old first, atomic observer checks first-time upgrade, and rollback restores regular files.
_unpin_box="$TMP/unpin_box"
mkdir -p "$_unpin_box/run" "$_unpin_box/tmp" "$_unpin_box/etc/surflare"
while IFS=: read -r raw_src dest mode; do
	[ -n "${raw_src:-}" ] || continue
	case "$raw_src" in \#*) continue ;; esac
	src="${raw_src//@MODE@/rule}"
	mkdir -p "$_unpin_box$(dirname "$dest")"
	cp -p "$V0_REPO/$src" "$_unpin_box$dest"
	chmod "$mode" "$_unpin_box$dest"
done <"$V0_REPO/scripts/installed-files.list"
sleep 600 >/dev/null 2>&1 &
_unpin_pid=$!
printf '%s\n' "$_unpin_pid" >"$_unpin_box/run/surflare_watchdog.pid"
printf '%s\n' "$_unpin_pid" >>"$TMP/all_daemons.pids"
_unpin_before_sha=$(sha256sum "$_unpin_box/usr/local/sbin/surflare_watchdog.sh" | cut -d' ' -f1)
_unpin_ok=1
if REMOTE_ROOT="$_unpin_box" DEPLOY_REPO="$V1_REPO" bash "$DEPLOY" --no-restart >"$TMP/out10n_unpin" 2>&1; then
	_unpin_ok=0
fi
if ! grep -q 'live unpinned watchdog running' "$TMP/out10n_unpin" ||
	! kill -0 "$_unpin_pid" 2>/dev/null ||
	[ "$(sha256sum "$_unpin_box/usr/local/sbin/surflare_watchdog.sh" | cut -d' ' -f1)" != "$_unpin_before_sha" ]; then
	_unpin_ok=0
fi
: >"$_n_obs_log"
if ! printf 'y\n' | PATH="$_n_obs_bin:$PATH" REMOTE_ROOT="$_unpin_box" DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" \
	bash "$DEPLOY" >"$TMP/out10n_unpin_rst" 2>&1; then
	_unpin_ok=0
fi
if (kill -0 "$_unpin_pid" 2>/dev/null && ! grep -q '^State:[[:space:]]*Z' "/proc/$_unpin_pid/status" 2>/dev/null) ||
	[ ! -L "$_unpin_box/usr/local/sbin/surflare_watchdog.sh" ] ||
	[ ! -f "$_unpin_box/run/surflare_watchdog.bundle_pin" ] ||
	[ "$(wc -l <"$_n_obs_log")" -lt 3 ]; then
	_unpin_ok=0
fi
while IFS=' ' read -r _p _ws _zs; do
	[ -n "$_p" ] || continue
	if [ "$_ws" = "$_v0_wd_sha" ] && [ "$_zs" = "$_v0_ze_sha" ]; then
		:
	elif [ "$_ws" = "$_v1_wd_sha" ] && [ "$_zs" = "$_v1_ze_sha" ]; then
		:
	else
		_unpin_ok=0
	fi
done <"$_n_obs_log"
_unpin_rel="$(cat "$_unpin_box/etc/surflare/bundle-version" 2>/dev/null || true)"
: >"$_n_obs_log"
if ! PATH="$_n_obs_bin:$PATH" REMOTE_ROOT="$_unpin_box" /bin/sh "$_unpin_box/etc/surflare/rollback-${_unpin_rel}/rollback.sh" >"$TMP/out10n_unpin_rb" 2>&1 ||
	[ -e "$_unpin_box/etc/surflare/current" ] || [ -L "$_unpin_box/etc/surflare/current" ] ||
	[ -L "$_unpin_box/usr/local/sbin/surflare_watchdog.sh" ] || [ -L "$_unpin_box/usr/bin/zoro-exit" ] ||
	[ "$(sha256sum "$_unpin_box/usr/local/sbin/surflare_watchdog.sh" | cut -d' ' -f1)" != "$_v0_wd_sha" ] ||
	[ "$(sha256sum "$_unpin_box/usr/bin/zoro-exit" | cut -d' ' -f1)" != "$_v0_ze_sha" ] ||
	[ "$(wc -l <"$_n_obs_log")" -lt 2 ]; then
	_unpin_ok=0
fi
while IFS=' ' read -r _p _ws _zs; do
	[ -n "$_p" ] || continue
	if [ "$_ws" = "$_v0_wd_sha" ] && [ "$_zs" = "$_v0_ze_sha" ]; then
		:
	else
		_unpin_ok=0
	fi
done <"$_n_obs_log"
_unpin_after_pid=$(cat "$_unpin_box/run/surflare_watchdog.pid" 2>/dev/null || true)
if [ -n "$_unpin_after_pid" ]; then
	kill "$_unpin_after_pid" 2>/dev/null || true
	printf '%s\n' "$_unpin_after_pid" >>"$TMP/all_daemons.pids"
fi

# Real consumer self-pinning across live --no-restart r0 -> r1 flip.
_pin_box="$TMP/pin_box"
_pin_r0="$TMP/pin_r0"
_pin_r1="$TMP/pin_r1"
mkdir -p "$_pin_box/run" "$_pin_box/tmp" "$_pin_box/etc/surflare" "$_pin_box/usr/local/sbin"
printf '#!/usr/bin/env bash\n%s\n%s\n' "$(grep -m1 '^NODE=' surflare_watchdog.sh)" "$(grep -m1 '^TRANSIT=' surflare_watchdog.sh | sed 's/[[:space:]]*#.*$//')" >"$_pin_box/usr/local/sbin/surflare_watchdog.sh"
chmod 755 "$_pin_box/usr/local/sbin/surflare_watchdog.sh"
cp -rp "$V0_REPO/." "$_pin_r0/"
sed '/^RESTART_MARKER=/q' surflare_watchdog.sh >"$_pin_r0/surflare_watchdog.sh"
sed -n '/^_killswitch_needs_install()/,/^_install_killswitch()/p' surflare_watchdog.sh | sed '$d' >>"$_pin_r0/surflare_watchdog.sh"
printf "cat >/dev/null <<'NFTEOF'\n" >>"$_pin_r0/surflare_watchdog.sh"
sed -n '/^table inet killswitch {/,/^NFTEOF$/p' surflare_watchdog.sh >>"$_pin_r0/surflare_watchdog.sh"
cat >>"$_pin_r0/surflare_watchdog.sh" <<'EOF'
if [ -z "${FD_PIN_GATE_FILE:-}" ]; then
	mkdir -p "${REMOTE_ROOT}/run"
	echo $$ >"$PIDFILE"
	printf '%s\t%s\t%s\n' "$$" "$BUNDLE_SELF_ID" "$BUNDLE_SELF_ROOT" >"$BUNDLE_PIN_FILE"
fi
while [ ! -f "${REMOTE_ROOT}/run/go_probe" ]; do sleep 0.05; done
_killswitch_armed=1
_ks_rc=0
_killswitch_needs_install || _ks_rc=$?
printf '%s\t%s\t%s\t%s\t%s\n' "$BUNDLE_SELF_ID" "$BUNDLE_SELF_ROOT" "$ZORO_EXIT_BIN" "$SURFLARE_LAN_TPROXY_NFT" "$_ks_rc" >"${WD_PIN_OUT:-${REMOTE_ROOT}/run/wd_pinned_result}"
EOF
python3 - "$_pin_r0/surflare_watchdog.sh" <<'PYEOF'
import sys
p = sys.argv[1]
txt = open(p, encoding="utf-8").read()
needle = 'BUNDLE_SELF_ROOT=""\n'
assert needle in txt, "BUNDLE_SELF_ROOT needle missing in _pin_r0"
gate = (
    'if [ -n "${FD_PIN_GATE_FILE:-}" ]; then\n'
    '\tmkdir -p "${REMOTE_ROOT}/run"\n'
    '\t: >"${FD_PIN_GATE_FILE}"\n'
    '\twhile [ ! -f "${REMOTE_ROOT}/run/go_probe" ]; do sleep 0.05; done\n'
    'fi\n'
    + needle
)
open(p, "w", encoding="utf-8").write(txt.replace(needle, gate, 1))
PYEOF
cp -p router/rule/hotplug-nftables-20-surflare-lan-tproxy "$_pin_r0/router/rule/hotplug-nftables-20-surflare-lan-tproxy"
cp -p router/services/procd/surflare-watchdog "$_pin_r0/router/services/procd/surflare-watchdog"
cat >"$_pin_r0/router/zoro-exit" <<'EOF'
#!/bin/sh
echo "zoro-r0" >> "${ZORO_TRACE_LOG:?}"
exit 0
EOF
printf '# r0-nft-marker\n' >>"$_pin_r0/router/rule/surflare-lan-tproxy.nft"
chmod 755 "$_pin_r0/surflare_watchdog.sh" "$_pin_r0/router/rule/hotplug-nftables-20-surflare-lan-tproxy" \
	"$_pin_r0/router/services/procd/surflare-watchdog" "$_pin_r0/router/zoro-exit"
cp -rp "$_pin_r0/." "$_pin_r1/"
sed -i 's/192\.200\.0\.0\/24/192.200.1.0\/24/' "$_pin_r1/surflare_watchdog.sh"
sed 's/zoro-r0/zoro-r1/' "$_pin_r0/router/zoro-exit" >"$_pin_r1/router/zoro-exit"
sed 's/# r0-nft-marker/# r1-nft-marker/' "$_pin_r0/router/rule/surflare-lan-tproxy.nft" >"$_pin_r1/router/rule/surflare-lan-tproxy.nft"
chmod 755 "$_pin_r1/router/zoro-exit"
_pin_ok=1
if ! REMOTE_ROOT="$_pin_box" DEPLOY_REPO="$_pin_r0" bash "$DEPLOY" --no-restart >"$TMP/out10n_p0" 2>&1 ||
	[ ! -L "$_pin_box/etc/init.d/surflare-watchdog" ]; then
	_pin_ok=0
fi
_r0_id=$(cat "$_pin_box/etc/surflare/bundle-version" 2>/dev/null || true)
_r0_root="${_pin_box}/etc/surflare/releases/${_r0_id}"
printf 'MODE=rule\nSESSION_MODE=retired\n' >"$_pin_box/etc/surflare/mode.conf"
_hp_bin="$TMP/hp_bin"
_nft_trace="$_pin_box/run/nft_trace"
mkdir -p "$_hp_bin"
cat >"$_hp_bin/nft" <<'EOF'
#!/bin/sh
case "$*" in
	"list tables")
		printf 'table inet killswitch\n'
		exit 0
		;;
	"list table inet killswitch")
		cat <<'KSEOF'
table inet killswitch {
	set derp_asia { type ipv4_addr; elements = { 101.132.101.215 } }
	set ts_control { type ipv4_addr; flags interval; elements = { 192.200.0.0/24 } }
	chain forward {
		reject
	}
	chain output {
		reject
	}
}
KSEOF
		exit 0
		;;
esac
if [ "${1:-}" = "-f" ] && [ -f "${2:-}" ]; then
	grep -E '^# r[01]-nft-marker$' "$2" >> "${NFT_TRACE_LOG:?}" || true
fi
exit 0
EOF
chmod 755 "$_hp_bin/nft"
_hp_lock="$_pin_box/run/hp.lock"
_hp_trace="$_pin_box/run/zoro_trace"
_hp_fd_sh_trace="$_pin_box/run/zoro_fd_sh_trace"
_hp_fd_sh_nft="$_pin_box/run/nft_fd_sh_trace"
_hp_sub_sh_trace="$_pin_box/run/zoro_sub_sh_trace"
_hp_sub_sh_nft="$_pin_box/run/nft_sub_sh_trace"
PATH="$_hp_bin:$PATH" REMOTE_ROOT="$_pin_box" BUNDLE_PIN_FILE="$_pin_box/run/surflare_watchdog.bundle_pin" \
	bash "$_pin_box/usr/local/sbin/surflare_watchdog.sh" >"$TMP/out10n_wd_p" 2>&1 &
_wd_pin_pid=$!
PATH="$_hp_bin:$PATH" REMOTE_ROOT="$_pin_box" FD_PIN_GATE_FILE="$_pin_box/run/wd_fd_ready" \
	WD_PIN_OUT="$_pin_box/run/wd_fd_pinned_result" \
	bash "$_pin_box/usr/local/sbin/surflare_watchdog.sh" >"$TMP/out10n_wd_fd" 2>&1 &
_wd_fd_pin_pid=$!
for _ in $(seq 1 40); do
	[ -f "$_pin_box/run/surflare_watchdog.bundle_pin" ] && [ -f "$_pin_box/run/wd_fd_ready" ] && break
	sleep 0.05
done
[ -f "$_pin_box/run/wd_fd_ready" ] || _pin_ok=0
exec 9>"$_hp_lock"
flock 9
PATH="$_hp_bin:$PATH" ACTION=load SURFLARE_MODE_CONF="$_pin_box/etc/surflare/mode.conf" ZORO_LOCK_FILE="$_hp_lock" \
	NFT_TRACE_LOG="$_nft_trace" ZORO_TRACE_LOG="$_hp_trace" /bin/sh "$_pin_box/etc/hotplug.d/nftables/20-surflare-lan-tproxy" >"$TMP/out10n_hp" 2>&1 &
_hp_pid=$!
PATH="$_hp_bin:$PATH" ACTION=load SURFLARE_MODE_CONF="$_pin_box/etc/surflare/mode.conf" ZORO_LOCK_FILE="$_hp_lock" \
	NFT_TRACE_LOG="$_hp_fd_sh_nft" ZORO_TRACE_LOG="$_hp_fd_sh_trace" /bin/sh -c '
		box="$1"; rdy="$2"
		exec 7<"${box}/etc/hotplug.d/nftables/20-surflare-lan-tproxy"
		: >"$rdy"
		while [ ! -f "${box}/run/go_probe" ]; do sleep 0.05; done
		script="${box}/etc/hotplug.d/nftables/20-surflare-lan-tproxy"
		. /dev/fd/7
	' sh "$_pin_box" "$_pin_box/run/hp_fd_sh_ready" >"$TMP/out10n_hp_fd_sh" 2>&1 &
_hp_fd_sh_pid=$!
_hp_sub_fd_run() {
	_hsr_rdy="$1"
	shift
	"$@" -c '
		box="$1"; rdy="$2"
		(
			exec 7<"${box}/etc/hotplug.d/nftables/20-surflare-lan-tproxy"
			: >"$rdy"
			while [ ! -f "${box}/run/go_probe" ]; do sleep 0.05; done
			script="${box}/etc/hotplug.d/nftables/20-surflare-lan-tproxy"
			. /dev/fd/7
		)
		:
	' sh "$_pin_box" "$_hsr_rdy"
}
PATH="$_hp_bin:$PATH" ACTION=load SURFLARE_MODE_CONF="$_pin_box/etc/surflare/mode.conf" ZORO_LOCK_FILE="$_hp_lock" \
	NFT_TRACE_LOG="$_hp_sub_sh_nft" ZORO_TRACE_LOG="$_hp_sub_sh_trace" _hp_sub_fd_run "$_pin_box/run/hp_sub_sh_ready" /bin/sh >"$TMP/out10n_hp_sub_sh" 2>&1 &
_hp_sub_sh_pid=$!
_hp_sub_ash_pid=""
_hp_sub_ash_trace="$_pin_box/run/zoro_sub_ash_trace"
_hp_sub_ash_nft="$_pin_box/run/nft_sub_ash_trace"
if command -v busybox >/dev/null 2>&1; then
	PATH="$_hp_bin:$PATH" ACTION=load SURFLARE_MODE_CONF="$_pin_box/etc/surflare/mode.conf" ZORO_LOCK_FILE="$_hp_lock" \
		NFT_TRACE_LOG="$_hp_sub_ash_nft" ZORO_TRACE_LOG="$_hp_sub_ash_trace" _hp_sub_fd_run "$_pin_box/run/hp_sub_ash_ready" /usr/bin/busybox ash >"$TMP/out10n_hp_sub_ash" 2>&1 &
	_hp_sub_ash_pid=$!
fi
_procd_fd_run() {
	_pfr_rdy="$1"
	_pfr_out="$2"
	shift 2
	"$@" -c '
		box="$1"; rdy="$2"; out="$3"
		exec 7<"${box}/etc/init.d/surflare-watchdog"
		: >"$rdy"
		while [ ! -f "${box}/run/go_probe" ]; do sleep 0.05; done
		SURFLARE_MODE_CONF="${box}/etc/surflare/mode.conf"
		initscript="${box}/etc/init.d/surflare-watchdog"
		procd_open_instance() { :; }
		procd_set_param() {
			[ "$1" = "command" ] && printf "%s\n" "$2" >"$out"
		}
		procd_close_instance() { :; }
		extra_command() { :; }
		. /dev/fd/7
		start_service
	' sh "$_pin_box" "$_pfr_rdy" "$_pfr_out"
}
_procd_fd_run "$_pin_box/run/procd_sh_ready" "$_pin_box/run/procd_script_result" /bin/sh >"$TMP/out10n_pr_sh" 2>&1 &
_pr_pid=$!
_pr_ash_pid=""
if command -v busybox >/dev/null 2>&1; then
	_procd_fd_run "$_pin_box/run/procd_ash_ready" "$_pin_box/run/procd_ash_script_result" /usr/bin/busybox ash >"$TMP/out10n_pr_ash" 2>&1 &
	_pr_ash_pid=$!
fi
for _ in $(seq 1 40); do
	[ -f "$_pin_box/run/hp_fd_sh_ready" ] &&
		[ -f "$_pin_box/run/hp_sub_sh_ready" ] &&
		{ [ -z "$_hp_sub_ash_pid" ] || [ -f "$_pin_box/run/hp_sub_ash_ready" ]; } &&
		[ -f "$_pin_box/run/procd_sh_ready" ] &&
		{ [ -z "$_pr_ash_pid" ] || [ -f "$_pin_box/run/procd_ash_ready" ]; } && break
	sleep 0.05
done
if [ ! -f "$_pin_box/run/hp_fd_sh_ready" ] ||
	[ ! -f "$_pin_box/run/hp_sub_sh_ready" ] ||
	{ [ -n "$_hp_sub_ash_pid" ] && [ ! -f "$_pin_box/run/hp_sub_ash_ready" ]; } ||
	[ ! -f "$_pin_box/run/procd_sh_ready" ] ||
	{ [ -n "$_pr_ash_pid" ] && [ ! -f "$_pin_box/run/procd_ash_ready" ]; }; then
	_pin_ok=0
fi
if ! REMOTE_ROOT="$_pin_box" DEPLOY_REPO="$_pin_r1" bash "$DEPLOY" --no-restart >"$TMP/out10n_p1" 2>&1; then
	_pin_ok=0
fi
_r1_id=$(cat "$_pin_box/etc/surflare/bundle-version" 2>/dev/null || true)
_r1_root="${_pin_box}/etc/surflare/releases/${_r1_id}"
: >"$_pin_box/run/go_probe"
flock -u 9
exec 9>&-
wait "$_wd_pin_pid" "$_wd_fd_pin_pid" "$_hp_pid" "$_hp_fd_sh_pid" "$_hp_sub_sh_pid" "$_pr_pid" 2>/dev/null || true
[ -n "$_hp_sub_ash_pid" ] && wait "$_hp_sub_ash_pid" 2>/dev/null || true
[ -n "$_pr_ash_pid" ] && wait "$_pr_ash_pid" 2>/dev/null || true
_rc_post_cmd='/bin/sh'
if command -v busybox >/dev/null 2>&1; then
	_rc_post_cmd='/usr/bin/busybox ash'
fi
# shellcheck disable=SC2086
$_rc_post_cmd -c '
	box="$1"; initscript="$2"; out="$3"
	SURFLARE_MODE_CONF="${box}/etc/surflare/mode.conf"
	procd_open_instance() { :; }
	procd_set_param() {
		[ "$1" = "command" ] && printf "%s\n" "$2" >"$out"
	}
	procd_close_instance() { :; }
	extra_command() { :; }
	. "$initscript"
	start_service
' sh "$_pin_box" "$_pin_box/etc/init.d/surflare-watchdog" "$_pin_box/run/procd_postflip_result" >"$TMP/out10n_pr_post" 2>&1 || true
_exp_wd_pin=$(printf '%s\t%s\t%s\t%s\t1' "$_r0_id" "$_r0_root" "${_r0_root}/usr/bin/zoro-exit" "${_r0_root}/etc/surflare-lan-tproxy.nft")
if [ "$_r0_id" = "$_r1_id" ] ||
	[ "$(cat "$_pin_box/run/wd_pinned_result" 2>/dev/null || true)" != "$_exp_wd_pin" ] ||
	[ "$(cat "$_pin_box/run/wd_fd_pinned_result" 2>/dev/null || true)" != "$_exp_wd_pin" ] ||
	[ "$(cat "$_hp_trace" 2>/dev/null || true)" != "zoro-r0" ] ||
	[ "$(cat "$_nft_trace" 2>/dev/null || true)" != "# r0-nft-marker" ] ||
	[ "$(cat "$_hp_fd_sh_trace" 2>/dev/null || true)" != "zoro-r0" ] ||
	[ "$(cat "$_hp_fd_sh_nft" 2>/dev/null || true)" != "# r0-nft-marker" ] ||
	[ "$(cat "$_hp_sub_sh_trace" 2>/dev/null || true)" != "zoro-r0" ] ||
	[ "$(cat "$_hp_sub_sh_nft" 2>/dev/null || true)" != "# r0-nft-marker" ] ||
	[ "$(cat "$_pin_box/run/procd_script_result" 2>/dev/null || true)" != "${_r0_root}/usr/local/sbin/surflare_watchdog.sh" ] ||
	[ "$(cat "$_pin_box/run/procd_postflip_result" 2>/dev/null || true)" != "${_r1_root}/usr/local/sbin/surflare_watchdog.sh" ]; then
	_pin_ok=0
fi
if [ -n "$_pr_ash_pid" ]; then
	if [ "$(cat "$_pin_box/run/procd_ash_script_result" 2>/dev/null || true)" != "${_r0_root}/usr/local/sbin/surflare_watchdog.sh" ]; then
		_pin_ok=0
	fi
fi
if [ -n "$_hp_sub_ash_pid" ]; then
	if [ "$(cat "$_hp_sub_ash_trace" 2>/dev/null || true)" != "zoro-r0" ] ||
		[ "$(cat "$_hp_sub_ash_nft" 2>/dev/null || true)" != "# r0-nft-marker" ]; then
		_pin_ok=0
	fi
fi
# Expanding from 6-file core install to --all must not leave dangling symlinks before current flips.
_exp_box="$TMP/exp_box"
_exp_r0="$TMP/exp_r0"
_exp_r1="$TMP/exp_r1"
rm -rf "$_exp_box" "$_exp_r0" "$_exp_r1"
mkdir -p "$_exp_box/run" "$_exp_box/tmp" "$_exp_box/etc/surflare" "$_exp_box/usr/local/sbin"
cp -p "$V0_REPO/surflare_watchdog.sh" "$_exp_box/usr/local/sbin/surflare_watchdog.sh"
cp -rp "$V0_REPO/." "$_exp_r0/"
python3 - "$_exp_r0/scripts/installed-files.list" <<'PYEOF' || _pin_ok=0
import sys
p = sys.argv[1]
core = {
    "surflare_watchdog.sh",
    "router/zoro-exit",
    "router/services/procd/surflare-bootlock",
    "router/services/procd/surflare-watchdog",
    "router/@MODE@/surflare-lan-tproxy.nft",
    "router/rule/hotplug-nftables-20-surflare-lan-tproxy",
}
keep = [l for l in open(p, encoding="utf-8") if l.strip() and not l.startswith("#") and l.split(":")[0] in core]
assert len(keep) == 6
open(p, "w", encoding="utf-8").writelines(keep)
PYEOF
cp -rp "$V1_REPO/." "$_exp_r1/"
cat >"$_exp_r0/router/services/procd/surflare-watchdog" <<EOFEW
#!/bin/sh
R="\${REMOTE_ROOT:-}"
case "\${1:-}" in
stop)
	_broken=\$(find "\${R}/etc" "\${R}/usr" -type l ! -exec test -e {} \\; -print 2>/dev/null || true)
	if [ -n "\$_broken" ]; then
		printf '%s\n' "\$_broken" >"\${R}/run/exp_stop_broken"
	else
		: >"\${R}/run/exp_stop_broken"
	fi
	if [ -e "\${R}/usr/local/sbin/surflare_route_updater.sh" ] || [ -L "\${R}/usr/local/sbin/surflare_route_updater.sh" ]; then
		printf '1\n' >"\${R}/run/exp_extra_prelinked"
	else
		printf '0\n' >"\${R}/run/exp_extra_prelinked"
	fi
	[ -f "\${R}/run/surflare_watchdog.pid" ] && kill "\$(cat "\${R}/run/surflare_watchdog.pid" 2>/dev/null || true)" 2>/dev/null || true
	rm -f "\${R}/run/surflare_watchdog.pid" "\${R}/run/surflare_watchdog.bundle_pin"
	;;
start|restart)
	mkdir -p "\${R}/run"
	sleep 600 >/dev/null 2>&1 &
	_ep=\$!
	printf '%s\n' "\$_ep" >"\${R}/run/surflare_watchdog.pid"
	[ -n "\${PID_TRACK_FILE:-}" ] && printf '%s\n' "\$_ep" >>"\${PID_TRACK_FILE}"
	;;
esac
exit 0
EOFEW
chmod 755 "$_exp_r0/router/services/procd/surflare-watchdog"
if ! REMOTE_ROOT="$_exp_box" DEPLOY_REPO="$_exp_r0" bash "$DEPLOY" --no-restart >"$TMP/out10n_exp0" 2>&1 ||
	! printf 'y\n' | REMOTE_ROOT="$_exp_box" DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$_exp_r1" bash "$DEPLOY" --all >"$TMP/out10n_exp1" 2>&1; then
	_pin_ok=0
fi
_exp_r1_id=$(cat "$_exp_box/etc/surflare/bundle-version" 2>/dev/null || true)
_exp_end_broken=$(find "$_exp_box/etc" "$_exp_box/usr" -type l ! -exec test -e {} \; -print 2>/dev/null || true)
_exp_extra_tgt=$(readlink -f "$_exp_box/usr/local/sbin/surflare_route_updater.sh" 2>/dev/null || true)
_exp_wd_pid=$(cat "$_exp_box/run/surflare_watchdog.pid" 2>/dev/null || true)
if [ -n "$_exp_wd_pid" ]; then
	kill "$_exp_wd_pid" 2>/dev/null || true
	printf '%s\n' "$_exp_wd_pid" >>"$TMP/all_daemons.pids"
fi
if [ -s "$_exp_box/run/exp_stop_broken" ] ||
	[ "$(cat "$_exp_box/run/exp_stop_broken" 2>/dev/null || true)" != "" ] ||
	[ "$(cat "$_exp_box/run/exp_extra_prelinked" 2>/dev/null || true)" != "0" ] ||
	[ -n "$_exp_end_broken" ] ||
	[ "$_exp_extra_tgt" != "${_exp_box}/etc/surflare/releases/${_exp_r1_id}/usr/local/sbin/surflare_route_updater.sh" ]; then
	_pin_ok=0
fi
if [ "$_atomic_ok" -eq 1 ] && [ "$_unpin_ok" -eq 1 ] && [ "$_pin_ok" -eq 1 ]; then
	ok "atomic bundle transition, unpinned --no-restart refusal, and live consumer pinning pass"
else
	bad "release atomicity or consumer pinning failed (atomic=$_atomic_ok unpin=$_unpin_ok pin=$_pin_ok)"
fi

# 10o. Post-confirmation standalone rollback.sh & --rollback vs --deadman (tested cleanly under caller umask)
seed_v0_box
_post_ok=1
if ! DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" bash "$DEPLOY" --no-restart >"$TMP/out10o_d1" 2>&1; then
	_post_ok=0
fi
_rel10o=$(cat "$RROOT/etc/surflare/bundle-version" 2>/dev/null || true)
_bak10o="$RROOT/etc/surflare/rollback-${_rel10o}"
# --deadman must exit 0 without reverting a COMMITTED install.
if ! REMOTE_ROOT="$RROOT" /bin/sh "$_bak10o/rollback.sh" --deadman --no-restart >"$TMP/out10o_dm" 2>&1 ||
	! matches_repo_core "$V1_REPO" || [ ! -f "$_bak10o/COMMITTED" ] || [ -f "$_bak10o/ROLLED_BACK" ]; then
	_post_ok=0
fi
# Standalone rollback.sh (without --deadman) must restore previous release even when COMMITTED existed.
if ! REMOTE_ROOT="$RROOT" /bin/sh "$_bak10o/rollback.sh" --no-restart >"$TMP/out10o_man" 2>&1 ||
	! matches_repo_core "$V0_REPO" || [ -f "$_bak10o/COMMITTED" ] || [ ! -f "$_bak10o/ROLLED_BACK" ] ||
	[ "$(cat "$RROOT/etc/surflare/bundle-version" 2>/dev/null || true)" != "v0-release" ]; then
	_post_ok=0
fi
# surflare_deploy.sh --rollback also restores post-COMMITTED release.
if ! printf 'y\n' | DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" bash "$DEPLOY" >"$TMP/out10o_d2" 2>&1; then
	_post_ok=0
fi
_rel10o2=$(cat "$RROOT/etc/surflare/bundle-version" 2>/dev/null || true)
_bak10o2="$RROOT/etc/surflare/rollback-${_rel10o2}"
if ! bash "$DEPLOY" --rollback >"$TMP/out10o_cli" 2>&1 ||
	! grep -q 'ROLLBACK VERIFIED' "$TMP/out10o_cli" ||
	! matches_repo_core "$V0_REPO" || [ -f "$_bak10o2/COMMITTED" ] || [ ! -f "$_bak10o2/ROLLED_BACK" ]; then
	_post_ok=0
fi
if [ "$_post_ok" -eq 1 ]; then
	ok "post-confirmation standalone rollback and --rollback restore while --deadman respects COMMITTED"
else
	bad "post-confirmation restore vs --deadman failed"
fi

# 10p. Honest client outcome reporting: UNKNOWN OUTCOME (rc=3) vs ROLLBACK FAILED (rc=2) vs ROLLBACK VERIFIED (rc=1)
_honest_ok=1
seed_v0_box
_drop_ssh="$TMP/ssh_drop_verify"
cat >"$_drop_ssh" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "-n" ]; then shift; fi
shift
case "\$1" in
	*"VERIFIED_COMMITTED:"*) exit 255 ;;
esac
exec /bin/sh -c "\$1"
EOF
chmod 755 "$_drop_ssh"
_drop_rc=0
printf 'y\n' | SSH_CMD="$_drop_ssh" DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" \
	bash "$DEPLOY" >"$TMP/out10p_drop" 2>&1 || _drop_rc=$?
if [ "$_drop_rc" -ne 3 ] || ! grep -q 'UNKNOWN OUTCOME' "$TMP/out10p_drop" || grep -q 'previous release restored' "$TMP/out10p_drop"; then
	_honest_ok=0
fi

seed_v0_box
_rb_fail_ssh="$TMP/ssh_rb_fail"
cat >"$_rb_fail_ssh" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" = "-n" ]; then shift; fi
shift
case "\$1" in
	*"VERIFIED_COMMITTED:"*)
		rm -f "\${REMOTE_ROOT}/etc/surflare/rollback-"*/prev/usr/bin/zoro-exit
		;;
esac
exec /bin/sh -c "\$1"
EOF
chmod 755 "$_rb_fail_ssh"
_rbf_rc=0
printf 'y\n' | SSH_CMD="$_rb_fail_ssh" DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_NOPID" \
	bash "$DEPLOY" >"$TMP/out10p_rbf" 2>&1 || _rbf_rc=$?
if [ "$_rbf_rc" -ne 2 ] || ! grep -q 'ROLLBACK FAILED' "$TMP/out10p_rbf" || grep -q 'previous release restored' "$TMP/out10p_rbf"; then
	_honest_ok=0
fi

seed_v0_box
_rbv_rc=0
printf 'y\n' | DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_NOPID" \
	bash "$DEPLOY" >"$TMP/out10p_rbv" 2>&1 || _rbv_rc=$?
if [ "$_rbv_rc" -ne 1 ] || ! grep -q 'ROLLBACK VERIFIED' "$TMP/out10p_rbv" || ! grep -q 'previous release restored' "$TMP/out10p_rbv"; then
	_honest_ok=0
fi
if [ "$_honest_ok" -eq 1 ]; then
	ok "client outcome honors UNKNOWN OUTCOME (rc=3), ROLLBACK FAILED (rc=2), and ROLLBACK VERIFIED (rc=1)"
else
	bad "honest client outcome reporting failed (drop=$_drop_rc rbf=$_rbf_rc rbv=$_rbv_rc)"
fi

# 10q. Async stop_service deletes surflare_watchdog.pid immediately before slow daemon exits:
# deploy swap_all and rollback.sh must both capture PID pre-stop and wait until exit before flipping current.
_async_box="$TMP/async_box"
_async_r0="$TMP/async_r0"
_async_r1="$TMP/async_r1"
_async_obs="$TMP/async_mv_bin"
_async_events="$TMP/async_events.log"
mkdir -p "$_async_box/run" "$_async_box/tmp" "$_async_box/etc/surflare" "$_async_box/usr/local/sbin" "$_async_obs"
printf '#!/usr/bin/env bash\nNODE="Seattle"\nTRANSIT="Tokyo"\n' >"$_async_box/usr/local/sbin/surflare_watchdog.sh"
chmod 755 "$_async_box/usr/local/sbin/surflare_watchdog.sh"
cp -rp "$V0_REPO/." "$_async_r0/"
cat >"$_async_r0/router/services/procd/surflare-watchdog" <<'EOFA'
#!/bin/sh
R="${REMOTE_ROOT:-}"
_self=""
for _fd in /proc/$$/fd/*; do
	[ -e "$_fd" ] || continue
	_t=$(readlink "$_fd" 2>/dev/null) || continue
	case "$_t" in */etc/init.d/surflare-watchdog) _self="$_t"; break ;; esac
done
[ -n "$_self" ] || _self=$(readlink -f "$0" 2>/dev/null || true)
_broot="${_self%/etc/init.d/surflare-watchdog}"
_bid=""
[ -s "${_broot}/.bundle-release" ] && IFS= read -r _bid <"${_broot}/.bundle-release" || true
case "${1:-}" in
stop)
	_op=$(cat "${R}/run/surflare_watchdog.pid" 2>/dev/null || true)
	rm -f "${R}/run/surflare_watchdog.pid" "${R}/run/surflare_watchdog.bundle_pin"
	if [ -n "$_op" ]; then
		( sleep 0.7; kill "$_op" 2>/dev/null || true; [ -n "${ASYNC_LOG:-}" ] && echo "DAEMON_EXITED:$_op" >>"${ASYNC_LOG}" ) >/dev/null 2>&1 &
	fi
	;;
start|restart)
	if [ -f "${R}/run/surflare_watchdog.pid" ]; then
		_op=$(cat "${R}/run/surflare_watchdog.pid" 2>/dev/null || true)
		rm -f "${R}/run/surflare_watchdog.pid" "${R}/run/surflare_watchdog.bundle_pin"
		[ -n "$_op" ] && kill "$_op" 2>/dev/null || true
	fi
	sleep 600 >/dev/null 2>&1 &
	_np=$!
	printf '%s\n' "$_np" >"${R}/run/surflare_watchdog.pid"
	[ -n "$_broot" ] && [ -n "$_bid" ] && printf '%s\t%s\t%s\n' "$_np" "$_bid" "$_broot" >"${R}/run/surflare_watchdog.bundle_pin"
	[ -n "${PID_TRACK_FILE:-}" ] && printf '%s\n' "$_np" >>"${PID_TRACK_FILE}"
	;;
esac
exit 0
EOFA
chmod 755 "$_async_r0/router/services/procd/surflare-watchdog"
cp -rp "$_async_r0/." "$_async_r1/"
sed -i 's/BUNDLE_REV="v0"/BUNDLE_REV="v1"/' "$_async_r1/surflare_watchdog.sh"
cat >"$_async_obs/mv" <<EOF
#!/bin/sh
${_real_mv} "\$@"
_obs_rc=\$?
[ "\$_obs_rc" -eq 0 ] || exit \$_obs_rc
for _arg in "\$@"; do _last="\$_arg"; done
case "\${_last:-}" in
	*/etc/surflare/current)
		_targ=\$(readlink "\$_last" 2>/dev/null || true)
		_wp=\$(cat "${_async_box}/run/surflare_watchdog.pid" 2>/dev/null || true)
		_alive=0
		if [ -n "\${ASYNC_WATCH_PID:-}" ] && kill -0 "\${ASYNC_WATCH_PID}" 2>/dev/null &&
			! grep -q '^State:[[:space:]]*Z' "/proc/\${ASYNC_WATCH_PID}/status" 2>/dev/null; then
			_alive=1
		fi
		[ -n "\${ASYNC_LOG:-}" ] && printf 'FLIP:%s:watch_alive=%s\n' "\$_targ" "\$_alive" >>"\${ASYNC_LOG}"
		;;
esac
EOF
chmod 755 "$_async_obs/mv"
_async_ok=1
if ! REMOTE_ROOT="$_async_box" DEPLOY_REPO="$_async_r0" bash "$DEPLOY" --no-restart >"$TMP/out10q_r0" 2>&1 ||
	! REMOTE_ROOT="$_async_box" "$_async_box/etc/init.d/surflare-watchdog" start; then
	_async_ok=0
fi
_p0_async=$(cat "$_async_box/run/surflare_watchdog.pid" 2>/dev/null || true)
: >"$_async_events"
if ! printf 'y\n' | ASYNC_WATCH_PID="$_p0_async" ASYNC_LOG="$_async_events" PATH="$_async_obs:$PATH" \
	REMOTE_ROOT="$_async_box" DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$_async_r1" bash "$DEPLOY" >"$TMP/out10q_r1" 2>&1; then
	_async_ok=0
fi
if ! grep -q '^DAEMON_EXITED:' "$_async_events" ||
	! grep -q '^FLIP:releases/.*:watch_alive=0$' "$_async_events"; then
	_async_ok=0
fi
_p1_async=$(cat "$_async_box/run/surflare_watchdog.pid" 2>/dev/null || true)
_rel10q=$(cat "$_async_box/etc/surflare/bundle-version" 2>/dev/null || true)
: >"$_async_events"
if ! ASYNC_WATCH_PID="$_p1_async" ASYNC_LOG="$_async_events" PATH="$_async_obs:$PATH" \
	REMOTE_ROOT="$_async_box" /bin/sh "$_async_box/etc/surflare/rollback-${_rel10q}/rollback.sh" >"$TMP/out10q_rb" 2>&1; then
	_async_ok=0
fi
if ! grep -q '^DAEMON_EXITED:' "$_async_events" ||
	! grep -q '^FLIP:releases/.*:watch_alive=0$' "$_async_events"; then
	_async_ok=0
fi
_p2_async=$(cat "$_async_box/run/surflare_watchdog.pid" 2>/dev/null || true)
[ -n "$_p2_async" ] && kill "$_p2_async" 2>/dev/null || true
if [ "$_async_ok" -eq 1 ]; then
	ok "deploy swap_all and rollback.sh capture PID pre-stop and drain async daemon before current flip"
else
	bad "async daemon pre-flip drain failed (events=$(tr '\n' ';' <"$_async_events" 2>/dev/null || true))"
fi

# 10r. Coverage for --rollback failure/no-restart/pending paths, apply outcomes, and rollback.sh --no-restart unpinned guard
_cov_ok=1
seed_v0_box
_old_pid_r=$(cat "$RROOT/run/surflare_watchdog.pid" 2>/dev/null || true)
if ! DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" bash "$DEPLOY" --no-restart >"$TMP/out10r_d1" 2>&1 ||
	! bash "$DEPLOY" --rollback --no-restart >"$TMP/out10r_rb_nr" 2>&1 ||
	! grep -q 'ROLLBACK VERIFIED' "$TMP/out10r_rb_nr" ||
	[ "$(cat "$RROOT/run/surflare_watchdog.pid" 2>/dev/null || true)" != "$_old_pid_r" ] ||
	! matches_repo_core "$V0_REPO"; then
	_cov_ok=0
fi
# Now repeat --rollback when all snapshots have ROLLED_BACK -> ROLLBACK_NONE_FOUND (rc=1)
_rc_none=0
bash "$DEPLOY" --rollback >"$TMP/out10r_none" 2>&1 || _rc_none=$?
if [ "$_rc_none" -ne 1 ] || ! grep -q 'no active rollback snapshot available' "$TMP/out10r_none"; then
	_cov_ok=0
fi
# Pending-deploy selection priority over bundle-version
seed_v0_box
DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" bash "$DEPLOY" --no-restart >"$TMP/out10r_pend1" 2>&1 || _cov_ok=0
_rel_pend=$(cat "$RROOT/etc/surflare/bundle-version" 2>/dev/null || true)
printf '%s\n' "$_rel_pend" >"$RROOT/run/surflare_deploy.pending"
printf 'wrong-version\n' >"$RROOT/etc/surflare/bundle-version"
if ! bash "$DEPLOY" --rollback --no-restart >"$TMP/out10r_pend_rb" 2>&1 ||
	! matches_repo_core "$V0_REPO"; then
	_cov_ok=0
fi
# --rollback failed (rc=2) when prev/ file is missing
seed_v0_box
DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" bash "$DEPLOY" --no-restart >"$TMP/out10r_rbf1" 2>&1 || _cov_ok=0
_rel_rbf=$(cat "$RROOT/etc/surflare/bundle-version" 2>/dev/null || true)
rm -f "$RROOT/etc/surflare/rollback-${_rel_rbf}/prev/usr/bin/zoro-exit"
_rc_rbf=0
bash "$DEPLOY" --rollback --no-restart >"$TMP/out10r_rbf2" 2>&1 || _rc_rbf=$?
if [ "$_rc_rbf" -ne 2 ] || ! grep -q 'ROLLBACK FAILED' "$TMP/out10r_rbf2"; then
	_cov_ok=0
fi
# --rollback SSH disconnect -> UNKNOWN OUTCOME (rc=3)
_rb_drop_ssh="$TMP/ssh_rb_drop"
cat >"$_rb_drop_ssh" <<'EOFD'
#!/usr/bin/env bash
exit 255
EOFD
chmod 755 "$_rb_drop_ssh"
_rc_rb_drop=0
SSH_CMD="$_rb_drop_ssh" bash "$DEPLOY" --rollback >"$TMP/out10r_rb_drop" 2>&1 || _rc_rb_drop=$?
if [ "$_rc_rb_drop" -ne 3 ] || ! grep -q 'UNKNOWN OUTCOME' "$TMP/out10r_rb_drop"; then
	_cov_ok=0
fi
# apply missing APPLY_OK / APPLY_NO_RESTART_OK marker (rc=3) and real APPLY_ROLLBACK_FAILED (rc=2)
seed_v0_box
_no_marker_ssh="$TMP/ssh_no_marker"
cat >"$_no_marker_ssh" <<'EOFM'
#!/usr/bin/env bash
if [ "${1:-}" = "-n" ]; then shift; fi
shift
# The install payload now travels as a file (`sh '<path>'`) because the box refuses
# long command lines. Resolve it so these stubs keep keying on what the payload says
# instead of on argv text that no longer carries it.
case "$1" in
"sh '"*"'") _pf=$(printf '%s\n' "$1" | sed -e "s/^sh '//" -e "s/'$//") ;;
*) _pf="" ;;
esac
_pf_text=$(cat "$_pf" 2>/dev/null || true)
case "$_pf_text" in
	*"APPLY_OK:"* | *"APPLY_NO_RESTART_OK:"*) exit 0 ;;
esac
exec /bin/sh -c "$1"
EOFM
chmod 755 "$_no_marker_ssh"
_rc_am=0
printf 'y\n' | SSH_CMD="$_no_marker_ssh" DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" \
	bash "$DEPLOY" >"$TMP/out10r_no_mark" 2>&1 || _rc_am=$?
if [ "$_rc_am" -ne 3 ] || ! grep -q 'UNKNOWN OUTCOME' "$TMP/out10r_no_mark"; then
	_cov_ok=0
fi
seed_v0_box
_rc_anr=0
SSH_CMD="$_no_marker_ssh" DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" \
	bash "$DEPLOY" --no-restart >"$TMP/out10r_no_mark_nr" 2>&1 || _rc_anr=$?
if [ "$_rc_anr" -ne 3 ] || ! grep -q 'UNKNOWN OUTCOME' "$TMP/out10r_no_mark_nr"; then
	_cov_ok=0
fi
seed_v0_box
_apply_rbf_ssh="$TMP/ssh_apply_rbf"
cat >"$_apply_rbf_ssh" <<'EOFRF'
#!/usr/bin/env bash
if [ "${1:-}" = "-n" ]; then shift; fi
shift
# The install payload now travels as a file (`sh '<path>'`) because the box refuses
# long command lines. Resolve it so these stubs keep keying on what the payload says
# instead of on argv text that no longer carries it.
case "$1" in
"sh '"*"'") _pf=$(printf '%s\n' "$1" | sed -e "s/^sh '//" -e "s/'$//") ;;
*) _pf="" ;;
esac
_pf_text=$(cat "$_pf" 2>/dev/null || true)
case "$_pf_text" in
	*"APPLY_ROLLBACK_FAILED:"*)
		_arf_bak=$(printf '%s\n' "$_pf_text" | sed -n "s/.*BAK='\([^']*\)'.*/\1/p" | head -n1)
		rm -f "${_arf_bak}/prev/usr/bin/zoro-exit"
		PATH="${SWAP_FAIL_BIN}:${PATH}" /bin/sh -c "$1"
		exit $?
		;;
esac
exec /bin/sh -c "$1"
EOFRF
chmod 755 "$_apply_rbf_ssh"
_rc_arf=0
printf 'y\n' | SWAP_FAIL_BIN="$SWAP_FAIL_BIN" SSH_CMD="$_apply_rbf_ssh" DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" \
	bash "$DEPLOY" >"$TMP/out10r_arf" 2>&1 || _rc_arf=$?
if [ "$_rc_arf" -ne 2 ] || ! grep -q 'APPLY_ROLLBACK_FAILED:' "$TMP/out10r_arf" || ! grep -q 'ROLLBACK FAILED' "$TMP/out10r_arf"; then
	_cov_ok=0
fi
seed_v0_box
_v1_fail_rst="$TMP/repo_v1_fail_rst"
rm -rf "$_v1_fail_rst"
cp -rp "$V1_REPO" "$_v1_fail_rst"
cat >"$_v1_fail_rst/router/services/procd/surflare-watchdog" <<'EOFWDF'
#!/bin/sh
R="${REMOTE_ROOT:-}"
case "${1:-}" in
stop)
	[ -f "${R}/run/surflare_watchdog.pid" ] && kill "$(cat "${R}/run/surflare_watchdog.pid" 2>/dev/null || true)" 2>/dev/null || true
	rm -f "${R}/run/surflare_watchdog.pid" "${R}/run/surflare_watchdog.bundle_pin"
	exit 0
	;;
restart)
	exit 1
	;;
esac
exit 0
EOFWDF
chmod 755 "$_v1_fail_rst/router/services/procd/surflare-watchdog"
_apply_rst_rbf_ssh="$TMP/ssh_apply_rst_rbf"
cat >"$_apply_rst_rbf_ssh" <<'EOFRST'
#!/usr/bin/env bash
if [ "${1:-}" = "-n" ]; then shift; fi
shift
# The install payload now travels as a file (`sh '<path>'`) because the box refuses
# long command lines. Resolve it so these stubs keep keying on what the payload says
# instead of on argv text that no longer carries it.
case "$1" in
"sh '"*"'") _pf=$(printf '%s\n' "$1" | sed -e "s/^sh '//" -e "s/'$//") ;;
*) _pf="" ;;
esac
_pf_text=$(cat "$_pf" 2>/dev/null || true)
case "$_pf_text" in
	*"APPLY_ROLLBACK_FAILED:"*)
		_arf_bak=$(printf '%s\n' "$_pf_text" | sed -n "s/.*BAK='\([^']*\)'.*/\1/p" | head -n1)
		rm -f "${_arf_bak}/prev/usr/bin/zoro-exit"
		/bin/sh -c "$1"
		exit $?
		;;
esac
exec /bin/sh -c "$1"
EOFRST
chmod 755 "$_apply_rst_rbf_ssh"
_rc_arf_rst=0
printf 'y\n' | SSH_CMD="$_apply_rst_rbf_ssh" DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$_v1_fail_rst" \
	bash "$DEPLOY" >"$TMP/out10r_arf_rst" 2>&1 || _rc_arf_rst=$?
if [ "$_rc_arf_rst" -ne 2 ] || ! grep -q 'FATAL: watchdog restart failed' "$TMP/out10r_arf_rst" ||
	! grep -q 'APPLY_ROLLBACK_FAILED:' "$TMP/out10r_arf_rst" || ! grep -q 'ROLLBACK FAILED' "$TMP/out10r_arf_rst"; then
	_cov_ok=0
fi
# prev_current_target drift repair during rollback
seed_v0_box
DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" bash "$DEPLOY" --no-restart >"$TMP/out10r_drift1" 2>&1 || _cov_ok=0
printf 'DRIFTED_CONTENT\n' >"$RROOT/etc/surflare/releases/v0-release/usr/bin/zoro-exit"
if ! bash "$DEPLOY" --rollback --no-restart >"$TMP/out10r_drift2" 2>&1 ||
	! matches_repo_core "$V0_REPO" ||
	[ "$(sha256sum "$RROOT/etc/surflare/releases/v0-release/usr/bin/zoro-exit" | cut -d' ' -f1)" != "$(sha256sum "$V0_REPO/router/zoro-exit" | cut -d' ' -f1)" ]; then
	_cov_ok=0
fi
# rollback.sh --no-restart refuses live unpinned watchdog (exit 4) while --deadman --no-restart still proceeds.
seed_v0_box
DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" bash "$DEPLOY" --no-restart >"$TMP/out10r_unp" 2>&1 || _cov_ok=0
_rel_unp=$(cat "$RROOT/etc/surflare/bundle-version" 2>/dev/null || true)
_bak_unp="$RROOT/etc/surflare/rollback-${_rel_unp}"
rm -f "$_bak_unp/COMMITTED" "$RROOT/run/surflare_watchdog.bundle_pin"
_rc_rb_unp=0
REMOTE_ROOT="$RROOT" /bin/sh "$_bak_unp/rollback.sh" --no-restart >"$TMP/out10r_rb_unp" 2>&1 || _rc_rb_unp=$?
if [ "$_rc_rb_unp" -ne 4 ] || ! matches_repo_core "$V1_REPO"; then
	_cov_ok=0
fi
if ! REMOTE_ROOT="$RROOT" /bin/sh "$_bak_unp/rollback.sh" --deadman --no-restart >"$TMP/out10r_dm_unp" 2>&1 ||
	! matches_repo_core "$V0_REPO"; then
	_cov_ok=0
fi
if [ "$_cov_ok" -eq 1 ]; then
	ok "--rollback failure/pending modes, apply outcome branches, and rollback.sh --no-restart unpinned guard pass"
else
	bad "--rollback/apply/unpinned-rollback branch checks failed"
	# The aggregate hides which branch disagreed; show each step's tail so the next
	# reader does not have to bisect by rerunning the whole suite.
	for _f in "$TMP"/out10r_*; do
		printf '  --- %s (%s bytes) ---\n' "$(basename "$_f")" "$(wc -c <"$_f" 2>/dev/null || echo 0)" >&2
		tail -n 8 "$_f" >&2 2>/dev/null || true
	done
fi

# 10s. Deadman serialization around swap_all() and verify() (pre-lock ROLLED_BACK abort & slow-stop lock hold -> honest exit 1)
seed_v0_box
_real_sha256sum=$(command -v sha256sum)
_slow_stage_bin="$TMP/slow_stage_bin"
mkdir -p "$_slow_stage_bin"
cat >"$_slow_stage_bin/sha256sum" <<EOFSS
#!/bin/sh
case "\${1:-}" in
	*/etc/surflare/releases/*)
		if [ ! -f "${RROOT}/run/slow_stage_done" ]; then
			: >"${RROOT}/run/slow_stage_done"
			sleep 3.0
		fi
		;;
esac
exec ${_real_sha256sum} "\$@"
EOFSS
_slow_stage_ssh="$TMP/ssh_slow_stage"
cat >"$_slow_stage_ssh" <<EOFSH
#!/usr/bin/env bash
if [ "\${1:-}" = "-n" ]; then shift; fi
shift
# The payload now arrives as a file; resolve it so this stub still recognises the
# install instead of matching on argv text that no longer carries the payload.
case "\$1" in
"sh '"*"'") _pf=\$(printf '%s\n' "\$1" | sed -e "s/^sh '//" -e "s/'\$//") ;;
*) _pf="" ;;
esac
_pf_text=\$(cat "\$_pf" 2>/dev/null || true)
case "\$_pf_text" in
	*"APPLY_OK:"*)
		PATH="${_slow_stage_bin}:\${PATH}" /bin/sh -c "\$1"
		exit \$?
		;;
esac
exec /bin/sh -c "\$1"
EOFSH
chmod 755 "$_slow_stage_bin/sha256sum" "$_slow_stage_ssh"
_slow_dm_rc_a=0
printf 'y\n' | SSH_CMD="$_slow_stage_ssh" DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=2 DEPLOY_REPO="$V1_REPO" \
	bash "$DEPLOY" >"$TMP/out10s_a" 2>&1 || _slow_dm_rc_a=$?
_slow_wd_a=$(cat "$RROOT/run/surflare_watchdog.pid" 2>/dev/null || true)
_s10_a_ok=0
if [ "$_slow_dm_rc_a" -eq 1 ] &&
	grep -q 'ROLLBACK VERIFIED' "$TMP/out10s_a" &&
	grep -q 'deadman already rolled back' "$TMP/out10s_a" &&
	matches_repo_core "$V0_REPO" &&
	[ "$(cat "$RROOT/run/active_daemon_version" 2>/dev/null || true)" = "v0" ] &&
	[ -n "$_slow_wd_a" ] && kill -0 "$_slow_wd_a" 2>/dev/null &&
	ls "$RROOT"/etc/surflare/rollback-*/ROLLED_BACK >/dev/null 2>&1 &&
	! ls "$RROOT"/etc/surflare/rollback-*/COMMITTED >/dev/null 2>&1 &&
	! ls -d "$RROOT"/etc/surflare/rollback-*/.rb.lock >/dev/null 2>&1; then
	_s10_a_ok=1
fi

V0_SLOW="$TMP/repo_v0_slow"
rm -rf "$V0_SLOW"
cp -rp "$V0_REPO" "$V0_SLOW"
python3 - "$V0_SLOW/router/services/procd/surflare-watchdog" <<'PYEOF'
import sys
p = sys.argv[1]
txt = open(p, encoding="utf-8").read()
needle = 'rm -f "${R}/run/surflare_watchdog.pid" "${R}/run/surflare_watchdog.bundle_pin"\n'
assert needle in txt
txt = txt.replace(
    needle,
    needle + '\tif [ ! -f "${R}/run/slow_stop_done" ]; then : >"${R}/run/slow_stop_done"; sleep 3.5; fi\n',
    1,
)
open(p, "w", encoding="utf-8").write(txt)
PYEOF
_v0_orig_10s="$V0_REPO"
V0_REPO="$V0_SLOW"
seed_v0_box
V0_REPO="$_v0_orig_10s"
_slow_dm_rc_b=0
printf 'y\n' | DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=2 DEPLOY_REPO="$V1_REPO" \
	bash "$DEPLOY" >"$TMP/out10s_b" 2>&1 || _slow_dm_rc_b=$?
_slow_wd_b=$(cat "$RROOT/run/surflare_watchdog.pid" 2>/dev/null || true)
_s10_b_ok=0
if [ "$_slow_dm_rc_b" -eq 1 ] &&
	grep -q 'ROLLBACK VERIFIED' "$TMP/out10s_b" &&
	grep -q 'deadman already rolled back' "$TMP/out10s_b" &&
	matches_repo_core "$V0_SLOW" &&
	[ "$(cat "$RROOT/run/active_daemon_version" 2>/dev/null || true)" = "v0" ] &&
	[ -n "$_slow_wd_b" ] && kill -0 "$_slow_wd_b" 2>/dev/null &&
	ls "$RROOT"/etc/surflare/rollback-*/ROLLED_BACK >/dev/null 2>&1 &&
	! ls "$RROOT"/etc/surflare/rollback-*/COMMITTED >/dev/null 2>&1 &&
	! ls -d "$RROOT"/etc/surflare/rollback-*/.rb.lock >/dev/null 2>&1; then
	_s10_b_ok=1
fi
if [ "$_s10_a_ok" -eq 1 ] && [ "$_s10_b_ok" -eq 1 ]; then
	ok "deadman serialization across pre-lock swap_all and slow-stop verify reports honest ROLLBACK VERIFIED (rc=1)"
else
	bad "deadman serialization/classification failed (a=$_s10_a_ok/rc=$_slow_dm_rc_a b=$_s10_b_ok/rc=$_slow_dm_rc_b out_a=$(tr '\n' ' ' <"$TMP/out10s_a" 2>/dev/null || true) out_b=$(tr '\n' ' ' <"$TMP/out10s_b" 2>/dev/null || true))"
fi

# 10t. BusyBox stripped mv (no -T) symlink fallback, aborted staging STAGED_ONLY/SIGINT guard, and unreaped State: Z zombie PID handling
_t10_mv_ok=1
_t10_so_ok=1
_t10_zom_ok=1
_t10_real_mv=$(command -v mv)
_not_mv_bin="$TMP/not_mv_bin"
mkdir -p "$_not_mv_bin"
cat >"$_not_mv_bin/mv" <<EOFMV
#!/bin/sh
for _a in "\$@"; do
	case "\$_a" in
	-*T*) exit 1 ;;
	esac
done
exec ${_t10_real_mv} "\$@"
EOFMV
chmod 755 "$_not_mv_bin/mv"

# Stripped mv (no -T) across: (1) regular->symlink install (had_no_current_link), (2) r0->r1 upgrade, (3) r1->r0 rollback, (4) r0->regular rollback
_mv_box="$TMP/mv_box"
_mv_orig_root="$RROOT"
RROOT="$_mv_box"
seed_v0_box
# Replace v0-release symlinks with plain regular files (no current symlink yet) to test had_no_current_link path under no-T mv.
[ -f "$_mv_box/run/surflare_watchdog.pid" ] && kill "$(cat "$_mv_box/run/surflare_watchdog.pid")" 2>/dev/null || true
rm -rf "${_mv_box:?}/etc" "${_mv_box:?}/usr" "${_mv_box:?}/run" "${_mv_box:?}/tmp"
mkdir -p "$_mv_box/run" "$_mv_box/tmp" "$_mv_box/etc/surflare"
for _spec in "${CORE_DESTS[@]}"; do
	IFS=: read -r _mdest _msrc _mmode <<<"$_spec"
	mkdir -p "$_mv_box$(dirname "$_mdest")"
	cp -p "$V0_REPO/$_msrc" "$_mv_box$_mdest"
	chmod "$_mmode" "$_mv_box$_mdest"
done
printf 'v0-regular\n' >"$_mv_box/etc/surflare/bundle-version"
REMOTE_ROOT="$_mv_box" "$_mv_box/etc/init.d/surflare-watchdog" start
if ! printf 'y\n' | PATH="$_not_mv_bin:$PATH" REMOTE_ROOT="$_mv_box" DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" bash "$DEPLOY" >"$TMP/out10t_mv1" 2>&1 ||
	! matches_repo_core "$V1_REPO" || [ ! -L "$_mv_box/etc/surflare/current" ]; then
	_t10_mv_ok=0
fi
_mv_r1=$(cat "$_mv_box/etc/surflare/bundle-version" 2>/dev/null || true)
# Rollback back to regular files (had_no_current_link) under stripped mv
if ! PATH="$_not_mv_bin:$PATH" REMOTE_ROOT="$_mv_box" /bin/sh "$_mv_box/etc/surflare/rollback-${_mv_r1}/rollback.sh" --no-restart >"$TMP/out10t_mv_rb0" 2>&1 ||
	! matches_repo_core "$V0_REPO" || [ -e "$_mv_box/etc/surflare/current" ] || [ -L "$_mv_box/usr/bin/zoro-exit" ]; then
	_t10_mv_ok=0
fi
# Now re-seed symlinked v0-release, upgrade to r1, and rollback under stripped mv
seed_v0_box
if ! printf 'y\n' | PATH="$_not_mv_bin:$PATH" REMOTE_ROOT="$_mv_box" DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" bash "$DEPLOY" >"$TMP/out10t_mv2" 2>&1 ||
	! matches_repo_core "$V1_REPO" ||
	! PATH="$_not_mv_bin:$PATH" REMOTE_ROOT="$_mv_box" bash "$DEPLOY" --rollback >"$TMP/out10t_mv_rb1" 2>&1 ||
	! matches_repo_core "$V0_REPO" || [ "$(readlink "$_mv_box/etc/surflare/current" 2>/dev/null || true)" != "releases/v0-release" ]; then
	_t10_mv_ok=0
fi
_mv_pid=$(cat "$_mv_box/run/surflare_watchdog.pid" 2>/dev/null || true)
[ -n "$_mv_pid" ] && kill "$_mv_pid" 2>/dev/null || true
RROOT="$_mv_orig_root"

# Aborted [y/N] SIGINT cleanup & STAGED_ONLY orphan rejection under --rollback
seed_v0_box
if ! python3 - "$DEPLOY" "$V1_REPO" "$RROOT" "$TMP/out10t_sig" <<'PYEOF'; then
import os, pathlib, signal, subprocess, sys, time
deploy, repo, rroot, log_p = sys.argv[1:5]
env = dict(os.environ, DEPLOY_WAIT="1", DEPLOY_CONFIRM_TIMEOUT="10", DEPLOY_REPO=repo, REMOTE_ROOT=rroot)
with open(log_p, "wb") as out_f:
    p = subprocess.Popen(
        ["bash", deploy],
        stdin=subprocess.PIPE,
        stdout=out_f,
        stderr=subprocess.STDOUT,
        env=env,
        preexec_fn=lambda: signal.signal(signal.SIGINT, signal.SIG_DFL),
    )
    try:
        deadline = time.monotonic() + 10.0
        ready = False
        while time.monotonic() < deadline:
            txt = pathlib.Path(log_p).read_text(errors="replace") if pathlib.Path(log_p).is_file() else ""
            if "Watchdog diff preview" in txt and list(pathlib.Path(rroot, "etc/surflare").glob("rollback-*/STAGED_ONLY")):
                time.sleep(0.3)
                ready = True
                break
            time.sleep(0.05)
        assert ready, "prompt stage never reached"
        p.send_signal(signal.SIGINT)
        rc = p.wait(timeout=10.0)
        assert rc == 130, f"expected rc=130, got {rc}"
    finally:
        if p.poll() is None:
            p.kill()
            p.wait(timeout=2.0)
        if p.stdin:
            p.stdin.close()
PYEOF
	_t10_so_ok=0
fi
if ls "$RROOT"/etc/surflare/rollback-*/STAGED_ONLY >/dev/null 2>&1 || ls -d "$RROOT"/tmp/surflare-stage-* >/dev/null 2>&1; then
	_t10_so_ok=0
fi
# Orphaned STAGED_ONLY snapshot (e.g. SIGKILL/SSH drop at prompt) must never be selected by --rollback or executed directly
_so_box="$TMP/so_box"
_so_orig_root="$RROOT"
RROOT="$_so_box"
seed_v0_box
if ! printf 'y\n' | REMOTE_ROOT="$_so_box" DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" bash "$DEPLOY" >"$TMP/out10t_so_d1" 2>&1 ||
	! REMOTE_ROOT="$_so_box" bash "$DEPLOY" --rollback >"$TMP/out10t_so_rb1" 2>&1 ||
	! matches_repo_core "$V0_REPO"; then
	_t10_so_ok=0
fi
_so_fake="$_so_box/etc/surflare/rollback-99999999T000000Z-fake-deadbeef"
mkdir -p "$_so_fake/prev/usr/bin"
(
	# shellcheck disable=SC1090
	. "$DEPLOY"
	_write_rollback_script "$_so_fake/rollback.sh"
	_rb_unlock_and_rollback_sh apply "    " '$_rb_flag' >"$TMP/rb_frag_apply.sh"
	_rb_unlock_and_rollback_sh verify "    " >"$TMP/rb_frag_verify.sh"
)
if ! grep -qF 'APPLY_ROLLBACK_OK:${REL}' "$TMP/rb_frag_apply.sh" ||
	! grep -qF 'sh "${BAK}/rollback.sh" $_rb_flag' "$TMP/rb_frag_apply.sh" ||
	! grep -qF 'VERIFY_ROLLBACK_OK:${REL}' "$TMP/rb_frag_verify.sh" ||
	[ "$(grep -cF 'sh "${BAK}/rollback.sh"' "$DEPLOY")" -ne 2 ] ||
	[ "$(grep -cF 'sh \"\${BAK}/rollback.sh\"' "$DEPLOY")" -ne 0 ] ||
	[ "$(awk '/^main\(\) \{/{s=NR} s && /^}$/{print NR-s+1; exit}' "$DEPLOY")" -gt 40 ]; then
	_t10_so_ok=0
fi
chmod 755 "$_so_fake/rollback.sh"
: >"$_so_fake/BACKUP_MANIFEST.tsv"
: >"$_so_fake/STAGED_ONLY"
_rc_so_rb=0
REMOTE_ROOT="$_so_box" bash "$DEPLOY" --rollback >"$TMP/out10t_so_none" 2>&1 || _rc_so_rb=$?
_rc_so_dir=0
REMOTE_ROOT="$_so_box" /bin/sh "$_so_fake/rollback.sh" >"$TMP/out10t_so_direct" 2>&1 || _rc_so_dir=$?
if [ "$_rc_so_rb" -ne 1 ] || ! grep -q 'ROLLBACK_NONE_FOUND' "$TMP/out10t_so_none" ||
	[ "$_rc_so_dir" -ne 1 ] || ! grep -q 'staging was never applied' "$TMP/out10t_so_direct" ||
	! matches_repo_core "$V0_REPO"; then
	_t10_so_ok=0
fi
# Pending pointing at a STAGED_ONLY snapshot must be discarded cleanly instead of wedging staging,
# and apply must clear STAGED_ONLY before writing surflare_deploy.pending.
printf '99999999T000000Z-fake-deadbeef\n' >"$_so_box/run/surflare_deploy.pending"
_cap_adv="$TMP/cap10t_adv01"
if ! STUB_CAPTURE_APPLY="$_cap_adv" REMOTE_ROOT="$_so_box" DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" \
	bash "$DEPLOY" --no-restart >"$TMP/out10t_so_pend" 2>&1 ||
	[ -e "$_so_fake" ] || [ -e "$_so_box/run/surflare_deploy.pending" ] ||
	! matches_repo_core "$V1_REPO"; then
	_t10_so_ok=0
fi
if ! python3 - "$_cap_adv" <<'PYEOF'; then
import sys
txt = open(sys.argv[1], encoding="utf-8").read()
i_rm = txt.find('rm -f "${BAK}/STAGED_ONLY"')
i_pend = txt.find('> "${R}/run/surflare_deploy.pending"')
assert i_rm != -1 and i_pend != -1 and i_rm < i_pend, (i_rm, i_pend)
PYEOF
	_t10_so_ok=0
fi
if [ "$(id -u)" -ne 0 ]; then
	chmod 000 "$_so_box/run/surflare_watchdog.bundle_pin"
	_unrd_rc=0
	REMOTE_ROOT="$_so_box" DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V0_REPO" \
		bash "$DEPLOY" --no-restart >"$TMP/out10t_unrd" 2>&1 || _unrd_rc=$?
	chmod 644 "$_so_box/run/surflare_watchdog.bundle_pin" 2>/dev/null || true
	if [ "$_unrd_rc" -eq 0 ] ||
		! grep -q 'FATAL: live unpinned watchdog running' "$TMP/out10t_unrd" ||
		grep -qi 'unbound variable' "$TMP/out10t_unrd" ||
		! matches_repo_core "$V1_REPO"; then
		_t10_so_ok=0
	fi
fi
if ! REMOTE_ROOT="$_so_box" bash "$DEPLOY" --rollback >"$TMP/out10t_so_rb2" 2>&1 ||
	! matches_repo_core "$V0_REPO"; then
	_t10_so_ok=0
fi
# Uncommitted leftover without COMMITTED and without pending must also be ignored by --rollback fallback
mkdir -p "$_so_fake/prev/usr/bin"
(
	# shellcheck disable=SC1090
	. "$DEPLOY"
	_write_rollback_script "$_so_fake/rollback.sh"
)
chmod 755 "$_so_fake/rollback.sh"
: >"$_so_fake/BACKUP_MANIFEST.tsv"
_rc_noc_rb=0
REMOTE_ROOT="$_so_box" bash "$DEPLOY" --rollback >"$TMP/out10t_noc_none" 2>&1 || _rc_noc_rb=$?
if [ "$_rc_noc_rb" -ne 1 ] || ! grep -q 'ROLLBACK_NONE_FOUND' "$TMP/out10t_noc_none"; then
	_t10_so_ok=0
fi
_so_pid=$(cat "$_so_box/run/surflare_watchdog.pid" 2>/dev/null || true)
[ -n "$_so_pid" ] && kill "$_so_pid" 2>/dev/null || true
RROOT="$_so_orig_root"

# Unreaped State: Z zombie PID handling in _remote_live_unpinned_check_sh(), verify() _rb_pid_alive(), and .rb.lock reclaim
_z_info="$TMP/zinfo"
rm -f "$_z_info"
python3 -c 'import pathlib,subprocess,sys,time
p = subprocess.Popen(["/bin/true"])
st = pathlib.Path(f"/proc/{p.pid}/status")
for _ in range(100):
    if st.is_file() and "State:\tZ" in st.read_text(errors="replace"):
        break
    time.sleep(0.02)
pathlib.Path(sys.argv[1]).write_text(f"{p.pid}\n")
time.sleep(60)
' "$_z_info" >/dev/null 2>&1 &
_z_holder=$!
printf '%s\n' "$_z_holder" >>"$TMP/all_daemons.pids"
for _ in $(seq 1 50); do
	[ -s "$_z_info" ] && break
	sleep 0.05
done
_zpid=$(cat "$_z_info" 2>/dev/null || true)
if [ -z "${_zpid:-}" ] || ! kill -0 "$_zpid" 2>/dev/null || ! grep -q '^State:[[:space:]]*Z' "/proc/${_zpid}/status" 2>/dev/null; then
	_t10_zom_ok=0
fi
# Z1: --no-restart treats State: Z zombie pidfile without bundle_pin as not live (succeeds instead of refusing unpinned)
seed_v0_box
_old_z_v0=$(cat "$RROOT/run/surflare_watchdog.pid" 2>/dev/null || true)
[ -n "$_old_z_v0" ] && kill "$_old_z_v0" 2>/dev/null || true
rm -f "$RROOT/run/surflare_watchdog.bundle_pin"
printf '%s\n' "$_zpid" >"$RROOT/run/surflare_watchdog.pid"
if ! DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" bash "$DEPLOY" --no-restart >"$TMP/out10t_z1" 2>&1 ||
	! matches_repo_core "$V1_REPO"; then
	_t10_zom_ok=0
fi
# Z2: verify() _rb_pid_alive() rejects State: Z zombie watchdog PID and triggers honest ROLLBACK VERIFIED (rc=1)
seed_v0_box
V1_ZOM="$TMP/repo_v1_zombie"
rm -rf "$V1_ZOM"
cp -rp "$V1_REPO" "$V1_ZOM"
cat >"$V1_ZOM/router/services/procd/surflare-watchdog" <<EOFZOM
#!/bin/sh
R="\${REMOTE_ROOT:-}"
case "\${1:-}" in
stop)
	[ -f "\${R}/run/surflare_watchdog.pid" ] && kill "\$(cat "\${R}/run/surflare_watchdog.pid" 2>/dev/null || true)" 2>/dev/null || true
	rm -f "\${R}/run/surflare_watchdog.pid" "\${R}/run/surflare_watchdog.bundle_pin"
	;;
start|restart)
	mkdir -p "\${R}/run"
	printf '%s\n' "${_zpid}" >"\${R}/run/surflare_watchdog.pid"
	;;
esac
exit 0
EOFZOM
chmod 755 "$V1_ZOM/router/services/procd/surflare-watchdog"
_z2_rc=0
printf 'y\n' | DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_ZOM" bash "$DEPLOY" >"$TMP/out10t_z2" 2>&1 || _z2_rc=$?
if [ "$_z2_rc" -ne 1 ] || ! grep -q 'ROLLBACK VERIFIED' "$TMP/out10t_z2" || ! matches_repo_core "$V0_REPO" ||
	! ls "$RROOT"/etc/surflare/rollback-*/ROLLED_BACK >/dev/null 2>&1 || ls "$RROOT"/etc/surflare/rollback-*/COMMITTED >/dev/null 2>&1; then
	_t10_zom_ok=0
fi
# Z3: .rb.lock held by unreaped State: Z PID is reclaimed as stale by _rb_pid_alive()
seed_v0_box
if ! DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$V1_REPO" bash "$DEPLOY" --no-restart >"$TMP/out10t_z3_d" 2>&1; then
	_t10_zom_ok=0
fi
_z3_rel=$(cat "$RROOT/etc/surflare/bundle-version" 2>/dev/null || true)
_z3_bak="$RROOT/etc/surflare/rollback-${_z3_rel}"
mkdir -p "$_z3_bak/.rb.lock"
printf '%s\n' "$_zpid" >"$_z3_bak/.rb.lock/pid"
python3 - "$_z3_bak/rollback.sh" <<'PYEOF'
import sys
p = sys.argv[1]
txt = open(p, encoding="utf-8").read()
assert "_vi=0\n" in txt
open(p, "w", encoding="utf-8").write(txt.replace("_vi=0\n", "_vi=29\n", 1))
PYEOF
if ! REMOTE_ROOT="$RROOT" /bin/sh "$_z3_bak/rollback.sh" --no-restart >"$TMP/out10t_z3_rb" 2>&1 ||
	! matches_repo_core "$V0_REPO" || [ -d "$_z3_bak/.rb.lock" ] || [ ! -f "$_z3_bak/ROLLED_BACK" ]; then
	_t10_zom_ok=0
fi
kill "$_z_holder" 2>/dev/null || true
wait "$_z_holder" 2>/dev/null || true

if [ "$_t10_mv_ok" -eq 1 ] && [ "$_t10_so_ok" -eq 1 ] && [ "$_t10_zom_ok" -eq 1 ]; then
	ok "stripped mv fallback, aborted STAGED_ONLY/SIGINT guard, and State: Z zombie exclusions pass"
else
	bad "Case 10t failed (mv=$_t10_mv_ok so=$_t10_so_ok zom=$_t10_zom_ok)"
fi

echo "RESULT: $pass passed, $fail failed"
[ "$fail" -eq 0 ] && [ "$pass" -eq 33 ]
