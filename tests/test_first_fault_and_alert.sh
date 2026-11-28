#!/bin/bash
# Unit and main-loop wiring checks for first-fault capture and alert hardening.
set -u
cd "$(dirname "$0")/.." || exit 1
if ! command -v python3 >/dev/null 2>&1; then
	echo "SKIP: Python 3 is required for first-fault and alert unit tests"
	exit 2
fi
exec python3 -I -B tests/test_first_fault_and_alert.py
