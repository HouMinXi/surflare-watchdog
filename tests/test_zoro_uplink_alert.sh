#!/bin/bash
# Zoro primary is manual. While the requested state is on and the nft rule is
# still present, a dead SOCKS uplink must be reported. It must not be switched
# off by the watchdog: that decision stays with the operator.
#
# The function is extracted from the production script and driven against
# nft/curl/alert stubs. A pass proves the production body, not a copy.
set -u
cd "$(dirname "$0")/.." || exit 1
WD=${WD:-surflare_watchdog.sh}
# The extracted body reads the production rule-identity constants; export the
# values the same file declares so the body runs as production would run it.
wd_port=$(sed -n 's/^ZORO_TPROXY_PORT=\([0-9][0-9]*\).*/\1/p' "$WD" | head -1)
wd_mark=$(sed -n 's/^ZORO_TPROXY_MARK="\([^"]*\)".*/\1/p' "$WD" | head -1)
if [ -z "$wd_port" ] || [ -z "$wd_mark" ]; then
	echo "FAIL: cannot read the rule-identity constants from $WD"
	exit 1
fi
ZORO_TPROXY_PORT=$wd_port
ZORO_TPROXY_MARK=$wd_mark
export ZORO_TPROXY_PORT ZORO_TPROXY_MARK
TMP=$(mktemp -d) || exit 1
trap 'rm -rf "$TMP"' EXIT
pass=0
fail=0
ok() {
	echo "PASS: $*"
	pass=$((pass + 1))
}
bad() {
	echo "FAIL: $*"
	fail=$((fail + 1))
}

awk '/^_zoro_uplink_alert\(\) \{/ { i = 1 }
	i { print }
	i && /^}$/ { exit }' "$WD" >"$TMP/func.sh"
if [ ! -s "$TMP/func.sh" ] || [ "$(wc -l <"$TMP/func.sh")" -gt 110 ]; then
	bad "could not extract _zoro_uplink_alert (lines=$(wc -l <"$TMP/func.sh" 2>/dev/null || echo 0))"
	echo "RESULT: $pass passed, $fail failed"
	exit 1
fi

RULE='iifname "br-lan" meta nfproto ipv4 meta l4proto tcp tproxy ip to :7895 meta mark set 0x00000002 ct mark set 0x00000200 accept comment "zoro-exit"'

run_case() {
	: >"$TMP/alerts"
	: >"$TMP/log"
	: >"$TMP/off_calls"
	Nft_rc="$1"
	Nft_output="$2"
	Probe_code="$3"
	Probe_exit=${4:-0}
	Deliver_rc=${5:-0}
	ZORO_STATE_FILE="$TMP/state"
	ZORO_ALERT_STAMP_DIR="$TMP/surflare"
	export Nft_rc Nft_output Probe_code Probe_exit Deliver_rc ZORO_STATE_FILE ZORO_ALERT_STAMP_DIR TMP
	# shellcheck disable=SC2016  # stub body intentionally expands inside child shell
	bash -c '
			. "$1"
			nft() {
				case "$1" in
				list) printf "%s\n" "$Nft_output"; return "$Nft_rc" ;;
				*) return 1 ;;
				esac
			}
			curl() {
				printf "%s" "$Probe_code"
				return "$Probe_exit"
			}
			switch_cmd() { printf "%s\n" "$*" >>"$TMP/off_calls"; }
			log() { printf "%s\n" "$*" >> "$TMP/log"; }
			_deliver_alert() {
				printf "%s|%s|%s|%s\n" "$1" "$2" "$3" "$4" >> "$TMP/alerts"
				return "${Deliver_rc:-0}"
			}
			_zoro_uplink_alert
			wait
		' _ "$TMP/func.sh" || exit 1
}

# 1: requested off is not an uplink to watch
printf 'off\n' >"$TMP/state"
run_case 0 'iifname "br-lan" tproxy ip to :7895 comment "zoro-exit"' 000
if [ ! -s "$TMP/alerts" ] && [ ! -s "$TMP/off_calls" ]; then
	ok "requested off is silent and does not switch"
else
	bad "requested off was not silent"
fi

# 2: on, rule present, probe 000 -> one alert, no off
printf 'on\n' >"$TMP/state"
rm -f "$TMP/surflare/zoro_uplink_down.stamp"
run_case 0 "$RULE" 000
if [ "$(grep -c '^surflare: Zoro uplink down|' "$TMP/alerts")" -eq 1 ] &&
	grep -q 'fault:zoro-uplink-down' "$TMP/alerts" &&
	grep -q 'return to Surflare by hand' "$TMP/alerts" &&
	grep -q '|yes|' "$TMP/alerts" &&
	[ ! -s "$TMP/off_calls" ]; then
	ok "dead uplink raises one alert and does not switch off"
else
	bad "dead uplink did not raise the expected alert-only page"
fi

# 2b: a response code alone must not hide a failed transfer
rm -f "$TMP/surflare/zoro_uplink_down.stamp"
run_case 0 "$RULE" 204 28
if grep -Fq 'HTTP 000 (curl exit 28)' "$TMP/alerts" &&
	grep -Fq 'HTTP 000 (curl exit 28)' "$TMP/log" &&
	[ ! -s "$TMP/off_calls" ]; then
	ok "failed transfer preserves curl exit in warning and alert"
else
	bad "failed transfer preserves curl exit in warning and alert"
fi

# 2c: a successful curl invocation without a status is not healthy
rm -f "$TMP/surflare/zoro_uplink_down.stamp"
run_case 0 "$RULE" '' 0
if [ "$(grep -c '^surflare: Zoro uplink down|' "$TMP/alerts")" -eq 1 ] &&
	grep -Fq 'HTTP 000 (curl exit 0)' "$TMP/alerts" &&
	grep -Fq 'HTTP 000 (curl exit 0)' "$TMP/log" &&
	[ ! -s "$TMP/off_calls" ]; then
	ok "missing HTTP status is reported even when curl exits zero"
else
	bad "missing HTTP status is reported even when curl exits zero"
fi

# 2d: non-numeric HTTP output must be reported as failed
rm -f "$TMP/surflare/zoro_uplink_down.stamp"
run_case 0 "$RULE" 1abc 0
if [ "$(grep -c '^surflare: Zoro uplink down|' "$TMP/alerts")" -eq 1 ] &&
	grep -Fq 'HTTP 000 (curl exit 0)' "$TMP/alerts" &&
	grep -Fq 'HTTP 000 (curl exit 0)' "$TMP/log" &&
	[ ! -s "$TMP/off_calls" ]; then
	ok "non-numeric HTTP output is reported as a failed probe"
else
	bad "non-numeric HTTP output is reported as a failed probe"
fi

# 3: healthy probes must return before creating an alert stamp
printf 'on\r\n' >"$TMP/state"
rm -f "$TMP/surflare/zoro_uplink_down.stamp"
run_case 0 "$RULE" 204
if [ ! -s "$TMP/alerts" ] && [ ! -s "$TMP/log" ] &&
	[ ! -s "$TMP/off_calls" ] && [ ! -e "$TMP/surflare/zoro_uplink_down.stamp" ]; then
	ok "HTTP 204 is healthy after CR/LF normalization"
else
	bad "HTTP 204 is healthy after CR/LF normalization"
fi

rm -f "$TMP/surflare/zoro_uplink_down.stamp"
run_case 0 "$RULE" 200
if [ ! -s "$TMP/alerts" ] && [ ! -s "$TMP/log" ] &&
	[ ! -s "$TMP/off_calls" ] && [ ! -e "$TMP/surflare/zoro_uplink_down.stamp" ]; then
	ok "HTTP 200 is healthy without suppressing an alert"
else
	bad "HTTP 200 is healthy without suppressing an alert"
fi

# 3b: unexpected HTTP statuses page with code and curl exit
for status in 302 503; do
	rm -f "$TMP/surflare/zoro_uplink_down.stamp"
	run_case 0 "$RULE" "$status" 0
	if [ "$(grep -c '^surflare: Zoro uplink down|' "$TMP/alerts")" -eq 1 ] &&
		grep -Fq "HTTP $status (curl exit 0)" "$TMP/alerts" &&
		grep -Fq "HTTP $status (curl exit 0)" "$TMP/log" &&
		[ ! -s "$TMP/off_calls" ] && [ -e "$TMP/surflare/zoro_uplink_down.stamp" ]; then
		ok "HTTP $status is an alert-only failed probe"
	else
		bad "HTTP $status is an alert-only failed probe"
	fi
done

# 4: private stamp suppresses a repeat within one hour
printf 'on\n' >"$TMP/state"
mkdir -p "$TMP/surflare"
rm -f "$TMP/surflare/zoro_uplink_down.stamp"
run_case 0 "$RULE" 000
first=$(grep -c '^surflare: Zoro uplink down|' "$TMP/alerts")
run_case 0 "$RULE" 000
second=$(grep -c '^surflare: Zoro uplink down|' "$TMP/alerts")
if [ "$first" -eq 1 ] && [ "$second" -eq 0 ]; then
	ok "private stamp suppresses a repeat downlink page"
else
	bad "private stamp did not suppress the repeat"
fi

# 4b: failed _deliver_alert leaves no stamp and allows retry on next probe
rm -f "$TMP/surflare/zoro_uplink_down.stamp"
run_case 0 "$RULE" 000 0 1
if [ ! -e "$TMP/surflare/zoro_uplink_down.stamp" ] &&
	grep -Fq 'delivery failed; retry on the next probe' "$TMP/log"; then
	ok "failed delivery leaves no suppression stamp and schedules retry"
else
	bad "failed delivery created a stamp or dropped retry warning"
fi
run_case 0 "$RULE" 000 0 0
if [ -e "$TMP/surflare/zoro_uplink_down.stamp" ] &&
	[ "$(grep -c '^surflare: Zoro uplink down|' "$TMP/alerts")" -eq 1 ]; then
	ok "subsequent probe retries after failed delivery and records stamp on success"
else
	bad "subsequent probe did not retry and record stamp after failed delivery"
fi

# 5: no rule means mode-loss owns the page; uplink stays quiet
printf 'on\n' >"$TMP/state"
run_case 0 'iifname "br-lan" tproxy ip to :10800' 000
if [ ! -s "$TMP/alerts" ]; then
	ok "missing Zoro rule is not an uplink fault"
else
	bad "missing Zoro rule raised an uplink alert"
fi

# 5b: a last-probe time in the future must not starve the probe
printf 'on\n' >"$TMP/state"
: >"$TMP/alerts"
rm -f "$TMP/surflare/zoro_uplink_down.stamp"
# shellcheck disable=SC2016  # stub body intentionally expands inside child shell
bash -c '
		CURLS=$5
		ZORO_RULE=$6
		. "$1"
		nft() { printf "%s\n" "$ZORO_RULE"; return 0; }
		curl() {
			printf 000
			printf "now=%s last=%s\n" "${_now:-}" "${_last:-}" >> "$CURLS"
		}
		_deliver_alert() { printf "%s|%s|%s|%s\n" "$1" "$2" "$3" "$4" >> "$TMP/alerts"; }
		log() { printf "%s\n" "$*" >> "$TMP/log"; }
		: > "$CURLS"
		_zoro_uplink_last=$(($(date +%s) + 3600))
		ZORO_STATE_FILE="$3"
		ZORO_ALERT_STAMP_DIR="$4"
		ZORO_UPLINK_SUPPRESS=0
		WALL=$(command date +%s)
		_zoro_uplink_alert
		wait
		date() { echo $((WALL + 301)); }
		_zoro_uplink_alert
		wait
	' _ "$TMP/func.sh" "$TMP/alerts" "$TMP/state" "$TMP/surflare" "$TMP/curls" "$RULE" || exit 1
second_last=$(sed -n '2s/.*last=//p' "$TMP/curls" | tr -cd '0-9')
if [ "$(grep -c '^surflare: Zoro uplink down|' "$TMP/alerts")" -eq 2 ] &&
	[ -n "$second_last" ] && [ "$second_last" -ge $(($(date +%s) - 30)) ]; then
	ok "second probe read the time the first probe stored"
else
	bad "second probe did not read the stored time (last=$second_last)"
fi

# A look-alike that reuses the tag is not this switch.
printf 'on\n' >"$TMP/state"
rm -f "$TMP/surflare/zoro_uplink_down.stamp"
LOOKALIKE='iifname "br-lan" meta nfproto ipv4 meta l4proto tcp ct state established tproxy ip to :7895 meta mark set 0x00000002 ct mark set 0x00000200 accept comment "zoro-exit"'
run_case 0 "$LOOKALIKE" 000
if [ ! -s "$TMP/alerts" ]; then
	ok "a tagged look-alike is not treated as the Zoro rule"
else
	bad "a tagged look-alike was probed and paged as Zoro"
fi

# 8: the consumer's copy of the rule identity must track the CLI's constants
cli_port=$(sed -n 's/^[[:space:]]*PORT=\([0-9][0-9]*\)$/\1/p' router/zoro-exit | head -1)
cli_mark=$(sed -n 's/^[[:space:]]*MARK="\([^"]*\)"$/\1/p' router/zoro-exit | head -1)
if [ -n "$cli_port" ] && [ "$cli_port" = "$wd_port" ] &&
	[ -n "$cli_mark" ] && [ "$cli_mark" = "$wd_mark" ]; then
	ok "watchdog rule identity matches the CLI ($wd_port/$wd_mark)"
else
	bad "watchdog rule identity drifted from the CLI (cli=$cli_port/$cli_mark wd=$wd_port/$wd_mark)"
fi

# 9: a counter anywhere in the rule keeps it recognisable
printf 'on\n' >"$TMP/state"
rm -f "$TMP/surflare/zoro_uplink_down.stamp"
for shaped in 'iifname "br-lan" meta nfproto ipv4 meta l4proto tcp counter tproxy ip to :7895 meta mark set 0x00000002 ct mark set 0x00000200 accept comment "zoro-exit"' 'counter iifname "br-lan" meta nfproto ipv4 meta l4proto tcp tproxy ip to :7895 meta mark set 0x00000002 ct mark set 0x00000200 accept comment "zoro-exit"' 'iifname "br-lan" meta nfproto ipv4 meta l4proto tcp counter packets 7 bytes 588 tproxy ip to :7895 meta mark set 0x00000002 ct mark set 0x00000200 accept comment "zoro-exit"'; do
	rm -f "$TMP/surflare/zoro_uplink_down.stamp"
	run_case 0 "$shaped" 000
	if [ "$(grep -c '^surflare: Zoro uplink down|' "$TMP/alerts")" -eq 1 ]; then
		ok "a counter anywhere keeps the rule recognisable"
	else
		bad "a counter made the installed rule unrecognisable and silenced the page [$shaped]"
	fi
done

# 9b: the shape real nft emits for a counter declared in front of the match
printf 'on\n' >"$TMP/state"
rm -f "$TMP/surflare/zoro_uplink_down.stamp"
run_case 0 'counter packets 0 bytes 0 iifname "br-lan" meta nfproto ipv4 meta l4proto tcp tproxy ip to :7895 meta mark set 0x00000002 ct mark set 0x00000200 accept comment "zoro-exit"' 000
if [ "$(grep -c '^surflare: Zoro uplink down|' "$TMP/alerts")" -eq 1 ]; then
	ok 'the rendered counter-first shape real nft emits is still recognised'
else
	bad 'the rendered counter-first shape was not recognised and the page was silenced'
fi

# 9b2: a log statement is decoration in the daemon too. A rule carrying one is
# still the installed rule, so a dead uplink must still page.
printf 'on\n' >"$TMP/state"
rm -f "$TMP/surflare/zoro_uplink_down.stamp"
run_case 0 'iifname "br-lan" meta nfproto ipv4 meta l4proto tcp log prefix "zoro " level info tproxy ip to :7895 meta mark set 0x00000002 ct mark set 0x00000200 accept comment "zoro-exit"' 000
if [ "$(grep -c '^surflare: Zoro uplink down|' "$TMP/alerts")" -eq 1 ]; then
	ok 'a logged data rule is still the installed rule and still pages'
else
	bad 'a logged data rule silenced the page'
fi

# 9b3: extended nft log options (flags/group/snaplen/queue-threshold) are also decoration.
printf 'on\n' >"$TMP/state"
rm -f "$TMP/surflare/zoro_uplink_down.stamp"
run_case 0 'iifname "br-lan" meta nfproto ipv4 meta l4proto tcp log prefix "zoro " level info flags all log group 1 snaplen 64 queue-threshold 4 tproxy ip to :7895 meta mark set 0x00000002 ct mark set 0x00000200 accept comment "zoro-exit"' 000
if [ "$(grep -c '^surflare: Zoro uplink down|' "$TMP/alerts")" -eq 1 ]; then
	ok 'an extended-log data rule is still the installed rule and still pages'
else
	bad 'an extended-log data rule silenced the page'
fi

# 9c: every fragment the daemon compares must equal the CLI's own rule string,
# not just the port and the mark.
sed -n '/^	_expected=/p' router/zoro-exit >"$TMP/cli_rule.sh"
sed -n '/^	_expect=/p' "$WD" >"$TMP/daemon_rule.sh"
cli_rule=$(PORT=$wd_port MARK=$wd_mark COMMENT=zoro-exit \
	bash -c '. "$1" >/dev/null 2>&1; printf "%s" "$_expected"' _ "$TMP/cli_rule.sh")
daemon_rule=$(ZORO_TPROXY_PORT=$wd_port ZORO_TPROXY_MARK=$wd_mark \
	bash -c '. "$1" >/dev/null 2>&1; printf "%s" "$_expect"' _ "$TMP/daemon_rule.sh")
if [ -n "$cli_rule" ] && [ "$cli_rule" = "$daemon_rule" ]; then
	ok "the daemon rule string equals the CLI rule string [$cli_rule]"
else
	bad "the daemon rule string and the CLI rule string differ [cli=$cli_rule daemon=$daemon_rule]"
fi

# 10: a look-alike that contains the whole rule is still not the rule
printf 'on\n' >"$TMP/state"
rm -f "$TMP/surflare/zoro_uplink_down.stamp"
run_case 0 "ip saddr 192.0.2.9 $RULE" 000
if [ ! -s "$TMP/alerts" ]; then
	ok "a prefixed look-alike that contains the whole rule is not treated as Zoro"
else
	bad "a prefixed look-alike containing the whole rule was paged as Zoro"
fi

# 11: retired mode leaves off traffic fail-closed without claiming Surflare :10800 fallback
printf 'on\n' >"$TMP/state"
rm -f "$TMP/surflare/zoro_uplink_down.stamp"
SESSION_MODE=retired run_case 0 "$RULE" 000
if [ "$(grep -c '^surflare: Zoro uplink down|' "$TMP/alerts")" -eq 1 ] &&
	grep -q 'SESSION_MODE=retired' "$TMP/alerts" &&
	grep -q 'fail-closed' "$TMP/alerts" &&
	! grep -q 'return to Surflare by hand' "$TMP/alerts"; then
	ok "retired uplink down alert reports fail-closed behavior without Surflare fallback text"
else
	bad "retired uplink down alert emitted wrong body ($(cat "$TMP/alerts"))"
fi

# 12: numeric protocol rendering (meta l4proto 6 without /etc/protocols) still matches
printf 'on\n' >"$TMP/state"
rm -f "$TMP/surflare/zoro_uplink_down.stamp"
RULE_NUM='iifname "br-lan" meta nfproto ipv4 meta l4proto 6 tproxy ip to :7895 meta mark set 0x00000002 ct mark set 0x00000200 accept comment "zoro-exit"'
run_case 0 "$RULE_NUM" 000
if [ "$(grep -c '^surflare: Zoro uplink down|' "$TMP/alerts")" -eq 1 ]; then
	ok "numeric meta l4proto 6 rendering still matches the installed Zoro rule"
else
	bad "numeric meta l4proto 6 rendering silenced the uplink down page"
fi

# 6: both retired and active healthy branches call the uplink probe
_calls=$(grep -n '^[[:space:]]*_zoro_uplink_alert$' "$WD" | cut -d: -f1)
_call_retired=$(printf '%s\n' "$_calls" | head -1)
_call=$(printf '%s\n' "$_calls" | tail -1)
_ret=$(grep -n 'Sessionless egress active' "$WD" | cut -d: -f1)
_hb=$(grep -n 'VPN healthy: exit=' "$WD" | cut -d: -f1)
if [ -n "$_call_retired" ] && [ -n "$_ret" ] && [ "$_ret" -lt "$_call_retired" ] &&
	[ -n "$_call" ] && [ -n "$_hb" ] && [ "$_hb" -lt "$_call" ] &&
	[ "$_call_retired" -lt "$_hb" ] && [ "$_call_retired" != "$_call" ]; then
	ok "healthy and retired branches call the uplink probe"
else
	bad "healthy or retired branch does not call the uplink probe"
fi

echo "RESULT: $pass passed, $fail failed"
# A count pin, so deleting an assertion cannot read as a pass.
[ "$fail" -eq 0 ] && [ "$pass" -eq 27 ]
