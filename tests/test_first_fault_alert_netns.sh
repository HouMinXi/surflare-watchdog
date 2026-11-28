#!/bin/bash
# Run first-fault and alert delivery against this checkout in private namespaces.
# Exits 2 with SKIP: when bwrap user/net namespaces or tools are unavailable.
set -u
cd "$(dirname "$0")/.." || exit 1

for _req in bwrap unshare nsenter ip nft dnsmasq curl openssl jq flock python3; do
	if ! command -v "$_req" >/dev/null 2>&1; then
		echo "SKIP: missing required tool $_req"
		exit 2
	fi
done

if ! bwrap --unshare-user --uid 0 --gid 0 --cap-add ALL --unshare-net \
	--ro-bind /usr /usr --symlink usr/bin /bin --symlink usr/bin /sbin \
	--symlink usr/lib /lib --symlink usr/lib64 /lib64 \
	--proc /proc --dev /dev /bin/true >/dev/null 2>&1; then
	echo "SKIP: bwrap user/net namespaces unavailable in this environment"
	exit 2
fi

TMP=$(mktemp -d) || exit 1
cleanup() {
	rm -rf "$TMP" 2>/dev/null || true
}
trap cleanup EXIT

env -i PATH=/usr/local/bin:/usr/bin:/bin /usr/bin/python3 -I -B \
	tests/first_fault_alert_lab.py --all --out-dir "$TMP"
