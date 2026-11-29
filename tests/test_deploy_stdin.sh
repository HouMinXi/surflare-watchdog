#!/usr/bin/env bash
# Regression for stdin draining across bundle deploy: scp/ssh without </dev/null
# or -n inherit the caller's stdin, so a piped 'y\n' answer is drained before the
# restart prompt and set -euo pipefail kills the deploy script, while genuine EOF
# must abort cleanly before mutating any live target.
# Runs scripts/surflare_deploy.sh in bundle mode against a local REMOTE_ROOT
# and real staging/swap/verify flow with ssh/scp stubs enforcing stdin drain
# semantics. Two inline teeth checks strip </dev/null from $SCP_CMD and -n from
# $SSH_CMD in copies to prove both guards are active.
# shellcheck disable=SC2015  # ok/bad idiom
set -u
cd "$(dirname "$0")/.." || exit 1
DEPLOY="scripts/surflare_deploy.sh"
fail=0

ok() { echo "PASS: $1"; }
bad() {
	echo "FAIL: $1"
	fail=1
}

STUB="$(mktemp -d)"
RROOT="$(mktemp -d)"
REPO_COPY="$(mktemp -d)"
LOG="$(mktemp)"
OUT="$(mktemp)"
cleanup() {
	local pid
	if [ -f "$RROOT/run/surflare_watchdog.pid" ]; then
		pid="$(cat "$RROOT/run/surflare_watchdog.pid" 2>/dev/null || true)"
		[ -n "$pid" ] && kill "$pid" 2>/dev/null || true
	fi
	rm -rf "$STUB" "$RROOT" "$REPO_COPY" "$LOG" "$OUT"
}
trap cleanup EXIT
export LOG RROOT

# Copy minimal bundle repo using real installed-files.list + real scripts/zoro-exit/etc,
# replacing init.d/surflare-watchdog with a clean POSIX daemon stub for local REMOTE_ROOT.
mkdir -p "$REPO_COPY/scripts" "$REPO_COPY/router/services/procd" "$REPO_COPY/router/rule"
cp scripts/installed-files.list "$REPO_COPY/scripts/installed-files.list"
cp router/zoro-exit "$REPO_COPY/router/zoro-exit"
cp router/services/procd/surflare-bootlock "$REPO_COPY/router/services/procd/surflare-bootlock"
cp router/rule/hotplug-nftables-20-surflare-lan-tproxy "$REPO_COPY/router/rule/hotplug-nftables-20-surflare-lan-tproxy"
cp router/rule/surflare-lan-tproxy.nft "$REPO_COPY/router/rule/surflare-lan-tproxy.nft"
printf '#!/usr/bin/env bash\nNODE="x"\nTRANSIT="y"\n' >"$REPO_COPY/surflare_watchdog.sh"
cat >"$REPO_COPY/router/services/procd/surflare-watchdog" <<'EOF'
#!/bin/sh
R="${REMOTE_ROOT:-}"
case "${1:-}" in
restart | start)
	if [ -f "${R}/run/surflare_watchdog.pid" ]; then
		_old=$(cat "${R}/run/surflare_watchdog.pid" 2>/dev/null || true)
		[ -n "$_old" ] && kill "$_old" 2>/dev/null || true
	fi
	mkdir -p "${R}/run"
	sleep 60 </dev/null >/dev/null 2>&1 &
	printf '%s\n' "$!" >"${R}/run/surflare_watchdog.pid"
	[ -n "${LOG:-}" ] && echo "RESTART" >>"$LOG"
	;;
esac
exit 0
EOF
chmod 755 "$REPO_COPY/surflare_watchdog.sh" "$REPO_COPY/router/services/procd/surflare-watchdog"

seed_remote() {
	rm -rf "${RROOT:?}/usr" "${RROOT:?}/etc" "${RROOT:?}/run" "${RROOT:?}/tmp"
	mkdir -p "$RROOT/usr/local/sbin" "$RROOT/usr/bin" "$RROOT/etc/init.d" \
		"$RROOT/etc/hotplug.d/nftables" "$RROOT/etc/surflare" "$RROOT/run" "$RROOT/tmp"
	printf '#!/usr/bin/env bash\nNODE="x"\nTRANSIT="y"\necho v0\n' >"$RROOT/usr/local/sbin/surflare_watchdog.sh"
	printf '#!/bin/sh\necho old-zoro\n' >"$RROOT/usr/bin/zoro-exit"
	cp "$REPO_COPY/router/services/procd/surflare-watchdog" "$RROOT/etc/init.d/surflare-watchdog"
	cp router/services/procd/surflare-bootlock "$RROOT/etc/init.d/surflare-bootlock"
	cp router/rule/hotplug-nftables-20-surflare-lan-tproxy "$RROOT/etc/hotplug.d/nftables/20-surflare-lan-tproxy"
	cp router/rule/surflare-lan-tproxy.nft "$RROOT/etc/surflare-lan-tproxy.nft"
	chmod 755 "$RROOT/usr/local/sbin/surflare_watchdog.sh" "$RROOT/usr/bin/zoro-exit" "$RROOT/etc/init.d/surflare-watchdog"
}

cat >"$STUB/scp" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null 2>&1 || true
echo "SCP $*" >>"$LOG"
src="$1"
dst="${2#*:}"
mkdir -p "$(dirname "$dst")"
cp "$src" "$dst"
EOF

cat >"$STUB/ssh" <<'EOF'
#!/usr/bin/env bash
if [ "${1:-}" = "-n" ]; then shift; else cat >/dev/null 2>&1 || true; fi
host="$1"
shift
echo "SSH $host $*" >>"$LOG"
exec /bin/sh -c "$1"
EOF
chmod 755 "$STUB/scp" "$STUB/ssh"
export SSH_CMD="$STUB/ssh"
export SCP_CMD="$STUB/scp"
export REMOTE_ROOT="$RROOT"

# Case 1: piped 'y' survives scp and ssh probes and drives bundle install + restart.
seed_remote
: >"$LOG"
printf 'y\n' | DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$REPO_COPY" \
	bash "$DEPLOY" >"$OUT" 2>&1
rc=$?
if [ "$rc" -eq 0 ] && grep -q '^RESTART$' "$LOG" && grep -q 'Deploy OK' "$OUT"; then
	ok "piped answer reaches restart prompt in bundle mode (rc=$rc)"
else
	bad "piped answer lost in bundle mode: rc=$rc restart=$(grep -c '^RESTART$' "$LOG") out=[$(tail -3 "$OUT")]"
fi

# Case 2: genuine EOF aborts cleanly before mutating any live file and cleans stage.
seed_remote
v0_sum=$(sha256sum "$RROOT/usr/local/sbin/surflare_watchdog.sh" | cut -d' ' -f1)
: >"$LOG"
DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$REPO_COPY" \
	bash "$DEPLOY" </dev/null >"$OUT" 2>&1
rc=$?
after_sum=$(sha256sum "$RROOT/usr/local/sbin/surflare_watchdog.sh" | cut -d' ' -f1)
if [ "$rc" -eq 0 ] && grep -q 'Aborted by user' "$OUT" &&
	! grep -q '^RESTART$' "$LOG" && [ "$v0_sum" = "$after_sum" ]; then
	ok "EOF degrades to clean pre-swap abort leaving live target untouched (rc=$rc)"
else
	bad "EOF abort broken: rc=$rc aborted=$(grep -c 'Aborted by user' "$OUT") restart=$(grep -c '^RESTART$' "$LOG")"
fi

# Teeth 1: strip </dev/null from $SCP_CMD line in a COPY -> Case 1 loses answer.
NEUT="$(mktemp --suffix=.sh)"
if python3 - "$DEPLOY" "$NEUT" <<'PYEOF'; then
import sys
src, dst = sys.argv[1], sys.argv[2]
text = open(src, encoding="utf-8").read()
needle = '"${N100}:${_remote_stage_tgz}" </dev/null'
assert needle in text, "scp stdin redirect not found; injection target drifted"
open(dst, "w", encoding="utf-8").write(text.replace(needle, '"${N100}:${_remote_stage_tgz}"', 1))
PYEOF
	:
else
	bad "scp injection copy generation failed"
fi
if [ ! -s "$NEUT" ]; then
	bad "scp injection copy empty or missing"
else
	seed_remote
	: >"$LOG"
	printf 'y\n' | DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$REPO_COPY" \
		bash "$NEUT" >"$OUT" 2>&1 || true
	if grep -q '^RESTART$' "$LOG"; then
		bad "neutered scp redirect still preserves stdin; injection ineffective"
	elif grep -q 'Aborted by user' "$OUT"; then
		ok "injection (scp redirect neutered) drains piped answer before prompt -- teeth proven"
	else
		bad "scp injection failed unexpectedly without hitting EOF prompt: $(tail -2 "$OUT")"
	fi
fi
rm -f "$NEUT"

# Teeth 2: strip -n from cfg-probe $SSH_CMD in a COPY -> Case 1 loses answer earlier.
NEUT="$(mktemp --suffix=.sh)"
if python3 - "$DEPLOY" "$NEUT" <<'PYEOF'; then
import sys
src, dst = sys.argv[1], sys.argv[2]
text = open(src, encoding="utf-8").read()
needle = '"$SSH_CMD" -n "$N100" "{ grep -m1'
assert needle in text, "cfg ssh -n not found; injection target drifted"
open(dst, "w", encoding="utf-8").write(text.replace(needle, '"$SSH_CMD" "$N100" "{ grep -m1', 1))
PYEOF
	:
else
	bad "ssh -n injection copy generation failed"
fi
if [ ! -s "$NEUT" ]; then
	bad "ssh -n injection copy empty or missing"
else
	seed_remote
	: >"$LOG"
	printf 'y\n' | DEPLOY_WAIT=1 DEPLOY_CONFIRM_TIMEOUT=10 DEPLOY_REPO="$REPO_COPY" \
		bash "$NEUT" >"$OUT" 2>&1 || true
	if grep -q '^RESTART$' "$LOG"; then
		bad "cfg ssh without -n still preserves stdin; injection ineffective"
	elif grep -q 'Aborted by user' "$OUT"; then
		ok "injection (cfg ssh -n stripped) drains piped answer before prompt -- teeth proven"
	else
		bad "ssh -n injection failed unexpectedly without hitting EOF prompt: $(tail -2 "$OUT")"
	fi
fi
rm -f "$NEUT"

bash -n "$DEPLOY" && ok "bash -n deploy" || bad "bash -n deploy"

exit "$fail"
