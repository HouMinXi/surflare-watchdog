#!/bin/bash
# Host-side guard: DNS a local process sends to this router must reach dnsmasq,
# not the tproxy inbound.
#
# The chain marks DNS packets and a tproxied connection is forwarded to its
# original destination -- here the router itself -- so the query is never
# answered.  Measured on live before the fix: 127.0.0.1:53 and the LAN address
# answered 0 of 5 probes while ::1 answered 5 of 5, and every getaddrinfo on the
# router paid the dead-server timeout first.
#
# The production functions are extracted, never copied, and driven against a
# stub that models what nft really does: `insert rule ... position H` lands
# ahead of the rule carrying handle H, `-a` decides whether handles appear, and
# string values (oifname, comment) come back quoted.  Position is checked by
# reading the chain back: the first version of this change grepped for its own
# name and stayed green while the rule was never inserted at all.
set -u
cd "$(dirname "$0")/.." || exit 1
WD="${WD:-surflare_watchdog.sh}"

PASS=0
FAIL=0
ok() {
	PASS=$((PASS + 1))
	echo "PASS: $1"
}
bad() {
	FAIL=$((FAIL + 1))
	echo "FAIL: $1"
}

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

extract() {
	awk -v fn="$1" -v start="$2" '
		$0 ~ start { keep = 1 }
		keep && index($0, fn "() {") == 1 { inside = 1 }
		keep { print }
		inside && /^}$/ { exit }
	' "$WD"
}

# The bypass delegates removal to the self-dial helper, reports through its own
# latch, and recognises DNS rules through a predicate, so all of that comes out
# of production as well: a stub here would let the shipped code drift away from
# what the test believes it does.
{
	# The bypass has to know the guard's tag to sit under it, so that line comes
	# out of the script as well; a hard-coded copy here would let a rename turn
	# the placement silently back into a head insert.
	grep -m1 '^_SELF_DIAL_TAG=' "$WD"
	extract _self_dial_delete_tagged '^_SELF_DIAL_TAG='
	# One run from the tag through the last of the bypass family: they are
	# contiguous in the script, and a per-function extract would re-print every
	# definition in between.
	extract _dns_local_note_clear '^_DNS_LOCAL_TAG='
} >"$TMP/funcs.sh"

# Every helper the bypass calls is named here: one left out of the extraction
# dies as `command not found` and the suite still reports green, which is how a
# dead call site passed the first two rounds of this change.
if grep -q '^_ensure_dns_local_bypass() {' "$TMP/funcs.sh" &&
	grep -q '^_self_dial_delete_tagged() {' "$TMP/funcs.sh" &&
	grep -q '^_rule_index_of_comment() {' "$TMP/funcs.sh" &&
	grep -q '^_first_dns_rule_index() {' "$TMP/funcs.sh" &&
	grep -q '^_rule_at_index() {' "$TMP/funcs.sh" &&
	grep -q '^_logical_rules() {' "$TMP/funcs.sh" &&
	grep -q '^_dns_local_note_clear() {' "$TMP/funcs.sh" &&
	grep -q '^_dns_local_report() {' "$TMP/funcs.sh" &&
	grep -q '^_dns_selects_rule() {' "$TMP/funcs.sh"; then
	echo "extracted production functions from $WD ($(wc -l <"$TMP/funcs.sh") lines)"
else
	echo "FAIL: could not extract the production functions from $WD"
	echo "RESULT: 0 passed, 1 failed"
	exit 1
fi
# What must come out of production, exactly: a function that appears here without
# being on this list means an anchor moved and the extraction swallowed something
# else, which is how a stub once shadowed the real body.
declared=$(
	echo _self_dial_note_read
	echo _self_dial_note_set
	echo _self_dial_note_clear
	echo _self_dial_report
	echo _self_dial_delete_tagged
	echo _ensure_dns_local_bypass
	echo _dns_selects_rule
	echo _first_dns_rule_index
	echo _rule_index_of_comment
	echo _rule_at_index
	echo _logical_rules
	echo _dns_local_report
	echo _dns_local_note_clear
)
extracted=$(grep -o '^_[a-z_]*() {' "$TMP/funcs.sh" | sed 's/() {//; s/ *$//' | sort)
if [ "$extracted" != "$(printf '%s\n' "$declared" | sort)" ]; then
	echo "FAIL: the extraction does not match the declared helpers [extracted=$(printf '%s ' $extracted)]"
	echo "RESULT: 0 passed, 1 failed"
	exit 1
fi
# shellcheck disable=SC1090
. "$TMP/funcs.sh"

TAG="$(sed -n 's/^_DNS_LOCAL_TAG="\(.*\)"$/\1/p' "$TMP/funcs.sh")"
if [ -z "$TAG" ]; then
	echo "FAIL: no tag in the extracted source"
	echo "RESULT: 0 passed, 1 failed"
	exit 1
fi

# --- stub ---------------------------------------------------------------
RULES_FILE="$TMP/rules.txt"
ARGV_FILE="$TMP/argv.txt"
LOG_FILE="$TMP/log.txt"
: >"$ARGV_FILE"
: >"$LOG_FILE"
_DNS_LOCAL_NOTE="$TMP/note"
log() { printf '%s\n' "$*" >>"$LOG_FILE"; }
_self_dial_report() { printf 'GUARD-REPORT:%s\n' "$1" >>"$LOG_FILE"; }

render_insert() {
	local out="" tok prev="" handle skip
	# The chain stores the rule, not the command: nft's verb, the table, the chain
	# and the position argument are not part of what a listing shows.  Rendering the
	# argv made every fixture line start with `insert rule`, which is not a shape any
	# real listing can produce.
	skip=1
	set -- "$@"
	while [ "$skip" -le 5 ]; do
		shift
		skip=$((skip + 1))
	done
	if [ "${1:-}" = "position" ]; then shift 2; fi
	for tok in "$@"; do
		case "$prev" in
		comment) out="$out \"$tok\"" ;;
		*) out="$out $tok" ;;
		esac
		prev="$tok"
	done
	handle=$(($(sed -n 's/.*# handle \([0-9]*\)$/\1/p' "$RULES_FILE" 2>/dev/null | sort -n | tail -1 || echo 0) + 1))
	printf '%s # handle %s\n' "${out# }" "$handle"
}

nft() {
	printf '%s\n' "$*" >>"$ARGV_FILE"
	case "$*" in
	*"list chain inet surflare output"*)
		if [ "${NFT_LIST_FAIL_AFTER_DELETE:-0}" -eq 1 ] && [ -f "$TMP/deleted" ]; then
			echo "Error: No such file or directory" >&2
			return 1
		fi
		if [ "${NFT_LIST_FAIL_AFTER_INSERT:-0}" -eq 1 ] && [ -f "$TMP/inserted" ]; then
			echo "Error: Could not process rule: Operation not permitted" >&2
			return 1
		fi
		if [ "${NFT_CHAIN:-1}" -eq 0 ]; then
			echo "Error: No such file or directory" >&2
			return 1
		fi
		printf 'table inet surflare {\n	chain output { # handle 1\n		type route hook output priority mangle; policy accept;\n'
		if [ -n "${NFT_WRAP_MATCH:-}" ]; then
			# The same wrap for any rule a case names: nft breaks a long rule and puts
			# the handle on the last line, so every reader has to join it back.
			awk -v m="$NFT_WRAP_MATCH" 'index($0, m) && !done {
				h = $0
				sub(/ # handle [0-9]+$/, "", h)
				n = split(h, parts, " ")
				cut = (n > 4 ? n - 3 : 1)
				head = "\t\t"
				for (i = 1; i <= cut; i++) head = head parts[i] " "
				tail = "\t\t"
				for (i = cut + 1; i <= n; i++) tail = tail parts[i] " "
				print head
				print tail "# handle " substr($0, length(h) + 11)
				done = 1
				next
			} { print }' "$RULES_FILE"
		elif [ "${NFT_WRAP_AFTER_GUARD:-0}" -eq 1 ]; then
			# One rule over two lines, the way nft renders a long one: the handle is on
			# the continuation line, not on the line that starts the rule.
			awk 'NR == 2 {
				h = $0
				sub(/ # handle [0-9]+$/, "", h)
				split(h, parts, " ")
				print parts[1] " " parts[2] " " parts[3] " " parts[4]
				print "\t\t" parts[5] " " parts[6] " " parts[7] " " parts[8] " " parts[9] " # handle " substr($0, length(h) + 11)
				next
			} { print }' "$RULES_FILE"
		else
			cat "$RULES_FILE"
		fi
		printf '	}\n}\n'
		return 0
		;;
	*"insert rule"*)
		local pos line
		# Switches for the cases that need nft to misbehave in one specific way, so
		# they do not have to replace this whole stub and then forget to put it back.
		case "${NFT_INSERT_APPEND:-0}${NFT_INSERT_HEAD:-0}" in
		10)
			render_insert "$@" >>"$RULES_FILE"
			return 0
			;;
		01)
			{
				render_insert "$@"
				cat "$RULES_FILE"
			} >"$RULES_FILE.new"
			mv "$RULES_FILE.new" "$RULES_FILE"
			return 0
			;;
		esac
		if [ "${NFT_INSERT_VANISH:-0}" -eq 1 ]; then
			return 0
		fi
		if [ "${NFT_INSERT_STDERR:-0}" -eq 1 ]; then
			echo "Warning: something on stderr, exit status 0" >&2
		fi
		if [ "${NFT_INSERT_SILENT:-0}" -eq 1 ]; then
			return 1
		fi
		if [ "${NFT_INSERT_FAIL:-0}" -eq 1 ]; then
			echo "Error: Could not process rule: Operation not permitted" >&2
			return 1
		fi
		pos=$(printf '%s' "$*" | sed -n 's/.*position \([0-9]*\).*/\1/p')
		line=$(render_insert "$@")
		if [ -n "$pos" ]; then
			awk -v want="$pos" -v new="$line" '
				done_ins { print; next }
				$0 ~ ("# handle " want "$") { print new; done_ins = 1; print; next }
				{ print }
			' "$RULES_FILE" >"$RULES_FILE.new"
			if ! grep -qF "$line" "$RULES_FILE.new"; then
				rm -f "$RULES_FILE.new"
				echo "Error: Could not process rule: No such file or directory" >&2
				return 1
			fi
			mv "$RULES_FILE.new" "$RULES_FILE"
		else
			# No position: nft prepends.
			{
				printf '%s\n' "$line"
				cat "$RULES_FILE"
			} >"$RULES_FILE.new"
			mv "$RULES_FILE.new" "$RULES_FILE"
		fi
		: >"$TMP/inserted"
		return 0
		;;
	*"add rule"*)
		if [ "${NFT_INSERT_SILENT:-0}" -eq 1 ]; then
			return 1
		fi
		if [ "${NFT_INSERT_FAIL:-0}" -eq 1 ]; then
			echo "Error: Could not process rule: Operation not permitted" >&2
			return 1
		fi
		# Appending: nft puts the rule at the end of the chain.
		render_insert "$@" >>"$RULES_FILE"
		: >"$TMP/inserted"
		return 0
		;;
	*"delete rule"*)
		local h
		if [ "${NFT_DELETE_FAIL:-0}" -eq 1 ]; then
			echo "Error: Could not process rule: Operation not permitted" >&2
			return 1
		fi
		h=$(printf '%s' "$*" | sed -n 's/.*handle \([0-9]*\).*/\1/p')
		if [ -n "$h" ]; then
			grep -v "# handle $h\$" "$RULES_FILE" >"$RULES_FILE.new" 2>/dev/null || :
			mv "$RULES_FILE.new" "$RULES_FILE"
		fi
		: >"$TMP/deleted"
		return 0
		;;
	esac
	return 0
}

# A chain shaped like the live one: the guard first, then the proxy's DNS
# rules, then the rest.  Handles are arbitrary but unique, as nft hands them out.
seed_chain() {
	cat >"$RULES_FILE" <<'EOF'
oifname "lo" tcp dport 10800 counter packets 0 bytes 0 drop comment "watchdog-tproxy-self-dial" # handle 32
ip daddr @cn_output accept # handle 20
meta mark 0x000000ff accept # handle 4
meta nfproto ipv4 udp dport 53 meta mark set 0x00000002 accept comment "zoro-exit" # handle 26
meta nfproto ipv4 tcp dport 53 meta mark set 0x00000002 accept comment "zoro-exit" # handle 27
tcp dport 53 meta mark set 0x00000001 accept # handle 6
udp dport 53 meta mark set 0x00000001 accept # handle 7
meta l4proto { tcp, udp } meta mark set 0x00000001 accept # handle 9
EOF
	: >"$ARGV_FILE"
	: >"$LOG_FILE"
	rm -f "$_DNS_LOCAL_NOTE" "$TMP/deleted" "$TMP/inserted"
}

line_of_tag() { grep -n "comment \"$TAG\"" "$RULES_FILE" | head -1 | cut -d: -f1; }
count_tag() { grep -c "comment \"$TAG\"" "$RULES_FILE" || true; }
# Both oracles are the production functions, run over the same listing the daemon
# reads.  A copy of the anchor logic here would agree with itself while the
# shipped code drifted, and the placement cases below would stay green.
listing_tag_line() { _rule_index_of_comment "$(nft -a list chain inet surflare output)" "$TAG"; }
listing_dns_line() { _first_dns_rule_index "$(nft -a list chain inet surflare output)"; }

# --- 1: absent, and it must end up ahead of the DNS rules ---------------
seed_chain
_ensure_dns_local_bypass
t=$(listing_tag_line)
d=$(listing_dns_line)
if [ -n "$t" ] && [ "$d" -gt 0 ] && [ "$t" -lt "$d" ] &&
	grep -q 'fib daddr type local accept' "$RULES_FILE"; then
	ok "the local-destination accept is inserted ahead of the DNS rules"
else
	bad "no usable local-destination accept was inserted [tag_line=${t:-none} dns_line=$d]"
fi

# --- 1a: a rule wrapped after the guard still anchors the insert --------
# nft can render one rule over several lines, and only the last carries the handle.
# Reading a single line made that look like "the guard is last" and appended the
# accept below the DNS marks.
seed_chain
_ensure_dns_local_bypass
grep -v "comment \"$TAG\"" "$RULES_FILE" >"$RULES_FILE.new"
mv "$RULES_FILE.new" "$RULES_FILE"
NFT_WRAP_AFTER_GUARD=1 _ensure_dns_local_bypass
t=$(line_of_tag)
guard_line=$(grep -n 'watchdog-tproxy-self-dial' "$RULES_FILE" | cut -d: -f1)
if [ -n "$t" ] && [ "$t" -eq $((guard_line + 1)) ]; then
	ok "a wrapped rule after the guard still anchors the accept under it"
else
	bad "a wrapped rule made the accept land elsewhere [tag_line=${t:-none} guard_line=${guard_line:-none} rules=$(tr '\n' '|' <"$RULES_FILE")]"
fi

# --- 1b: the inserted rule is the selector dnsmasq needs, exactly ------
# A narrower insert (`ip saddr 127.0.0.1 fib daddr type local accept`) would
# recreate the delivered symptom for LAN-sourced and IPv6 queries while every
# verdict case above stayed green, so the rule text itself is asserted.
if grep -Eq '^fib daddr type local accept comment "'"$TAG"'" # handle [0-9]+$' "$RULES_FILE"; then
	ok "the accept is inserted with the selector the reader and the symptom need"
else
	bad "the inserted rule is not the expected selector [rules=$(tr '\n' '|' <"$RULES_FILE")]"
fi

# --- 1c: a prefixed matcher carrying our tag is not ours ----------------
# The body test is anchored, so `iifname "br-lan" fib daddr type local accept`
# with our tag is a different rule and must be replaced.
seed_chain
_ensure_dns_local_bypass
sed -i "s/^fib daddr type local accept/iifname \"br-lan\" fib daddr type local accept/" "$RULES_FILE"
_ensure_dns_local_bypass
if [ "$(count_tag)" -eq 1 ] && grep -Eq '^fib daddr type local accept comment "'"$TAG"'"' "$RULES_FILE"; then
	ok "a tagged copy with a prefix matcher is replaced, not adopted"
else
	bad "a tagged copy with a prefix matcher was adopted [rules=$(tr '\n' '|' <"$RULES_FILE")]"
fi

# --- 1d: a duplicate of the right rule is removed, not left in place ----
seed_chain
_ensure_dns_local_bypass
# Below the accept, not above it: above, the guard-ordering clause would catch the
# duplicate and the count clause would never be the reason it is removed.
{
	cat "$RULES_FILE"
	printf 'fib daddr type local accept comment "%s" # handle 98\n' "$TAG"
} >"$RULES_FILE.new"
mv "$RULES_FILE.new" "$RULES_FILE"
_ensure_dns_local_bypass
if [ "$(count_tag)" -eq 1 ]; then
	ok "a second copy of the right rule is removed"
else
	bad "the duplicate was left in the chain [copies=$(count_tag)]"
fi

# --- 2: idempotent ------------------------------------------------------
: >"$ARGV_FILE"
_ensure_dns_local_bypass
_ensure_dns_local_bypass
if [ "$(count_tag)" -eq 1 ] && ! grep -q 'insert rule' "$ARGV_FILE"; then
	ok "a second and third pass add no copy and no write"
else
	bad "repeated passes churned the chain [copies=$(count_tag) argv=$(tr '\n' ' ' <"$ARGV_FILE")]"
fi

# --- 3: the predicate classifies rule shapes ----------------------------
# This is the case that bites a substring matcher: `udp dport 5353` contains
# `53` and must not count as DNS, while a set or the portless catch-all must.
_pred_bad=0
_pred_rows=0
while IFS='|' read -r want rule; do
	_pred_rows=$((_pred_rows + 1))
	[ -n "$rule" ] || continue
	if _dns_selects_rule "$rule"; then got=yes; else got=no; fi
	if [ "$got" != "$want" ]; then
		bad "the DNS predicate said $got for '$rule'"
		_pred_bad=1
	fi
done <<'EOF'
yes|meta nfproto ipv4 udp dport 53 meta mark set 0x00000002 accept comment "zoro-exit"
no|udp dport 5353 accept
no|iifname "br-lan" tcp dport 10800 counter accept
yes|tcp dport { 53, 853 } accept
no|udp dport { 5353, 853 } accept
yes|meta l4proto { tcp, udp } meta mark set 0x00000001 accept
no|ip daddr @cn_output accept
yes|meta nfproto ipv4 udp dport 53 meta mark set 0x00000002 accept comment "dport { 853, 5353 }"
no|ip daddr @cn_output accept comment "udp dport 53 accept"
yes|meta l4proto { udp, tcp } meta mark set 0x00000001 accept
yes|tcp dport @dns_ports accept
yes|udp dport 53 accept
EOF
[ "$_pred_bad" -eq 0 ] && [ "$_pred_rows" -eq 12 ] && ok "the DNS predicate classifies twelve rule shapes, including the 5353 superstring and two comment traps"

# --- 4: a copy that drifted below the DNS rules is pulled back ---------
# The copy is moved to the end of the chain, so it really does sit behind the
# mark rules and the only thing that brings it back is the ordering clause of the
# steady-state test.  Leaving it directly under the guard made the repair a net
# no-op and the case stayed green with that clause deleted.
seed_chain
_ensure_dns_local_bypass
{
	grep -v "comment \"$TAG\"" "$RULES_FILE"
	grep "comment \"$TAG\"" "$RULES_FILE"
} >"$RULES_FILE.new"
mv "$RULES_FILE.new" "$RULES_FILE"
trap_line=$(grep -n 'udp dport 53' "$RULES_FILE" | head -1 | cut -d: -f1)
if [ "$(line_of_tag)" -gt "$trap_line" ]; then
	_ensure_dns_local_bypass
	t=$(line_of_tag)
	guard_line=$(grep -n 'watchdog-tproxy-self-dial' "$RULES_FILE" | cut -d: -f1)
	if [ -n "$t" ] && [ "$t" -eq $((guard_line + 1)) ] && [ "$(count_tag)" -eq 1 ]; then
		ok "a copy that ended up behind a DNS rule is moved back under the guard, not duplicated"
	else
		bad "the drifted copy was not moved [tag_line=${t:-none} trap_line=$trap_line copies=$(count_tag)]"
	fi
else
	bad "fixture did not place the copy behind a DNS rule"
fi

# --- 5: a set-spelled DNS rule below the accept leaves the chain alone --
seed_chain
sed -i '3i tcp dport { 53, 853 } accept # handle 78' "$RULES_FILE"
trap_line=$(grep -n 'accept # handle 78' "$RULES_FILE" | cut -d: -f1)
_ensure_dns_local_bypass
t=$(line_of_tag)
: >"$ARGV_FILE"
_ensure_dns_local_bypass
if [ -n "$t" ] && [ "$t" -lt "$trap_line" ] && ! grep -q 'insert rule' "$ARGV_FILE" &&
	! grep -q 'WARN' "$LOG_FILE"; then
	ok "a set-spelled DNS rule below the accept changes neither the warning nor the write count"
else
	bad "a set-spelled DNS rule below the accept disturbed the steady state [tag_line=${t:-none} argv=$(tr '\n' ' ' <"$ARGV_FILE") log=$(tr '\n' ' ' <"$LOG_FILE")]"
fi

# --- 6: the portless catch-all below the accept leaves the chain alone --
seed_chain
sed -i '3i meta l4proto { tcp, udp } meta mark set 0x00000001 accept # handle 79' "$RULES_FILE"
trap_line=$(grep -n 'accept # handle 79' "$RULES_FILE" | cut -d: -f1)
_ensure_dns_local_bypass
t=$(line_of_tag)
: >"$ARGV_FILE"
_ensure_dns_local_bypass
if [ -n "$t" ] && [ "$t" -lt "$trap_line" ] && ! grep -q 'insert rule' "$ARGV_FILE" &&
	! grep -q 'WARN' "$LOG_FILE"; then
	ok "the portless catch-all below the accept changes neither the warning nor the write count"
else
	bad "the portless catch-all below the accept disturbed the steady state [tag_line=${t:-none} argv=$(tr '\n' ' ' <"$ARGV_FILE") log=$(tr '\n' ' ' <"$LOG_FILE")]"
fi

# --- 7: an unreadable chain is not a fault -----------------------------
seed_chain
before=$(wc -l <"$RULES_FILE")
: >"$ARGV_FILE"
NFT_CHAIN=0 _ensure_dns_local_bypass
rc=$?
if [ "$rc" -eq 0 ] && [ "$before" -eq "$(wc -l <"$RULES_FILE")" ]; then
	ok "an unreadable chain is skipped without touching it"
else
	bad "an unreadable chain was treated as a fault [rc=$rc]"
fi

# --- 8: the accept sits directly under the guard -----------------------
seed_chain
_ensure_dns_local_bypass
t=$(line_of_tag)
guard_line=$(grep -n 'watchdog-tproxy-self-dial' "$RULES_FILE" | cut -d: -f1)
if [ -n "$t" ] && [ "$t" -eq $((guard_line + 1)) ]; then
	ok "the accept is inserted directly under the self-dial guard"
else
	bad "the accept did not land under the guard [tag_line=${t:-none} guard_line=${guard_line:-none}]"
fi

# --- 11: a chain with no DNS rule at all is steady, not drifted --------
seed_chain
grep -v 'dport 53' "$RULES_FILE" | grep -v 'l4proto { tcp, udp }' >"$RULES_FILE.new"
mv "$RULES_FILE.new" "$RULES_FILE"
_ensure_dns_local_bypass
: >"$ARGV_FILE"
: >"$LOG_FILE"
_ensure_dns_local_bypass
if ! grep -q 'insert rule\|delete rule' "$ARGV_FILE" && ! grep -q 'WARN' "$LOG_FILE"; then
	ok "a chain that selects no DNS is steady: no rewrite and no warning"
else
	bad "a chain with no DNS rule was treated as drift [argv=$(tr '\n' ' ' <"$ARGV_FILE") log=$(tr '\n' ' ' <"$LOG_FILE")]"
fi

# --- 12: an accept above the guard is moved back under it ---------------
seed_chain
_ensure_dns_local_bypass
# Move our rule above the guard, as a head insert by someone else would.
{
	printf 'fib daddr type local accept comment "%s" # handle 90\n' "$TAG"
	grep -v "comment \"$TAG\"" "$RULES_FILE"
} >"$RULES_FILE.new"
mv "$RULES_FILE.new" "$RULES_FILE"
: >"$LOG_FILE"
_ensure_dns_local_bypass
t=$(line_of_tag)
guard_line=$(grep -n 'watchdog-tproxy-self-dial' "$RULES_FILE" | cut -d: -f1)
if [ -n "$t" ] && [ "$t" -gt "$guard_line" ]; then
	ok "an accept that ended up above the guard is moved back under it"
else
	bad "an accept above the guard was left there [tag_line=${t:-none} guard_line=${guard_line:-none}]"
fi

# --- 9: the hook really applies it, on a rebuilt and on a healthy chain -
awk -v fn=_patch_surflare_self_dial_guard '
	/^_SELF_DIAL_TAG=/ { keep = 1 }
	keep && index($0, fn "() {") == 1 { inside = 1 }
	keep { print }
	inside && /^}$/ { exit }
' "$WD" >"$TMP/hook.sh"
if ! grep -q '^_patch_surflare_self_dial_guard() {' "$TMP/hook.sh"; then
	bad "could not extract the rebuild hook from $WD"
else
	# shellcheck disable=SC1090
	. "$TMP/hook.sh"
	# Sourcing the hook brings production's own reporter with it, so the stub goes
	# back on immediately: the "reported as the guard, not as us" cases read that
	# marker, and a harness whose marker changes with case order is not a harness.
	_self_dial_report() { printf 'GUARD-REPORT:%s\n' "$1" >>"$LOG_FILE"; }
	_self_dial_note_clear() { :; }
	seed_chain
	# Rebuilt chain: the guard is gone, the marks are back.
	grep -v 'watchdog-tproxy-self-dial' "$RULES_FILE" >"$RULES_FILE.new"
	mv "$RULES_FILE.new" "$RULES_FILE"
	: >"$ARGV_FILE"
	_patch_surflare_self_dial_guard
	t=$(listing_tag_line)
	d=$(listing_dns_line)
	if [ -n "$t" ] && [ -n "$d" ] && [ "$t" -lt "$d" ] &&
		grep -q 'watchdog-tproxy-self-dial' "$RULES_FILE"; then
		ok "a rebuilt chain comes back with the bypass ahead of the DNS rules and the guard back"
	else
		bad "the rebuild hook left the chain without the bypass [tag_line=${t:-none} dns_line=${d:-none}]"
	fi
	: >"$ARGV_FILE"
	_patch_surflare_self_dial_guard
	if [ "$(count_tag)" -eq 1 ] && [ "$(grep -c 'fib daddr type local accept' "$ARGV_FILE")" -eq 0 ]; then
		ok "a healthy tick adds no second bypass"
	else
		bad "the healthy tick churned the bypass [copies=$(count_tag) argv=$(tr '\n' ' ' <"$ARGV_FILE")]"
	fi
	# ...and it calls the bypass while doing so.  A call moved below an early
	# return runs only when the guard is being rebuilt, which is exactly the shape
	# the first version of this fix shipped: correct on a rebuild, dead in steady
	# state, and green in every case above.
	calls=0
	bypass_saved=$(declare -f _ensure_dns_local_bypass)
	eval "$(printf '%s\n' "$bypass_saved" | sed '1s/^_ensure_dns_local_bypass/_dns_orig/')"
	# The production function takes no arguments, so nothing is forwarded: a
	# wrapper that passes "$@" for nobody is a shellcheck warning and a lie.
	_ensure_dns_local_bypass() {
		calls=$((calls + 1))
		_dns_orig
	}
	_patch_surflare_self_dial_guard
	eval "$bypass_saved"
	if [ "$calls" -eq 1 ]; then
		ok "the rebuild hook calls the bypass on a healthy pass, not only when it rebuilds"
	else
		bad "the hook skipped the bypass on a healthy pass [calls=$calls]"
	fi
fi

# --- 10: a failed insert reports once per cause ------------------------
seed_chain
# A stub whose writes fail the way a broken nft would.  The real one is put back
# afterwards: leaving this in place silently turned every later case into a
# "nft is broken" run, and they passed anyway.
nft_working=$(declare -f nft)
# The marker the attribution cases read has to mean something, so it is pinned
# here first; the log is cleared straight after, or this line would sit in the
# evidence the cases below assert on.
_self_dial_report marker-probe "probe"
if grep -q 'GUARD-REPORT:marker-probe' "$LOG_FILE"; then
	ok "the guard's reporter writes the marker the attribution cases read"
else
	bad "the guard's reporter did not write its marker, so the attribution cases prove nothing"
fi
: >"$LOG_FILE"
nft() {
	printf '%s\n' "$*" >>"$ARGV_FILE"
	case "$*" in
	*"list chain inet surflare output"*)
		printf 'table inet surflare {\n	chain output { # handle 1\n		type route hook output priority mangle; policy accept;\n'
		cat "$RULES_FILE"
		;;
	*)
		echo "Error: Could not process rule" >&2
		return 1
		;;
	esac
}
_ensure_dns_local_bypass
_ensure_dns_local_bypass
reports=$(grep -c 'WARN: DNS local bypass' "$LOG_FILE")
if [ "$reports" -eq 1 ]; then
	ok "a failing insert reports once, not on every tick"
else
	bad "the failure report repeated [reports=$reports log=$(tr '\n' ' ' <"$LOG_FILE")]"
fi
eval "$nft_working"
if grep -q 'WARN: DNS local bypass' "$LOG_FILE" && ! grep -q 'self-dial guard\|GUARD-REPORT:' "$LOG_FILE"; then
	ok "the report names the DNS bypass, not the self-dial guard"
else
	bad "the report names the wrong subsystem [log=$(tr '\n' ' ' <"$LOG_FILE")]"
fi

# --- 15: the tag index answers 0, and no guard is a steady state --------
# An empty answer here is not a zero: the comparison that reads it prints a
# diagnostic and takes the drift branch, so a correct chain is rewritten on
# every pass.
[ "$(_rule_index_of_comment "chain output {
	tcp dport 9 accept # handle 5
}" watchdog-absent)" = "0" ] && ok "the tag index answers 0 when the tag is absent" ||
	bad "the tag index did not answer 0 for an absent tag"
seed_chain
grep -v 'watchdog-tproxy-self-dial' "$RULES_FILE" >"$RULES_FILE.new"
mv "$RULES_FILE.new" "$RULES_FILE"
_ensure_dns_local_bypass
: >"$ARGV_FILE"
: >"$LOG_FILE"
_ensure_dns_local_bypass
if ! grep -q 'insert rule\|delete rule' "$ARGV_FILE" && ! grep -q 'WARN\|integer expected' "$LOG_FILE"; then
	ok "a chain with no guard rule is steady: the accept is left alone"
else
	bad "the accept churned while the guard was absent [argv=$(tr '\n' ' ' <"$ARGV_FILE") log=$(tr '\n' ' ' <"$LOG_FILE")]"
fi

# --- 16: a comment that mentions a port does not make a rule a DNS rule --
# nft renders the comment into the same line, so reading the whole line lets a
# comment supply the port spec: a rule that selects nothing of the sort reads as
# DNS, and the chain is rewritten and warned about for no reason.
seed_chain
_ensure_dns_local_bypass
# Between the guard and the accept: above the rule the steady state cares about,
# which is the only position where the predicate's answer can change anything.
sed -i '2i ip daddr @cn_output accept comment "udp dport 53 accept" # handle 80' "$RULES_FILE"
_ensure_dns_local_bypass
# The pass right after the trap is the one in which a reader that trusts the
# comment acts: it would report the accept as sitting behind a DNS rule and keep
# rewriting forever.  Its log is asserted before it is cleared.
if grep -q 'WARN' "$LOG_FILE"; then
	bad "a comment that mentions a port was read as a DNS rule [log=$(tr '\n' ' ' <"$LOG_FILE")]"
fi
: >"$ARGV_FILE"
: >"$LOG_FILE"
_ensure_dns_local_bypass
if ! grep -q 'insert rule\|delete rule' "$ARGV_FILE" && ! grep -q 'WARN' "$LOG_FILE"; then
	ok "a comment that mentions a port does not make the rule above a DNS rule"
else
	bad "a comment that mentions a port was read as a DNS rule [argv=$(tr '\n' ' ' <"$ARGV_FILE") log=$(tr '\n' ' ' <"$LOG_FILE")]"
fi

# --- 16b: an insert that succeeds while writing to stderr is not a failure --
# Judging the insert by "printed nothing" reports a rule that landed as a
# failure and skips the placement check that follows it.
seed_chain
: >"$LOG_FILE"
NFT_INSERT_STDERR=1 _ensure_dns_local_bypass
if [ "$(count_tag)" -eq 1 ] && ! grep -q 'WARN' "$LOG_FILE"; then
	ok "an insert that writes to stderr but succeeds is not reported as a failure"
else
	bad "a successful insert was treated as a failure [copies=$(count_tag) log=$(tr '\n' ' ' <"$LOG_FILE")]"
fi

# --- 16j: a wrapped DNS rule is still DNS ------------------------------
# Joining continuation lines is the point: reading physical lines lost the rule's
# selector, and a chain that selects DNS then looked like one that does not.
seed_chain
NFT_WRAP_MATCH='udp dport 53' _ensure_dns_local_bypass
d=$(NFT_WRAP_MATCH='udp dport 53' listing_dns_line)
t=$(NFT_WRAP_MATCH='udp dport 53' listing_tag_line)
if [ -n "$d" ] && [ "$d" -gt 1 ] && [ -n "$t" ] && [ "$t" -lt "$d" ]; then
	ok "a wrapped DNS rule is still read as DNS, and the accept sits above it"
else
	bad "a wrapped DNS rule was lost to the reader [dns=${d:-none} tag=${t:-none}]"
fi

# --- 16k: a wrapped copy of our own rule is still ours -----------------
# Losing the tag means deleting nothing and appending a second copy on every pass:
# the chain grows a rule per tick and nothing reports it.
seed_chain
_ensure_dns_local_bypass
: >"$ARGV_FILE"
NFT_WRAP_MATCH="$TAG" _ensure_dns_local_bypass
copies=$(NFT_WRAP_MATCH="$TAG" listing_tag_line | wc -l)
if grep -q 'delete rule' "$ARGV_FILE"; then
	bad "a wrapped copy of the accept was rewritten instead of recognised"
elif [ "$copies" -eq 1 ]; then
	ok "a wrapped copy of the accept is recognised, so a settled chain is left alone"
else
	bad "a wrapped copy changed the chain [copies=$copies]"
fi

# --- 16l: a DNS rule above the guard is reported once and left alone -----
# The accept already sits as high as it may; rewriting cannot move somebody else's
# rule, so the chain must not be deleted and re-appended on every pass.
seed_chain
_ensure_dns_local_bypass
# Put a DNS rule above the guard, the one shape no writer in this tree produces.
at=$(grep -n 'watchdog-tproxy-self-dial' "$RULES_FILE" | cut -d: -f1)
# Every rule nft renders carries a handle; a fixture line without one is not a rule
# as far as the readers are concerned.
sed -i "${at}i \\t\\tudp dport 53 accept # handle 99" "$RULES_FILE"
: >"$LOG_FILE"
: >"$ARGV_FILE"
_ensure_dns_local_bypass
first_writes=$(grep -c 'insert rule\|delete rule\|add rule' "$ARGV_FILE" || true)
_ensure_dns_local_bypass
second_writes=$(grep -c 'insert rule\|delete rule\|add rule' "$ARGV_FILE" || true)
if grep -q 'a DNS rule sits above the self-dial guard' "$LOG_FILE" &&
	[ "$second_writes" -eq "$first_writes" ]; then
	ok "a foreign DNS rule above the guard is reported, and the chain is not churned"
else
	bad "the foreign DNS rule above the guard caused rewriting [writes=$first_writes->$second_writes log=$(tr '\n' '|' <"$LOG_FILE")]"
fi

# --- 16c: the startup sweep runs even without a default route ------------
awk '/^_startup_cleanup_dns_fallback\(\) \{/ { inside = 1 } inside { print } inside && /^}$/ { exit }' \
	"$WD" >"$TMP/startup.sh"
if (
	# shellcheck disable=SC1090
	. "$TMP/startup.sh"
	for route in none present; do
		: >"$TMP/sweep.argv"
		: >"$TMP/guard-latch"
		: >"$TMP/dns-latch"
		ip() { [ "$route" = none ] || printf 'default via 192.0.2.1 dev test0\n'; }
		_cleanup_dns_fallback_rules() { return 0; }
		# Used by the extracted production startup function.
		# shellcheck disable=SC2034
		DNS_CLEANUP_DEFER_FILE="$TMP/defer"
		# shellcheck disable=SC2034
		DNS_STUCK_FILE="$TMP/stuck"
		rm() {
			printf '%s\n' "$*" >>"$TMP/sweep.argv"
			case "$*" in
			*'/run/surflare_self_dial_guard.'*'/run/surflare_dns_local_bypass.'*)
				command rm -f "$TMP/guard-latch" "$TMP/dns-latch"
				;;
			esac
		}
		_startup_cleanup_dns_fallback
		[ ! -f "$TMP/guard-latch" ] && [ ! -f "$TMP/dns-latch" ] || exit 1
	done
); then
	ok "the startup sweep clears both latches with and without a default route"
else
	bad "the sweep is missing or sits behind the early return"
fi

# --- 16d: the guard as the chain's last rule gets the accept appended ----
# There is no rule after the guard to insert before, so the accept is appended:
# inserting at the head instead would put it above the drop it has to sit under,
# and every pass would repeat the move.
seed_chain
grep 'watchdog-tproxy-self-dial' "$RULES_FILE" >"$RULES_FILE.new"
mv "$RULES_FILE.new" "$RULES_FILE"
_ensure_dns_local_bypass
t=$(line_of_tag)
guard_line=$(grep -n 'watchdog-tproxy-self-dial' "$RULES_FILE" | cut -d: -f1)
: >"$ARGV_FILE"
_ensure_dns_local_bypass
if [ -n "$t" ] && [ "$t" -gt "$guard_line" ] && ! grep -q 'insert rule\|delete rule' "$ARGV_FILE"; then
	ok "a guard that ends the chain gets the accept appended, and the chain then settles"
else
	bad "the guard-last chain did not settle [tag_line=${t:-none} guard_line=${guard_line:-none} argv=$(tr '\n' ' ' <"$ARGV_FILE")]"
fi

# --- 16e: the three report paths nobody asserted -----------------------
# Each is driven by making the stub misbehave in the one way that produces it.
seed_chain
: >"$LOG_FILE"
NFT_INSERT_VANISH=1 _ensure_dns_local_bypass
grep -q 'WARN: DNS local bypass: .*absent right after a successful insert' "$LOG_FILE" &&
	ok "an insert that reports success but leaves no rule is reported as vanished" ||
	bad "a vanished rule went unreported [log=$(tr '\n' ' ' <"$LOG_FILE")]"

seed_chain
: >"$LOG_FILE"
NFT_INSERT_APPEND=1 _ensure_dns_local_bypass
grep -q 'WARN: DNS local bypass: .*sits behind a DNS rule' "$LOG_FILE" &&
	ok "an accept that ends up below the DNS rules is reported" ||
	bad "an accept below the DNS rules went unreported [log=$(tr '\n' ' ' <"$LOG_FILE")]"

seed_chain
: >"$LOG_FILE"
NFT_INSERT_HEAD=1 _ensure_dns_local_bypass
grep -q 'WARN: DNS local bypass: .*guard sits below the local-destination accept' "$LOG_FILE" &&
	ok "an accept above the guard is reported as such" ||
	bad "an accept above the guard went unreported [log=$(tr '\n' ' ' <"$LOG_FILE")]"

# --- 16f: the steady-state branch clears the latch ---------------------
# A later, different failure must be reported, and the steady branch returns
# before the other clear.
seed_chain
: >"$LOG_FILE"
NFT_INSERT_FAIL=1 _ensure_dns_local_bypass
# Directly under the guard, which is the only shape that reaches the steady
# branch: above it the guard clause fails, below the DNS rules the ordering one
# does, and both take the repair path instead.
awk -v line="fib daddr type local accept comment \"$TAG\" # handle 95" '
	{ print }
	NR == 1 { print line }
' "$RULES_FILE" >"$RULES_FILE.new"
mv "$RULES_FILE.new" "$RULES_FILE"
_ensure_dns_local_bypass
if [ ! -f "$_DNS_LOCAL_NOTE" ]; then
	ok "a steady pass clears the latch on its own branch"
else
	bad "the steady branch left the latch set"
fi

# --- 16g: a same-tag rule with a different body is repaired -----------
# Adopting anything that carries the tag would leave a narrower rule in place for
# good, which is what the guard's own body check exists to prevent.
seed_chain
_ensure_dns_local_bypass
# One copy, with the right tag and the wrong verdict: two copies would be caught by
# the count alone, so this is the shape that needs the body check.
sed -i "s/^fib daddr type local accept comment \"$TAG\"/fib daddr type local drop comment \"$TAG\"/" "$RULES_FILE"
_ensure_dns_local_bypass
if [ "$(count_tag)" -eq 1 ] && grep -q "fib daddr type local accept comment \"$TAG\"" "$RULES_FILE"; then
	ok "a tagged rule that selects something else is replaced, not adopted"
else
	bad "a tagged rule with the wrong body was adopted [rules=$(tr '\n' '|' <"$RULES_FILE")]"
fi

# --- 16h: each insert path reports its own cause ----------------------
# The three causes are driven in one pass with no latch clear between them: a
# single shared key would print the first and swallow the other two, which is
# exactly what the per-path keys exist to prevent.
seed_chain
: >"$LOG_FILE"
NFT_INSERT_FAIL=1 _ensure_dns_local_bypass
# A chain whose only rule is the guard, which is the shape that takes the append
# path.  Written directly rather than through seed_chain, which clears the log this
# case is accumulating.  The append arm follows the position arm on purpose: a
# collapsed key would swallow it, and that is the defect this case exists for.
printf 'oifname "lo" tcp dport 10800 counter packets 0 bytes 0 drop comment "watchdog-tproxy-self-dial" # handle 32\n' >"$RULES_FILE"
NFT_INSERT_FAIL=1 _ensure_dns_local_bypass
grep -v 'watchdog-tproxy-self-dial' "$RULES_FILE" >"$RULES_FILE.new"
mv "$RULES_FILE.new" "$RULES_FILE"
NFT_INSERT_FAIL=1 _ensure_dns_local_bypass
saw_position=no
saw_head=no
saw_append=no
grep -q 'under the guard failed' "$LOG_FILE" && saw_position=yes
grep -q 'at the head failed' "$LOG_FILE" && saw_head=yes
grep -q 'appending the local-destination accept' "$LOG_FILE" && saw_append=yes
if [ "$saw_position$saw_head$saw_append" = yesyesyes ]; then
	ok "each insert path reports its own cause, and none is swallowed"
else
	bad "a cause was swallowed [position=$saw_position head=$saw_head append=$saw_append log=$(tr '\n' ' ' <"$LOG_FILE")]"
fi

# --- 16h2: silent failures carry a reason on all three write paths -------
: >"$LOG_FILE"
silent_bad=0
for shape in position append head; do
	seed_chain
	case "$shape" in
	append)
		grep 'watchdog-tproxy-self-dial' "$RULES_FILE" >"$RULES_FILE.new"
		mv "$RULES_FILE.new" "$RULES_FILE"
		;;
	head)
		grep -v 'watchdog-tproxy-self-dial' "$RULES_FILE" >"$RULES_FILE.new"
		mv "$RULES_FILE.new" "$RULES_FILE"
		;;
	esac
	NFT_INSERT_SILENT=1 _ensure_dns_local_bypass
	grep -q 'WARN: DNS local bypass: .*failed: (nft failed with no output)' "$LOG_FILE" || silent_bad=1
done
if [ "$silent_bad" -eq 0 ]; then
	ok "silent insert failures report a reason on position, append and head paths"
else
	bad "a silent failure reported an empty reason"
fi

# --- 16i: a handle from another table generation is never deleted ------
# A handle that does not carry our tag in the chain as it stands now names someone
# else's rule -- which is what a handle from another table generation does.  The
# helper re-reads and confirms the tag before deleting, so this call must do
# nothing at all.
seed_chain
before=$(wc -l <"$RULES_FILE")
_self_dial_delete_tagged 26 "$TAG" quiet
rc=$?
after=$(wc -l <"$RULES_FILE")
if [ "$rc" -eq 0 ] && [ "$before" -eq "$after" ] &&
	grep -q 'udp dport 53 meta mark set 0x00000002 accept comment "zoro-exit" # handle 26' "$RULES_FILE"; then
	ok "a handle that does not carry the tag is never used to delete"
else
	bad "a handle without the tag was used to delete [rc=$rc before=$before after=$after]"
fi

# --- 17: a healthy pass clears the latch --------------------------------
# Without the clear, the first failure a daemon ever sees silences every later
# one of the same cause for as long as it runs.
seed_chain
: >"$LOG_FILE"
NFT_INSERT_FAIL=1 _ensure_dns_local_bypass
first=$(grep -c 'WARN: DNS local bypass' "$LOG_FILE")
NFT_INSERT_FAIL=1 _ensure_dns_local_bypass
second=$(grep -c 'WARN: DNS local bypass' "$LOG_FILE")
_ensure_dns_local_bypass
cleared=no
[ -f "$_DNS_LOCAL_NOTE" ] || cleared=yes
# Take the accept away again, so the next pass has to insert: a chain that is
# already in order short-circuits before any write and would prove nothing.
grep -v "comment \"$TAG\"" "$RULES_FILE" >"$RULES_FILE.new"
mv "$RULES_FILE.new" "$RULES_FILE"
NFT_INSERT_FAIL=1 _ensure_dns_local_bypass
third=$(grep -c 'WARN: DNS local bypass' "$LOG_FILE")
if [ "$first" -eq 1 ] && [ "$second" -eq 1 ] && [ "$cleared" = yes ] && [ "$third" -eq 2 ]; then
	ok "the latch says a cause once, and a healthy pass clears it for the next one"
else
	bad "the latch did not behave as a once-per-cause note [first=$first second=$second cleared=$cleared third=$third]"
fi

# --- 18: a copy that cannot be deleted is reported as ours --------------
seed_chain
_ensure_dns_local_bypass
{
	printf 'fib daddr type local accept comment "%s" # handle 91\n' "$TAG"
	cat "$RULES_FILE"
} >"$RULES_FILE.new"
mv "$RULES_FILE.new" "$RULES_FILE"
: >"$LOG_FILE"
NFT_DELETE_FAIL=1 _ensure_dns_local_bypass
copies_before_retry=$(count_tag)
NFT_DELETE_FAIL=1 _ensure_dns_local_bypass
if [ "$(count_tag)" -eq "$copies_before_retry" ] &&
	grep -q 'WARN: DNS local bypass: .*could not be removed' "$LOG_FILE" &&
	! grep -q 'tproxy self-dial guard\|GUARD-REPORT:' "$LOG_FILE"; then
	ok "a copy that cannot be deleted is reported under the DNS bypass, not the guard"
else
	bad "the removal failure was misattributed [log=$(tr '\n' ' ' <"$LOG_FILE")]"
fi

# --- 19: a failed repair must preserve the previously working accept ----
seed_chain
_ensure_dns_local_bypass
{
	grep "comment \"$TAG\"" "$RULES_FILE"
	grep -v "comment \"$TAG\"" "$RULES_FILE"
} >"$RULES_FILE.new"
mv "$RULES_FILE.new" "$RULES_FILE"
cp "$RULES_FILE" "$TMP/before-failed-repair"
: >"$ARGV_FILE"
: >"$LOG_FILE"
NFT_INSERT_FAIL=1 _ensure_dns_local_bypass
if cmp -s "$RULES_FILE" "$TMP/before-failed-repair" &&
	! grep -q 'delete rule' "$ARGV_FILE" &&
	grep -q 'under the guard failed' "$LOG_FILE"; then
	ok "a failed replacement preserves the previous accept without deleting it"
else
	bad "a failed replacement removed the previous protection [argv=$(tr '\n' '|' <"$ARGV_FILE")]"
fi

# --- 20: an unreadable confirmation must not authorize cleanup ---------
seed_chain
_ensure_dns_local_bypass
{
	grep "comment \"$TAG\"" "$RULES_FILE"
	grep -v "comment \"$TAG\"" "$RULES_FILE"
	printf 'fib daddr type local accept comment "%s" # handle 98\n' "$TAG"
} >"$RULES_FILE.new"
mv "$RULES_FILE.new" "$RULES_FILE"
rm -f "$TMP/inserted"
: >"$ARGV_FILE"
: >"$LOG_FILE"
NFT_LIST_FAIL_AFTER_INSERT=1 _ensure_dns_local_bypass
if ! grep -q 'delete rule' "$ARGV_FILE" &&
	grep -q 'could not be read after inserting' "$LOG_FILE" &&
	grep -q '# handle 98$' "$RULES_FILE"; then
	ok "an unreadable confirmation preserves the old copies and reports unknown state"
else
	bad "an unreadable confirmation allowed cleanup or went unreported [argv=$(tr '\n' '|' <"$ARGV_FILE") log=$(tr '\n' '|' <"$LOG_FILE")]"
fi

# --- 21: loss of a read after cleanup is not a settled result -----------
seed_chain
_ensure_dns_local_bypass
printf 'fib daddr type local accept comment "%s" # handle 98\n' "$TAG" >>"$RULES_FILE"
: >"$ARGV_FILE"
: >"$LOG_FILE"
NFT_LIST_FAIL_AFTER_DELETE=1 _ensure_dns_local_bypass
if [ -f "$TMP/deleted" ] &&
	grep -q 'could not be read after removing a stale copy' "$LOG_FILE" &&
	grep -q "comment \"$TAG\"" "$RULES_FILE"; then
	ok "an unreadable chain after cleanup is reported while a replacement remains"
else
	bad "an unreadable chain after cleanup lost protection or went unreported [argv=$(tr '\n' '|' <"$ARGV_FILE") log=$(tr '\n' '|' <"$LOG_FILE")]"
fi

echo "RESULT: $PASS passed, $FAIL failed"
# The count is pinned, and this line is last so it decides the exit status: a case
# that disappears without a red is coverage lost quietly.  Anything after it would
# take over that job, which is how the first version of this pin came to do nothing.
[ "$FAIL" -eq 0 ] && [ "$PASS" -eq 42 ]
