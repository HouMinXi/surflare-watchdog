#!/bin/bash
# The merged tree must not be filtered by this machine's git configuration
set -u
cd "$(dirname "$0")/.." || exit 1
if ! command -v python3 >/dev/null 2>&1; then
	# The runner reads exit 2 plus a SKIP line as "not verified here"; a 127 would be
	# counted as a hard failure and say nothing about this code.
	echo "SKIP: python3 is not installed"
	exit 2
fi
exec python3 -I -B tests/range_writer_eol_lab.py
