#!/usr/bin/env bash
# Kernel netns reproduction and post-fix verification wrapper for the range writer.
set -u
cd "$(dirname "$0")/.." || exit 1

if ! command -v unshare >/dev/null 2>&1 || ! unshare -Urn true >/dev/null 2>&1; then
	echo "SKIP: unshare -Urn unavailable"
	exit 2
fi
if ! command -v nft >/dev/null 2>&1 || ! command -v gcc >/dev/null 2>&1; then
	echo "SKIP: nft or gcc unavailable"
	exit 2
fi
if ! command -v python3 >/dev/null 2>&1; then
	echo "SKIP: python3 unavailable"
	exit 2
fi

rc=0
python3 -I -B tests/range_writer_lab.py --repro-and-fix || rc=$?
if [ "$rc" -eq 2 ]; then
	echo "SKIP: range_writer_lab prerequisites missing"
	exit 2
fi
[ "$rc" -eq 0 ]
