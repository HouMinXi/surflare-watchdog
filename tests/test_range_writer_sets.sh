#!/usr/bin/env bash
# Test suite gate for range writer set boundaries, live migration, and fix-site injections.
set -u
cd "$(dirname "$0")/.." || exit 1

if ! python3 tests/test_range_writer_sets.py --injections; then
	echo "FAIL: test_range_writer_sets"
	exit 1
fi
echo "PASS: test_range_writer_sets"
exit 0
