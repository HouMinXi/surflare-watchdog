#!/bin/bash
# Isolated multi-namespace SmartDNS recovery and client DNS verification.
# Exits 2 with SKIP: when namespace or host binaries are unavailable.
set -u
cd "$(dirname "$0")/.." || exit 1

XRAY_BIN=""
_home_dir=$(getent passwd "$(id -u)" 2>/dev/null | cut -d: -f6)
for _xc in "$(command -v xray 2>/dev/null || true)" "${_home_dir:+$_home_dir/.local/bin/xray}" /usr/local/bin/xray /usr/bin/xray; do
	if [ -n "$_xc" ] && [ -x "$_xc" ]; then
		XRAY_BIN="$_xc"
		break
	fi
done

for _req in bwrap unshare nsenter ip nft dnsmasq curl ss jq python3 busybox gcc; do
	if ! command -v "$_req" >/dev/null 2>&1; then
		echo "SKIP: missing required tool $_req"
		exit 2
	fi
done
if [ -z "$XRAY_BIN" ]; then
	echo "SKIP: xray binary not found"
	exit 2
fi
if ! bwrap --unshare-user --uid 0 --gid 0 --cap-add ALL --unshare-net --ro-bind /usr /usr --symlink usr/bin /bin --symlink usr/lib /lib --symlink usr/lib64 /lib64 --proc /proc --dev /dev /bin/true >/dev/null 2>&1; then
	echo "SKIP: bwrap user/net namespaces unavailable in this environment"
	exit 2
fi

TMP=$(mktemp -d) || exit 1
cleanup() {
	rm -rf "$TMP" 2>/dev/null || true
}
trap cleanup EXIT

env -i PATH=/usr/local/bin:/usr/bin:/bin /usr/bin/python3 -I -B \
	tests/smartdns_recovery_lab.py --all --xray-bin "$XRAY_BIN" --out-dir "$TMP"
