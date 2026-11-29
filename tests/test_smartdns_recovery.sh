#!/bin/bash
# Run the SmartDNS recovery unit, protocol, process, config, and budget tests.
set -u
exec /usr/bin/python3 -B "$(dirname "$0")/test_smartdns_recovery.py"
