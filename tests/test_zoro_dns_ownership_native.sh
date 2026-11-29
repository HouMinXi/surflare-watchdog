#!/bin/bash
# Exercise rule ownership against real nft rendering in a private namespace.
set -Eeuo pipefail
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd)
if [ "${1:-}" != --private ]; then
	if [ ! -x /usr/sbin/nft ] || [ ! -x /usr/bin/unshare ] ||
		! /usr/bin/unshare -Urn true 2>/dev/null; then
		echo "SKIP: nft and a private user/network namespace are required"
		exit 2
	fi
	exec /usr/bin/unshare -Urn /bin/bash "$0" --private "$(readlink /proc/self/ns/net)"
fi
[ "$(readlink /proc/self/ns/net)" != "$2" ]
native_failure() {
	local status=$1 line=$2 command=$3
	printf 'FAIL native ownership line=%s rc=%s command=%s\n' "$line" "$status" "$command" >&2
	exit "$status"
}
trap 'native_failure "$?" "$LINENO" "$BASH_COMMAND"' ERR
NFT=/usr/sbin/nft
COMMENT=zoro-exit
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
# Source the production constants and functions, never the CLI dispatch.
grep -E '^(MARK|PORT)=' "$ROOT/router/zoro-exit" >"$TMP/functions.sh"
[ "$(wc -l <"$TMP/functions.sh")" -eq 2 ]
for fn in _nft_proto_norm_awk logical_nft_rules rule_lines rule_ok owned_dns_lines chain_rules chain_handles dns_prerouting_lines dns_output_lines ks_output_lines dns_prerouting_ok dns_output_ok ks_output_ok drop_dns_rules dns_preempt_lines probe_dns surflare_handle data_anchor tombstone_handle retired_anchor_handle order_before_tombstone order_ok; do
	awk -v fn="$fn" '
		$0 == fn "() {" {inside=1}
		inside {print}
		inside && /^}$/ {exit}
	' "$ROOT/router/zoro-exit" >>"$TMP/functions.sh"
done
# shellcheck disable=SC1091
. "$TMP/functions.sh"
ip link set lo up
"$NFT" add table inet surflare
"$NFT" add chain inet surflare output '{ type route hook output priority -150; policy accept; }'
"$NFT" add chain inet surflare prerouting '{ type filter hook prerouting priority -150; policy accept; }'
"$NFT" add table inet killswitch
"$NFT" add chain inet killswitch output '{ type filter hook output priority -1; policy accept; }'
for proto in udp tcp; do
	"$NFT" add rule inet surflare output meta nfproto ipv4 "$proto" dport 53 counter meta mark set "$MARK" accept comment "$COMMENT"
	"$NFT" add rule inet surflare prerouting meta nfproto ipv4 meta l4proto "$proto" meta mark "$MARK" counter tproxy ip to ":$PORT" meta mark set "$MARK" accept comment "$COMMENT"
done
"$NFT" add rule inet killswitch output meta mark "$MARK" counter accept comment "$COMMENT"
"$NFT" add rule inet surflare output ip saddr 192.0.2.9 meta nfproto ipv4 udp dport 53 meta mark set "$MARK" accept comment "$COMMENT"
"$NFT" add rule inet surflare output meta nfproto ipv4 udp dport 5353 meta mark set "$MARK" accept comment "$COMMENT"
"$NFT" add rule inet surflare output meta nfproto ipv4 udp dport 53 meta mark set 7 accept comment "$COMMENT"
"$NFT" add rule inet surflare prerouting ip saddr 192.0.2.9 meta nfproto ipv4 meta l4proto udp meta mark "$MARK" tproxy ip to ":$PORT" meta mark set "$MARK" accept comment "$COMMENT"
"$NFT" add rule inet killswitch output meta mark 7 accept comment "$COMMENT"
"$NFT" -a list ruleset
[ "$(chain_rules surflare output | chain_handles | wc -l)" -eq 2 ]
[ "$(chain_rules surflare prerouting | chain_handles | wc -l)" -eq 2 ]
[ "$(chain_rules killswitch output | chain_handles | wc -l)" -eq 1 ]
dns_prerouting_ok udp
dns_prerouting_ok tcp
dns_output_ok udp
dns_output_ok tcp
ks_output_ok
foreign_before=$(for pair in 'surflare output' 'surflare prerouting' 'killswitch output'; do
	read -r table chain <<<"$pair"
	"$NFT" -s -a list chain inet "$table" "$chain" | owned_dns_lines "$table" "$chain" foreign
done)
drop_dns_rules
[ -z "$(chain_rules surflare output | chain_handles)" ]
[ -z "$(chain_rules surflare prerouting | chain_handles)" ]
[ -z "$(chain_rules killswitch output | chain_handles)" ]
# Count the kernel readback independently of the production ownership filter:
# five foreign rules must survive even if that filter regresses.
[ "$("$NFT" -a list chain inet surflare output | grep -c 'comment "zoro-exit"')" -eq 3 ]
[ "$("$NFT" -a list chain inet surflare prerouting | grep -c 'comment "zoro-exit"')" -eq 1 ]
[ "$("$NFT" -a list chain inet killswitch output | grep -c 'comment "zoro-exit"')" -eq 1 ]
foreign_after=$(for pair in 'surflare output' 'surflare prerouting' 'killswitch output'; do
	read -r table chain <<<"$pair"
	"$NFT" -s -a list chain inet "$table" "$chain" | owned_dns_lines "$table" "$chain" foreign
done)
[ "$foreign_before" = "$foreign_after" ]
"$NFT" -a list ruleset
printf 'PASS native nft owns five complete rules and preserves five foreign rules\n'

# A counter declared in front of the match is rendered first by real nft. If the
# ownership filter only strips a mid-rule counter, this rule becomes foreign:
# check reports dns=missing and ensure installs a second one beside it.
"$NFT" flush chain inet surflare output
"$NFT" add rule inet surflare output counter meta nfproto ipv4 udp dport 53 meta mark set "$MARK" accept comment "$COMMENT"
[ "$("$NFT" -a list chain inet surflare output | grep -c 'counter packets')" -eq 1 ]
[ "$(chain_rules surflare output | chain_handles | wc -l)" -eq 1 ]
dns_output_ok udp
drop_dns_rules
[ -z "$(chain_rules surflare output | chain_handles)" ]
[ "$("$NFT" -a list chain inet surflare output | awk '/comment "zoro-exit"/ {n++} END {print n + 0}')" -eq 0 ]
printf 'PASS native counter in front of the match is still owned and removed\n'

# Test real nft rendering of sw_lan_tproxy data rule with counter/log options
# and verify ICMP/IPv6-ICMP drops are not flagged as DNS preemptors.
"$NFT" add table inet sw_lan_tproxy
"$NFT" add chain inet sw_lan_tproxy prerouting '{ type filter hook prerouting priority -150; policy accept; }'
"$NFT" add rule inet sw_lan_tproxy prerouting iifname '"br-lan"' meta nfproto ipv4 meta l4proto tcp counter log prefix '"zoro "' level info flags all tproxy ip to ":$PORT" meta mark set "$MARK" ct mark set 0x200 accept comment "$COMMENT"
rule_ok
"$NFT" flush chain inet sw_lan_tproxy prerouting
"$NFT" add rule inet sw_lan_tproxy prerouting iifname '"br-lan"' meta nfproto ipv4 meta l4proto tcp log group 1 snaplen 64 queue-threshold 4 tproxy ip to ":$PORT" meta mark set "$MARK" ct mark set 0x200 accept comment "$COMMENT"
rule_ok
"$NFT" flush chain inet surflare output
_icmp6_tok=58
_icmp_tok=1
if [ -r /etc/protocols ]; then
	_icmp6_tok=ipv6-icmp
	_icmp_tok=icmp
fi
"$NFT" add rule inet surflare output ip protocol "$_icmp_tok" drop
"$NFT" add rule inet surflare output ip6 nexthdr "$_icmp6_tok" drop
"$NFT" add rule inet surflare output meta l4proto "{ $_icmp_tok, $_icmp6_tok }" drop
"$NFT" add rule inet surflare output icmp type echo-request drop
"$NFT" add rule inet surflare output icmpv6 type nd-neighbor-solicit accept
"$NFT" add rule inet surflare output ct state established,related accept
[ -z "$("$NFT" -a list chain inet surflare output | dns_preempt_lines)" ]
[ -z "$("$NFT" -nn -a list chain inet surflare output | dns_preempt_lines)" ]
"$NFT" add rule inet surflare output reject
"$NFT" add rule inet surflare output reject with icmp type port-unreachable
"$NFT" add rule inet surflare output meta l4proto "{ tcp, udp, $_icmp_tok }" accept
"$NFT" add rule inet surflare output ip protocol "{ tcp, $_icmp_tok }" accept
[ "$("$NFT" -a list chain inet surflare output | dns_preempt_lines | wc -l)" -eq 4 ]
[ "$("$NFT" -nn -a list chain inet surflare output | dns_preempt_lines | wc -l)" -eq 4 ]
# Verify numeric rendering (nft -nn) of owned rules and rule_ok data rule
"$NFT" flush chain inet sw_lan_tproxy prerouting
printf '#!/bin/sh\nexec /usr/sbin/nft -nn "$@"\n' >"$TMP/nft-nn"
chmod 755 "$TMP/nft-nn"
"$NFT" add rule inet sw_lan_tproxy prerouting iifname '"br-lan"' meta nfproto ipv4 meta l4proto tcp tproxy ip to ":$PORT" meta mark set "$MARK" ct mark set 0x200 accept comment "$COMMENT"
NFT="$TMP/nft-nn" rule_ok
"$NFT" flush chain inet sw_lan_tproxy prerouting
"$NFT" add rule inet surflare prerouting meta nfproto ipv4 meta l4proto udp meta mark "$MARK" tproxy ip to ":$PORT" meta mark set "$MARK" accept comment "$COMMENT"
"$NFT" add rule inet surflare prerouting meta nfproto ipv4 meta l4proto tcp meta mark "$MARK" tproxy ip to ":$PORT" meta mark set "$MARK" accept comment "$COMMENT"
[ "$(NFT="$TMP/nft-nn" chain_rules surflare prerouting | wc -l)" -eq 2 ]
NFT="$TMP/nft-nn" dns_prerouting_ok udp
NFT="$TMP/nft-nn" dns_prerouting_ok tcp
# Verify negated protocol/nfproto rules and log level prefix "oifname ..." do not evade dns_preempt_lines
"$NFT" flush chain inet surflare output
"$NFT" add rule inet surflare output meta l4proto '!=' "$_icmp_tok" accept
"$NFT" add rule inet surflare output meta nfproto '!=' ipv6 accept
"$NFT" add rule inet surflare output log level warn prefix '"oifname br-lan "' accept
[ "$("$NFT" -a list chain inet surflare output | dns_preempt_lines | wc -l)" -eq 3 ]
[ "$("$NFT" -nn -a list chain inet surflare output | dns_preempt_lines | wc -l)" -eq 3 ]
"$NFT" flush chain inet surflare prerouting
"$NFT" flush chain inet surflare output
printf 'PASS native nft renders sw_lan_tproxy log/counter options and nft -nn numeric protocols cleanly\n'

# Exercise the Python probe_dns body directly over loopback against real UDP
# sockets for no-verdict (3), mismatch (1), timeout (1), and matching txid (0).
DNSPY=/usr/bin/python3
DNS_PROBE_ADDR=no-such-host.invalid
export DNSPY DNS_PROBE_ADDR
probe_rc=0
probe_dns || probe_rc=$?
[ "$probe_rc" -eq 3 ]

start_udp_responder() {
	python3 -c '
import socket, struct, sys
mode, flag = sys.argv[1], sys.argv[2]
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
s.bind(("127.0.0.1", 53))
open(flag, "w").close()
data, addr = s.recvfrom(512)
if mode == "match":
    s.sendto(data[:2] + struct.pack(">HHHHH", 0x8180, 1, 0, 0, 0) + data[12:], addr)
elif mode == "mismatch":
    tid = struct.unpack(">H", data[:2])[0] ^ 1
    s.sendto(struct.pack(">H", tid) + b"\x81\x80\x00\x01\x00\x00\x00\x00\x00\x00" + data[12:], addr)
elif mode == "drop":
    pass
s.close()
' "$1" "$2" &
	_srv_pid=$!
	_w=0
	while [ ! -f "$2" ] && [ "$_w" -lt 100 ]; do
		sleep 0.05
		_w=$((_w + 1))
	done
	[ -f "$2" ]
}

DNS_PROBE_ADDR=127.0.0.1
export DNS_PROBE_ADDR
rm -f "$TMP/udp.ready"
start_udp_responder mismatch "$TMP/udp.ready"
probe_rc=0
probe_dns || probe_rc=$?
wait "$_srv_pid" 2>/dev/null || true
[ "$probe_rc" -eq 1 ]

rm -f "$TMP/udp.ready"
start_udp_responder drop "$TMP/udp.ready"
probe_rc=0
probe_dns || probe_rc=$?
wait "$_srv_pid" 2>/dev/null || true
[ "$probe_rc" -eq 1 ]

rm -f "$TMP/udp.ready"
start_udp_responder match "$TMP/udp.ready"
probe_rc=0
probe_dns || probe_rc=$?
wait "$_srv_pid" 2>/dev/null || true
[ "$probe_rc" -eq 0 ]
printf 'PASS native probe body distinguishes no-verdict (3), mismatch/timeout (1), and matching txid (0)\n'

# Verify dns_preempt_lines joins wrapped multi-line rules before evaluation.
wrapped_exempt_out=$(printf '%s\n' \
	'table inet surflare {' \
	'	chain output { # handle 1' \
	'		type route hook output priority mangle; policy accept;' \
	'		ip daddr { 10.0.0.0/8,' \
	'			192.168.0.0/16 } accept # handle 55' \
	'		ip6 daddr { ::1/128,' \
	'			fe80::/10 } accept # handle 56' \
	'	}' \
	'}' | dns_preempt_lines)
[ -z "$wrapped_exempt_out" ]
wrapped_preempt_out=$(printf '%s\n' \
	'table inet surflare {' \
	'	chain output { # handle 1' \
	'		type route hook output priority mangle; policy accept;' \
	'		udp dport { 53,' \
	'			853 } meta mark set 0x00000001 accept # handle 57' \
	'	}' \
	'}' | dns_preempt_lines)
[ "$(printf '%s\n' "$wrapped_preempt_out" | wc -l)" -eq 1 ]
printf '%s\n' "$wrapped_preempt_out" | grep -q '# handle 57$'
printf 'PASS wrapped multi-line exemptions and preemptors classify accurately\n'

# Exercise anchor/order helpers against real nft / nft -nn, meta nfproto 2 normalization,
# and surflare_watchdog.sh numeric-6 paths against real nft -nn output.
"$NFT" flush chain inet sw_lan_tproxy prerouting
"$NFT" add rule inet sw_lan_tproxy prerouting iifname '"br-lan"' meta nfproto ipv4 meta l4proto tcp tproxy ip to ":$PORT" meta mark set "$MARK" ct mark set 0x200 accept comment "$COMMENT"
"$NFT" add rule inet sw_lan_tproxy prerouting iifname '"br-lan"' meta nfproto ipv4 meta l4proto tcp tproxy ip to :10800 meta mark set 0x1 accept
_nbins=("$NFT")
[ -x "$TMP/nft-nn" ] && _nbins+=("$TMP/nft-nn")
for _nbin in "${_nbins[@]}"; do
	[ -n "$(NFT="$_nbin" surflare_handle)" ]
	[ "$(NFT="$_nbin" data_anchor)" = "$(NFT="$_nbin" surflare_handle)" ]
	[ -z "$(
		trap - ERR
		set +Eo pipefail
		NFT="$_nbin" tombstone_handle || true
	)" ]
	[ -z "$(
		trap - ERR
		set +Eo pipefail
		NFT="$_nbin" retired_anchor_handle || true
	)" ]
	NFT="$_nbin" order_ok
done

"$NFT" flush chain inet sw_lan_tproxy prerouting
"$NFT" add rule inet sw_lan_tproxy prerouting iifname '"br-lan"' meta nfproto ipv4 meta l4proto tcp tproxy ip to ":$PORT" meta mark set "$MARK" ct mark set 0x200 accept comment "$COMMENT"
"$NFT" add rule inet sw_lan_tproxy prerouting iifname '"br-lan"' meta nfproto ipv4 meta l4proto tcp reject with tcp reset comment '"surflare-retired"'
for _nbin in "${_nbins[@]}"; do
	[ -z "$(
		trap - ERR
		set +Eo pipefail
		NFT="$_nbin" surflare_handle || true
	)" ]
	[ -n "$(NFT="$_nbin" retired_anchor_handle)" ]
	[ "$(NFT="$_nbin" data_anchor)" = "$(NFT="$_nbin" retired_anchor_handle)" ]
	[ "$(NFT="$_nbin" tombstone_handle)" = "$(NFT="$_nbin" retired_anchor_handle)" ]
	NFT="$_nbin" order_before_tombstone
	NFT="$_nbin" order_ok
done

"$NFT" flush chain inet sw_lan_tproxy prerouting
"$NFT" add rule inet sw_lan_tproxy prerouting iifname '"br-lan"' meta nfproto ipv4 meta l4proto tcp reject with tcp reset comment '"surflare-retired"'
"$NFT" add rule inet sw_lan_tproxy prerouting iifname '"br-lan"' meta nfproto ipv4 meta l4proto tcp tproxy ip to ":$PORT" meta mark set "$MARK" ct mark set 0x200 accept comment "$COMMENT"
for _nbin in "${_nbins[@]}"; do
	! NFT="$_nbin" order_before_tombstone
	! NFT="$_nbin" order_ok
done
"$NFT" flush chain inet sw_lan_tproxy prerouting

# Verify numeric meta nfproto 2 normalization across rule_ok, owned_dns_lines, and dns_preempt_lines.
cat >"$TMP/nft-nfproto2" <<'EOF'
#!/bin/sh
cat <<'RULES'
table inet sw_lan_tproxy { # handle 1
	chain prerouting { # handle 2
		type filter hook prerouting priority mangle; policy accept;
		iifname "br-lan" meta nfproto 2 meta l4proto 6 tproxy ip to :7895 meta mark set 0x00000002 ct mark set 0x00000200 accept comment "zoro-exit" # handle 99
	}
}
RULES
EOF
chmod 755 "$TMP/nft-nfproto2"
NFT="$TMP/nft-nfproto2" rule_ok
[ "$(printf 'table inet surflare {\n\tchain output {\n\t\tmeta nfproto 2 udp dport 53 meta mark set 0x00000002 accept comment "zoro-exit" # handle 97\n\t}\n}\n' | owned_dns_lines surflare output)" = 'meta nfproto 2 udp dport 53 meta mark set 0x00000002 accept comment "zoro-exit" # handle 97' ]
[ "$(printf 'table inet surflare {\n\tchain output {\n\t\tmeta nfproto 2 meta l4proto != 1 accept # handle 98\n\t}\n}\n' | dns_preempt_lines | wc -l)" -eq 1 ]

# Exercise watchdog numeric-6 functions against real nft numeric-protocol output:
# bare nft when /etc/protocols is absent, bind-masked /etc/protocols when CAP_SYS_ADMIN
# is present, or --numeric-proto in capability-dropped containers (avoiding -nn,
# which also numerifies fib daddr type local -> 2).
mkdir -p "$TMP/wd_bin" "$TMP/wd_alert_stamps"
cat >"$TMP/wd_bin/nft" <<'EOF'
#!/bin/sh
if [ ! -r /etc/protocols ]; then
	exec /usr/sbin/nft "$@"
elif /usr/bin/unshare -m /bin/sh -c 'mount --bind /dev/null /etc/protocols 2>/dev/null' 2>/dev/null; then
	exec /usr/bin/unshare -m /bin/sh -c 'mount --bind /dev/null /etc/protocols && exec /usr/sbin/nft "$@"' -- "$@"
else
	exec /usr/sbin/nft --numeric-proto "$@"
fi
EOF
chmod 755 "$TMP/wd_bin/nft"
cat >"$TMP/wd_mode.conf" <<'EOF'
MODE="rule"
SESSION_MODE="retired"
EOF
printf 'on\n' >"$TMP/zoro.state"
printf 'table inet sw_lan_tproxy {\n}\n' >"$TMP/tproxy.nft"
md5sum "$TMP/tproxy.nft" >"$TMP/tproxy.stamp"

"$NFT" flush chain inet sw_lan_tproxy prerouting
"$NFT" add rule inet sw_lan_tproxy prerouting iifname '"br-lan"' meta nfproto ipv4 meta l4proto tcp tproxy ip to :10800 meta mark set 0x1 accept

"$NFT" delete table inet surflare 2>/dev/null || true
"$NFT" -f - <<'EOF'
table inet surflare {
	set cn_output {
		type ipv4_addr
		flags interval
	}
	chain output {
		type route hook output priority mangle; policy accept;
		oifname "lo" accept
		meta mark 0x000000ff accept
		fib daddr type local accept
		ip daddr @cn_output accept
		meta nfproto ipv4 meta l4proto tcp meta mark set 0x00000002 accept
	}
	chain prerouting {
		type filter hook prerouting priority mangle; policy accept;
	}
}
EOF

(
	trap - ERR
	set +Eeuo pipefail
	PATH="$TMP/wd_bin:$PATH"
	export PATH
	export SURFLARE_MODE_CONF="$TMP/wd_mode.conf"
	export SURFLARE_NFT_LOCK="$TMP/wd.lock"
	# shellcheck disable=SC1091
	. "$ROOT/surflare_watchdog.sh" --source-only
	# shellcheck disable=SC2329
	log() { :; }
	# shellcheck disable=SC2329
	_load_tproxy_cn_direct() { return 0; }
	# shellcheck disable=SC2329
	_deliver_alert() { printf '%s|%s\n' "$1" "$4" >>"$TMP/wd.alerts"; }
	# shellcheck disable=SC2329
	curl() { return 1; }

	nft list chain inet sw_lan_tproxy prerouting | grep -q 'meta l4proto 6' || exit 1

	_tombstone_tproxy
	nft list chain inet sw_lan_tproxy prerouting | grep -Eq 'iifname "br-lan" meta l4proto (tcp|6) reject with tcp reset' || exit 1
	! nft list chain inet sw_lan_tproxy prerouting | grep -Eq 'iifname "br-lan" reject([[:space:]]|$)' || exit 1
	! nft list chain inet sw_lan_tproxy prerouting | grep -q 'tproxy.*10800' || exit 1

	"$NFT" flush chain inet sw_lan_tproxy prerouting
	"$NFT" add rule inet sw_lan_tproxy prerouting iifname '"br-lan"' meta nfproto ipv4 meta l4proto tcp reject with tcp reset comment '"surflare-retired"'
	SURFLARE_LAN_TPROXY_NFT="$TMP/tproxy.nft"
	TPROXY_NFT_STAMP="$TMP/tproxy.stamp"
	_tproxy_md5_check_ts=$(date +%s)
	_rc=0
	_lan_tproxy_needs_restore || _rc=$?
	[ "$_rc" -eq 1 ] || exit 1
	"$NFT" flush chain inet sw_lan_tproxy prerouting
	_lan_tproxy_needs_restore || exit 1

	_rc=0
	_retired_substrate_needs_install || _rc=$?
	[ "$_rc" -eq 1 ] || exit 1
	"$NFT" flush chain inet surflare output
	"$NFT" add rule inet surflare output meta nfproto ipv4 meta l4proto udp meta mark set 0x00000002 accept
	_retired_substrate_needs_install || exit 1

	"$NFT" flush chain inet sw_lan_tproxy prerouting
	"$NFT" add rule inet sw_lan_tproxy prerouting iifname '"br-lan"' meta nfproto ipv4 meta l4proto tcp tproxy ip to :7895 meta mark set "$MARK" ct mark set 0x200 accept comment "$COMMENT"
	ZORO_STATE_FILE="$TMP/zoro.state"
	ZORO_ALERT_STAMP_DIR="$TMP/wd_alert_stamps"
	ZORO_UPLINK_INTERVAL=0
	_zoro_uplink_last=0
	: >"$TMP/wd.alerts"
	_zoro_uplink_alert
	wait
	grep -qx 'surflare: Zoro uplink down|fault:zoro-uplink-down' "$TMP/wd.alerts" || exit 1
)

printf 'PASS native nft covers zoro-exit anchor/order helpers, meta nfproto 2, and watchdog numeric-6 paths\n'
