#!/bin/bash
# Real nft readback and failed-write checks, inside a private network namespace.
set -u
cd "$(dirname "$0")/.." || exit 1
WD="${WD:-surflare_watchdog.sh}"
if [ "${1:-}" != --inner ]; then
	if ! command -v nft >/dev/null || ! command -v unshare >/dev/null ||
		! unshare -Urn true 2>/dev/null; then
		echo "SKIP: nft and a private user/network namespace are required"
		exit 2
	fi
	exec unshare -Urn bash "$0" --inner
fi
# Never execute the inner path in the caller's network namespace.
if [ "$(readlink /proc/self/ns/net)" = "$(readlink /proc/1/ns/net)" ]; then
	echo "FAIL: refusing to change the host network namespace"
	exit 1
fi
TMP=$(mktemp -d) || exit 1
trap 'rm -rf "$TMP"' EXIT
awk '
	/^_SELF_DIAL_TAG=/ {keep = 1}
	/^_dns_local_note_clear\(\) \{/ {last = 1}
	keep {print}
	last && /^}$/ {exit}
' "$WD" >"$TMP/functions"
# shellcheck disable=SC1090
. "$TMP/functions"
_DNS_LOCAL_NOTE="$TMP/dns.note"
_SELF_DIAL_NOTE="$TMP/guard.note"
log() { printf '%s\n' "$*" >>"$TMP/messages"; }
MODE=normal
nft() {
	printf '%s\n' "$*" >>"$TMP/argv"
	case "$MODE:$*" in
	fail-write:*'insert rule'* | fail-write:*'add rule'*)
		echo "Error: Could not process rule: Operation not permitted" >&2
		return 1
		;;
	fail-read:*)
		if [ -f "$TMP/wrote" ] && [[ "$*" == *'list chain'* ]]; then
			return 1
		fi
		;;
	esac
	command nft "$@"
	local rc=$?
	if [ "$rc" -eq 0 ]; then
		case "$*" in *'insert rule'* | *'add rule'*) : >"$TMP/wrote" ;; esac
	fi
	return "$rc"
}
PASS=0
FAIL=0
ok() {
	PASS=$((PASS + 1))
	printf 'PASS: %s\n' "$1"
}
bad() {
	FAIL=$((FAIL + 1))
	printf 'FAIL: %s\n' "$1"
}
reset_chain() {
	command nft delete table inet surflare 2>/dev/null || true
	command nft -f - <<'RULES'
table inet surflare {
	chain output {
		type route hook output priority mangle; policy accept;
		oifname "lo" tcp dport 10800 counter drop comment "watchdog-tproxy-self-dial"
		udp dport 53 counter drop
		tcp dport 53 counter drop
	}
}
RULES
	rm -f "$TMP/wrote" "$_DNS_LOCAL_NOTE" "$_SELF_DIAL_NOTE"
	: >"$TMP/messages"
	: >"$TMP/argv"
}
reset_chain
_ensure_dns_local_bypass
command nft -a list chain inet surflare output >"$TMP/first"
: >"$TMP/argv"
_ensure_dns_local_bypass
if ! grep -Eq '(insert|add|delete) rule' "$TMP/argv" &&
	[ "$(grep -c 'watchdog-dns-local-bypass' "$TMP/first")" -eq 1 ] &&
	[ ! -s "$TMP/messages" ]; then
	ok "a real base-chain listing settles without repeat writes"
else
	bad "the real base-chain listing did not settle"
fi
# Existing accept at the head: DNS still works; failed repair must not remove it.
reset_chain
command nft insert rule inet surflare output fib daddr type local accept comment watchdog-dns-local-bypass
command nft -a list chain inet surflare output >"$TMP/before"
MODE=fail-write _ensure_dns_local_bypass
command nft -a list chain inet surflare output >"$TMP/after"
if cmp -s "$TMP/before" "$TMP/after" && grep -q 'under the guard failed' "$TMP/messages"; then
	ok "failed repair leaves the real old accept byte-identical"
else
	bad "failed repair removed or altered the real old accept"
fi
reset_chain
command nft insert rule inet surflare output fib daddr type local accept comment watchdog-dns-local-bypass
MODE=fail-read _ensure_dns_local_bypass
if ! grep -q 'delete rule' "$TMP/argv" &&
	grep -q 'could not be read after inserting' "$TMP/messages"; then
	ok "failed confirmation does not delete real old rules"
else
	bad "failed confirmation authorized deletion or went unreported"
fi
# No guard: the first rule must not inherit table/hook text from nft's header.
reset_chain
h=$(command nft -a list chain inet surflare output | sed -n '/watchdog-tproxy-self-dial/s/.*# handle //p')
command nft delete rule inet surflare output handle "$h"
_ensure_dns_local_bypass
: >"$TMP/argv"
: >"$TMP/messages"
_ensure_dns_local_bypass
if ! grep -Eq '(insert|add|delete) rule' "$TMP/argv" && [ ! -s "$TMP/messages" ]; then
	ok "a real chain without the guard settles at the head"
else
	bad "the first real rule inherited chain-header text"
fi
printf 'RESULT: %s passed, %s failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq 4 ]
