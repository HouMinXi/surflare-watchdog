#!/bin/bash
# Run the shipped maintenance block against real sets in a private lab.
set -eu
ROOT=$(cd "$(dirname "$0")/.." && pwd)
MODE=${1:-rule}
case "$MODE" in
rule | global) ;;
*) exit 3 ;;
esac
if ! command -v bwrap >/dev/null || ! command -v nft >/dev/null ||
	! command -v jq >/dev/null || ! unshare -Urn true 2>/dev/null; then
	echo 'SKIP: a private network namespace, bwrap, nft and jq are required'
	exit 2
fi

# No callable inner mode and no host config mounts.
exec bwrap --die-with-parent --unshare-user --uid 0 --gid 0 \
	--unshare-net --unshare-pid --unshare-ipc --cap-add CAP_NET_ADMIN \
	--ro-bind /usr /usr --symlink usr/bin /bin --symlink usr/lib /lib \
	--symlink usr/lib64 /lib64 --proc /proc --dev /dev \
	--tmpfs /etc --tmpfs /var --tmpfs /tmp --tmpfs /run \
	--tmpfs /usr/local --ro-bind "$ROOT/surflare_watchdog.sh" /watchdog.sh \
	--ro-bind "$ROOT/router/$MODE/surflare-lan-tproxy.nft" /template.nft \
	--chdir /tmp --clearenv --setenv PATH /usr/local/bin:/usr/bin:/bin \
	--setenv HOST_NET "$(readlink /proc/self/ns/net)" -- /bin/bash -s <<'LAB'
set -eo pipefail
[[ $(readlink /proc/self/ns/net) != "$HOST_NET" ]]
[[ $(ip -j link show | jq -r '.[].ifname') == lo ]]
[[ $(ip -j route show default) == '[]' ]]
mkdir -p /usr/local/bin /etc/surflare /var/lock
printf 'DISTRIB_ID=OpenWrt\n' >/etc/openwrt_release
: >/dev/kmsg
# --tmpfs /tmp is private to this bwrap session; keep variable-prefixed paths
# for test_suite_isolation.sh while matching production's /tmp/dhcp.leases.
_RT=/tmp
LABTMP=$(mktemp -d)
trap 'rm -rf "$LABTMP"' EXIT
# Observe writes, or make the kernel reject an otherwise valid batch.
cat >/usr/local/bin/nft <<NFT_STUB
#!/bin/bash
case "\$*" in
'-j list set inet sw_lan_tproxy auto_bypass')
	if [ -e "$LABTMP/fail-read" ]; then exit 1; fi
	;;
'-f -')
	batch=\$(cat) || exit 1
	printf '%s\n' "\$batch" >>"$LABTMP/writes"
	if [ -e "$LABTMP/fail-write" ]; then
		batch+=\$'\\nadd element ip dns_enforce absent { 192.0.2.77 }'
	fi
	rc=0
	/usr/bin/nft "\$@" <<<"\${batch}" || rc=\$?
	printf '%s\n' "\$rc" >>"$LABTMP/write-status"
	exit "\$rc"
	;;
'flush set '* | 'add element '*)
	printf '%s\n' "\$*" >>"$LABTMP/writes"
	;;
esac
exec /usr/bin/nft "\$@"
NFT_STUB
chmod 0755 /usr/local/bin/nft
set +e
# shellcheck disable=SC1091
. /watchdog.sh --source-only
set -e
log() { printf '%s\n' "$*" >&2; }

awk '
	/^\t# (Sync auto_bypass IPs to dns_enforce|Reconcile IPv4 device bypass)/ {
		copy=1
	}
	/^\t# IPv6 prefixes change without a reconnect/ {exit}
	copy {print}
' /watchdog.sh >"$LABTMP/tick.sh"
[ -s "$LABTMP/tick.sh" ]
bash -n "$LABTMP/tick.sh"
# shellcheck disable=SC1091
tick() { . "$LABTMP/tick.sh" || :; }

/usr/bin/nft -f /template.nft
_ensure_dns_enforce
/usr/bin/nft 'add table inet killswitch; add set inet killswitch bypass_src { type ipv4_addr; }'
: >"$LABTMP/writes"
now=$(date +%s)
lease() { printf '%s 02:00:00:00:ab:%s 192.0.2.%s fixture *\n' "$1" "$2" "$3"; }
write_leases() {
	cat >"$_RT/dhcp.leases"
	# Sample a finished file, independent of scheduling.
	touch -d "@$((now - 5))" "$_RT/dhcp.leases"
}
cat >"$BYPASS_LAN_MACS_FILE" <<'MACS'
02:00:00:00:AB:31  # first
02:00:00:00:ab:32  # later
MACS
a=192.0.2.31 b=192.0.2.32 c=192.0.2.33 auto=192.0.2.50
n=0 failed=0
members() {
	/usr/bin/nft -j list set "$@" | jq -er '
		.nftables[] | .set? | select(.) | (.elem // []) | sort | join(",")'
}
expect() {
	local title=$1 want=$2 mirror=${3-$2} forward_want=${4-${3-$2}}
	local have forward dns
	have=$(members inet sw_lan_tproxy bypass_devices)
	forward=$(members inet killswitch bypass_src)
	dns=$(members ip dns_enforce vpn_bypass)
	n=$((n + 1))
	if [[ $have == "$want" && $forward == "$forward_want" && $dns == "$mirror" ]]; then
		printf 'PASS: %s\n' "$title"
	else
		printf 'FAIL: %s (ingress=%s forward=%s dns=%s)\n' \
			"$title" "$have" "$forward" "$dns"
		failed=$((failed + 1))
	fi
}
check() {
	local title=$1
	shift
	n=$((n + 1))
	if "$@"; then
		printf 'PASS: %s\n' "$title"
	else
		printf 'FAIL: %s\n' "$title"
		failed=$((failed + 1))
	fi
}
empty_writes() { [ ! -s "$LABTMP/writes" ]; }

{ lease "$((now + 600))" 31 31; lease 0 40 40; } | write_leases
tick
expect 'first valid lease fills the empty sets' "$a"
{ lease "$((now + 600))" 31 31; lease 0 32 32; lease 0 40 40; } | write_leases
tick
expect 'second lease repairs three nonempty sets' "$a,$b"
/usr/bin/nft flush set inet killswitch bypass_src
/usr/bin/nft flush set ip dns_enforce vpn_bypass
tick
expect 'fallen mirrors refill while ingress is already correct' "$a,$b"
: >"$LABTMP/writes"
tick
check 'same membership does not issue a write' empty_writes

# Make the next observations independent of the preceding cases.
/usr/bin/nft "flush set inet sw_lan_tproxy bypass_devices; add element inet sw_lan_tproxy bypass_devices { $a,$b }"
/usr/bin/nft "flush set inet killswitch bypass_src; add element inet killswitch bypass_src { $a,$b }"
/usr/bin/nft "flush set ip dns_enforce vpn_bypass; add element ip dns_enforce vpn_bypass { $a,$b }"
/usr/bin/nft "add element inet sw_lan_tproxy auto_bypass { $auto }"
{ lease "$((now - 5))" 31 31; lease 0 32 33; lease 0 40 31; } | write_leases
tick
expect 'changed and expired addresses are removed; dynamic address is mirrored' \
	"$c" "$c,$auto"

mv "$_RT/dhcp.leases" "$LABTMP/saved.leases"
: >"$LABTMP/writes"
tick
expect 'missing lease file retains all three sets' "$c" "$c,$auto"
check 'missing lease file does not issue a write' empty_writes
mv "$LABTMP/saved.leases" "$_RT/dhcp.leases"
printf '0 02:00:00:00:ab:32 invalid fixture *\n' | write_leases
: >"$LABTMP/writes"
tick
expect 'malformed lease data retains all three sets' "$c" "$c,$auto"
check 'malformed lease data does not issue a write' empty_writes
lease 0 32 33 | write_leases
/usr/bin/nft "delete element inet sw_lan_tproxy auto_bypass { $auto }"
: >"$LABTMP/fail-read"
: >"$LABTMP/writes"
tick
expect 'failed set read retains all three sets' "$c" "$c,$auto"
check 'failed set read does not issue a write' empty_writes
rm "$LABTMP/fail-read"
tick
expect 'retry after a read failure removes the expired dynamic address' "$c"

lease 0 32 32 | write_leases
: >"$LABTMP/fail-write"
: >"$LABTMP/write-status"
: >"$LABTMP/writes"
tick
expect 'rejected transaction retains all three sets' "$c"
check 'the real nft batch failed' grep -Eq '^[1-9][0-9]*$' "$LABTMP/write-status"
rm "$LABTMP/fail-write"
tick
expect 'next healthy tick retries a rejected transaction' "$b"

: >"$_RT/dhcp.leases"
fixed_now=$(stat -c %Y "$_RT/dhcp.leases")
date() { printf '%s\n' "$fixed_now"; }
: >"$LABTMP/writes"
tick
unset -f date
expect 'a just-truncated lease file cannot revoke a device' "$b"
check 'recent lease rewrite does not issue a write' empty_writes

# Clock rollback: lease file mtime in the future must defer on first sight
# and then converge after 2s rather than stalling until wall clock catches up.
rollback_now=$now
lease 0 32 33 >"$_RT/dhcp.leases"
touch -d "@$((rollback_now + 3600))" "$_RT/dhcp.leases"
date() { printf '%s\n' "$rollback_now"; }
: >"$LABTMP/writes"
tick
expect 'future lease mtime after clock rollback defers on first observation' "$b"
check 'first clock-rollback observation does not issue a write' empty_writes
date() { printf '%s\n' "$((rollback_now + 3))"; }
tick
expect 'settled future lease mtime converges after observation window' "$c"
: >"$LABTMP/writes"
date() { printf '%s\n' "$((rollback_now + 4))"; }
tick
unset -f date
check 'settled future lease mtime stays converged without churn' empty_writes

lease 0 32 32 | write_leases
tick
expect 'restored clock state updates back to valid lease' "$b"

: | write_leases
tick
expect 'stable empty lease file revokes the last managed address' ''
: >"$LABTMP/writes"
tick
check 'empty state does not churn' empty_writes

BYPASS_LAN_DEVICES="$a $a"
lease 0 32 32 | write_leases
/usr/bin/nft delete table ip dns_enforce
/usr/bin/nft delete table inet killswitch
tick
check 'static and leased addresses converge without optional tables' \
	[ "$(members inet sw_lan_tproxy bypass_devices)" = "$a,$b" ]
/usr/bin/nft 'add table inet killswitch; add set inet killswitch bypass_src { type ipv4_addr; }'
_ensure_dns_enforce
tick
expect 'recreated mirrors converge on the next tick' "$a,$b"

# No configured list: manual ingress and forwarding entries still count.
BYPASS_LAN_DEVICES=''
mv "$BYPASS_LAN_MACS_FILE" "$LABTMP/saved.macs"
/usr/bin/nft "add element inet sw_lan_tproxy auto_bypass { $auto }"
/usr/bin/nft "add element inet killswitch bypass_src { $c }"
: >"$LABTMP/writes"
tick
expect 'without a configured list, manual state and dynamic bypass survive' \
	"$a,$b" "$a,$b,$auto" "$a,$b,$c,$auto"
: >"$LABTMP/writes"
tick
check 'the no-config path also settles without writes' empty_writes
/usr/bin/nft 'delete table inet killswitch; add table inet killswitch; add set inet killswitch bypass_src { type ipv4_addr; }'
: >"$LABTMP/writes"
_update_bypass_devices
expect 'empty rebuilt killswitch bypass_src refills manual ingress and dynamic bypass without a configured list' \
	"$a,$b" "$a,$b,$auto" "$a,$b,$auto"
/usr/bin/nft "add element inet killswitch bypass_src { $c }"
: >"$LABTMP/writes"
tick
expect 'rebuilt killswitch keeps later manual forwarding exception alongside manual ingress' \
	"$a,$b" "$a,$b,$auto" "$a,$b,$c,$auto"
: >"$LABTMP/writes"
tick
check 'rebuilt no-config path settles without writes' empty_writes

# Exercise refactored _update_bypass_devices() and _reconcile_bypass_ipv6() parity & revocation.
mv "$LABTMP/saved.macs" "$BYPASS_LAN_MACS_FILE"
cat >"$BYPASS_LAN_MACS_FILE" <<'MACS'
02:00:00:00:AB:31
02:00:00:00:ab:32
MACS
/usr/bin/nft 'add set inet killswitch bypass_src6 { type ipv6_addr; }'
/usr/bin/nft 'flush set inet killswitch bypass_src6; add element inet killswitch bypass_src6 { 2001:db8:dead::99 }'
/usr/bin/nft 'flush set inet sw_lan_tproxy bypass_devices6; add element inet sw_lan_tproxy bypass_devices6 { 2001:db8:dead::99 }'
/usr/bin/nft flush set inet sw_lan_tproxy auto_bypass
{
	lease 0 31 31
	lease 0 32 32
} | write_leases
: >"$LABTMP/v6_neigh"
ip() {
	if [ "${1:-}" = "-6" ] && [ "${2:-}" = "neigh" ]; then
		cat "$LABTMP/v6_neigh" 2>/dev/null || true
		return 0
	fi
	command ip "$@"
}
_update_bypass_devices
expect 'IPv4-only _update_bypass_devices reconciles bypass sets' "$a,$b"
check 'IPv4-only resolved4 flushes stale bypass_devices6' \
	[ -z "$(members inet sw_lan_tproxy bypass_devices6)" ]
check 'IPv4-only resolved4 flushes stale killswitch bypass_src6' \
	[ -z "$(members inet killswitch bypass_src6)" ]

cat >"$LABTMP/v6_neigh" <<'V6'
2001:db8:77::31 dev br-lan lladdr 02:00:00:00:ab:31 REACHABLE
2001:db8:77::31 dev br-lan lladdr 02:00:00:00:ab:31 STALE
2001:db8:77::32 dev br-lan lladdr 02:00:00:00:ab:32 REACHABLE
fe80::32 dev br-lan lladdr 02:00:00:00:ab:32 REACHABLE
V6
paste() { return 127; }
set +eo pipefail
_update_bypass_devices
set -eo pipefail
unset -f paste
check 'dual-stack _update_bypass_devices updates bypass_devices6 without link-local' \
	[ "$(members inet sw_lan_tproxy bypass_devices6)" = "2001:db8:77::31,2001:db8:77::32" ]
check 'dual-stack _update_bypass_devices updates killswitch bypass_src6' \
	[ "$(members inet killswitch bypass_src6)" = "2001:db8:77::31,2001:db8:77::32" ]

: >"$LABTMP/v6_neigh"
_update_bypass_devices
check 'expired IPv6 neighbor with valid IPv4 flushes bypass_devices6' \
	[ -z "$(members inet sw_lan_tproxy bypass_devices6)" ]
check 'expired IPv6 neighbor with valid IPv4 flushes killswitch bypass_src6' \
	[ -z "$(members inet killswitch bypass_src6)" ]

cat >"$LABTMP/v6_neigh" <<'V6'
2001:db8:77::31 dev br-lan lladdr 02:00:00:00:ab:31 REACHABLE
2001:db8:77::32 dev br-lan lladdr 02:00:00:00:ab:32 REACHABLE
V6
_update_bypass_devices
: >"$LABTMP/v6_neigh"
mv "$_RT/dhcp.leases" "$LABTMP/saved.leases"
_update_bypass_devices
check 'deferred IPv4 refresh retains bypass_devices6 when v6 neighbor table is empty' \
	[ "$(members inet sw_lan_tproxy bypass_devices6)" = "2001:db8:77::31,2001:db8:77::32" ]
check 'deferred IPv4 refresh retains killswitch bypass_src6 when v6 neighbor table is empty' \
	[ "$(members inet killswitch bypass_src6)" = "2001:db8:77::31,2001:db8:77::32" ]
mv "$LABTMP/saved.leases" "$_RT/dhcp.leases"

: | write_leases
_update_bypass_devices
expect 'empty leases with configured MAC file revoke IPv4 bypass sets' ''
check 'empty leases with configured MAC file flush bypass_devices6' \
	[ -z "$(members inet sw_lan_tproxy bypass_devices6)" ]
check 'empty leases with configured MAC file flush killswitch bypass_src6' \
	[ -z "$(members inet killswitch bypass_src6)" ]

{
	lease 0 31 31
	lease 0 32 32
} | write_leases
cat >"$LABTMP/v6_neigh" <<'V6'
2001:db8:77::31 dev br-lan lladdr 02:00:00:00:ab:31 REACHABLE
2001:db8:77::32 dev br-lan lladdr 02:00:00:00:ab:32 REACHABLE
V6
_reconcile_bypass_ipv6
check '_reconcile_bypass_ipv6 populates bypass_devices6 from neighbor table' \
	[ "$(members inet sw_lan_tproxy bypass_devices6)" = "2001:db8:77::31,2001:db8:77::32" ]
check '_reconcile_bypass_ipv6 populates killswitch bypass_src6 from neighbor table' \
	[ "$(members inet killswitch bypass_src6)" = "2001:db8:77::31,2001:db8:77::32" ]

: >"$LABTMP/v6_neigh"
: >"$LABTMP/writes"
_reconcile_bypass_ipv6
check 'quiet host retention keeps bypass_devices6 on empty neighbor table' \
	[ "$(members inet sw_lan_tproxy bypass_devices6)" = "2001:db8:77::31,2001:db8:77::32" ]
check 'quiet host retention keeps killswitch bypass_src6 on empty neighbor table' \
	[ "$(members inet killswitch bypass_src6)" = "2001:db8:77::31,2001:db8:77::32" ]
check 'quiet host retention performs zero writes' empty_writes

cat >"$LABTMP/v6_neigh" <<'V6'
2001:db8:77::31 dev br-lan lladdr 02:00:00:00:ab:31 REACHABLE
2001:db8:77::32 dev br-lan lladdr 02:00:00:00:ab:32 REACHABLE
V6
printf '02:00:00:00:ab:32\n' >"$BYPASS_LAN_MACS_FILE"
_reconcile_bypass_ipv6
check 'removing one MAC from bypass file revokes its IPv6 from bypass_devices6' \
	[ "$(members inet sw_lan_tproxy bypass_devices6)" = "2001:db8:77::32" ]
check 'removing one MAC from bypass file revokes its IPv6 from killswitch bypass_src6' \
	[ "$(members inet killswitch bypass_src6)" = "2001:db8:77::32" ]

printf '# all bypass MACs removed\n' >"$BYPASS_LAN_MACS_FILE"
_reconcile_bypass_ipv6
check 'emptying bypass MAC file flushes bypass_devices6' \
	[ -z "$(members inet sw_lan_tproxy bypass_devices6)" ]
check 'emptying bypass MAC file flushes killswitch bypass_src6' \
	[ -z "$(members inet killswitch bypass_src6)" ]
: >"$LABTMP/writes"
_reconcile_bypass_ipv6
check 'empty bypass MAC file settles without repeated writes' empty_writes
unset -f ip

printf 'RESULT: %s checks, %s failures\n' "$n" "$failed"
[ "$failed" -eq 0 ]
LAB
