#!/bin/bash
# --source-only: define functions but do not enter main loop.
# Used by test harnesses to source this file without triggering
# root checks, dependency checks, or the main loop.
if [ "${1:-}" = "--source-only" ]; then
	_SOURCE_ONLY=1
fi

# Surflare VPN watchdog + resume auto-reconnect
#
# Usage:
#   Daemon mode : sudo /usr/local/sbin/surflare_watchdog.sh
#   Wake hook   : called automatically by systemd-sleep (do not run manually)
#   Deploy      : # Run from repo root; set NODE below before copying (e.g. NODE="auto")
#                 sudo cp surflare_watchdog.sh /usr/local/sbin/
#                 sudo chown root:root /usr/local/sbin/surflare_watchdog.sh
#                 sudo chmod 755 /usr/local/sbin/surflare_watchdog.sh
#                 sudo ln -sf /usr/local/sbin/surflare_watchdog.sh \
#                     /etc/systemd/system-sleep/surflare-resume.sh
# View logs    : sudo dmesg | grep surflare_watchdog

# NODE is the catalog BASE name (no ISP suffix).  The live value lives
# in /etc/surflare/dedicated.conf as DED_NODE, same file the TUI
# supervisor reads, so a dedicated-IP change is one config edit and
# survives the next script deploy.  A hardcoded default here goes stale
# the moment the provider retires the address: startup then treats the
# dead label as operator intent and overrides a good saved rotation
# (2026-09-27: script still named 12.104.10.184 after the move to
# 12.104.12.149, and the restart pinned the retired row).
# ENABLED=0 or a missing/empty DED_NODE means the subscription lapsed:
# fall back to the first US city, which NODE validation already does.
NODE="Chicago"
if [ -f /etc/surflare/dedicated.conf ]; then
	_ded_en=$(grep -E '^[[:space:]]*ENABLED=' /etc/surflare/dedicated.conf 2>/dev/null | tail -1 | cut -d= -f2- | tr -d "\"'\r")
	_ded_node=$(grep -E '^[[:space:]]*DED_NODE=' /etc/surflare/dedicated.conf 2>/dev/null | tail -1 | cut -d= -f2- | tr -d "\"'\r")
	if [ "$_ded_en" = "1" ] && [ -n "$_ded_node" ]; then
		NODE="$_ded_node"
	fi
	unset _ded_en _ded_node
fi
# Hardcoded fallback holds CITIES ONLY.  A dedicated label here creates
# false membership when the catalog sync fails at startup: the pin checks
# would "find" it against unverified data and connect with a base name the
# CLI cannot resolve to a renamed row, producing a config sing-box refuses
# to start (FATAL, measured 2026-09-24).  The safe degraded mode for a
# failed startup sync is city rotation plus the deferred-pin retry.
NODE_CANDIDATES=("Chicago" "Miami" "Atlanta" "Los Angeles" "Dallas" "New York")  # fallback order; _sync_node_candidates rebuilds from `surflare nodes` at startup (dedicated IPs list in their own section and land first)
# Connection mode: loaded from /etc/surflare/mode.conf if present,
# otherwise resolved from PLATFORM (router->rule, laptop->global).
# Deploying surflare_watchdog.sh no longer resets the mode setting.
#   router "rule": surflare-proxy Smart Routing (CN direct, non-CN VPN).
#   router "global": all LAN TCP via VPN (QUIC rejected at nft); cn_direct for CN bypass.
#   laptop "global": all traffic through VPN; cn_ipv4 kernel-level CN bypass.
MODE=""
if [ -f /etc/surflare/mode.conf ]; then
	# Safe parse: only accept MODE= assignments, reject arbitrary shell code.
	_conf_mode=$(grep -E "^[[:space:]]*MODE=" /etc/surflare/mode.conf 2>/dev/null | tail -1 | cut -d= -f2- | tr -d "\"'")
	[ -n "$_conf_mode" ] && MODE="$_conf_mode"
fi
TRANSIT="Tokyo"                            # Transit server: "" = use TRANSIT_CANDIDATES (logged), "auto" = surflare picks (opaque)
TRANSIT_CANDIDATES=("Tokyo" "Los Angeles" "Seoul")  # 2026-10-09 chain probe of all 16 auto-pool relays: Tokyo 5/5 avg 1.8s, LA 5/5 2.0s, Seoul 5/5 3.7s; HK members dead or flaky. Transit city only picks the middle hop, the exit IP is unchanged.
TRANSIT_CONNECT_TIMEOUT=12             # max seconds for surflare connect per candidate
TRANSIT_ROUTE_READY_TIMEOUT=15        # max seconds to poll for routing readiness after connect
TRANSIT_PROBE_SETTLE=20              # seconds of quiet time for tunnel handshake after routing ready
DED_PIN_RETRY_WINDOW=600             # post-start window to keep re-trying the catalog for the dedicated pin
CHECK_INTERVAL=30                     # Exit IP check interval in seconds
DEGRADED_INTERVAL=10                  # Shortened interval when degraded (transient/fail > 0)
FAILBACK_THRESHOLD=3                  # Consecutive OK checks before leaving DEGRADED
FAIL_THRESHOLD=4                      # Consecutive failures before reconnect
FAIL_THRESHOLD_BASE=4                 # Base value for backoff reset
FAIL_THRESHOLD_MAX=16                 # Upper bound for adaptive backoff
LOCK_FILE=/run/surflare_watchdog.lock # Mutex lock to prevent concurrent reconnects
PIDFILE=/run/surflare_watchdog.pid    # PID file for reliable daemon shutdown
RESTART_MARKER=/run/surflare_watchdog.restart  # set by main loop before reconnect; cleanup checks it
ROTATION_STATE=/var/tmp/surflare_rotation  # Persists active node across restarts
STORM_DWELL_MAX=900                    # a session dying younger than this counts as storm-killed
STORM_DWELL_SESSIONS=3                 # this many consecutive short sessions = dwell-storm
DWELL_HISTORY=/run/surflare_dwell      # ring of recent session dwell times (seconds, one per line)
_dwell_storm_active=0                  # gate state: 1 while rotation is suppressed
CONGESTION_PROBE_TARGETS="223.5.5.5 114.114.114.114"  # two CN DNS anycasts, neither rides the tunnel
CONGESTION_RTT_MAX=500                 # ms; CN DNS avg RTT above this = uplink bufferbloat signature
CONGESTION_LOSS_MAX=30                 # % loss per target; with 3 probes 33% = one packet lost
CONGESTION_HOLD_MAX=1800               # s; reconnect suppressed at most this long while congested
_line_congested_active=0               # 1 while reconnects are held for line congestion
_line_congested_since=0                # epoch timestamp of the first congested verdict
_hold_exit_node=0                      # 1 = next reconnect keeps the exit (relay-path evidence)
DIAG_SACK_THRESHOLD=20                # % of packets with SACK blocks to flag transit degradation
DISCONNECT_SETTLE=1                   # seconds after surflare disconnect before killing processes
# The CLI can hang; when it does, the tombstone is already in place and the LAN
# stays blocked until this returns.  Everything else in this script that calls
# the CLI is bounded, so these are too.
DISCONNECT_TIMEOUT=30                 # seconds before surflare disconnect is abandoned
DISCONNECT_KILL_GRACE=5               # then SIGKILL: a TERM-ignoring CLI would otherwise wait forever
CONNECT_SETTLE=20                     # seconds after surflare connect --daemon for VPN to establish
DATAPLANE_SETTLE=60                       # max seconds to wait for data-plane ping after local state ready
LAST_REFRESH_FILE="/run/surflare_last_refresh"  # timestamp of last watchdog-initiated auth refresh (debug only)
NETWORK_WAIT_FALLBACK=15              # seconds to wait for network when nm-online is unavailable
NETWORK_WAIT_TIMEOUT=30               # nm-online timeout in seconds
PROCESS_EXIT_TIMEOUT=20               # seconds to wait for SIGTERM before escalating to SIGKILL
STORM_MAX=5                           # consecutive unconfirmed reconnects before cooling
STORM_COOLING=600                     # seconds to cool down after storm protection triggers
RECONNECT_RATE_WINDOW=600             # sliding window for rate limiter (seconds)
RECONNECT_RATE_MAX=3                  # max reconnects in window before cooldown
POST_RECONNECT_DNS_FLUSH=0           # 1=restart SmartDNS after reconnect to clear poisoned cache
                                      # Auth is reactive: binary manages JWT renewal (detour_refresh.go).
                                      # Watchdog calls refresh_auth only when surflare status
                                      # reports "not logged in" or "session expired".
LOGIN_RETRIES=5                       # max login attempts per refresh cycle
LOGIN_RETRY_DELAY=3                   # seconds between login retries
HEARTBEAT_INTERVAL=600                # seconds between periodic "VPN healthy" log entries (0=off)
SURFLARE_LATEST_JSON="https://www.surflare.com/files/download/latest.json"
SURFLARE_DOWNLOAD_BASE="https://www.surflare.com/files/download"
SURFLARE_WAN_IF="pppoe-wan"                 # direct WAN interface for upgrade probes
SURFLARE_UPGRADE_INTERVAL=21600           # 6h: probe cadence for new releases
SURFLARE_UPGRADE_SETTLE=30                # max seconds to wait for local state after restart
SURFLARE_UPGRADE_VERIFY=90                # seconds to poll local+egress after settle
SURFLARE_UPGRADE_POLL=10                  # seconds between verification polls
SURFLARE_PROBE_FAIL_ALERT=5               # consecutive probe failures before alerting
DIAG_GRACE_PERIOD=180                 # seconds: medium-severity diagnosis alerts wait this long before firing (0=off)
SERVERCHAN_DAILY_CAP=3               # max Server Chan messages per day when bridge is down (0=unlimited)
STORM_503_STATE="/run/surflare_503_state"  # urltest 503 counter (STATS / noise log only; not a verdict)
STORM_503_RECENT=90                   # seconds: a 503 whose last_epoch is older than this
                                     # means the storm has gone quiet
PROXY_BROKEN_GRACE=240                # seconds a PROXY_BROKEN verdict must persist before
                                     # the first reconnect fires.  A single-cycle verdict is
                                     # indistinguishable from a relay blip urltest would
                                     # ride out; teardown (tombstone + conntrack) is the
                                     # expensive, LAN-wide collateral action.
TPROXY_503_ROTATE_THRESHOLD=5         # tproxy 503 count in health window to trigger rotation
TPROXY_503_COOLDOWN=660                 # 600s health window + 60s margin for 2 cron refreshes (cron runs every 3 min)
EGRESS_STREAK_THRESHOLD=3              # consecutive dead egress checks that flip OK -> PROXY_BROKEN
EGRESS_STREAK_WINDOW=900               # seconds a streak stays valid without a new miss (stale -> restart at 1)
EGRESS_STREAK_STATE="/run/surflare_egress_streak"  # "<count> <ts> <auth_count>" written by check_vpn_health
EGRESS_DEGRADED_TIMEOUT=5              # seconds: a probe answered slower than this is "degraded" (slow-but-usable)
EGRESS_DEAD_TIMEOUT=15                 # seconds: no target answered within this is "dead" (user-path outage)
_BAND_WARNED=0                         # run-scoped: band-inversion warning logged once, not per probe
_EGRESS_DEGRADED=0                      # run-scoped: 1 while last egress probe was in the slow band
TPROXY_NFT_STAMP="/run/surflare_tproxy_nft.stamp"  # md5 of /etc/surflare-lan-tproxy.nft at last _restore_tproxy
ZORO_STATE_FILE="/etc/zoro-exit.requested"  # manual Zoro switch: "on" or "off"
ZORO_UPLINK_INTERVAL=300              # seconds between Zoro SOCKS probes while requested-on
NODE_HEALTH_FILE="/var/run/surflare_node_health.json"
NODE_ERR_ROTATE_THRESHOLD=50    # current-node outbound error count to trigger proactive rotation
NODE_ERR_HEALTHY_MAX=10         # candidate healthy threshold, aligned with _node_is_log_healthy (>10 = unhealthy). Absent key = 0 = healthy.
NODE_ERR_COOLDOWN=660           # seconds between proactive node-error rotation attempts (600s health window + 60s margin)
NODE_ERR_STORM_CONSECUTIVE=7    # consecutive all-candidates-unhealthy hits before relay-wide storm cooldown
NODE_HEALTH_WINDOW=600          # seconds; node_health.json freshness window (cron writes every 3 min)
# The cache sets are DNS caches: SmartDNS writes one resolved address per
# lookup.  A single address stays cached; any span of two or more addresses
# is not a DNS answer.  When tproxy has one and the
# killswitch set does not, the difference turns the whole span into a
# blackhole (GitHub/Google incident, 2026-11-11).
CN_DOMAIN_MIN_SPAN="${CN_DOMAIN_MIN_SPAN:-2}"   # IPv4 addresses; IPv6 flags any prefix below /128
CN_DOMAIN_GUARD_INTERVAL="${CN_DOMAIN_GUARD_INTERVAL:-60}"   # seconds between inspections
CN_DOMAIN_GUARD_TABLES="${CN_DOMAIN_GUARD_TABLES:-sw_lan_tproxy killswitch}"
CN_DOMAIN_GUARD_SETS="${CN_DOMAIN_GUARD_SETS:-cn_domain_ips cn6_domain_ips surflare_control gmail_smtp gmail_smtp6}"
# Only single-address SmartDNS caches may be guarded.  Sets that hold
# deliberate prefixes by design (ts_control, derp_asia, cn_direct) must
# never enter the list, even through the environment.
CN_DOMAIN_GUARD_ALLOWED_SETS="cn_domain_ips cn6_domain_ips surflare_control gmail_smtp gmail_smtp6"
CN_DOMAIN_GUARD_SUPPRESS="${CN_DOMAIN_GUARD_SUPPRESS:-3600}"   # seconds between pages for one outcome and cause
CN_DOMAIN_GUARD_LOG_SUPPRESS="${CN_DOMAIN_GUARD_LOG_SUPPRESS:-3600}"  # seconds between log records of one class
OBS_HEARTBEAT_EVERY=20                # log heartbeat every N observability probe runs (~10 min)
TRANSIENT_THRESHOLD=6                 # consecutive external timeouts (local state OK) before escalating to fail_count
AUTH_FAIL_THRESHOLD=3                 # consecutive auth refresh failures before forcing reconnect
BYPASS_LAN_DEVICES=""                 # space-separated LAN IPs that skip tproxy (e.g. "192.168.100.147 192.168.100.148")
# One MAC per line; current IP resolved from /tmp/dhcp.leases at connect time
BYPASS_LAN_MACS_FILE="/etc/surflare/bypass-macs.conf"
_DNS_RESTART_MAX=3                    # max SmartDNS restarts per window
_DNS_RESTART_WINDOW=600               # rate limiter window (seconds)
MIN_RELAY_CONNS=2                     # minimum connections to classify an IP as relay (vs DNS/proxied noise)
_diag_server_ips=""                   # space-separated VPN relay IPs (filtered by MIN_RELAY_CONNS)
_diag_connect_time=0                  # epoch seconds of last successful connect
_reconnect_window_start=0             # epoch when current rate window opened
_reconnect_window_count=0             # reconnects in current window
_sess_node=""                         # exit node of current VPN session
_sess_transit=""                      # transit node of current session
_sess_exit=""                         # exit country code of current session
_exit_country_blocked=0               # set by _record_connect when exit not in allowed set
_sess_connect_s=0                     # epoch of current session start
_sess_prev_node=""                    # previous session's exit node
_sess_prev_s=0                        # previous session's lifetime in seconds
_export_diag_pending=0                 # SIGUSR1 flag for deferred diag state export
_ADVISORY_DIAGNOSIS_RUNNING=0          # re-entrancy guard for _run_advisory_diagnosis
_diag_conclusion=""                   # set by _diagnose_tunnel_failure for _record_disconnect
_diag_out=0                           # physical capture outbound packet count
_obs_run_count=0                      # observability probe invocation counter (heartbeat)
_diag_in=0                            # physical capture inbound packet count
_diag_syn_out=0                       # SYN packets sent (new connection attempts)
_diag_syn_ack=0                       # SYN-ACK received (successful handshakes)
_diag_sack_pct=0                      # % of packets with SACK blocks
_diag_rst_in=0                        # RST packets received from server
_transit_grace_ts=0                   # epoch when SERVER_APP_FAILURE granted transit reprobe grace
TRANSIT_GRACE_TTL=300                 # seconds to honor transit grace before expiry (5 min)
SPEED_PROBE_TIMEOUT=90                # seconds for `surflare nodes --speed` before falling back to legacy rotation
SPEED_PROBE_ENABLED=1                 # gate: live node-relay rating filter on rotation (0 = legacy sequential)
EVENT_LOG="/var/log/surflare_events.jsonl"
# Auto-detect WiFi interface; fallback to wlp9s0f0 if iw is unavailable
WIFI_INTERFACE=$(iw dev 2>/dev/null | awk '/Interface/{print $2; exit}')
[ -z "$WIFI_INTERFACE" ] && WIFI_INTERFACE=""
CRASH_COOLDOWN=60                     # seconds to wait after detecting firmware crash before reconnect
CRASH_MAX_PER_WINDOW=3                # max crashes in CRASH_WINDOW before extended cooldown
CRASH_WINDOW=600                      # seconds window for crash rate limiting
CRASH_EXTENDED_COOLDOWN=300           # seconds extended cooldown after cascade detected
CRASH_DEDUP_INTERVAL=121              # minimum seconds between counting two crashes as distinct (must exceed detection window)

# ISP IP baseline for CN exit detection
# In smart routing mode, CN exit can mean two things:
# 1. Tunnel broken: traffic leaked direct -> exit IP == ISP IP -> real failure
# 2. Tunnel working but exit in CN: exit IP != ISP IP -> not a failure
ISP_IP=""                             # cached ISP public IP (set at startup)
ISP_IP_CACHE="/etc/surflare/isp_ip"   # persistent cache file
ISP_IP_MAX_AGE=86400                  # refresh ISP IP every 24 hours

# Platform detection: router (procd/OpenWrt) vs laptop (systemd)
if [ -f /etc/openwrt_release ]; then
	PLATFORM="router"
else
	PLATFORM="laptop"
fi

# Resolve MODE from PLATFORM (can be overridden by setting MODE above)
if [ -z "$MODE" ]; then
	case "$PLATFORM" in
		router) MODE="rule" ;;
		*)      MODE="global" ;;
	esac
fi

# Validate NODE is configured (fail fast if placeholder is unchanged)
if [ "$NODE" = "your_node_tag" ]; then
	echo '<3>surflare_watchdog: NODE is not configured. Edit NODE= in the script first.' >/dev/kmsg
	echo "NODE is not configured. Edit NODE= in the script first." >&2
	exit 1
fi

# Must run as root (avoids sudo ticket expiry blocking in background)
if [ "${_SOURCE_ONLY:-0}" -ne 1 ] && [ "$EUID" -ne 0 ]; then
	echo "Must run as root: sudo $0" >&2
	exit 1
fi

umask 0177
# Restrict new file permissions to 600 (root-only) -- prevents non-root users from
# opening the lock file for reading and holding flock to block reconnects

# Skip dependency checks and system initialization when sourcing for tests.
if [ "${_SOURCE_ONLY:-0}" -eq 1 ]; then
	# Define minimal log() for test context (no /dev/kmsg)
	log() { echo "surflare_watchdog: $*" >&2; }
else

# Dependency check
# Package reference (if missing, install the corresponding package):
#   curl          -> curl         (all major distros)
#   killall       -> psmisc       (all major distros)
#   pgrep         -> procps-ng / procps
#   flock         -> util-linux   (all major distros)
#   surflare/surflare-proxy -> from surflare installation
# Note: nm-online is optional (NetworkManager package); falls back to sleep 15s.
# --teardown is what the init script calls to clean up after a broken install,
# which is exactly when a dependency is likely to be gone; it needs nft and ip
# and nothing else, so it is not gated here.
if [ "${1:-}" != "--teardown" ]; then
	for cmd in curl killall pgrep flock timeout surflare surflare-proxy python3 ss jq; do
		if ! command -v "$cmd" >/dev/null 2>&1; then
			echo "<3>surflare_watchdog: missing dependency: ${cmd}, exiting" >/dev/kmsg
			exit 1
		fi
	done
fi

# Singleton enforcement: prevent multiple watchdog instances.
# Each instance independently sends alerts and modifies nftables,
# so duplicates cause alert amplification and state conflicts.
# Placed immediately after dependency check (flock verified) and
# before any other init code, so duplicate instances exit before
# producing log noise (nm-online warning, etc.).
# Singleton enforcement as a function so the test harness can drive the real
# code with its own lock and pidfile instead of a copy of it.
_enforce_singleton() {
	# --teardown is asked for by the init script's stop path and by deadman
	# while the daemon is still alive and holding this lock; refusing it here
	# would make the request impossible.
	[ "${1:-}" = "--teardown" ] && return 0
	local lock="${_SINGLETON_LOCK:-/run/surflare_watchdog.singleton.lock}"
	local pidfile="${_SINGLETON_PIDFILE:-/run/surflare_watchdog.pid}"
	# A failed open is not a held lock: filing both under "another instance is
	# running" made a read-only /run look like a healthy single instance.
	if ! : > "$lock" 2>/dev/null; then
		echo "<3>surflare_watchdog: cannot create singleton lock $lock" >/dev/kmsg 2>/dev/null
		exit 1
	fi
	exec 9>"$lock"
	flock -n 9 && return 0
	# The wake hook runs from systemd-sleep while the daemon is normally
	# alive, and the daemon holds this lock, so the hook used to die here
	# before doing anything.  It must not work around the lock either: the
	# daemon owns the nft state, and two writers is the situation this lock
	# exists to prevent.  Hand the wake-up to the running instance instead --
	# SIGUSR1 breaks its sleep and makes it run a health check, which is what
	# decides whether a reconnect is needed.
	# Only `post` has work to hand over.  On `pre` the network is still up and
	# the daemon is about to be frozen: a health check there can restart a
	# reconnect and leave it half-done across the suspend.
	case "$1" in
	pre)
		# Nothing to do before a suspend.  Exiting non-zero here would be
		# logged as a failed hook by systemd, and signalling the daemon would
		# restart a reconnect that the freeze is about to interrupt.
		exit 0
		;;
	post)
		local _wd_pid
		_wd_pid=$(cat "$pidfile" 2>/dev/null)
		# SIGUSR1 terminates by default, so an unvalidated pid is a way to
		# kill whoever inherited that number.  The pidfile is rewritten late
		# in startup while this guard runs early, so a stale pid here is a
		# real case, not a theoretical one.  0 and 1 are refused outright:
		# one signals the caller's own process group, the other init.
		case "$_wd_pid" in
		''|*[!0-9]*|0|1) _wd_pid="" ;;
		esac
		if [ -n "$_wd_pid" ] && [ -r "/proc/$_wd_pid/cmdline" ] && \
		   tr '\0' ' ' < "/proc/$_wd_pid/cmdline" 2>/dev/null | grep -q 'surflare_watchdog'; then
			kill -USR1 "$_wd_pid" 2>/dev/null || true
			echo "<6>surflare_watchdog: wake hook handed to the running instance" >/dev/kmsg 2>/dev/null
		else
			echo "<4>surflare_watchdog: wake hook found no live watchdog to hand to" >/dev/kmsg 2>/dev/null
		fi
		exit 0
		;;
	esac
	echo "<3>surflare_watchdog: another instance is running, exiting" >/dev/kmsg 2>/dev/null
	exit 1
}

_enforce_singleton "${1:-}"

# expect is only needed for interactive password auth (CREDENTIALS_DIRECTORY path).
# Router deployments use token-based auth and rarely have expect installed.
# refresh_auth() guards its own expect usage with command -v at call time.

if ! command -v nm-online >/dev/null 2>&1; then
	echo '<4>surflare_watchdog: nm-online not found, will use fixed sleep on resume' >/dev/kmsg
fi

log() {
	# Use echo, not printf: bash 5.2.37 printf builtin writes char-by-char
	# to /dev/kmsg under procd (OpenWrt), causing printk ratelimit floods.
	# echo builtin does a single write() and works correctly.
	echo "<6>surflare_watchdog: $*" >/dev/kmsg
}

# Read a prefix list and emit only entries that are a bare address or CIDR.
# Two reasons this is not cosmetic: the lists are downloaded from remote
# origins, so their text must never reach nft's parser as syntax; and nft
# rejects the whole batch when one element is malformed, which would take the
# entire CN bypass down over a single bad line.  Dropped entries are counted
# and logged so a shrinking list is visible.
_filter_prefixes() {
	local f="$1" fam="$2" pat entries dropped kept kept_n total_n
	[ -f "$f" ] || return 0
	entries=$(grep -v '^#' "$f" 2>/dev/null | tr -d ' \t\r' | grep -v '^$')
	[ -z "$entries" ] && return 0
	# IPv6 cannot be checked by shape: ":::", "::1::" and "1:2:3:4:5:6:7:8:9"
	# all look like addresses, all are rejected by nft, and nft aborts the
	# whole element batch over any one of them -- which silently skips the CN
	# bypass for that refresh.  python3 is already a dependency of this
	# script and ipaddress applies the same grammar nft does.
	if [ "$fam" = "6" ] && command -v python3 >/dev/null 2>&1; then
		kept=$(printf '%s\n' "$entries" | python3 -c '
import ipaddress, sys
out = []
for line in sys.stdin:
    s = line.strip()
    if not s:
        continue
    try:
        net = ipaddress.ip_network(s, strict=False)
    except ValueError:
        continue
    if net.version == 6:
        out.append(s)
sys.stdout.write(",".join(out))
')
		kept_n=$(printf '%s' "$kept" | tr ',' '\n' | grep -c .)
		total_n=$(printf '%s\n' "$entries" | grep -c .)
		dropped=$(( total_n - kept_n ))
		[ "$dropped" -gt 0 ] && \
			log "WARN: ${f}: dropped ${dropped} entries that are not valid prefixes"
		printf '%s' "$kept"
		return 0
	fi
	case "$fam" in
	4) pat='^((25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])\.){3}(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])(/(3[0-2]|[12]?[0-9]))?$' ;;
	6) pat='^[0-9A-Fa-f:]*:[0-9A-Fa-f:.]*(/(12[0-8]|[0-9]{1,2}))?$' ;;
	*) return 0 ;;
	esac
	dropped=$(printf '%s\n' "$entries" | grep -vcE "$pat")
	[ "${dropped:-0}" -gt 0 ] && \
		log "WARN: ${f}: dropped ${dropped} entries that are not valid prefixes"
	printf '%s\n' "$entries" | grep -E "$pat" | paste -sd, -
}

fi  # end of _SOURCE_ONLY guard (skip dependency checks and system init)

# _proc_alive: returns 0 if any process has /proc/<pid>/comm == _name.
# Replaces pgrep -f / pgrep -x which are unreliable on busybox (known
# -x bug) and pattern-based matching which false-positives on log files
# and monitoring scripts (e.g. "tail -f /var/log/surflare/surflare-proxy.log").
# /proc/<pid>/comm is the kernel's authoritative executable name
# (truncated to 15 chars), set by the kernel at exec time, and cannot
# be spoofed by argv manipulation. Both busybox and GNU ps honor it.
# Avoid procps-ng-pgrep because it overwrites busybox
# pgrep and may break native OpenWrt init scripts.
_proc_alive() {
	local _name="${1:0:15}"  # /proc/pid/comm truncates to 15 chars
	local _pid _comm
	for _pid in /proc/[0-9]*; do
		[ -r "$_pid/comm" ] || continue
		_comm=$(cat "$_pid/comm" 2>/dev/null) || continue
		# Prefix match: /proc/pid/comm truncates to 15 chars.
		# "surflare-proxy.real" -> comm="surflare-proxy."
		# "surflare-proxy"       -> comm="surflare-proxy"
		# The dot-suffix pattern catches truncated variants (.real,
		# .orig, .bak) without matching unrelated programs
		# (surflare-proxy2 or surflare-proxy-debug).
		case "$_comm" in
			"$_name"|"$_name."*) return 0 ;;
		esac
	done
	return 1
}

# _pid_by_comm: returns PIDs of all processes with comm == _name,
# one per line. Used where the caller needs a specific PID (e.g. signal
# routing, /proc/<pid>/inspection). Same comm-based identity as
# _proc_alive so behavior is consistent.
_pids_by_comm() {
	local _name="${1:0:15}"  # /proc/pid/comm truncates to 15 chars
	local _pid _comm
	# Guard: if no numeric entries, glob is literal
	[ -d /proc/1 ] || return 0
	for _pid in /proc/[0-9]*; do
		[ -r "$_pid/comm" ] || continue
		_comm=$(cat "$_pid/comm" 2>/dev/null) || continue
		case "$_comm" in
			"$_name"|"$_name."*) echo "${_pid##*/}" ;;
		esac
	done
}

# check_vpn_local_state: fast local-only check -- no network calls.
# Returns 0 if all local VPN indicators are present, 1 if any is missing.
# Indicators: surflare-proxy process + listening socket on 10800 + nftables
# table (inet surflare -- created by surflare binary, not watchdog's inet
# killswitch; absent when VPN is down, appears after connect --daemon)
# + fwmark policy routing rule.  A LOCAL_FAIL means the VPN is
# definitively down (not a transient network timeout).
# Listening socket check: with process + table + rule present but the
# proxy not listening on :10800, LAN tproxy TCP black-holes for up to
# CHECK_INTERVAL before LOCAL_FAIL fires.
check_vpn_local_state() {
	_proc_alive surflare-proxy >/dev/null 2>&1 || return 1
	ss -ltn 2>/dev/null | grep -qE ':10800(\s|$)' || return 1
	nft list table inet surflare >/dev/null 2>&1 || return 1
	ip rule show | grep -q 'fwmark 0x1 lookup 100' || return 1
	return 0
}

# Alert bridge globals: X500 bridge (LAN, fast) is primary; Server Chan (WAN) is fallback.
_ALERT_BRIDGE_URL="http://192.168.100.10:8377/alert"
_ALERT_BRIDGE_TIMEOUT=5
_ALERT_BRIDGE_TOKEN_FILE="/root/.surflare-bridge-token"

# _deliver_alert: send notification via X500 bridge first, Server Chan fallback.
# No rate limiting, no backgrounding -- caller decides both.
# Called by _send_alert (rate-limited, backgrounded) and _send_diagnosis_alert
# follow-up (no rate limit, already in background subshell).
# Args: title, body, sc_fallback, class (optional)
_deliver_alert() {
	local _title="${1:-surflare alert}"
	local _body="${2:-}"
	local _sc_fallback="${3:-yes}"
	local _class="${4:-}"
	local _conf="/etc/surflare/wechat.conf"
	local _sendkey

	local _j_title _j_body _j_class _bridge_rc _bridge_token _class_json
	_j_title=$(printf '%s' "$_title" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr '\t\n' ' ')
	_j_body=$(printf '%s' "$_body" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr '\t\n' ' ')

	_bridge_token=""
	[ -f "$_ALERT_BRIDGE_TOKEN_FILE" ] && \
		_bridge_token=$(cat "$_ALERT_BRIDGE_TOKEN_FILE" | tr -d '\r\n')

	_class_json=""
	if [ -n "$_class" ]; then
		_j_class=$(printf '%s' "$_class" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr '\t\n' ' ')
		_class_json=",\"class\":\"${_j_class}\""
	fi

	_bridge_rc=0
	if [ -n "$_bridge_token" ]; then
		curl -sf --max-time "$_ALERT_BRIDGE_TIMEOUT" \
			-X POST "$_ALERT_BRIDGE_URL" \
			-H 'Content-Type: application/json' \
			-H "X-Bridge-Token: ${_bridge_token}" \
			-d "{\"title\":\"${_j_title}\",\"body\":\"${_j_body}\"${_class_json}}" \
			>/dev/null 2>&1 || _bridge_rc=$?
	else
		log "WARN: bridge token missing, skipping bridge"
		_bridge_rc=1
	fi

	if [ "$_bridge_rc" -eq 0 ]; then
		log "Alert sent via bridge: ${_title}"
		return 0
	fi

	# ServerChan fallback only for alerts worth a page (real outages: fw4 DOWN,
	# diagnosis that persisted past grace).  Self-healing events (reconnecting,
	# storm cooldown, fw4 auto-recovered, LLM analysis follow-up) pass
	# _sc_fallback=no so a bridge outage does not spam ServerChan -- when the
	# bridge is up iLink already delivers them, and when it is down the event
	# is not worth a standalone page.  Only an explicit "no" disables fallback;
	# any other value (typo, empty) defaults to sending, never silently dropping.
	if [ "$_sc_fallback" = "no" ]; then
		log "ServerChan fallback disabled (bridge failed): ${_title}"
		return 1
	fi

	# Server Chan fallback (WAN, CN direct) with daily cap.
	# Prevents quota exhaustion when bridge is down for extended periods.
	[ -f "$_conf" ] || { log "WARN: alert skipped, bridge failed + $_conf not found"; return 1; }
	_sendkey=$(grep -m1 '^SENDKEY=' "$_conf" | cut -d= -f2- | tr -d '"\r ')
	[ -n "$_sendkey" ] || { log "WARN: alert skipped, bridge failed + SENDKEY empty"; return 1; }

	local _sc_cap="${SERVERCHAN_DAILY_CAP:-3}"
	local _sc_file="/run/surflare_serverchan_count"
	local _sc_count=0 _sc_date="" _sc_today
	_sc_today=$(date +%Y-%m-%d)
	if [ -f "$_sc_file" ]; then
		read -r _sc_count _sc_date < "$_sc_file" 2>/dev/null || { _sc_count=0; _sc_date=""; }
	fi
	[ "$_sc_date" != "$_sc_today" ] && _sc_count=0
	if [ "${_sc_cap:-0}" -gt 0 ] 2>/dev/null && [ "$_sc_count" -ge "$_sc_cap" ]; then
		log "WARN: Server Chan daily cap reached (${_sc_count}/${_sc_cap}), skipping: ${_title}"
		return 1
	fi

	if curl -sSf --noproxy '*' \
		--max-time 10 \
		--data-urlencode "title=${_title}" \
		--data-urlencode "desp=${_body}" \
		"https://sctapi.ftqq.com/${_sendkey}.send" \
		>/dev/null 2>&1; then
		_sc_count=$((_sc_count + 1))
		echo "$_sc_count $_sc_today" > "$_sc_file" 2>/dev/null
		log "Alert sent via Server Chan (bridge fallback, ${_sc_count}/${_sc_cap} today): ${_title}"
		return 0
	else
		log "WARN: alert delivery failed (bridge + Server Chan): ${_title}"
		return 1
	fi
}

# _send_alert: rate-limited wrapper around _deliver_alert.
# Rate limit: max 1 alert per 10 minutes (600s). Backgrounded to avoid
# blocking the reconnect path. VPN-down safe: bridge is LAN (no VPN
# needed); sctapi.ftqq.com is CN domestic.
# Args: title, body, sc_fallback, class (optional)
_send_alert() {
	local _title="${1:-surflare alert}"
	local _body="${2:-}"
	local _sc_fallback="${3:-yes}"
	local _class="${4:-}"

	local _now _last
	_now=$(date +%s)
	_last=${_alert_last_ts:-0}
	local _diff=$((_now - _last))
	if [ "$_diff" -ge 0 ] && [ "$_diff" -lt 600 ]; then
		log "Alert rate-limited (${_diff}s since last, need 600s): ${_title}"
		return 0
	fi

	# Stamp file throttle for flap-class alerts
	# Uses /run/surflare/ (root-only) to prevent local attacker from
	# pre-creating stamp files to suppress alerts.
	if [ -n "$_class" ] && [[ "$_class" == flap:* ]]; then
		if [[ ! "$_class" =~ ^flap:[a-z0-9]+$ ]]; then
			log "ERROR: invalid flap class format: ${_class}"
			return 1
		fi
		local _stamp_dir="${ZORO_ALERT_STAMP_DIR:-/run/surflare}"
		mkdir -p "$_stamp_dir" 2>/dev/null || true
		local _stamp="${_stamp_dir}/alert_${_class}.stamp"
		if [ -f "$_stamp" ]; then
			local _stamp_age=$(($(date +%s) - $(stat -c %Y "$_stamp" 2>/dev/null || echo 0)))
			if [ "$_stamp_age" -lt 86400 ]; then
				log "Alert suppressed (class=${_class}, ${_stamp_age}s < 86400s): ${_title}"
				return 0
			fi
		fi
		date +%s > "$_stamp"
	fi

	# Advance the rate-limiter only once the alert actually proceeds to
	# delivery; a stamp-suppressed alert must not shadow later alerts.
	_alert_last_ts=$_now

	( _deliver_alert "$_title" "$_body" "$_sc_fallback" "$_class" ) 9>&- 200>&- &
}

# Ecosystem health probes: DNS, tmpfs, crond, memory/OOM, BPF.
# Called once per main loop iteration after health classify.
# All variables local EXCEPT _DNS_RESTART_TIMES (global, persists
# across calls for rate limiting).
_run_observability_probes() {
	local _obs_start=$SECONDS
	local _dns_restarted=0
	local _new_times _t _count _now_dns
	local _tmpfs_pct
	local _mem _pid
	local _bp_count
	local _fd_count _fd_limit _fd_pct _ct_count _ct_max _ct_pct

	# Probe 1 -- DNS liveness (router-only)
	if [ "$PLATFORM" = "router" ]; then
		# Step A -- SmartDNS
		if ! _proc_alive smartdns && ! pgrep -f '/usr/local/lib/smartdns/smartdns' >/dev/null 2>&1; then
			_now_dns=$(date +%s)
			_new_times=""
			for _t in $_DNS_RESTART_TIMES; do
				[ $((_now_dns - _t)) -lt "$_DNS_RESTART_WINDOW" ] && \
					_new_times="$_new_times $_t"
			done
			_DNS_RESTART_TIMES="$_new_times"
			_count=$(echo "$_DNS_RESTART_TIMES" | wc -w)
			if [ "$_count" -lt "$_DNS_RESTART_MAX" ]; then
				/etc/init.d/smartdns restart
				_dns_restarted=1
				log "SmartDNS was dead, restarted"
			else
				log "SmartDNS dead but restart rate-limited ($_count/$_DNS_RESTART_MAX in ${_DNS_RESTART_WINDOW}s)"
			fi
		fi
		# Step B -- dnsmasq (independent of SmartDNS)
		if ! _proc_alive dnsmasq; then
			/etc/init.d/dnsmasq restart
			log "dnsmasq was dead, restart attempted"
		elif [ "$_dns_restarted" = 1 ]; then
			killall -HUP dnsmasq 2>/dev/null
		fi
		# Step C -- verify (only after SmartDNS restart)
		if [ "$_dns_restarted" = 1 ]; then
			if timeout 10 nslookup baidu.com 127.0.0.1 >/dev/null 2>&1; then
				_DNS_RESTART_TIMES="$_DNS_RESTART_TIMES $(date +%s)"
				log "DNS restart verified (nslookup OK)"
			else
				log "DNS restart failed verification (nslookup failed)"
			fi
		fi
	fi

	# Probe 2 -- tmpfs usage
	_tmpfs_pct=$(df -P /tmp | awk 'NR==2 {print $5}' | tr -d '%')
	if [ "${_tmpfs_pct:-0}" -ge 70 ]; then
		log "CRITICAL: tmpfs usage at ${_tmpfs_pct}%"
	elif [ "${_tmpfs_pct:-0}" -ge 50 ]; then
		log "WARN: tmpfs usage at ${_tmpfs_pct}%"
	fi

	# Probe 3 -- crond
	_proc_alive crond || log "WARN: crond not running"

	# Probe 4 -- memory + OOM protection (every cycle, idempotent)
	_mem=$(awk '/MemAvailable/{print $2}' /proc/meminfo)
	[ "${_mem:-0}" -lt 500000 ] && log "WARN: low memory: ${_mem}kB available"
	_pid=$(_pids_by_comm "surflare-proxy" | tail -1)
	[ -n "$_pid" ] && echo -1000 > "/proc/$_pid/oom_score_adj" 2>/dev/null

	# Probe 5 -- BPF keepalive (router-only)
	if [ "$PLATFORM" = "router" ]; then
		# grep -c already prints 0 on no match; the old `|| echo 0`
		# appended a SECOND 0, making _bp_count "0\n0" and tripping
		# "integer expression expected" on the -eq below.
		_bp_count=$(timeout 3 bpftool prog show 2>/dev/null | grep -c "loaded_at" || true)
		case "$_bp_count" in ''|*[!0-9]*) _bp_count=0 ;; esac
		if [ "${_bp_count:-0}" -eq 0 ] && [ "$SECONDS" -gt 60 ]; then
			log "WARN: BPF: no programs loaded"
		fi
	fi

	# Probe 6 -- proxy fd count (fd leak early warning)
	if [ -n "$_pid" ]; then
		# shellcheck disable=SC2012  # ls is correct for counting /proc/PID/fd entries
		_fd_count=$(ls "/proc/$_pid/fd" 2>/dev/null | wc -l)
		_fd_limit=$(awk '/Max open files/{print $4}' "/proc/$_pid/limits" 2>/dev/null)
		_fd_limit=${_fd_limit:-65535}
		if [ "$_fd_limit" -gt 0 ] 2>/dev/null; then
			_fd_pct=$((_fd_count * 100 / _fd_limit))
			if [ "$_fd_pct" -ge 80 ]; then
				log "CRITICAL: proxy fd usage ${_fd_pct}% (${_fd_count}/${_fd_limit})"
			elif [ "$_fd_pct" -ge 50 ]; then
				log "WARN: proxy fd usage ${_fd_pct}% (${_fd_count}/${_fd_limit})"
			fi
		fi
	fi

	# Probe 7 -- nftables table existence + conntrack (router-only)
	if [ "$PLATFORM" = "router" ]; then
		nft list table inet sw_lan_tproxy >/dev/null 2>&1 || \
			log "WARN: sw_lan_tproxy table missing (LAN clients lose VPN)"
		nft list table inet killswitch >/dev/null 2>&1 || \
			log "WARN: killswitch table missing"
		nft list table inet surflare_moat >/dev/null 2>&1 || \
			log "WARN: surflare_moat table missing"
		_ct_count=$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null)
		_ct_max=$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null)
		if [ "${_ct_max:-0}" -gt 0 ] 2>/dev/null && [ -n "$_ct_count" ]; then
			_ct_pct=$((_ct_count * 100 / _ct_max))
			if [ "$_ct_pct" -ge 80 ]; then
				log "CRITICAL: conntrack usage ${_ct_pct}% (${_ct_count}/${_ct_max})"
			elif [ "$_ct_pct" -ge 50 ]; then
				log "WARN: conntrack usage ${_ct_pct}% (${_ct_count}/${_ct_max})"
			fi
		fi
	fi

	# Timing guard (logging-only)
	if [ $(( SECONDS - _obs_start )) -gt 5 ]; then
		log "WARN: observability probes took $(( SECONDS - _obs_start ))s (>5s budget)"
	fi

	# Heartbeat: confirm probes are running (silent probes are indistinguishable
	# from dead probes).  Log every OBS_HEARTBEAT_EVERY invocations.
	_obs_run_count=$((_obs_run_count + 1))
	if [ $((_obs_run_count % OBS_HEARTBEAT_EVERY)) -eq 0 ]; then
		log "OBS probes OK (${_obs_run_count} runs)"
	fi
}

# --- Proxy log monitor: forward critical errors to dmesg/kmsg ---
# surflare-proxy writes errors to PROXY_LOG but they don't appear in
# dmesg.  This monitor tails the log and forwards ERROR lines to
# logger (which writes to kmsg), rate-limited to PROXY_LOG_RATE_SEC.
_proxy_log_pid=""
PROXY_LOG="/var/log/surflare/surflare-proxy.log"
# The CLI session log (/var/log/surflare/surflare.log) is not read here:
# `connect --daemon` does not append a session line, so the file lags the
# live node (measured N100 2026-09-05 17:56).
PROXY_LOG_RATE_SEC=60
PROXY_ERR_STATE="/run/surflare_proxy_err_count"
DED_NAME_MAP="/run/surflare_ded_name_map"  # base<TAB>exact catalog names for dedicated rows, written by _sync_node_candidates
PROXY_ERR_THRESHOLD=10  # higher than 503's 5: general errors are noisier
PROXY_LOG_LOGGER_TIMEOUT=1
AUTH_EXPIRED_FILE="/run/surflare_auth_expired"

# _reconcile_rotation_with_live_session: align _active_node/_node_idx
# and the rotation state file with `surflare status` Server:.  Live
# session wins ON PURPOSE: bookkeeping must describe the node the
# proxy is actually dialed into, or the next failure rotates from
# fiction.  Re-asserting the configured pin is the supervisor's job
# (300s re-pin grace), not a reason to lie about reality.
#
# Status is the only source.  Fail-closed: timeout / non-zero / empty
# Server: / not in NODE_CANDIDATES -> keep the current cursor.  After
# our own connect_vpn the in-memory cursor is already the node we
# asked for; overwriting it from a stale session log is the 17:56
# regression.
#
# Parse matches tui-supervisor.sh (grep Server: + sed).  timeout 5
# matches connect_vpn's status budget.
#
# Called from adopt (proxy outlived this watchdog) AND from the main
# loop (tui-supervisor pin / any out-of-band connect that did not go
# through _rotate_node).  Without the loop call, a long-lived watchdog
# keeps a stale cursor until the next restart.
#
# Catalog dedicated rows may trail an ISP suffix ("AT&T"); status Server:
# may carry it or omit it depending on CLI version (both measured).  Exact
# match first; else the IPv4 inside parens.
_node_candidate_index() {
	local _want="$1" _i _cand _ip _cip
	[ -n "$_want" ] || return 1
	for _i in "${!NODE_CANDIDATES[@]}"; do
		[ "${NODE_CANDIDATES[$_i]}" = "$_want" ] && {
			printf '%s\n' "$_i"
			return 0
		}
	done
	_ip=$(printf '%s' "$_want" | sed -n 's/.*(\([0-9][0-9.]*[0-9]\)).*/\1/p')
	[ -n "$_ip" ] || return 1
	for _i in "${!NODE_CANDIDATES[@]}"; do
		_cand="${NODE_CANDIDATES[$_i]}"
		_cip=$(printf '%s' "$_cand" | sed -n 's/.*(\([0-9][0-9.]*[0-9]\)).*/\1/p')
		[ "$_cip" = "$_ip" ] && {
			printf '%s\n' "$_i"
			return 0
		}
	done
	return 1
}

# _resolve_node_catalog_name <node>: echo the exact catalog row name to
# dial for a dedicated (ip) label.  The surflare CLI matches --node
# against the catalog row EXACTLY: connecting with the base name after
# the upstream rename ("United States(12.104.10.184)" gained "AT&T")
# builds a config whose transit urltest has no members, and sing-box
# refuses to start (FATAL "missing tags", measured 2026-09-24).  Base
# names stay canonical for status/matching; connect must dial the row.
# Resolution order: the map written by the last successful sync, then
# one fresh bounded catalog read.  Cities and unresolvable labels pass
# through unchanged -- a failed lookup must never block city rotation.
_resolve_node_catalog_name() {
	local _want="$1" _ip _base _exact _raw
	_ip=$(printf '%s' "$_want" | sed -n 's/.*(\([0-9][0-9.]*[0-9]\)).*/\1/p')
	if [ -z "$_ip" ]; then
		printf '%s\n' "$_want"
		return 0
	fi
	if [ -f "$DED_NAME_MAP" ]; then
		while IFS="$(printf '	')" read -r _base _exact; do
			if [ "$_base" = "$_want" ] && [ -n "$_exact" ]; then
				printf '%s\n' "$_exact"
				return 0
			fi
		done < "$DED_NAME_MAP"
	fi
	_raw=$(timeout 15 surflare nodes 2>/dev/null) || _raw=""
	if [ -n "$_raw" ]; then
		# Anchor on the IP; strip the lock marker and any column run
		# (2+ spaces) so a future latency column cannot ride along.
		_exact=$(printf '%s\n' "$_raw" | grep -F "($_ip)" | head -1 \
			| sed 's/^[^A-Za-z]*//;s/  .*//;s/[[:space:]]*$//')
		if [ -n "$_exact" ]; then
			printf '%s\n' "$_exact"
			return 0
		fi
	fi
	printf '%s\n' "$_want"
}

_reconcile_rotation_with_live_session() {
	# _active_node/_node_idx are script-level on purpose: this
	# function exists to realign them.  Do not local them.
	local _adopted_node _ai _afound=0 _status_out _status_rc=0
	_status_out=$(timeout 5 surflare status 2>/dev/null) || _status_rc=$?
	# Fail-closed: a hung or missing CLI must not rewrite the cursor
	# from some other source.
	[ "$_status_rc" -eq 0 ] || return 0
	# Same parse as scripts/tui-supervisor.sh (grep Server: + sed).
	_adopted_node=$(printf '%s\n' "$_status_out" | grep "Server:" | head -1 | sed "s/.*Server: *//;s/ *$//")
	if [ -n "$_adopted_node" ] && [ "$_adopted_node" != "$_active_node" ]; then
		_ai=$(_node_candidate_index "$_adopted_node") && _afound=1 || _afound=0
		if [ "$_afound" -eq 1 ]; then
			log "Adopt reconcile: rotation ${_active_node} -> live session ${NODE_CANDIDATES[$_ai]} ($((_ai + 1))/${#NODE_CANDIDATES[@]})"
			_active_node="$_adopted_node"
			_node_idx=$_ai
			if ! printf '%s	%d\n' "$_active_node" "$_node_idx" > "${ROTATION_STATE}.tmp" 2>/dev/null || \
			   ! mv "${ROTATION_STATE}.tmp" "$ROTATION_STATE" 2>/dev/null; then
				log "WARN: failed to persist rotation state to $ROTATION_STATE"
			fi
		else
			log "WARN: adopted node '${_adopted_node}' not in NODE_CANDIDATES, keeping restored rotation ${_active_node}"
		fi
	fi
}

# _pin_in_progress: true while the supervisor's dedicated pin is
# inside its declared window.  The supervisor writes the expiry
# before it kills the surflare process; the gap that follows is a
# pin, not a lost tunnel.  A missing, unreadable or non-numeric file
# is not a pin, so a real outage still reconnects.
_pin_in_progress() {
	local _until
	[ -f "${PIN_UNTIL:-/run/surflare_ded_pin_until}" ] || return 1
	_until=$(cat "${PIN_UNTIL:-/run/surflare_ded_pin_until}" 2>/dev/null)
	case "$_until" in
		*[!0-9]*|"") return 1 ;;
	esac
	[ "$_until" -gt "$(date +%s)" ]
}

# _maybe_retry_ded_pin: deferred dedicated-pin retry.  Startup can run
# before the surflare catalog is reachable (boot race measured
# 2026-09-24: PPPoE up at t+20s, catalog not yet answering at t+25s, so
# the pin failed the membership check and the session fell through to
# city rotation, landing on Miami).  When the startup sync failed, the
# pin stays pending and each main-loop tick re-tries the sync; once the
# catalog loads and still lists the pin, assert it exactly once.
_maybe_retry_ded_pin() {
	[ "${_ded_pin_pending:-0}" -eq 1 ] || return 0
	# Seed the pre-rotation node snapshot when no rotation has run yet so
	# the already-active gate knows what the live session is on (a manual
	# connect during the deferred window must not cause a blip).
	if [ -z "${_prev_active_node:-}" ] && [ -n "${_active_node:-}" ]; then
		_prev_active_node="$_active_node"
	fi
	if [ "$(date +%s)" -ge "${_ded_pin_deadline:-0}" ]; then
		_ded_pin_pending=0
		log "WARN: dedicated pin '${NODE}' unresolved after ${DED_PIN_RETRY_WINDOW:-600}s window, staying on rotation"
		return 0
	fi
	# Do not stack a pin attempt on top of an active failure/reconnect.
	[ "${fail_count:-0}" -eq 0 ] || return 0
	local _pin_want="$NODE" _pin_idx
	if _sync_node_candidates; then
		_ded_pin_pending=0
		if _pin_idx=$(_node_candidate_index "$_pin_want"); then
			_active_node="$_pin_want"
			_node_idx="$_pin_idx"
			# Reconnect only when the live session is NOT already on the pin
			# (a manual connect during the deferred window must not blip).
			if [ "$_prev_active_node" = "$_pin_want" ]; then
				log "Catalog reachable; deferred pin '${_pin_want}' already active, no reconnect"
			else
				log "Catalog reachable; asserting deferred dedicated pin '${_pin_want}'"
				# Persist the asserted pin so a crash before the next
				# rotation cannot leave the file claiming a stale city.
				if ! printf '%s\t%d\n' "$_active_node" "$_node_idx" > "${ROTATION_STATE}.tmp" 2>/dev/null || \
				   ! mv "${ROTATION_STATE}.tmp" "$ROTATION_STATE" 2>/dev/null; then
					log "WARN: deferred pin: failed to persist rotation state to $ROTATION_STATE"
				fi
				connect_vpn
			fi
		else
			log "WARN: catalog synced but dedicated pin '${_pin_want}' not listed (retired?), pin dropped"
		fi
	fi
}

_start_proxy_log_monitor() {
	_stop_proxy_log_monitor
	[ -f "$PROXY_LOG" ] || return 0
	# Background: tail new lines, forward ERRORs to logger.
	# Reader keeps consuming; only syslog output is rate-limited.
	# urltest: sing-box subscription auto-rotation (picks best node); NOT watchdog deploy count
	# urltest 503: accumulate count + timestamps into STORM_503_STATE
	# (ADR-0001 evidence channel).  USR1 fires at every 5th 503 to
	# wake the main loop.  Count does NOT reset -- accumulates until
	# monitor restart (reconnect) clears the state file.
	# $$ in a subshell = parent script PID (bash).
	(   _503_count=0
	    _503_first=0
	    _err_count=0
	    _last_proxy_log_emit=0
	    tail -n 0 -F "$PROXY_LOG" 2>/dev/null | while IFS= read -r _line; do
			echo "$_line" | grep -q 'ERROR' || continue
			if echo "$_line" | grep -q 'urltest.*503'; then
				_503_count=$((_503_count + 1))
				_now=$(date +%s)
				[ "$_503_first" -eq 0 ] && _503_first=$_now
				echo "$_503_count $_503_first $_now" \
					> "${STORM_503_STATE}.tmp" && \
					mv "${STORM_503_STATE}.tmp" "$STORM_503_STATE" 2>/dev/null
				if [ $((_503_count % 5)) -eq 0 ]; then
					timeout "$PROXY_LOG_LOGGER_TIMEOUT" logger -t surflare-proxy \
						"503 storm: ${_503_count} urltest 503 since ${_503_first}, requesting health check" \
						|| true
					kill -USR1 $$ 2>/dev/null || true
				fi
				continue
			elif echo "$_line" | grep -qi "authentication required"; then
				if [ ! -f "$AUTH_EXPIRED_FILE" ]; then
					touch "$AUTH_EXPIRED_FILE"
					kill -USR1 $$ 2>/dev/null || true
				fi
				continue
			fi
			# Count all remaining ERROR lines (not 503/auth)
			_err_count=$((_err_count + 1))
			echo "$_err_count $(date +%s)" > "${PROXY_ERR_STATE}.tmp" && \
				mv "${PROXY_ERR_STATE}.tmp" "$PROXY_ERR_STATE" 2>/dev/null
			if [ $((_err_count % PROXY_ERR_THRESHOLD)) -eq 0 ]; then
				kill -USR1 $$ 2>/dev/null || true
			fi
			# Keep consuming errors while limiting only their syslog output.
			# A negative delta means the wall clock moved backwards: rebase
			# the window silently to the new now.  Emitting on rollback
			# would let NTP jitter oscillations spam syslog; the cost of
			# silence is at most one rate window (60s).
			_now=$(date +%s)
			_diff=$((_now - _last_proxy_log_emit))
			if [ "$_diff" -lt 0 ]; then
				_last_proxy_log_emit=$_now
				_diff=0
			fi
			if [ "$_diff" -ge "$PROXY_LOG_RATE_SEC" ]; then
				# Every attempt (success or failure) advances the window:
				# a dead syslog endpoint must not serialize ERRORs behind
				# a 1s timeout, and a healthy one stays rate-limited.
				_last_proxy_log_emit=$_now
				timeout "$PROXY_LOG_LOGGER_TIMEOUT" logger -t surflare-proxy "$_line" \
					|| true
			fi
		done
	) 9>&- 200>&- &
	_proxy_log_pid=$!
}

_stop_proxy_log_monitor() {
	if [ -n "${_proxy_log_pid:-}" ]; then
		kill "$_proxy_log_pid" 2>/dev/null
		wait "$_proxy_log_pid" 2>/dev/null
		_proxy_log_pid=""
	fi
	# The path is data, so it is never put in a pattern. Find every tail
	# with the fixed arguments, then keep only the one whose command line is
	# byte for byte this daemon's own. A `[` in the path would defeat a regex.
	for _p in $(pgrep -f "tail -n 0 -F " 2>/dev/null); do
		python3 - "$_p" "$PROXY_LOG" <<'PY' && kill "$_p" 2>/dev/null
import sys
pid, path = sys.argv[1], sys.argv[2]
try:
    got = open('/proc/%s/cmdline' % pid, 'rb').read()
except FileNotFoundError:
    sys.exit(1)
want = b'tail\0-n\0' + b'0\0-F\0' + path.encode() + b'\0'
sys.exit(0 if got == want else 1)
PY
	done
	rm -f "$STORM_503_STATE" "${STORM_503_STATE}.tmp"
	rm -f "$PROXY_ERR_STATE" "${PROXY_ERR_STATE}.tmp"
}

PROXY_CPU_SET=""
DESKTOP_CPU_SET=""

_dns_fallback_active=0
_dns_fallback_gw=""
DNS_CLEANUP_DEFER_FILE=/run/surflare_dns_cleanup_defer
DNS_STUCK_FILE="/run/surflare_dns_stuck"

_dns_fallback_body() {
	# Listing and handle deletes against one snapshot of the chain. The caller
	# holds the shared lock, so no other writer can recycle a handle here.
	local gw="$1" h _fb_dump failed=0
	if ! _fb_dump=$(nft -a list chain inet surflare output 2>/dev/null); then
		log "DNS fallback: WARN: cannot read the output chain to clean up"
		return 1
	fi
	# Every rule for this address and port is the daemon's own construct, whatever
	# it says now, so all of them go: a rule that stopped saying accept would
	# otherwise sit in the chain while the repair kept installing its pair beside
	# it. Matching on the verdict would also miss a rule whose counters are
	# rendered in the middle of the line.
	# A rule that only sets a mark is not an exemption and is not ours to delete:
	# the insert positions itself relative to such a rule, so removing it here would
	# leave the pair with nothing to anchor to.
	for h in $(_dns_gw_port_lines "$_fb_dump" "$gw" | awk '/handle /{print $NF}'); do
		if ! nft delete rule inet surflare output handle "$h" 2>/dev/null; then
			log "DNS fallback: WARN: failed to delete handle ${h}"
			failed=$((failed + 1))
		fi
	done
	[ "$failed" -eq 0 ]
}

_dns_defer_read() {
	# Format: "<epoch> <count> <gateway>". A record from another gateway, or
	# one whose stamp is not a plausible epoch, starts a new episode instead of
	# escalating on its first collision.
	_dd_ts=''
	_dd_n=0
	if [ -r "$DNS_CLEANUP_DEFER_FILE" ]; then
		read -r _dd_ts _dd_n _dd_gw <"$DNS_CLEANUP_DEFER_FILE" 2>/dev/null || true
	fi
	case "${_dd_ts:-}" in
	'' | *[!0-9]*) _dd_ts='' ;;
	esac
	case "${_dd_n:-0}" in
	'' | *[!0-9]*) _dd_n=0 ;;
	esac
	if [ -n "${_dd_gw:-}" ] && [ "$_dd_gw" != "${1:-}" ]; then
		_dd_ts=''
		_dd_n=0
	fi
}

_dns_defer_clear() {
	rm -f "$DNS_CLEANUP_DEFER_FILE" 2>/dev/null || true
}

_dns_defer_record() {
	printf '%s %s %s\n' "$1" "$2" "$3" >"$DNS_CLEANUP_DEFER_FILE" 2>/dev/null
}

_cleanup_dns_fallback_rules() {
	local gw="${1:-}" verdict=0 now n ts max min
	[ -z "$gw" ] && return 0
	# Validate IP format (defense-in-depth: callers already validate)
	if ! [[ "$gw" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
		return 0
	fi
	# Only unlock-protected write in this file, so it must never be called from a
	# context that already holds the lock: flock on a second descriptor of the
	# same file looks like contention. No current caller does, and no test can
	# observe a re-entrant one, so the invariant lives here and in README.
	# `command -v` also reports a file that is present but not executable; that
	# case reaches the same deferral as a missing one (flock then fails with 126).
	if command -v flock >/dev/null 2>&1; then
		(
			# A failed `exec` redirect exits the shell with its own status
			# (dash 2, ash 1), so writability is probed first to make 70
			# deterministic.
			# `:` is a POSIX special builtin: a redirect error there kills the
			# shell before `||` runs, so the probe uses a regular command.
			true >>"$NFT_LOCK_FILE" 2>/dev/null || exit 70
			exec 7>>"$NFT_LOCK_FILE" || exit 70
			flock -n 7 || exit 75
			_dns_fallback_body "$gw"
		)
		verdict=$?
	else
		# Found but not executable, or absent: the same dead end as no flock.
		verdict=127
	fi
	case "$verdict" in
	0)
		_dns_defer_clear
		_dns_cleanup_deferrals=0
		return 0
		;;
	70 | 75 | 126 | 127)
		# A lock that never becomes available must not disable the DNS
		# fallback for good. Deferrals accumulate in a state file, because a
		# caller may run inside a subshell (connect_vpn does), and the budget
		# also needs a minimum age so that three unrelated attempts in one tick
		# cannot escalate.
		now=$(date +%s 2>/dev/null || echo 0)
		_dns_defer_read "$gw"
		if [ "$_dd_n" -gt 0 ] && [ -n "$_dd_ts" ]; then
			n=$((_dd_n + 1))
			ts=$_dd_ts
		else
			n=1
			ts=$now
		fi
		# A clock that jumped backwards must not freeze the age gate at a
		# negative age; the file's other windows rebase the same way.
		[ "$ts" -le "$now" ] || ts=$now
		# Without a writable file the count still has to advance, or a read-only
		# /run would disable the escalation entirely.
		if ! _dns_defer_record "$ts" "$n" "$gw"; then
			n=${_dns_cleanup_deferrals:-0}
			n=$((n + 1))
		fi
		_dns_cleanup_deferrals=$n
		max=${_DNS_CLEANUP_MAX_DEFERRALS:-3}
		min=${_DNS_CLEANUP_MIN_DEFER_SECS:-60}
		if [ "$n" -ge "$max" ] && [ "$((now - ts))" -ge "$min" ]; then
			log "DNS fallback: WARN: nft lock unavailable ${n} times over $((now - ts))s; cleaning without it"
			_dns_defer_clear
			_dns_cleanup_deferrals=0
			_dns_fallback_body "$gw"
			return $?
		fi
		case "$verdict" in
		126 | 127)
			log "DNS fallback: WARN: flock unavailable or not executable (verdict $verdict); cleanup deferred"
			;;
		70)
			# A lock that cannot be opened is a setup fault; calling it busy would
			# point the next reader at the wrong cause.
			log "DNS fallback: WARN: cannot open the nft lock (verdict $verdict); cleanup deferred"
			;;
		*)
			log "DNS fallback: WARN: cleanup deferred, nft lock busy (verdict $verdict)"
			;;
		esac
		return 1
		;;
	esac
	return 1
}

_dns_gw_port_lines() {
	# Every rule that can change what happens to this gateway's DNS, in the shapes
	# nft actually prints: a scalar port, a port set, a port range that contains 53,
	# a verdict with no port at all (which covers 53 as well), and any of those with
	# a range or a prefix on the address. Two properties matter:
	#  - the gateway is a whole token: 192.0.2.1 must not match 192.0.2.10, which
	#    belongs to somebody else and would make the chain look wrong forever.
	#  - both the predicate and the cleanup read this, so what one can see the other
	#    can remove. A rule one sees and the other cannot is a repair that never
	#    converges; a rule neither sees is a blind spot that reads as "exempt".
	local dump="$1" gw="$2" named scalar setform ranges portless all
	# Only a destination address decides where the query goes. A source
	# address equal to the gateway matches traffic the gateway sent, which
	# is not a query to it.
	named=$(printf '%s\n' "$dump" | grep -E "(^|[[:space:]])daddr[[:space:]]+(\{[[:space:]]*)?(${gw//./\\.})([^0-9.]|$)")
	[ -n "$named" ] || return 0
	# The port token has to be exactly 53: a range that starts at 53 (`53-55`)
	# covers the same port but is a range, and counting it here as well would
	# delete its handle twice.
	scalar='(^|[^s])dport[[:space:]]+53([^0-9-]|$)'
	setform='dport[[:space:]]+\{[^}]*[[:space:]{,]53([[:space:],}]|$)'
	ranges=$(printf '%s\n' "$named" | awk '
		{
			for (i = 1; i <= NF; i++) {
				if ($(i - 1) !~ /^(udp|tcp|sctp|dccp)$/ && $(i - 1) != "th") { continue }
				if ($i == "sport") { continue }
				if ($i != "dport") { continue }
				t = $(i + 1)
				if (t ~ /^[0-9]+-[0-9]+$/) {
					split(t, b, "-")
					if (b[1] + 0 <= 53 && 53 <= b[2] + 0) { print; next }
				}
				if (t == "{") {
					for (j = i + 2; j <= NF && $j != "}"; j++) {
						gsub(/,/, "", $j)
						if ($j !~ /^[0-9]+-[0-9]+$/) { continue }
						split($j, b, "-")
						if (b[1] + 0 <= 53 && 53 <= b[2] + 0) { print; next }
					}
				}
			}
		}')
	# A protocol-scoped rule covers one transport. Only a rule with no
	# protocol, or one that names both tcp and udp, covers the query.
	portless=$(printf '%s\n' "$named" | grep -vE '(dport|sport)' \
		| awk '((/l4proto/ || /protocol/) && !(/tcp/ && /udp/)) { next } { print }' \
		| grep -E '(^|[[:space:]])(drop|reject|redirect|queue|tproxy)([[:space:]]|$)')
	# A scalar port, a set, a range and a line without a port are distinct
	# renderings, so no sorting pass is needed here and the path stays on grep
	# and awk alone.
	all=$(printf '%s\n%s\n%s\n' \
		"$(printf '%s\n' "$named" | grep -E "$scalar|$setform")" \
		"$ranges" "$portless" | grep -v '^$')
	# A rule that only sets a mark does not decide what happens to the query, it is
	# not ours to delete, and the insert anchors on it -- the repository's own anchor
	# is exactly that shape. A rule that sets a mark AND negates is interference.
	printf '%s\n' "$all" | grep -v 'meta mark set'
	printf '%s\n' "$all" | grep 'meta mark set' | grep -E '(^|[[:space:]])(drop|reject|redirect|queue|tproxy|accept)([[:space:]]|$)'
}


_exemption_present() {
	# True only when the chain holds exactly the two rules this daemon installs for
	# this gateway: one per transport, undecorated, ending in accept.
	# Two separate questions, because either alone is blind:
	#  - every rule that mentions this gateway and port 53, however it is written:
	#    a third rule -- a drop, a redirect, a set-form match, `meta l4proto` -- does
	#    something to these queries even when the two accepts are still there.
	#  - what those two rules say, matched as a whole line: a substring match is
	#    satisfied by a rule scoped to one interface, or by a comment carrying the
	#    word accept on a rule that drops.
	local gw="$1" dump mentions pattern strict
	dump=$(nft -a list chain inet surflare output 2>/dev/null) || return 1
	mentions=$(_dns_gw_port_lines "$dump" "$gw")
	[ -n "$mentions" ] || return 1
	[ "$(printf '%s\n' "$mentions" | grep -c .)" -eq 2 ] || return 1
	pattern="^[[:space:]]*ip daddr ${gw//./\\.} (tcp|udp) dport 53 "
	pattern="${pattern}(counter packets [0-9]+ bytes [0-9]+ )?accept( # handle [0-9]+)?\$"
	strict=$(printf '%s\n' "$mentions" | grep -E "$pattern")
	[ "$(printf '%s\n' "$strict" | grep -c .)" -eq 2 ] || return 1
	printf '%s\n' "$strict" | grep -qE "udp dport 53 " || return 1
	printf '%s\n' "$strict" | grep -qE "tcp dport 53 "
}

_insert_dns_fallback() {
	local gw handle
	gw=$(ip route show default | awk '/default/{print $3; exit}')
	[ -z "$gw" ] && return 0
	if [[ "$gw" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
		[ "${BASH_REMATCH[1]}" -le 255 ] && [ "${BASH_REMATCH[2]}" -le 255 ] && 		[ "${BASH_REMATCH[3]}" -le 255 ] && [ "${BASH_REMATCH[4]}" -le 255 ] || return 0
	else
		return 0
	fi
	if [ "$_dns_fallback_active" -eq 1 ]; then
		# Both transports have to be there. One line means a half exemption, which
		# still sends the other transport through tproxy, so it is repaired below
		# rather than trusted.
		if _exemption_present "$gw"; then
			return 0
		fi
		# The gateway changed. Remove the old exemption first; if that cannot be
		# done now, keep the recorded gateway so a later tick retries instead of
		# orphaning the old rules behind a "restored" claim.
		if [ -n "${_dns_fallback_gw:-}" ] &&
			! _cleanup_dns_fallback_rules "$_dns_fallback_gw"; then
			log "DNS fallback: WARN: old gateway exemption not removable yet"
			return 0
		fi
		_dns_fallback_active=0
		_dns_fallback_gw=""
	fi
	_cleanup_dns_fallback_rules "$gw"
	handle=$(nft -a list chain inet surflare output 2>/dev/null \
		| grep 'dport 53 meta mark set' | head -1 | awk '/handle /{print $NF}')
	if [ -z "$handle" ]; then
		log "DNS fallback: WARN: no dport 53 mark rule found in inet surflare"
		return 0
	fi
	if nft insert rule inet surflare output position "$handle" ip daddr "$gw" udp dport 53 accept 2>/dev/null &&
	   nft insert rule inet surflare output position "$handle" ip daddr "$gw" tcp dport 53 accept 2>/dev/null; then
		_dns_fallback_active=1
		_dns_fallback_gw="$gw"
		log "DNS fallback: exempted gateway ${gw}:53 from tproxy"
	else
		if _cleanup_dns_fallback_rules "$gw"; then
			log "DNS fallback: WARN: nft insert failed, cleaned partial rules"
		else
			# Keep it tracked: an unreachable rule that nothing retries would
			# stay in the chain until the next reboot.
			_dns_fallback_active=1
			_dns_fallback_gw="$gw"
			log "DNS fallback: WARN: nft insert failed and cleanup is incomplete"
		fi
	fi
}

_remove_dns_fallback() {
	[ "$_dns_fallback_active" -eq 0 ] && return 0
	local gw="${_dns_fallback_gw:-}"
	[ -z "$gw" ] && gw=$(ip route show default | awk '/default/{print $3; exit}')
	[ -z "$gw" ] && return 0
	if _cleanup_dns_fallback_rules "$gw"; then
		log "DNS fallback: restored tunnel DNS"
		_dns_fallback_active=0
		_dns_fallback_gw=""
	else
		# Keep the flag: a later removal path must retry the same cleanup
		# instead of leaving rules behind with the state already cleared.
		log "DNS fallback: WARN: cleanup incomplete, tunnel DNS may be partly active"
	fi
}

_startup_cleanup_dns_fallback() {
	local gw
	gw=$(ip route show default | awk '/default/{print $3; exit}')
	# The latch notes are this daemon's own litter and are swept whether or not a
	# default route is known: leaving them behind only silences the next failure.
	rm -f /run/surflare_self_dial_guard.*.note /run/surflare_dns_local_bypass.*.note 2>/dev/null || true
	[ -z "$gw" ] && return 0
	if _cleanup_dns_fallback_rules "$gw"; then
		_dns_fallback_active=0
		_dns_fallback_gw=""
	else
		log "DNS fallback: WARN: startup cleanup incomplete"
	fi
	rm -f "$DNS_CLEANUP_DEFER_FILE"
	rm -f "$DNS_STUCK_FILE"
}

# surflare drops all ICMP/ICMPv6 in output to prevent tunnel leaks.
# That kills LAN RA/DHCPv6/PMTUD -- insert LAN bypass before the drop.
# Must re-run after every connect since surflare recreates its table.
_patch_surflare_icmp_lan() {
	nft list table inet surflare >/dev/null 2>&1 || return 0
	# already patched
	if nft -a list chain inet surflare output 2>/dev/null \
		| grep -q 'oifname "br-lan" ip6 nexthdr ipv6-icmp accept'; then
		return 0
	fi
	local handle
	handle=$(nft -a list chain inet surflare output 2>/dev/null \
		| grep 'ip protocol icmp drop' | awk '/handle /{print $NF}' | head -1)
	[ -z "$handle" ] && { log "WARN: ICMP LAN bypass: icmp drop rule not found in inet surflare output"; return 0; }
	# inserts stack in reverse at same position: final order is
	# br-lan-icmpv6, br-lan-icmp, ff00/8, fe80/10, then the drop
	nft insert rule inet surflare output position "$handle" \
		ip6 daddr fe80::/10 accept 2>/dev/null || true
	nft insert rule inet surflare output position "$handle" \
		ip6 daddr ff00::/8 accept 2>/dev/null || true
	nft insert rule inet surflare output position "$handle" \
		oifname "br-lan" ip protocol icmp accept 2>/dev/null || true
	nft insert rule inet surflare output position "$handle" \
		oifname "br-lan" ip6 nexthdr ipv6-icmp accept 2>/dev/null || true
	log "Surflare ICMP LAN bypass: inserted before drop (handle ${handle})"
}

_cleanup_surflare_icmp_lan() {
	nft list table inet surflare >/dev/null 2>&1 || return 0
	local h
	local pat
	for pat in 'oifname "br-lan" ip6 nexthdr ipv6-icmp accept' \
		'oifname "br-lan" ip protocol icmp accept' \
		'ip6 daddr ff00::/8 accept' \
		'ip6 daddr fe80::/10 accept'; do
		h=$(nft -a list chain inet surflare output 2>/dev/null \
			| grep -F "$pat" | awk '/handle /{print $NF}' | head -1)
		[ -n "$h" ] && nft delete rule inet surflare output handle "$h" 2>/dev/null
	done
}

# surflare's generated route sends ip_is_private traffic out `direct` before
# anything else, so a connection arriving at the tproxy inbound with a
# loopback destination is dialled straight back into the same listener and
# the loop feeds itself -- no external traffic behind it (measured: 9,759 new
# connections/second, one core pinned by an otherwise idle proxy).  Drop that
# loopback dial at the head of the output chain, ahead of the chain's own
# mark rules.
#
# Re-applied at every point that rebuilds the table: each `surflare connect`
# path (connect_vpn, the transit probe, the upgrade/rollback restart) and the
# healthy tick, because surflare recreates its table on start and the rule
# goes with it.  The tick alone would not be enough -- the loop pins a core,
# which keeps probes failing, which keeps the verdict unhealthy, so a guard
# that waits for "healthy" waits for the symptom to go away by itself.
#
# The selector matches any locally-originated dial to a local address on the
# tproxy port, not only 127.0.0.1.  The listener answers none of them (a SOCKS
# greeting gets no reply, from this host or from the LAN), so a stray copy
# blocks nothing that was working, and no teardown counterpart is needed: the
# table belongs to the proxy and dies with it.
#
# The rule carries a comment and the comment is the dedup key: nft renders a
# bare `counter` as `counter packets N bytes N`, so matching the rule text
# would never hit and the tick would append a fresh copy every pass.
_SELF_DIAL_TAG="watchdog-tproxy-self-dial"
# State lives in a file, not a shell variable: connect_vpn's body runs inside
# a subshell and probe_best_transit is called through command substitution, so
# a variable would be read and written in copies and "report once" would decay
# into "report once per call".  The name carries the process id so a fresh
# watchdog starts with a clean slate instead of inheriting a stale latch.
_SELF_DIAL_NOTE="${_SELF_DIAL_NOTE:-/run/surflare_self_dial_guard.$$.note}"

# The note is a latch, never a command: refuse to follow a symlink and refuse
# anything that is not a regular file (a FIFO here would block the loop).
_self_dial_note_read() {
	[ -f "$_SELF_DIAL_NOTE" ] && [ ! -L "$_SELF_DIAL_NOTE" ] || return 0
	cat "$_SELF_DIAL_NOTE" 2>/dev/null || true
}

_self_dial_note_set() {
	local tmp="${_SELF_DIAL_NOTE}.tmp"
	( umask 077; printf '%s' "$1" > "$tmp" ) 2>/dev/null && \
		mv -f "$tmp" "$_SELF_DIAL_NOTE" 2>/dev/null || rm -f "$tmp" 2>/dev/null
}

_self_dial_note_clear() {
	rm -f "$_SELF_DIAL_NOTE" 2>/dev/null || true
}

# Report a condition once per distinct cause.  $1 is what gets latched, $2 is
# what gets said; keeping them separate stops the latch key and the message
# from having to agree word for word.
_self_dial_report() {
	[ "$1" = "$(_self_dial_note_read)" ] && return 0
	log "WARN: tproxy self-dial guard: $2"
	_self_dial_note_set "$1"
}

# Handles only mean something inside one generation of the table: surflare
# destroys and recreates inet surflare on every start and the new table hands
# the same numbers out again, so a listing taken a moment ago can name someone
# else's rule.  Re-read the chain and confirm the line still carries our tag
# before deleting; the extra read only happens when there is something to
# delete.
_self_dial_delete_tagged() {
	local h="$1" tag="${2:-$_SELF_DIAL_TAG}" quiet="${3:-}" now err
	now=$(nft -a list chain inet surflare output 2>/dev/null) || return 0
	printf '%s\n' "$now" | grep -F "comment \"$tag\"" \
		| grep -q "# handle $h\$" || return 0
	if err=$(nft delete rule inet surflare output handle "$h" 2>&1); then
		return 0
	fi
	# The caller that owns the rule names it in its own report; this one is the
	# guard's, and a copy of ours announced as the guard's is a wrong lead.
	[ -n "$quiet" ] && return 0
	_self_dial_report "delete-failed-$h" \
		"could not remove stale copy $h: ${err%%$'\n'*}"
}

_patch_surflare_self_dial_guard() {
	# The same rebuilds that recreate the guard also recreate the chain's own
	# DNS mark rules, so the local-destination bypass is re-applied here, ahead
	# of every return: a call placed after them runs only when this function
	# fails, which is how the first version of this fix came to do nothing in
	# production while its test stayed green.
	_ensure_dns_local_bypass
	# -a is not decoration: handles only appear in the listing when it is
	# passed, and every decision below keys on them.
	local listing err tagged our_line our_handle head_handle stale first
	# No separate existence probe: asking for the whole table first dumps every
	# set element (103 KB at real chnroute size) and costs more than the rest of
	# this function put together, while a missing table fails the chain listing
	# the same way and lands in the branch below.
	if ! listing=$(nft -a list chain inet surflare output 2>/dev/null); then
		err=$(nft -a list chain inet surflare output 2>&1 >/dev/null | head -1)
		# An nft that dies without a word must not be filed under "the chain
		# is not there yet", which is the one cause that resolves itself.
		[ -z "$err" ] && err="(nft failed with no output)"
		# No -q: when SIGPIPE reaches this process ignored, a reader that exits on
		# the first match leaves the writer's tail failing with "write error:
		# Broken pipe".  Reading to EOF costs nothing here.
		if printf '%s' "$err" | grep -i 'no such file\|does not exist' >/dev/null; then
			_self_dial_report "no-chain" "output chain missing, not applied"
		else
			_self_dial_report "chain unreadable: $err" "chain unreadable: $err"
		fi
		return 0
	fi
	# The rule must be ours, on our selector, on our port, still dropping, and
	# first in the chain: other components insert their accepts at the head
	# after us, and an accept above this drop hands the self-dial back to the
	# tunnel.
	tagged=$(printf '%s\n' "$listing" | grep -F "comment \"$_SELF_DIAL_TAG\"" \
		| sed -n 's/.*# handle \([0-9]*\).*/\1/p')
	our_line=$(printf '%s\n' "$listing" | grep -F "comment \"$_SELF_DIAL_TAG\"" \
		| grep -F "oifname \"lo\"" | grep -E 'tcp dport 10800([[:space:]]|$)' \
		| grep ' drop' | head -1)
	our_handle=""
	[ -n "$our_line" ] && our_handle=$(printf '%s\n' "$our_line" \
		| sed -n 's/.*# handle \([0-9]*\).*/\1/p')
	# The chain's own handle arrives on a line that contains "{ # handle";
	# a rule line never does, even when the rule uses a set literal.
	head_handle=$(printf '%s\n' "$listing" | grep '# handle' | grep -v '{ # handle' \
		| head -1 | sed -n 's/.*# handle \([0-9]*\).*/\1/p')
	# Copies that are not ours any more (an earlier revision, a hand edit, a
	# racing caller) are removed on every pass, including the healthy one:
	# they would otherwise be shadowed by the head drop and stay forever.
	for stale in $tagged; do
		[ "$stale" = "$our_handle" ] && continue
		_self_dial_delete_tagged "$stale"
	done
	if [ -n "$our_handle" ]; then
		[ "$our_handle" = "$head_handle" ] && {
			_self_dial_note_clear
			return 0
		}
		_self_dial_delete_tagged "$our_handle"
	fi
	if err=$(nft insert rule inet surflare output oifname "lo" tcp dport 10800 \
			counter drop comment "$_SELF_DIAL_TAG" 2>&1); then
		_self_dial_note_clear
		return 0
	fi
	first="${err%%$'\n'*}"
	[ -z "$first" ] && first="(nft failed with no output)"
	_self_dial_report "$first" "insert failed: $first"
}

# A query a local process sends to this router still carries dport 53, so the
# chain's own mark rules catch it before dnsmasq sees it and hand it to the
# tproxy inbound.  That inbound forwards a connection to its original
# destination -- the router itself -- so the query is never answered.  Measured
# on live with the marks in place: 127.0.0.1:53 and the LAN address answered
# 0/5 probes while ::1, which no mark rule matched, answered 5/5, and every
# getaddrinfo on the router paid the dead-server timeout before falling back.
#
# Accept local destinations ahead of the marks.  It stays behind the self-dial
# guard, which must remain the chain's first rule, and it is keyed by its own
# comment: the tag is ours alone and survives rendering, while matching on rule
# text would also adopt a rule someone else wrote.
_DNS_LOCAL_TAG="watchdog-dns-local-bypass"

# True when a rule line selects DNS.  Recognised: a bare `dport 53`, a set such as
# `dport { 53, 853 }`, a named port set (`dport @name`, which cannot be read off the
# line and may hold 53, so it counts), and the portless catch-all that marks every
# tcp/udp packet.  A substring test is not enough: `5353` contains `53`, and in a
# set the port hides behind punctuation. The caller joins wrapped rules first.
# A port range spanning 53 and a single-protocol, portless selector are not
# recognised here; placement uses the guard rather than this diagnostic check.
_dns_selects_rule() {
	local rule spec
	# Only the rule's own port spec is read.  nft renders a counter, the handle and
	# the comment into the same line, and none of them is part of what the rule
	# selects: a counter that happens to read 53, or a comment that mentions a
	# port, must not make the rule look like a DNS rule -- nor hide one.
	# Only the comment needs stripping: the port spec is parsed from the literal
	# `dport` onward, so a handle's digits can never reach it.
	rule=$(printf '%s\n' "$1" | sed -e 's/comment "[^"]*"//')
	spec=$(printf '%s\n' "$rule" | sed -n 's/.*dport {\([^}]*\)}.*/\1/p')
	if [ -z "$spec" ]; then
		spec=$(printf '%s\n' "$rule" | sed -n 's/.*dport \([^ ]*\).*/\1/p')
	fi
	# A named port set cannot be read off the line, and an unknown set may hold 53:
	# counting it as DNS keeps the accept above it rather than quietly leaving it
	# below a rule that would take the query first.
	case "$spec" in @*) return 0 ;; esac
	if [ -z "$spec" ]; then
		# No port selector at all: only the portless catch-all that hands the
		# proxy's whole protocol set over counts as selecting DNS.
		printf '%s\n' "$rule" | grep -Eq 'l4proto.*(tcp.*udp|udp.*tcp)'
		return
	fi
	printf '%s\n' "$spec" | grep -Eq '(^|[^0-9])53([^0-9]|$)'
}

_ensure_dns_local_bypass() {
	local listing ours first_idx dns_idx guard_idx next_handle err reason copy_idx copy_handle
	local stale_handles="" replacement_handle candidate_idx
	# No existence probe of its own: a missing chain fails this listing, and the
	# chain is the proxy's -- it is absent between a teardown and the next start
	# and comes back by itself, so that is not a fault to report.
	listing=$(nft -a list chain inet surflare output 2>/dev/null) || return 0
	# Placement never keys on how a DNS rule is spelled.  The accept goes directly
	# under the self-dial guard -- that is, before whatever rule follows the guard
	# -- and at the head only when the chain carries no guard.  Choosing an anchor
	# by spelling is what made the first version miss a set form and land behind a
	# catch-all.
	ours=$(printf '%s\n' "$(_logical_rules "$listing")" |
		grep -nF "comment \"$_DNS_LOCAL_TAG\"" | cut -d: -f1)
	if [ -n "$ours" ]; then
		first_idx=$(printf '%s\n' "$ours" | head -1)
		# Steady state: one copy, no DNS rule above it, and the guard still above
		# it.  _first_dns_rule_index answers 0 when the chain selects no DNS at all,
		# which satisfies the ordering instead of failing it: reading that 0 as a
		# line number made a chain with no DNS rules look drifted and rewrote two
		# rules on every pass.
		dns_idx=$(_first_dns_rule_index "$listing")
		guard_idx=$(_rule_index_of_comment "$listing" "$_SELF_DIAL_TAG")
		# The accept already sits as high as it may -- directly under the guard -- and
		# a DNS rule above the guard still takes the query first.  Rewriting cannot
		# move somebody else's rule, so the chain is reported and left alone instead of
		# being deleted and re-appended on every pass.
		if [ "$guard_idx" -gt 0 ] && [ "$first_idx" -eq "$((guard_idx + 1))" ] &&
			[ "$dns_idx" -gt 0 ] && [ "$dns_idx" -lt "$guard_idx" ]; then
			_dns_local_report "behind-dns-foreign" \
				"a DNS rule sits above the self-dial guard; the accept cannot get ahead of it"
			return 0
		fi
		# Position is not the whole story: a rule carrying our tag but selecting
		# something else would be adopted forever and never repaired, which is why the
		# guard checks its own rule's body the same way.
		if [ "$(printf '%s\n' "$ours" | wc -l)" -eq 1 ] &&
			_rule_at_index "$listing" "$first_idx" |
			grep -Eq "^fib daddr type local accept comment \"$_DNS_LOCAL_TAG\"" &&
			{ [ "$dns_idx" -eq 0 ] || [ "$dns_idx" -gt "$first_idx" ]; } &&
			{ [ "$guard_idx" -eq 0 ] || [ "$guard_idx" -lt "$first_idx" ]; }; then
			_dns_local_note_clear
			return 0
		fi
		# Keep the old handles, but do not delete a working accept before its
		# replacement has landed. A failed insert must leave the old chain intact.
		for copy_idx in $ours; do
			copy_handle=$(_rule_at_index "$listing" "$copy_idx" |
				sed -n 's/.*# handle \([0-9]*\).*/\1/p')
			[ -n "$copy_handle" ] && stale_handles="$stale_handles $copy_handle"
		done
	fi
	# The accept matches every local destination, and 127.0.0.1:10800 is one of
	# them, so it must sit *under* the self-dial guard rather than above it.  Three
	# placements cover every chain: before the rule that follows the guard, appended
	# when the guard is the last rule, and at the head only when there is no guard.
	# The listing carries the table and chain headers, so the guard's line number
	# says nothing on its own; whatever follows the guard is the rule to insert
	# before, and a listing that ends at the guard has no such handle.
	guard_idx=$(_rule_index_of_comment "$listing" "$_SELF_DIAL_TAG")
	next_handle=""
	if [ "$guard_idx" -gt 0 ]; then
		# The rule after the guard can be rendered over several lines, and only the
		# last of them carries the handle, so this scans forward instead of reading one
		# line.  Reading a single line made a wrapped rule look like "the guard is
		# last", which silently switched the placement to append -- below the DNS marks.
		next_handle=$(_rule_at_index "$listing" "$((guard_idx + 1))" |
			sed -n 's/.*# handle \([0-9]*\).*/\1/p')
	fi
	# A duplicate does not require another insert if the intended position already
	# holds a usable copy. Keep it while retrying cleanup of the other handles.
	candidate_idx=$((guard_idx + 1))
	replacement_handle=""
	if _rule_at_index "$listing" "$candidate_idx" |
		grep -Eq "^fib daddr type local accept comment \"$_DNS_LOCAL_TAG\""; then
		replacement_handle=$(_rule_at_index "$listing" "$candidate_idx" |
			sed -n 's/.*# handle \([0-9]*\).*/\1/p')
	fi
	if [ -z "$replacement_handle" ]; then
		# Exit status, not "printed nothing": nft can succeed and still write to stderr,
		# and a silent stderr is not the same thing as a rule that landed.  A failure
		# that says nothing still has to carry a reason, or the report reads "failed: "
		# and the operator learns nothing -- that default is applied at each report.
		if [ -n "$next_handle" ]; then
			if ! err=$(nft insert rule inet surflare output position "$next_handle" \
				fib daddr type local accept comment "$_DNS_LOCAL_TAG" 2>&1); then
				reason=${err%%$'\n'*}
				[ -n "$reason" ] || reason="(nft failed with no output)"
				_dns_local_report "insert-failed-position" \
					"inserting the local-destination accept under the guard failed: ${reason}"
				return 0
			fi
		elif [ "$guard_idx" -gt 0 ]; then
			# The guard is the chain's last rule, so appending is the only way to land
			# under it.  Inserting at the head here put the accept above the very drop
			# it has to sit under, and nothing converged.
			if ! err=$(nft add rule inet surflare output \
				fib daddr type local accept comment "$_DNS_LOCAL_TAG" 2>&1); then
				reason=${err%%$'\n'*}
				[ -n "$reason" ] || reason="(nft failed with no output)"
				_dns_local_report "insert-failed-append" \
					"appending the local-destination accept under the guard failed: ${reason}"
				return 0
			fi
		elif ! err=$(nft insert rule inet surflare output \
			fib daddr type local accept comment "$_DNS_LOCAL_TAG" 2>&1); then
			reason=${err%%$'\n'*}
			[ -n "$reason" ] || reason="(nft failed with no output)"
			_dns_local_report "insert-failed-head" \
				"inserting the local-destination accept at the head failed: ${reason}"
			return 0
		fi
	fi
	# Verify the replacement at its intended position, not the first tagged
	# copy: an old copy can still be above the guard until cleanup completes.
	if ! listing=$(nft -a list chain inet surflare output 2>/dev/null); then
		_dns_local_report "chain-unreadable-after-insert" \
			"the chain could not be read after inserting the replacement; old copies were kept"
		return 0
	fi
	guard_idx=$(_rule_index_of_comment "$listing" "$_SELF_DIAL_TAG")
	candidate_idx=$((guard_idx + 1))
	if ! _rule_at_index "$listing" "$candidate_idx" |
		grep -Eq "^fib daddr type local accept comment \"$_DNS_LOCAL_TAG\""; then
		first_idx=$(_rule_index_of_comment "$listing" "$_DNS_LOCAL_TAG")
		if [ "$first_idx" -eq 0 ]; then
			_dns_local_report "vanished" \
				"the local-destination accept was absent right after a successful insert"
		elif [ "$guard_idx" -gt "$first_idx" ]; then
			_dns_local_report "guard-below" \
				"the self-dial guard sits below the local-destination accept"
		else
			_dns_local_report "behind-dns" \
				"the local-destination accept sits behind a DNS rule and will not match"
		fi
		return 0
	fi
	replacement_handle=$(_rule_at_index "$listing" "$candidate_idx" |
		sed -n 's/.*# handle \([0-9]*\).*/\1/p')
	[ -n "$replacement_handle" ] || return 0
	for copy_handle in $stale_handles; do
		[ "$copy_handle" = "$replacement_handle" ] && continue
		_self_dial_delete_tagged "$copy_handle" "$_DNS_LOCAL_TAG" quiet
	done
	if [ -n "$stale_handles" ]; then
		if ! listing=$(nft -a list chain inet surflare output 2>/dev/null); then
			_dns_local_report "chain-unreadable-after-delete" \
				"the chain could not be read after removing a stale copy, so its state is unknown"
			return 0
		fi
		ours=$(printf '%s\n' "$(_logical_rules "$listing")" |
			grep -F "comment \"$_DNS_LOCAL_TAG\"" |
			sed -n 's/.*# handle \([0-9]*\).*/\1/p')
		if [ "$ours" != "$replacement_handle" ]; then
			_dns_local_report "copy-stuck" \
				"a stale copy of the local-destination accept could not be removed"
			return 0
		fi
	fi
	first_idx=$(_rule_index_of_comment "$listing" "$_DNS_LOCAL_TAG")
	dns_idx=$(_first_dns_rule_index "$listing")
	if [ "$dns_idx" -gt 0 ] && [ "$dns_idx" -lt "$first_idx" ]; then
		_dns_local_report "behind-dns" \
			"the local-destination accept sits behind a DNS rule and will not match"
		return 0
	fi
	_dns_local_note_clear
}

# One logical rule per line, so a rule nft wrapped over several lines is still one
# rule to every reader here.
_logical_rules() {
	# One invocation for the entire listing: per-line sed starts a process for
	# every rule on each watchdog tick. A handle terminates a wrapped rule.
	printf '%s\n' "$1" | awk '
		{
			sub(/^[[:space:]]+/, "")
			sub(/[[:space:]]+$/, "")
			if ($0 == "") next
			if (buf == "" && ($0 ~ /^(table|chain) .*\{/ ||
			    $0 ~ /^type .*;$/ || $0 == "}")) next
			buf = (buf == "" ? $0 : buf " " $0)
			if ($0 ~ /# handle [0-9]+$/) {
				print buf
				buf = ""
			}
		}'
}
# Index of the logical rule carrying a comment tag, 0 when there is none.
_rule_index_of_comment() {
	local n=0 rule
	while IFS= read -r rule; do
		n=$((n + 1))
		if printf '%s\n' "$rule" | grep -qF "comment \"$2\""; then
			printf '%s\n' "$n"
			return 0
		fi
	done <<EOF
$(_logical_rules "$1")
EOF
	printf '0\n'
}

# Index of the first logical rule that selects DNS, 0 when there is none.
_first_dns_rule_index() {
	local n=0 rule
	while IFS= read -r rule; do
		n=$((n + 1))
		if _dns_selects_rule "$rule"; then
			printf '%s\n' "$n"
			return 0
		fi
	done <<EOF
$(_logical_rules "$1")
EOF
	printf '0\n'
}

# The logical rule at an index, for shape checks.
_rule_at_index() {
	local n=0 rule
	while IFS= read -r rule; do
		n=$((n + 1))
		if [ "$n" -eq "$2" ]; then
			printf '%s\n' "$rule"
			return 0
		fi
	done <<EOF
$(_logical_rules "$1")
EOF
}

# The bypass keeps its own latch: the self-dial guard clears its note on every
# healthy pass, which would re-log a persistent DNS failure on every tick.
_DNS_LOCAL_NOTE="${_DNS_LOCAL_NOTE:-/run/surflare_dns_local_bypass.$$.note}"

_dns_local_report() {
	# Same latch discipline as the self-dial note: a condition is said once per
	# cause, and the note is read only when it is a regular file, so a symlink or
	# a FIFO dropped in /run cannot steer this.
	local said=""
	if [ -f "$_DNS_LOCAL_NOTE" ] && [ ! -L "$_DNS_LOCAL_NOTE" ]; then
		said=$(cat "$_DNS_LOCAL_NOTE" 2>/dev/null || true)
	fi
	[ "$1" = "$said" ] && return 0
	log "WARN: DNS local bypass: $2"
	if ! (
		umask 077
		printf '%s' "$1" >"${_DNS_LOCAL_NOTE}.tmp"
	) 2>/dev/null; then
		rm -f "${_DNS_LOCAL_NOTE}.tmp" 2>/dev/null || true
		return 0
	fi
	mv -f "${_DNS_LOCAL_NOTE}.tmp" "$_DNS_LOCAL_NOTE" 2>/dev/null ||
		rm -f "${_DNS_LOCAL_NOTE}.tmp" 2>/dev/null || true
}

# A verified-healthy pass clears the latch, so a later, different failure is
# reported again; nothing else in the daemon would clear it.
_dns_local_note_clear() {
	rm -f "$_DNS_LOCAL_NOTE" 2>/dev/null || true
}

_setup_kernel_moat() {
	if ! command -v nft >/dev/null 2>&1; then
		return 0
	fi
	# Upstream filter injects spoofed TCP FIN+ACK and RST packets to tear
	# down tunnelled connections. Priority -300 drops them before conntrack.
	#
	# F9: hard-drop of injected packets is gated on
	# /run/surflare_watchdog.moat_strict.  Absent = counter + log only.
	# This lets us measure observed injection rates over 48h before
	# deciding whether to enforce the drop in production.
	nft add table inet surflare_moat 2>/dev/null || true
	nft flush table inet surflare_moat 2>/dev/null || true
	# Clean up removed output chain (was 0xff DNS redirect, caused tproxy loop).
	nft delete chain inet surflare_moat output 2>/dev/null || true
	if ! nft add chain inet surflare_moat prerouting '{ type filter hook prerouting priority -300; policy accept; }' 2>/dev/null; then
		log "WARN: Kernel moat chain creation failed"
		return 1
	fi
	local moat_set_ok=1
	local moat_rules_ok=1
	local _moat_action='counter log prefix "moat: "'
	# moat_strict presence switches from counter-only to hard drop.
	if [ -f /run/surflare_watchdog.moat_strict ]; then
		_moat_action='drop'
	fi
	# Narrow window signature set: upstream filter has been observed
	# using 32, 64, 78, 128.  A range (1-128) is rejected by some
	# nftables versions and over-matches legitimate small-window
	# connections (interactive SSH, some games).
	if ! nft add set inet surflare_moat win_sizes \
		'{ type inet_service; flags interval; elements = { 32, 64, 78, 128 } }' 2>/dev/null; then
		# Older nft may not support nested set in element syntax; fall
		# back to explicit per-window rules.  This is wider than the
		# set-based version but still bounded to observed signatures.
		# Set failure is NOT a hard failure -- the per-window fallback
		# rules below still cover the observed signature set.
		moat_set_ok=0
	fi
	# "flags & fin == fin" matches both pure FIN [F] and FIN+ACK [F.] --
	# upstream filter sends [F.].  iifname != "br-lan" restricts to
	# WAN-originated packets so LAN devices' normal connection closures
	# (which also have window=78 on iOS/macOS) are not false-positived.
	# shellcheck disable=SC2086
	nft add rule inet surflare_moat prerouting \
		iifname != "br-lan" tcp flags \& fin == fin tcp window @win_sizes ${_moat_action} 2>/dev/null || \
		nft add rule inet surflare_moat prerouting \
			iifname != "br-lan" tcp flags \& fin == fin tcp window 78 ${_moat_action} 2>/dev/null || \
		nft add rule inet surflare_moat prerouting \
			iifname != "br-lan" tcp flags \& fin == fin ${_moat_action} 2>/dev/null || moat_rules_ok=0
	# RST injection
	# shellcheck disable=SC2086
	nft add rule inet surflare_moat prerouting \
		iifname != "br-lan" tcp flags \& rst == rst tcp window @win_sizes ${_moat_action} 2>/dev/null || \
		nft add rule inet surflare_moat prerouting \
			iifname != "br-lan" tcp flags \& rst == rst tcp window 78 ${_moat_action} 2>/dev/null || \
		nft add rule inet surflare_moat prerouting \
			iifname != "br-lan" tcp flags \& rst == rst ${_moat_action} 2>/dev/null || moat_rules_ok=0
	# F9: explicitly allow ICMPv6 packet-too-big so PMTUD continues to
	# work even when other ICMPv6 unreachables are being filtered.
	# Without this, IPv6 connections that need to discover a smaller
	# MTU hang indefinitely.
	nft add rule inet surflare_moat prerouting \
		ip6 nexthdr icmpv6 icmpv6 type packet-too-big accept 2>/dev/null || moat_rules_ok=0
	# GFW RST injection defense: drop ALL incoming RST on WAN.
	# GFW spoofs VPN server IPs and sends duplicate RSTs (2-3 copies,
	# identical seq, microseconds apart) to kill VPN tunnels. Legitimate
	# servers close via FIN; RST is abnormal and safely dropped on WAN.
	# sing-box detects dead connections via its own 5s timeout, so
	# dropping RST only delays failure detection by at most 5s.
	# Placed in prerouting (priority -300, before conntrack) so RSTs
	# are dropped before the TCP stack honors them.
	nft add rule inet surflare_moat prerouting \
		iifname != "br-lan" tcp flags \& rst == rst drop 2>/dev/null || moat_rules_ok=0
	# NOTE: moat output chain (0xff DNS -> 0x1) REMOVED.
	# surflare-proxy uses SO_MARK=0xff for ALL outbound including its
	# own DNS (DoT to 223.5.5.5/120.53.53.53:853, DoH to 223.6.6.6:443).
	# Redirecting 0xff+{53,853} -> 0x1 routes those queries through
	# tproxy (ip rule fwmark 0x1 -> lo) back to surflare-proxy's own
	# :10800 listener, where sing-box detects self-loop and rejects.
	# surflare-proxy's direct DNS is intentional -- it needs to resolve
	# relay nodes.  DNS leak protection belongs at the resolver layer
	# (SmartDNS routes domestic direct, foreign via VPN), not at the
	# nftables mark level for the proxy's own traffic.
	if [ "$moat_rules_ok" -eq 1 ]; then
		local _mode_desc
		if [ -f /run/surflare_watchdog.moat_strict ]; then
			_mode_desc="dropping injected FIN/RST (strict mode)"
		else
			_mode_desc="counter+log only (touch /run/surflare_watchdog.moat_strict to enable drop)"
		fi
		if [ "$moat_set_ok" -eq 1 ]; then
			log "Kernel moat deployed: interval-set rules (windows 32/64/78/128) -- ${_mode_desc}"
		else
			log "Kernel moat deployed: hardcoded fallback rules (window 78 only, set creation failed) -- ${_mode_desc}"
		fi
	else
		log "WARN: moat rules failed to load; moat is INACTIVE"
	fi
}

_setup_chnroute() {
	# Populates CN bypass CIDRs into killswitch bypass_ipv4/bypass_ipv6
	# (both modes) and surflare output chain cn_ipv4/cn_ipv6 accept rules
	# (global mode only -- router-originated CN).  LAN tproxy cn_direct
	# is a separate load via _load_tproxy_cn_direct (both modes).
	local cn_v4_file="/etc/surflare/cn_ipv4.txt"
	local cn_v6_file="/etc/surflare/cn_ipv6.txt"
	mkdir -p /etc/surflare 2>/dev/null || true
	local baseline_dir="/usr/local/share/surflare/routes"
	if [ ! -f "$cn_v4_file" ] && [ -f "$baseline_dir/cn_ipv4.txt" ]; then
		log "WARN: /etc/surflare/cn_ipv4.txt missing, loading built-in baseline"
		cp "$baseline_dir/cn_ipv4.txt" "$cn_v4_file" 2>/dev/null || true
	fi
	if [ ! -f "$cn_v6_file" ] && [ -f "$baseline_dir/cn_ipv6.txt" ]; then
		log "WARN: /etc/surflare/cn_ipv6.txt missing, loading built-in baseline"
		cp "$baseline_dir/cn_ipv6.txt" "$cn_v6_file" 2>/dev/null || true
	fi

	# Global mode needs inet surflare table for the output chain cn_ipv4 rule.
	# Rule mode skips the surflare output chain (app-layer handles CN split),
	# but still needs killswitch bypass_ipv4 populated.
	local _surflare_table_ready=0
	if nft list table inet surflare >/dev/null 2>&1; then
		_surflare_table_ready=1
	fi
	if [ "$MODE" = "global" ] && [ "$_surflare_table_ready" -eq 0 ]; then
		log "WARN: inet surflare table not ready, skipping output-chain CN bypass"
		# Do NOT return: killswitch bypass_ipv4 can still be populated
		# even when surflare table is absent.  Fall through.
	fi
	# Either mode: killswitch table is required for bypass_ipv4 population.
	if ! nft list table inet killswitch >/dev/null 2>&1; then
		log "WARN: killswitch table not ready, skipping CN bypass"
		return 1
	fi

	local bypass_applied=0
	local cn_v4_extra_file="/etc/surflare/cn_ipv4_extra.txt"

	# --- surflare output chain (global mode only) ---
	# Kernel-level CN bypass for the router's own processes.  Each protocol
	# has its own retry loop because the surflare table may still be loading.
	if [ "$MODE" = "global" ] && [ "$_surflare_table_ready" -eq 1 ]; then
		if [ -f "$cn_v4_file" ]; then
			local cn_count cn_date
			cn_count=$(grep -vc '^#' "$cn_v4_file" 2>/dev/null || echo 0)
			cn_date=$(stat -c '%y' "$cn_v4_file" 2>/dev/null | cut -d' ' -f1)
			log "Applying Chnroute v4 to surflare output: ${cn_count} prefixes (${cn_date})"

			nft add set inet surflare cn_ipv4 '{ type ipv4_addr; flags interval; }' 2>/dev/null || true
			nft flush set inet surflare cn_ipv4 2>/dev/null || true

			local tmp_nft
tmp_nft=$(mktemp /tmp/cn_ipv4.XXXXXX)
			local _v4_data
			_v4_data=$(_filter_prefixes "$cn_v4_file" 4)
			if [ -z "$_v4_data" ]; then
				log "WARN: ${cn_v4_file} has no valid CIDRs, skipping surflare cn_ipv4"
			else
			printf 'add element inet surflare cn_ipv4 { %s }\n' "$_v4_data" > "$tmp_nft"
			local _v4_ok=0 _v4_try=0
			while [ "$_v4_try" -lt 3 ] && [ "$_v4_ok" -eq 0 ]; do
				if nft -f "$tmp_nft" 2>/dev/null; then _v4_ok=1
				else _v4_try=$((_v4_try+1)); [ "$_v4_try" -lt 3 ] && sleep 2; fi
			done
			if [ "$_v4_ok" -eq 1 ]; then
				if ! nft list chain inet surflare output 2>/dev/null \
					| grep -q 'ip daddr @cn_ipv4 accept'; then
					nft insert rule inet surflare output ip daddr @cn_ipv4 accept 2>/dev/null || true
				fi
				log "Chnroute v4 applied: CN prefixes bypass proxy via output chain"
				bypass_applied=$((bypass_applied + 1))
			else
				log "WARN: Failed to load Chnroute v4 into surflare output after 3 attempts"
			fi
			fi
			rm -f "$tmp_nft"
		fi

		if [ -f "$cn_v6_file" ]; then
			local cn_count_v6 cn_date_v6
			cn_count_v6=$(grep -vc '^#' "$cn_v6_file" 2>/dev/null || echo 0)
			cn_date_v6=$(stat -c '%y' "$cn_v6_file" 2>/dev/null | cut -d' ' -f1)
			log "Applying Chnroute v6 to surflare output: ${cn_count_v6} prefixes (${cn_date_v6})"

			nft add set inet surflare cn_ipv6 '{ type ipv6_addr; flags interval; }' 2>/dev/null || true
			nft flush set inet surflare cn_ipv6 2>/dev/null || true

			local tmp_nft_v6
tmp_nft_v6=$(mktemp /tmp/cn_ipv6.XXXXXX)
			local _v6_data
			_v6_data=$(_filter_prefixes "$cn_v6_file" 6)
			if [ -z "$_v6_data" ]; then
				log "WARN: ${cn_v6_file} has no valid CIDRs, skipping surflare cn_ipv6"
			else
			printf 'add element inet surflare cn_ipv6 { %s }\n' "$_v6_data" > "$tmp_nft_v6"
			local _v6_ok=0 _v6_try=0
			while [ "$_v6_try" -lt 3 ] && [ "$_v6_ok" -eq 0 ]; do
				if nft -f "$tmp_nft_v6" 2>/dev/null; then _v6_ok=1
				else _v6_try=$((_v6_try+1)); [ "$_v6_try" -lt 3 ] && sleep 2; fi
			done
			if [ "$_v6_ok" -eq 1 ]; then
				if ! nft list chain inet surflare output 2>/dev/null \
					| grep -q 'ip6 daddr @cn_ipv6 accept'; then
					nft insert rule inet surflare output ip6 daddr @cn_ipv6 accept 2>/dev/null || true
				fi
				log "Chnroute v6 applied: CN v6 prefixes bypass proxy via output chain"
				bypass_applied=$((bypass_applied + 1))
			else
				log "WARN: Failed to load Chnroute v6 into surflare output after 3 attempts"
			fi
			fi
			rm -f "$tmp_nft_v6"
		fi

		# Cloud CDN extra bypass additive to surflare cn_ipv4 (Tencent/Alibaba APAC).
		if [ -f "$cn_v4_extra_file" ]; then
			local extra_count extra_date
			extra_count=$(grep -vc '^#' "$cn_v4_extra_file" 2>/dev/null || echo 0)
			extra_date=$(stat -c '%y' "$cn_v4_extra_file" 2>/dev/null | cut -d' ' -f1)
			log "Cloud CDN extra: ${extra_count} CIDRs (${extra_date}) -> surflare cn_ipv4"
			local tmp_extra="/tmp/cn_v4_extra_$$.nft"
			local _extra_data
			_extra_data=$(_filter_prefixes "$cn_v4_extra_file" 4)
			if [ -z "$_extra_data" ]; then
				log "WARN: ${cn_v4_extra_file} has no valid CIDRs"
			else
			printf 'add element inet surflare cn_ipv4 { %s }\n' "$_extra_data" > "$tmp_extra"
			if nft -f "$tmp_extra" 2>/dev/null; then
				log "Cloud CDN extra bypass applied to surflare cn_ipv4"
			else
				log "WARN: cloud CDN extra bypass load failed (nft error)"
			fi
			fi
			rm -f "$tmp_extra"
		fi
	fi

	# --- killswitch bypass sets (both modes, one atomic batch) ---
	# Build a single nft batch file containing flush+add for all sources
	# (v4 + cloud CDN extra + v6).  One nft -f call = one netlink transaction.
	# No race window between cn_ipv4.txt and cn_ipv4_extra.txt loading.
	local _ks_batch
_ks_batch=$(mktemp /tmp/ks_bypass_all.XXXXXX)
	local _ks_sources=0
	: > "$_ks_batch"

	if [ -f "$cn_v4_file" ]; then
		local _cn_count _cn_date _ks_v4
		_cn_count=$(grep -vc '^#' "$cn_v4_file" 2>/dev/null || echo 0)
		_cn_date=$(stat -c '%y' "$cn_v4_file" 2>/dev/null | cut -d' ' -f1)
		_ks_v4=$(_filter_prefixes "$cn_v4_file" 4)
		if [ -n "$_ks_v4" ]; then
			{
				printf 'flush set inet killswitch bypass_ipv4\n'
				printf 'add element inet killswitch bypass_ipv4 { %s }\n' "$_ks_v4"
			} >> "$_ks_batch"
			_ks_sources=$((_ks_sources + 1))
		else
			log "WARN: ${cn_v4_file} has no valid CIDRs, bypass_ipv4 not updated"
		fi
	fi
	# Cloud CDN extra: additive to bypass_ipv4 (same batch, no separate flush).
	if [ -f "$cn_v4_extra_file" ]; then
		local _ks_extra
		_ks_extra=$(_filter_prefixes "$cn_v4_extra_file" 4)
		[ -n "$_ks_extra" ] && \
			printf 'add element inet killswitch bypass_ipv4 { %s }\n' "$_ks_extra" >> "$_ks_batch"
	fi
	if [ -f "$cn_v6_file" ]; then
		local _ks_v6
		_ks_v6=$(_filter_prefixes "$cn_v6_file" 6)
		if [ -n "$_ks_v6" ]; then
			{
				printf 'flush set inet killswitch bypass_ipv6\n'
				printf 'add element inet killswitch bypass_ipv6 { %s }\n' "$_ks_v6"
			} >> "$_ks_batch"
			_ks_sources=$((_ks_sources + 1))
		else
			log "WARN: ${cn_v6_file} has no valid CIDRs, bypass_ipv6 not updated"
		fi
	fi

	if [ "$_ks_sources" -gt 0 ]; then
		if nft -f "$_ks_batch" 2>/dev/null; then
			bypass_applied=$((bypass_applied + _ks_sources))
			log "Killswitch bypass synced: v4+extra+v6 atomic, mode=${MODE}"
		else
			log "WARN: killswitch bypass atomic sync failed"
		fi
	fi
	rm -f "$_ks_batch"

	if [ "$bypass_applied" -eq 0 ]; then
		log "WARN: no chnroute files; CN bypass disabled"
	fi
	# cn_direct is NOT populated here: _restore_tproxy (called later in the
	# connect flow) does destroy+reload which empties all sets.  The connect
	# flow calls _load_tproxy_cn_direct after _restore_tproxy instead.
}

# Load CN CIDRs into sw_lan_tproxy cn_direct/cn6_direct sets so that
# CN-destined LAN traffic bypasses tproxy and exits via ISP direct.
# Runs in both modes.  In rule mode sing-box still splits at app
# layer; nft return is additive (hits go ISP direct, misses still
# reach sing-box).  Optional "force" arg is ignored -- leftover from
# when this was a rule-mode no-op.
# Called after _restore_tproxy (destroy+reload empties the sets)
# and at the end of _setup_chnroute (initial connect).
_load_tproxy_cn_direct() {
	# Belt-and-suspenders CN bypass at nftables layer.  In rule mode
	# sing-box also does CN split, but its geoip misses cloud CDN APAC
	# ranges (149.104.x etc.) that cn_ipv4_extra.txt covers.  Loading
	# cn_direct is strictly additive: hits go direct, misses still
	# reach sing-box for app-layer split.
	nft list table inet sw_lan_tproxy >/dev/null 2>&1 || return 0

	local cn_v4_file="/etc/surflare/cn_ipv4.txt"
	local cn_v4_extra_file="/etc/surflare/cn_ipv4_extra.txt"
	local cn_v6_file="/etc/surflare/cn_ipv6.txt"
	local _batch="/tmp/tproxy_cn_direct_$$.nft"
	local _loaded=0

	: > "$_batch"
	# IPv4: cn_ipv4.txt + cn_ipv4_extra.txt
	[ ! -f "$cn_v4_file" ] && \
		log "WARN: ${cn_v4_file} missing, cn_direct will be empty"
	if [ -f "$cn_v4_file" ]; then
		local _v4_cidrs
		_v4_cidrs=$(_filter_prefixes "$cn_v4_file" 4)
		if [ -n "$_v4_cidrs" ]; then
			{
				printf 'flush set inet sw_lan_tproxy cn_direct\n'
				printf 'add element inet sw_lan_tproxy cn_direct { %s }\n' "$_v4_cidrs"
			} >> "$_batch"
			_loaded=$((_loaded + 1))
		else
			log "WARN: ${cn_v4_file} has no valid CIDRs"
		fi
	fi
	if [ -f "$cn_v4_extra_file" ]; then
		local _extra_cidrs
		_extra_cidrs=$(_filter_prefixes "$cn_v4_extra_file" 4)
		[ -n "$_extra_cidrs" ] && \
			printf 'add element inet sw_lan_tproxy cn_direct { %s }\n' "$_extra_cidrs" >> "$_batch"
	fi
	# IPv6: cn_ipv6.txt
	[ ! -f "$cn_v6_file" ] && \
		log "WARN: ${cn_v6_file} missing, cn6_direct will be empty"
	if [ -f "$cn_v6_file" ]; then
		local _v6_cidrs
		_v6_cidrs=$(_filter_prefixes "$cn_v6_file" 6)
		if [ -n "$_v6_cidrs" ]; then
			{
				printf 'flush set inet sw_lan_tproxy cn6_direct\n'
				printf 'add element inet sw_lan_tproxy cn6_direct { %s }\n' "$_v6_cidrs"
			} >> "$_batch"
			_loaded=$((_loaded + 1))
		else
			log "WARN: ${cn_v6_file} has no valid CIDRs"
		fi
	fi

	if [ "$_loaded" -gt 0 ]; then
		local _nft_err
		if _nft_err=$(nft -f "$_batch" 2>&1); then
			local _v4c _v6c
			_v4c=$(nft list set inet sw_lan_tproxy cn_direct 2>/dev/null | grep -c '/')
			_v6c=$(nft list set inet sw_lan_tproxy cn6_direct 2>/dev/null | grep -c '/')
			log "Tproxy cn_direct loaded: ${_v4c} v4 + ${_v6c} v6 CIDRs (LAN CN bypass, all modes)"
		else
			log "WARN: tproxy cn_direct load failed: ${_nft_err}"
		fi
	fi
	rm -f "$_batch"
}

# _cn_domain_wide_intervals: print every entry in one cache set that is
# wider than a DNS answer.  IPv4 intervals count inclusively and a prefix
# counts as 2^(32-len).  IPv6 has no size arithmetic: any interval or any
# prefix other than /128 is already wider than a DNS reply.
# _cn_domain_strip_comments: drop element comments, including a comment
# whose closing quote sits on a later line.  Detection and every later read
# of the same listing must use the stripped text, because comment words can
# otherwise be mistaken for elements and empty out a rebuilt cache.
_cn_domain_strip_comments() {
	awk '
		BEGIN { in_comment = 0 }
		{
			line = $0
			out = ""
			while (length(line) > 0) {
				if (in_comment) {
					i = index(line, "\"")
					if (i == 0) { line = ""; break }
					line = substr(line, i + 1)
					in_comment = 0
					continue
				}
				i = index(line, "comment \"")
				if (i == 0) { out = out line; break }
				out = out substr(line, 1, i - 1)
				line = substr(line, i + 9)
				in_comment = 1
			}
			print out
		}'
}

_cn_domain_wide_intervals() {
	local _set="$1" _min
	_min="${CN_DOMAIN_MIN_SPAN:-2}"
	case "$_min" in
		''|*[!0-9]*)
			_cn_domain_guard_log_once "knob-span" "WARN: invalid CN_DOMAIN_MIN_SPAN=${CN_DOMAIN_MIN_SPAN:-}, using 2"
			_min=2
			;;
	esac
	local _max="${CN_DOMAIN_MIN_SPAN_MAX:-65536}"
	case "$_max" in
		''|*[!0-9]*)
			_cn_domain_guard_log_once "knob-span-max-invalid" "WARN: invalid CN_DOMAIN_MIN_SPAN_MAX=${CN_DOMAIN_MIN_SPAN_MAX:-}, using 65536"
			_max=65536
			;;
	esac
	[ "${#_max}" -gt 6 ] && _max=65536
	[ "${#_min}" -gt 6 ] && _min=2
	if [ "$_min" -gt "$_max" ]; then
		_cn_domain_guard_log_once "knob-span-max" "WARN: CN_DOMAIN_MIN_SPAN=${_min} above the supported maximum, clamped"
		_min="$_max"
	fi
	case "$_set" in
		cn6_domain_ips|gmail_smtp6)
			awk '{
				for (i = 1; i <= NF; i++) {
					t = $i
					gsub(/[{},]/, "", t)
					if (t !~ /:/) continue
					if (t ~ /-/) print t
					else if (t ~ /\//) {
						split(t, p, "/")
						if (p[2] != 128) print t
					}
				}
			}'
			;;
		*)
			grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(-[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+|/[0-9]+)?' |
			awk -v min="$_min" '
				function ip2int(s, a) {
					split(s, a, ".")
					return ((a[1] * 256 + a[2]) * 256 + a[3]) * 256 + a[4]
				}
				{
					if (index($0, "-") > 0) {
						split($0, p, "-")
						if (p[1] ~ /^[0-9.]+$/ && p[2] ~ /^[0-9.]+$/) {
							span = ip2int(p[2]) - ip2int(p[1]) + 1
							if (span >= min) print $0
						}
					} else if (index($0, "/") > 0) {
						split($0, p, "/")
						if (p[2] ~ /^[0-9]+$/ && p[2] < 32) {
							span = 2 ^ (32 - p[2])
							if (span >= min) print $0
						}
					}
				}'
			;;
	esac
}

# _cn_domain_guard_log_once: at most one record per message class and
# window.  The guard runs every minute and its lines go to /dev/kmsg;
# repeating them would wrap the ring buffer.  A single shared window would
# also let a routine message hide the error that explains a failed repair,
# so each class carries its own stamp.  The window is consumed only when a
# record is written, so a quiet run does not silence the first finding.
_cn_domain_guard_log_once() {
	local _key="$1" _msg="$2" _suppress
	_suppress="${CN_DOMAIN_GUARD_LOG_SUPPRESS:-3600}"
	case "$_suppress" in
		''|*[!0-9]*)
			_suppress=3600
			;;
	esac
	local _stamp_dir="${ZORO_ALERT_STAMP_DIR:-/run/surflare}"
	local _vkey_file
	_vkey_file="${_key//[^A-Za-z0-9_]/_}"
	local _stamp="${_stamp_dir}/cn_domain_guard.log.${_vkey_file}.stamp"
	mkdir -p "$_stamp_dir" 2>/dev/null || true
	if [ -f "$_stamp" ]; then
		local _age
		_age=$(($(date +%s) - $(stat -c %Y "$_stamp" 2>/dev/null || echo 0)))
		if [ "$_age" -ge 0 ] && [ "$_age" -lt "$_suppress" ]; then
			return 1
		fi
	fi
	if ! date +%s 2>/dev/null > "$_stamp"; then
		# An unwritable stamp directory must not turn into a per-cycle flood.
		# Keys carry hyphens, which are not valid in a variable name and would
		# turn ${name:-0} into a default-value expansion, so sanitise first.
		local _now _last _vkey _var
		_vkey="${_key//[^A-Za-z0-9_]/_}"
		_var="_cn_domain_guard_log_last_${_vkey}"
		_now=$(date +%s)
		_last=${!_var:-0}
		case "$_last" in
			''|*[!0-9]*) _last=0 ;;
		esac
		if [ "$_last" -le "$_now" ] && [ $((_now - _last)) -lt "$_suppress" ]; then
			return 1
		fi
		printf -v "$_var" '%s' "$_now"
	fi
	log "$_msg"
	return 0
}

_cn_domain_guard_due() {
	local _now="$1" _last _interval
	_interval="${CN_DOMAIN_GUARD_INTERVAL:-60}"
	case "$_interval" in
		''|*[!0-9]*)
			_cn_domain_guard_log_once "knob-interval" "WARN: invalid CN_DOMAIN_GUARD_INTERVAL=${CN_DOMAIN_GUARD_INTERVAL:-}, using 60"
			_interval=60
			;;
	esac
	[ "$_interval" -ge 1 ] || _interval=60
	_last="${_cn_domain_guard_last:-0}"
	case "$_last" in
		''|*[!0-9]*) _last=0 ;;
	esac
	# A backwards clock must not suppress inspection until wall time catches up.
	if [ "$_last" -gt "$_now" ]; then
		_last=0
	fi
	[ $((_now - _last)) -ge "$_interval" ] || return 1
	_cn_domain_guard_last=$_now
	return 0
}

# _cn_domain_guard_alert: page without consuming the global alert slot.
# Repaired and un-repaired outcomes carry separate stamps and classes, so a
# benign page for a defect that was fixed cannot hide a later page saying
# the cache could not be repaired.
_cn_domain_guard_alert() {
	local _body="$1" _key="${2:-unrepaired}" _cause="${3:-general}"
	local _vkey _stamp_key
	_vkey="${_key//[^A-Za-z0-9_]/_}"
	_stamp_key="${_vkey}_${_cause//[^A-Za-z0-9_]/_}"
	local _class="fault:cn-domain-${_stamp_key}"
	local _title="surflare: DNS cache unrepaired"
	local _sc="yes"
	local _deferred=0
	case "$_cause" in
		absent_copy|absent_table|parse)
			# A wide entry was seen and stays cached, or the listing was read
			# and could not be understood so the span may still be there.  Both
			# are the incident state and must reach the fallback channel, on a
			# longer window so an outage cannot spend the daily budget on
			# hourly repeats.
			_deferred=1
			;;
		config|set_name)
			# Nothing was read, or a name is simply wrong: there is no cache
			# state to report, so these stay off the emergency channel and the
			# operator works from the log.
			_sc="no"
			;;
	esac
	if [ "$_key" = "repaired" ]; then
		_class="fault:cn-domain-range"
		_title="surflare: DNS cache rebuilt"
		# A repaired cache is not an outage; keep the emergency fallback
		# budget for the pages that report something still broken.
		_sc="no"
	fi
	local _suppress="${CN_DOMAIN_GUARD_SUPPRESS:-3600}"
	case "$_suppress" in
		''|*[!0-9]*) _suppress=3600 ;;
	esac
	if [ "$_deferred" -eq 1 ]; then
		# At most three pages a day, which is what the fallback channel
		# accepts; a fourth would be dropped without a trace.
		_suppress=$((_suppress * 8))
	fi
	local _stamp_dir="${ZORO_ALERT_STAMP_DIR:-/run/surflare}"
	local _stamp="${_stamp_dir}/cn_domain_guard.${_stamp_key}.stamp"
	local _now
	mkdir -p "$_stamp_dir" 2>/dev/null || true
	_now=$(date +%s)
	# Test for the stamp's presence, not against a seed age: a suppression
	# window longer than the seed would otherwise silence every page forever.
	if [ -f "$_stamp" ]; then
		local _age
		_age=$((_now - $(stat -c %Y "$_stamp" 2>/dev/null || echo 0)))
		if [ "$_age" -ge 0 ] && [ "$_age" -lt "$_suppress" ]; then
			_cn_domain_guard_log_once "alert-suppressed-${_key}" "DNS cache guard ${_key} alert suppressed (${_age}s < ${_suppress}s)"
			return 0
		fi
	fi
	if ! date +%s 2>/dev/null > "$_stamp"; then
		# The fallback must keep the same per-outcome separation as the
		# file stamps, or a benign repair page hides the outage page.
		local _last _vkey _var
		_vkey="${_stamp_key}"
		_var="_cn_domain_guard_alert_last_${_vkey}"
		_last=${!_var:-0}
		if [ "$_last" -le "$_now" ] && [ $((_now - _last)) -lt "$_suppress" ]; then
			_cn_domain_guard_log_once "alert-suppressed-${_key}" 				"DNS cache guard ${_key} alert suppressed (fallback timer)"
			return 0
		fi
		printf -v "$_var" '%s' "$_now"
	fi
	_cn_domain_guard_log_once "guard-${_key}" "WARN: DNS cache guard ${_key}: ${_body}"
	(
		_deliver_alert "$_title" "$_body" "$_sc" "$_class"
	) 9>&- 200>&- &
}

# _guard_cn_domain_ranges: repair a DNS cache that holds an answer wider
# than a DNS answer.  Removing a single interval element from a set that is
# both interval and timeout was rejected on the router when this was written,
# and a rebuild repairs both copies in one transaction either way, so the
# repair rebuilds the
# cache: one transaction flushes every configured copy of the affected set
# and adds back the union of its healthy entries.  With every copy readable
# they then hold the same elements, so a tproxy return is not left without
# its killswitch accept.  Entries outside the span keep working; their expiry is refreshed
# to the set default.  Nothing is written when a copy cannot be read, since
# rebuilding from a partial view is what would create the one-sided state.
# The caller owns the interval gate; this function only checks the platform.
# _cn_domain_elements: list element tokens of one address family from a
# stripped "nft list set" body.
# _cn_domain_nft: bound every nft call; a stalled netlink would otherwise
# block the watchdog loop above the health gate.
_cn_domain_nft() {
	# Tests replace nft with a shell function, which timeout cannot reach.
	# That shortcut is gated so an injected function cannot disarm the bound.
	if [ "${CN_DOMAIN_TEST_MODE:-0}" = "1" ] && declare -F nft >/dev/null 2>&1; then
		nft "$@"
		return $?
	fi
	if command -v timeout >/dev/null 2>&1; then
		timeout 10 nft "$@"
		return $?
	fi
	nft "$@"
}

_cn_domain_elements() {
	case "$1" in
		v6)
			grep -oE '[0-9a-fA-F:]*:[0-9a-fA-F:.]*(-[0-9a-fA-F:.]+|/[0-9]+)?' || true
			;;
		*)
			grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(-[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+|/[0-9]+)?' || true
			;;
	esac
}

_guard_cn_domain_ranges() {
	[ "${PLATFORM:-}" = "router" ] || return 0
	command -v nft >/dev/null 2>&1 || return 0

	# Sets that hold deliberate prefixes by design must never be rebuilt,
	# even when the environment asks for them.
	local -a _sets=()
	local _refused=0
	read -r -a _sets <<< "$CN_DOMAIN_GUARD_SETS"
	local _set
	for _set in "${_sets[@]}"; do
		case " ${CN_DOMAIN_GUARD_ALLOWED_SETS} " in
			*" ${_set} "*) ;;
			*)
				_cn_domain_guard_log_once "set-name" "ERROR: refusing unknown cache set ${_set}"
				_cn_domain_guard_alert "cache set name ${_set} is not a guarded cache, nothing inspected" "unrepaired" "set_name"
				return 0
				;;
		esac
	done

	local _tables_out _table _set _out _clean _hit _wkey _table_set _family
	_tables_out=$(_cn_domain_nft list tables 2>/dev/null)
	if [ $? -ne 0 ]; then
		_cn_domain_guard_alert "nft table list inspection failed, cache not inspected" "unrepaired" "tables"
		return 0
	fi

	local -a _tables=()
	local -a _bad_tables=()
	local -a _cfg_tables=()
	read -r -a _cfg_tables <<< "$CN_DOMAIN_GUARD_TABLES"
	for _table in "${_cfg_tables[@]}"; do
		case "$_table" in
			''|*[!a-z0-9_]*)
				_cn_domain_guard_log_once "table-name" "ERROR: refusing unknown table name ${_table}"
				_bad_tables+=("$_table")
				continue
				;;
		esac
		case "$_tables_out" in
			*"table inet ${_table}"*) _tables+=("$_table") ;;
		esac
	done
	if [ "${#_bad_tables[@]}" -gt 0 ]; then
		_cn_domain_guard_log_once "table-name-config" "ERROR: ${_bad_tables[*]} is not a usable table name, cache not rebuilt"
		_cn_domain_guard_alert "${_bad_tables[*]} is not a usable table name, cache not rebuilt" "unrepaired" "config"
		return 0
	fi
	if [ "${#_tables[@]}" -eq 0 ]; then
		_cn_domain_guard_log_once "no-table" "INFO: no configured table present, cache not inspected"
		return 0
	fi

	# One read pass.  A set or a whole table that a configured peer does not
	# carry is recorded as absent: rebuilding the surviving copy alone is
	# what goes one-sided the moment the peer comes back, so such a set is
	# skipped below and paged instead.  Any other read error aborts the cycle,
	# because a cache state that cannot be read cannot be rebuilt from.
	local -A _listings=() _absent=() _unparsed=()
	local _err _tokens
	for _table in "${_tables[@]}"; do
		for _set in "${_sets[@]}"; do
			# Parse stdout only: stderr must never become element text.
			if ! _out=$(_cn_domain_nft list set inet "$_table" "$_set" 2>/dev/null); then
				_err=$(_cn_domain_nft list set inet "$_table" "$_set" 2>&1 >/dev/null)
				case "$_err" in
					*"No such file"*) _absent["${_table}|${_set}"]=1 ; continue ;;
				esac
				_err=$(printf '%s' "$_err" | tr '\n' ' ')
				_cn_domain_guard_log_once "inspect" "ERROR: cannot read ${_table} ${_set}: ${_err}"
				_cn_domain_guard_alert "cache set ${_table} ${_set} inspection failed, wide entry was not removed" "unrepaired" "inspect"
				return 0
			fi
			if printf '%s\n' "$_out" | grep -E 'comment "[^"]*"[^ ,}]|\\"' >/dev/null; then
				_cn_domain_guard_log_once "comment-quote-${_table}-${_set}" "ERROR: ${_table} ${_set} carries a comment this reader cannot follow, skipped"
				_cn_domain_guard_alert "cache set ${_table} ${_set} carries an unparsable comment, nothing rebuilt" "unrepaired" "parse"
				_unparsed["${_set}"]=1
				_refused=1
				continue
			fi
			_clean=$(printf '%s\n' "$_out" | _cn_domain_strip_comments)
			# A listing that names elements but parses to none means the
			# filter broke; rebuilding from that view would empty a cache.
			if printf '%s\n' "$_clean" | grep 'elements = {' >/dev/null &&
				[ -z "$(printf '%s\n' "$_clean" | _cn_domain_elements v4; printf '%s\n' "$_clean" | _cn_domain_elements v6)" ]; then
				_cn_domain_guard_log_once "parse" "ERROR: ${_table} ${_set} listed elements that could not be parsed, skipped"
				_cn_domain_guard_alert "cache set ${_table} ${_set} could not be parsed, nothing rebuilt" "unrepaired" "parse"
				_refused=1
				_unparsed["${_set}"]=1
				continue
			fi
			_listings["${_table}|${_set}"]="$_clean"
		done
	done
	# Nothing readable at all: say so once, unless a set was there and was
	# refused, in which case its own record already explains the cycle.
	if [ "${#_listings[@]}" -eq 0 ] && [ "$_refused" -eq 0 ]; then
		_cn_domain_guard_log_once "no-set" "INFO: no guarded cache set exists in ${_tables[*]}"
	fi
	[ "${#_listings[@]}" -gt 0 ] || return 0

	# Removing a single interval element from a set that is both interval and
	# timeout was rejected on the router when this was written, and a rebuild
	# repairs both copies in one transaction either way, so a defect is
	# repaired by rebuilding the
	# cache: one transaction flushes every configured copy of the set and adds
	# back the union of its healthy entries.  When every copy is readable they
	# then hold the same elements, which is what keeps the tproxy return and
	# the killswitch accept in step.
	local -A _offending=() _keep=()
	local -a _cmds=() _dirty=() _copies=() _healthy=() _rebuilt=() _emptied_sets=()
	local _emptied=0
	for _family in v4 v6; do
		_offending=()
		for _wkey in "${!_listings[@]}"; do
			_table_set="${_wkey%%|*}"
			_set="${_wkey#*|}"
			case "$_set" in
				cn6_domain_ips|gmail_smtp6) [ "$_family" = "v6" ] || continue ;;
				*) [ "$_family" = "v4" ] || continue ;;
			esac
			_out=$(printf '%s\n' "${_listings[$_wkey]}" | _cn_domain_wide_intervals "$_set")
			[ -n "$_out" ] || continue
			while IFS= read -r _hit; do
				[ -n "$_hit" ] || continue
				_cn_domain_guard_log_once "holds-${_table_set}-${_set}-${_hit//[.:\/]/-}" "WARN: ${_table_set} ${_set} holds ${_hit}"
				_offending["${_set}|${_hit}"]=1
			done <<< "$_out"
		done
		[ "${#_offending[@]}" -gt 0 ] || continue

		_dirty=()
		for _wkey in "${!_offending[@]}"; do
			_set="${_wkey%%|*}"
			case " ${_dirty[*]-} " in
				*" ${_set} "*) ;;
				*) _dirty+=("$_set") ;;
			esac
		done

		for _set in "${_dirty[@]}"; do
			_keep=()
			_copies=()
			local _copy_missing=""
			local _cfg_table
			if [ -n "${_unparsed["$_set"]:-}" ]; then
				continue
			fi
			for _cfg_table in "${_cfg_tables[@]}"; do
				case " ${_tables[*]} " in
					*" ${_cfg_table} "*)
						if [ -n "${_absent["${_cfg_table}|${_set}"]:-}" ]; then
							_copy_missing="$_cfg_table"
							break
						fi
						;;
					*)
						_copy_missing="$_cfg_table"
						break
						;;
				esac
			done
			if [ -n "$_copy_missing" ]; then
				case " ${_tables[*]-} " in
					*" ${_copy_missing} "*)
						_cn_domain_guard_log_once "absent-copy" "WARN: ${_copy_missing} has no ${_set}; not rebuilding the other copy"
						_cn_domain_guard_alert "cache set ${_set} is missing from ${_copy_missing}, left as it is this cycle" "unrepaired" "absent_copy"
						;;
					*)
						_cn_domain_guard_log_once "absent-table" "WARN: table ${_copy_missing} is absent; not rebuilding ${_set}"
						_cn_domain_guard_alert "table ${_copy_missing} is absent, ${_set} left as it is until it returns" "unrepaired" "absent_table"
						;;
				esac
				continue
			fi
			for _wkey in "${!_listings[@]}"; do
				[ "${_wkey#*|}" = "$_set" ] || continue
				_copies+=("${_wkey%%|*}")
			done
			# Union of healthy entries across every readable copy, so a
			# per-table cache drift cannot leave a return without an accept.
			for _wkey in "${!_listings[@]}"; do
				[ "${_wkey#*|}" = "$_set" ] || continue
				while IFS= read -r _hit; do
					[ -n "$_hit" ] || continue
					[ -n "${_offending["${_set}|${_hit}"]:-}" ] && continue
					_keep["$_hit"]=1
				done < <(printf '%s\n' "${_listings[$_wkey]}" | _cn_domain_elements "$_family")
			done

			_healthy=("${!_keep[@]}")
			if [ "${#_healthy[@]}" -eq 0 ]; then
				_emptied=1
				_emptied_sets+=("$_set")
			else
				_rebuilt+=("$_set")
			fi
			local _copy
			for _copy in "${_copies[@]}"; do
				_cmds+=("flush set inet ${_copy} ${_set}")
				for _hit in "${_healthy[@]}"; do
					[ -n "$_hit" ] || continue
					_cmds+=("add element inet ${_copy} ${_set} { ${_hit} timeout 1h }")
				done
			done
		done
	done

	if [ "${#_cmds[@]}" -eq 0 ]; then
		return 0
	fi

	local _out_nft _rc_nft
	# The batch is built in full before nft reads it: printf writes every line
	# into the pipe before nft's stdin closes in the normal case, and nft
	# applies the file as one transaction.
	_out_nft=$(printf '%s\n' "${_cmds[@]}" | _cn_domain_nft -f - 2>&1)
	_rc_nft=$?
	if [ "$_rc_nft" -ne 0 ]; then
		_out_nft=$(printf '%s' "$_out_nft" | tr '\n' ' ')
		_cn_domain_guard_log_once "rebuild-fail" "ERROR: removal failed rc=${_rc_nft}: ${_out_nft}"
		if [ "$_rc_nft" -eq 124 ]; then
			_cn_domain_guard_alert "the cache rebuild timed out and its result is unverified" "unrepaired" "rebuild_timeout"
		else
			_cn_domain_guard_alert "could not remove the wide DNS entry, cache left as it was" "unrepaired" "rebuild"
		fi
		return 1
	fi
	_cn_domain_guard_log_once "repaired" "INFO: DNS cache rebuilt, offending ranges dropped"
	local _body="dropped a wide DNS answer range and rebuilt the cache"
	if [ "$_emptied" -eq 1 ]; then
		if [ "${#_rebuilt[@]}" -eq 0 ]; then
			_body="dropped the only answers cached in $(printf '%s, ' "${_emptied_sets[@]}" | sed 's/, $//'), which held nothing but a wide range"
		else
			_body="dropped a wide DNS answer range and rebuilt the cache; $(printf '%s, ' "${_emptied_sets[@]}" | sed 's/, $//') held nothing else and is now empty"
		fi
	fi
	[ -n "${_rebuilt[*]-}" ] && _body="${_body} ($(printf '%s, ' "${_rebuilt[@]}" | sed 's/, $//'))"
	_cn_domain_guard_alert "$_body" "repaired" "rebuilt"
	return 0
}

# _ensure_smartdns_loader_fix: the nightly SmartDNS package bundles a
# musl dynamic loader but ships with a broken symlink (ld-musl-x86_64.so.1
# missing from the bundled lib dir).  The wrapper script also needs to
# invoke the loader explicitly because the binary's PT_INTERP is a
# relative path that the kernel cannot resolve.  opkg reinstall overwrites
# both files, so verify and repair on every startup.
_ensure_smartdns_loader_fix() {
	[ -x /usr/local/lib/smartdns/smartdns ] || return 0
	local _lib_dir=/usr/local/lib/smartdns/lib
	local _wrapper=/usr/local/lib/smartdns/run-smartdns
	if [ ! -e "$_lib_dir/ld-linux.so" ] || \
		[ "$(readlink "$_lib_dir/ld-linux.so" 2>/dev/null)" != "/lib/ld-musl-x86_64.so.1" ]; then
		mkdir -p "$_lib_dir" 2>/dev/null
		if ln -sf /lib/ld-musl-x86_64.so.1 "$_lib_dir/ld-linux.so" 2>/dev/null; then
			log "SmartDNS loader fix: repaired ld-linux.so symlink"
		else
			log "WARN: SmartDNS loader fix: failed to repair ld-linux.so"
		fi
	fi
	# shellcheck disable=SC2016  # literal ${SMARTDNS_BIN} match in wrapper file
	if grep -q 'exec "${SMARTDNS_BIN}" $@' "$_wrapper" 2>/dev/null; then
		# shellcheck disable=SC2016  # literal pattern/replacement in wrapper file
		if sed -i 's|SMARTDNS_WORKDIR="$CWD" exec "${SMARTDNS_BIN}" $@|SMARTDNS_WORKDIR="$CWD" exec "${INTERPRETER}" "${SMARTDNS_BIN}" $@|' "$_wrapper" 2>/dev/null; then
			log "SmartDNS loader fix: repaired wrapper exec line"
		else
			log "WARN: SmartDNS loader fix: failed to repair wrapper"
		fi
	fi
}

# Test the inherited proxy itself, not the CLI's separate TCP-ping path.
# Older installations without the diagnostic inbound keep the CLI check.
_inherited_proxy_responds() {
	local _listeners _url _http _ping
	_listeners=$(ss -ltn 2>/dev/null) || return 1
	if printf '%s\n' "$_listeners" | grep -qE '127\.0\.0\.1:10808([[:space:]]|$)'; then
		for _url in https://www.gstatic.com/generate_204 \
			https://cp.cloudflare.com/generate_204; do
			if _http=$(curl -q --noproxy '' \
				--socks5-hostname 127.0.0.1:10808 \
				--connect-timeout 5 --max-time 8 \
				-s -o /dev/null -w '%{http_code}' "$_url"); then
				[ "$_http" = 204 ] && return 0
			fi
		done
		# A present but unusable proxy must not pass via a healthy CLI.
		return 1
	fi
	if _ping=$(timeout -k 2 8 surflare ping google.com -p 443 2>/dev/null); then
		printf '%s\n' "$_ping" | grep -q 'Loss:[[:space:]]*0\.0%'
		return $?
	fi
	return 1
}

# _cleanup_on_startup: called once at the top of the main loop.
# Preserve a working inherited proxy; remove unusable proxies and stale
# watchdog-managed state before a fresh connection cycle.
_cleanup_on_startup() {
	# /tmp writability gate: nft batch files, probe temp files, and
	# conntrack operations all depend on /tmp.  If /tmp is full or
	# read-only, every downstream operation silently fails.
	if ! touch /tmp/.surflare_probe 2>/dev/null; then
		log "CRITICAL: /tmp not writable -- killswitch/tproxy/health check will fail"
		log "Attempting to free /tmp by removing stale surflare files"
		rm -f /tmp/surflare_* /tmp/ks_swap_* /tmp/tproxy_* /tmp/ct_* /tmp/cn_ipv4.* /tmp/cn_ipv6.* /tmp/cn_v4_extra.* /tmp/ks_bypass_all.* 2>/dev/null
		if ! touch /tmp/.surflare_probe 2>/dev/null; then
			log "CRITICAL: /tmp still not writable after cleanup -- exiting"
			exit 1
		fi
	fi
	rm -f /tmp/.surflare_probe 2>/dev/null

	# Crash-safe marker cleanup: if SIGKILL/OOM killed the old watchdog
	# after init.d created the marker but before cleanup() ran, a stale
	# marker would cause a future stop to skip proxy teardown.
	rm -f "$RESTART_MARKER"

	# Dwell history is run-scoped: a ring surviving a service restart
	# carries pre-restart sessions into the storm gate and can suppress
	# rotation on a fresh session.  Fresh ring = fresh evidence.  The
	# glob also sweeps mktemp leftovers from a kill between trim and mv.
	rm -f "$DWELL_HISTORY" "${DWELL_HISTORY}".tmp.* 2>/dev/null

	# Zero-kill adopt decision: check whether a healthy proxy is running
	# BEFORE any kill site.  If all conditions pass, set the adopt flag
	# so downstream kill sites are skipped.
	local _adopt_proxy=0
	if _proc_alive surflare-proxy >/dev/null 2>&1 \
	   && ss -ltn 2>/dev/null | grep -qE ':10800(\s|$)' \
	   && nft list table inet surflare >/dev/null 2>&1 \
	   && _inherited_proxy_responds; then
		_adopt_proxy=1
	fi

	# Kill inherited proxy only when NOT adopting.
	if _proc_alive surflare-proxy >/dev/null 2>&1 && [ "$_adopt_proxy" -eq 0 ]; then
		log "Startup: killing inherited surflare-proxy"
		killall surflare-proxy 2>/dev/null
		_stop_proxy_log_monitor
		sleep 2
	fi
	# Kill orphan watchdog from previous instance.
	# The PID file always points to the main watchdog process (not
	# bash subshells from pipelines).  Kill it by PID, not pgrep.
	if [ -f "$PIDFILE" ]; then
		local _old_pid
		_old_pid=$(cat "$PIDFILE" 2>/dev/null)
		if [ -n "$_old_pid" ] && [ "$_old_pid" != "$$" ] && 		   kill -0 "$_old_pid" 2>/dev/null; then
			# Verify it's actually a watchdog, not a recycled PID
			if grep -q "surflare_watchdog" "/proc/$_old_pid/cmdline" 2>/dev/null; then
				log "Startup: killing orphan watchdog PID $_old_pid"
				kill -TERM "$_old_pid" 2>/dev/null
			fi
			sleep 1
			kill -0 "$_old_pid" 2>/dev/null && kill -9 "$_old_pid" 2>/dev/null
		fi
	# Kill any OTHER orphan watchdogs (PPid=1).
	# procd reparents exiting services to init, so orphaned watchdog
	# mains have PPid=1. We do NOT filter on stdin: procd starts services
	# with stdin=/dev/null (not a pipe), so a stdin=pipe filter misses
	# every real orphan and lets duplicates accumulate during respawn
	# storms. Legitimate children of this process have PPid=$$, never 1,
	# so the PPid=1 check alone is enough to avoid hitting connect_vpn
	# subshells or other children of $$.
	local _opid
	for _opid in $(pgrep -f surflare_watchdog.sh 2>/dev/null); do
		[ "$_opid" = "$$" ] && continue
		local _oppid
		_oppid=$(awk '/^PPid/{print $2}' /proc/"$_opid"/status 2>/dev/null)
		[ "$_oppid" != "1" ] && continue
		log "Startup: killing orphan watchdog PID $_opid"
		kill -9 "$_opid" 2>/dev/null
	done
	fi
	# Port-based cleanup: ensure 10800 is free (skip when adopting)
	if [ "$_adopt_proxy" -eq 0 ] && ss -ltn 2>/dev/null | grep -qE ':10800(\s|$)'; then
		if command -v fuser >/dev/null 2>&1; then
			fuser -k -9 10800/tcp 2>/dev/null || true
		else
			# ss fallback when fuser unavailable
			local _pid
			_pid=$(ss -lptn 2>/dev/null | grep ':10800' | sed -n 's/.*pid=\([0-9]*\).*/\1/p' | head -1)
			[ -n "$_pid" ] && kill -9 "$_pid" 2>/dev/null || true
		fi
		sleep 1
	fi

	# --- Crash-safe recovery: clean up stale state from a previous crash ---
	# A hard crash (SIGKILL, OOM) leaves stale PID/lock files, zombie
	# processes, and tombstoned tproxy rules.  Normal startup cannot
	# proceed until these are cleaned.

	# 1. Stale PID file: if the recorded PID is dead, remove it.
	if [ -f "$PIDFILE" ]; then
		local _old_pid
		_old_pid=$(cat "$PIDFILE" 2>/dev/null)
		if [ -n "$_old_pid" ] && ! kill -0 "$_old_pid" 2>/dev/null; then
			rm -f "$PIDFILE"
			log "Crash recovery: cleaned stale PID file (was PID ${_old_pid})"
		fi
	fi

	# The lock file is never removed: unlinking it lets the next process lock a
	# different inode while a survivor still holds the old one.

	# 3. Zombie surflare processes: a hard crash during reconnect leaves
	#    defunct [surflare] processes that procd does not reap.  Their
	#    parent is sexpect (the PTY tool used by refresh_auth), which
	#    survives the watchdog crash in sleeping state.  Kill surflare
	#    first (parent sexpect reaps dying children normally), then
	#    sexpect.  Previous order (kill sexpect first -> reparent to
	#    init) caused zombies to accumulate because BusyBox init does
	#    not reliably reap orphaned processes.
	killall surflare 2>/dev/null || true
	sleep 0.5
	killall -9 surflare 2>/dev/null || true
	sleep 0.5
	killall sexpect 2>/dev/null || true
	# Wait for zombie reaping; BusyBox init is slow to reap orphans.
	# The surflare CLI hangs when API endpoints are unreachable
	# (no internal connect timeout); each hung login leaves one
	# zombie when the watchdog restarts.  Without this wait loop,
	# zombies accumulate across restart cycles (12+ observed).
	local _zombie_count _w
	_w=0
	while [ "$_w" -lt 5 ]; do
		_zombie_count=$(find /proc -maxdepth 2 -name comm -path '/proc/[0-9]*/comm' 2>/dev/null | while read -r _f; do
			[ "$(cat "$_f" 2>/dev/null)" = "surflare" ] && echo x
		done | wc -l)
		[ "$_zombie_count" -eq 0 ] && break
		sleep 1
		_w=$((_w + 1))
	done
	if [ "$_zombie_count" -gt 0 ]; then
		log "Crash recovery: ${_zombie_count} surflare zombie(s) survived cleanup (kernel will reap)"
	else
		log "Crash recovery: zombie surflare processes cleaned"
	fi

	# 4. Tombstoned tproxy: the previous watchdog tombstoned the tproxy
	#    rules (replaced tproxy with REJECT) before crashing.  LAN TCP
	#    gets TCP reset instead of being proxied.  Don't restore live
	#    tproxy here: surflare-proxy is not running yet (:10800 has no
	#    listener -> ECONNREFUSED).  Just load cn_direct so CN traffic
	#    bypasses the REJECT rules via ISP direct routing during the
	#    startup window.  connect_vpn will restore live tproxy after
	#    surflare-proxy is ready.  SKIPPED when adopting -- adopt path
	#    handles restore (proxy is alive, table rebuild is safe).
	if [ "$_adopt_proxy" -eq 0 ] && \
	   nft list table inet sw_lan_tproxy >/dev/null 2>&1; then
		if ! nft list chain inet sw_lan_tproxy prerouting 2>/dev/null | \
		   grep -q 'tproxy.*10800'; then
			_load_tproxy_cn_direct force
			# _block_unreachable_doh not called here: inet surflare does
			# not exist yet (deleted in modular teardown, recreated by
			# surflare connect --daemon later).  DoH reject is inserted
			# after connect_vpn returns in the main loop.
			log "Crash recovery: cn_direct loaded, tproxy stays tombstoned (proxy not running)"
		fi
	fi

	# 5. Orphaned watchdog_trace table: survives a crash because no one
	#    deletes it.  Harmless but noisy; clean it up.
	nft delete table inet watchdog_trace 2>/dev/null || true

	# 6. Stale IPC files in /run/: survive a crash between write and read.
	#    Without cleanup, a stale signal file causes false reconnect on
	#    the next instance (parent reads old auth result as current).
	rm -f /run/surflare_auth_fail_signal 2>/dev/null || true
	rm -f /run/surflare_stale_warn 2>/dev/null || true
	rm -f /run/surflare_urltest_all_unhealthy 2>/dev/null || true

	# 6. Stale pcap and log artifacts: packet trace pcaps, diagnostic
	#    phys pcaps, tcpdump error files, and old proxy log rotations
	#    accumulate across restarts on tmpfs (/tmp) and persist on disk.
	#    Globbing rm (not find -mmin) because busybox -mmin is unreliable
	#    on tmpfs with NTP-stepped clocks.
	rm -f /tmp/surflare_phys_*.pcap 2>/dev/null || true
	rm -f /tmp/surflare_watchdog_*.pcap 2>/dev/null || true
	rm -f /tmp/surflare_watchdog_*.pcap.err 2>/dev/null || true
	# Clean pre-timestamp-rotation .old artifact (23MB observed)
	rm -f /var/log/surflare/surflare-proxy.log.old 2>/dev/null || true

	# Adopt completion: proxy is alive, healthy, and all zombie/orphan
	# cleanup is done.  Start log monitor and skip nft/fwmark teardown.
	if [ "$_adopt_proxy" -eq 1 ]; then
		local _proxy_pid
		_proxy_pid=$(_pids_by_comm surflare-proxy | head -1)
		log "Startup: adopting running proxy (PID=${_proxy_pid:-unknown})"
		_reconcile_rotation_with_live_session
		_start_proxy_log_monitor
		# Skip nft delete and ip rule del -- proxy needs them intact.
		# Killswitch is already armed from the previous instance;
		# refresh server_ips in case relay IPs changed between restarts.
		if nft list table inet killswitch >/dev/null 2>&1; then
			_killswitch_armed=1
			_update_killswitch_server_ips
		fi
		_ensure_dns_enforce
		_ensure_gmail_smtp_ks
		_ensure_surflare_control_ks
		# Unified tproxy restore guard (Problem A + Problem B):
		#   B: table exists but no live tproxy rules (tombstoned) -- restore
		#      so LAN traffic is not silently rejected while watchdog
		#      reports "healthy" (livelock).
		#   A: nft file changed since last restore (stale rules) -- restore
		#      so rate-limit and other rule updates take effect without
		#      killing the proxy (zero-kill invariant).
		# Stamp absent (first restart post-deploy) = treat as changed.
		# The inherited proxy passed the startup forwarding probe;
		# table rebuild via _restore_tproxy is safe (atomic nft -f).
		local _tproxy_needs_restore=0
		if nft list table inet sw_lan_tproxy >/dev/null 2>&1; then
			if ! nft list chain inet sw_lan_tproxy prerouting 2>/dev/null | \
			   grep -q 'tproxy.*10800'; then
				_tproxy_needs_restore=1
				log "Startup: tproxy tombstoned, will restore (proxy healthy)"
			elif command -v md5sum >/dev/null 2>&1; then
				local _cur_md5 _saved_md5
				_cur_md5=$(md5sum /etc/surflare-lan-tproxy.nft 2>/dev/null | awk '{print $1}')
				_saved_md5=$(cat "$TPROXY_NFT_STAMP" 2>/dev/null | awk '{print $1}')
				if [ -n "$_cur_md5" ] && [ "$_cur_md5" != "$_saved_md5" ]; then
					_tproxy_needs_restore=1
					log "Startup: nft file changed (md5 mismatch), will restore"
				fi
			fi
		fi
		if [ "$_tproxy_needs_restore" -eq 1 ]; then
			_restore_tproxy
			_update_bypass_devices
		fi
		return 0
	fi

	log "Startup cleanup: surflare-proxy not running, flushing stale watchdog state"
	_remove_surflare_table || return $?
	# Keep sw_lan_tproxy if it exists (tombstoned or live from a prior
	# instance): bypass_devices/auto_bypass sets persist, and the connect
	# flow will restore the tproxy rule via nft replace.
	# Old killswitch stays active until _install_killswitch() atomically
	# replaces it (destroy + create in one nft -f batch, no gap).
	# Always rebuild so rule changes from the updated script take effect.
	if nft list table inet killswitch >/dev/null 2>&1; then
		log "Existing killswitch active (will be rebuilt on connect)"
	fi
	# dns_enforce lives outside the killswitch table; ensure it exists.
	_ensure_dns_enforce
	# There can be more than one: the reconnect path drains a loop of them
	# below, so a single delete here leaves a stale rule steering marked
	# traffic into table 100 after the tunnel is gone.
	while ip rule del fwmark 0x1 lookup 100 2>/dev/null; do :; done
	while ip -6 rule del fwmark 0x1 lookup 100 2>/dev/null; do :; done
	# F13: respect an in-progress storm cool across a restart.  If the
	# persisted cool-until timestamp is in the future, sleep the
	# remaining window before re-entering the main loop.  This prevents
	# a watchdog crash mid-storm from resetting the cool state and
	# immediately re-triggering storm protection.
	local _cool_file="/run/surflare_watchdog.storm_cool_until"
	if [ -f "$_cool_file" ]; then
		local _cool_target _now _remaining
		_cool_target=$(cat "$_cool_file" 2>/dev/null)
		_now=$(date +%s)
		if [ -n "$_cool_target" ] && [ "$_cool_target" -gt "$_now" ] 2>/dev/null; then
			_remaining=$((_cool_target - _now))
			log "Storm cool in progress; sleeping ${_remaining}s before main loop"
			sleep "$_remaining" 9>&- 200>&- &
			storm_sleep_pid=$!; wait "$storm_sleep_pid" || true
			storm_sleep_pid=""
		fi
		rm -f "$_cool_file"
	fi
	# Rotate proxy log if > 10MB to prevent unbounded growth.
	# Timestamp suffix avoids overwriting the only backup on crash loops.
	if [ -f "$PROXY_LOG" ]; then
		local _log_size
		_log_size=$(stat -c %s "$PROXY_LOG" 2>/dev/null || echo 0)
		if [ "$_log_size" -gt 10485760 ]; then
			mv "$PROXY_LOG" "${PROXY_LOG}.$(date +%Y%m%d_%H%M%S)" 2>/dev/null || true
			log "Proxy log rotated (was $((_log_size / 1048576))MB)"
		fi
	fi
}

# Hot-add gmail_smtp sets + forward accept onto a live killswitch.
# Adopt / healthy ticks skip _install_killswitch when the table already
# exists; without this, SMTP that tproxy returned hits the old reject.
# Idempotent: skips if both v4 and v6 accept rules are already present.
_ensure_gmail_smtp_ks() {
	[ "$PLATFORM" = "router" ] || return 0
	nft list table inet killswitch >/dev/null 2>&1 || return 0
	local _ks_fwd _need_v4=1 _need_v6=1 _h _added=0
	_ks_fwd=$(nft list chain inet killswitch forward 2>/dev/null)
	echo "$_ks_fwd" | grep 'ip daddr @gmail_smtp tcp dport' >/dev/null && _need_v4=0
	echo "$_ks_fwd" | grep 'ip6 daddr @gmail_smtp6 tcp dport' >/dev/null && _need_v6=0
	[ "$_need_v4" -eq 0 ] && [ "$_need_v6" -eq 0 ] && return 0
	nft add set inet killswitch gmail_smtp \
		'{ type ipv4_addr; flags interval, timeout; timeout 1h; }' \
		2>/dev/null || true
	nft add set inet killswitch gmail_smtp6 \
		'{ type ipv6_addr; flags interval, timeout; timeout 1h; }' \
		2>/dev/null || true
	# Insert before the first reject so IPv6 SMTP is not eaten by
	# icmpv6 addr-unreachable (that rule sits above the IPv4 reject).
	# BusyBox awk has no (v6)?.  'icmp' is a prefix of 'icmpv6', so
	# this hits the first reject (v6 sits above v4 on the live chain).
	_h=$(nft -a list chain inet killswitch forward 2>/dev/null | \
		awk '/reject with icmp/ { print $NF; exit }')
	if [ "$_need_v4" -eq 1 ]; then
		if [ -n "$_h" ]; then
			nft insert rule inet killswitch forward handle "$_h" \
				iifname "br-lan" ip daddr @gmail_smtp tcp dport '{ 465, 587 }' accept \
				2>/dev/null && _added=1
		else
			nft add rule inet killswitch forward \
				iifname "br-lan" ip daddr @gmail_smtp tcp dport '{ 465, 587 }' accept \
				2>/dev/null && _added=1
		fi
	fi
	if [ "$_need_v6" -eq 1 ]; then
		if [ -n "$_h" ]; then
			nft insert rule inet killswitch forward handle "$_h" \
				iifname "br-lan" ip6 daddr @gmail_smtp6 tcp dport '{ 465, 587 }' accept \
				2>/dev/null && _added=1
		else
			nft add rule inet killswitch forward \
				iifname "br-lan" ip6 daddr @gmail_smtp6 tcp dport '{ 465, 587 }' accept \
				2>/dev/null && _added=1
		fi
	fi
	_ks_fwd=$(nft list chain inet killswitch forward 2>/dev/null)
	if echo "$_ks_fwd" | grep 'ip daddr @gmail_smtp tcp dport' >/dev/null && \
	   echo "$_ks_fwd" | grep 'ip6 daddr @gmail_smtp6 tcp dport' >/dev/null; then
		[ "$_added" -eq 1 ] && log "Kill switch: gmail_smtp 465/587 accept armed"
	else
		log "WARN: gmail_smtp hot-add incomplete (v4/v6 accept missing)"
	fi
}

# Hot-add surflare_control forward accept onto a live killswitch, mirroring
# _ensure_gmail_smtp_ks.  The tproxy prerouting template already returns
# control-plane traffic to the WAN; without this accept the killswitch
# forward chain would reject it (policy drop).  IPv4 only: the control
# plane is v4 (murk/www -> 154.26.183.46).
_ensure_surflare_control_ks() {
	[ "$PLATFORM" = "router" ] || return 0
	nft list table inet killswitch >/dev/null 2>&1 || return 0
	local _ks_fwd _need=1 _h _added=0
	_ks_fwd=$(nft list chain inet killswitch forward 2>/dev/null)
	echo "$_ks_fwd" | grep 'ip daddr @surflare_control accept' >/dev/null && _need=0
	[ "$_need" -eq 0 ] && return 0
	nft add set inet killswitch surflare_control \
		'{ type ipv4_addr; flags interval, timeout; timeout 1h; }' \
		2>/dev/null || true
	# Insert before the first reject so the accept is reachable.
	_h=$(nft -a list chain inet killswitch forward 2>/dev/null | \
		awk '/reject with icmp/ { print $NF; exit }')
	if [ -n "$_h" ]; then
		nft insert rule inet killswitch forward handle "$_h" \
			iifname "br-lan" ip daddr @surflare_control accept \
			2>/dev/null && _added=1
	else
		nft add rule inet killswitch forward \
			iifname "br-lan" ip daddr @surflare_control accept \
			2>/dev/null && _added=1
	fi
	_ks_fwd=$(nft list chain inet killswitch forward 2>/dev/null)
	if echo "$_ks_fwd" | grep 'ip daddr @surflare_control accept' >/dev/null; then
		[ "$_added" -eq 1 ] && log "Kill switch: surflare_control accept armed"
	else
		log "WARN: surflare_control hot-add incomplete"
	fi
}

# Ensure dns_enforce table exists.  Idempotent: skips if already present.
# Extracted from _install_killswitch so it runs even when the killswitch
# survives a restart (the reuse path skips _install_killswitch entirely).
_ensure_dns_enforce() {
	[ "$PLATFORM" = "router" ] || return 0
	nft list table ip dns_enforce >/dev/null 2>&1 && return 0
	# fib daddr type local covers all dnsmasq listen addresses without
	# hardcoding IPs.  Router-originated DNS is unaffected (no iifname
	# "br-lan" match on locally generated packets).  Silent reject only;
	# dns-bypass logging removed (it was DNS hygiene noise, not IP leak).
	if nft -f - <<'DNS_EOF'
table ip dns_enforce {
	set vpn_bypass { type ipv4_addr; }
	chain prerouting {
		type filter hook prerouting priority mangle - 20; policy accept;
		iifname "br-lan" meta l4proto { tcp, udp } th dport 53 ip saddr @vpn_bypass accept
		iifname "br-lan" meta l4proto { tcp, udp } th dport 53 fib daddr type local accept
		iifname "br-lan" meta l4proto { tcp, udp } th dport 53 reject with icmp port-unreachable
	}
}
DNS_EOF
	then
		log "DNS enforcement armed: LAN bypass DNS rejected"
	else
		log "WARN: DNS enforcement table load failed"
	fi
}

# Ensure the surflare-proxy wrapper has the jq config patch.  surflare
# auto-update can overwrite /usr/bin/surflare-proxy with a stock wrapper
# that lacks the catch-all VPN route and INJECT_DOMAINS patches.  This
# function detects the loss (grep for the jq marker) and restores from
# the canonical backup at /usr/local/sbin/surflare-proxy.canonical.
_ensure_wrapper() {
	[ "$PLATFORM" = "router" ] || return 0
	# Quick check: does the installed wrapper have the catch-all VPN patch?
	# INJECT_DOMAINS is the custom-patch marker (absent from stock surflare
	# wrappers, present in the canonical backup). mh_via_auto_to_ was the old
	# marker but was never present in the wrapper script, so the check always
	# failed and blocked every reconnect.
	if grep -q 'INJECT_DOMAINS' /usr/bin/surflare-proxy 2>/dev/null; then
		return 0
	fi
	log "WARN: wrapper missing jq patch (surflare auto-update?), restoring from canonical"
	if [ ! -f /usr/local/sbin/surflare-proxy.canonical ]; then
		log "ERROR: canonical wrapper not found at /usr/local/sbin/surflare-proxy.canonical"
		return 1
	fi
	# Verify the canonical backup carries the patch marker BEFORE copying.
	# A corrupted canonical would otherwise leave the wrapper immutable AND
	# broken after cp + chattr +i, trapping the proxy in a restore loop.
	if ! grep -q 'INJECT_DOMAINS' /usr/local/sbin/surflare-proxy.canonical 2>/dev/null; then
		log "ERROR: canonical backup missing jq patch (canonical corrupted?)"
		return 1
	fi
	chattr -i /usr/bin/surflare-proxy 2>/dev/null || true
	if ! cp /usr/local/sbin/surflare-proxy.canonical /usr/bin/surflare-proxy; then
		log "ERROR: cp from canonical failed"
		chattr +i /usr/bin/surflare-proxy 2>/dev/null || true
		return 1
	fi
	chmod +x /usr/bin/surflare-proxy
	chattr +i /usr/bin/surflare-proxy 2>/dev/null || true
	log "Wrapper restored from canonical backup"
}

# NOTE: _seal_killswitch_ff() removed (was called after server_ips populated).
# surflare-proxy uses SO_MARK=0xff for outbound relay connections permanently,
# not just during bootstrap.  Removing the 0xff accept rule caused ks-drop of
# new connections -> tunnel degradation.  0xff is now permanent (like 0x1) in
# the _install_killswitch() heredoc.

# Remove only the output chain from killswitch table, leaving forward chain
# and all sets intact.  Used by connect_vpn() to escape self-lock without
# destroying the forward chain's LAN protection.
_unarm_killswitch_output() {
	# Guard: table must exist
	nft list table inet killswitch >/dev/null 2>&1 || return 0
	# Guard: output chain must exist (handles double-call)
	nft list chain inet killswitch output >/dev/null 2>&1 || return 0

	nft_apply_locked "unarm killswitch output" nft -f - <<'NFT_UNARM'
destroy chain inet killswitch output
NFT_UNARM
	local _unarm_rc=$?
	[ "$_unarm_rc" -eq 0 ] || return "$_unarm_rc"

	# Flush stale conntrack entries that used the old output chain rules.
	# Scoped flush only (ct mark 0x100 = tproxy-marked flows, set by the
	# lan-tproxy rules).  NOTE: the old `-D -m mark 1` form was WRONG on
	# conntrack-tools 1.4.8 -- it parsed "mark" as the mark VALUE (0) and
	# deleted unrelated mark=0 flows while looking like a scoped success.
	# `-m 256` is decimal for the 0x100 ct mark.  No full-table -F
	# fallback: a scoped-flush failure leaves stale VPN flows (they die
	# with their endpoints), while -F would kill every CN-direct flow on
	# the LAN -- the exact collateral this redesign exists to prevent.
	if ! conntrack -D -m 256 >/dev/null 2>&1; then
		log "WARN: conntrack scoped flush failed; stale output-chain flows may persist"
	fi

	log "killswitch output chain removed, forward chain intact"
}

# Recreate only the output chain inside the existing killswitch table.
# Sets and forward chain already exist and are not touched.  Used by
# connect_vpn() after surflare connect succeeds/fails/times out.
# Falls back to full _install_killswitch() if the table or forward
# chain is missing (covers concurrent teardown or corruption).
# MAINTENANCE: output chain rules below must stay in sync with
# the output chain section inside _install_killswitch().
_reinstall_killswitch_output() {
	# Guard: if table or forward chain missing, do full install
	if ! nft list chain inet killswitch forward >/dev/null 2>&1; then
		_install_killswitch
		return
	fi

	# Destroy and recreate in one kernel transaction under the shared lock.
	local _ks_tmp="/tmp/ks_output_$$.nft"
	cat > "$_ks_tmp" << 'NFTEOF'
destroy chain inet killswitch output
add chain inet killswitch output { type filter hook output priority filter + 20 ; policy drop ; }
add rule inet killswitch output ct state invalid drop
add rule inet killswitch output oif "lo" accept
add rule inet killswitch output ip daddr @server_ips accept
add rule inet killswitch output ip6 daddr @server_ips6 accept
add rule inet killswitch output meta mark == 0x1 accept
add rule inet killswitch output meta mark == 0xff accept
add rule inet killswitch output ip daddr @bypass_ipv4 accept
add rule inet killswitch output ip6 daddr @bypass_ipv6 accept
add rule inet killswitch output ip daddr @lan_ranges accept
add rule inet killswitch output ip6 daddr @lan6_ranges accept
add rule inet killswitch output ip daddr 255.255.255.255 accept
add rule inet killswitch output ip daddr 224.0.0.0/4 accept
add rule inet killswitch output ip6 daddr ff00::/8 accept
add rule inet killswitch output udp sport 68 udp dport 67 accept
add rule inet killswitch output udp sport 546 udp dport 547 accept
add rule inet killswitch output meta skuid "root" udp dport 123 accept
add rule inet killswitch output meta l4proto udp reject with icmp port-unreachable
add rule inet killswitch output meta nfproto ipv6 reject with icmpv6 addr-unreachable
add rule inet killswitch output tcp flags syn / fin,syn,rst,ack limit rate 5/second burst 10 packets log prefix "ks-drop: "
add rule inet killswitch output counter drop
NFTEOF

	# Adjust NTP skuid: chrony on systemd distros, root on OpenWrt
	local _ntp_user
	_ntp_user=$(id -u chrony >/dev/null 2>&1 && echo chrony || echo root)
	sed -i "s/meta skuid \"root\"/meta skuid \"$_ntp_user\"/" "$_ks_tmp"

	local _ks_rc=0
	nft_apply_locked "killswitch output" nft -f "$_ks_tmp" || _ks_rc=$?
	if [ "$_ks_rc" -eq 75 ]; then
		rm -f "$_ks_tmp"
		return 75
	fi
	if [ "$_ks_rc" -ne 0 ]; then
		log "ERROR: output chain reinstall failed, falling back to full install"
		rm -f "$_ks_tmp"
		_install_killswitch
		return
	fi

	# Verify output chain exists after load
	if ! nft list chain inet killswitch output >/dev/null 2>&1; then
		log "ERROR: output chain missing after nft -f, falling back to full install"
		rm -f "$_ks_tmp"
		_install_killswitch
		return
	fi

	rm -f "$_ks_tmp"

	# Remove boot-time lockdown if still present
	if nft list table inet surflare_boot_lock >/dev/null 2>&1; then
		if nft destroy table inet surflare_boot_lock 2>/dev/null; then
			log "Boot lock removed: killswitch output reinstalled"
		else
			log "WARN: boot lock still present after destroy attempt"
		fi
	fi
}

# The flag records that the install last succeeded, not that the rules are
# still there.  A manual `nft flush ruleset`, a partially applied fw4 reload or
# another writer removing the table leaves the chain gone while the flag still
# says armed -- and every repair site is gated on the flag, so the LAN stays
# outside the tunnel until the next reconnect.  Ask the ruleset instead, and
# only pay for the install when the cheap answer is "gone".
# This reads a ~175 KB dump, so no reader over that dump may quit before EOF: an
# early exit leaves the writer mid-write on a closed pipe, and bash reports it
# whenever SIGPIPE reaches us ignored (see the PIPE trap in the main preamble).
_killswitch_needs_install() {
	[ "$_killswitch_armed" -eq 0 ] && return 0
	local _tables _table _self
	_self=$(readlink -f "$0" 2>/dev/null || echo "$0")
	# Presence first: a missing table and an nft that cannot answer both return
	# non-zero from every query, and only one of them means "install it".  The
	# table list is the cheap question that separates them.
	if ! _tables=$(nft list tables 2>/dev/null); then
		log "WARN: could not read the nftables table list; leaving the flag alone"
		return 1
	fi
	if ! printf '%s\n' "$_tables" | grep -x 'table inet killswitch' >/dev/null; then
		_killswitch_armed=0
		return 0
	fi
	# Then contents.  A chain that exists with no rules looks present to
	# anything that only checks for its header, and an empty forward chain
	# blocks nothing, so both chains have to carry the reject that blocks.
	if ! _table=$(nft list table inet killswitch 2>/dev/null); then
		log "WARN: could not read the killswitch table; leaving the flag alone"
		return 1
	fi
	if ! printf '%s\n' "$_table" | awk '
		/^[[:space:]]*chain (forward|output)[[:space:]]*\{/ { c = $2; next }
		c != "" && /^[[:space:]]*\}[[:space:]]*$/ { c = ""; next }
		c != "" && /reject/ { seen[c] = 1 }
		END { exit !(seen["forward"] && seen["output"]) }
	'; then
		_killswitch_armed=0
		return 0
	fi
	# Static sets, and their contents.  Presence alone is not enough: a set that
	# still holds the addresses an older version exempted looks healthy while
	# letting through more than this version means to.  The expected elements
	# are read from this script's own killswitch template, so the check and the
	# install cannot drift apart.
	local _set _live _want
	for _set in derp_asia ts_control; do
		printf '%s\n' "$_table" | grep "^[[:space:]]*set ${_set}[[:space:]]*{" >/dev/null ||
			{ _killswitch_armed=0; return 0; }
		# Fixed window, not a brace match: a literal closing brace here would
		# end this function's own compound command.
		# No exit in this awk: the matching line sits ~90% into the dump, so
		# quitting there leaves printf still writing into a closed pipe.
		_live=$(printf '%s\n' "$_table" |
			awk -v n="set ${_set} " 'index($0, n) { f = 1 } f && !done && index($0, "elements") { print; done = 1 }' |
			grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]+)?' | sort -u)
		# File input, not a pipe: an early exit here breaks nothing.
		_want=$(awk -v n="set ${_set} " 'index($0, n) { f = 1 } f && index($0, "elements") { print; exit }' "$_self" |
			grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}(/[0-9]+)?' | sort -u)
		[ "$_live" = "$_want" ] || { _killswitch_armed=0; return 0; }
	done
	return 1
}

_install_killswitch() {
	local _ks_tmp="/tmp/ks_install_$$.nft"
	# Atomic table replacement: destroy + create in a single nft -f transaction.
	# nft processes the batch file as one netlink message, so the kernel swaps
	# the old table for the new one with no gap where traffic is unprotected.
	cat > "$_ks_tmp" << 'NFTEOF'
destroy table inet killswitch
table inet killswitch {
	set server_ips  { type ipv4_addr; }
	set server_ips6 { type ipv6_addr; }
	set bypass_ipv4 { type ipv4_addr; flags interval; }
	set bypass_ipv6 { type ipv6_addr; flags interval; }
	# bypass_src/bypass_src6: LAN device source IPs that skip tproxy.
	# Their non-CN traffic is forwarded directly; no log noise needed.
	set bypass_src  { type ipv4_addr; }
	set bypass_src6 { type ipv6_addr; }
	# derp_asia: the only relay z66 (.12) and W1 (.10) can commit to --
	# our own DERP (region 900, 101.132.101.215).  The tailnet policy sets
	# omitDefaultRegions, so no Tailscale region is ever selected.  Paired
	# with the same-named set in sw_lan_tproxy (surflare-lan-tproxy.nft);
	# this copy is the one that decides while the proxy is down.
	# User-adjudicated 2026-09-01 (project memory 56, branch A).
	set derp_asia {
		type ipv4_addr
		elements = { 101.132.101.215 }
	}
	# Tailscale control plane (controlplane/api/login.tailscale.com).
	# tailscaled holds a long-lived connection here; rejecting it costs
	# the netmap, which is what took z66 and W1 off the tailnet with the
	# proxy down on 2026-10-28.
	set ts_control {
		type ipv4_addr
		flags interval
		elements = { 192.200.0.0/24 }
	}
	# Gmail SMTP submission IPs (smtp.gmail.com / smtp.googlemail.com).
	# Paired with sw_lan_tproxy gmail_smtp; only tcp/465 and tcp/587
	# are accepted below.  SmartDNS fills the set; timeout 1h.
	set gmail_smtp  { type ipv4_addr; flags interval, timeout; timeout 1h; }
	set gmail_smtp6 { type ipv6_addr; flags interval, timeout; timeout 1h; }
	# Surflare control plane (www/murk.surflare.com).  SmartDNS fills
	# the set; paired with sw_lan_tproxy surflare_control.  Declared here
	# so a fresh killswitch (crash path, reconnect path) accepts the
	# control plane from the first packet instead of waiting for the next
	# _ensure_surflare_control_ks healthy tick.
	set surflare_control { type ipv4_addr; flags interval, timeout; timeout 1h; }
	# CN domain nftset: SmartDNS adds resolved IPs when a CN domain
	# resolves to a non-CN CDN IP (Cloudflare/Akamai/etc).  Allows
	# LAN devices to reach CN content on foreign CDN directly without
	# routing through the VPN proxy.  Entries expire after 1h;
	# SmartDNS re-adds on next DNS query.
	set cn_domain_ips  { type ipv4_addr; flags interval, timeout; timeout 1h; }
	set cn6_domain_ips { type ipv6_addr; flags interval, timeout; timeout 1h; }
	set lan_ranges {
		type ipv4_addr
		flags interval
		elements = {
			10.0.0.0/8, 100.64.0.0/10, 169.254.0.0/16,
			172.16.0.0/12, 192.168.0.0/16
		}
	}
	set lan6_ranges {
		type ipv6_addr
		flags interval
		elements = { ::1/128, fe80::/10, fc00::/7 }
	}
	chain output {
		type filter hook output priority filter + 20; policy drop;
		ct state invalid drop
		oif "lo" accept
		ip daddr @server_ips accept
		ip6 daddr @server_ips6 accept
		meta mark == 0x1 accept
		meta mark == 0xff accept
		ip daddr @bypass_ipv4 accept
		ip6 daddr @bypass_ipv6 accept
		ip daddr @lan_ranges accept
		ip6 daddr @lan6_ranges accept
		ip daddr 255.255.255.255 accept
		ip daddr 224.0.0.0/4 accept
		ip6 daddr ff00::/8 accept
		udp sport 68 udp dport 67 accept
		udp sport 546 udp dport 547 accept
		meta skuid chrony udp dport 123 accept
		# REJECT non-whitelisted UDP (QUIC clients fall back to TCP <1ms)
		meta l4proto udp reject with icmp port-unreachable
		# REJECT non-whitelisted IPv6 (Happy Eyeballs falls back to IPv4 <250ms)
		meta nfproto ipv6 reject with icmpv6 addr-unreachable
		# Only log new outbound connection attempts (SYN).  RST, ACK, FIN
		# reaching here are kernel auto-responses to inbound probes or
		# orphaned post-reconnect cleanup -- not bypass attempts.
		tcp flags syn / fin,syn,rst,ack limit rate 5/second burst 10 packets log prefix "ks-drop: "
		counter drop
	}

	# chain forward: block non-CN IPv6 from LAN devices.
	# surflare is IPv4-only tproxy; without this chain, LAN devices with IPv6
	# (e.g. systemd-resolved bypassing dnsmasq force-AAAA-SOA) reach non-CN
	# IPv6 destinations via CN ISP IPv6, bypassing the VPN entirely.
	# Reject unmatched LAN-originated traffic.  During normal operation,
	# non-CN TCP from LAN goes through sw_lan_tproxy and never reaches this
	# chain.  This reject is the safety net for the tproxy-down window
	# (reconnect, restart, crash): without it, non-CN LAN TCP falls through
	# to the accept policy and is forwarded directly, leaking the real IP.
	# bypass_devices traffic (Thunder CN bypass) is accepted above.
	chain forward {
		type filter hook forward priority filter - 10; policy accept;
		ct state established,related accept
		ct state invalid drop
		iifname "br-lan" oifname "br-lan" accept
		# Modem management: LAN devices (e.g. mesh APs) reach the modem
		# via eth0 (physical WAN port).  This traffic never traverses the
		# VPN tunnel; accept before the reject rules below.
		iifname "br-lan" oifname "eth0" ip daddr 192.168.1.0/24 accept
		iifname "br-lan" ip daddr @server_ips accept
		# server_ips6 always empty: surflare is IPv4-only; _update_server_endpoint
		# only extracts IPv4 addrs.  Kept as no-op for future IPv6 VPN support.
		iifname "br-lan" ip6 daddr @server_ips6 accept
		iifname "br-lan" ip daddr @bypass_ipv4 accept
		iifname "br-lan" ip6 daddr @bypass_ipv6 accept
		iifname "br-lan" ip daddr @cn_domain_ips accept
		iifname "br-lan" ip6 daddr @cn6_domain_ips accept
		iifname "br-lan" ip saddr @bypass_src accept
		iifname "br-lan" ip6 saddr @bypass_src6 accept
		# Tailscale underlay, outbound-only (memory 56 branch A, adjudicated
		# 2026-09-01): DERP (relay TCP/443, STUN UDP/3478) and the control plane
		# for z66 and W1 -- both reach the tailnet through the Aliyun relay, and
		# both must stay reachable when the proxy dies.  No listener is exposed;
		# return traffic matches established,related.
		# There is deliberately no bare "udp dport 41641" accept.  It would be
		# destination-unrestricted, and neither host uses that port: both speak
		# to the relay on 3478, which @derp_asia already covers.
		iifname "br-lan" ip saddr { 192.168.100.10, 192.168.100.12 } ip daddr @derp_asia accept
		iifname "br-lan" ip saddr { 192.168.100.10, 192.168.100.12 } ip daddr @ts_control accept
		# Gmail SMTP submission (465/587 only).  tproxy returns this
		# traffic to the WAN; without this accept, killswitch forward
		# would reject it.  Do not widen to 22/25.
		iifname "br-lan" ip daddr @gmail_smtp tcp dport { 465, 587 } accept
		iifname "br-lan" ip6 daddr @gmail_smtp6 tcp dport { 465, 587 } accept
		# Surflare control plane: whole-host (no port limit) so the web
		# panel stays reachable during a tunnel outage; tproxy prerouting
		# returns this traffic to the WAN.
		iifname "br-lan" ip daddr @surflare_control accept
		# Private destinations from LAN (carrier IPs, app-internal VPNs)
		# are not external leaks; accept like the output chain does.
		iifname "br-lan" ip daddr @lan_ranges accept
		iifname "br-lan" ip6 daddr @lan6_ranges accept
		# NTP: basic utility, no privacy data, devices need accurate time
		# for TLS certificate validation.
		iifname "br-lan" udp dport 123 accept
		# Only log TCP.  Non-CN UDP is correctly blocked here (tproxy
		# is TCP-only); logging it flooded dmesg (1994049).  ICMP echo
		# from LAN (Tailscale DERP probes on z66 and W1) is likewise correctly
		# rejected -- tproxy cannot carry ICMP -- but logging it at 5/s
		# filled the ring buffer the same way.  TCP here still means
		# tproxy miss.
		iifname "br-lan" meta l4proto tcp limit rate 5/second burst 10 packets log prefix "ks-fwd-mon: "
		iifname "br-lan" meta nfproto ipv6 reject with icmpv6 addr-unreachable
		iifname "br-lan" reject with icmp host-unreachable
	}
}
NFTEOF
	# Adjust NTP skuid: chrony on systemd distros, root on OpenWrt (ntpd runs as root)
	local _ntp_user
	_ntp_user=$(id -u chrony >/dev/null 2>&1 && echo chrony || echo root)
	sed -i "s/skuid chrony/skuid $_ntp_user/" "$_ks_tmp"

	# The error text is captured inside the locked call: re-running the load to
	# see it again would write the same table outside the lock, which is the one
	# thing this lock exists to prevent.
	local _ks_err _ks_rc=0
	_ks_err=$(nft_apply_locked "killswitch install" nft -f "$_ks_tmp" 2>&1) || _ks_rc=$?
	if [ "$_ks_rc" -eq 0 ]; then
		# Success is reported only after the read-back below proves the table
		# is really in the kernel.
		:
	elif [ "$_ks_rc" -eq 75 ]; then
		# Another writer owns the tables; the flag stays 0 so the next tick
		# installs again.
		log "Kill switch install skipped this tick (nft lock busy)"
		rm -f "$_ks_tmp"
		return 1
	else
		log "ERROR: kill switch install failed: ${_ks_err:-no output}"
		rm -f "$_ks_tmp"
		return 1
	fi

	# Pre-populate bypass_src to close the startup race window.
	# Without this, bypass device traffic is rejected during the brief
	# gap between killswitch install and _update_bypass_devices call.
	if [ -n "$BYPASS_LAN_DEVICES" ]; then
		nft add element inet killswitch bypass_src "{ $BYPASS_LAN_DEVICES }" 2>/dev/null || true
	fi

	# Flush stale conntrack entries that predate the new killswitch rules.
	# Done AFTER the atomic nft -f load so the new rules are already
	# governing new connections while old entries are being flushed.
	# Scoped flush only (-D -m N) to kill just tproxy-marked flows,
	# leaving unrelated connections (LAN, monitoring) untouched.
	# stdout MUST be captured (not inherited): conntrack -D prints
	# every deleted entry to stdout, which procd would forward to syslog,
	# flooding the log with thousands of conntrack lines on a busy router.
	# `-m 256` = decimal 0x100 (ct mark set by the lan-tproxy rules); the
	# old `-m mark 1` spelling parsed "mark" as the value and mis-deleted.
	# No unscoped -F fallback: see _scoped_conntrack_flush for why a
	# full-table flush is worse than leftover stale flows.
	if ! conntrack -D -m 256 >/dev/null 2>&1; then
		log "WARN: conntrack scoped flush failed; pre-existing connections may persist"
	fi
	# Post-install verification: a silent nft -f failure would leave the
	# watchdog believing killswitch is up while the kernel has no such
	# table.  List the table back; if missing, treat as install failure.
	if ! nft list table inet killswitch >/dev/null 2>&1; then
		log "ERROR: kill switch post-install verification failed; table missing"
		rm -f "$_ks_tmp"
		return 1
	fi
	log "Kill switch installed (inet killswitch, policy drop, ntp-user=$_ntp_user)"
	rm -f "$_ks_tmp"

	# Remove boot-time lockdown now that killswitch is armed.
	# surflare-bootlock (S18) blocks LAN overseas traffic during the boot
	# window before this watchdog starts; no longer needed once the real
	# killswitch is in place.
	if nft list table inet surflare_boot_lock >/dev/null 2>&1; then
		if nft destroy table inet surflare_boot_lock 2>/dev/null; then
			log "Boot lock removed: killswitch now armed"
		else
			log "WARN: boot lock still present after destroy attempt"
		fi
	fi

	# Enforce LAN DNS through the router's dnsmasq/SmartDNS.
	# Reject any br-lan DNS (port 53) not destined for the router itself.
	_ensure_dns_enforce

	# F8: repopulate server_ips from disk if available.  A watchdog restart
	# (e.g. crash + procd respawn) loses the in-memory _diag_server_ips set,
	# so the killswitch would be installed with an empty server_ips and
	# drop ALL VPN server traffic until the next diagnostic run.  Reading
	# from /etc/surflare/server_ips (last persisted by
	# _update_killswitch_server_ips) bridges that gap.
	# FIX #5: previously `tr -d '[:space:]'` stripped all whitespace, concatenating
	# multi-IP payloads (e.g. "72.244.37.221 8.8.8.8" became "72.244.37.2218.8.8.8"
	# which nft cannot parse as a set element). Collapse runs of whitespace to a
	# single space, then convert to comma for nft.
	local _persist_v4="/etc/surflare/server_ips"
	if [ -z "$_diag_server_ips" ] && [ -f "$_persist_v4" ]; then
		_diag_server_ips=$(tr -s '[:space:]' ' ' < "$_persist_v4" 2>/dev/null | sed 's/^ //; s/ $//')
		if [ -n "$_diag_server_ips" ]; then
			local _persist_csv
			_persist_csv=$(echo "$_diag_server_ips" | tr ' ' ',')
			if nft add element inet killswitch server_ips "{ ${_persist_csv} }" 2>/dev/null; then
				log "Kill switch: server_ips restored from disk (${_diag_server_ips})"
			else
				log "WARN: failed to repopulate server_ips from $_persist_v4"
			fi
		fi
	fi

	local cn_v4_file="/etc/surflare/cn_ipv4.txt"
	local cn_v6_file="/etc/surflare/cn_ipv6.txt"
	# 3.4: on first boot before route_updater ran, cn_ipv6.txt does not exist.
	# Without a fallback, bypass_ipv6 stays empty and chain forward drops ALL
	# LAN IPv6 (including CN destinations) until the nightly cron runs.
	# Fall back to the bundled baseline installed by install.sh.
	# install.sh copies routes/ to /usr/local/share/surflare/routes/.
	local _bundled_cn_v6="/usr/local/share/surflare/routes/cn_ipv6.txt"
	[ -f "$cn_v6_file" ] || { [ -f "$_bundled_cn_v6" ] && cn_v6_file="$_bundled_cn_v6"; }
	if [ -f "$cn_v4_file" ]; then
		local bypass_v4
		bypass_v4=$(_filter_prefixes "$cn_v4_file" 4)
		if [ -n "$bypass_v4" ]; then
			nft add element inet killswitch bypass_ipv4 "{ $bypass_v4 }" 2>/dev/null || \
				log "WARN: failed to load bypass_ipv4"
		fi
	fi
	if [ -f "$cn_v6_file" ]; then
		local bypass_v6
		bypass_v6=$(_filter_prefixes "$cn_v6_file" 6)
		if [ -n "$bypass_v6" ]; then
			nft add element inet killswitch bypass_ipv6 "{ $bypass_v6 }" 2>/dev/null || \
				log "WARN: failed to load bypass_ipv6"
		fi
	fi
	local _ks_extra="/etc/surflare/cn_ipv4_extra.txt"
	if [ -f "$_ks_extra" ]; then
		local extra_v4
		extra_v4=$(_filter_prefixes "$_ks_extra" 4)
		if [ -n "$extra_v4" ]; then
			nft add element inet killswitch bypass_ipv4 "{ $extra_v4 }" 2>/dev/null || \
				log "WARN: failed to load cloud CDN extra bypass_ipv4"
		fi
	fi
}

_update_killswitch_server_ips() {
	# Phase 2B: 3-level fallback -- socket IPs -> disk backup -> keep existing
	if [ -z "$_diag_server_ips" ]; then
		# Level 2: try disk backup when socket extraction failed
		if [ -f /etc/surflare/server_ips ]; then
			_diag_server_ips=$(tr '\n' ' ' < /etc/surflare/server_ips 2>/dev/null)
			[ -n "$_diag_server_ips" ] && \
				log "server_ips: socket empty, using disk backup"
		fi
		# Level 2.5: try persist file (saved before storm cooldown flush)
		if [ -z "$_diag_server_ips" ] && [ -f /run/surflare_watchdog.server_ips_v4 ]; then
			_diag_server_ips=$(tr -s '[:space:]' ' ' \
				< /run/surflare_watchdog.server_ips_v4 2>/dev/null \
				| sed 's/^ //; s/ $//')
			[ -n "$_diag_server_ips" ] && \
				log "server_ips: socket+disk empty, using persist file"
		fi
		# Level 3: keep existing set unchanged
		[ -z "$_diag_server_ips" ] && {
			log "CRITICAL: no server IPs from socket, disk, or persist; keeping existing set"
			return
		}
	fi
	nft list table inet killswitch >/dev/null 2>&1 || return
	local ip_csv
	ip_csv=$(echo "$_diag_server_ips" | tr ' ' ',')
	# F7: atomic swap of server_ips via single nft -f batch.
	# flush + add in one file = one netlink transaction = no empty window.
	# Validate in a scratch table first; if validation passes, swap
	# production in a single batch.  If the batch fails, fall back to
	# disk backup.
	local _ks_tmp="/tmp/ks_swap_$$.nft"
	cat > "$_ks_tmp" << NFTEOF
table inet killswitch_swap {
	set server_ips { type ipv4_addr; }
}
NFTEOF
	if nft -f "$_ks_tmp" 2>/dev/null \
		&& nft add element inet killswitch_swap server_ips "{ $ip_csv }" 2>/dev/null; then
		local _swap_tmp="/tmp/ks_swap_prod_$$.nft"
		cat > "$_swap_tmp" << SWAPEOF
flush set inet killswitch server_ips
add element inet killswitch server_ips { $ip_csv }
SWAPEOF
		if ! nft -f "$_swap_tmp" 2>/dev/null; then
			log "WARN: server_ips atomic swap failed; retrying"
			if ! nft -f "$_swap_tmp" 2>/dev/null; then
				local _disk_ips=""
				[ -f /etc/surflare/server_ips ] && \
					_disk_ips=$(tr -s ' \t\n' ',' < /etc/surflare/server_ips)
				if [ -n "$_disk_ips" ] && \
				   nft -f - 2>/dev/null << DISKEOF
flush set inet killswitch server_ips
add element inet killswitch server_ips { $_disk_ips }
DISKEOF
				then
					log "WARN: server_ips swap-in failed; restored from disk backup"
				else
					log "CRITICAL: server_ips swap-in failed, disk restore failed; killswitch server_ips is EMPTY"
				fi
			fi
		fi
		rm -f "$_swap_tmp"
		nft delete table inet killswitch_swap 2>/dev/null || true
	else
		log "WARN: killswitch server_ips scratch build failed; keeping previous set"
		nft delete table inet killswitch_swap 2>/dev/null || true
	fi
	rm -f "$_ks_tmp"
	# F8: persist the current node's server IPs to disk so a watchdog
	# restart (e.g. crash + procd respawn) can re-apply the killswitch
	# with the correct allow-list even before the next diagnostic run
	# refreshes _diag_server_ips.
	local _persist_v4="/etc/surflare/server_ips"
	if [ -n "$_diag_server_ips" ]; then
		echo "$_diag_server_ips" > "$_persist_v4" 2>/dev/null || \
			log "WARN: failed to persist server_ips to $_persist_v4"
	fi
	log "Kill switch: server_ips updated (${_diag_server_ips})"
}

# Unused: cleanup() uses modular teardown (flush server_ips, keep table),
# stop_service() uses _full_teardown (delete table).  Retained for manual
# emergency use: source this file and call _remove_killswitch.
_remove_killswitch() {
	nft delete table inet killswitch 2>/dev/null || true
}

# Replace the tproxy redirect rule with a reject so LAN TCP gets fast ICMP
# _scoped_conntrack_flush: kill only VPN-dependent conntrack entries.
# The old unconditional `conntrack -F` destroyed CN-direct and bypassed
# LAN flows too -- that was the "every reconnect breaks ark/deepseek
# and cloudflared" outage.  Classes covered:
#   1. loopback flows (proxy upstream connections, the documented
#      7440s-timeout table-saturation source)
#   2. ct-marked flows (0x100, set by the lan-tproxy tproxy rules --
#      identifies exactly the tproxied LAN flows)
#   3. flows to the VPN server endpoints
# Not deleted: LAN<->CN direct flows, bypassed devices, cloudflared's
# direct (bypassed) connections -- they never depended on the proxy.
# `conntrack -D` returning "0 flow entries deleted" is success; there
# is deliberately NO full-table fallback (an empty class is not an
# error, and stale unmarked entries expire on their own timers).
# Best effort by design: every delete is allowed to fail without aborting the
# reconnect. Callers must not report the outcome as verified.
_scoped_conntrack_flush() {
	local _ip
	conntrack -D -s 127.0.0.1 >/dev/null 2>&1 || true
	conntrack -D -d 127.0.0.1 >/dev/null 2>&1 || true
	conntrack -D -m 256 >/dev/null 2>&1 || true
	for _ip in $(nft list set inet killswitch server_ips 2>/dev/null \
		| grep -oE '([0-9]{1,3}\.){3}[0-9]{1,3}'); do
		conntrack -D -d "$_ip" >/dev/null 2>&1 || true
	done
}

# failure instead of black-holing into a dead proxy or leaking via direct
# forwarding.  Idempotent: safe to call when tproxy is already tombstoned
# or the table does not exist.  Leaves bypass_devices/auto_bypass sets and
# the DTLS detection rule intact so they survive across the tombstone window.
_tombstone_tproxy() {
	nft list table inet sw_lan_tproxy >/dev/null 2>&1 || return 0
	# Load CN IPs into cn_direct so domestic traffic bypasses tproxy
	# during the tombstone window (sing-box is dead; nft return is
	# the only CN path).  cn_direct is already populated in both
	# modes; this call is a reload in case destroy left it empty.
	# _restore_tproxy() destroy+reload empties the sets then calls
	# _load_tproxy_cn_direct again -- same contents, not "empty".
	_load_tproxy_cn_direct force
	# Replace each tproxy rule with a protocol-matched reject so only
	# the originally proxied protocols are blocked.  Without the qualifier
	# the first reject catches ALL br-lan traffic and over-blocks
	# non-TCP/non-QUIC flows (e.g. UDP game traffic to CN IPs).
	local _line _handle _replaced=0
	while IFS= read -r _line; do
		[ -z "$_line" ] && continue
		_handle=${_line##* }
		if echo "$_line" | grep -q 'meta l4proto tcp'; then
			nft replace rule inet sw_lan_tproxy prerouting handle "$_handle" \
				iifname "br-lan" meta l4proto tcp \
				reject with tcp reset 2>/dev/null && \
				_replaced=$((_replaced + 1))
		elif echo "$_line" | grep -q 'udp dport 443'; then
			nft replace rule inet sw_lan_tproxy prerouting handle "$_handle" \
				iifname "br-lan" udp dport 443 \
				reject 2>/dev/null && \
				_replaced=$((_replaced + 1))
		else
			nft replace rule inet sw_lan_tproxy prerouting handle "$_handle" \
				iifname "br-lan" reject \
				2>/dev/null && _replaced=$((_replaced + 1))
		fi
	done <<EOF
$(nft -a list chain inet sw_lan_tproxy prerouting 2>/dev/null | grep 'tproxy.*10800')
EOF
	[ "$_replaced" -gt 0 ] && log "Tombstone: ${_replaced} tproxy rule(s) replaced with REJECT"
	# No tproxy rule found means already tombstoned or manually removed;
	# keep the table (bypass sets, DTLS detection) intact either way.
}

# Restore tproxy from a tombstoned or missing state by reloading the
# deployed nft file.  This is simpler and more robust than per-handle
# replacement: tombstoned rules lose their original protocol/port
# qualifiers, so a fresh load from the authoritative file is the only
# way to guarantee correct rule content.
# Case (a): table exists (tombstoned or partial) -> destroy + reload.
# Case (b): table missing entirely (first boot) -> load.
# Case (c): table exists with live tproxy -> reload is idempotent
#           (destroy + recreate with same content).
# The manual Zoro switch lives in rules that _restore_tproxy cannot know
# about: a destroy+reload removes them, while /etc/zoro-exit.requested
# still says "on". A killswitch-only rebuild is a sneakier variant: the
# data rule survives but the DNS rules are wiped. Both are "mode loss".
# Zoro is the household's fixed primary now, so the watchdog puts the
# switch back itself; ensure reports rule repair and delegates a dead
# listener to the explicit on --repair path. A failed -- or impossible -- restore
# raises a page. Runs both after a rebuild and on the healthy tick.
_zoro_mode_loss_alert() {
	[ -s "$ZORO_STATE_FILE" ] || return 0
	[ "$(tr -d ' \r' < "$ZORO_STATE_FILE")" = on ] || return 0
	_zoro_bin="${ZORO_EXIT_BIN:-/usr/bin/zoro-exit}"
	_zoro_missing="data rule"
	if [ -x "$_zoro_bin" ]; then
		# The CLI owns table absence versus read failure. Do not bypass its
		# deferred verdict with presence-only checks in this consumer.
		_zoro_status_rc=0
		_zoro_status=$(timeout -k 1 "${ZORO_RESTORE_TIMEOUT:-25}" "$_zoro_bin" status \
			2>/dev/null 9>&- 200>&-) || _zoro_status_rc=$?
		case "$_zoro_status_rc" in
		0 | 1) : ;;
		4) _zoro_missing="table rebuild" ;;
		*) log "WARN: cannot read Zoro status; leaving it unknown"; return 0 ;;
		esac
		if [ "$_zoro_status_rc" -ne 4 ]; then
			_zoro_dns_state=$(printf '%s\n' "$_zoro_status" | sed -n 's/^dns=//p' | head -1)
			_zoro_order=$(printf '%s\n' "$_zoro_status" | sed -n 's/^order=//p' | head -1)
			_zoro_route=$(printf '%s\n' "$_zoro_status" | sed -n 's/^route=//p' | head -1)
			_zoro_listener=$(printf '%s\n' "$_zoro_status" | sed -n 's/^xray_listening=//p' | head -1)
			_zoro_mode=$(printf '%s\n' "$_zoro_status" | sed -n 's/^mode=//p' | head -1)
			case "$_zoro_dns_state:$_zoro_order:$_zoro_route:$_zoro_listener:$_zoro_mode" in
			ok:ok:ok:yes:on) _zoro_missing="" ;;
			*unknown* | *::* | :* | *:) log "WARN: incomplete Zoro status; leaving it unknown"; return 0 ;;
			*)
				[ "$_zoro_mode" = on ] || _zoro_missing="data rule"
				[ "$_zoro_dns_state" = ok ] || _zoro_missing="DNS rules"
				[ "$_zoro_order" != misplaced ] || _zoro_missing="data ordering"
				[ "$_zoro_route" = ok ] || _zoro_missing="policy route"
				[ "$_zoro_listener" = yes ] || _zoro_missing="xray listener"
				;;
			esac
		fi
	fi
	if [ -z "$_zoro_missing" ]; then
		rm -f "${ZORO_ALERT_STAMP_DIR:-/run/surflare}/zoro_busy.count" 2>/dev/null || true
		return 0
	fi
	if [ -x "$_zoro_bin" ]; then
		_zoro_rstamp="${ZORO_ALERT_STAMP_DIR:-/run/surflare}/zoro_mode_restore.stamp"
		_zoro_rage=86400
		mkdir -p "${ZORO_ALERT_STAMP_DIR:-/run/surflare}" 2>/dev/null || true
		_zoro_rnow=$(date +%s)
		[ -f "$_zoro_rstamp" ] \
			&& _zoro_rage=$((_zoro_rnow - $(stat -c %Y "$_zoro_rstamp" 2>/dev/null || echo 0)))
		# A backwards clock step leaves the stamp in the future; treat a
		# negative age as stale and restore now instead of stalling
		# restore and page for the whole skew (same rebase idiom as
		# _zoro_uplink_alert below).
		[ "$_zoro_rage" -lt 0 ] && _zoro_rage=86400
		if [ "$_zoro_rage" -lt 300 ]; then
			log "Zoro restore suppressed (${_zoro_rage}s < 300s)"
			return 0
		fi
		if ! date +%s > "$_zoro_rstamp" 2>/dev/null; then
			log "WARN: cannot write $_zoro_rstamp; skipping auto-restore this cycle"
		else
		# A manual off in this window wins: re-read before invoking.
		[ "$(tr -d ' \r' < "$ZORO_STATE_FILE" 2>/dev/null)" = on ] || {
			log "Zoro switch turned off while restoring; honoring it"
			return 0
		}
		log "WARN: Zoro switch incomplete (missing: $_zoro_missing); restoring via zoro-exit ensure"
		_zoro_rc=0
		# Bound the helper and close the daemon's singleton descriptors. ensure
		# rechecks intent under its own lock; service recovery is separate.
		# ensure repairs and reports; it reads the request file under its own lock
		# so a person's off still wins, and it never starts the service or probes
		# the uplink -- this daemon owns those decisions.
		_zoro_out=$(timeout -k 1 "${ZORO_RESTORE_TIMEOUT:-25}" "$_zoro_bin" ensure \
			2>/dev/null 9>&- 200>&-) || _zoro_rc=$?
		_zoro_health=$(printf '%s\n' "$_zoro_out" | sed -n 's/^health=//p' | head -1)
		_zoro_why=$(printf '%s\n' "$_zoro_out" | sed -n 's/^reason=//p' | head -1)
		if [ "$_zoro_rc" -eq 0 ]; then
			case "$_zoro_health" in
			repaired) log "Zoro primary restored (was missing: $_zoro_missing)" ;;
			ok) log "Zoro ensure confirmed the switch is healthy" ;;
			off) log "Zoro restore skipped: the switch is off" ;;
			cleaned) log "Zoro leftovers removed: the switch is off" ;;
			*) log "WARN: invalid ensure verdict; leaving state unknown"; return 0 ;;
			esac
			case "$_zoro_why" in
			'' | none) : ;;
			*) log "ensure reported: $_zoro_why" ;;
			esac
			rm -f "${ZORO_ALERT_STAMP_DIR:-/run/surflare}/zoro_busy.count" 2>/dev/null || true
			return 0
		fi
		if [ "$_zoro_rc" -eq 4 ]; then
			case "$_zoro_health:$_zoro_why" in
			deferred:xray)
				# ensure remains side-effect-free for services; recovery is an
				# explicit on --repair call that rechecks intent under its lock.
				_zoro_rc=0
				_zoro_recovery=$(timeout -k 1 25 "$_zoro_bin" on --repair \
					2>/dev/null 9>&- 200>&-) || _zoro_rc=$?
				if [ "$_zoro_rc" -eq 0 ]; then
					case "$_zoro_recovery" in
					*health=off*) log "Zoro listener recovery skipped: switch off" ;;
					*health=repaired*) log "Zoro listener recovered through on --repair" ;;
					*) _zoro_rc=1; log "WARN: invalid listener recovery verdict" ;;
					esac
					if [ "$_zoro_rc" -eq 0 ]; then
						rm -f "${ZORO_ALERT_STAMP_DIR:-/run/surflare}/zoro_busy.count"
						return 0
					fi
				fi
				_zoro_why=xray
				;;
			deferred:no-table)
				log "Zoro restore deferred: table rebuild in progress"
				;;
			busy:*) _zoro_why=lock ;;
			*) _zoro_why=invalid-verdict ;;
			esac
			_zoro_busy_file="${ZORO_ALERT_STAMP_DIR:-/run/surflare}/zoro_busy.count"
			_zoro_busy=0
			_zoro_cause=""
			if [ -f "$_zoro_busy_file" ]; then
				read -r _zoro_cause _zoro_busy < "$_zoro_busy_file" || true
			fi
			case "$_zoro_busy" in '' | *[!0-9]*) _zoro_busy=0 ;; esac
			[ "$_zoro_cause" = "$_zoro_why" ] || _zoro_busy=0
			_zoro_busy=$((_zoro_busy + 1))
			printf '%s %s\n' "$_zoro_why" "$_zoro_busy" > "$_zoro_busy_file" 2>/dev/null || true
			if [ "$_zoro_busy" -lt 20 ] && [ "$_zoro_rc" -eq 4 ]; then
				log "Zoro restore deferred: $_zoro_why"
				rm -f "$_zoro_rstamp" 2>/dev/null || true
				return 0
			fi
			log "WARN: Zoro restore stuck: cause=$_zoro_why attempts=$_zoro_busy"
		fi
		if [ "$_zoro_rc" -eq 3 ]; then
			log "Zoro ensure state unknown; leaving it alone"
			rm -f "$_zoro_rstamp"
			return 0
		fi
		case "$_zoro_rc" in
		124 | 137 | 143) rm -f "$_zoro_rstamp" ;;
		esac
		log "WARN: zoro-exit ensure failed (rc=$_zoro_rc reason=${_zoro_why:-unknown}); paging"
		fi
	else
		log "WARN: $_zoro_bin not installed; cannot restore the Zoro switch automatically"
	fi

	# Bypass the global 600s limiter: the reconnect alert that precedes this
	# restore would otherwise swallow the one page that matters. Keep a
	# private one-hour stamp so a rebuild loop cannot spam.
	local _stamp_dir="${ZORO_ALERT_STAMP_DIR:-/run/surflare}"
	local _stamp="${_stamp_dir}/zoro_mode_lost.stamp"
	local _now _age=86400
	mkdir -p "$_stamp_dir" 2>/dev/null || true
	_now=$(date +%s)
	[ -f "$_stamp" ] && _age=$((_now - $(stat -c %Y "$_stamp" 2>/dev/null || echo 0)))
	if [ "$_age" -lt 3600 ]; then
		log "Zoro mode-loss alert suppressed (${_age}s < 3600s)"
		return 0
	fi
	date +%s > "$_stamp" 2>/dev/null || true
	log "WARN: Zoro primary mode lost after tproxy rebuild; re-run zoro-exit on"
	(
		_deliver_alert "surflare: Zoro primary mode lost" \
			"$(printf '%b' 'LAN tproxy was rebuilt and the watchdog could not restore the Zoro switch (zoro-exit missing, failed, or timed out).\nData has fallen back to Surflare :10800. Investigate with zoro-exit check, then re-apply: zoro-exit on')" \
			"yes" "fault:zoro-mode-lost"
	) 9>&- 200>&- &
}
# While the operator asked for Zoro and the rule is still in the chain, a
# dead SOCKS uplink is a different fault from a missing rule. Report it.
# Do not invoke the manual switch. Returning to Surflare stays an operator action.
_zoro_uplink_alert() {
	[ -s "$ZORO_STATE_FILE" ] || return 0
	[ "$(tr -d ' \r' < "$ZORO_STATE_FILE")" = on ] || return 0
	nft list chain inet sw_lan_tproxy prerouting >/dev/null 2>&1 || {
		log "WARN: cannot inspect sw_lan_tproxy; Zoro uplink unknown"
		return 0
	}
	nft list chain inet sw_lan_tproxy prerouting 2>/dev/null \
		| grep -F 'comment "zoro-exit"' >/dev/null 2>&1 || return 0
	local _now _last
	_now=$(date +%s)
	_last=${_zoro_uplink_last:-0}
	# A backwards clock leaves the last probe time in the future.
	# Rebase onto now so the probe is not starved until wall time catches up.
	if [ "$_last" -gt "$_now" ]; then
		_last=0
	fi
	[ $((_now - _last)) -ge "${ZORO_UPLINK_INTERVAL:-300}" ] || return 0
	local _code
	_code=$(curl -sS --max-time "${ZORO_PROBE_TIMEOUT:-8}" \
		--socks5-hostname "127.0.0.1:${ZORO_SOCKS_PORT:-7890}" \
		-o /dev/null -w '%{http_code}' \
		-- "${ZORO_PROBE_URL:-https://www.gstatic.com/generate_204}" \
		2>/dev/null) || _code=000
	case "$_code" in
	''|*[!0-9]*) _code=000 ;;
	esac
	_zoro_uplink_last=$_now
	case "$_code" in
	200|204) return 0 ;;
	esac
	local _stamp_dir="${ZORO_ALERT_STAMP_DIR:-/run/surflare}"
	local _stamp="${_stamp_dir}/zoro_uplink_down.stamp"
	local _age=86400
	mkdir -p "$_stamp_dir" 2>/dev/null || true
	[ -f "$_stamp" ] && _age=$((_now - $(stat -c %Y "$_stamp" 2>/dev/null || echo 0)))
	# A stamp mtime in the future is not a recent page.
	if [ "$_age" -lt 0 ]; then
		_age=86400
	fi
	if [ "$_age" -lt "${ZORO_UPLINK_SUPPRESS:-3600}" ]; then
		log "Zoro uplink alert suppressed (${_age}s < ${ZORO_UPLINK_SUPPRESS:-3600}s)"
		return 0
	fi
	date +%s > "$_stamp" 2>/dev/null || true
	log "WARN: Zoro uplink probe HTTP ${_code}; rule left in place"
	(
		_deliver_alert "surflare: Zoro uplink down" \
			"$(printf '%b' "Zoro SOCKS probe returned HTTP ${_code}.\\nThe manual rule is still present.\\nOperator action: return to Surflare by hand\\nWatchdog left the rule in place.")" \
			"yes" "fault:zoro-uplink-down"
	) 9>&- 200>&- &
}
# Serialise the enrolled nft writes with zoro-exit. Each call owns a subshell:
# descriptors and redirections cannot escape into the daemon. Only the bounded
# command runs while the lock is held; never invoke this helper recursively.
NFT_LOCK_FILE=${SURFLARE_NFT_LOCK:-/var/lock/zoro-exit.lock}

nft_apply_locked() (
	# 75 means contention; 70 is a lock/setup error. Command exits (including
	# timeout) remain unchanged. A raw command must not itself return 75.
	[ "$#" -ge 2 ] || return 70
	_label=$1
	shift
	command -v flock >/dev/null 2>&1 || return 70
	if [ -e /proc/self/fd/8 ]; then
		log "ERROR: nested nft lock refused ($_label)"
		return 70
	fi
	if ! true 2>/dev/null >>"$NFT_LOCK_FILE"; then
		log "ERROR: cannot open nft lock ($_label)"
		return 70
	fi
	# On the narrow probe/open race, normalise fatal exec failure in this
	# child to the same setup-error code as the probe failure.
	trap 'exit 70' EXIT
	exec 8>>"$NFT_LOCK_FILE"
	trap - EXIT
	_tries=0
	while :; do
		_rc=0
		flock -n 8 || _rc=$?
		[ "$_rc" -eq 0 ] && break
		[ "$_rc" -eq 1 ] || return 70
		_tries=$((_tries + 1))
		if [ "$_tries" -ge 5 ]; then
			log "WARN: nft lock busy; skipping $_label"
			return 75
		fi
		sleep 1
	done
	# exec the timeout so no shell can exit early and release its fd while nft
	# still runs. timeout signals its process group on expiry, then escalates.
	exec timeout -k 1 15 "$@"
)

_remove_surflare_table() {
	nft_apply_locked "remove surflare table" nft -f - <<'NFT_REMOVE'
destroy table inet surflare
NFT_REMOVE
}

_restore_tproxy() {
	local _lan_tproxy_nft="/etc/surflare-lan-tproxy.nft"
	if [ ! -f "$_lan_tproxy_nft" ]; then
		log "WARN: $_lan_tproxy_nft not found, cannot restore tproxy"
		return 1
	fi
	# Snapshot bypass sets before destroy so they survive the reload.
	# _update_bypass_devices overwrites these on the next connect.
	local _saved_bypass _saved_auto _saved_bypass6
	_saved_bypass=$(nft list set inet sw_lan_tproxy bypass_devices 2>/dev/null \
		| grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | tr '\n' ',' | sed 's/,$//')
	_saved_bypass6=$(nft list set inet sw_lan_tproxy bypass_devices6 2>/dev/null \
		| grep -oE '([0-9a-fA-F]{0,4}:){2,7}[0-9a-fA-F]{0,4}(\.[0-9]{1,3}){0,4}' \
		| grep -vi '^fe80' | tr '\n' ',' | sed 's/,$//')
	_saved_auto=$(nft list set inet sw_lan_tproxy auto_bypass 2>/dev/null \
		| grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | tr '\n' ',' | sed 's/,$//')
	# Prepend destroy so the load is atomic: old table removed and new
	# table created in one nft -f transaction.
	local _restore_tmp="/tmp/tproxy_restore_$$.nft"
	{
		printf 'destroy table inet sw_lan_tproxy\n'
		cat "$_lan_tproxy_nft"
	} > "$_restore_tmp"
	local _nft_err _load_ok=0 _load_rc=0
	_nft_err=$(nft_apply_locked "LAN tproxy restore" nft -f "$_restore_tmp" 2>&1) || _load_rc=$?
	if [ "$_load_rc" -eq 0 ]; then
		_load_ok=1
	elif [ "$_load_rc" -eq 75 ]; then
		log "LAN tproxy restore skipped this tick (nft lock busy)"
	else
		log "WARN: LAN tproxy restore failed: ${_nft_err:-no output}"
	fi
	rm -f "$_restore_tmp"
	[ "$_load_rc" -eq 0 ] || return "$_load_rc"
	# Sentinel: verify tproxy table exists after load
	if ! nft list table inet sw_lan_tproxy >/dev/null 2>&1; then
		log "CRITICAL: tproxy restore failed -- table missing after nft -f"
		return 1
	fi
	# Only a verified load is reported as restored; the log used to appear
	# before this check, so a missing table printed success and failure.
	log "LAN tproxy restored (fresh load from ${_lan_tproxy_nft})"
	# Restore saved bypass IPs immediately to close the rebuild gap.
	# _update_bypass_devices will overwrite these on the next connect,
	# but until then bypass devices keep their exemption.
	if [ -n "$_saved_bypass" ]; then
		nft add element inet sw_lan_tproxy bypass_devices \
			"{ $_saved_bypass }" 2>/dev/null || true
	fi
	if [ -n "$_saved_bypass6" ]; then
		nft add element inet sw_lan_tproxy bypass_devices6 \
			"{ $_saved_bypass6 }" 2>/dev/null || true
	fi
	if [ -n "$_saved_auto" ]; then
		nft add element inet sw_lan_tproxy auto_bypass \
			"{ $_saved_auto }" 2>/dev/null || true
	fi
	# Reload CN CIDRs: destroy+reload above empties cn_direct/cn6_direct.
	# Without this, all LAN traffic goes through VPN proxy (no CN bypass).
	_load_tproxy_cn_direct
	if [ "$_load_ok" -eq 1 ]; then
		_zoro_mode_loss_alert
	fi
	# Stamp the nft file hash so adopt can detect stale rules without
	# rebuilding the table every restart.  Only stamp on successful
	# load (_load_ok): a failed nft -f leaves stale rules, and stamping
	# would make the adopt guard think rules are current.
	if [ "$_load_ok" -eq 1 ] && command -v md5sum >/dev/null 2>&1; then
		md5sum "$_lan_tproxy_nft" > "$TPROXY_NFT_STAMP" 2>/dev/null
	fi
}

# True when the LAN tproxy table is missing (first connect) OR exists
# without any tproxy rule in prerouting -- the tombstone shape.  A
# proxy-death tombstone replaces the tproxy rules with REJECT, and if no
# reconnect follows, health probes keep passing because they ride the
# router OUTPUT path, not the LAN tproxy path (2026-09-13: LAN REJECTed
# ~6h with every health tick logging "VPN healthy").  The health-success
# branch gates on this shape, not on table presence alone.  The
# 'tproxy.*10800' pattern is the same one _tombstone_tproxy matches on.
_lan_tproxy_needs_restore() {
	nft list table inet sw_lan_tproxy >/dev/null 2>&1 || return 0
	if ! nft list chain inet sw_lan_tproxy prerouting 2>/dev/null | grep -q 'tproxy.*10800'; then
		return 0
	fi
	# Template drift: a hot-replaced /etc/surflare-lan-tproxy.nft
	# (scp deploy, no restart) leaves live rules stale until the next
	# restart, because the md5 stamp was only compared at startup.
	# Throttled to hourly -- the health tick is 30s and md5sum forks.
	local _now _last _cur _saved
	_now=$(date +%s)
	_last=${_tproxy_md5_check_ts:-0}
	if [ $((_now - _last)) -ge 3600 ] && command -v md5sum >/dev/null 2>&1; then
		_tproxy_md5_check_ts=$_now
		_cur=$(md5sum /etc/surflare-lan-tproxy.nft 2>/dev/null | awk '{print $1}')
		# cat first, same as the startup compare: awk of an empty
		# path reads stdin and would stall the health tick.
		_saved=$(cat "$TPROXY_NFT_STAMP" 2>/dev/null | awk '{print $1}')
		if [ -n "$_cur" ] && [ "$_cur" != "$_saved" ]; then
			log "tproxy template changed on disk, reloading"
			return 0
		fi
	fi
	return 1
}

# Enter storm-protection cooldown. Called from the three storm trigger
# sites (post-crash, post-reconnect, connect failure) which previously
# duplicated the same ~12 lines. The reason string is logged for forensic
# clarity -- it identifies which storm path actually triggered.
_enter_storm_cooldown() {
	local _reason="$1"
	_healthy_consecutive=0
	stop_packet_trace >/dev/null 2>&1
	_remove_dns_fallback
	log "Storm protection triggered (${_reason}): cooling for ${STORM_COOLING}s"
	_send_alert "VPN storm cooldown" \
		"reason=${_reason} reconnects=${reconnect_count}" \
		"no" "flap:vpn"
	# Phase 2A: Tombstone mode -- keep killswitch alive (CN bypass stays),
	# replace tproxy with REJECT (no TCP black-hole, no IP leak), flush
	# server_ips so VPN server traffic is also blocked.
	#
	# Before v64: deleted tproxy + killswitch -> 600s IP leak window.
	# Tombstone: killswitch stays armed, overseas gets REJECT (fast fail).
	_tombstone_tproxy
	# Persist server_ips to tmpfs before flushing; _update_killswitch_server_ips
	# reads this as a fallback after cooldown.
	local _persist_v4="/run/surflare_watchdog.server_ips_v4"
	if [ -n "$_diag_server_ips" ]; then
		echo "$_diag_server_ips" > "$_persist_v4" 2>/dev/null || true
	fi
	# Cooldown start as minutes-since-midnight.  The lift gate below
	# compares the live session's "since" against it.  The CLI only
	# prints HH:MM, so both sides are converted to minutes; a session
	# "before" the start by more than 12h is treated as crossing
	# midnight (the cooldown window is 600s, so a real out-of-band
	# session is minutes away, never hours).  If date ever yields a
	# non-HH:MM value the gate stays shut (hold) rather than guessing.
	local _cool_start_hhmm
	_cool_start_hhmm=$(date +%H:%M)
	case "$_cool_start_hhmm" in
		[0-9][0-9]:[0-9][0-9]) : ;;
		*) _cool_start_hhmm="" ;;
	esac
	# reject trailing garbage: HH:MM must be the whole value
	case "$_cool_start_hhmm" in
		*[!0-9:]*|???*:*|*:*:*) _cool_start_hhmm="" ;;
	esac
	local _cool_start_min
	if [ -n "$_cool_start_hhmm" ]; then
		_cool_start_min=$(( 10#${_cool_start_hhmm%%:*} * 60 + 10#${_cool_start_hhmm##*:} ))
	else
		_cool_start_min=""
	fi
	# Flush server_ips so VPN server traffic is also blocked by killswitch
	nft flush set inet killswitch server_ips 2>/dev/null || true
	nft flush set inet killswitch server_ips6 2>/dev/null || true
	# Keep killswitch armed -- DO NOT call _remove_killswitch
	# F13: persist cool-until so a watchdog restart mid-cool respects
	# the remaining window.
	_cool_target=$(( $(date +%s) + STORM_COOLING ))
	echo "$_cool_target" > /run/surflare_watchdog.storm_cool_until
	# Sub-loop: run lightweight probes every 60s during cooldown.
	# storm_sleep_pid set per iteration so cleanup() can SIGTERM the
	# current sleep. USR1 breaks out via run_health_check_now flag.
	local _storm_probe_interval=60
	local _storm_remaining=$STORM_COOLING
	local _storm_sleep _storm_dup _spid _storm_mem _ppid
	local _storm_status _storm_status_rc
	while [ "$_storm_remaining" -gt 0 ]; do
		_storm_sleep=$(( _storm_remaining < _storm_probe_interval ? _storm_remaining : _storm_probe_interval ))
		sleep "$_storm_sleep" 9>&- 200>&- &
		storm_sleep_pid=$!; wait "$storm_sleep_pid"; storm_sleep_pid=""
		_storm_remaining=$(( _storm_remaining - _storm_sleep ))
		[ "$run_health_check_now" = 1 ] && break
		if [ "$_storm_remaining" -gt 0 ]; then
			# Cooldown exists to stop a flapping reconnect loop.  It must
			# not outlive the tunnel: when someone (the GUI, tui-supervisor)
			# connects out-of-band during cooldown, the storm that justified
			# the cooldown is over.  The gate must NOT trust a bare
			# "Connected" though: the storm's own session (PROXY_BROKEN,
			# CGNAT connect-then-die, CN-exit paths) stays "Connected"
			# through the whole cooldown -- lifting on it un-tombstones
			# tproxy back onto a dead proxy and re-fuels the flapping loop
			# (the 600s brake collapses to ~60s).  So require BOTH: the CLI
			# reports Connected AND that session started AFTER this cooldown
			# began (since > cool start).  A storm leftover reports the old
			# since and the cooldown holds.
			_storm_status_rc=0
			_storm_status=$(timeout 5 surflare status 2>/dev/null) || _storm_status_rc=$?
			_storm_since=""
			if [ "$_storm_status_rc" -eq 0 ]; then
				_storm_since=$(echo "$_storm_status" \
					| sed -n 's/.*Status:.*Connected.*since[[:space:]]*\([0-9][0-9]:[0-9][0-9]\).*/\1/p' | head -1)
			fi
			if [ "$_storm_status_rc" -eq 0 ] && [ -n "$_storm_since" ] && [ -n "$_cool_start_min" ]; then
				# minutes since midnight; a negative gap larger than 12h
				# means the session crossed midnight after the cooldown
				# started, so it is still the newer session
				local _since_min _delta
				_since_min=$(( 10#${_storm_since%%:*} * 60 + 10#${_storm_since##*:} ))
				_delta=$(( _since_min - _cool_start_min ))
				[ "$_delta" -lt -720 ] && _delta=$(( _delta + 1440 ))
				if [ "$_delta" -gt 0 ]; then
					log "Storm cooldown lifted early: live session connected out-of-band (since $_storm_since)"
					# Remove the persisted window or a watchdog restart inside
					# the remaining window re-imposes the cooldown with no
					# session probe at all (startup sleep + resurrect-cron
					# suppression), resurrecting the very harm this lift fixes.
					rm -f /run/surflare_watchdog.storm_cool_until
					break
				fi
			fi
			_storm_dup=0
			for _spid in $(pgrep -f 'surflare_watchdog\.sh$' 2>/dev/null); do
				[ "$_spid" -eq "$$" ] && continue
				# Real daemon: procd-started (PPid=1) AND holds
				# the singleton lock (fd 9, opened by the
				# "Singleton enforcement" guard).  Either alone
				# is insufficient: "( ... ) 9>&- 200>&- &"
				# subshells reparent to PID 1 when their parent
				# exits, and children spawned without "9>&-"
				# inherit fd 9 from the parent.  Requiring both
				# filters reparented subshells (no fd 9) and
				# inherited-fd children (PPid != 1).
				_ppid=$(awk '/^PPid:/{print $2}' "/proc/$_spid/status" 2>/dev/null)
				[ "$_ppid" = "1" ] && [ -e "/proc/$_spid/fd/9" ] || continue
				_storm_dup=$((_storm_dup + 1))
			done
			[ "$_storm_dup" -gt 0 ] && log "WARN: ${_storm_dup} duplicate watchdog(s) during storm cooldown"
			_storm_mem=$(awk '/MemAvailable/{print $2}' /proc/meminfo)
			[ "${_storm_mem:-0}" -lt 500000 ] && log "WARN: low memory during storm cooldown: ${_storm_mem}kB available"
		fi
	done
	# Only reset counters if cooldown actually elapsed (not interrupted by USR1)
	local _now
	_now=$(date +%s)
	if [ "$_now" -ge "$_cool_target" ] 2>/dev/null; then
		reconnect_count=0
		fail_count=0
		transient_count=0
		_cn_consecutive=0
		_transit_grace_ts=0
		FAIL_THRESHOLD=$FAIL_THRESHOLD_BASE
	else
		log "Storm cooldown interrupted early, counters not reset"
	fi
	# Restore tproxy after cooldown (normal or interrupted).  Without
	# this, a passing health check leaves tproxy tombstoned forever
	# because the probes bypass tproxy and can succeed while LAN
	# devices are blocked by the REJECT rules.  If routing is also
	# broken, the next health check detects PROXY_BROKEN and triggers
	# a proper reconnect with full routing rebuild.
	#
	# Only if something is actually listening.  A cooldown cut short by a
	# SIGUSR1 wake, or one that ends while the proxy is still down, would
	# otherwise point every LAN connection at a closed port -- REJECT at least
	# fails fast, and the next health check rebuilds the route properly.
	if ss -ltn 2>/dev/null | grep -qE ':10800(\s|$)'; then
		_restore_tproxy
	else
		log "Storm cooldown ended with no listener on :10800; keeping the tombstone until the proxy is back"
	fi
}

# Populate the bypass_devices set in sw_lan_tproxy.
# Sources (both are checked, results merged):
#   1. BYPASS_LAN_DEVICES: explicit space-separated IPs
#   2. BYPASS_LAN_MACS_FILE: one MAC per line; IP resolved from dhcp.leases
#
# Configure MACs in /etc/surflare/bypass-macs.conf (bypass-macs.conf.example).
# The MAC-based path re-resolves IPs on every VPN connect, so devices work
# regardless of DHCP reassignment.
_update_bypass_devices() {
	nft list table inet sw_lan_tproxy >/dev/null 2>&1 || return 0

	local all_ips="" ip_csv mac ip line
	# Source 1: explicit IPs
	if [ -n "$BYPASS_LAN_DEVICES" ]; then
		ip_csv=$(echo "$BYPASS_LAN_DEVICES" | xargs | tr ' ' ',')
		[ -n "$ip_csv" ] && all_ips="$ip_csv"
	fi
	# Source 2: MACs from file, resolved via dhcp.leases
	if [ -f "$BYPASS_LAN_MACS_FILE" ] && [ -f /tmp/dhcp.leases ]; then
		while IFS= read -r line; do
			mac=$(echo "$line" | awk '{print tolower($1)}' | tr -d '\r')
			case "$mac" in '#'*|'') continue ;; esac
			ip=$(awk -v m="$mac" 'tolower($2)==m{print $3;exit}' /tmp/dhcp.leases)
			[ -n "$ip" ] && all_ips="${all_ips:+$all_ips,}$ip"
		done < "$BYPASS_LAN_MACS_FILE"
	fi
	# IPv6: resolve bypass MACs to GUA addresses via neighbor table.
	# Link-local (fe80::) excluded: tproxy only matches routable addresses.
	local all_v6=""
	if [ -f "$BYPASS_LAN_MACS_FILE" ]; then
		while IFS= read -r line; do
			mac=$(echo "$line" | awk '{print tolower($1)}' | tr -d '\r')
			case "$mac" in '#'*|'') continue ;; esac
			local _v6
			# `ip -6 neigh show dev br-lan` is 4 fields (ADDR lladdr MAC
			# STATE) so MAC is $3.  Without `dev` it is 6 fields and MAC
			# is $5.  Match the lladdr token, not a column number.
			_v6=$(ip -6 neigh show dev br-lan 2>/dev/null \
				| awk -v m="$mac" 'BEGIN{m=tolower(m)} {
					for (i=1; i<NF; i++)
						if (tolower($i)=="lladdr" && tolower($(i+1))==m && $1 !~ /^[Ff][Ee]80/)
							print $1
				}')
			[ -n "$_v6" ] && all_v6="${all_v6:+$all_v6,}$(echo "$_v6" | tr '\n' ',' | sed 's/,$//')"
		done < "$BYPASS_LAN_MACS_FILE"
	fi
	# Repopulate bypass_devices6 only when something resolved.  Flushing it
	# first, before knowing that, emptied it on every resolve-nothing call.
	if [ -n "$all_v6" ]; then
		nft flush set inet sw_lan_tproxy bypass_devices6 2>/dev/null || true
		nft add element inet sw_lan_tproxy bypass_devices6 "{ $all_v6 }" 2>/dev/null || \
			log "WARN: bypass_devices6 update failed (${all_v6})"
	fi

	# Nothing resolved.  Leave the sets alone.  Flushing them here would
	# empty bypass_devices, and the main-loop guard refills that set
	# whenever it is empty, so the flush would run again every cycle
	# until a MAC resolves.  Stale entries are cleared on the next call
	# that does resolve something: that path flushes before it refills.
	if [ -z "$all_ips" ] && [ -z "$all_v6" ]; then
		_sync_dns_enforce_bypass
		return 0
	fi
	# Deduplicate, then replace the set.  The flush stays on this side of
	# the resolve-nothing return above: flushing before we know whether
	# anything resolved emptied the set, and the main-loop guard refilled
	# it again every cycle.
	if [ -n "$all_ips" ]; then
		all_ips=$(echo "$all_ips" | tr ',' '\n' | sort -u | paste -sd,)
		nft flush set inet sw_lan_tproxy bypass_devices 2>/dev/null || true
		nft add element inet sw_lan_tproxy bypass_devices "{ $all_ips }" 2>/dev/null || \
			log "WARN: bypass_devices update failed (${all_ips})"
	fi
	# Sync bypass device IPs + auto_bypass IPs into killswitch bypass_src
	# so their non-CN traffic is accepted (not rejected/logged).
	# Atomic flush+add via nft -f: bypass_src is never empty mid-update.
	if nft list table inet killswitch >/dev/null 2>&1; then
		local _auto_ips
		_auto_ips=$(nft list set inet sw_lan_tproxy auto_bypass 2>/dev/null \
			| grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | paste -sd,)
		local _all_bypass=""
		[ -n "$all_ips" ] && _all_bypass="$all_ips"
		if [ -n "$_auto_ips" ]; then
			_all_bypass="${_all_bypass:+$_all_bypass,}$_auto_ips"
		fi
		{
			printf 'flush set inet killswitch bypass_src\n'
			[ -n "$_all_bypass" ] && \
				printf 'add element inet killswitch bypass_src { %s }\n' "$_all_bypass"
		} | nft -f - 2>/dev/null || \
			log "WARN: killswitch bypass_src atomic sync failed"
		# IPv6: sync bypass_devices6 to killswitch bypass_src6
		{
			printf 'flush set inet killswitch bypass_src6\n'
			[ -n "$all_v6" ] && \
				printf 'add element inet killswitch bypass_src6 { %s }\n' "$all_v6"
		} | nft -f - 2>/dev/null || true
	fi
	_sync_dns_enforce_bypass
}

# Sync auto_bypass + bypass_devices IPs to dns_enforce vpn_bypass set.
# Devices running their own VPN use non-router DNS; without this exemption,
# dns_enforce rejects their DNS queries and breaks their connectivity.
# Called after _update_bypass_devices and periodically from the main loop
# (auto_bypass is kernel-managed with 5m timeout, new devices can appear
# between reconnects).
_sync_dns_enforce_bypass() {
	local _dns_ips="" _static _auto
	_static=$(nft list set inet sw_lan_tproxy bypass_devices 2>/dev/null \
		| grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | paste -sd,)
	[ -n "$_static" ] && _dns_ips="$_static"
	_auto=$(nft list set inet sw_lan_tproxy auto_bypass 2>/dev/null \
		| grep -oE '[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' | paste -sd,)
	[ -n "$_auto" ] && _dns_ips="${_dns_ips:+$_dns_ips,}$_auto"
	_dns_ips=$(echo "$_dns_ips" | tr ',' '\n' | sort -u | paste -sd,)

	# Sync to dns_enforce vpn_bypass (DNS exemption for VPN devices).
	# Atomic flush+add via nft -f to avoid a window where bypass devices'
	# DNS queries are rejected between the flush and the add.
	if nft list table ip dns_enforce >/dev/null 2>&1; then
		{
			printf 'flush set ip dns_enforce vpn_bypass\n'
			[ -n "$_dns_ips" ] && \
				printf 'add element ip dns_enforce vpn_bypass { %s }\n' "$_dns_ips"
		} | nft -f - 2>/dev/null || \
			log "WARN: dns_enforce vpn_bypass sync failed"
	fi

	# Sync auto_bypass IPs to killswitch bypass_src so the forward chain
	# reject rule does not block their non-CN traffic.  bypass_devices are
	# already in bypass_src via _update_bypass_devices; only auto_bypass
	# needs periodic re-sync here (devices join/leave on 5-min timeout).
	if [ -n "$_auto" ] && nft list table inet killswitch >/dev/null 2>&1; then
		nft add element inet killswitch bypass_src "{ $_auto }" 2>/dev/null || true
	fi
}


CONTROL_PROBE_TARGETS="114.114.114.114:53 223.5.5.5:53"
CONTROL_PROBE_TIMEOUT=3

# _route_updater_active: returns 0 (true) when surflare_route_updater.sh is
# in its bulk-download phase (lock file present and < 30 min old).
# Lock path must match ROUTE_UPDATER_LOCK in surflare_route_updater.sh.
#
# Suppression is unconditional during the window: _control_probe bypasses the
# proxy (SO_MARK=0xff) and cannot distinguish "proxy saturated, VPN alive"
# from "proxy busy, VPN dead".  Worst case: a real VPN outage goes undetected
# until the download window closes (< 30 min in practice).
# Stale lock (SIGKILL): age > 1800 s check prevents permanent suppression.
# Also check the updater PID is alive: a SIGKILLed updater leaves a stale
# lock even with the heartbeat (heartbeat itself can be killed).  If the
# process is gone, treat as inactive regardless of mtime.
# Wedged updater (2026-10-02 P0): a curl without --max-time can park the
# updater in do_wait forever while its heartbeat subshell keeps the lock
# mtime fresh, so "lock fresh + process alive" never recovers.  A
# working-children gate was tried and rejected: the updater's own
# serial-curl and merge phases leave gaps with no live curl child, so a
# children scan flips INACTIVE mid-legit-run and reconnects the tunnel
# during a download (measured 13/19 samples, 2026-10-02 review).  The
# only sound bound is age: legitimate runs are bounded by per-curl
# --max-time flags (serial 3x240s + parallel 300s + validators, ~2500s
# worst case), so suppression requires every matching process to be
# younger than UPDATER_MAX_AGE_S (3600s).  A run older than the cap is
# wedged no matter what else looks healthy; suppression lifts and the
# health check runs.
_route_updater_active() {
    local lock="/run/surflare_route_updater.lock"
    [ -f "$lock" ] || return 1
    _proc_alive surflare_route_updater >/dev/null 2>&1 || return 1
    _updater_age_ok || return 1
    local mtime age
    mtime=$(stat -c '%Y' "$lock" 2>/dev/null) || return 1
    age=$(( $(date +%s) - mtime ))
    # NTP clock step can make age negative; treat as inactive (not active) then.
    [ "$age" -ge 0 ] && [ "$age" -lt 1800 ]
}

# _updater_age_ok: every live route_updater-matching process must be
# younger than the age cap (3600s).  Matching is pgrep -f on the script
# name -- which also matches the heartbeat (the lock path is in its
# argv) and any orphan left by a SIGKILLed run; an orphan is precisely a
# poisoned witness, so ANY over-age match breaks suppression.  Age comes
# from /proc/<pid>/stat field 22 (starttime in clock ticks since boot);
# no ps -o etime on busybox ash.  /proc starttime is always expressed in
# USER_HZ units, fixed at 100 by the Linux ABI regardless of CONFIG_HZ.
_updater_age_ok() {
    # Overridable for tests; production default 3600s.
    local max_age="${UPDATER_MAX_AGE_S:-3600}"
    local p start uptime now_age
    uptime=$(awk '{print int($1)}' /proc/uptime)
    for p in $(pgrep -f 'surflare_route_updater' 2>/dev/null); do
        start=$(awk '{print $22}' "/proc/$p/stat" 2>/dev/null) || continue
        [ -n "$start" ] || continue
        now_age=$(( uptime - start / 100 ))
        if [ "$now_age" -gt "$max_age" ]; then
            return 1
        fi
    done
    return 0
}

_control_probe() {
	local target ip port
	for target in $CONTROL_PROBE_TARGETS; do
		IFS=: read -r ip port <<< "$target"
		if timeout $((CONTROL_PROBE_TIMEOUT + 1)) python3 -c "
import socket
s=socket.socket(socket.AF_INET,socket.SOCK_STREAM)
s.setsockopt(socket.SOL_SOCKET,socket.SO_MARK,0xff)
s.settimeout($CONTROL_PROBE_TIMEOUT)
rc=1
try:
 s.connect(('$ip',$port))
 rc=0
except Exception:
 pass
finally:
 s.close()
raise SystemExit(rc)
" 2>/dev/null; then
			return 0
		fi
	done
	return 1
}

compute_proxy_affinity() {
	local total proxy_count first_proxy
	total=$(grep -c '^processor' /proc/cpuinfo)
	if [ "$total" -le 2 ]; then
		PROXY_CPU_SET=""
		DESKTOP_CPU_SET=""
		return
	elif [ "$total" -le 4 ]; then
		proxy_count=1
	elif [ "$total" -le 8 ]; then
		proxy_count=2
	elif [ "$total" -le 16 ]; then
		proxy_count=4
	else
		proxy_count=6
	fi
	first_proxy=$((total - proxy_count))
	PROXY_CPU_SET="${first_proxy}-$((total - 1))"
	DESKTOP_CPU_SET="0-$((first_proxy - 1))"
}

recent_wifi_crash() {
	local window="${1:-120}"
	local now since_ts
	now=$(date +%s)
	since_ts=$((now - window))
	{
		timeout 3 journalctl -k --since "@${since_ts}" --no-pager -q 2>/dev/null || true
		timeout 3 dmesg --since "@${since_ts}" 2>/dev/null || true
	} | grep -qE "Hardware restart was requested|NMI_INTERRUPT_UNKNOWN"
}

_classify_timeout() {
	# Parse curl timing fields and log which network phase stalled.
	# Args: $1=label  $2=timing_string (dns:tcp:tls:ttfb:total)
	local label="$1" timing="$2"
	local dns tcp tls ttfb
	IFS=: read -r dns tcp tls ttfb _ <<< "$timing"
	# shellcheck disable=SC2195  # intentional: match non-numeric
	case "$dns.$tcp.$tls.$ttfb" in
		(*[!0-9.]|.|*..*) return ;;
	esac
	local stuck="unknown"
	# Priority: TCP > TLS > TTFB.  Once classified, stop.
	# Pure bash arithmetic -- no fork per check.
	if [ "${tcp%.*}" -gt 0 ] 2>/dev/null && [ "${tls%.*}" -le 0 ] 2>/dev/null; then
		stuck="TCP"
	elif [ "${dns%.*}" -gt 0 ] 2>/dev/null && [ "${tcp%.*}" -le 0 ] 2>/dev/null; then
		stuck="TCP"
	elif [ "${tls%.*}" -gt 0 ] 2>/dev/null && [ "${ttfb%.*}" -le 0 ] 2>/dev/null; then
		stuck="TLS"
	elif [ "${ttfb%.*}" -gt 0 ] 2>/dev/null; then
		stuck="TTFB"
	fi
	log "probe timeout ${label}: dns=${dns} tcp=${tcp} tls=${tls} ttfb=${ttfb} stuck=${stuck}"
	echo "$stuck"  # return value: callers must use $() to capture
}

_crash_timestamps=""

record_crash() {
	local now last=0
	now=$(date +%s)
	local window_start=$((now - CRASH_WINDOW))
	local pruned=""
	for ts in $_crash_timestamps; do
		if [ "$ts" -ge "$window_start" ]; then
			pruned="${pruned:+$pruned }${ts}"
			[ "$ts" -gt "$last" ] && last="$ts"
		fi
	done
	_crash_timestamps="$pruned"
	if [ "$last" -gt 0 ] && [ "$((now - last))" -lt "$CRASH_DEDUP_INTERVAL" ]; then
		return
	fi
	_crash_timestamps="${_crash_timestamps:+$_crash_timestamps }${now}"
}

crash_rate_exceeded() {
	local now window_start count
	now=$(date +%s)
	window_start=$((now - CRASH_WINDOW))
	count=0
	local new_ts=""
	for ts in $_crash_timestamps; do
		if [ "$ts" -ge "$window_start" ]; then
			count=$((count + 1))
			new_ts="${new_ts:+$new_ts }${ts}"
		fi
	done
	_crash_timestamps="$new_ts"
	[ "$count" -ge "$CRASH_MAX_PER_WINDOW" ]
}

# _get_isp_ip: retrieve and cache the ISP public IP address.
# This IP is used as a baseline to distinguish between:
# 1. Tunnel broken (exit IP == ISP IP): traffic leaked direct
# 2. Tunnel working but exit in CN (exit IP != ISP IP): not a failure
# Must be called BEFORE VPN connects (traffic goes direct to ISP).
_get_isp_ip() {
	local _cached_ip _cache_age _now

	# Try to load from cache file
	if [ -f "$ISP_IP_CACHE" ]; then
		_cached_ip=$(cat "$ISP_IP_CACHE" 2>/dev/null | head -1 | tr -d '[:space:]')
		_cache_age=$(( $(date +%s) - $(stat -c %Y "$ISP_IP_CACHE" 2>/dev/null || echo 0) ))
		if [ -n "$_cached_ip" ] && [ "$_cache_age" -lt "$ISP_IP_MAX_AGE" ]; then
			ISP_IP="$_cached_ip"
			log "ISP IP loaded from cache: ${ISP_IP} (${_cache_age}s old)"
			return 0
		fi
	fi

	# Cache expired or missing: fetch fresh IP.
	# On restart, killswitch may still be active from previous run.
	# Plain curl without mark 0xff gets blocked by ks-drop.
	if nft list table inet killswitch >/dev/null 2>&1; then
		log "WARN: killswitch active, ISP IP fetch skipped (using cache only)"
		return 1
	fi
	local _targets="https://icanhazip.com https://ifconfig.me https://api.ipify.org"
	local _attempt _url _ip
	for _attempt in 1 2 3; do
		for _url in $_targets; do
			_ip=$(curl -s --connect-timeout 5 --max-time 10 "$_url" 2>/dev/null | tr -d '[:space:]')
			# Validate: must be a valid IPv4 address
			if [[ "$_ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
				ISP_IP="$_ip"
				# Persist to cache file
				mkdir -p "$(dirname "$ISP_IP_CACHE")" 2>/dev/null || true
				echo "$ISP_IP" > "$ISP_IP_CACHE" 2>/dev/null || true
				log "ISP IP fetched and cached: ${ISP_IP}"
				return 0
			fi
		done
		[ "$_attempt" -lt 3 ] && sleep 2
	done

	log "WARN: failed to fetch ISP IP after 3 attempts"
	return 1
}

# _is_isp_ip: check if an IP matches the cached ISP IP.
# Returns 0 if IP matches ISP IP (tunnel broken), 1 otherwise.
_is_isp_ip() {
	local _check_ip="$1"
	[ -n "$ISP_IP" ] && [ "$_check_ip" = "$ISP_IP" ]
}

# _health_is_failure: return 0 if the health result indicates a failure state.
# Centralizes the failure-state check used in multiple main-loop branches.
# CN exit: ISP IP baseline check is done in check_vpn_health() at detection time.
_health_is_failure() {
	case "$1" in
		CN|LOCAL_FAIL|TCP_BLOCK|PROXY_BROKEN) return 0 ;;
	esac
	return 1
}

# Helper: check if nft table exists (returns "yes" or "no")
_table_exists() {
	# Try inet first (most tables), then ip (dns_enforce uses ip family)
	nft list table inet "$1" >/dev/null 2>&1 && echo "yes" && return
	nft list table ip "$1" >/dev/null 2>&1 && echo "yes" && return
	echo "no"
}

# _check_fw4_health: verify the OpenWrt fw4/firewall service is providing
# masquerade for pppoe-wan egress. LAN-client traffic that gets correctly
# CN-bypassed in sw_lan_tproxy (skips tproxy/sing-box entirely, by design)
# is forwarded via the kernel's normal routing path with its source address
# unchanged. It depends on fw4's masquerade to rewrite that to N100's own
# WAN address. Without it, replies from the CN destination route to the
# private LAN source IP and never arrive; every such connection times out,
# while VPN-routed traffic (which sing-box originates itself) is unaffected.
# fw4 restarts are a normal, hotplug-triggered event on this router (see
# the bypass_devices repopulation comment elsewhere in this script) that
# this watchdog otherwise has no visibility into, so a failed restart can
# leave NAT silently missing until someone notices manually.
# Router-only: a laptop deployment does not gateway/forward for other
# devices, so masquerade does not apply.
# Coupled to fw4's internal srcnat_wan chain name (current fw4 generates
# this from the standard `oifname {...} jump srcnat_wan` wan-zone rule,
# verified live on N100). Accepted tradeoff: a future fw4 rename of this
# chain would need this check updated too, same as any other place in
# this script that names an fw4/nft chain directly.
# No separate existence check before the grep: if the table/chain is
# missing entirely, `nft list` fails and the pipeline sees empty input,
# so `grep -q masquerade` correctly returns 1 (unhealthy), which is the
# intended result since a router deployment always expects fw4 present.
_check_fw4_health() {
	[ "$PLATFORM" = "laptop" ] && return 0
	nft list chain inet fw4 srcnat_wan 2>/dev/null | grep -q masquerade
}

# _recover_fw4: restart fw4 when _check_fw4_health fails. Rate-limited via
# FW4_RESTART_COOLDOWN so a persistently broken fw4 (or a restart that
# itself fails) cannot retry every check interval. This cooldown gates the
# restart ACTION; _send_alert has its own separate 600s throttle on the
# alert itself.
_recover_fw4() {
	local _now _diff
	_now=$(date +%s)
	_diff=$((_now - ${_fw4_last_restart_ts:-0}))
	# _diff can go negative if the clock jumps backward (no RTC, pre-NTP
	# boot); treat that the same as "cooldown expired" rather than let a
	# negative number satisfy -lt and block the first restart forever.
	# Matches the same guard in _send_alert's own rate limiter.
	if [ "$_diff" -ge 0 ] && [ "$_diff" -lt "$FW4_RESTART_COOLDOWN" ]; then
		log "fw4 unhealthy but restart cooldown active, skipping"
		return 1
	fi
	_fw4_last_restart_ts=$_now
	log "WARN: fw4 masquerade missing, attempting reload"
	# Reload refreshes fw4's own table without flushing the entire
	# nftables ruleset. A full restart flushes surflare/sw_lan_tproxy
	# tables, breaking VPN until the watchdog reconnects (~60s outage).
	if timeout 20 /etc/init.d/firewall reload >/dev/null 2>&1 && _check_fw4_health; then
		log "fw4 reload recovered masquerade"
		_send_alert "surflare: fw4 auto-recovered" \
			"fw4/masquerade was missing and has been reloaded automatically." \
			"no" "flap:fw4"
		return 0
	fi
	# Fallback: full restart if reload failed (e.g. fw4 table gone).
	# This flushes the entire ruleset; watchdog self-healing recovers VPN.
	log "fw4 reload did not recover masquerade, attempting full restart"
	if timeout 20 /etc/init.d/firewall restart >/dev/null 2>&1 && _check_fw4_health; then
		log "fw4 restart recovered masquerade"
		_send_alert "surflare: fw4 auto-recovered" \
			"fw4/masquerade was missing and has been restarted automatically." \
			"no" "flap:fw4"
		return 0
	fi
	log "ERROR: fw4 restart did not recover masquerade"
	_send_alert "surflare: fw4 DOWN" \
		"fw4/masquerade missing and automatic restart failed. Manual check needed: /etc/init.d/firewall restart" \
		"yes" "fault:fw4"
	return 1
}

# _block_unreachable_doh: reject DoH to servers unreachable from this network.
# N100 CGNAT: 1.1.1.1/8.8.8.8 are GFW-blocked (SYN blackholed, 10s timeout).
# surflare-proxy tries DoH in order 1.1.1.1 -> 8.8.8.8 -> 223.5.5.5; the
# two blocked IPs waste 20s before fallback, causing DNS failures and 503.
# nft insert (not add) places the reject BEFORE the mark-0xff accept rule
# so the proxy gets instant ECONNREFUSED and falls back in <1ms.
# Scoped to tcp dport 443 (DoH only); UDP 53 and DoT 853 are unaffected.
_block_unreachable_doh() {
	nft list table inet surflare >/dev/null 2>&1 || return 0
	[ "$PLATFORM" = "laptop" ] && return 0
	# Dedup: skip if reject rule already present (multiple call sites)
	nft list chain inet surflare output 2>/dev/null | \
		grep -q '1.1.1.1.*reject' && return 0
	nft insert rule inet surflare output \
		ip daddr '{ 1.1.1.1, 1.0.0.1, 8.8.8.8, 8.8.4.4 }' tcp dport 443 reject \
		2>/dev/null || true
}
# China-view DNS for DIRECT destinations (spec 2026-09-12-cn-dns-view).
# The vendor proxy hijacks UDP/53 to the public DNS anycasts and answers
# domestic names with US/HK CDN addresses; those answers then crawl or die
# on the DIRECT path. Marking router-originated DNS to those anycasts 0xff
# sends it to WAN instead: killswitch output accepts mark 0xff, and our
# output hook (priority -160) runs 10 earlier than the vendor hook (-150),
# so the mark is already set when inet surflare classifies the packet.
# destroy+create in one nft -f keeps N calls idempotent (I12); teardown
# lives in _full_teardown (I11).
_install_cn_dns_direct() {
	local _cd_tmp="/tmp/cn_dns_direct_$$.nft"
	cat > "$_cd_tmp" << 'NFTEOF'
destroy table inet cn_dns_direct
table inet cn_dns_direct {
    set dns_anycast {
        type ipv4_addr
        flags interval
        elements = {
            223.5.5.5, 223.6.6.6,
            120.53.53.53, 1.12.12.12, 119.29.29.29,
            114.114.114.114
        }
    }
    chain output {
        type route hook output priority -160;
        ip daddr @dns_anycast udp dport 53 meta mark set 0x000000ff counter accept
        ip daddr @dns_anycast tcp dport { 853, 443 } meta mark set 0x000000ff counter accept
    }
}
NFTEOF
	if nft -f "$_cd_tmp"; then
		rm -f "$_cd_tmp"
		return 0
	fi
	nft -f "$_cd_tmp" >&2  # echo real nft error to stderr/dmesg
	log "WARN: cn_dns_direct install failed"
	rm -f "$_cd_tmp"
	return 1
}

# _exempt_cn_output: load all CN IPv4 CIDRs into an nftables set and insert
# an accept rule before the output chain catchall so N100-local traffic to
# CN IPs never enters tproxy.  Replaces the narrower _exempt_local_dns_servers
# which only covered 4 hard-coded DNS IPs on ports 443/853.
# The output chain is type-route: changing mark triggers kernel reroute.
# Without this exemption, locally-generated CN traffic is marked 0x1 by the
# catchall -> rerouted to lo -> tproxy:10800 -> sing-box may reject it as
# loopback (source 100.65.183.92 is a local WAN address).
# Called after every successful connect_vpn (table is freshly created).
# Idempotent: dedup check returns early if the set already has elements.
_exempt_cn_output() {
	nft list table inet surflare >/dev/null 2>&1 || return 0
	[ "$PLATFORM" = "laptop" ] && return 0
	# Dedup: skip if set already has elements (persists across crashes)
	nft list set inet surflare cn_output 2>/dev/null | \
		grep -q 'elements' && return 0

	local cn_v4_file="/etc/surflare/cn_ipv4.txt"
	local _batch="/tmp/surflare_cn_output_$$.nft"

	# Create the interval set (idempotent)
	nft add set inet surflare cn_output '{ type ipv4_addr; flags interval; }' \
		2>/dev/null || true

	# Batch-load all CIDRs from cn_ipv4.txt
	if [ -f "$cn_v4_file" ]; then
		local _v4_cidrs
		_v4_cidrs=$(_filter_prefixes "$cn_v4_file" 4)
		if [ -n "$_v4_cidrs" ]; then
			{
				printf 'flush set inet surflare cn_output\n'
				printf 'add element inet surflare cn_output { %s }\n' "$_v4_cidrs"
			} > "$_batch"
			nft -f "$_batch" 2>/dev/null || \
				log "WARN: cn_output set load failed"
			rm -f "$_batch"
		else
			log "WARN: ${cn_v4_file} has no valid CIDRs"
			rm -f "$_batch"
			return 0
		fi
	else
		log "WARN: ${cn_v4_file} missing, cn_output will be empty"
		return 0
	fi

	# Insert accept rule at chain head (before catchall).  Dedup: skip if
	# a rule referencing @cn_output already exists.
	nft list chain inet surflare output 2>/dev/null | \
		grep -q 'daddr @cn_output ' && return 0
	nft insert rule inet surflare output \
		ip daddr @cn_output accept \
		2>/dev/null || true
}
# _egress_auth_bump: count "authentication required" errors on the user-path
# socks outbound in the recent proxy log.  During relay token expiry the
# socks outbound fails with auth errors while established connections keep
# working -- a zero-baseline death signature (799 hits during the 2026-09-07
# outage, 0 on healthy days).  Advisory only (logged with the streak, never
# a trigger).  Bounded to the last 2000 lines (~240KB) so a large rotated
# log cannot stall the health check; grep -c always prints a count (0 on
# no match), so no || fallback is needed.
_egress_auth_bump() {
	local _n
	_n=$(tail -n 2000 /var/log/surflare/surflare-proxy.log 2>/dev/null \
		| grep -c 'outbound/socks\[[^]]*\]: authentication required' 2>/dev/null)
	case "${_n:-}" in ''|*[!0-9]*) _n=0 ;; esac
	echo "${_n:-0}"
}

# _check_tunnel_egress: test whether the VPN tunnel can reach external endpoints.
# Tests OUTPUT -> mark 0x1 -> VPN path (locally originated traffic).
# Does NOT test surflare-proxy:10800 tproxy path (port 10800 is a tproxy
# listener, not SOCKS5; localhost connections trigger sing-box loopback reject).
# Returns three levels, because "slow but usable" and "dead" need different
# answers -- rotating away from a degraded-but-working tunnel is the only
# real outage a LAN user experiences (2026-09-08 Washington 503 storm:
# z66 user path 4/4 OK at 5-10s while the old single 8s threshold flapped
# and bought a rotation every 4th flap).
#   0 = healthy  (some target answered within EGRESS_DEGRADED_TIMEOUT)
#   2 = degraded (some target answered, but slower than EGRESS_DEGRADED_TIMEOUT;
#                 logs the enter edge and the leave-to-healthy edge;
#                 leave-to-dead is silent. the streak does not count it)
#   1 = dead     (no target answered within EGRESS_DEAD_TIMEOUT)
# Called after primary health check succeeds to detect the blind spot where
# the tunnel is up but egress is dead.
_check_tunnel_egress() {
	# Uses multiple targets with retry to avoid false positives from
	# transient CDN routing issues (gstatic.com PoP instability observed).
	# Band guard: a misconfigured DEAD < DEGRADED would invert the bands
	# (every degraded reading classified dead).  Clamp instead of trusting.
	# Warn once per watchdog run, not on every probe (this runs each cycle).
	local _dead_t="$EGRESS_DEAD_TIMEOUT"
	if ! _float_lte "$EGRESS_DEGRADED_TIMEOUT" "$_dead_t"; then
		_dead_t="$EGRESS_DEGRADED_TIMEOUT"
		if [ "${_BAND_WARNED:-0}" -ne 1 ]; then
			_BAND_WARNED=1
			log "WARN: EGRESS_DEAD_TIMEOUT < EGRESS_DEGRADED_TIMEOUT, clamping dead band to ${_dead_t}s"
		fi
	fi
	local _targets="https://connectivitycheck.gstatic.com/generate_204 https://ifconfig.me https://icanhazip.com"
	local _attempt _url _code _t _out
	local _best_t=""
	for _attempt in 1 2; do
		for _url in $_targets; do
			_out=$(curl -s --connect-timeout "$_dead_t" --max-time "$_dead_t" \
			       -o /dev/null -w '%{http_code} %{time_total}' \
			       "$_url" 2>/dev/null)
			_code=${_out%% *}
			_t=${_out##* }
			case "$_code" in 200|204)
				case "$_t" in ''|*[!0-9.]*) _t=99 ;; esac
				if [ -z "$_best_t" ] || _float_lte "$_t" "$_best_t"; then
					_best_t=$_t
				fi
				;; esac
		done
		[ -n "$_best_t" ] && break
		[ "$_attempt" -lt 2 ] && sleep 1
	done
	if [ -z "$_best_t" ]; then
		# Drop the slow-band latch so a later healthy probe stays
		# silent (no recovered from a dead window) and a later
		# degraded probe logs a fresh enter.
		_EGRESS_DEGRADED=0
		return 1
	fi
	if _float_lte "$_best_t" "$EGRESS_DEGRADED_TIMEOUT"; then
		if [ "${_EGRESS_DEGRADED:-0}" -eq 1 ]; then
			log "egress recovered: best target ${_best_t}s (was above ${EGRESS_DEGRADED_TIMEOUT}s)"
			_EGRESS_DEGRADED=0
		fi
		return 0
	fi
	if [ "${_EGRESS_DEGRADED:-0}" -ne 1 ]; then
		log "egress degraded: best target ${_best_t}s (threshold ${EGRESS_DEGRADED_TIMEOUT}s)"
		_EGRESS_DEGRADED=1
	fi
	return 2
}

# _float_lte A B: true when float A <= float B.  awk does the comparison;
# a non-numeric A (already defaulted to 99) never passes a numeric B.
_float_lte() {
	awk -v a="$1" -v b="$2" 'BEGIN { exit !(a <= b) }'
}

# check_vpn_health: two-layer check -- local state first, then parallel external probes.
# Returns:
#   "OK"           -- Google 200/30x AND proxy path works
#   "PROXY_BROKEN" -- tunnel OK but surflare-proxy:10800 not forwarding
#   "LOCAL_FAIL"   -- local VPN state lost (process/nftables/routing gone)
#   <country>      -- country probe returned a country code (non-empty)
#   ""             -- all external probes timed out (but local state was OK = transient)
# "CN" is a valid country code return (VPN up but routing via China = broken exit).
#
# Architecture: "first success wins" -- probes run in parallel; results are polled
# every 1s. As soon as any probe produces a usable result, remaining probes are
# killed and the result is returned immediately. This avoids waiting the full
# max-time when at least one probe succeeds quickly.
check_vpn_health() {
	echo 0 > "$DNS_STUCK_FILE" 2>/dev/null || true
	# Check bypass_ipv4 set health: if empty, CN exit detection degrades
	# to ISP IP comparison only (all IPs treated as non-CN by nft set).
	local _bypass_empty=0
	if ! nft list set inet killswitch bypass_ipv4 2>/dev/null | grep -q 'elements'; then
		_bypass_empty=1
		log "WARN: bypass_ipv4 set empty, CN exit detection using ISP IP fallback"
	fi
	# Layer 1: local state -- deterministic, milliseconds, no network dependency
	if ! check_vpn_local_state; then
		echo "LOCAL_FAIL"
		return
	fi

	# Layer 2: parallel external probes -- seven run concurrently, first success wins
	local tmp_g tmp_cf tmp_cf2 tmp_ifc tmp_ich tmp_myip tmp_proxy
	local tmp_gt tmp_cft tmp_cf2t tmp_ifct tmp_icht tmp_myt tmp_proxyt
	local pid_g pid_cf pid_cf2 pid_ifc pid_ich pid_myip pid_proxy
	tmp_g=$(mktemp /tmp/surflare_hc.XXXXXX)
	tmp_cf=$(mktemp /tmp/surflare_hc.XXXXXX)
	tmp_cf2=$(mktemp /tmp/surflare_hc.XXXXXX)
	tmp_ifc=$(mktemp /tmp/surflare_hc.XXXXXX)
	tmp_ich=$(mktemp /tmp/surflare_hc.XXXXXX)
	tmp_myip=$(mktemp /tmp/surflare_hc.XXXXXX)
	tmp_gt=$(mktemp /tmp/surflare_hc.XXXXXX)
	tmp_cft=$(mktemp /tmp/surflare_hc.XXXXXX)
	tmp_cf2t=$(mktemp /tmp/surflare_hc.XXXXXX)
	tmp_ifct=$(mktemp /tmp/surflare_hc.XXXXXX)
	tmp_icht=$(mktemp /tmp/surflare_hc.XXXXXX)
	tmp_myt=$(mktemp /tmp/surflare_hc.XXXXXX)
	tmp_proxy=$(mktemp /tmp/surflare_hc.XXXXXX)
	tmp_proxyt=$(mktemp /tmp/surflare_hc.XXXXXX)
	# Ensure temp files are removed even if this function is interrupted mid-wait.
	# Stored in a global so the main EXIT trap can also clean up on unclean exit.
	_hc_tmp="$tmp_g $tmp_cf $tmp_cf2 $tmp_ifc $tmp_ich $tmp_myip $tmp_proxy $tmp_gt $tmp_cft $tmp_cf2t $tmp_ifct $tmp_icht $tmp_myt $tmp_proxyt"

	# Probe 1: Google -- blocked externally -> 200/30x means VPN is working
	(
		local _raw
		_raw=$(curl -s --connect-timeout 5 --max-time 12 \
		       -o /dev/null \
		       -w '%{http_code}\n%{time_namelookup}:%{time_connect}:%{time_appconnect}:%{time_starttransfer}:%{time_total}' \
		       https://www.google.com 2>/dev/null)
		echo "$_raw" | tail -1 >"$tmp_gt"
		local code
		code=$(echo "$_raw" | head -1)
		case "$code" in 200|301|302) echo "OK" ;; esac
	) >"$tmp_g" 2>/dev/null 9>&- 200>&- &
	pid_g=$!

	# Probe 2: Cloudflare trace via domain (parse loc= field, no rate limit)
	(
		local _body
		_body=$(curl -s --connect-timeout 5 --max-time 12 \
		     -w '\n%{time_namelookup}:%{time_connect}:%{time_appconnect}:%{time_starttransfer}:%{time_total}' \
		     'https://cloudflare.com/cdn-cgi/trace' 2>/dev/null)
		echo "$_body" | tail -1 >"$tmp_cft"
		echo "$_body" | head -n -1 | awk -F= '/^loc=/{print $2}' | tr -d '[:space:]'
	) >"$tmp_cf" 2>/dev/null 9>&- 200>&- &
	pid_cf=$!

	# Probe 3: Cloudflare trace via IP 1.0.0.1 (skips DNS for cloudflare.com,
	# uses a different Cloudflare anycast edge -- may succeed when domain probe fails)
	(
		local _body
		_body=$(curl -s --connect-timeout 5 --max-time 12 \
		     -w '\n%{time_namelookup}:%{time_connect}:%{time_appconnect}:%{time_starttransfer}:%{time_total}' \
		     'https://1.0.0.1/cdn-cgi/trace' 2>/dev/null)
		echo "$_body" | tail -1 >"$tmp_cf2t"
		echo "$_body" | head -n -1 | awk -F= '/^loc=/{print $2}' | tr -d '[:space:]'
	) >"$tmp_cf2" 2>/dev/null 9>&- 200>&- &
	pid_cf2=$!

	# Probe 4: ifconfig.co ISO country code (degrades gracefully on rate limit)
	(
		local _body
		_body=$(curl -s --connect-timeout 5 --max-time 12 \
		     -w '\n%{time_namelookup}:%{time_connect}:%{time_appconnect}:%{time_starttransfer}:%{time_total}' \
		     'https://ifconfig.co/country-iso' 2>/dev/null)
		echo "$_body" | tail -1 >"$tmp_ifct"
		echo "$_body" | head -n -1 | tr -d '[:space:]'
	) >"$tmp_ifc" 2>/dev/null 9>&- 200>&- &
	pid_ifc=$!

	# Probe 5: icanhazip.com (Cloudflare-backed, tiny response -- returns raw IP only).
	# Cannot determine country directly, but a non-empty response from a externally blocked
	# CDN proves the tunnel is routing correctly. Caller uses the IP to infer status.
	(
		local ip _body
		_body=$(curl -s --connect-timeout 5 --max-time 12 \
		     -w '\n%{time_namelookup}:%{time_connect}:%{time_appconnect}:%{time_starttransfer}:%{time_total}' \
		     'https://icanhazip.com' 2>/dev/null)
		echo "$_body" | tail -1 >"$tmp_icht"
		ip=$(echo "$_body" | head -n -1 | tr -d '[:space:]')
		# Validate: must look like an IP (v4 or v6), not an error page
		if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || [[ "$ip" =~ :.*: ]]; then
			echo "IP:${ip}"
		fi
	) >"$tmp_ich" 2>/dev/null 9>&- 200>&- &
	pid_ich=$!

	# Probe 6: myip.wtf (returns raw IP, lightweight)
	(
		local ip _body
		_body=$(curl -s --connect-timeout 5 --max-time 12 \
		     -w '\n%{time_namelookup}:%{time_connect}:%{time_appconnect}:%{time_starttransfer}:%{time_total}' \
		     'https://myip.wtf/text' 2>/dev/null)
		echo "$_body" | tail -1 >"$tmp_myt"
		ip=$(echo "$_body" | head -n -1 | tr -d '[:space:]')
		if [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || [[ "$ip" =~ :.*: ]]; then
			echo "IP:${ip}"
		fi
	) >"$tmp_myip" 2>/dev/null 9>&- 200>&- &
	pid_myip=$!

	# Probe 7: tproxy path -- detects G1 blindspot (tunnel dead but external
	# probes succeed because both endpoints exit in same country).
	# Uses direct curl (no --proxy): traffic flows through OUTPUT chain
	# (inet surflare) -> fwmark 0x1 -> table 100 -> lo -> PREROUTING
	# (inet surflare tproxy to :10800) -> sing-box -> VPN.
	# NOTE: this enters sing-box via surflare's own tproxy rule, not via
	# sw_lan_tproxy (which handles LAN br-lan traffic).  Both share the
	# same sing-box tproxy inbound, so a sing-box outbound failure is
	# detected either way.  The previous SOCKS5 approach was rejected by
	# sing-box's loopback detector (sing-box/sing-box#1688).
	(
		local _raw
		_raw=$(curl -s \
		       --connect-timeout 5 --max-time 10 \
		       -o /dev/null \
		       -w '%{http_code}\n%{time_namelookup}:%{time_connect}:%{time_appconnect}:%{time_starttransfer}:%{time_total}' \
		       https://connectivitycheck.gstatic.com/generate_204 2>/dev/null)
		echo "$_raw" | tail -1 >"$tmp_proxyt"
		local code
		code=$(echo "$_raw" | head -1)
		case "$code" in 204|200) echo "OK" ;; *) echo "FAIL" ;; esac
	) >"$tmp_proxy" 2>/dev/null 9>&- 200>&- &
	pid_proxy=$!

	# --- Early-exit polling loop ---
	# Poll results every 1s. Return as soon as any probe produces a usable result.
	# Maximum wait = max-time (12s), but typically returns in 1-3s when tunnel is healthy.
	#
	# CN deferred confirmation: when a probe returns CN, do not immediately
	# accept it.  Wait up to 3s for other probes to return a non-CN result.
	# Rationale: surflare relay 503 causes sing-box to mark outbound
	# unavailable; new connections (including health probes) get routed
	# direct while existing long-lived connections (chat sessions, etc.) keep
	# working.  A single non-CN probe overrides CN because it proves the
	# tunnel is still forwarding traffic.
	local all_pids="$pid_g $pid_cf $pid_cf2 $pid_ifc $pid_ich $pid_myip"
	local deadline=$((SECONDS + 13))  # 13s absolute deadline (max-time + 1s margin)
	local result=""
	local _cn_candidate=""  # holds "CN" if a probe returned CN
	local _cn_wait_start=0  # SECONDS when CN was first seen

	while [ "$SECONDS" -lt "$deadline" ]; do
		# Check Google first (most reliable external connectivity indicator)
		local r_g
		r_g=$(cat "$tmp_g" 2>/dev/null)
		if [ "$r_g" = "OK" ]; then
			result="OK"
			break
		fi

		# Check country probes (Cloudflare domain, Cloudflare IP, ifconfig.co)
		# A CN verdict here is ambiguous: during reconnect windows (tombstone
		# active, tproxy half-dismantled) these probes leak direct and report
		# the ISP's own country even when the tunnel is alive.  Defer CN like
		# the IP probes below: record it as a candidate, keep polling for a
		# non-CN answer; only confirm CN at deadline (same semantics as
		# _cn_candidate below).  Any non-CN country wins immediately.
		local r_country
		for tmp_file in "$tmp_cf" "$tmp_cf2" "$tmp_ifc"; do
			r_country=$(cat "$tmp_file" 2>/dev/null)
			if [[ "$r_country" =~ ^[A-Z]{2}$ ]]; then
				if [ "$r_country" = "CN" ]; then
					if [ -z "$_cn_candidate" ]; then
						_cn_candidate="CN"
						_cn_wait_start=$SECONDS
					fi
				else
					result="$r_country"
					break 2  # break out of both for and while
				fi
			fi
		done

		# Check IP probes (icanhazip, myip.wtf) -- a valid IP from a CDN
		# proves the tunnel works but does NOT prove the exit country.
		# Cross-check against killswitch bypass_ipv4 (CN ranges): if the
		# exit IP is in a CN range, check ISP IP baseline:
		# - exit IP == ISP IP: tunnel broken (traffic leaked direct) -> "CN"
		# - exit IP != ISP IP: tunnel working but exit in CN -> "TUNNEL_OK"
		local r_ip _bare_ip
		for tmp_file in "$tmp_ich" "$tmp_myip"; do
			r_ip=$(cat "$tmp_file" 2>/dev/null)
			if [ -n "$r_ip" ]; then
				_bare_ip="${r_ip#IP:}"
				if [ "$_bypass_empty" -eq 0 ] && nft get element inet killswitch bypass_ipv4 "{ $_bare_ip }" >/dev/null 2>&1; then
					if [ -n "$ISP_IP" ] && [ "$_bare_ip" != "$ISP_IP" ]; then
						result="TUNNEL_OK"
						break 2
					else
						# CN: defer confirmation, keep polling for non-CN
						if [ -z "$_cn_candidate" ]; then
							_cn_candidate="CN"
							_cn_wait_start=$SECONDS
						fi
					fi
				elif [ "$_bypass_empty" -eq 1 ]; then
					# bypass_ipv4 empty: use ISP IP comparison only
					if [ -n "$ISP_IP" ] && [ "$_bare_ip" != "$ISP_IP" ]; then
						result="TUNNEL_OK"
						break 2
					else
						if [ -z "$_cn_candidate" ]; then
							_cn_candidate="CN"
							_cn_wait_start=$SECONDS
						fi
					fi
				else
					result="TUNNEL_OK"
					break 2
				fi
			fi
		done

		# Probe 7 (tproxy path): if proxy probe returned OK, tunnel works
		local r_proxy
		r_proxy=$(cat "$tmp_proxy" 2>/dev/null)
		if [ "$r_proxy" = "OK" ]; then
			result="TUNNEL_OK"
			break
		fi

		# CN deferred: confirm only after the settle window AND once
		# the google witness has finished (or if google probe process exited).
		# Leaked CN answers land in ~0.3s while a healthy-tunnel google needs
		# 1-3s; confirming CN while google is still in flight kills a
		# slow-but-alive tunnel's testimony.  tmp_gt receives the curl timing
		# line when google finishes; ! kill -0 pid_g guards against SIGKILL/hang.
		# pid_g guard: a failed probe spawn leaves it empty and `kill -0 ""`
		# errors (inverted to true), which would confirm CN with no witness.
		if [ -n "$_cn_candidate" ] && [ $((SECONDS - _cn_wait_start)) -ge 3 ]; then
			if [ -s "$tmp_gt" ]; then
				log "CN deferred confirmed: google witness finished (timing on record)"
				result="$_cn_candidate"
				break
			elif [ -n "$pid_g" ] && ! kill -0 "$pid_g" 2>/dev/null; then
				log "CN deferred confirmed: google probe exited without timing (check OOM/kill)"
				result="$_cn_candidate"
				break
			fi
		fi

		# Check if all probes have already exited (no point polling further)
		local still_running=0
		for pid in $all_pids; do
			if kill -0 "$pid" 2>/dev/null; then
				still_running=1
				break
			fi
		done
		# If all probes exited and we have a CN candidate, confirm immediately
		if [ "$still_running" -eq 0 ]; then
			[ -n "$_cn_candidate" ] && result="$_cn_candidate"
			break
		fi

		# Sleep 1s before next poll (safer than 0.2s for POSIX/busybox compatibility)
		sleep 1
	done

	# Kill remaining probes (some may still be running if we got an early result)
	for pid in $all_pids; do
		kill "$pid" 2>/dev/null
	done
	# shellcheck disable=SC2086
	wait $all_pids 2>/dev/null || true
	# Wait for Probe 7 independently -- excluded from early-exit kill so
	# G1 blindspot detection always has data.
	wait "$pid_proxy" 2>/dev/null || true

	# Final check after wait: a probe may have written between the last poll and exit
	if [ -z "$result" ]; then
		r_g=$(cat "$tmp_g" 2>/dev/null)
		[ "$r_g" = "OK" ] && result="OK"
		if [ -z "$result" ]; then
			for tmp_file in "$tmp_cf" "$tmp_cf2" "$tmp_ifc"; do
				r_country=$(cat "$tmp_file" 2>/dev/null)
				if [[ "$r_country" =~ ^[A-Z]{2}$ ]] && [ "$r_country" != "CN" ]; then
					result="$r_country"
					break
				fi
			done
			# Deferred CN from the polling loop wins only if no non-CN answer
			# landed anywhere (same precedence as the loop itself).
			if [ -z "$result" ] && [ -n "$_cn_candidate" ]; then
				result="$_cn_candidate"
			fi
		fi
		if [ -z "$result" ]; then
			for tmp_file in "$tmp_ich" "$tmp_myip"; do
				r_ip=$(cat "$tmp_file" 2>/dev/null)
				if [ -n "$r_ip" ]; then
					_bare_ip="${r_ip#IP:}"
					if [ "$_bypass_empty" -eq 0 ] && nft get element inet killswitch bypass_ipv4 "{ $_bare_ip }" >/dev/null 2>&1; then
						# IP in CN range: check if tunnel broken or just CN exit
						if [ -n "$ISP_IP" ] && [ "$_bare_ip" != "$ISP_IP" ]; then
							result="TUNNEL_OK"
						else
							result="CN"
						fi
					elif [ "$_bypass_empty" -eq 1 ]; then
						# bypass_ipv4 empty: ISP IP comparison only
						if [ -n "$ISP_IP" ] && [ "$_bare_ip" != "$ISP_IP" ]; then
							result="TUNNEL_OK"
						else
							result="CN"
						fi
					else
						result="TUNNEL_OK"
					fi
					break
				fi
			done
		fi
	fi

	# Diagnostic: classify timeout phase from embedded curl timing
	if [ -z "$result" ]; then
		local _t _label
		local all_tcp_stuck=1  # assume TCP-stuck until proven otherwise
		local has_timing=0 unknown_count=0
		for _t in "$tmp_gt:google" "$tmp_cft:cf-domain" "$tmp_cf2t:cf-ip" \
		          "$tmp_ifct:ifconfig" "$tmp_icht:icanhazip" "$tmp_myt:myip" \
		          "$tmp_proxyt:proxy"; do
			_label="${_t#*:}"
			_t="${_t%%:*}"
			local _timing
			_timing=$(cat "$_t" 2>/dev/null)
			if [ -n "$_timing" ]; then
				has_timing=1
				local _stuck
				_stuck=$(_classify_timeout "$_label" "$_timing")
				[ "$_stuck" != "TCP" ] && all_tcp_stuck=0
				[ "$_stuck" = "unknown" ] && unknown_count=$((unknown_count + 1))
			else
				all_tcp_stuck=0
			fi
		done
		# Known edge: local DNS cache + total WiFi loss can mimic TCP_BLOCK
		# (dns>0 from cache, tcp=0 from no connectivity). Benign: reconnect
		# fails fast, storm protection caps at STORM_MAX attempts.
		if [ "$has_timing" -eq 1 ] && [ "$all_tcp_stuck" -eq 1 ]; then
			result="TCP_BLOCK"
		fi
		echo "$unknown_count" > "$DNS_STUCK_FILE" 2>/dev/null || true
	fi

	# G1 blindspot detection: external probes succeeded (OK/TUNNEL_OK/country)
	# but the proxy probe COMPLETED with a non-OK result -- VPN data path
	# broken despite positive external results.
	# Only override when proxy probe actually finished (non-empty output).
	# An empty tmp_proxy means the probe was killed before completing (early
	# exit from polling loop) -- not evidence of tunnel failure.
	# Probe 7 tests a single target (gstatic.com/generate_204).
	# Probe 7 / N100 egress curl test the router's own OUTPUT path,
	# not LAN tproxy (ct mark 0x100).  A miss here while LAN flows
	# still forward is the 2026-09-04 pattern: log it, do not flip
	# the verdict.  User-path death is tproxy 503 below.
	if [ -n "$result" ] && [ "$result" != "TCP_BLOCK" ] && [ "$result" != "LOCAL_FAIL" ]; then
		local r_proxy
		r_proxy=$(cat "$tmp_proxy" 2>/dev/null)
		if [ -n "$r_proxy" ] && [ "$r_proxy" != "OK" ]; then
			local _g1_egress_rc
			_check_tunnel_egress
			_g1_egress_rc=$?
			case "$_g1_egress_rc" in
				0|2) ;;
				*)
					log "Probe 7/egress missed (primary=${result}); not PROXY_BROKEN without tproxy 503"
					;;
			esac
		fi
	fi

	rm -f "$tmp_g" "$tmp_cf" "$tmp_cf2" "$tmp_ifc" "$tmp_ich" "$tmp_myip" "$tmp_proxy" \
	      "$tmp_gt" "$tmp_cft" "$tmp_cf2t" "$tmp_ifct" "$tmp_icht" "$tmp_myt" "$tmp_proxyt"
	_hc_tmp=""

	# tproxy 503 override.  inbound/tproxy 503 is LAN user-path death.
	# urltest probe 503s in STORM_503_STATE are not.  Missing or stale
	# NODE_HEALTH_FILE fails closed (no override).
	if [ "$result" = "OK" ] || [ "$result" = "TUNNEL_OK" ]; then
		local _tp503=0 _nh_mtime _nh_age _now_ov
		_now_ov=$(date +%s)
		if [ -f "$NODE_HEALTH_FILE" ]; then
			_nh_mtime=$(stat -c %Y "$NODE_HEALTH_FILE" 2>/dev/null || echo 0)
			_nh_age=$(( _now_ov - _nh_mtime ))
			if [ "${_nh_age:-9999}" -le "$NODE_HEALTH_WINDOW" ]; then
				_tp503=$(jq -r '.tproxy.categories.http_503 // 0' "$NODE_HEALTH_FILE" 2>/dev/null || echo 0)
			fi
		fi
		case "${_tp503}" in ''|*[!0-9]*) _tp503=0 ;; esac
		if [ "$_tp503" -ge "$TPROXY_503_ROTATE_THRESHOLD" ]; then
			result="PROXY_BROKEN"
			log "tproxy 503 override (${_tp503} in window) -> PROXY_BROKEN"
		fi
	fi

	if [ -n "$result" ] && [ "$result" != "TCP_BLOCK" ] && \
	   [ "$result" != "LOCAL_FAIL" ] && [ "$result" != "CN" ] && \
	   [ "$result" != "PROXY_BROKEN" ]; then
		# Egress-streak override.  _check_tunnel_egress dials fresh
		# connections through sing-box -- the same user path LAN tproxy
		# rides (ct mark 0x100).  During the 2026-09-07 outage the primary
		# probes stayed OK/TUNNEL_OK/country (mark 0x1, established relay
		# socket) while every egress re-dial failed for 2.4h; the watchdog
		# held "healthy" the whole time.  A single miss stays log-only
		# (the 2026-09-04 guard: transient CDN blips).  N consecutive
		# dead misses within EGRESS_STREAK_WINDOW are user-path death.
		# Degraded (slow-but-usable, exit 2) neither increments nor
		# resets the streak: a degraded tunnel is working for users and
		# must not buy a rotation; a real dead count must not be erased
		# by an intermediate degraded reading (2026-09-08 storm had
		# exactly this alternation).
		local _es_count=0 _es_ts=0 _es_auth=0 _es_now _es_rc
		_es_now=$(date +%s)
		if [ -f "$EGRESS_STREAK_STATE" ]; then
			read -r _es_count _es_ts _es_auth < "$EGRESS_STREAK_STATE" 2>/dev/null || { _es_count=0; _es_ts=0; _es_auth=0; }
		fi
		case "${_es_count:-0}" in ''|*[!0-9]*) _es_count=0 ;; esac
		case "${_es_ts:-0}" in ''|*[!0-9]*) _es_ts=0 ;; esac
		case "${_es_auth:-0}" in ''|*[!0-9]*) _es_auth=0 ;; esac
		# Streak expiry: a streak whose last miss is older than the
		# window is a different event (or a long-quiet tunnel), restart at 1.
		[ "$_es_ts" -gt 0 ] && [ $((_es_now - _es_ts)) -gt "$EGRESS_STREAK_WINDOW" ] && _es_count=0
		_check_tunnel_egress
		_es_rc=$?
		if [ "$_es_rc" -eq 0 ]; then
			printf '0 0 0\n' > "$EGRESS_STREAK_STATE" 2>/dev/null || true
		elif [ "$_es_rc" -eq 2 ]; then
			# Degraded: hold the streak exactly as-is.  Log-only exit;
			# _check_tunnel_egress already logged the latency.
			:
		else
			_es_count=$((_es_count + 1))
			_es_auth=$(_egress_auth_bump)
			printf '%s %s %s\n' "$_es_count" "$_es_now" "$_es_auth" > "$EGRESS_STREAK_STATE" 2>/dev/null || true
			log "Tunnel egress check failed (primary=${result}); streak ${_es_count}/${EGRESS_STREAK_THRESHOLD}"
			if [ "$_es_count" -ge "$EGRESS_STREAK_THRESHOLD" ]; then
				result="PROXY_BROKEN"
				log "egress streak override (${_es_count} consecutive, auth=${_es_auth}) -> PROXY_BROKEN"
			fi
		fi
	fi

	echo "$result"
}

wait_for_exit() {
	local name="$1" i=0
	while _proc_alive "$name" >/dev/null 2>&1 && [ "$i" -lt "$PROCESS_EXIT_TIMEOUT" ]; do
		sleep 1
		i=$((i + 1))
	done
	if _proc_alive "$name" >/dev/null 2>&1; then
		log "Process ${name} did not exit after SIGTERM, sending SIGKILL (nftables rules may be orphaned if this is surflare)"
		killall -KILL "$name" 2>/dev/null
	fi
}

# _classify_auth_error: classify surflare login stderr into error categories.
# Returns via stdout: "fatal" (do not retry), "retryable" (network/timeout), or "" (unknown).
# Fatal errors: rate limiting (HTTP 429), invalid credentials, subscription expired, device limit.
AUTH_STDERR_FILE="/tmp/surflare_auth_stderr.log"
_classify_auth_error() {
	local errfile="${1:-$AUTH_STDERR_FILE}"
	[ -f "$errfile" ] || return
	local err
	err=$(cat "$errfile" 2>/dev/null)
	[ -z "$err" ] && echo "retryable" && return  # empty stderr = likely timeout
	case "$err" in
		*"Too Many Requests"*|*"HTTP"*"429"*|*"429"*"Too Many"*|*"rate limit"*|*"Rate Limit"*)
			log "AUTH_FATAL: rate-limited by server (HTTP 429)"
			echo "fatal" ;;
		*"invalid username"*|*"invalid password"*|*"Invalid credentials"*|*"authentication failed"*)
			log "AUTH_FATAL: invalid credentials"
			echo "fatal" ;;
		*"Subscription expired"*|*"subscription expired"*)
			log "AUTH_FATAL: subscription expired"
			echo "fatal" ;;
		*"Device limit"*|*"device limit"*)
			log "AUTH_FATAL: device limit reached"
			echo "fatal" ;;
		*"Account check failed"*|*"账户检查失败"*)
			log "AUTH_FATAL: account check failed (server-side)"
			echo "fatal" ;;
		*)
			echo "retryable" ;;
	esac
}

# refresh_auth: refresh surflare auth token using stored credentials.
# Two credential paths, tried in order:
#   1. systemd-creds (laptop): SURFLARE_EMAIL env + CREDENTIALS_DIRECTORY
#      file.  Uses expect(1) heredoc (password via stdin, not argv).
#   2. credential file (router/procd): /etc/surflare/credentials with
#      email=... and password=... lines (chmod 600 enforced).  Uses
#      sexpect(1) -env (password via env var, not argv).
# Both paths deliver the password via PTY without exposing it in
# /proc/<pid>/cmdline.  Never falls back to surflare login -p.
refresh_auth() {
	local email="" password="" _cred_source=""

	# Path 1: systemd-creds (laptop)
	if [ -n "${SURFLARE_EMAIL:-}" ] && [ -n "${CREDENTIALS_DIRECTORY:-}" ] \
	   && [ -f "${CREDENTIALS_DIRECTORY}/surflare_password" ]; then
		email="$SURFLARE_EMAIL"
		password=$(cat "$CREDENTIALS_DIRECTORY/surflare_password")
		_cred_source="systemd-creds"
	fi

	# Path 2: credential file (router/procd)
	if [ -z "$password" ] && [ -f /etc/surflare/credentials ]; then
		# Permission check: refuse world-readable credential files
		local _perms
		_perms=$(stat -c %a /etc/surflare/credentials 2>/dev/null) || true
		if [ -n "$_perms" ] && [ "$_perms" != "600" ] && [ "$_perms" != "400" ]; then
			log "WARN: /etc/surflare/credentials has mode $_perms (expected 600); refusing to read"
			return 2
		fi
		# -m1: only first match (reject duplicates); tr -d '\r': strip CRLF
		email=$(grep -m1 '^email=' /etc/surflare/credentials | cut -d= -f2- | tr -d '\r')
		password=$(grep -m1 '^password=' /etc/surflare/credentials | cut -d= -f2- | tr -d '\r')
		_cred_source="credential-file"
	fi

	# No credentials found on either path
	if [ -z "$email" ] || [ -z "$password" ]; then
		[ -f /etc/surflare/credentials ] && \
			log "WARN: /etc/surflare/credentials exists but email= or password= is missing"
		unset password 2>/dev/null
		return 2
	fi
	# Validate email format (reject shell metacharacters)
	if ! echo "$email" | grep -qE "^[a-zA-Z0-9._%+-]+@[a-zA-Z0-9.-]+$"; then
		log "WARN: invalid email format, rejecting"
		unset password 2>/dev/null
		return 2
	fi

	local i=0 rc=1 _backoff="$LOGIN_RETRY_DELAY" _err_class=""
	rm -f "$AUTH_STDERR_FILE"
	while [ "$i" -lt "$LOGIN_RETRIES" ]; do
		if command -v expect >/dev/null 2>&1; then
			# expect (laptop): PTY-based login via Tcl heredoc.
			# stdout suppressed; stderr captured for error classification.
			if timeout 30 expect <<EXPECT_EOF >/dev/null 2>"$AUTH_STDERR_FILE"
set timeout 15
log_user 0
spawn surflare login -u {${email}}
expect {
    {Password:} {}
    timeout {exit 1}
    eof {exit 1}
}
send -- {${password}}
send "\r"
expect {
    eof {
        lassign [wait] pid spawnid os_error value
        exit \$value
    }
    timeout { exit 1 }
}
EXPECT_EOF
			then
				rc=0
			fi
		elif command -v sexpect >/dev/null 2>&1; then
			# sexpect (router): PTY-based login.  Password delivered via
			# -env (reads from env var, never in /proc cmdline).  Socket
			# path via mktemp to avoid TOCTOU; trap ensures cleanup on
			# SIGTERM during the auth window.
			local _sock
			_sock=$(mktemp /tmp/.surflare_auth.XXXXXX)
			rm -f "$_sock"  # mktemp creates the file; sexpect needs the path free
			export _SURFLARE_AUTH_PW="$password"
			# stderr from surflare login captured to AUTH_STDERR_FILE for error classification.
			# sexpect stderr (control messages) suppressed; spawned process stderr captured.
			if timeout 30 sh -c "
				sexpect -s '$_sock' spawn -t 10 timeout 20 surflare login -u '$email' >/dev/null 2>&1
				sexpect -s '$_sock' expect -t 15 'Password:' >/dev/null 2>&1 || exit 1
				sexpect -s '$_sock' send -env _SURFLARE_AUTH_PW -enter >/dev/null 2>&1
				sexpect -s '$_sock' wait >/dev/null 2>&1
			" 2>"$AUTH_STDERR_FILE"; then
				rc=0
			fi
			unset _SURFLARE_AUTH_PW
			rm -f "$_sock"
		else
			log "WARN: neither expect nor sexpect installed; cannot refresh auth"
			unset password
			return 2
		fi
		if [ "$rc" -eq 0 ]; then
			rm -f "$AUTH_STDERR_FILE"
			log "Auth token refreshed (attempt $((i + 1))/${LOGIN_RETRIES})"
			break
		fi
		# Classify error from stderr to decide retry strategy
		_err_class=$(_classify_auth_error "$AUTH_STDERR_FILE")
		if [ "$_err_class" = "fatal" ]; then
			log "Auth attempt $((i + 1))/${LOGIN_RETRIES}: fatal error, not retrying"
			rc=2
			break
		fi
		i=$((i + 1))
		if [ "$i" -lt "$LOGIN_RETRIES" ]; then
			sleep "$_backoff"
			_backoff=$((_backoff * 2))
			[ "$_backoff" -gt 60 ] && _backoff=60
		fi
	done
	unset password
	if [ "$rc" -eq 1 ]; then
		log "Auth token refresh failed after ${LOGIN_RETRIES} attempts (retryable)"
	elif [ "$rc" -eq 2 ]; then
		log "Auth token refresh failed: fatal error (see ${AUTH_STDERR_FILE})"
	fi
	return "$rc"
}

# _update_server_endpoint: capture VPN relay IPs from surflare-proxy sockets.
# In rule mode, sing-box has 4 types of outbound connections (relay, transit,
# DNS resolvers, proxied traffic) but only relay/transit should be captured.
# Filter: count connections per peer IP, keep only IPs with >= MIN_RELAY_CONNS.
# Relay has 47-89 connections (persistent tunnel), transit has 6-12; DNS and
# proxied traffic have 1-3 (ephemeral).  Called after confirmed-healthy reconnect.
_update_server_endpoint() {
	local ips
	# Merge TCP + UDP raw IPs first, then count per IP across both protocols,
	# then filter by MIN_RELAY_CONNS.  This ensures an IP with 1 TCP + 1 UDP
	# connection (total 2) is correctly counted as 2, not filtered by each
	# protocol independently.
	# ss format (N100 iproute2-tiny): Recv-Q($1) Send-Q($2) Local($3) Peer($4) Process($5)
	# Both -tnp and -unp use the same 5-field layout on this platform.
	ips=$({
		ss -tnp state established 2>/dev/null \
			| awk '/surflare/{split($4,a,":");ip=a[1];
			        if (ip ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ &&
			            ip !~ /^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.|127\.)/ &&
			            ip !~ /^(223\.(5\.5\.5|6\.6\.6)|120\.53\.53\.53|119\.29\.29\.29|180\.76\.76\.76|1\.(0\.0\.1|1\.1\.1|12\.12\.12)|8\.8\.(4\.4|8\.8)|114\.114\.(114\.114|115\.115)|208\.67\.(220\.220|222\.222))$/) print ip}'
		ss -unp 2>/dev/null \
			| awk '/surflare/{split($4,a,":");ip=a[1];
			        if (ip ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ &&
			            ip !~ /^(10\.|172\.(1[6-9]|2[0-9]|3[01])\.|192\.168\.|127\.)/ &&
			            ip !~ /^(223\.(5\.5\.5|6\.6\.6)|120\.53\.53\.53|119\.29\.29\.29|180\.76\.76\.76|1\.(0\.0\.1|1\.1\.1|12\.12\.12)|8\.8\.(4\.4|8\.8)|114\.114\.(114\.114|115\.115)|208\.67\.(220\.220|222\.222))$/) print ip}'
	} | sort | uniq -c | sort -rn \
	  | awk -v min="$MIN_RELAY_CONNS" '$1 >= min {print $2}' \
	  | tr '\n' ' ' | sed 's/[[:space:]]*$//')
	_diag_server_ips="$ips"
	_diag_connect_time=$(date +%s)
	[ -n "$ips" ] && log "Diag: server endpoints=${ips}"
}

# _diagnose_tunnel_failure: called when TCP_BLOCK is detected.
# Captures 3s of traffic on the PHYSICAL interface for ALL surflare server IPs
# and logs a verdict distinguishing three root causes:
#
#   bidirectional -> SERVER_APP_FAILURE  (physical layer OK, server not forwarding)
#   one_way       -> UPSTREAM_UNREACHABLE  (outbound sent, nothing returned at all)
#   proxy_silent  -> LOCAL_PROXY_DEAD    (surflare-proxy not generating traffic)
#
# ICMP ping is intentionally omitted: surflare servers block ICMP, so ping
# always times out regardless of server health, making it useless as a probe.
_diagnose_tunnel_failure() {
	local now lifetime first_ip phys_if local_ip filter
	now=$(date +%s)
	lifetime=$(( now - _diag_connect_time ))

	if [ -z "$_diag_server_ips" ]; then
		log "Diag: no server IPs captured, skipping probes"
		return
	fi

	first_ip="${_diag_server_ips%% *}"

	# ip route get output: "X.X.X.X via GW dev IF src LOCAL_IP uid UID"
	# Extract both phys_if and local_ip from one call -- handles any private
	# network range (10.x, 172.16-31.x, 192.168.x) without hardcoded subnets.
	local route_info
	route_info=$(ip route get "$first_ip" 2>/dev/null)
	phys_if=$(echo "$route_info" | awk '/dev/{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1);exit}}')
	local_ip=$(echo "$route_info" | awk '/src/{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1);exit}}')
	[ -z "$phys_if" ] && phys_if="$WIFI_INTERFACE"
	if [ -z "$local_ip" ]; then
		log "Diag: cannot determine local IP for ${phys_if:-unknown}, skipping probes"
		return
	fi

	log "Diag: lifetime=${lifetime}s servers=${_diag_server_ips} if=${phys_if} local=${local_ip}"

	# Build tcpdump filter covering all server IPs: "host IP1 or host IP2 ..."
	filter=$(echo "$_diag_server_ips" | tr ' ' '\n' | grep -v '^$' \
		| awk '{printf "%shost %s",(NR>1?" or ":""),$0}')

	# Probe: 3s physical NIC capture filtered to all surflare server IPs
	find /tmp -name 'surflare_phys_*.pcap' -mmin +30 -delete 2>/dev/null || true
	local pcap
	pcap="/tmp/surflare_phys_$(date +%Y%m%d_%H%M%S).pcap"
	tcpdump -i "$phys_if" -nn -w "$pcap" "$filter" 2>/dev/null 9>&- 200>&- &
	local td_pid=$!
	# Verify tcpdump started successfully
	if ! kill -0 "$td_pid" 2>/dev/null; then
		log "WARN: tcpdump failed to start on $phys_if"
		return 0
	fi
	sleep 3
	kill "$td_pid" 2>/dev/null; wait "$td_pid" 2>/dev/null

	local out_pkts=0 in_pkts=0
	if [ -f "$pcap" ]; then
		out_pkts=$(tcpdump -r "$pcap" -nn "src $local_ip and (${filter})" 2>/dev/null | wc -l)
		in_pkts=$(tcpdump -r "$pcap" -nn "(${filter}) and dst $local_ip" 2>/dev/null | wc -l)
	fi
	log "Diag: phys_capture out=${out_pkts} in=${in_pkts} pcap=${pcap}"

	local conclusion
	local syn_out=0 syn_ack=0 sack_total=0 rst_in=0 sack_pct=0
	if [ "$out_pkts" -gt 0 ] && [ "$in_pkts" -eq 0 ]; then
		conclusion="UPSTREAM_UNREACHABLE -- outbound sent, nothing returned at physical layer"
	elif [ "$out_pkts" -eq 0 ]; then
		conclusion="LOCAL_PROXY_DEAD -- surflare-proxy not generating tunnel traffic"
	else
		syn_out=$(tcpdump -r "$pcap" -nn \
			"src $local_ip and tcp[tcpflags] & (tcp-syn|tcp-ack) == tcp-syn" \
			2>/dev/null | wc -l)
		syn_ack=$(tcpdump -r "$pcap" -nn \
			"dst $local_ip and tcp[tcpflags] & (tcp-syn|tcp-ack) == (tcp-syn|tcp-ack)" \
			2>/dev/null | wc -l)
		sack_total=$(tcpdump -r "$pcap" -nn 2>/dev/null \
			| grep -cE 'sack [0-9]' || true)
		rst_in=$(tcpdump -r "$pcap" -nn \
			"dst $local_ip and tcp[tcpflags] & tcp-rst != 0" \
			2>/dev/null | wc -l)
		local total_pkts=$(( out_pkts + in_pkts ))
		[ "$total_pkts" -gt 0 ] && sack_pct=$(( sack_total * 100 / total_pkts ))
		log "Diag: syn_out=${syn_out} syn_ack=${syn_ack} sack=${sack_total}/${total_pkts}(${sack_pct}%) rst=${rst_in}"

		if [ "$syn_out" -gt 0 ] && [ $(( syn_ack * 2 )) -lt "$syn_out" ]; then
			if [ "$rst_in" -gt 0 ]; then
				conclusion="SERVER_REFUSED -- syn=${syn_ack}/${syn_out} rst=${rst_in} server responding with RST"
			elif [ "$sack_pct" -gt "$DIAG_SACK_THRESHOLD" ]; then
				conclusion="TRANSIT_DEGRADATION -- syn=${syn_ack}/${syn_out} sack=${sack_pct}% link quality collapse"
			else
				conclusion="TARGETED_SYN_BLOCK -- syn=${syn_ack}/${syn_out} sack=${sack_pct}% targeted SYN blocking"
			fi
		elif [ "$sack_pct" -gt "$DIAG_SACK_THRESHOLD" ]; then
			conclusion="TRANSIT_DEGRADATION -- syn=${syn_ack}/${syn_out} sack=${sack_pct}% high packet loss on active streams"
		else
			conclusion="SERVER_APP_FAILURE -- syn=${syn_ack}/${syn_out} sack=${sack_pct}% server not forwarding"
		fi
	fi
	_diag_conclusion="${conclusion%% --*}"
	_diag_out="$out_pkts"
	_diag_in="$in_pkts"
	_diag_syn_out="$syn_out"
	_diag_syn_ack="$syn_ack"
	_diag_sack_pct="$sack_pct"
	_diag_rst_in="$rst_in"
	log "Diag: CONCLUSION=${conclusion}"
	# Grant transit grace when diagnosis proves transit is healthy.
	# SERVER_APP_FAILURE = bidirectional traffic with healthy SYN-ACK ratio,
	# meaning physical layer and transit are working; only the server app is
	# broken.  Reprobe (which tests transit candidates) is wasted in this case.
	if [ "$_diag_conclusion" = "SERVER_APP_FAILURE" ]; then
		_transit_grace_ts=$(date +%s)
		log "Diag: transit grace granted (SERVER_APP_FAILURE confirms transit healthy)"
	fi
}

# _backfill_session_identity: an adopted tunnel (proxy outlived this
# watchdog) never passes through _record_connect, so _sess_node/_sess_exit
# stay empty and every STATS line prints node=? exit=? for the whole
# uptime even though the live node is known.  _active_node is kept
# reconciled with `surflare status` Server: by
# _reconcile_rotation_with_live_session, so it is as truthful as the
# reconnect path's record.  Fill the identity once, on the first healthy
# tick.  _sess_connect_s is deliberately NOT set: the dwell gate reads 0
# as an ancient session, which matches the adopt reality (the tunnel
# predates this watchdog) and keeps rotation semantics unchanged.
_backfill_session_identity() {
	local health="$1"
	[ -z "$_sess_node" ] || return 0
	_sess_node="$_active_node"
	case "$health" in
		OK|TUNNEL_OK) _sess_exit="?" ;;
		*) _sess_exit="$health" ;;
	esac
	log "Session identity backfilled from live session: node=${_sess_node} exit=${_sess_exit}"
}

# _record_connect: call after every confirmed-healthy reconnect.
# Captures the transit node that was actually used, updates session state.
_record_connect() {
	local node="$1" exit_country="$2" now _dwell_tmp
	_exit_country_blocked=0  # reset every call to prevent stale flag
	# Normalize health-check codes that are not ISO country codes
	case "$exit_country" in
		OK|TUNNEL_OK) exit_country="?" ;;
	esac
	# Enforce allowed exit countries (US/PR/CA)
	if [ "${#exit_country}" -eq 2 ] && [ "$exit_country" != "?" ]; then
		case "$exit_country" in
			US|PR|CA) ;;
			*) _exit_country_blocked=1
			   log "EXIT_COUNTRY_BLOCKED: exit=$exit_country, expected US/PR/CA"
			   ;;
		esac
	fi
	now=$(date +%s)
	_sess_prev_node="$_sess_node"
	_sess_prev_s=$(( _sess_connect_s > 0 ? now - _sess_connect_s : 0 ))
	_sess_node="$node"
	_sess_exit="$exit_country"
	_sess_connect_s="$now"
	_diag_conclusion=""
	_diag_out=0
	_diag_in=0
	_diag_syn_out=0
	_diag_syn_ack=0
	_diag_sack_pct=0
	_diag_rst_in=0
	# Read the transit written by connect_vpn for every connection (not just after reprobe)
	_sess_transit=$(cat /run/surflare_last_transit 2>/dev/null || echo "unknown")
	log "Session: node=${_sess_node} transit=${_sess_transit} exit=${_sess_exit} prev=${_sess_prev_node:-none}(${_sess_prev_s}s)"
	# Dwell history feeds the dwell-storm gate: keep the last
	# STORM_DWELL_SESSIONS session lifetimes, newest last. If the append
	# fails (/run full), the gate freezes at its last verdict -- surface
	# that once per connect rather than silently.
	if [ "$_sess_prev_s" -gt 0 ]; then
		if ! echo "$_sess_prev_s" >> "$DWELL_HISTORY" 2>/dev/null; then
			log "Dwell history write failed (${DWELL_HISTORY}), storm gate state frozen"
		elif _dwell_tmp=$(mktemp "${DWELL_HISTORY}.tmp.XXXXXX" 2>/dev/null) && tail -n "$STORM_DWELL_SESSIONS" "$DWELL_HISTORY" > "$_dwell_tmp" 2>/dev/null; then
			if ! mv -f "$_dwell_tmp" "$DWELL_HISTORY" 2>/dev/null; then
				# A persistent mv failure would let the ring grow
				# unbounded (wc -l scans it every loop); drop it --
				# same fail-open reset as the trim-failure path.
				rm -f "$DWELL_HISTORY" "$_dwell_tmp" 2>/dev/null
				log "Dwell history trim move failed, ring reset (storm gate open)"
			fi
		else
			# Trim failed (mktemp, tail, or temp write): drop the
			# ring and any temp leftovers entirely (fail open, no
			# storm) rather than keep an unbounded file. The next
			# append recreates it.
			rm -f "$DWELL_HISTORY" "${DWELL_HISTORY}".tmp.* 2>/dev/null
			log "Dwell history trim failed, storm gate opened"
		fi
	fi
	if [ "$_sess_prev_s" -gt 0 ] && [ "$_sess_prev_s" -lt 300 ]; then
		log "NODE_DEGRADED: ${_sess_prev_node} survived ${_sess_prev_s}s (threshold 300s)"
		_stats_degraded="${_stats_degraded:+$_stats_degraded }${_sess_prev_node}"
	fi
}

# _report_stats: aggregate operational stats to dmesg.
# Called every STATS_REPORT_INTERVAL (6h) from main loop, and on SIGUSR1.
_report_stats() {
	local _now _uptime_s _uptime_h _s503_count
	_now=$(date +%s)
	_uptime_s=$((_now - _stats_start_ts))
	_uptime_h=$((_uptime_s / 3600))
	_s503_count=0
	if [ -f "$STORM_503_STATE" ]; then
		read -r _s503_count _ _ < "$STORM_503_STATE" 2>/dev/null || _s503_count=0
	fi
	# node comes from _active_node, which _reconcile realigns to the
	# live Server: line every tick.  _sess_node is written once, at
	# session start, and a pin-back moves the tunnel without a
	# reconnect, so it keeps naming the city the session began on.
	log "STATS: up=${_uptime_h}h reconn=${_stats_reconnects} rot=${_stats_rotations} 503=${_s503_count} degraded=${_stats_degraded:-none} node=${_active_node:-?} exit=${_sess_exit:-?}"
	_stats_degraded=""
	_stats_last_report=$_now
}

# _record_disconnect: call after _diagnose_tunnel_failure when TCP_BLOCK fires.
# Appends one JSON line to EVENT_LOG for pattern analysis.
_record_disconnect() {
	[ "$_sess_connect_s" -eq 0 ] && return
	local now lifetime _san_node _san_transit _san_exit
	now=$(date +%s)
	# Sanitize session vars for JSON (strip quotes/backslashes)
	# shellcheck disable=SC1003  # backslash is literal inside single quotes
	_san_node=$(echo "${_sess_node:-?}" | tr -d '"\')
	# shellcheck disable=SC1003
	_san_transit=$(echo "${_sess_transit:-?}" | tr -d '"\')
	# shellcheck disable=SC1003
	_san_exit=$(echo "${_sess_exit:-?}" | tr -d '"\')
	lifetime=$(( now - _sess_connect_s ))
	[ ! -f "$EVENT_LOG" ] && install -m 644 /dev/null "$EVENT_LOG" 2>/dev/null || true
	printf '{"ts":"%s","node":"%s","lifetime_s":%d,"transit":"%s","exit":"%s","prev_node":"%s","prev_s":%d,"hour":%d,"diag":"%s","out":%d,"in":%d,"syn_out":%d,"syn_ack":%d,"sack_pct":%d,"rst_in":%d}\n' \
		"$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
		"$_san_node" "$lifetime" \
		"$_san_transit" \
		"$_san_exit" \
		"${_sess_prev_node:-none}" "$_sess_prev_s" \
		"$((10#$(date +%H)))" \
		"${_diag_conclusion:-no_diag}" \
		"$_diag_out" "$_diag_in" \
		"$_diag_syn_out" "$_diag_syn_ack" \
		"$_diag_sack_pct" "$_diag_rst_in" \
		>> "$EVENT_LOG" 2>/dev/null || true
	log "Event recorded: node=${_sess_node} lifetime=${lifetime}s transit=${_sess_transit:-?}"
}

# _detect_blocked_domains: identify domains blocked by GFW.
# Called after TCP_BLOCK confirmed (tunnel broken, local network OK).
# conntrack SYN_SENT to port 443 finds stuck handshakes; dnsmasq reply
# log maps IPs to domains; cn_domain_ips nft set filters CN-bypassed IPs.
# Advisory only -- logs CANDIDATE_INJECT, never modifies INJECT_DOMAINS.
_detect_blocked_domains() {
	[ "$PLATFORM" = "router" ] || return 0
	command -v conntrack >/dev/null 2>&1 || \
		{ log "WARN: conntrack not installed, domain detection skipped"; return 0; }

	local _ip _domain _dns_log _now _last_detect _proxy_config

	# Rate-limit: 5-minute cooldown
	_now=$(date +%s)
	_last_detect=$(cat /run/surflare_last_domain_detect 2>/dev/null || echo 0)
	if [ $((_now - _last_detect)) -lt 300 ]; then
		return 0
	fi
	echo "$_now" > /run/surflare_last_domain_detect

	# Cache dnsmasq log to temp file (single logread call, not per-IP)
	_dns_log="/tmp/.surflare_dns_$$"
	_proxy_config="/tmp/.surflare_proxy_cfg_$$"
	trap 'rm -f "$_dns_log" "$_proxy_config"' RETURN
	logread 2>/dev/null > "$_dns_log"
	[ -s "$_dns_log" ] || return 0

	# Cache sing-box proxy config for domain matching
	# Primary: admin API (runtime config, may not be configured)
	# Fallback: wrapper pre-patch snapshot (stale but contains full rule set)
	if ! curl -sf --max-time 3 "http://127.0.0.1:9090/configs" \
		-o "$_proxy_config" 2>/dev/null || [ ! -s "$_proxy_config" ]; then
		cp /tmp/singbox-config-dump.json "$_proxy_config" 2>/dev/null || true
	fi

	# conntrack: SYN_SENT to port 443 = stuck TCP handshake
	conntrack -L -p tcp --dport 443 --state SYN_SENT 2>/dev/null | \
		grep -o 'dst=[0-9.]*' | sed 's/dst=//' | sort -u | head -20 | \
		while IFS= read -r _ip; do
		[ -n "$_ip" ] || continue

		# Step 1: Reverse lookup FIRST (must be before cn_domain_ips check)
		# logread format: "<timestamp> <host> dnsmasq[<pid>]: reply <domain> is <ip>"
		# $ anchor prevents 1.2.3.4 matching 1.2.3.40
		_domain=$(grep "reply.* is ${_ip}$" "$_dns_log" | tail -1 | \
			sed -n 's/.*reply \([^ ]*\) is .*/\1/p')
		[ -z "$_domain" ] && _domain="unknown"

		# Step 2: Skip if in cn_domain_ips (CN bypass, allowed direct)
		# nft get element (NOT grep -- cn_domain_ips is interval set)
		nft get element inet sw_lan_tproxy cn_domain_ips \
			"{ $_ip }" >/dev/null 2>&1 && continue

		# Step 3: Skip if domain is in cached proxy config
		# KNOWN LIMITATION: grep on full config may match dns.server entries
		# (false negative). Acceptable for advisory output.
		if [ "$_domain" != "unknown" ] && [ -s "$_proxy_config" ]; then
			grep -q "\"$_domain\"" "$_proxy_config" && continue
		fi

		log "CANDIDATE_INJECT: ${_domain} (${_ip}) -- TCP stuck on direct route"
	done
}

# _export_diag_state: write structured JSON diagnostic snapshot.
# Called on health failures, every STATS_REPORT_INTERVAL, and on SIGUSR1 (deferred).
# $1 = health result string (OK, CN, LOCAL_FAIL, TCP_BLOCK, PROXY_BROKEN)
_export_diag_state() {
	local _health="${1:-unknown}"
	local _now _uptime_s _s503_count _err_count
	local _ct_count _ct_max _ct_pct
	local _fd_count=0 _fd_limit=0 _fd_pct=0 _pid
	local _proxy_alive=false
	local _nft_sw _nft_ks _nft_moat
	local _san_node _san_exit _san_transit _san_health
	local _diag_file="/var/log/surflare/diag_state.json"

	_now=$(date +%s)
	_uptime_s=$((_now - _stats_start_ts))

	# Independent fd reading (not dependent on observability probes' local vars)
	# tail -1 matches existing pattern (line 357) in case of multiple PIDs
	_pid=$(_pids_by_comm surflare-proxy | tail -1)
	if [ -n "$_pid" ]; then
		# shellcheck disable=SC2012
		_fd_count=$(ls "/proc/$_pid/fd" 2>/dev/null | wc -l)
		_fd_limit=$(awk '/Max open files/{print $4}' "/proc/$_pid/limits" 2>/dev/null)
		_fd_limit=${_fd_limit:-65535}
		[ "${_fd_limit:-0}" -gt 0 ] 2>/dev/null && \
			_fd_pct=$((_fd_count * 100 / _fd_limit))
		_proxy_alive=true
	fi

	# Read 503 state (3 fields: count first_epoch last_epoch)
	_s503_count=0
	if [ -f "$STORM_503_STATE" ]; then
		read -r _s503_count _ _ < "$STORM_503_STATE" 2>/dev/null || _s503_count=0
	fi

	# Read proxy error rate (2 fields: count epoch)
	# Plan 02-01 must be merged first; without it, file absent -> _err_count=0
	_err_count=0
	if [ -f "${PROXY_ERR_STATE:-/run/surflare_proxy_err_count}" ]; then
		read -r _err_count _ < \
			"${PROXY_ERR_STATE:-/run/surflare_proxy_err_count}" 2>/dev/null || _err_count=0
	fi

	# Conntrack (guard against empty/nonexistent files, same as Probe 7)
	_ct_count=$(cat /proc/sys/net/netfilter/nf_conntrack_count 2>/dev/null || echo 0)
	_ct_max=$(cat /proc/sys/net/netfilter/nf_conntrack_max 2>/dev/null || echo 1)
	_ct_max=${_ct_max:-1}  # prevent division by zero if file empty
	if [ "${_ct_max:-0}" -gt 0 ] 2>/dev/null && [ -n "$_ct_count" ]; then
		_ct_pct=$((_ct_count * 100 / _ct_max))
	else
		_ct_pct=0
	fi

	# nft tables (PLATFORM=router only)
	if [ "$PLATFORM" = "router" ]; then
		nft list table inet sw_lan_tproxy >/dev/null 2>&1 && _nft_sw=true || _nft_sw=false
		nft list table inet killswitch >/dev/null 2>&1 && _nft_ks=true || _nft_ks=false
		nft list table inet surflare_moat >/dev/null 2>&1 && _nft_moat=true || _nft_moat=false
	else
		_nft_sw=false; _nft_ks=false; _nft_moat=false
	fi

	# Sanitize node/exit/transit (same as _record_disconnect)
	# shellcheck disable=SC1003
	_san_node=$(echo "${_sess_node:-?}" | tr -d '"\')
	# shellcheck disable=SC1003
	_san_exit=$(echo "${_sess_exit:-?}" | tr -d '"\')
	# shellcheck disable=SC1003
	_san_transit=$(echo "${_sess_transit:-?}" | tr -d '"\')
	# shellcheck disable=SC1003
	_san_health=$(echo "$_health" | tr -d '"\')

	# Write JSON
	mkdir -p "$(dirname "$_diag_file")" 2>/dev/null
	printf '{"ts":"%s","uptime_s":%d,"proxy":{"alive":%s,"pid":%d},"fd":{"count":%d,"limit":%d,"pct":%d},"conntrack":{"count":%d,"max":%d,"pct":%d},"nftables":{"sw_lan_tproxy":%s,"killswitch":%s,"surflare_moat":%s},"vpn":{"node":"%s","exit":"%s","transit":"%s","health":"%s"},"stats":{"reconnects":%d,"rotations":%d,"503s":%d,"proxy_errors":%d,"degraded":"%s"}}\n' \
		"$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
		"$_uptime_s" \
		"$_proxy_alive" "${_pid:-0}" \
		"$_fd_count" "$_fd_limit" "$_fd_pct" \
		"$_ct_count" "$_ct_max" "$_ct_pct" \
		"$_nft_sw" "$_nft_ks" "$_nft_moat" \
		"$_san_node" "$_san_exit" "$_san_transit" \
		"$_san_health" \
		"${_stats_reconnects:-0}" "${_stats_rotations:-0}" \
		"$_s503_count" "${_err_count:-0}" \
		"${_stats_degraded:-none}" \
		> "$_diag_file" 2>/dev/null || \
		{ log "WARN: diag state export failed"; return 1; }
	log "diag_state.json updated ($(wc -c < "$_diag_file" 2>/dev/null || echo 0) bytes)"
}

# _run_advisory_diagnosis: rule engine mapping signals to diagnosis.
#
# ADVISORY ONLY -- this function MUST NOT:
#   - Execute nft commands
#   - Modify INJECT_DOMAINS or surflare-proxy config
#   - Restart any service
#   - Change routing or firewall rules
#
# It reads diagnostic data and writes a structured JSON report.
# Violation of advisory-only is a P0 bug.
_run_advisory_diagnosis() {
	local _health="${1:-unknown}"
	local _auth_expired="${3:-0}"
	local _diag="${2:-}"
	local _diag_file="/var/log/surflare/diagnosis.json"

	# Recursion guard (defense-in-depth).
	# Prevents nested calls if _run_advisory_diagnosis is ever invoked
	# from within a signal handler or callback. Currently unreachable
	# in the single-threaded main loop -- placed for future safety.
	if [ "${_ADVISORY_DIAGNOSIS_RUNNING:-0}" -eq 1 ]; then
		log "BUG: recursive _run_advisory_diagnosis call"
		return 1
	fi
	_ADVISORY_DIAGNOSIS_RUNNING=1

	# Fault injection: create synthetic data when _INJECT_FAULT is set.
	# Zero overhead when unset (single -n check).
	# Guard MUST be after re-entrancy check (so recursive calls during
	# injection are caught) and before all signal-reading code (so
	# synthetic data overrides real data).
	if [ -n "${_INJECT_FAULT:-}" ]; then
		_inject_diag_state "$_INJECT_FAULT" || { _ADVISORY_DIAGNOSIS_RUNNING=0; return 1; }
		# Override health and diag from env if provided
		_health="${_INJECT_HEALTH:-$_health}"
		_diag="${_INJECT_DIAG:-$_diag}"
	fi

	local _now _conclusion _confidence _signals _recommendation
	local _fd_pct=0 _proxy_err=0 _503_count=0 _ct_pct=0
	local _candidate_count=0 _uptime_s=0
	local _proxy_alive=false _proxy_pid=0 _last_reconnect_s_ago=0
	local _error_samples="" _lr_ts=0
	local _num_candidates=${#NODE_CANDIDATES[@]}
	: "${_num_candidates:=0}"  # default to 0 if array is unset
	local _node _exit _transit
	local _san_conclusion _san_signals _san_recommendation
	local _san_node _san_exit _san_transit

	# busybox date -u works identically to GNU date for +%s and +%Y-%m-%dT%H:%M:%SZ formats
	_now=$(date +%s)

	# Read diag_state.json fields (Plan 02-02 must be merged)
	if [ -f /var/log/surflare/diag_state.json ]; then
		# Extract fields using grep + sed (no python3 on N100)
		# Each field read is independent; missing field -> default
		# Extract pct from specific parent keys (not position-based)
		# Whitespace-tolerant: diag_state.json may have spaces around
		# colons if pretty-printed or if printf format changes.
		_fd_pct=$(grep -o '"fd"[[:space:]]*:[[:space:]]*{[^}]*}' /var/log/surflare/diag_state.json | \
			grep -o '"pct"[[:space:]]*:[[:space:]]*[0-9]*' | sed 's/[^0-9]//g')
		_ct_pct=$(grep -o '"conntrack"[[:space:]]*:[[:space:]]*{[^}]*}' /var/log/surflare/diag_state.json | \
			grep -o '"pct"[[:space:]]*:[[:space:]]*[0-9]*' | sed 's/[^0-9]//g')
		_uptime_s=$(grep -o '"uptime_s":[0-9]*' /var/log/surflare/diag_state.json | \
			sed 's/"uptime_s"://')
		_node=$(grep -o '"node":"[^"]*"' /var/log/surflare/diag_state.json | \
			sed 's/"node":"//; s/"//')
		_exit=$(grep -o '"exit":"[^"]*"' /var/log/surflare/diag_state.json | \
			sed 's/"exit":"//; s/"//')
		_transit=$(grep -o '"transit":"[^"]*"' /var/log/surflare/diag_state.json | \
			sed 's/"transit":"//; s/"//')
	fi
	_fd_pct=${_fd_pct:-0}
	_ct_pct=${_ct_pct:-0}
	_uptime_s=${_uptime_s:-0}

	# Read proxy error count (Plan 02-01)
	if [ -f /run/surflare_proxy_err_count ]; then
		read -r _proxy_err _ < /run/surflare_proxy_err_count 2>/dev/null || _proxy_err=0
	fi
	_proxy_err=${_proxy_err:-0}

	# Read 503 count
	if [ -f /run/surflare_503_state ]; then
		read -r _503_count _ _ < /run/surflare_503_state 2>/dev/null || _503_count=0
	fi
	_503_count=${_503_count:-0}

	# Count CANDIDATE_INJECT from watchdog log (logread).
	# _detect_blocked_domains (Plan 02-02) logs "CANDIDATE_INJECT:" to syslog,
	# but does NOT write a persisted file at /run/surflare_candidate_inject_count.
	# If a future change adds file persistence, add the file path as primary
	# source here with logread as fallback.
	_candidate_count=$(logread 2>/dev/null | tail -100 | \
		grep -c 'CANDIDATE_INJECT' 2>/dev/null || echo 0)

	# --- Rule engine: priority-ordered, first match wins ---
	_conclusion="UNKNOWN"
	_confidence="low"
	_signals=""
	_recommendation="Unable to determine cause. Check logs manually."

	# Rule 0: AUTH_EXPIRED -- auth token expired (flag set by proxy log monitor)
	if [ "$_auth_expired" = "1" ] && [ "$_health" != "LOCAL_FAIL" ]; then
		_conclusion="AUTH_TOKEN_EXPIRED"
		_confidence="high"
		_signals="auth_expired=1"
		_recommendation="Auth token expired. Run surflare login to refresh."


	# Rule 1: LOCAL_FAIL
	elif [ "$_health" = "LOCAL_FAIL" ]; then
		_conclusion="LOCAL_STATE_LOST"
		_confidence="high"
		_signals="health=LOCAL_FAIL"
		_recommendation="VPN state lost, reconnect forced. Check procd/surflare status."

	# Rule 2: CN_EXIT_INFRA_DOWN -- all candidate nodes tried (consecutive CN exits >= total candidates)
	elif [ "$_health" = "CN" ] && \
	     [ "${_cn_consecutive:-0}" -ge "${_num_candidates}" ]; then
		_conclusion="CN_EXIT_INFRA_DOWN"
		_confidence="high"
		_signals="health=CN,all_nodes_tried=${_cn_consecutive}"
		_recommendation="All exit nodes route via CN. Relay infrastructure may be down."

	# Rule 3: CN exit, single node
	elif [ "$_health" = "CN" ]; then
		_conclusion="CN_EXIT_SINGLE_NODE"
		_confidence="medium"
		_signals="health=CN,node=${_node:-?}"
		_recommendation="Exit via CN on current node. Rotate node."

	# Rule 4: UPSTREAM_UNREACHABLE + fd high
	elif [ "$_diag" = "UPSTREAM_UNREACHABLE" ] && [ "$_fd_pct" -gt 80 ] 2>/dev/null; then
		_conclusion="UPSTREAM_UNREACHABLE_RESOURCE"
		_confidence="high"
		_signals="diag=UPSTREAM_UNREACHABLE,fd_pct=${_fd_pct}"
		_recommendation="Upstream unreachable + fd exhaustion. Proxy likely stuck."

	# Rule 5: UPSTREAM_UNREACHABLE
	elif [ "$_diag" = "UPSTREAM_UNREACHABLE" ]; then
		_conclusion="UPSTREAM_UNREACHABLE"
		_confidence="medium"
		_signals="diag=UPSTREAM_UNREACHABLE,fd_pct=${_fd_pct}"
		_recommendation="Cannot reach upstream server. Check relay availability."

	# Rule 6: SERVER_REFUSED + 503 storm
	elif [ "$_diag" = "SERVER_REFUSED" ] && [ "$_503_count" -gt 10 ] 2>/dev/null; then
		_conclusion="SERVER_REFUSED_503_STORM"
		_confidence="high"
		_signals="diag=SERVER_REFUSED,503s=${_503_count}"
		_recommendation="Server refusing connections + 503 storm. Subscription expired?"

	# Rule 7: SERVER_REFUSED
	elif [ "$_diag" = "SERVER_REFUSED" ]; then
		_conclusion="SERVER_REFUSED"
		_confidence="medium"
		_signals="diag=SERVER_REFUSED"
		_recommendation="Server refusing connections. Check auth token."

	# Rule 8: TARGETED_SYN_BLOCK
	elif [ "$_diag" = "TARGETED_SYN_BLOCK" ]; then
		_conclusion="TARGETED_SYN_BLOCK"
		_confidence="high"
		_signals="diag=TARGETED_SYN_BLOCK,syn_out=${_diag_syn_out:-?},syn_ack=${_diag_syn_ack:-?}"
		_recommendation="GFW blocking SYN to relay IP. Node burned."

	# Rule 9: TRANSIT_DEGRADATION
	elif [ "$_diag" = "TRANSIT_DEGRADATION" ]; then
		_conclusion="TRANSIT_DEGRADATION"
		_confidence="medium"
		_signals="diag=TRANSIT_DEGRADATION,sack_pct=${_diag_sack_pct:-?}"
		_recommendation="Transit path degraded. High packet loss detected."

	# Rule 10: PROXY_BROKEN + fd high
	elif [ "$_health" = "PROXY_BROKEN" ] && [ "$_fd_pct" -gt 80 ] 2>/dev/null; then
		_conclusion="PROXY_BROKEN_RESOURCE"
		_confidence="high"
		_signals="health=PROXY_BROKEN,fd_pct=${_fd_pct}"
		_recommendation="Proxy not forwarding + fd exhaustion. Leak likely."

	# Rule 11: PROXY_BROKEN + 503 storm
	elif [ "$_health" = "PROXY_BROKEN" ] && [ "$_503_count" -gt 10 ] 2>/dev/null; then
		_conclusion="PROXY_BROKEN_503"
		_confidence="high"
		_signals="health=PROXY_BROKEN,503s=${_503_count}"
		_recommendation="Proxy not forwarding + 503 storm. Backend issue."

	# Rule 12: PROXY_BROKEN
	elif [ "$_health" = "PROXY_BROKEN" ]; then
		_conclusion="PROXY_BROKEN"
		_confidence="medium"
		_signals="health=PROXY_BROKEN,proxy_errors=${_proxy_err}"
		_recommendation="Proxy path degraded; watchdog will attempt auto-reconnect."

	# Rule 13: SERVER_APP_FAILURE
	elif [ "$_diag" = "SERVER_APP_FAILURE" ]; then
		_conclusion="SERVER_APP_FAILURE"
		_confidence="medium"
		_signals="diag=SERVER_APP_FAILURE"
		_recommendation="Server application error. Transient, retry may help."

	# Rule 14: BLOCKED_DOMAINS (TCP_BLOCK + candidates found)
	elif [ "$_health" = "TCP_BLOCK" ] && [ "$_candidate_count" -gt 0 ] 2>/dev/null; then
		_conclusion="BLOCKED_DOMAINS"
		_confidence="medium"
		_signals="health=TCP_BLOCK,candidate_inject=${_candidate_count}"
		_recommendation="Domains blocked on direct route. Consider INJECT_DOMAINS."

	# Rule 15: MIXED_SIGNALS
	elif [ "$_diag" = "MIXED_SIGNALS" ]; then
		_conclusion="MIXED_SIGNALS"
		_confidence="low"
		_signals="diag=MIXED_SIGNALS"
		_recommendation="Multiple conflicting signals. Manual investigation needed."

	# Rule 16: UNKNOWN (fallback)
	else
		_conclusion="UNKNOWN"
		_confidence="low"
		_signals="health=${_health},diag=${_diag:-none}"
		_recommendation="Unable to determine cause. Check logs manually."
	fi

	# Sanitize for JSON (same pattern as _export_diag_state)
	# shellcheck disable=SC1003
	_san_conclusion=$(printf '%s' "$_conclusion" | tr -d '"\')
	# shellcheck disable=SC1003
	_san_signals=$(printf '%s' "$_signals" | tr -d '"\')
	# shellcheck disable=SC1003
	_san_recommendation=$(printf '%s' "$_recommendation" | tr -d '"\')
	# shellcheck disable=SC1003
	_san_node=$(printf '%s' "${_node:-?}" | tr -d '"\')
	# shellcheck disable=SC1003
	_san_exit=$(printf '%s' "${_exit:-?}" | tr -d '"\')
	# shellcheck disable=SC1003
	_san_transit=$(printf '%s' "${_transit:-?}" | tr -d '"\')

	# Collect diagnosis enrichment context: process liveness, recent error
	# samples, and seconds since last reconnect. All read-only (advisory).
	_proxy_pid=$(_pids_by_comm surflare-proxy 2>/dev/null | tail -1)
	if [ -n "$_proxy_pid" ]; then
		_proxy_alive=true
	else
		_proxy_pid=0
	fi
	if [ -f /run/surflare_last_reconnect ]; then
		read -r _lr_ts < /run/surflare_last_reconnect 2>/dev/null || _lr_ts=0
		if [ "${_lr_ts:-0}" -gt 0 ] 2>/dev/null; then
			_last_reconnect_s_ago=$(( _now - _lr_ts ))
		fi
	fi
	if [ -f "$PROXY_LOG" ]; then
		_error_samples=$(tail -50 "$PROXY_LOG" 2>/dev/null | grep 'ERROR' | \
			tail -3 | tr '\n' ';' | tr -d '\t\r' | \
			sed 's/\\/\\\\/g; s/"/\\"/g' | cut -c1-500)
	fi

	# Write diagnosis JSON
	# busybox printf: %d with non-numeric args defaults to 0 (safe fallback)
	mkdir -p "$(dirname "$_diag_file")" 2>/dev/null
	# All %d args default to 0 so busybox printf never hits "invalid number"
	# which returns exit 1 without writing stderr to the redirected file.
	# Subshell ensures shell-level errors are also captured by 2>>.
	( printf '{"version":1,"ts":"%s","health":"%s","tier1":{"conclusion":"%s","confidence":"%s","signals":"%s","recommendation":"%s"},"context":{"node":"%s","exit":"%s","transit":"%s","uptime_s":%d,"reconnects":%d,"fd_pct":%d,"proxy_errors":%d,"503s":%d,"candidate_inject":%d,"proxy_alive":%s,"proxy_pid":%d,"last_reconnect_s_ago":%d,"error_samples":"%s"}}\n' \
		"$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
		"$_health" \
		"$_san_conclusion" "$_confidence" "$_san_signals" "$_san_recommendation" \
		"$_san_node" "$_san_exit" "$_san_transit" \
		"${_uptime_s:-0}" "${_stats_reconnects:-0}" \
		"${_fd_pct:-0}" "${_proxy_err:-0}" "${_503_count:-0}" "${_candidate_count:-0}" \
		"${_proxy_alive:-false}" "${_proxy_pid:-0}" "${_last_reconnect_s_ago:-0}" "$_error_samples" \
	) > "$_diag_file" 2>>/tmp/diag_err.log
	# busybox printf returns exit 1 even when output is written successfully
	# (observed with all-numeric args, empty stderr).  Check the file
	# instead of the exit code to avoid false "export failed" warnings.
	if [ ! -s "$_diag_file" ]; then
		log "WARN: diagnosis export failed (uptime=${_uptime_s:-?} fd=${_fd_pct:-?} err=${_proxy_err:-?} 503=${_503_count:-?} pid=${_proxy_pid:-?} reconnect_ago=${_last_reconnect_s_ago:-?})"
		_ADVISORY_DIAGNOSIS_RUNNING=0
		return 1
	fi

	log "Diagnosis: ${_conclusion} (${_confidence}) -- ${_recommendation}"
	_ADVISORY_DIAGNOSIS_RUNNING=0
}

# _inject_diag_state: create synthetic diagnostic data for testing.
# Called ONLY when _INJECT_FAULT is set.
# NEVER called in production (guarded by _INJECT_FAULT check in caller).
#
# Backs up original files on first call; _inject_restore_state restores them.
_inject_diag_state() {
	local _scenario="${1:?scenario required}"
	local _diag_dir="/var/log/surflare"
	local _diag_file="${_diag_dir}/diag_state.json"
	local _err_file="/run/surflare_proxy_err_count"
	local _503_file="/run/surflare_503_state"

	mkdir -p "$_diag_dir" 2>/dev/null

	# Backup originals on first call (not subsequent scenarios in same run)
	if [ -z "${_INJECT_BACKUP_DONE:-}" ]; then
		[ -f "$_diag_file" ] && cp "$_diag_file" "${_diag_file}.inject-backup"
		[ -f "$_err_file" ] && cp "$_err_file" "${_err_file}.inject-backup"
		[ -f "$_503_file" ] && cp "$_503_file" "${_503_file}.inject-backup"
		_INJECT_BACKUP_DONE=1
	fi

	case "$_scenario" in
		UPSTREAM_UNREACHABLE_FD)
			# fd_pct=85, proxy_errors=0, 503s=0, conntrack_pct=30
			printf '{"ts":"%s","uptime_s":3600,"fd":{"count":5570,"limit":65535,"pct":85},"conntrack":{"count":900,"max":3000,"pct":30},"nftables":{"sw_lan_tproxy":true,"killswitch":true,"surflare_moat":true},"vpn":{"node":"de-fra-01","exit":"de-fra-01","transit":"de-fra-01","health":"TCP_BLOCK"},"stats":{"reconnects":3,"rotations":1,"503s":0,"proxy_errors":0,"degraded":"none"}}\n' \
				"$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$_diag_file"
			echo "0 $(date +%s)" > "$_err_file"
			echo "0 0 0" > "$_503_file"
			;;
		SERVER_REFUSED_503)
			# fd_pct=20, proxy_errors=0, 503s=15, conntrack_pct=10
			printf '{"ts":"%s","uptime_s":7200,"fd":{"count":1310,"limit":65535,"pct":20},"conntrack":{"count":300,"max":3000,"pct":10},"nftables":{"sw_lan_tproxy":true,"killswitch":true,"surflare_moat":true},"vpn":{"node":"us-east-01","exit":"us-east-01","transit":"us-east-01","health":"TCP_BLOCK"},"stats":{"reconnects":5,"rotations":2,"503s":15,"proxy_errors":0,"degraded":"none"}}\n' \
				"$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$_diag_file"
			echo "0 $(date +%s)" > "$_err_file"
			echo "15 $(($(date +%s) - 600)) $(date +%s)" > "$_503_file"
			;;
		TARGETED_SYN_BLOCK)
			# fd_pct=15, proxy_errors=0, 503s=0, conntrack_pct=5
			printf '{"ts":"%s","uptime_s":1800,"fd":{"count":983,"limit":65535,"pct":15},"conntrack":{"count":150,"max":3000,"pct":5},"nftables":{"sw_lan_tproxy":true,"killswitch":true,"surflare_moat":true},"vpn":{"node":"jp-tok-01","exit":"jp-tok-01","transit":"jp-tok-01","health":"TCP_BLOCK"},"stats":{"reconnects":2,"rotations":0,"503s":0,"proxy_errors":0,"degraded":"none"}}\n' \
				"$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$_diag_file"
			echo "0 $(date +%s)" > "$_err_file"
			echo "0 0 0" > "$_503_file"
			;;
		TRANSIT_DEGRADATION)
			# fd_pct=25, proxy_errors=2, 503s=0, conntrack_pct=40
			printf '{"ts":"%s","uptime_s":5400,"fd":{"count":1638,"limit":65535,"pct":25},"conntrack":{"count":1200,"max":3000,"pct":40},"nftables":{"sw_lan_tproxy":true,"killswitch":true,"surflare_moat":true},"vpn":{"node":"sg-sin-01","exit":"sg-sin-01","transit":"sg-sin-01","health":"TCP_BLOCK"},"stats":{"reconnects":1,"rotations":0,"503s":0,"proxy_errors":2,"degraded":"none"}}\n' \
				"$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$_diag_file"
			echo "2 $(date +%s)" > "$_err_file"
			echo "0 0 0" > "$_503_file"
			;;
		PROXY_BROKEN_FD)
			# fd_pct=88, proxy_errors=12, 503s=0, conntrack_pct=20
			printf '{"ts":"%s","uptime_s":10800,"fd":{"count":5766,"limit":65535,"pct":88},"conntrack":{"count":600,"max":3000,"pct":20},"nftables":{"sw_lan_tproxy":true,"killswitch":true,"surflare_moat":true},"vpn":{"node":"de-fra-01","exit":"de-fra-01","transit":"de-fra-01","health":"PROXY_BROKEN"},"stats":{"reconnects":8,"rotations":3,"503s":0,"proxy_errors":12,"degraded":"none"}}\n' \
				"$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$_diag_file"
			echo "12 $(date +%s)" > "$_err_file"
			echo "0 0 0" > "$_503_file"
			;;
		CN_EXIT)
			# fd_pct=10, proxy_errors=0, 503s=0, conntrack_pct=8
			printf '{"ts":"%s","uptime_s":900,"fd":{"count":655,"limit":65535,"pct":10},"conntrack":{"count":240,"max":3000,"pct":8},"nftables":{"sw_lan_tproxy":true,"killswitch":true,"surflare_moat":true},"vpn":{"node":"us-east-01","exit":"cn-beijing-01","transit":"us-east-01","health":"CN"},"stats":{"reconnects":1,"rotations":0,"503s":0,"proxy_errors":0,"degraded":"none"}}\n' \
				"$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$_diag_file"
			echo "0 $(date +%s)" > "$_err_file"
			echo "0 0 0" > "$_503_file"
			;;
		*)
			log "WARN: unknown inject scenario: $_scenario"
			return 1
			;;
	esac
}

# _inject_restore_state: restore original files after fault injection.
# Called from test harness trap on EXIT.
# Restores backups created by _inject_diag_state; removes synthetic
# files that had no original.
_inject_restore_state() {
	local _diag_file="/var/log/surflare/diag_state.json"
	local _err_file="/run/surflare_proxy_err_count"
	local _503_file="/run/surflare_503_state"
	for _f in "$_diag_file" "$_err_file" "$_503_file"; do
		if [ -f "${_f}.inject-backup" ]; then
			mv "${_f}.inject-backup" "$_f"
		else
			rm -f "$_f"  # didn't exist before, remove synthetic
		fi
	done
	_INJECT_BACKUP_DONE=""
}

# _llm_enrich_diagnosis: call analysis API for diagnosis enrichment.
#
# Reads /var/log/surflare/diagnosis.json (from _run_advisory_diagnosis),
# sends tier1 context to analysis API, prints analysis to stdout.
#
# 3-tier fallback: DeepSeek CN -> Agnes -> give up.
# Each tier is OpenAI-compatible; tried in order until one succeeds.
#
# ADVISORY ONLY -- no system state modification.
# Returns 1 on any failure; caller must handle empty output.
_llm_enrich_diagnosis() {
	local _conf="/etc/surflare/llm.conf"
	local _diag_file="/var/log/surflare/diagnosis.json"
	local _llm_out="/var/log/surflare/diagnosis_llm.json"
	local _enabled _timeout _max_tokens
	local _tier1_context _sys_msg _user_msg _esc_sys _esc_user
	local _response _analysis _rc

	# Config check (grep-based, same pattern as wechat.conf -- no source)
	[ -f "$_conf" ] || return 1
	_enabled=$(grep -m1 '^ENABLED=' "$_conf" | cut -d= -f2- | tr -d '"\r ')
	[ "$_enabled" = "true" ] || return 1
	_timeout=$(grep -m1 '^TIMEOUT=' "$_conf" | cut -d= -f2- | tr -d '"\r ')
	_timeout="${_timeout:-15}"
	_max_tokens=$(grep -m1 '^MAX_TOKENS=' "$_conf" | cut -d= -f2- | tr -d '"\r ')
	_max_tokens="${_max_tokens:-256}"

	# Read tier1 diagnosis context
	[ -f "$_diag_file" ] || return 1
	_tier1_context=$(cat "$_diag_file" 2>/dev/null)
	[ -n "$_tier1_context" ] || return 1

	# Build prompt: system message grounds the analysis with platform, architecture,
	# and recovery context; user message provides the diagnosis data.
	# Output in Chinese per user requirement. System message stays ASCII to
	# keep the source file clean (non-ASCII check); the API obeys the language
	# instruction regardless of prompt language.
	_sys_msg="You are a VPN network diagnosis assistant running on an OpenWrt/iStoreOS router (procd init, NOT systemd). Architecture: sing-box tproxy transparent proxy + killswitch firewall; surflare-proxy is the sing-box process. The watchdog auto-reconnects on tunnel failure; most PROXY_BROKEN events self-recover within 30 seconds. Analyze the diagnosis data and identify the root cause. Distinguish transient failures (relay connection dropped, auto-recoverable) from persistent failures (process/port/config issue, needs manual intervention). Advisory only: provide analysis, do not execute actions. Respond in Chinese, 3-5 sentences, direct root cause and one recommendation."
	_user_msg="Diagnosis data: ${_tier1_context}"

	# Escape both messages for JSON: backslash, double-quote, newline
	_esc_sys=$(printf '%s' "$_sys_msg" | sed 's/\\/\\\\/g; s/"/\\"/g; s/\n/\\n/g')
	_esc_user=$(printf '%s' "$_user_msg" | sed 's/\\/\\\\/g; s/"/\\"/g; s/\n/\\n/g')

	# --- Helper: try one analysis tier ---
	# _try_llm_tier API_KEY MODEL BASE_URL
	# Returns 0 on success (prints analysis), 1 on failure.
	# NOTE: _try_llm_tier is a nested function (bash 4+ feature).
	# N100 runs bash (confirmed in Task 0 pre-flight of 03-04). Not POSIX sh compatible.
	_try_llm_tier() {
		local _key="$1" _mdl="$2" _url="$3"
		[ -n "$_key" ] || return 1

		_response=$(curl -sf --max-time "$_timeout" \
			-X POST "$_url" \
			-H "Content-Type: application/json" \
			-H "Authorization: Bearer ${_key}" \
			-d "{\"model\":\"${_mdl}\",\"messages\":[{\"role\":\"system\",\"content\":\"${_esc_sys}\"},{\"role\":\"user\",\"content\":\"${_esc_user}\"}],\"max_tokens\":${_max_tokens},\"temperature\":0.3}" \
			2>/dev/null)
		_rc=$?

		if [ "$_rc" -ne 0 ] || [ -z "$_response" ]; then
			return 1
		fi

		# Save full response for debugging (non-fatal)
		printf '%s\n' "$_response" > "$_llm_out" 2>/dev/null || true

		# Two-pass content extraction:
		# Pass 1: extract raw content between "content":" and "}}]
		#   Cannot use [^"]* -- breaks on JSON-escaped quotes (\").
		#   Match from "content":" to the message-object closing "}}]
		#   which is unique in OpenAI response structure.
		_analysis=$(printf '%s' "$_response" | \
			sed 's/.*"content":"//; s/"}].*//')

		# Fallback: if two-pass extraction failed (edge case: content contains "}] sequence)
		if [ -z "$_analysis" ]; then
			_analysis=$(printf '%s' "$_response" | \
				sed 's/.*"content":"//; s/".*//' | head -c 500)
		fi

		if [ -z "$_analysis" ]; then
			return 1
		fi

		# Pass 2: unescape JSON string literals in correct order.
		# Order matters: \" must be unescaped BEFORE \\ to avoid
		# mangling \\" (escaped backslash + quote).
		# \n -> space (not real newline) for single-line alert body.
		_analysis=$(printf '%s' "$_analysis" | \
			sed 's/\\"/"/g; s/\\n/ /g; s/\\\\/\\/g')

		printf '%s' "$_analysis"
		return 0
	}

	# --- Tier 1: DeepSeek CN (primary, ~0.24s) ---
	local _ds_key _ds_model _ds_url
	_ds_key=$(grep -m1 '^DEEPSEEK_API_KEY=' "$_conf" | cut -d= -f2- | tr -d '"\r ')
	_ds_model=$(grep -m1 '^DEEPSEEK_MODEL=' "$_conf" | cut -d= -f2- | tr -d '"\r ')
	_ds_model="${_ds_model:-deepseek-chat}"
	_ds_url=$(grep -m1 '^DEEPSEEK_URL=' "$_conf" | cut -d= -f2- | tr -d '"\r ')
	_ds_url="${_ds_url:-https://api.deepseek.com/v1/chat/completions}"

	if _try_llm_tier "$_ds_key" "$_ds_model" "$_ds_url"; then
		log "Analysis: primary tier succeeded"
		return 0
	fi
	log "WARN: DeepSeek tier failed, trying Agnes fallback"

	# --- Tier 2: Agnes (fallback, ~1.65s, free) ---
	local _ag_key _ag_model _ag_url
	_ag_key=$(grep -m1 '^AGNES_API_KEY=' "$_conf" | cut -d= -f2- | tr -d '"\r ')
	_ag_model=$(grep -m1 '^AGNES_MODEL=' "$_conf" | cut -d= -f2- | tr -d '"\r ')
	_ag_model="${_ag_model:-agnes-2.0-flash}"
	_ag_url=$(grep -m1 '^AGNES_URL=' "$_conf" | cut -d= -f2- | tr -d '"\r ')
	_ag_url="${_ag_url:-https://apihub.agnes-ai.com/v1/chat/completions}"

	if _try_llm_tier "$_ag_key" "$_ag_model" "$_ag_url"; then
		log "Analysis: fallback tier succeeded"
		return 0
	fi
	log "WARN: all analysis tiers failed"

	# --- Tier 3: qwen LAN (future, gated on H0b) ---
	# Placeholder: uncomment when H0b certification is complete.
	# local _qw_url
	# _qw_url=$(grep -m1 '^QWEN_LAN_URL=' "$_conf" | cut -d= -f2- | tr -d '"\r ')
	# _qw_url="${_qw_url:-http://192.168.100.11:11434/v1/chat/completions}"
	# if _try_llm_tier "not-needed" "qwen3.5" "$_qw_url"; then
	#     log "LLM: qwen LAN tier succeeded"
	#     return 0
	# fi

	return 1
}

# _send_diagnosis_alert: send structured diagnosis via alert bridge.
#
# Reads diagnosis.json (tier1) and fires _llm_enrich_diagnosis (tier2)
# in background. Main loop sends tier1-only alert immediately and
# continues. Analysis follow-up uses _deliver_alert (no rate limiter) so it
# is not blocked by tier1 consuming the 600s window. Follow-up is gated
# on tier1 actually being delivered -- if tier1 is rate-limited, the
# Analysis subshell is not spawned (saves API calls).
#
# ADVISORY ONLY -- no system state modification.
_send_diagnosis_alert() {
	local _health="${1:-unknown}"
	local _diag_file="/var/log/surflare/diagnosis.json"
	local _conclusion _confidence _signals _recommendation
	local _alert_body _alert_title

	# Read tier1 from diagnosis.json
	[ -f "$_diag_file" ] || return 0
	_conclusion=$(grep -o '"conclusion":"[^"]*"' "$_diag_file" | \
		sed 's/"conclusion":"//; s/"//')
	_confidence=$(grep -o '"confidence":"[^"]*"' "$_diag_file" | \
		sed 's/"confidence":"//; s/"//')
	_signals=$(grep -o '"signals":"[^"]*"' "$_diag_file" | \
		sed 's/"signals":"//; s/"//')
	_recommendation=$(grep -o '"recommendation":"[^"]*"' "$_diag_file" | \
		sed 's/"recommendation":"//; s/"//')

	[ -n "$_conclusion" ] || return 0

	# Grace period: medium/low severity failures wait DIAG_GRACE_PERIOD seconds
	# before alerting. If the watchdog recovers within the window, no alert is
	# sent (avoids wasting operator attention on transient self-healing events).
	# High-severity conclusions (auth expired, local process lost) bypass grace
	# because they require immediate manual action.
	# State file /run/surflare_diag_fail_since is cleared on health recovery.
	local _grace_file="/run/surflare_diag_fail_since"
	local _gnow _gsince _gelapsed
	case "$_conclusion" in
		AUTH_TOKEN_EXPIRED|LOCAL_FAIL|PROCESS_LOST)
			rm -f "$_grace_file" 2>/dev/null
			;;
		*)
			if [ "${DIAG_GRACE_PERIOD:-0}" -le 0 ] 2>/dev/null; then
				: # grace disabled, fall through to alert
			else
				_gnow=$(date +%s)
				if [ ! -f "$_grace_file" ]; then
					echo "$_gnow" > "$_grace_file" 2>/dev/null
					log "Diagnosis grace: ${_conclusion} first seen, waiting ${DIAG_GRACE_PERIOD}s"
					return 0
				fi
				read -r _gsince < "$_grace_file" 2>/dev/null || _gsince=0
				_gelapsed=$(( _gnow - _gsince ))
				if [ "$_gelapsed" -lt "${DIAG_GRACE_PERIOD}" ]; then
					log "Diagnosis grace: ${_conclusion} for ${_gelapsed}s, need ${DIAG_GRACE_PERIOD}s, skipping"
					return 0
				fi
				log "Diagnosis grace: ${_conclusion} persisted ${_gelapsed}s, alerting"
			fi
			;;
	esac

	# Compose tier1 alert (sent immediately, no analysis wait)
	_alert_title="[Diagnosis] ${_conclusion} (${_confidence:-?})"
	_alert_body="${_recommendation:-check logs}"
	[ -n "$_signals" ] && _alert_body="Signals: ${_signals}\n${_alert_body}"

	# Only spawn Analysis follow-up if tier1 was actually delivered (not rate-limited).
	# Follow-up uses _deliver_alert directly -- the subshell's variable changes
	# don't propagate back, so the main shell's _alert_last_ts is unaffected.
	# This means the follow-up bypasses the 600s limiter without enabling spam:
	# each failure produces at most 2 alerts (tier1 + follow-up), and tier1
	# itself is still rate-limited at 600s.
	local _prev_ts=${_alert_last_ts:-0}
	_send_alert "$_alert_title" "$(printf '%b' "$_alert_body")" "yes" "diagnosis:${_conclusion}"

	if [ "$_alert_last_ts" != "$_prev_ts" ]; then
		(
			_llm_analysis=$(_llm_enrich_diagnosis) || exit 0
			[ -n "$_llm_analysis" ] || exit 0
			_deliver_alert "[Analysis] ${_conclusion}" "$_llm_analysis" "no" "analysis:${_conclusion}"
		) 9>&- 200>&- &
	fi

	return 0
}

TRANSIT_CACHE_FILE="/run/surflare_transit_cache"
TRANSIT_REPROBE_AFTER=3
TRANSIT_ALLDOWN_WAIT=300                # cooldown when all transit candidates unreachable

_transit_fail_count=0
_transit_cooldown_until=0               # epoch: skip reprobe until this time

get_cached_transit() {
	if [ -f "$TRANSIT_CACHE_FILE" ]; then
		local cached
		cached=$(cat "$TRANSIT_CACHE_FILE" 2>/dev/null)
		if [ -n "$cached" ]; then
			echo "$cached"
			return
		fi
	fi
	echo ""
}

# Refresh _effective_transit from the current $TRANSIT / cache / candidates.
# Called at init and before each consumer (_rotate_node, proactive node-error
# rotation, startup observability) so a transit change made by connect_vpn
# mid-run is reflected. Mirrors connect_vpn priority: $TRANSIT -> cache ->
# TRANSIT_CANDIDATES[0].
_refresh_effective_transit() {
	_effective_transit="$TRANSIT"
	if [ -z "$_effective_transit" ]; then
		_effective_transit=$(head -1 "$TRANSIT_CACHE_FILE" 2>/dev/null) || true
	fi
	if [ -z "$_effective_transit" ] && [ "${#TRANSIT_CANDIDATES[@]}" -gt 0 ]; then
		_effective_transit="${TRANSIT_CANDIDATES[0]}"
	fi
}

save_transit_cache() {
	echo "$1" > "$TRANSIT_CACHE_FILE" 2>/dev/null || true
}

# Increment _transit_fail_count and reprobe if threshold reached.
# Call this after any reconnect failure or anomalous post-reconnect health check.
maybe_reprobe_transit() {
	# Skip if in all-down cooldown (timestamp-based, non-blocking)
	if [ "${_transit_cooldown_until:-0}" -gt 0 ] && [ "$(date +%s)" -lt "$_transit_cooldown_until" ]; then
		return
	fi
	_transit_cooldown_until=0
	_transit_fail_count=$((_transit_fail_count + 1))
	if [ "$_transit_fail_count" -ge "$TRANSIT_REPROBE_AFTER" ]; then
		# Transit grace: skip one reprobe when a recent SERVER_APP_FAILURE
		# proved transit is healthy.  Grace is one-time (consumed on use) and
		# expires after TRANSIT_GRACE_TTL seconds to avoid acting on stale data.
		if [ "${_transit_grace_ts:-0}" -gt 0 ]; then
			local _grace_age=$(( $(date +%s) - _transit_grace_ts ))
			if [ "$_grace_age" -lt "$TRANSIT_GRACE_TTL" ]; then
				log "Transit fail threshold reached, skipping reprobe (SERVER_APP_FAILURE ${_grace_age}s ago)"
				_transit_grace_ts=0
				_transit_fail_count=0
				return
			fi
			log "Transit grace expired (${_grace_age}s >= ${TRANSIT_GRACE_TTL}s), proceeding with reprobe"
			_transit_grace_ts=0
		fi
		log "Transit fail threshold reached, reprobing..."
		local new_transit
		new_transit=$(probe_best_transit)
		cleanup_probe_state
		if [ -n "$new_transit" ]; then
			save_transit_cache "$new_transit"
			log "Transit cache updated: ${new_transit}"
		else
			# All transit candidates unreachable (relay infrastructure down).
			# Set timestamp-based cooldown instead of blocking sleep so the
			# main loop continues health checks and signal handling.
			_transit_cooldown_until=$(( $(date +%s) + TRANSIT_ALLDOWN_WAIT ))
			log "All transits unreachable, cooldown until $(date -d @${_transit_cooldown_until} +%H:%M:%S 2>/dev/null || echo +${TRANSIT_ALLDOWN_WAIT}s)"
		fi
		_transit_fail_count=0
	fi
}

cleanup_probe_state() {
	timeout -k "$DISCONNECT_KILL_GRACE" "$DISCONNECT_TIMEOUT" surflare disconnect >/dev/null 2>&1
	killall surflare-proxy 2>/dev/null
	_stop_proxy_log_monitor
	wait_for_exit surflare-proxy
	_remove_surflare_table || return $?
	while ip rule del fwmark 0x1 lookup 100 2>/dev/null; do :; done
	while ip -6 rule del fwmark 0x1 lookup 100 2>/dev/null; do :; done
	ip route flush table 100 2>/dev/null || true
}

probe_best_transit() {
	if [ ${#TRANSIT_CANDIDATES[@]} -eq 0 ]; then
		echo ""
		return
	fi
	local node best_node="" best_ms=999999
	local _probe_idx=0 _probe_total=${#TRANSIT_CANDIDATES[@]}
	for node in "${TRANSIT_CANDIDATES[@]}"; do
		_probe_idx=$((_probe_idx + 1))
		if [ "${_active_node:-$NODE}" = "$node" ]; then
			log "Probing transit candidate: ${node} (${_probe_idx}/${_probe_total}) -- skipped (same as node)"
			continue
		fi
		log "Probing transit candidate: ${node} (${_probe_idx}/${_probe_total})"
		local _probe_node
		_probe_node=$(_resolve_node_catalog_name "${_active_node:-$NODE}")
		if ! timeout "$TRANSIT_CONNECT_TIMEOUT" surflare connect \
			--node "$_probe_node" --mode "${MODE:-global}" \
			--transit "$node" --daemon >/dev/null 2>&1 9>&- 200>&-; then
			log "Probe ${node}: connect failed"
			cleanup_probe_state
			continue
		fi
		local wait_sec=0
		while [ "$wait_sec" -lt "$TRANSIT_ROUTE_READY_TIMEOUT" ]; do
			_proc_alive surflare-proxy >/dev/null 2>&1 && \
			nft list table inet surflare >/dev/null 2>&1 && \
			ip rule show | grep -q 'fwmark 0x1 lookup 100' && break
			sleep 1
			wait_sec=$((wait_sec + 1))
		done
		if [ "$wait_sec" -ge "$TRANSIT_ROUTE_READY_TIMEOUT" ]; then
			log "Probe ${node}: VPN routing not ready after ${TRANSIT_ROUTE_READY_TIMEOUT}s"
			cleanup_probe_state
			continue
		fi
		# The candidate proxy is serving the LAN for the whole settle window;
		# guard it now rather than relying on a healthy tick that may not come.
		_patch_surflare_self_dial_guard
		sleep "$TRANSIT_PROBE_SETTLE"
		_update_server_endpoint
		_update_killswitch_server_ips
		# Require 200/30x from Google -- local proxy errors (502/503) return
		# instantly and would otherwise produce a falsely-low latency reading.
		local probe_result http_code ms
		probe_result=$(curl -s --connect-timeout 4 --max-time 10 \
			-o /dev/null -w '%{http_code}:%{time_starttransfer}' \
			https://www.google.com 2>/dev/null)
		http_code="${probe_result%%:*}"
		ms="${probe_result##*:}"
		case "$http_code" in
			200|301|302) ;;
			*)
				log "Probe ${node}: health check unreachable (http=${http_code:-none})"
				cleanup_probe_state
				continue
				;;
		esac
		if ! [[ "$ms" =~ ^[0-9]+\.?[0-9]*$ ]]; then
			log "Probe ${node}: non-numeric latency '${ms}'"
			cleanup_probe_state
			continue
		fi
		local ms_int
		ms_int=$(awk "BEGIN {printf \"%.0f\", ${ms} * 1000}" 2>/dev/null)
		if [ -z "$ms_int" ] || [ "$ms_int" -le 0 ] 2>/dev/null; then
			log "Probe ${node}: invalid latency measurement"
			cleanup_probe_state
			continue
		fi
		log "Probe ${node}: ${ms_int}ms"
		if [ "$ms_int" -lt "$best_ms" ]; then
			best_ms=$ms_int
			best_node=$node
		fi
		cleanup_probe_state
	done
	if [ -n "$best_node" ]; then
		log "Best transit: ${best_node} (${best_ms}ms)"
	else
		log "All transit candidates failed, using direct connection"
	fi
	echo "$best_node"
}

# Dedicated-IP nodes get provider-internal outbound tags (private_NNN) in the
# sing-box config, so health keys rebuilt from the display name never match
# (2026-09-12: dedicated leg dead 3h, 99 urltest errors attributed to nothing,
# rotation never fired). Resolve the effective node_health key: the exact
# display-name key when the health file carries it; otherwise, for a
# dedicated-label node ("Name(ipv4)"), a single private_NNN key under the
# same transit prefix. Two or more private keys = ambiguous: keep the display
# key (absent = healthy) rather than misattribute errors to the wrong node.
_node_log_key() {
	local node="$1" transit="${2:-}"
	local key
	if [ -n "$transit" ]; then
		key="mh_via_${transit}_to_${node}"
	else
		printf '%s\n' "$node"
		return 0
	fi
	[ -f "$NODE_HEALTH_FILE" ] || { printf '%s\n' "$key"; return 0; }
	command -v jq >/dev/null 2>&1 || { printf '%s\n' "$key"; return 0; }
	if jq -e --arg k "$key" '.nodes | has($k)' "$NODE_HEALTH_FILE" >/dev/null 2>&1; then
		printf '%s\n' "$key"
		return 0
	fi
	# Dedicated label is a trailing parenthesized IPv4 ("Name(65.1.2.3)").
	# Four full octets, anchored: looser forms ((1.2), (1.2.3.4.)) must not
	# qualify for private-tag attribution.
	if [[ $node =~ \([0-9]{1,3}(\.[0-9]{1,3}){3}\)$ ]]; then
		local _priv _npriv
		_priv=$(jq -r --arg p "mh_via_${transit}_to_" \
			'.nodes | keys | map(select(startswith($p) and test("_to_private_[0-9]+$"))) | .[]' \
			"$NODE_HEALTH_FILE" 2>/dev/null)
		_npriv=$(printf '%s\n' "$_priv" | grep -c .)
		if [ "$_npriv" = "1" ]; then
			printf '%s\n' "$_priv"
			return 0
		fi
	fi
	printf '%s\n' "$key"
}

# _node_is_log_healthy: return 0 if no recent urltest errors for this node/transit combo.
# Reads $NODE_HEALTH_FILE written by surflare_log_health.sh (3-min cron).
# Returns 1 (skip) if node has >10 errors in the log window, or if health data unavailable.
_node_is_log_healthy() {
	local node="$1" transit="${2:-}"
	local health_file="$NODE_HEALTH_FILE"
	[ -f "$health_file" ] || return 0  # no data: assume healthy, let cascade decide
	# Skip if health file is stale (>20 min)
	local age
	age=$(( $(date +%s) - $(stat -c %Y "$health_file" 2>/dev/null || echo 0) ))
	[ "$age" -gt 1200 ] && return 0  # stale: assume healthy
	local log_key
	log_key=$(_node_log_key "$node" "$transit")
	local err_count
	err_count=$(python3 - "$health_file" "$log_key" << 'PYEOF2'
import json, sys
try:
    with open(sys.argv[1]) as _f:
        d = json.load(_f)
    print(d.get("nodes", {}).get(sys.argv[2], {}).get("error_count", 0))
except Exception:
    print(0)
PYEOF2
) 2>/dev/null || err_count=0
	if [ "${err_count:-0}" -gt 10 ]; then
		log "LOG_HEALTH: skipping ${node} via ${transit:-direct} (${err_count} recent errors)"
		return 1  # unhealthy, skip
	fi
	return 0  # healthy
}

# _parse_speed_ratings: read `surflare nodes --speed` output on stdin,
# emit the raw "City=Rating;City=Rating" value (the caller assigns it to
# NODE_SPEED_RATINGS directly -- never eval'd).  Unrated cities are
# emitted as City=unrated so callers can distinguish "probed, no rating"
# from "not in table".
# Table lines look like: "  🇺🇸 Dallas  Excellent" or "  🇺🇸 New York"
# (multi-word cities are kept whole; the last word, when alphabetic and
# not part of the city, is the rating).
_parse_speed_ratings() {
	local _line _rating _city _out="" _w _city_words=""
	while IFS= read -r _line; do
		# Strip everything outside printable ASCII (flags, emoji):
		# the CLI table is emoji-flag + ASCII city + ASCII rating.
		_line=$(printf '%s' "$_line" | tr -cd '\11\12\15\40-\176' | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')
		[ -z "$_line" ] && continue
		local _words
		read -r -a _words <<< "$_line"
		[ "${#_words[@]}" -lt 1 ] && continue
		# Drop a leading ISO country code token (survived emoji strip)
		case "${_words[0]}" in [A-Z][A-Z]) _words=("${_words[@]:1}") ;; esac
		[ "${#_words[@]}" -lt 1 ] && continue
		# Last word: rating if it matches the vocabulary, else unrated
		_rating="unrated"
		case "${_words[$(( ${#_words[@]} - 1 ))]}" in
			Excellent|Good|Fair|Poor)
				_rating="${_words[$(( ${#_words[@]} - 1 ))]}"
				_words=("${_words[@]:0:$(( ${#_words[@]} - 1 ))}")
				;;
		esac
		_city_words=""
		for _w in "${_words[@]}"; do
			_city_words="${_city_words:+${_city_words} }${_w}"
		done
		# Skip headers, dedicated IPs, markers, group labels
		case "$_city_words" in
			''|*'('*|*[0-9]*|'★'*|'🔒'*|'Auto Best'|'Dedicated'*|'Recommended'*|'Europe'|'APAC'|'Middle East And Africa'|'Loading'*|'Speed test'*)
				continue
				;;
		esac
		# Unrated rows (probe could not measure this city) are still
		# recorded so _rotate_node can tell "probed, no verdict" apart
		# from "absent from the table".
		_out="${_out:+${_out};}${_city_words}=${_rating}"
	done
	# Emit the raw value only -- the caller assigns it directly.
	# Never emit a shell assignment: this string derives from external
	# command output and must not be eval'd.
	printf '%s\n' "$_out"
}

# _speed_probe_nodes: run the live relay probe and populate
# NODE_SPEED_RATINGS (semicolon-separated City=Rating pairs).  Bounded by
# SPEED_PROBE_TIMEOUT; any failure leaves ratings empty so _rotate_node
# falls back to legacy sequential order.  Writes /run state for stats.
_speed_probe_nodes() {
	NODE_SPEED_RATINGS=""
	local _probe_out
	_probe_out=$(timeout "$SPEED_PROBE_TIMEOUT" surflare nodes --speed 2>/dev/null)
	[ -z "$_probe_out" ] && return 1
	NODE_SPEED_RATINGS=$(_parse_speed_ratings <<< "$_probe_out")
	[ -n "${NODE_SPEED_RATINGS:-}" ] || return 1
	return 0
}

# _rating_for_city CITY: echo the rating for CITY from NODE_SPEED_RATINGS
# (or "absent").  Walks the semicolon-separated table entry by entry so
# multi-word city names stay whole -- no whitespace splitting, no regex.
_rating_for_city() {
	local _want="$1" _table="${NODE_SPEED_RATINGS:-}" _entry _name _val
	while [ -n "$_table" ]; do
		_entry="${_table%%;*}"
		[ "$_entry" = "$_table" ] && _table="" || _table="${_table#*;}"
		_name="${_entry%%=*}"
		_val="${_entry#*=}"
		if [ "$_name" = "$_want" ]; then
			printf '%s\n' "$_val"
			return 0
		fi
	done
	printf 'absent\n'
	return 0
}

_rotate_node() {
	local n=${#NODE_CANDIDATES[@]}
	if [ "$n" -le 1 ]; then
		return
	fi
	local prev="${_active_node}"
	local effective_transit
	# Refresh so a transit change made by connect_vpn mid-run is reflected.
	_refresh_effective_transit
	effective_transit="$_effective_transit"
	# Live relay probe: reconnect teardown costs 14-30s per attempt, and a
	# dead node costs a full cycle.  `surflare nodes --speed` probes every
	# node relay in ~40s and reports a rating; filter candidates through
	# it before rotating.  Probe failure or empty ratings fall back to
	# legacy sequential rotation -- never strand rotation on missing data.
	if [ "${SPEED_PROBE_ENABLED:-1}" -eq 1 ]; then
		_speed_probe_nodes
		# No candidate rated Excellent/Good anywhere: the relay fleet
		# is uniformly degraded or the ratings are stale.  Either way
		# the filter has nothing to offer -- clear it and fall back to
		# legacy sequential order instead of skipping every node.
		if [ -n "${NODE_SPEED_RATINGS:-}" ]; then
			local _any_good=0 _ci _cr
			for _ci in "${NODE_CANDIDATES[@]}"; do
				_cr=$(_rating_for_city "$_ci")
				if [ "${_cr:-}" = "Excellent" ] || [ "${_cr:-}" = "Good" ]; then
					_any_good=1
					break
				fi
			done
			[ "$_any_good" -eq 1 ] || {
				log "Speed probe: no candidate rated Excellent/Good, falling back to sequential rotation"
				NODE_SPEED_RATINGS=""
			}
		fi
	fi
	local tried=0
	while [ "$tried" -lt "$n" ]; do
		_node_idx=$(( (_node_idx + 1) % n ))
		tried=$((tried + 1))
		if [ -n "$effective_transit" ] && \
		   [ "${NODE_CANDIDATES[$_node_idx]}" = "$effective_transit" ]; then
			continue
		fi
		# Skip nodes with recent urltest errors (log-based real-time health)
		if ! _node_is_log_healthy "${NODE_CANDIDATES[$_node_idx]}" "$effective_transit"; then
			continue
		fi
		# Live speed rating: only rotate onto nodes the probe rates
		# Excellent or Good.  Unrated/poor nodes are skipped -- unless
		# NO rated candidate exists, then fall through to legacy order
		# (a stale/failed probe must not strand rotation).
		if [ "${SPEED_PROBE_ENABLED:-1}" -eq 1 ] && [ -n "${NODE_SPEED_RATINGS:-}" ]; then
			local _cand="${NODE_CANDIDATES[$_node_idx]}"
			local _speed_rating
			_speed_rating=$(_rating_for_city "$_cand")
			if [ "${_speed_rating:-unrated}" != "Excellent" ] && [ "${_speed_rating:-unrated}" != "Good" ]; then
				continue
			fi
		fi
		break
	done
	# Verify the selected node is actually healthy (not a fallthrough to unhealthy)
	if ! _node_is_log_healthy "${NODE_CANDIDATES[$_node_idx]}" "$effective_transit"; then
		log "WARN: all nodes unhealthy, keeping ${prev} (last tried ${NODE_CANDIDATES[$_node_idx]})"
		_active_node="$prev"
		# All nodes unhealthy: connect_vpn will check surflare status
		# for auth need before reconnecting.
	else
		_active_node="${NODE_CANDIDATES[$_node_idx]}"
	fi
	log "Node rotation: ${prev} -> ${_active_node} ($((_node_idx + 1))/${n})"
	_stats_rotations=$((_stats_rotations + 1))
	printf '%s	%d\n' "$_active_node" "$_node_idx" > "$ROTATION_STATE" 2>/dev/null || true
}

# _line_congested: true when the local CN-direct path is degraded
# (uplink saturation / bufferbloat, e.g. background bulk traffic).
# Measured against two CN DNS anycasts that never ride the tunnel:
# loss or latency far above the normal <40ms baseline is the
# congestion signature.  A reconnect cannot fix the ISP line and each
# one kills every LAN stream (full conntrack flush), so callers use
# this to hold reconnects instead of churning.  Congestion is
# line-wide: every PARSEABLE target must be degraded, so a single
# blocked or dead anycast endpoint fails open and recovery is never
# blocked.  A target whose ping output cannot be parsed is skipped
# (its state is unknown, not evidence); zero parseable targets, an
# empty target list, or a missing ping all fail open (return 1) --
# an unmeasurable line must not block recovery.
_line_congested() {
	local _t _out _loss _avg _bad=0 _parsed=0
	command -v ping >/dev/null 2>&1 || return 1
	[ -n "$CONGESTION_PROBE_TARGETS" ] || return 1
	for _t in $CONGESTION_PROBE_TARGETS; do
		_out=$(ping -c 3 -W 1 "$_t" 2>/dev/null)
		_loss=$(printf '%s\n' "$_out" | sed -n 's/.*received, \([0-9]*\)% packet loss.*/\1/p' | head -1)
		case "$_loss" in ''|*[!0-9]*) continue ;; esac
		_parsed=$((_parsed + 1))
		if [ "$_loss" -ge "$CONGESTION_LOSS_MAX" ]; then
			_bad=$((_bad + 1))
		else
			# busybox prints "round-trip min/avg/max = 8.4/9.2/12.1 ms";
			# take the integer part of avg to stay POSIX-numeric.
			_avg=$(printf '%s\n' "$_out" | grep -o '= [0-9.]*/[0-9.]*/' | head -1 | cut -d/ -f2 | cut -d. -f1)
			case "$_avg" in ''|*[!0-9]*)
				# latency unknown: the target is not evidence in
				# either direction, so undo the parsed count
				_parsed=$((_parsed - 1))
				continue
				;;
			esac
			[ "$_avg" -ge "$CONGESTION_RTT_MAX" ] && _bad=$((_bad + 1))
		fi
	done
	[ "$_parsed" -gt 0 ] && [ "$_bad" -eq "$_parsed" ]
}

# _in_dwell_storm: true when the last STORM_DWELL_SESSIONS sessions all
# died younger than STORM_DWELL_MAX -- the relay layer is killing every
# node fast (the Asian-evening pattern). While true, proactive node-error
# rotation is suppressed: in that state urltest probe failures fire en
# masse while user traffic still flows, and rotating churns working
# sessions (each reconnect costs the LAN 15-30s). Hard forwarding
# failures still reconnect normally; the gate only removes the
# proactive churn. Clears itself as soon as one session outlives the
# threshold and enters the history.
_in_dwell_storm() {
	local _d _n _seen=0 _all_short=1 _lines
	# Missing or unreadable history fails open (no storm): suppression is
	# a last-resort lever, and a cold ring carries no evidence either way.
	[ -r "$DWELL_HISTORY" ] || return 1
	# wc -l output is stripped: BusyBox right-aligns counts on some
	# builds and the case guard below would reject the leading spaces.
	_n=$(( $(wc -l < "$DWELL_HISTORY" 2>/dev/null || echo 0) + 0 ))
	case "$_n" in ''|*[!0-9]*) return 1 ;; esac
	[ "$_n" -ge "$STORM_DWELL_SESSIONS" ] || return 1
	# Only the last STORM_DWELL_SESSIONS lines are read, so a ring that
	# grew past its bound cannot skew the verdict with stale sessions.
	# The file is read once here: command substitution strips trailing
	# newlines, so a trailing blank line makes the loop below see fewer
	# lines than tail emitted -- the _seen check fails open on that.
	# tail failing (or returning nothing) fails open -- same way.
	_lines=$(tail -n "$STORM_DWELL_SESSIONS" "$DWELL_HISTORY" 2>/dev/null)
	[ -n "$_lines" ] || return 1
	while IFS= read -r _d; do
		case "$_d" in ''|*[!0-9]*) return 1 ;; esac
		_seen=$((_seen + 1))
		[ "$_d" -lt "$STORM_DWELL_MAX" ] 2>/dev/null || { _all_short=0; break; }
	done <<< "${_lines%$'\n'}"
	[ "$_seen" -eq "$STORM_DWELL_SESSIONS" ] || return 1
	[ "$_all_short" -eq 1 ]
}

# Proactive node-error rotation: urltest error_count is probe noise
# (1.1.1.1 / relay 503), not LAN tproxy death. Do not raise fail_count.
# If every candidate is also noisy across NODE_ERR_STORM_CONSECUTIVE
# cycles, enter relay-wide storm cooldown. NODE_ERR_COOLDOWN prevents
# re-trigger on stale data before the cron refreshes the health file.
_handle_proactive_node_rotation() {
	local _now="$1"
	[ "$_now" -ge "${_node_err_cooldown_until:-0}" ] || return 0
	[ -f "$NODE_HEALTH_FILE" ] || return 0
	[ -n "$_active_node" ] || return 0
	local _nh_mtime _nh_age
	_nh_mtime=$(stat -c %Y "$NODE_HEALTH_FILE" 2>/dev/null || echo 0)
	_nh_age=$(( _now - _nh_mtime ))
	# Skip if file is stale or was written before the last rotation (stale data
	# from the previous node that the cron has not refreshed yet).
	[ "${_nh_age:-9999}" -le "$NODE_HEALTH_WINDOW" ] || return 0
	[ "$_nh_mtime" -ge "${_node_err_rotate_ts:-0}" ] || return 0
	# Refresh transit so a change made by connect_vpn mid-run is reflected.
	_refresh_effective_transit
	local _cur_key
	_cur_key=$(_node_log_key "$_active_node" "$_effective_transit")
	# Build candidate keys as a JSON array for unambiguous jq iteration.
	local _cand_json="[]" _c
	for _c in "${NODE_CANDIDATES[@]}"; do
		[ "$_c" = "$_active_node" ] && continue
		[ "$_c" = "$_effective_transit" ] && continue
		_cand_json=$(jq --arg k "mh_via_${_effective_transit}_to_${_c}" '. + [$k]' <<< "$_cand_json" 2>/dev/null) || _cand_json="[]"
	done
	# . as $root saves the root object before map(); inside map(. as $k | ...)
	# the . is the current string element, so .nodes[$k] would index a string
	# and jq aborts. $root.nodes[$k] indexes the original root. Absent key = 0
	# = healthy; >=1 healthy candidate triggers rotation.
	local _nh_read
	_nh_read=$(jq -r --arg cur "$_cur_key" --argjson keys "$_cand_json" --argjson hmax "$NODE_ERR_HEALTHY_MAX" '
	    . as $root | [ ($root.nodes[$cur].error_count // 0),
	      ($keys | map(. as $k | ($root.nodes[$k].error_count // 0)) | map(select(. <= $hmax)) | length)
	    ] | @tsv
	' "$NODE_HEALTH_FILE" 2>/dev/null) || _nh_read=$'0\t0'
	local _cur_err _other_healthy
	_cur_err=$(printf '%s' "$_nh_read" | cut -f1)
	_other_healthy=$(printf '%s' "$_nh_read" | cut -f2)
	local _other_total=$(( ${#NODE_CANDIDATES[@]} - 1 ))
	if [ "${_cur_err:-0}" -ge "$NODE_ERR_ROTATE_THRESHOLD" ]; then
		# urltest error_count is probe noise (1.1.1.1 / relay 503),
		# not LAN tproxy death.  Do not raise fail_count.  If every
		# candidate is also noisy, count toward relay-wide cooldown.
		if [ "${_other_healthy:-0}" -lt 1 ] && [ "$_other_total" -gt 0 ]; then
			_node_err_consecutive=$((_node_err_consecutive + 1))
			log "urltest all-unhealthy consecutive=${_node_err_consecutive}/${NODE_ERR_STORM_CONSECUTIVE} (not rotating on probe counts)"
			if [ "$_node_err_consecutive" -ge "$NODE_ERR_STORM_CONSECUTIVE" ]; then
				log "Relay-wide degradation: entering storm cooldown"
				_enter_storm_cooldown "node-error-relay-wide"
				_node_err_consecutive=0
			fi
		else
			_node_err_consecutive=0
		fi
		_node_err_cooldown_until=$(( _now + NODE_ERR_COOLDOWN ))
		_node_err_rotate_ts=$_now
	else
		_node_err_consecutive=0
	fi
}

connect_vpn() {
	# A reconnect is a new session: the PROXY_BROKEN confirmation window was
	# measured against the tunnel that just went away, so carrying its start
	# time into the next cycle makes the window look already expired and the
	# reconnect skips the confirmation it exists to require.
	_pb_grace_since=0
	# flock prevents concurrent calls from watchdog loop and systemd-sleep post hook
	(
		flock -n 9 || {
			log "connect_vpn already running, skipping"
			exit 2
		}

		# Rollback flag: use_legacy_settle reverts O1 to fixed sleep
		local _use_poll
		if [ -f /etc/surflare/use_legacy_settle ]; then
			_use_poll=0
		else
			_use_poll=1
		fi

		# Tombstone FIRST -- before any proxy teardown.  The window between
		# proxy death and tombstone causes ECONNREFUSED for LAN CN traffic
		# (tproxy rules still active, :10800 dead).  Tombstoning before
		# disconnect covers the entire teardown window.
		_tombstone_tproxy

		log "Tombstoning tproxy, disconnecting, flushing nftables..."
		if ! timeout -k "$DISCONNECT_KILL_GRACE" "$DISCONNECT_TIMEOUT" surflare disconnect 2>/dev/null; then
			log "disconnect returned non-zero (may not have been connected), continuing cleanup..."
		fi
		sleep "$DISCONNECT_SETTLE"

		log "Killing remaining processes..."
		killall surflare surflare-proxy sexpect 2>/dev/null
		wait_for_exit surflare
		wait_for_exit surflare-proxy

		# Stop the proxy log monitor and clear 503 storm state.  Without
		# this, the old 503 count persists across reconnects and causes
		# every post-reconnect health check to immediately re-trigger
		# PROXY_BROKEN, cascading through all nodes without recovery.
		_stop_proxy_log_monitor

		# Scoped conntrack flush after proxy death (see
		# _scoped_conntrack_flush): loopback upstream flows (the
		# 7440s-timeout saturation source), ct-marked tproxy flows,
		# and server-endpoint flows.  CN-direct LAN flows and bypassed
		# connections SURVIVE -- the old full -F killed them with
		# every reconnect, which is how ark/deepseek/cloudflared died
		# alongside the VPN they never used.
		_scoped_conntrack_flush
		log "conntrack scoped flush attempted (best effort: loopback + tproxy-marked + server endpoints)"

		# Flush residual nftables/routing rules that surflare disconnect may have missed.
		# Without this, all TCP/UDP traffic stays fwmark'd -> routed to table 100 -> loopback
		# -> ECONNREFUSED, causing "Account check failed" on the next connect attempt.
		log "Flushing residual nftables rules and policy routing..."
		_remove_surflare_table || exit $?
		# Loop: ip rule del only removes one entry at a time; drain all matching rules
		local rule_count=0
		while ip rule del fwmark 0x1 lookup 100 2>/dev/null; do
			rule_count=$((rule_count + 1))
		done
		while ip -6 rule del fwmark 0x1 lookup 100 2>/dev/null; do
			rule_count=$((rule_count + 1))
		done
		[ "$rule_count" -gt 0 ] && log "Removed ${rule_count} residual ip rule(s) fwmark 0x1 lookup 100"
		ip route flush table 100 2>/dev/null || true

		# O3 (v3.2): token refresh gated by file timestamp. Runs in
		# direct-routing window (nft flushed, API reachable via ISP).
		# File-based because this subshell's variable updates are lost on exit.
		# Only writes timestamp on success; failure must not suppress retry.
		# Reactive auth: binary manages JWT renewal (detour_refresh.go).
		# Watchdog only calls refresh_auth when binary reports auth needed.
		# Three triggers: (1) not logged in, (2) session expired,
		# (3) subscription expired (log only, do not refresh).
		# Known limitation: if binary renewal fails silently (no disconnect),
		# watchdog has no detection mechanism.  Accepted tradeoff: binary
		# is observed to disconnect on renewal failure ("Session renewal
		# failed, disconnecting VPN"), so silent failure is unlikely.
		rm -f /run/surflare_urltest_all_unhealthy 2>/dev/null  # transitional: previous version created this
		local _auth_status _status_rc=0 _need_auth=0
		_auth_status=$(timeout 5 surflare status 2>&1) || _status_rc=$?
		if [ "$_status_rc" -eq 124 ]; then
			# timeout: binary hung or not running -- auth likely needed
			log "connect_vpn: surflare status timed out (rc=124)"
			_need_auth=1
		elif [ "$_status_rc" -ne 0 ]; then
			# non-zero exit: binary errored -- treat as auth needed
			log "connect_vpn: surflare status failed (rc=${_status_rc})"
			_need_auth=1
		fi
		# Auth expired flag: proxy log detected "authentication required".
		# Forces _need_auth=1 even if surflare status reports OK.
		# Flag cleared HERE (single clear point, no race with main loop).
		if [ -f "$AUTH_EXPIRED_FILE" ]; then
			log "connect_vpn: auth expired (proxy reported authentication required)"
			_need_auth=1
			rm -f "$AUTH_EXPIRED_FILE"
		fi
		# Check subscription first (do NOT refresh, just log)
		if echo "$_auth_status" | grep -qiE "subscription.*not active|not active.*subscription"; then
			log "WARN: subscription expired, manual renewal required"
			log "Visit https://www.surflare.com to renew"
			echo "subscription" > /run/surflare_auth_fail_signal 2>/dev/null || true
		elif [ "$_need_auth" -eq 1 ] \
		   || echo "$_auth_status" | grep -qiE "not logged in|session expired|not authenticated"; then
			log "connect_vpn: auth needed (status_rc=${_status_rc})"
			refresh_auth
			_auth_rc=$?
			if [ "$_auth_rc" -eq 0 ]; then
				date +%s > "$LAST_REFRESH_FILE"
			elif [ "$_auth_rc" -eq 2 ]; then
				log "refresh_auth FATAL (rate-limit/creds/expired), signaling parent"
				echo "fatal" > /run/surflare_auth_fail_signal 2>/dev/null || true
			else
				log "refresh_auth failed (retryable), will retry next cycle"
				echo "retryable" > /run/surflare_auth_fail_signal 2>/dev/null || true
			fi
		fi

		if [ -f "/sys/class/net/${WIFI_INTERFACE}/threaded" ] && \
		   [ "$(cat "/sys/class/net/${WIFI_INTERFACE}/threaded" 2>/dev/null)" != "1" ]; then
			echo 1 > "/sys/class/net/${WIFI_INTERFACE}/threaded" 2>/dev/null || true
		fi

		local effective_transit="$TRANSIT"
		if [ ${#TRANSIT_CANDIDATES[@]} -gt 0 ] && [ -z "$TRANSIT" ]; then
			effective_transit=$(get_cached_transit)
			[ -z "$effective_transit" ] && effective_transit="${TRANSIT_CANDIDATES[0]}"
			log "Using transit: ${effective_transit} (from cache or first candidate)"
		fi
		local use_node="${_active_node:-$NODE}"
		if [ -n "$effective_transit" ] && [ "$use_node" = "$effective_transit" ]; then
			log "Skipping transit ${effective_transit} (same as node), using direct"
			effective_transit=""
		fi
		printf '%s\n' "${effective_transit:-off}" > /run/surflare_last_transit 2>/dev/null || true
		# Unarm killswitch output chain for API access, forward chain
		# stays intact.  Only the output chain (policy drop) is removed
		# so surflare connect can reach its API.  The forward chain
		# continues blocking non-whitelisted LAN forwarding throughout.
		# After connect, _reinstall_killswitch_output recreates the
		# output chain without touching sets or forward chain.
		local _ks_was_armed=0
		if nft list table inet killswitch >/dev/null 2>&1; then
			_unarm_killswitch_output
			local _unarm_rc=$?
			[ "$_unarm_rc" -eq 0 ] || exit "$_unarm_rc"
			_ks_was_armed=1
			log "connect_vpn: killswitch output unarmed for API access"
		fi
		# The CLI matches --node against the catalog row literally; a
		# renamed dedicated row (ISP suffix) makes a base-name connect
		# generate a config sing-box refuses to start.  Resolve after
		# the killswitch unarm above so the fallback catalog read can
		# reach the API; the sync-written map needs no access at all.
		use_node=$(_resolve_node_catalog_name "$use_node")
		log "Connecting to ${use_node} mode=${MODE:-global} transit=${effective_transit:-off} (daemon mode)..."
		# Raise fd limit before spawning the proxy process.  procd_set_param
		# limits in init.d sets rlimit on the watchdog script, but
		# surflare connect --daemon daemonizes and may break fork inheritance.
		# So this best-effort bump is NOT sufficient alone; the real
		# guarantee is the ulimit in the wrapper, run in the proxy exec.
		ulimit -n 65535 2>/dev/null || true
		if ! _ensure_wrapper; then
			log "FATAL: wrapper restore failed, aborting connect to prevent traffic leak"
			# Leaving here without the re-arm keeps the output chain unarmed:
			# the forward chain still blocks the LAN, but the router itself
			# would route outside the tunnel, and _killswitch_armed is still 1
			# so no tick would repair it.
			[ "$_ks_was_armed" -eq 1 ] && _reinstall_killswitch_output
			return 1
		fi
		if ! surflare connect --node "$use_node" \
			${MODE:+--mode "$MODE"} \
			${effective_transit:+--transit "$effective_transit"} \
			--daemon 9>&- 200>&-; then
			log "Connection failed, will retry on next check cycle"
			[ "$_ks_was_armed" -eq 1 ] && _reinstall_killswitch_output
			return 1
		fi
		if [ "$_ks_was_armed" -eq 1 ]; then
			local _rearm_rc=0
			_reinstall_killswitch_output || _rearm_rc=$?
			if [ "$_rearm_rc" -ne 0 ]; then
				log "WARN: connect aborted: killswitch output rearm failed (rc=$_rearm_rc)"
				exit "$_rearm_rc"
			fi
			log "connect_vpn: killswitch output reinstalled after connect"
		fi
		# Immediately, before the settle poll and before either settle
		# branch: the LAN is already pointed at this proxy, and the legacy
		# branch returns without passing any other call site.  No-ops while
		# the table or its output chain is still missing.
		_patch_surflare_self_dial_guard
		# Load CN output bypass immediately after Phase 1 table creation.
		# surflare connect has already created inet surflare with the output
		# chain catchall (mark->reroute->tproxy).  Without cn_output, CN
		# outbound traffic hits the catchall during the Phase 2 data-plane
		# settle window (~60s), causing sing-box loopback rejects.
		# Loading here shrinks the gap from ~2min to <1s.
		_exempt_cn_output
		_install_cn_dns_direct
		# The proxy's inet surflare table now handles output routing; killswitch
		# O1 (v3.2): poll-based readiness with data-plane verification.
		# Phase 1: wait for local state (process/nftables/routing).
		# Phase 2: verify data-plane forwarding (surflare ping through tunnel).
		# Uses surflare ping instead of relay connection counting (ss) because
		# relay TCP establishment does not guarantee data forwarding -- auth
		# staleness passes relay count but fails ping.
		if [ "$_use_poll" -eq 1 ]; then
			local _ready_wait=0
			while [ "$_ready_wait" -lt "$CONNECT_SETTLE" ]; do
				if check_vpn_local_state; then
					log "Local state ready after ${_ready_wait}s, waiting for data-plane..."
					_raise_proxy_fd_limit
					_patch_surflare_self_dial_guard
					break
				fi
				sleep 1
				_ready_wait=$((_ready_wait + 1))
			done
			if [ "$_ready_wait" -ge "$CONNECT_SETTLE" ]; then
				log "VPN establishment timed out: not ready after ${CONNECT_SETTLE}s"
				[ "$_ks_was_armed" -eq 1 ] && _reinstall_killswitch_output
				return 1
			fi
			# Phase 2: verify data-plane forwarding with surflare ping.
			# Replaces relay connection counting (ss), which only checks TCP
			# establishment, not actual forwarding.  When auth is stale the
			# relay accepts TCP handshakes but drops data -- relay count
			# passes but external probes all time out.  surflare ping sends
			# TCP SYN through the tunnel and catches this.
			# Working tunnel: ping returns in 1-2s (first probe succeeds).
			# Broken tunnel: each probe times out after 5s; timeout(1) caps
			# each attempt at 8s to avoid blocking the full 20s.
			# Uses $SECONDS (bash builtin, seconds since shell start) to
			# track wall-clock elapsed time, not loop-counter approximations.
			local _ping_start=$SECONDS _ping_elapsed=0 _ping_ready=0
			while [ "$_ping_elapsed" -lt "$DATAPLANE_SETTLE" ]; do
				if timeout 8 surflare ping google.com -p 443 2>&1 \
					| grep -q 'Loss:[[:space:]]*0\.0%'; then
					_ping_elapsed=$((SECONDS - _ping_start))
					_ping_ready=1
					log "Data-plane ready: ping OK after ${_ping_elapsed}s"
					break
				fi
				_ping_elapsed=$((SECONDS - _ping_start))
				if [ $((_ping_elapsed % 10)) -eq 0 ] && [ "$_ping_elapsed" -gt 0 ]; then
					local _conn_count
					_conn_count=$(ss -tnp state established 2>/dev/null | grep -c surflare)
					log "Waiting for data-plane: ${_ping_elapsed}s (${_conn_count} surflare conns)"
				fi
				sleep 2
				_ping_elapsed=$((SECONDS - _ping_start))
			done
			if [ "$_ping_ready" -eq 0 ]; then
				log "WARN: data-plane not ready after ${_ping_elapsed}s (limit ${DATAPLANE_SETTLE}s), proceeding anyway"
			fi
			log "VPN ready after ${_ready_wait}s (CONNECT_SETTLE ceiling: ${CONNECT_SETTLE}s, data-plane: ${_ping_elapsed}s)"
		else
			local _settle_start=$SECONDS
			sleep "$CONNECT_SETTLE"
			if ! _proc_alive surflare-proxy >/dev/null 2>&1; then
				log "VPN establishment timed out: surflare-proxy not running after ${CONNECT_SETTLE}s"
				[ "$_ks_was_armed" -eq 1 ] && _reinstall_killswitch_output
				return 1
			fi
			log "VPN settle wait: ${CONNECT_SETTLE}s (actual: $(( SECONDS - _settle_start ))s)"
		fi

		compute_proxy_affinity
		_remove_dns_fallback
		local proxy_pid
		proxy_pid=$(_pids_by_comm surflare-proxy | head -1)
		if [ -n "$proxy_pid" ] && [ -n "$PROXY_CPU_SET" ]; then
			taskset -apc "$PROXY_CPU_SET" "$proxy_pid" >/dev/null 2>&1 &&
				log "Pinned surflare-proxy (PID ${proxy_pid}) to CPUs ${PROXY_CPU_SET}" || true
		fi

		if [ -n "$DESKTOP_CPU_SET" ]; then
			local irq pinned=0
			# shellcheck disable=SC2013  # word-split intentional: iterating over IRQ numbers
			for irq in $(grep iwlwifi /proc/interrupts | awk -F: '{gsub(/^[[:space:]]+/,"",$1); print $1}'); do
				if echo "$DESKTOP_CPU_SET" > "/proc/irq/${irq}/smp_affinity_list" 2>/dev/null; then
					pinned=$((pinned + 1))
				fi
			done
			[ "$pinned" -gt 0 ] && log "Pinned ${pinned} iwlwifi IRQ(s) to CPUs ${DESKTOP_CPU_SET}"
		fi

		_setup_chnroute

		# Load sw_lan_tproxy and killswitch tables immediately after connect.
		# Previously these were only loaded on the first healthy health check
		# cycle, leaving LAN devices without tproxy rules for 30+ seconds.
		if ! nft list table inet sw_lan_tproxy >/dev/null 2>&1; then
			local _tproxy_rc=0
			_restore_tproxy || _tproxy_rc=$?
			if [ "$_tproxy_rc" -ne 0 ]; then
				log "WARN: connect aborted: LAN tproxy install failed (rc=$_tproxy_rc)"
				exit "$_tproxy_rc"
			fi
			_update_bypass_devices
		fi
		if ! nft list table inet killswitch >/dev/null 2>&1; then
			local _install_rc=0
			_install_killswitch || _install_rc=$?
			if [ "$_install_rc" -ne 0 ]; then
				log "WARN: connect aborted: killswitch install failed (rc=$_install_rc)"
				exit "$_install_rc"
			fi
		fi
		_ensure_gmail_smtp_ks
		_ensure_surflare_control_ks
		_install_cn_dns_direct

		exit 0
	) 9>"$LOCK_FILE" 200>&-
	return $?
}

# --- Packet trace integration (conditional nflog capture) ---
_trace_active=0
_trace_pcap=""
_trace_tcpdump_pid=""
_trace_table="inet watchdog_trace"
_trace_group=12346

start_packet_trace() {
	[ "${_trace_active:-0}" -eq 1 ] && return 0

	# Ensure nfnetlink_log kernel module is loaded (nft log ... group N
	# requires it; on early boot the module may not be auto-loaded yet,
	# causing nft -f to fail with "No such file or directory").
	modprobe nfnetlink_log 2>/dev/null || true

	local ts
	ts=$(date +%Y%m%d_%H%M%S)
	_trace_pcap="/tmp/surflare_watchdog_${ts}.pcap"

	# Clean stale pcaps (keep last 5, delete older than 30 min)
	find /tmp -name 'surflare_watchdog_*.pcap' -mmin +30 -delete 2>/dev/null || true
	find /tmp -name 'surflare_watchdog_*.pcap.err' -mmin +30 -delete 2>/dev/null || true

	# Defensive cleanup: remove orphaned table from previous SIGKILL
	nft delete table "$_trace_table" 2>/dev/null || true

	# Resolve probe destination IPs (same hosts as check_vpn_health)
	local probe_ips="" ip ips ip_set=""
	for host in google.com www.google.com 1.1.1.1 1.0.0.1 \
	            ifconfig.co icanhazip.com myip.wtf; do
		# Filter to bare IPv4 only: busybox nslookup prints "127.0.0.1:53" (colon
		# format) while GNU nslookup uses "127.0.0.1#53" (hash format).  Both :#
		# variants must be excluded; the original /#/ check missed the colon form,
		# causing "127.0.0.1:53" to enter the nft ip daddr set, which nft parses
		# as a mapping expression -> "mapping outside of map context" -> trace fail.
		ips=$(nslookup "$host" 2>/dev/null \
			| awk '/^Address:/{if ($2 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) print $2}' \
			| sort -u || true)
		[ -n "$ips" ] && probe_ips="$probe_ips $ips"
	done
	probe_ips=$(echo "$probe_ips" | tr ' ' '\n' | sort -u | tr '\n' ' ')

	if [ -z "$probe_ips" ]; then
		log "Packet trace: cannot resolve any probe IPs, skipping"
		return 1
	fi

	for ip in $probe_ips; do
		ip_set="${ip_set:+$ip_set, }$ip"
	done

	# Bitwise OR preserves surflare's fwmark 0x1 for VPN routing
	if ! nft -f - <<EOF
table $_trace_table {
    chain output {
        type filter hook output priority mangle;
        meta nfproto ipv4 ip daddr { $ip_set } tcp dport { 80, 443 } ct mark set ct mark | 0xface log prefix "WD_TRACE_OUT" group $_trace_group
    }
    chain input {
        type filter hook input priority mangle;
        ct mark & 0xface == 0xface log prefix "WD_TRACE_IN" group $_trace_group
    }
}
EOF
	then
		log "Packet trace: nft rule install failed"
		return 1
	fi

	tcpdump -i "nflog:$_trace_group" -w "$_trace_pcap" \
		2>"${_trace_pcap}.err" 9>&- 200>&- &
	_trace_tcpdump_pid=$!

	local ready=0 _si=0
	while [ "$_si" -lt 20 ]; do
		if kill -0 "$_trace_tcpdump_pid" 2>/dev/null; then
			ready=1; break
		fi
		sleep 1
		_si=$((_si + 1))
	done

	if [ "$ready" -eq 1 ]; then
		_trace_active=1
		log "Packet trace started: pcap=$_trace_pcap"
	else
		log "Packet trace failed to start (tcpdump error)"
		nft delete table "$_trace_table" 2>/dev/null || true
		_trace_active=0
	fi
}

stop_packet_trace() {
	[ "${_trace_active:-0}" -eq 0 ] && return 0

	if [ -n "${_trace_tcpdump_pid:-}" ]; then
		kill "$_trace_tcpdump_pid" 2>/dev/null || true
		local waited=0
		while kill -0 "$_trace_tcpdump_pid" 2>/dev/null && [ $waited -lt 10 ]; do
			sleep 1; waited=$((waited + 1))
		done
		kill -0 "$_trace_tcpdump_pid" 2>/dev/null && \
			kill -9 "$_trace_tcpdump_pid" 2>/dev/null || true
		wait "$_trace_tcpdump_pid" 2>/dev/null  # reap zombie
		_trace_tcpdump_pid=""
	fi

	nft delete table "$_trace_table" 2>/dev/null || true
	_trace_active=0
	log "Packet trace stopped: pcap=$_trace_pcap"
}

_manage_trace() {
	local health="$1"
	local is_healthy=0
	case "$health" in
		OK|TUNNEL_OK) is_healthy=1 ;;
		"") ;;
		LOCAL_FAIL|CN) ;;
		*) ;;  # unknown: do not assume healthy
	esac

	if [ "$is_healthy" -eq 1 ]; then
		[ "${_trace_active:-0}" -eq 1 ] && stop_packet_trace
		return 0
	fi

	if [ "$health" = "LOCAL_FAIL" ] || [ "$health" = "TCP_BLOCK" ] || [ "$health" = "PROXY_BROKEN" ]; then
		[ "${_trace_active:-0}" -eq 0 ] && start_packet_trace
	fi
	# CN and "": caller handles fail_count logic, start on first failure
}

_check_trace_alive() {
	[ "${_trace_active:-0}" -eq 0 ] && return 0
	if ! kill -0 "$_trace_tcpdump_pid" 2>/dev/null; then
		log "WARNING: tcpdump died (PID $_trace_tcpdump_pid), cleaning up"
		wait "$_trace_tcpdump_pid" 2>/dev/null  # reap zombie
		nft delete table "$_trace_table" 2>/dev/null || true
		_trace_active=0
		_trace_tcpdump_pid=""
	fi
}

# --source-only: stop here when sourced by test harnesses.  This must
# sit before the wake-hook/daemon top-level code below: the arg-reject
# there exits on any non-empty $1, and "--source-only" is a non-empty
# $1, so a return placed later never gets a chance to run.
if [ "${_SOURCE_ONLY:-0}" -eq 1 ]; then
	# shellcheck disable=SC2317  # return works when sourced, exit when executed
	return 0 2>/dev/null || exit 0
fi

# === Wake hook mode (called by systemd-sleep with $1=pre|post) ===
if [ "$1" = "pre" ]; then
	exit 0 # Nothing to do before sleep
fi

if [ "$1" = "post" ]; then
	log "System resumed, waiting for network..."
	if ! command -v nm-online >/dev/null 2>&1; then
		log "nm-online not available, waiting ${NETWORK_WAIT_FALLBACK}s then reconnecting..."
		sleep "$NETWORK_WAIT_FALLBACK"
		if connect_vpn; then
			log "Resume reconnect complete (no nm-online)"
		else
			log "Resume reconnect failed (no nm-online), watchdog will retry"
		fi
	elif nm-online -q -t "$NETWORK_WAIT_TIMEOUT" 2>/dev/null; then
		log "Network ready, triggering reconnect..."
		if connect_vpn; then
			log "Resume reconnect complete"
		else
			log "Resume reconnect failed, watchdog will retry"
		fi
	else
		log "Network not ready within ${NETWORK_WAIT_TIMEOUT}s, skipping reconnect (watchdog will retry)"
	fi
	exit 0
fi

# Reject unknown arguments to prevent accidental daemon start
_TEARDOWN_REQUESTED=0
case "${1:-}" in
'')
	;;
--teardown)
	# Answered once the functions it calls are defined, and deliberately
	# before the instance lock and the pidfile write below: the init script's
	# stop path and its deadman run this while the daemon is still alive and
	# holding both.  Rejected here it becomes dead code that logs success.
	_TEARDOWN_REQUESTED=1
	;;
*)
	echo "Usage: $0              (daemon mode)" >&2
	echo "       $0 pre|post     (called automatically by systemd-sleep)" >&2
	echo "       $0 --teardown   (called by the init script and its deadman)" >&2
	exit 2
	;;
esac

# === Daemon mode (started manually with no arguments) ===

# Prevent duplicate daemon instances
# kill -0 alone is insufficient: kernel PID recycling can make a stale PID
# appear live if an unrelated process reused it (observed: orphan subshell
# held PID after SIGKILL storm, causing false "already running" exit).
# Double-check: the live process must be a surflare_watchdog.sh process.
# /proc/PID/comm is "bash" for shebang-launched scripts (15-char limit),
# so we check /proc/PID/cmdline for the full script path instead.

# Install traps + define cleanup BEFORE any orphan kill.  Without this,
# SIGTERM arriving during Phase 1 (e.g. from a dying orphan's cleanup
# cascade) uses the default handler: silent terminate, no log, no
# teardown.  With traps set, any unexpected SIGTERM is logged and
# cleaned up properly.
storm_sleep_pid=""
_hc_tmp=""
_cleanup_done=0
# Set to 1 only after this process actually acquires the instance lock
# (see the INSTANCE_LOCK block below). A process that loses the race for
# the lock never starts the proxy, never touches nftables, and owns
# nothing that needs tearing down; without this guard cleanup() cannot
# tell that case apart from a real instance stopping, and destroys the
# real instance's live state instead of just exiting quietly.
_instance_lock_acquired=0
cleanup() {
	[ "$_cleanup_done" -eq 1 ] && return 0
	_cleanup_done=1
	if [ "$_instance_lock_acquired" -ne 1 ]; then
		return 0
	fi
	stop_packet_trace >/dev/null 2>&1
	_stop_proxy_log_monitor
	[ -n "$storm_sleep_pid" ] && kill "$storm_sleep_pid" 2>/dev/null
	# shellcheck disable=SC2086
	[ -n "$_hc_tmp" ] && rm -f $_hc_tmp
	# Belt-and-suspenders: remove any leaked health-check temp files from
	# interrupted mktemp sequences (SIGTERM between individual mktemp calls
	# before _hc_tmp is fully populated).
	rm -f /tmp/surflare_hc.* 2>/dev/null
	# Tear down nftables FIRST so forward-chain logging (ks-fwd-mon)
	# stops immediately.  Process kills come after -- they are
	# idempotent and do not need nftables protection at this point.
	if [ -f "$RESTART_MARKER" ]; then
		rm -f "$RESTART_MARKER"
		log "Restart: watchdog exiting, proxy preserved"
		# Zero-kill restart: proxy stays alive with :10800 listening,
		# nft tables intact, relay connection active, tproxy rules in
		# place.  New watchdog instance adopts via _cleanup_on_startup().
		# Kill non-proxy auxiliaries that could conflict with the new
		# watchdog's process management.  surflare-proxy is NOT killed.
		killall sexpect 2>/dev/null || true
		killall -9 surflare 2>/dev/null || true
		killall surflare_route_updater.sh 2>/dev/null || true
	else
		if _full_teardown; then
			log "Stop: full teardown"
		else
			log "WARN: full teardown left nftables state behind"
		fi
		killall surflare-proxy 2>/dev/null || true
		killall sexpect 2>/dev/null || true
		killall -9 surflare 2>/dev/null || true
		killall surflare_route_updater.sh 2>/dev/null || true
	fi
	rm -f "$PIDFILE"
	rm -f "$WATCHDOG_ACK_FILE" 2>/dev/null || true
}

_full_teardown() {
	nft delete table inet killswitch 2>/dev/null
	nft delete table inet cn_dns_direct 2>/dev/null
	nft delete table inet sw_lan_tproxy 2>/dev/null
	nft delete table ip dns_enforce 2>/dev/null
	nft delete table inet surflare 2>/dev/null
	nft delete table inet surflare_moat 2>/dev/null
	while ip rule del fwmark 0x1 lookup 100 2>/dev/null; do :; done
	while ip -6 rule del fwmark 0x1 lookup 100 2>/dev/null; do :; done
	rm -f /run/surflare_watchdog.killswitch_ready
	rm -f /run/surflare_watchdog.storm_cool_until
	rm -f "$STORM_503_STATE" "${STORM_503_STATE}.tmp"
	# Every delete above is best-effort, so a teardown that changed nothing
	# still exited 0 and its caller reported a clean stop.  Ask what is left.
	local _tables _left
	# An empty answer and an unanswerable question both look like "no tables"
	# if the query's own status is thrown away -- and unanswerable is exactly
	# the broken-install case this check exists for.
	if ! _tables=$(nft list tables 2>/dev/null); then
		return 1
	fi
	_left=$(printf '%s\n' "$_tables" | grep -cE 'table (inet killswitch|inet cn_dns_direct|inet sw_lan_tproxy|ip dns_enforce|inet surflare|inet surflare_moat)$') || true
	[ "${_left:-0}" -eq 0 ] || return 1
	return 0
}

if [ "${_TEARDOWN_REQUESTED:-0}" -eq 1 ]; then
	# The status is the whole point of the call: the init script and deadman
	# only learn that tables survived if this exits non-zero.
	_full_teardown || exit 1
	exit 0
fi

trap 'log "watchdog stopped"; cleanup; exit 0' INT TERM
trap 'cleanup' EXIT
trap 'log "received SIGHUP (terminal hangup), ignoring"' HUP
# A signal that was ignored before this process started cannot be trapped, so
# when the launcher hands us SIGPIPE ignored this line changes nothing: a write
# into a closed pipe returns EPIPE and bash reports "write error: Broken pipe".
# Pipelines over a full nft listing therefore read to EOF instead of quitting on
# the first match (see _killswitch_needs_install).
trap ':' PIPE  # no-op handler for SIGPIPE (prevents bash exit on broken pipe)

# Single-instance guard (root fix for duplicate-watchdog storms).
# procd respawn (exit on connect) and the cron restart can spawn a second
# watchdog while the first is still alive -- e.g. mid storm-cooldown sleep.
# Without this guard both run concurrent main loops ("N duplicate
# watchdog(s)"), racing nftables/connect and amplifying the storm. A new
# instance that cannot acquire the lock exits immediately, so at most one
# watchdog process is ever active. Separate fd/lockfile from the
# connect_vpn reconnect-mutex (LOCK_FILE / fd 9) so that guard still works.
INSTANCE_LOCK=/run/surflare_watchdog.instance.lock
exec 200>"$INSTANCE_LOCK"
if ! flock -n 200; then
	log "another watchdog instance holds the instance lock, exiting to prevent duplicate"
	exit 1
fi
_instance_lock_acquired=1

# Phase 1: Clean up ALL orphan watchdog processes (PPid=1)
# Restart cycles can accumulate multiple orphan processes that PID file
# tracking misses. Scan all processes, not just the one in PID file.
# CRITICAL: On OpenWrt, procd IS PID 1.  All procd-managed processes
# have PPid=1, which is the normal parent -- NOT an orphan.  We must
# skip $$ (ourselves) and the PID in PIDFILE to avoid self-kill.
_orphan_killed=0
_self_pid=$$
_old_pid_from_file=""
[ -f "$PIDFILE" ] && _old_pid_from_file=$(cat "$PIDFILE" 2>/dev/null)
for _opid in $(pgrep -f surflare_watchdog.sh 2>/dev/null); do
	[ "$_opid" = "$_self_pid" ] && continue
	[ "$_opid" = "$_old_pid_from_file" ] && continue
	# Guard against PID recycling: verify cmdline before killing.
	grep -q surflare_watchdog /proc/"$_opid"/cmdline 2>/dev/null || continue
	_op_ppid=$(awk '/^PPid/{print $2}' /proc/"$_opid"/status 2>/dev/null)
	if [ "$_op_ppid" = "1" ]; then
		log "Orphan watchdog process (PID $_opid), killing"
		kill -TERM "$_opid" 2>/dev/null
		_orphan_killed=$((_orphan_killed + 1))
	fi
done
# Wait for SIGTERM to take effect, then SIGKILL stragglers
if [ "$_orphan_killed" -gt 0 ]; then
	sleep 2
	for _opid in $(pgrep -f surflare_watchdog.sh 2>/dev/null); do
		[ "$_opid" = "$_self_pid" ] && continue
		[ "$_opid" = "$_old_pid_from_file" ] && continue
		grep -q surflare_watchdog /proc/"$_opid"/cmdline 2>/dev/null || continue
		_op_ppid=$(awk '/^PPid/{print $2}' /proc/"$_opid"/status 2>/dev/null)
		if [ "$_op_ppid" = "1" ]; then
			kill -9 "$_opid" 2>/dev/null
		fi
	done
	log "Killed $_orphan_killed orphan watchdog process(es)"
fi

# Phase 2: Check PID file for the most recent tracked process
if [ -f "$PIDFILE" ]; then
	_old_pid=$(cat "$PIDFILE" 2>/dev/null)
	if [ -n "$_old_pid" ] && kill -0 "$_old_pid" 2>/dev/null; then
		# PID file process still alive (skipped in Phase 1, expected
		# to have been stopped by procd); duplicate check will handle it
		log "WARN: previous watchdog $_old_pid still alive after procd stop"
	fi
	rm -f "$PIDFILE"
fi

readonly DETECTOR_ALIVE_FILE="/run/surflare_detector.alive"
readonly WATCHDOG_ACK_FILE="/run/surflare_watchdog.early_ack"

readonly PROBE_ACTIVE_FILE="/run/surflare_probe.active"
PROBE_FRESH_SECONDS=75    # marker older than this => probe dead/hung; reclaim
PROBE_HARD_MAX=360        # absolute cap on deferring to a probe run
_probe_defer_start=0      # epoch of current defer streak (0 = not deferring)

# _probe_active: returns 0 if a legitimate node_probe is running (defer this cycle).
# Returns 1 if no probe, or marker is stale/over-long (watchdog reclaims session).
_probe_active() {
    [ -f "$PROBE_ACTIVE_FILE" ] || { _probe_defer_start=0; return 1; }
    local now mtime age
    now=$(date +%s)
    mtime=$(stat -c %Y "$PROBE_ACTIVE_FILE" 2>/dev/null || echo 0)
    age=$(( now - mtime ))
    if [ "$age" -gt "$PROBE_FRESH_SECONDS" ]; then
        log "node_probe marker stale (age=${age}s); reclaiming session"
        _pids_by_comm surflare_node_probe | while read -r _spid; do kill "$_spid" 2>/dev/null; done; true
        rm -f "$PROBE_ACTIVE_FILE"
        _probe_defer_start=0
        return 1
    fi
    [ "$_probe_defer_start" -eq 0 ] && _probe_defer_start="$now"
    if [ $(( now - _probe_defer_start )) -gt "$PROBE_HARD_MAX" ]; then
        log "node_probe held session > ${PROBE_HARD_MAX}s; force-reclaiming"
        _pids_by_comm surflare_node_probe | while read -r _spid; do kill "$_spid" 2>/dev/null; done; true
        rm -f "$PROBE_ACTIVE_FILE"
        _probe_defer_start=0
        return 1
    fi
    return 0
}

run_health_check_now=0

# Register USR1 trap BEFORE writing the PID file so the detector cannot
# read the PID and signal us before the trap is in place.
trap '
    run_health_check_now=1
    _export_diag_pending=1
    [[ -n "${storm_sleep_pid:-}" ]] && { kill "$storm_sleep_pid" 2>/dev/null || true; }
    touch "$WATCHDOG_ACK_FILE" 2>/dev/null || true
    log "EARLY_WARN_TRIGGERED: detector requested immediate health check"
    _report_stats 2>/dev/null || true
' USR1

# USR2: diagnostic mode -- pause the main loop WITHOUT tearing down
# nftables protections.  Allows manual surflare CLI diagnosis while
# killswitch/tproxy/moat stay active.  Send SIGUSR2 again to resume.
_diag_mode=0
trap '
    if [ "$_diag_mode" -eq 0 ]; then
        _diag_mode=1
        log "DIAGNOSTIC MODE: main loop paused (nft protections active). Send SIGUSR2 to resume."
    else
        _diag_mode=0
        log "DIAGNOSTIC MODE: resumed"
    fi
' USR2

echo $$ >"$PIDFILE"
taskset -pc 0 $$ >/dev/null 2>&1 || true

# Self-heal: kill duplicate watchdog instances from procd respawn race.
# procd respawn can start a new instance between init stop and start,
# creating two parallel main loops.  Wait 3s for any late spawns to
# initialise, then kill orphans (PPid=1). No stdin filter: procd starts
# services with stdin=/dev/null, so a stdin=pipe filter would miss every
# real orphan. Legitimate children of $$ have PPid=$$, never 1, so PPid=1
# alone avoids hitting connect_vpn subshells.
sleep 3
for _dup in $(pgrep -f surflare_watchdog.sh 2>/dev/null); do
	[ "$_dup" = "$$" ] && continue
	_dup_ppid=$(awk '/^PPid/{print $2}' /proc/"$_dup"/status 2>/dev/null)
	[ "$_dup_ppid" != "1" ] && continue
	kill -9 "$_dup" 2>/dev/null && \
		log "Startup: killed duplicate watchdog PID $_dup"
done

# Sync NODE_CANDIDATES from the live `surflare nodes` catalog so rotation
# tracks the service rather than a hardcoded set. surflare retires nodes
# (San Juan, once listed, is gone) and a stale entry makes _rotate_node
# pick a node connect_vpn will reject. Falls back to the hardcoded defaults
# if surflare or python3 is missing, the call times out, or no US node is
# parsed -- the daemon must still start when the control plane is down.
# python3 parses the flag-decorated TTY output via \U escapes so this file
# stays ASCII (the emoji glyphs are non-ASCII and would trip the commit gate).
# Dedicated IP entries carry a lock glyph and list in their own section above
# the city sections, so they enter the candidate list first and win the NODE
# fallback slot. Country plus parenthesized address is the connect --node
# tag (unlike cities, no (xN) strip). Trailing ISP text after the IPv4
# parens (AT&T on the 12.104 dedicated row) is display-only: matching
# strips it (status Server: may or may not carry it), and connect dials
# the exact row via the map this function writes.
_sync_node_candidates() {
	command -v surflare >/dev/null 2>&1 || return 1
	command -v python3 >/dev/null 2>&1 || return 1
	# `surflare nodes` is a network call (loads the full catalog); cap it so
	# a hung API cannot block daemon startup. Capture the output and require
	# a clean exit so a timeout/kill (partial output) falls back to the
	# hardcoded list instead of overwriting it with truncated data.
	# Returns 0 only when the catalog was actually loaded; callers use the
	# rc to tell "catalog says the pin is gone" from "catalog unreachable".
	local _raw _us
	_raw=$(timeout 15 surflare nodes 2>/dev/null) || return 1
	# PYTHONUTF8=1 forces UTF-8 stdin so the flag emoji parses regardless of
	# the system locale (the daemon runs under procd where LC_ALL may be C).
	# Dedicated rows print as "base<TAB>exact": the exact row name is what
	# --node must dial (the CLI matches the catalog row literally), the
	# suffix-stripped base is what status/matching compares against.
	_us=$(PYTHONUTF8=1 python3 -c '
import sys, re
seen = set()
for line in sys.stdin:
    if "\U0001F512" in line:
        tag = line.split("\U0001F512", 1)[1].strip()
        tag = re.sub(r"(\(\d+(?:\.\d+){3}\))\s*[A-Za-z&+].*$", r"\1", tag)
        m = re.match(r"^(.*?\((\d+(?:\.\d+){3})\))([A-Za-z&+]*).*$", tag)
        if not m:
            continue
        base = m.group(1)
        exact = m.group(1) + m.group(3)
        if base and base not in seen:
            seen.add(base)
            # stdout stays one candidate per line (base name) so the
            # candidate contract is unchanged; the exact catalog row
            # rides a marker line the shell splits into the name map.
            print(base)
            print("\t1\t" + m.group(2) + "\t" + m.group(3))
        continue
    if "\U0001F1FA\U0001F1F8" not in line:
        continue
    city = line.split("\U0001F1FA\U0001F1F8", 1)[1]
    city = re.sub(r"\s*\(x\d+\).*", "", city).strip()
    if city and city not in seen:
        seen.add(city)
        print(city)
' <<< "$_raw") || return 1
	[ -n "$_us" ] || return 1
	local _arr=() _map=() _c _rest _b _x
	while IFS= read -r _c; do
		[ -n "$_c" ] || continue
		case "$_c" in
		$'\t'1$'\t'*)
			_rest="${_c#$'\t'1$'\t'}"
			_ip="${_rest%%$'\t'*}"
			_suf="${_rest#*$'\t'}"
			_b="${_arr[-1]}"
			case "$_b" in *"($_ip)") _x="${_b}${_suf}"; _map+=("${_b}$'\t'${_x}") ;; esac
			;;
		*)
			_arr+=("$_c")
			;;
		esac
	done <<< "$_us"
	[ "${#_arr[@]}" -gt 0 ] || return 1
	NODE_CANDIDATES=("${_arr[@]}")
	log "Synced NODE_CANDIDATES from surflare (${#_arr[@]} nodes, dedicated first): ${_arr[*]}"
	# Persist the dedicated base->exact name map for connect-time resolution.
	# Atomic-ish: write temp then rename so a reader never sees a half file.
	# A successful sync with NO dedicated rows must clear the map: a stale
	# entry would let connect dial an exact name the catalog retired.
	if [ "${#_map[@]}" -gt 0 ]; then
		if printf '%s\n' "${_map[@]}" > "${DED_NAME_MAP}.tmp" 2>/dev/null; then
			mv "${DED_NAME_MAP}.tmp" "$DED_NAME_MAP" 2>/dev/null || true
		fi
	else
		rm -f "$DED_NAME_MAP" "${DED_NAME_MAP}.tmp" 2>/dev/null || true
	fi
	# If the configured NODE was retired from the live list, fall back to the
	# first candidate so connect_vpn does not try a node surflare will reject.
	local _valid=0
	for _c in "${NODE_CANDIDATES[@]}"; do
		[ "$_c" = "$NODE" ] && { _valid=1; break; }
	done
	[ "$_valid" -eq 1 ] || NODE="${NODE_CANDIDATES[0]}"
	return 0
}

# Clean up orphaned trace table from previous SIGKILL
nft delete table inet watchdog_trace 2>/dev/null || true
_startup_cleanup_dns_fallback
_patch_surflare_icmp_lan
_patch_surflare_self_dial_guard

fail_count=0
reconnect_count=0
transient_count=0
_DNS_RESTART_TIMES=""                 # space-separated epoch timestamps for rate limiter
auth_fail_count=0
_cn_consecutive=0                    # consecutive CN exit detections across node rotations
_healthy_consecutive=0               # consecutive OK checks for failback gate
_alert_last_ts=0                     # rate limiter for _send_alert (epoch)
                                     # Auth is reactive: no background refresh, no periodic timer.
                                     # Binary manages JWT renewal; watchdog refreshes only on detected need.
last_heartbeat=$(date +%s)
_stats_reconnects=0
_stats_rotations=0
_stats_degraded=""
_stats_start_ts=$(date +%s)
_stats_last_report=$(date +%s)
_tproxy_503_cooldown_until=0
_tproxy_503_rotate_ts=0
_node_err_cooldown_until=0
_node_err_rotate_ts=0
_node_err_consecutive=0
_prev_active_node=""
_ded_pin_pending=0                     # 1 = dedicated pin deferred until the catalog is reachable
_ded_pin_deadline=0                    # epoch when the deferred-pin window closes
# effective_transit is refreshed before each consumer (_rotate_node, proactive
# node-error rotation, startup observability) so a transit change made by
# connect_vpn mid-run is reflected.
_refresh_effective_transit
STATS_REPORT_INTERVAL=21600  # 6h
_fw4_last_check=$(date +%s)
FW4_CHECK_INTERVAL=300        # 5 min
_fw4_last_restart_ts=0
FW4_RESTART_COOLDOWN=900      # 15 min, avoid thrashing repeated restarts
# Sync NODE_CANDIDATES from the live surflare catalog and validate the
# configured NODE against it (falls back to the hardcoded list above if the
# CLI is unavailable, times out, or returns no US node).  The rc feeds the
# deferred-pin decision: a FAILED sync means "catalog unreachable, pin may
# still be valid", a successful one means the listing is authoritative.
_startup_catalog_sync=0
_sync_node_candidates && _startup_catalog_sync=1
_active_node="$NODE"
_node_idx=0
# Locate the configured NODE in the catalog so a fileless start (or an
# invalid saved entry) records the true cursor instead of a default 0
# that would steer the next rotation from the wrong position.
for _i in "${!NODE_CANDIDATES[@]}"; do
	if [ "${NODE_CANDIDATES[$_i]}" = "$NODE" ]; then
		_node_idx="$_i"
		break
	fi
done
if [ -f "$ROTATION_STATE" ]; then
	IFS=$'\t' read -r _saved_node _saved_idx < "$ROTATION_STATE" 2>/dev/null || true
	if [ -n "$_saved_node" ] && [ -n "$_saved_idx" ]; then
		_valid=0
		for _i in "${!NODE_CANDIDATES[@]}"; do
			if [ "${NODE_CANDIDATES[$_i]}" = "$_saved_node" ]; then
				_valid=1
				break
			fi
		done
		if [ "$_valid" -eq 1 ]; then
			_active_node="$_saved_node"
			_node_idx="$_i"
			log "Restored rotation state: ${_active_node} ($((_node_idx + 1))/${#NODE_CANDIDATES[@]})"
		else
			log "Saved node '${_saved_node}' not in NODE_CANDIDATES, starting from ${NODE}"
		fi
	fi
fi
# A configured dedicated pin (NODE carries the "(ip)" label form) always
# wins over the saved rotation state: the file records history, the pin
# is operator intent.  A stale file from a storm era must not steer
# every future rotation away from the paid exit (2026-08-18 incident:
# file said Los Angeles from the Aug-16 storm while the live session
# ran the dedicated IP; the next failure rotated LA->Atlanta and the
# pin was lost for minutes).
# Heuristic, NOT full IPv4 validation: a label whose parens hold an
# IP-ish run (one or more digits, a dot, then digits/dots) is treated
# as a dedicated-exit pin.  "(1.1)" qualifies on purpose; "(2)",
# "(1.)", "(backup)" and "()" do not.  The real enforcement is the
# membership check below -- the override can never dial a node the
# catalog does not list.  ERE on purpose: bash glob semantics for
# adjacent bracket expressions differ across bash versions, and this
# test must behave identically on every bash the watchdog runs on.
if [[ $NODE =~ \([0-9]+\.[0-9.]+\) ]]; then
	# Membership and index are recomputed UNCONDITIONALLY: with no
	# state file _node_idx is still the default 0, and a pin living
	# at any other index would be persisted with the wrong cursor.
	_pin_found=0
	for _i in "${!NODE_CANDIDATES[@]}"; do
		if [ "${NODE_CANDIDATES[$_i]}" = "$NODE" ]; then
			_node_idx="$_i"
			_pin_found=1
			break
		fi
	done
	if [ "$_pin_found" -eq 1 ]; then
		if [ "$_active_node" != "$NODE" ]; then
			log "Pinned dedicated exit overrides saved rotation: ${_active_node} -> ${NODE}"
		fi
		_active_node="$NODE"
	else
		if [ "${_startup_catalog_sync:-0}" -eq 1 ]; then
			# Subscription lapse or catalog drift; the unified
			# membership check below decides what is safe to dial.
			log "WARN: pinned NODE '${NODE}' not in NODE_CANDIDATES, ignoring pin"
		else
			# Catalog unreachable at startup (boot race measured
			# 2026-09-24: PPPoE negotiated but the API not yet
			# answering at t+25s).  Do NOT drop operator intent --
			# defer the pin and let the main loop re-try the sync.
			_ded_pin_pending=1
			_ded_pin_deadline=$(( $(date +%s) + ${DED_PIN_RETRY_WINDOW:-600} ))
			log "Catalog sync unavailable at startup; dedicated pin '${NODE}' deferred up to ${DED_PIN_RETRY_WINDOW:-600}s"
		fi
	fi
fi
# Any configured NODE the catalog no longer lists must not be dialed.
# When a valid state was restored _active_node differs from NODE and
# this is a no-op; otherwise the unlisted NODE is all we have, so fall
# back to the first listed candidate.
if [ "$_active_node" = "$NODE" ] && [ "${#NODE_CANDIDATES[@]}" -gt 0 ]; then
	_nfound=0
	for _i in "${!NODE_CANDIDATES[@]}"; do
		if [ "${NODE_CANDIDATES[$_i]}" = "$NODE" ]; then
			_nfound=1
			break
		fi
	done
	if [ "$_nfound" -eq 0 ]; then
		log "WARN: NODE '${NODE}' not in NODE_CANDIDATES, falling back to ${NODE_CANDIDATES[0]}"
		_active_node="${NODE_CANDIDATES[0]}"
		_node_idx=0
	fi
fi
# Persist the startup selection so the file can never again be older
# than the decision it claims to record.  tmp+mv so a crash mid-write
# cannot leave a truncated file; a failed write must be loud: a
# silently stale file is the exact defect this block exists to kill.
if ! printf '%s\t%d\n' "$_active_node" "$_node_idx" > "${ROTATION_STATE}.tmp" 2>/dev/null || \
   ! mv "${ROTATION_STATE}.tmp" "$ROTATION_STATE" 2>/dev/null; then
	log "WARN: failed to persist rotation state to $ROTATION_STATE"
fi
_ppid=$(awk '/^PPid/{print $2}' /proc/$$/status 2>/dev/null)
_parent=$(cat /proc/"${_ppid:-0}"/comm 2>/dev/null || echo "?")
log "watchdog started: ppid=${_ppid}(${_parent}) node=${_active_node} candidates=${#NODE_CANDIDATES[@]} interval=${CHECK_INTERVAL}s threshold=${FAIL_THRESHOLD} transient=${TRANSIENT_THRESHOLD}"

# jq is required for proactive node-error rotation and startup observability
# (node_health.json parsing). Warn if missing; the features fall back to safe
# defaults (no rotation, no observability) but logs make the cause visible.
if ! command -v jq >/dev/null 2>&1; then
	log "WARN: jq not found, proactive node-error rotation and startup observability disabled"
fi

# Startup observability: dump the current node's error count and the keys
# present in node_health.json. A healthy current node has no entry (the cron
# only records nodes with errors), so absence alone is not a fault -- only
# warn when NO key shares the current transit prefix, which indicates transit
# derivation or tag format drift rather than a clean bill of health.
if [ -f "$NODE_HEALTH_FILE" ] && [ -n "$_active_node" ] && command -v jq >/dev/null 2>&1; then
	_startup_key=$(_node_log_key "$_active_node" "$_effective_transit")
	_startup_err=$(jq -r --arg k "$_startup_key" '.nodes[$k].error_count // 0' "$NODE_HEALTH_FILE" 2>/dev/null) || _startup_err=0
	_startup_keys=$(jq -r '.nodes | keys | join(",")' "$NODE_HEALTH_FILE" 2>/dev/null) || _startup_keys=""
	log "Startup node_health: key=${_startup_key} err=${_startup_err} observed_keys=[${_startup_keys}]"
	_transit_prefix="mh_via_${_effective_transit}_to_"
	_has_transit_peer=$(jq -r --arg p "$_transit_prefix" '.nodes | keys | map(startswith($p)) | any' "$NODE_HEALTH_FILE" 2>/dev/null) || _has_transit_peer="false"
	if [ -n "$_startup_keys" ] && [ "$_has_transit_peer" != "true" ]; then
		log "WARN: no node_health.json keys share transit prefix ${_transit_prefix} (observed: [${_startup_keys}]) -- transit derivation or tag format may have drifted"
	fi
fi

# Restore wrapper if surflare auto-update overwrote it (before reading
# EXPECTED_MD5).  Warn-only here: connect_vpn re-checks and aborts connect
# on failure, so a broken wrapper cannot leak traffic.
_ensure_wrapper || log "WARN: wrapper restore failed at startup"

# Binary hash verification (warn-only, md5-gate in wrapper provides functional protection)
_real_md5=$(md5sum /usr/bin/surflare-proxy.real 2>/dev/null | awk '{print $1}')
_expected_md5=$(grep '^EXPECTED_MD5=' /usr/bin/surflare-proxy 2>/dev/null | cut -d'"' -f2)
log "STARTUP: surflare-proxy.real md5=${_real_md5:-MISSING}"
if [ -n "$_real_md5" ] && [ -n "$_expected_md5" ] && [ "$_real_md5" != "$_expected_md5" ]; then
	log "WARN: binary hash mismatch (expected=$_expected_md5, got=$_real_md5)"
fi

# Fetch ISP public IP BEFORE killswitch/VPN setup.
# Used to distinguish CN exit: tunnel broken (IP == ISP) vs tunnel working (IP != ISP).
_get_isp_ip || log "WARN: ISP IP unavailable, CN exit will be treated as failure"

_killswitch_armed=0
_setup_kernel_moat
_cleanup_on_startup
_ensure_smartdns_loader_fix

# Load dns_enforce + killswitch at startup (neither depends on proxy).
# dns_enforce FIRST: without it, killswitch forward policy-drop silently
# blackholes LAN DNS to external servers (slow timeout vs fast reject).
# sw_lan_tproxy is NOT loaded here: it tproxies LAN traffic to :10800,
# but surflare-proxy is not running yet.  Loaded after connect_vpn.
_ensure_dns_enforce || true
if ! nft list table inet killswitch >/dev/null 2>&1; then
	if _install_killswitch; then
		_killswitch_armed=1
		log "Startup: killswitch installed"
	else
		log "WARN: startup killswitch install failed"
	fi
fi
_ensure_gmail_smtp_ks
_ensure_surflare_control_ks
_install_cn_dns_direct

log "Startup nftables: killswitch=$(_table_exists killswitch) dns_enforce=$(_table_exists dns_enforce) surflare_moat=$(_table_exists surflare_moat)"

# Track CIDR file mtimes so the main loop can reload cn_direct
# when surflare_route_updater.sh updates the files (cron 02:30 daily).
# Max of all three files: cn_ipv4.txt, cn_ipv4_extra.txt, cn_ipv6.txt.
_cn_direct_mtime=$(stat -c %Y /etc/surflare/cn_ipv4.txt /etc/surflare/cn_ipv4_extra.txt /etc/surflare/cn_ipv6.txt 2>/dev/null | sort -rn | head -1)
: "${_cn_direct_mtime:=0}"

# surflare upgrade automation state (probe runs every SURFLARE_UPGRADE_INTERVAL).
_upgrade_last_probe=0
_SURFLARE_PROBE_FAILS=0


# ============================================================================
# surflare upgrade automation: probe -> snapshot -> check -> swap -> verify
# -> rollback on failure.  Runs synchronously in the main loop (6h cadence),
# blocking the health check during the swap+verify window (~150s).  The proxy
# is stopped only during the binary swap (~10s); killswitch + tproxy rules
# persist across the restart (they target :10800 which the new proxy rebinds).
# ============================================================================

# _surflare_ver_gt: return 0 if $1 is strictly greater than $2 (semver
# major.minor.patch).  Bash, so herestrings are safe here.
_surflare_ver_gt() {
	local _a1 _a2 _a3 _b1 _b2 _b3
	IFS=. read -r _a1 _a2 _a3 <<<"${1}.0.0"
	IFS=. read -r _b1 _b2 _b3 <<<"${2}.0.0"
	_a1=${_a1:-0}; _a2=${_a2:-0}; _a3=${_a3:-0}
	_b1=${_b1:-0}; _b2=${_b2:-0}; _b3=${_b3:-0}
	# 10# forces decimal (prevents octal interpretation of leading zeros).
	[ "$((10#$_a1))" -gt "$((10#$_b1))" ] 2>/dev/null && return 0
	[ "$((10#$_a1))" -lt "$((10#$_b1))" ] 2>/dev/null && return 1
	[ "$((10#$_a2))" -gt "$((10#$_b2))" ] 2>/dev/null && return 0
	[ "$((10#$_a2))" -lt "$((10#$_b2))" ] 2>/dev/null && return 1
	[ "$((10#$_a3))" -gt "$((10#$_b3))" ] 2>/dev/null
}

# _atomic_write: write src to dest via temp+mv (crash-safe: a partial write
# is discarded, dest is never seen half-written).  For chattr+i files, caller
# must chattr -i before and chattr +i after.  Returns 0 on success, 1 on
# failure (temp file cleaned up).
_atomic_write() {
	local _src="$1" _dest="$2"
	if ! cat "$_src" > "${_dest}.new" 2>/dev/null; then
		rm -f "${_dest}.new" 2>/dev/null
		return 1
	fi
	if ! mv "${_dest}.new" "$_dest" 2>/dev/null; then
		rm -f "${_dest}.new" 2>/dev/null
		return 1
	fi
	return 0
}

# _check_surflare_release: fetch latest.json over direct WAN (pppoe-wan, no
# VPN dependency).  Sets _SURFLARE_NEW_VER / _SURFLARE_NEW_FILE /
# _SURFLARE_NEW_URL on success.  Returns 0 only if a STRICTLY NEWER version
# exists.  Returns 1 on same-version, unreachable, or parse failure.
_check_surflare_release() {
	_SURFLARE_NEW_VER=""
	_SURFLARE_NEW_FILE=""
	_SURFLARE_NEW_URL=""
	local _json _latest_ver _cur_ver _filename
	_json=$(curl -sf --interface "$SURFLARE_WAN_IF" --connect-timeout 10 --max-time 30 \
		"${SURFLARE_LATEST_JSON}?t=$(date +%s)" 2>/dev/null) || return 1
	_latest_ver=$(printf '%s' "$_json" | jq -r '.linux.version // empty' 2>/dev/null)
	_filename=$(printf '%s' "$_json" | jq -r '.linux.amd64 // empty' 2>/dev/null)
	[ -n "$_latest_ver" ] && [ -n "$_filename" ] || return 1
	_cur_ver=$(surflare --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
	[ -n "$_cur_ver" ] || return 1
	# Same version -> return 2 (normal, not a probe failure).
	if [ "$_latest_ver" = "$_cur_ver" ]; then
		return 2
	fi
	# Only proceed if manifest is strictly newer (prevent auto-downgrade).
	_surflare_ver_gt "$_latest_ver" "$_cur_ver" || return 2
	_SURFLARE_NEW_VER="$_latest_ver"
	_SURFLARE_NEW_FILE="$_filename"
	_SURFLARE_NEW_URL="${SURFLARE_DOWNLOAD_BASE}/${_filename}"
	return 0
}

# _snapshot_known_good: copy current binaries + config + wrapper state to a
# timestamped snapshot dir for rollback.  Sets _SURFLARE_SNAPSHOT_DIR.
# Returns 0 on success, 1 on failure (abort upgrade if snapshot fails).
_snapshot_known_good() {
	# mktemp -d: collision-proof (random suffix, unlike date-based names).
	_SURFLARE_SNAPSHOT_DIR=$(mktemp -d /root/surflare-snapshot-XXXXXX) || return 1
	local _real="/usr/bin/surflare-proxy.real"
	local _cli="/usr/bin/surflare"
	local _fb="/usr/local/lib/surflare-proxy-patched"
	local _wrapper="/usr/bin/surflare-proxy"
	local _canon="/usr/local/sbin/surflare-proxy.canonical"
	# Binaries (read-only copy; .real may be running but cp reads fine).
	cp -a "$_real" "$_SURFLARE_SNAPSHOT_DIR/surflare-proxy.real" 2>/dev/null || return 1
	cp -a "$_cli" "$_SURFLARE_SNAPSHOT_DIR/surflare-cli" 2>/dev/null || return 1
	cp -a "$_fb" "$_SURFLARE_SNAPSHOT_DIR/surflare-proxy-patched" 2>/dev/null || return 1
	# Config dir (auth, nodedata, settings, mode -- small, <500KB).
	cp -a /etc/surflare "$_SURFLARE_SNAPSHOT_DIR/etc-surflare" 2>/dev/null || return 1
	# Wrapper + canonical + EXPECTED_MD5 (for restoring the md5-gate baseline).
	cp -a "$_wrapper" "$_SURFLARE_SNAPSHOT_DIR/surflare-proxy-wrapper" 2>/dev/null || return 1
	cp -a "$_canon" "$_SURFLARE_SNAPSHOT_DIR/surflare-proxy-canonical" 2>/dev/null || return 1
	grep '^EXPECTED_MD5=' "$_wrapper" 2>/dev/null \
		> "$_SURFLARE_SNAPSHOT_DIR/expected_md5.baseline" || true
	# Record md5s for verification after restore.
	md5sum "$_real" "$_cli" "$_fb" 2>/dev/null \
		> "$_SURFLARE_SNAPSHOT_DIR/md5sums.baseline" || true
	log "surflare-upgrade: snapshot saved to ${_SURFLARE_SNAPSHOT_DIR}"
	return 0
}

# _check_new_binary: download the new package, extract the new .real, and
# test it with `check -c` against the currently-running patched config
# (dumped by the wrapper to /tmp/singbox-config-patched.json on each restart).
# Returns 0 if the new binary accepts the config.  Sets _SURFLARE_NEW_REAL
# (path to extracted new binary) + _SURFLARE_NEW_MD5 on success.
_check_new_binary() {
	_SURFLARE_NEW_REAL=""
	_SURFLARE_NEW_CLI=""
	_SURFLARE_NEW_MD5=""
	local _cfg="/tmp/singbox-config-patched.json"
	local _candidate_sha=""
	if [ ! -f "$_cfg" ]; then
		log "surflare-upgrade: WARN no patched config at ${_cfg} (proxy not restarted yet?)"
		return 1
	fi
	local _tmpdir _tar _new_real
	_tmpdir=$(mktemp -d /tmp/surflare-upgrade-XXXXXX) || return 1
	_tar="${_tmpdir}/package.tar.gz"
	log "surflare-upgrade: downloading ${_SURFLARE_NEW_URL}"
	if ! curl -sf --interface "$SURFLARE_WAN_IF" --connect-timeout 15 --max-time 120 \
		-o "$_tar" "$_SURFLARE_NEW_URL" 2>/dev/null; then
		log "surflare-upgrade: download failed"
		rm -rf "$_tmpdir"
		return 1
	fi
	# Verify gzip integrity before extraction.
	if ! gzip -t "$_tar" 2>/dev/null; then
		log "surflare-upgrade: package gzip check failed"
		rm -rf "$_tmpdir"
		return 1
	fi
	# Extract: package contains `surflare` (CLI) + `surflare-proxy` (binary).
	# Reject path-traversal entries (absolute paths or ..) before extraction.
	if tar -tzf "$_tar" 2>/dev/null | grep -qE '^/|\.\.'; then
		log "surflare-upgrade: package contains unsafe paths, rejecting"
		rm -rf "$_tmpdir"
		return 1
	fi
	if ! tar -xzf "$_tar" -C "$_tmpdir" 2>/dev/null; then
		log "surflare-upgrade: extraction failed"
		rm -rf "$_tmpdir"
		return 1
	fi
	# Find binary (package may have flat or nested directory structure).
	_new_real=$(find "$_tmpdir" -name surflare-proxy -type f 2>/dev/null | head -1)
	if [ -z "$_new_real" ] || [ ! -f "$_new_real" ]; then
		log "surflare-upgrade: surflare-proxy not found in package"
		rm -rf "$_tmpdir"
		return 1
	fi
	chmod +x "$_new_real" 2>/dev/null || true
	# The release manifest carries a version and a filename and nothing else,
	# so this download is trusted only because it arrived over TLS.  That is
	# the vendor's gap to close, not something a local check can invent.  What
	# can be done here: record the digest of exactly what is about to run
	# BEFORE running it (so the log names the binary, not just the version),
	# and bound the run so a binary that hangs cannot stall the tick.
	_candidate_sha=$(sha256sum "$_new_real" 2>/dev/null | awk '{print $1}')
	log "surflare-upgrade: candidate v${_SURFLARE_NEW_VER} sha256=${_candidate_sha:-unavailable} (manifest is unsigned)"
	# Test config compatibility: does the new binary accept the patched config?
	if ! timeout 60 "$_new_real" check -c "$_cfg" >/dev/null 2>&1; then
		log "surflare-upgrade: new binary rejects current config (check failed)"
		rm -rf "$_tmpdir"
		return 1
	fi
	_SURFLARE_NEW_REAL="$_new_real"
	_SURFLARE_NEW_CLI=$(find "$_tmpdir" -name surflare -type f 2>/dev/null | head -1)
	_SURFLARE_NEW_MD5=$(md5sum "$_new_real" 2>/dev/null | cut -d' ' -f1)
	_SURFLARE_UPGRADE_TMPDIR="$_tmpdir"
	log "surflare-upgrade: new binary v${_SURFLARE_NEW_VER} (md5=${_SURFLARE_NEW_MD5}) accepts config"
	return 0
}

# _stop_surflare_proxy: stop the running proxy cleanly, then SIGKILL leftover.
# The wrapper/.real is ETXTBSY while running -- must stop before swapping.
_stop_surflare_proxy() {
	timeout -k "$DISCONNECT_KILL_GRACE" "$DISCONNECT_TIMEOUT" surflare disconnect >/dev/null 2>&1 || true
	local _wait=0
	while [ "$_wait" -lt 10 ]; do
		_proc_alive surflare-proxy >/dev/null 2>&1 || break
		sleep 1
		_wait=$((_wait + 1))
	done
	if _proc_alive surflare-proxy >/dev/null 2>&1; then
		_pids_by_comm surflare-proxy 2>/dev/null \
			| while read -r _spid; do kill -9 "$_spid" 2>/dev/null || true; done
		sleep 1
	fi
	log "surflare-upgrade: proxy stopped (waited ${_wait}s)"
}

# _start_surflare_proxy: restart the proxy with the current node/mode.
# Killswitch + tproxy rules persist across restart (they target :10800).
# _raise_proxy_fd_limit: lift the proxy's nofile cap after (re)start.
# The wrapper starts it at 65535; a misbehaving client or an upstream
# regression can burn that in hours.  262144 buys the watchdog time to
# catch the growth (fd probes + reconnect) instead of dropping traffic
# with EMFILE.  Best effort: prlimit on the running pid only.
_raise_proxy_fd_limit() {
	local _pp
	_pp=$(pgrep -f "surflare-proxy[.]real run" | head -1)
	[ -n "$_pp" ] || return 0
	prlimit --pid "$_pp" --nofile=262144:262144 2>/dev/null \
		&& log "proxy fd limit raised to 262144 (pid ${_pp})" \
		|| true
}

_start_surflare_proxy() {
	surflare connect \
		--node "$(_resolve_node_catalog_name "${_active_node:-$NODE}")" --mode "${MODE:-global}" \
		--transit auto --daemon >/dev/null 2>&1 9>&- 200>&- || true
	# Wait for local state: process + :10800 + nft table + ip rule.
	local _wait=0
	while [ "$_wait" -lt "$SURFLARE_UPGRADE_SETTLE" ]; do
		if check_vpn_local_state; then
			_raise_proxy_fd_limit
			_patch_surflare_self_dial_guard
			return 0
		fi
		sleep 3
		_wait=$((_wait + 3))
	done
	log "surflare-upgrade: local state not ready after ${SURFLARE_UPGRADE_SETTLE}s"
	return 1
}

# _restore_surflare_snapshot: restore binaries + EXPECTED_MD5 from snapshot.
# Called on verification failure.  Proxy must be stopped before calling.
_restore_surflare_snapshot() {
	local _snap="${_SURFLARE_SNAPSHOT_DIR}"
	[ -d "$_snap" ] || { log "surflare-upgrade: snapshot missing, cannot rollback"; return 1; }
	local _real="/usr/bin/surflare-proxy.real"
	local _cli="/usr/bin/surflare"
	local _fb="/usr/local/lib/surflare-proxy-patched"
	local _wrapper="/usr/bin/surflare-proxy"
	local _canon="/usr/local/sbin/surflare-proxy.canonical"
	# Restore .real + CLI (atomic writes).
	_atomic_write "${_snap}/surflare-proxy.real" "$_real" || return 1
	_atomic_write "${_snap}/surflare-cli" "$_cli" || return 1
	chmod +x "$_real" "$_cli" 2>/dev/null || true
	# Restore FALLBACK (chattr+i -> -i, atomic write, +i).
	chattr -i "$_fb" 2>/dev/null || true
	if ! _atomic_write "${_snap}/surflare-proxy-patched" "$_fb"; then
		chattr +i "$_fb" 2>/dev/null || true
		return 1
	fi
	chmod +x "$_fb" 2>/dev/null || true
	chattr +i "$_fb" 2>/dev/null || true
	# Restore EXPECTED_MD5 in wrapper + canonical (chattr+i -> -i, cat>, +i).
	local _old_md5
	_old_md5=$(grep '^EXPECTED_MD5=' "${_snap}/surflare-proxy-wrapper" 2>/dev/null \
		| cut -d'"' -f2)
	if [ -n "$_old_md5" ]; then
		chattr -i "$_wrapper" 2>/dev/null || true
		sed "s/^EXPECTED_MD5=.*/EXPECTED_MD5=\"${_old_md5}\"/" "$_wrapper" > "${_wrapper}.tmp" \
			&& cat "${_wrapper}.tmp" > "$_wrapper" && rm -f "${_wrapper}.tmp"
		chattr +i "$_wrapper" 2>/dev/null || true
		chattr -i "$_canon" 2>/dev/null || true
		sed "s/^EXPECTED_MD5=.*/EXPECTED_MD5=\"${_old_md5}\"/" "$_canon" > "${_canon}.tmp" \
			&& cat "${_canon}.tmp" > "$_canon" && rm -f "${_canon}.tmp"
		chattr +i "$_canon" 2>/dev/null || true
	fi
	log "surflare-upgrade: snapshot restored from ${_snap}"
	return 0
}

# _verify_surflare_upgrade: poll local state + tunnel egress for the verify
# window.  Returns 0 if VPN is stable, 1 if it fails (triggers rollback).
_verify_surflare_upgrade() {
	local _elapsed=0 _consecutive_fail=0
	while [ "$_elapsed" -lt "$SURFLARE_UPGRADE_VERIFY" ]; do
		local _up_egress_rc=1
		if check_vpn_local_state; then
			_check_tunnel_egress
			_up_egress_rc=$?
		fi
		if [ "$_up_egress_rc" -eq 0 ] || [ "$_up_egress_rc" -eq 2 ]; then
			_consecutive_fail=0
		else
			_consecutive_fail=$((_consecutive_fail + 1))
			log "surflare-upgrade: verify fail ${_consecutive_fail} at ${_elapsed}s"
			# Local state failure is immediate rollback (binary can't run).
			# Egress failure tolerates 1 transient blip (CDN routing).
			check_vpn_local_state || return 1
			[ "$_consecutive_fail" -ge 2 ] && return 1
		fi
		sleep "$SURFLARE_UPGRADE_POLL"
		_elapsed=$((_elapsed + SURFLARE_UPGRADE_POLL))
	done
	log "surflare-upgrade: verified stable for ${SURFLARE_UPGRADE_VERIFY}s"
	return 0
}

# _upgrade_surflare: orchestrate the full upgrade.  Called when a newer
# version is detected.  Returns 0 on success, 1 on failure (rollback applied).
_upgrade_surflare() {
	local _cur_ver
	_cur_ver=$(surflare --version 2>/dev/null | grep -oE '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
	log "surflare-upgrade: starting ${_cur_ver} -> v${_SURFLARE_NEW_VER}"
	_send_alert "surflare upgrade starting" \
		"v${_cur_ver} -> v${_SURFLARE_NEW_VER}. Snapshot+check+swap+verify in progress." \
		"no" "upgrade:starting"

	# 1. Snapshot known-good state (abort if snapshot fails -- no safety net).
	if ! _snapshot_known_good; then
		log "surflare-upgrade: ABORT snapshot failed"
		_send_alert "surflare upgrade aborted" "snapshot failed, no change made" "no" "upgrade:aborted"
		return 1
	fi

	# 2. Download + check new binary (config compatibility test).
	if ! _check_new_binary; then
		log "surflare-upgrade: ABORT new binary check failed"
		[ -n "${_SURFLARE_UPGRADE_TMPDIR:-}" ] && rm -rf "$_SURFLARE_UPGRADE_TMPDIR"
		_send_alert "surflare upgrade aborted" \
			"new binary check failed (download/extract/config-test). No change made." "no" "upgrade:aborted"
		return 1
	fi

	# 3. Swap binaries (proxy must be stopped -- .real is ETXTBSY while running).
	_stop_surflare_proxy

	local _real="/usr/bin/surflare-proxy.real"
	local _cli="/usr/bin/surflare"
	local _fb="/usr/local/lib/surflare-proxy-patched"
	local _wrapper="/usr/bin/surflare-proxy"
	local _canon="/usr/local/sbin/surflare-proxy.canonical"

	# Swap order (crash-safe): .real -> FALLBACK -> EXPECTED_MD5.
	# If crash after .real but before EXPECTED_MD5: md5-gate sees new .real
	# with old EXPECTED_MD5 -> rolls back to old FALLBACK (self-correcting).

	# 3a. Swap .real + CLI (atomic writes; proxy stopped so no ETXTBSY).
	local _swap_ok=1
	_atomic_write "$_SURFLARE_NEW_REAL" "$_real" || _swap_ok=0
	chmod +x "$_real" 2>/dev/null || true
	if [ "$_swap_ok" -eq 1 ] && [ -f "$_SURFLARE_NEW_CLI" ]; then
		_atomic_write "$_SURFLARE_NEW_CLI" "$_cli" \
			|| log "surflare-upgrade: CLI write failed (non-fatal)"
		chmod +x "$_cli" 2>/dev/null || true
	fi
	if [ "$_swap_ok" -ne 1 ]; then
		log "surflare-upgrade: .real write failed -- ROLLBACK"
		_restore_surflare_snapshot || true
		_start_surflare_proxy || true
		_send_alert "surflare upgrade rolled back" \
			".real write failed. Restored v${_cur_ver}." "yes" "upgrade:rollback"
		rm -rf "${_SURFLARE_UPGRADE_TMPDIR:-/nonexistent}" 2>/dev/null || true
		return 1
	fi

	# 3b. Update FALLBACK to new binary (chattr -i, atomic write, chattr +i).
	chattr -i "$_fb" 2>/dev/null || true
	if ! _atomic_write "$_SURFLARE_NEW_REAL" "$_fb"; then
		log "surflare-upgrade: FALLBACK write failed -- ROLLBACK"
		chattr +i "$_fb" 2>/dev/null || true
		_restore_surflare_snapshot || true
		_start_surflare_proxy || true
		_send_alert "surflare upgrade rolled back" \
			"FALLBACK write failed. Restored v${_cur_ver}." "yes" "upgrade:rollback"
		rm -rf "${_SURFLARE_UPGRADE_TMPDIR:-/nonexistent}" 2>/dev/null || true
		return 1
	fi
	chmod +x "$_fb" 2>/dev/null || true
	chattr +i "$_fb" 2>/dev/null || true

	# 3c. Update EXPECTED_MD5 in wrapper + canonical LAST (md5-gate consistent).
	chattr -i "$_wrapper" 2>/dev/null || true
	sed "s/^EXPECTED_MD5=.*/EXPECTED_MD5=\"${_SURFLARE_NEW_MD5}\"/" \
		"$_wrapper" > "${_wrapper}.tmp" \
		&& cat "${_wrapper}.tmp" > "$_wrapper" && rm -f "${_wrapper}.tmp"
	chattr +i "$_wrapper" 2>/dev/null || true
	chattr -i "$_canon" 2>/dev/null || true
	sed "s/^EXPECTED_MD5=.*/EXPECTED_MD5=\"${_SURFLARE_NEW_MD5}\"/" \
		"$_canon" > "${_canon}.tmp" \
		&& cat "${_canon}.tmp" > "$_canon" && rm -f "${_canon}.tmp"
	chattr +i "$_canon" 2>/dev/null || true

	log "surflare-upgrade: binaries swapped, restarting proxy"

	# 4. Restart + verify.
	if ! _start_surflare_proxy; then
		log "surflare-upgrade: new proxy failed to start -- ROLLBACK"
		_stop_surflare_proxy
		_restore_surflare_snapshot || true
		_start_surflare_proxy || true
		_send_alert "surflare upgrade rolled back" \
			"new proxy failed to start. Restored v${_cur_ver}." "yes" "upgrade:rollback"
		rm -rf "${_SURFLARE_UPGRADE_TMPDIR:-/nonexistent}" 2>/dev/null || true
		return 1
	fi

	if ! _verify_surflare_upgrade; then
		log "surflare-upgrade: verification failed -- ROLLBACK"
		_stop_surflare_proxy
		_restore_surflare_snapshot || true
		_start_surflare_proxy || true
		_send_alert "surflare upgrade rolled back" \
			"verification failed (VPN not stable). Restored v${_cur_ver}." "yes" "upgrade:rollback"
		rm -rf "${_SURFLARE_UPGRADE_TMPDIR:-/nonexistent}" 2>/dev/null || true
		return 1
	fi

	# 5. Success.
	log "surflare-upgrade: SUCCESS v${_cur_ver} -> v${_SURFLARE_NEW_VER}"
	_send_alert "surflare upgrade success" \
		"v${_cur_ver} -> v${_SURFLARE_NEW_VER} verified stable." "no" "upgrade:success"
	rm -rf "${_SURFLARE_UPGRADE_TMPDIR:-/nonexistent}" 2>/dev/null || true
	return 0
}

# _maybe_upgrade_surflare: main loop entry point.  Guards on VPN health,
# probes for new version, tracks probe failures, triggers upgrade.
_maybe_upgrade_surflare() {
	# Don't upgrade during active problems.
	if ! check_vpn_local_state; then
		log "surflare-upgrade: VPN not healthy, skipping probe"
		return 0
	fi
	# Explicit rc capture: $? in else-branch is fragile across shell versions.
	_check_surflare_release
	_probe_rc=$?
	if [ "$_probe_rc" -eq 0 ]; then
		_SURFLARE_PROBE_FAILS=0
		log "surflare-upgrade: new version v${_SURFLARE_NEW_VER} detected"
		_upgrade_surflare || true
	elif [ "$_probe_rc" -eq 2 ]; then
		# same version (normal)
		_SURFLARE_PROBE_FAILS=0
	else
		# probe failure (unreachable/parse)
		_SURFLARE_PROBE_FAILS=$((_SURFLARE_PROBE_FAILS + 1))
		if [ "$_SURFLARE_PROBE_FAILS" -ge "$SURFLARE_PROBE_FAIL_ALERT" ]; then
			log "surflare-upgrade: probe failed ${_SURFLARE_PROBE_FAILS}x, alerting"
			_send_alert "surflare upgrade probe unreachable" \
				"probe failed ${_SURFLARE_PROBE_FAILS}x consecutive. Check WAN connectivity." "no" "upgrade:probe_fail"
			_SURFLARE_PROBE_FAILS=0
		fi
	fi
	return 0
}
while true; do
	# Unconditional, above the health gate: the self-dial loop is what makes
	# the verdict unhealthy, so a guard that only runs on a healthy cycle
	# waits for its own symptom to clear.  Silent while the proxy is absent.
	_patch_surflare_self_dial_guard
	# Diagnostic mode: pause without tearing down protections.
	# SIGUSR2 toggles _diag_mode; while active, the loop sleeps
	# and skips all health checks/reconnects.  nft tables stay up.
	if [ "${_diag_mode:-0}" -eq 1 ]; then
		sleep "$CHECK_INTERVAL" 9>&- 200>&- & storm_sleep_pid=$!
		wait "$storm_sleep_pid" || true
		storm_sleep_pid=""
		continue
	fi
	# Change 6: probe defer guard -- skip entire cycle when node_probe holds the session
	if _probe_active; then
		log "node_probe active; deferring health check + reactions this cycle"
		sleep "$CHECK_INTERVAL" 9>&- 200>&- & storm_sleep_pid=$!
		wait "$storm_sleep_pid" || true
		storm_sleep_pid=""
		continue
	fi
	# Repair a poisoned DNS cache before LAN clients hit its symptom.
	# A wide interval makes tproxy treat whole address blocks as domestic
	# while the killswitch rejects them.  The only rules that read these sets
	# are br-lan qualified, so router-originated probes cannot see the fault
	# and this guard is the sole detector.  The affected sets are rebuilt
	# in one transaction (flush plus the union of healthy entries), and no
	# rule is touched.  This gate is the only interval check: the guard
	# itself must not re-test it, or the window is consumed twice.
	_now_cn_guard=$(date +%s)
	if _cn_domain_guard_due "$_now_cn_guard"; then
		_guard_cn_domain_ranges
	fi
	# Wrapper integrity: surflare auto-update can overwrite the wrapper
	# script at /usr/bin/surflare-proxy with an ELF binary, bypassing
	# md5-gate. Restore from backup if replaced.
	if [ -f /usr/bin/surflare-proxy ] && \
	   [ "$(head -c2 /usr/bin/surflare-proxy 2>/dev/null)" != "#!" ]; then
		if [ -x /usr/local/lib/surflare-proxy-wrapper ]; then
			cp /usr/local/lib/surflare-proxy-wrapper /usr/bin/surflare-proxy
			log "WRAPPER_REPLACED: restored from /usr/local/lib/surflare-proxy-wrapper"
		else
			log "WRAPPER_REPLACED: no backup available"
		fi
	fi
	# Detector liveness: warn if heartbeat file is stale.
	# Skip on router: early_detector requires nm-online (laptop only),
	# so the heartbeat file never updates on procd/OpenWrt.
	if [ "$PLATFORM" != "router" ]; then
		_det_age=$(( $(date +%s) - $(stat -c %Y "$DETECTOR_ALIVE_FILE" 2>/dev/null || echo 0) ))
		if [[ -f "$DETECTOR_ALIVE_FILE" ]] && (( _det_age > 75 )); then
			log "WARN: early_detector_stale age=${_det_age}s -- P0 coverage degraded"
		fi
		unset _det_age
	fi
	# Reload cn_direct when surflare_route_updater updates any CIDR file.
	# All nft operations stay in the watchdog process (no cross-process race).
	_cn_cur=$(stat -c %Y /etc/surflare/cn_ipv4.txt /etc/surflare/cn_ipv4_extra.txt /etc/surflare/cn_ipv6.txt 2>/dev/null | sort -rn | head -1)
	: "${_cn_cur:=0}"
	if [ "$_cn_cur" -gt "$_cn_direct_mtime" ] \
	   && nft list set inet sw_lan_tproxy cn_direct >/dev/null 2>&1; then
		_load_tproxy_cn_direct && _cn_direct_mtime=$_cn_cur
	fi
	unset _cn_cur
	if recent_wifi_crash 120; then
		record_crash
		if crash_rate_exceeded; then
			log "Crash cascade: ${CRASH_MAX_PER_WINDOW} crashes in ${CRASH_WINDOW}s, cooldown ${CRASH_EXTENDED_COOLDOWN}s"
			sleep "$CRASH_EXTENDED_COOLDOWN" 9>&- 200>&- &
			storm_sleep_pid=$!; wait "$storm_sleep_pid"; storm_sleep_pid=""
			_crash_timestamps=""
			continue
		fi
		log "iwlwifi crash detected, waiting ${CRASH_COOLDOWN}s for stabilization"
		sleep "$CRASH_COOLDOWN" 9>&- 200>&- &
		storm_sleep_pid=$!; wait "$storm_sleep_pid"; storm_sleep_pid=""
		if recent_wifi_crash 10; then
			log "Firmware still crashing after cooldown, deferring reconnect"
			sleep "$CHECK_INTERVAL" 9>&- 200>&- & storm_sleep_pid=$!; wait "$storm_sleep_pid"; storm_sleep_pid=""
			continue
		fi
		log "Firmware stable, triggering VPN reconnect"
		[ "${_trace_active:-0}" -eq 0 ] && start_packet_trace
		connect_vpn
		rc=$?
		_block_unreachable_doh
		if [ "$rc" -eq 2 ]; then
			log "Post-crash reconnect skipped (flock held), will retry next cycle"
		elif [ "$rc" -eq 0 ]; then
			new_health=$(check_vpn_health)
			log "Post-crash reconnect health: ${new_health:-failed}"
			if [ "$new_health" = "OK" ] || \
			   { ! _health_is_failure "$new_health" && [ -n "$new_health" ]; }; then
				fail_count=0
				reconnect_count=0
				transient_count=0
				_remove_dns_fallback
				_update_server_endpoint
				if _killswitch_needs_install; then
					if _install_killswitch; then
						_killswitch_armed=1
					else
						log "WARN: post-crash killswitch install failed -- IP leak protection inactive"
					fi
				fi
				_install_cn_dns_direct
				_update_killswitch_server_ips
				_restore_tproxy
				_block_unreachable_doh
				_update_bypass_devices
				_patch_surflare_icmp_lan
				_patch_surflare_self_dial_guard
				_record_connect "${_active_node}" "${new_health}"
				_start_proxy_log_monitor
			else
				_healthy_consecutive=0
				fail_count=$((fail_count + 1))
			fi
		else
			_healthy_consecutive=0
			reconnect_count=$((reconnect_count + 1))
			log "Post-crash reconnect failed (reconnect_count=${reconnect_count})"
			if [ "$reconnect_count" -ge "$STORM_MAX" ]; then
				_enter_storm_cooldown "post-crash"
			fi
		fi
		sleep "$CHECK_INTERVAL" 9>&- 200>&- & storm_sleep_pid=$!; wait "$storm_sleep_pid"; storm_sleep_pid=""
		continue
	fi

	_auth_expired_this_cycle=0
	# Loop-top reset: a relay-path hold raised in an earlier cycle must
	# not survive to shape a reconnect triggered by different evidence,
	# and the one-shot skip flag starts clean every iteration.
	# _storm_hold_* deliberately NOT reset here: a hold must persist
	# across cycles while the storm is live (same as _line_congested_*).
	# _pb_grace_since also persists: the grace window only makes sense
	# measured across cycles, and is cleared on an OK verdict.
	_hold_exit_node=0
	_skip_reconnect_this_cycle=0
	# Auth expired flag: short-circuit to connect_vpn with auth refresh.
	# connect_vpn clears the flag (single clear point). sleep 1 prevents
	# busy-loop if connect_vpn returns rc=2 (flock busy).
	# Do NOT reset _auth_expired_this_cycle here -- the diagnosis engine
	# needs to see it if health is still bad after the refresh attempt.
	# The variable is re-initialized to 0 at the top of each loop iteration.
	if [ -f "$AUTH_EXPIRED_FILE" ]; then
		_auth_expired_this_cycle=1
		log "Auth expired signal detected, forcing reconnect with auth refresh"
		connect_vpn
		sleep 1
	fi

	# Align rotation bookkeeping with live `surflare status` Server:.
	# tui-supervisor (and any other out-of-band pin) reconnects without
	# going through _rotate_node, so without this the cursor stays on
	# the last city until the next watchdog restart.  Status is the
	# only source -- the CLI session log lags daemon reconnects.
	_reconcile_rotation_with_live_session

	# Deferred dedicated pin: startup ran before the catalog was
	# reachable; assert the pin once the sync succeeds (bounded window).
	_maybe_retry_ded_pin

	health=$(check_vpn_health)

	# -- Classify health result ----------------------------------------------
	if [ "$health" = "LOCAL_FAIL" ]; then
		# Local VPN state lost (process/nftables/routing gone) -- definitive failure,
		# no network uncertainty. Skip accumulation and force reconnect immediately.
		# A dedicated pin kills the surflare process on purpose and the
		# reconcile raises the hold from its expiry file.  Forcing a
		# reconnect here rotates to a city node and tears the pin down
		# (measured 2026-09-27: pin at 01:15, state lost 11s earlier,
		# rotated Los Angeles -> Atlanta).  The hold expires with the
		# file, so a pin that never comes back still reconnects.
		if _pin_in_progress; then
			log "Local VPN state lost during dedicated pin, holding exit ${_active_node}"
		else
			log "Local VPN state lost (process/nftables/routing), triggering immediate reconnect"
			if nft list table inet surflare >/dev/null 2>&1 &&
				_remove_surflare_table; then
				_stale=0
				while ip rule del fwmark 0x1 lookup 100 2>/dev/null; do _stale=$((_stale+1)); done
				while ip -6 rule del fwmark 0x1 lookup 100 2>/dev/null; do _stale=$((_stale+1)); done
				ip route flush table 100 2>/dev/null || true
				log "Flushed stale nftables/routing (${_stale} rule(s))"
			fi
			_export_diag_state "$health"
			_run_advisory_diagnosis "$health" "" "$_auth_expired_this_cycle"
			_send_diagnosis_alert "$health"
			transient_count=0
			_cn_consecutive=0
			_healthy_consecutive=0
			fail_count=$FAIL_THRESHOLD
		fi

	elif [ "$health" = "TCP_BLOCK" ]; then
		if _control_probe; then
			_diagnose_tunnel_failure
			_record_disconnect
			_detect_blocked_domains
			_export_diag_state "$health"
			_run_advisory_diagnosis "$health" "${_diag_conclusion:-}" "$_auth_expired_this_cycle"
			_send_diagnosis_alert "$health"
			log "Health check TCP block (tunnel confirmed, local network OK), triggering reconnect"
			transient_count=0
			_cn_consecutive=0
			_healthy_consecutive=0
			fail_count=$FAIL_THRESHOLD
		else
			transient_count=$((transient_count + 1))
			_healthy_consecutive=0
			log "Health check TCP block but local network also down, treating as transient ${transient_count}/${TRANSIENT_THRESHOLD}"
		fi

	elif [ "$health" = "PROXY_BROKEN" ]; then
		# Tunnel is healthy (direct probes succeed) but surflare-proxy:10800
		# is not forwarding traffic.  LAN devices would have no connectivity.
		# Before tearing down: a reconnect cannot fix a congested ISP line,
		# and each one flushes the full conntrack table, killing every LAN
		# stream.  Hold reconnects while the CN-direct baseline is degraded
		# (bounded by CONGESTION_HOLD_MAX so a truly dead proxy still
		# recovers).
		if _line_congested; then
			_now_cong=$(date +%s)
			if [ "${_line_congested_active:-0}" -eq 0 ]; then
				_line_congested_active=1
				_line_congested_since=$_now_cong
				log "Local line congested (CN-direct degraded): reconnect suppressed, waiting for line recovery"
				_send_alert "Local line congested, VPN reconnect suppressed" "" "yes" "congestion"
			fi
			if [ $((_now_cong - ${_line_congested_since:-0})) -lt "$CONGESTION_HOLD_MAX" ]; then
				_export_diag_state "LOCAL_LINE_CONGESTED"
				# Keep fail_count where it is: the moment the line
				# recovers, the next PROXY_BROKEN verdict reconnects
				# without an extra failure-building delay.
				_skip_reconnect_this_cycle=1
			else
				log "Congestion held ${CONGESTION_HOLD_MAX}s and proxy still broken: reconnecting anyway"
				_line_congested_active=0
				# The reconnect reason is hold expiry, not relay-path
				# evidence: a stale hold must not suppress rotation.
				_hold_exit_node=0
				# A still-congested NEXT cycle enters the first-seen
				# block and starts a fresh hold.  Deliberate: during
				# persistent congestion the proxy gets exactly one
				# reconnect attempt per HOLD_MAX instead of churning
				# every cycle.
			fi
		else
			if [ "${_line_congested_active:-0}" -eq 1 ]; then
				_line_congested_active=0
				_line_congested_since=0
				log "Local line recovered (CN-direct probes healthy)"
				# _deliver_alert, not _send_alert: the 600s limiter
				# would swallow a recovery that lands shortly after
				# the congestion alert, leaving the user with a
				# one-sided story.
				_deliver_alert "Local line recovered, VPN reconnect logic resumed" "" "yes" "congestion"
			fi
			# Relay-path evidence (healthy tunnel + proxy 503s): the
			# reconnect itself negotiates a fresh relay endpoint, so
			# keep the exit node -- rotating it churns sessions without
			# addressing the layer that failed.
			_hold_exit_node=1
		fi
		# urltest probe 503s (STORM_503_STATE) are not user-path death.
		# LAN tproxy flows (ct mark 0x100) keep forwarding on the same
		# relay socket while urltest redials 1.1.1.1 and gets 503.
		# Do not skip reconnect on that counter; PROXY_BROKEN_GRACE
		# still confirms a real PROXY_BROKEN (tproxy-axis) verdict.
		if [ "${_skip_reconnect_this_cycle:-0}" -ne 1 ]; then
			_storm_count=0 _storm_last=0
			if [ -f "$STORM_503_STATE" ]; then
				read -r _storm_count _ _storm_last < "$STORM_503_STATE" 2>/dev/null || { _storm_count=0; _storm_last=0; }
			fi
			case "${_storm_count}${_storm_last}" in
				''|*[!0-9]*) _storm_count=0; _storm_last=0 ;;
			esac
			_now_storm=$(date +%s)
			if [ "$_storm_count" -gt 0 ] && \
			   [ $((_now_storm - _storm_last)) -le "$STORM_503_RECENT" ]; then
				log "urltest 503 noise (count=${_storm_count}): not holding reconnect"
			fi
			_storm_hold_active=0
		fi
		if [ "${_skip_reconnect_this_cycle:-0}" -ne 1 ]; then
			# Grace window: a single-cycle PROXY_BROKEN verdict is
			# indistinguishable from a relay blip the proxy's own
			# urltest would ride out.  The teardown it triggers
			# (tombstone + conntrack flush) is LAN-wide collateral;
			# require the failure to persist first.  Cleared on an OK
			# verdict; expiry falls through to the real reconnect.
			# NOTE: after a reconnect, a still-broken verdict RE-ARMS
			# the grace (the expiry above zeroed the timestamp).  That
			# is a deliberate conservative tradeoff: the new session
			# gets its own confirmation window before the next
			# teardown.  CN-direct traffic is unaffected throughout
			# (tombstone keeps cn_direct loaded), so the cost of the
			# extra window is slower foreign-path escalation only.
			_now_pb=$(date +%s)
			if [ "${_pb_grace_since:-0}" -eq 0 ]; then
				_pb_grace_since=$_now_pb
				log "PROXY_BROKEN first seen: holding ${PROXY_BROKEN_GRACE}s for sustained-failure confirmation"
				_export_diag_state "$health"
				_run_advisory_diagnosis "$health" "" "$_auth_expired_this_cycle"
				_send_diagnosis_alert "$health"
				_skip_reconnect_this_cycle=1
			elif [ $((_now_pb - _pb_grace_since)) -lt "$PROXY_BROKEN_GRACE" ]; then
				log "PROXY_BROKEN sustained $((_now_pb - _pb_grace_since))/${PROXY_BROKEN_GRACE}s, still holding"
				_skip_reconnect_this_cycle=1
			else
				_pb_grace_since=0
			fi
		fi
		if [ "${_skip_reconnect_this_cycle:-0}" -ne 1 ]; then
			log "Proxy path broken: surflare-proxy:10800 not forwarding, triggering reconnect"
			_export_diag_state "$health"
			_run_advisory_diagnosis "$health" "" "$_auth_expired_this_cycle"
			_send_diagnosis_alert "$health"
			# Capture forensic snapshot BEFORE reconnect tears down proxy
			# state.  Fire-and-forget background; won't delay reconnect.
			if [ -x /usr/local/sbin/diag-proxy-broken.sh ]; then
				/usr/local/sbin/diag-proxy-broken.sh &>/dev/null 9>&- 200>&- &
			fi
			transient_count=0
			_cn_consecutive=0
			_healthy_consecutive=0
			fail_count=$FAIL_THRESHOLD
		fi

	elif [ "$health" = "OK" ] || \
	     { ! _health_is_failure "$health" && [ -n "$health" ]; }; then
		# VPN healthy -- Google 200/30x (tunnel working) OR country probe returned non-CN country
		# Clear diagnosis grace timer: tunnel is working, any pending grace is moot
		rm -f /run/surflare_diag_fail_since 2>/dev/null
		# A confirmed-healthy verdict also retires an in-progress
		# PROXY_BROKEN grace window: the blip was ridden out, exactly
		# the case the grace exists to absorb.
		_pb_grace_since=0

		# Adopted tunnels never see _record_connect; fill the STATS
		# session identity once from the reconciled live node.
		_backfill_session_identity "$health"

		# Exit country enforcement BEFORE failback gate -- a blocked exit
		# is NOT a healthy check and must not accumulate toward the gate.
		if [ "$_exit_country_blocked" -eq 1 ]; then
			_exit_country_blocked=0
			_healthy_consecutive=0
			fail_count=$FAIL_THRESHOLD
			log "Exit country enforcement: non-allowed exit, forcing reconnect"
		else
			_healthy_consecutive=$((_healthy_consecutive + 1))
			if [ "$_healthy_consecutive" -ge "$FAILBACK_THRESHOLD" ] || \
			   { [ "${fail_count:-0}" -eq 0 ] && [ "${transient_count:-0}" -eq 0 ]; }; then
				# Gate passed or was never degraded -- reset all counters
				fail_count=0
				reconnect_count=0
				transient_count=0
				_cn_consecutive=0
				_transit_grace_ts=0
				_healthy_consecutive=0
			fi
			# Reset backoff only on genuine recovery, not blocked-exit
			if [ "$FAIL_THRESHOLD" -ne "$FAIL_THRESHOLD_BASE" ]; then
				log "Backoff reset: threshold ${FAIL_THRESHOLD} -> ${FAIL_THRESHOLD_BASE}"
				FAIL_THRESHOLD=$FAIL_THRESHOLD_BASE
			fi
		fi
		_remove_dns_fallback
		_patch_surflare_icmp_lan
		_patch_surflare_self_dial_guard

		# Ensure sw_lan_tproxy is loaded AND in tproxy shape on every
		# healthy tick.  Table missing: first-connect load.  Table
		# tombstoned (REJECT in place of tproxy rules): proxy-death
		# tombstone with no following reconnect -- health probes ride
		# the router OUTPUT path, so a healthy verdict does not prove
		# the LAN plane works.  Gate on shape, not just presence.
		if _lan_tproxy_needs_restore; then
			_restore_tproxy
			_update_bypass_devices
		fi
		if _killswitch_needs_install; then
			if _install_killswitch; then
				_killswitch_armed=1
			else
				log "WARN: killswitch install failed -- IP leak protection inactive"
			fi
		fi
		_ensure_gmail_smtp_ks
		_ensure_surflare_control_ks
		_install_cn_dns_direct

		# Tproxy health check: detect relay degradation invisible to tunnel probes.
		# node_health.json (written by surflare_log_health.sh every 3 min) tracks
		# tproxy 503 count in a 10-min window.  High 503 rate means relay is
		# returning errors even though the tunnel itself is healthy.
		# Cooldown after rotation: node_health.json is global (not per-node),
		# so stale data from the previous node persists until the cron refreshes.
		# Without cooldown, every rotation immediately re-triggers on stale data.
		_now=$(date +%s)
		if [ "$_now" -ge "${_tproxy_503_cooldown_until:-0}" ] && [ -f "$NODE_HEALTH_FILE" ]; then
			_nh_mtime=$(stat -c %Y "$NODE_HEALTH_FILE" 2>/dev/null || echo 0)
			_nh_age=$(( _now - _nh_mtime ))
			# Skip if file is stale (>600s) or was written before cooldown started
			# (stale data from previous node that the cron hasn't refreshed yet)
			if [ "$_nh_age" -le "$NODE_HEALTH_WINDOW" ] && [ "$_nh_mtime" -ge "${_tproxy_503_rotate_ts:-0}" ]; then
				_tproxy_503=$(jq -r '.tproxy.categories.http_503 // 0' "$NODE_HEALTH_FILE" 2>/dev/null || echo 0)
				case "${_tproxy_503}" in ''|*[!0-9]*) _tproxy_503=0 ;; esac
				if [ "${_tproxy_503:-0}" -ge "$TPROXY_503_ROTATE_THRESHOLD" ]; then
					log "Relay degraded: ${_tproxy_503} tproxy 503 in health window, rotating"
					fail_count=$FAIL_THRESHOLD
					_tproxy_503_cooldown_until=$(( _now + TPROXY_503_COOLDOWN ))
					_tproxy_503_rotate_ts=$_now
				fi
			fi
		fi

		# Proactive node-error rotation: rotate immediately when the current exit
		# node has >= NODE_ERR_ROTATE_THRESHOLD errors and a healthy candidate
		# exists, instead of waiting for fail_count to build. Suppressed during
		# dwell-storms (every node dying fast): rotating then churns sessions
		# that still forward user traffic. Announce the transition once.
		# A storm also needs the CURRENT session to still be young: if it has
		# already outlived STORM_DWELL_MAX, the relay recovered and holding
		# rotation back would keep a degrading node for no reason. The age
		# floor also guards clock steps: a negative age (NTP or manual
		# rollback) must never read as "young" and suppress rotation.
		_dwell_age=$((_now - ${_sess_connect_s:-0}))
		if _in_dwell_storm && [ "$_dwell_age" -ge 0 ] 2>/dev/null \
		   && [ "$_dwell_age" -lt "$STORM_DWELL_MAX" ]; then
			if [ "${_dwell_storm_active:-0}" -eq 0 ]; then
				_dwell_storm_active=1
				log "Dwell storm: last ${STORM_DWELL_SESSIONS} sessions all <${STORM_DWELL_MAX}s, proactive rotation suppressed"
			fi
		else
			_dwell_storm_active=0
			_handle_proactive_node_rotation "$_now"
		fi

		# Periodic heartbeat -- confirms watchdog is alive during long healthy stretches
		now=$(date +%s)
		if [ "${HEARTBEAT_INTERVAL:-0}" -gt 0 ] && [ $((now - last_heartbeat)) -ge "$HEARTBEAT_INTERVAL" ]; then
			log "VPN healthy: exit=${health}"
			last_heartbeat=$now
		fi
		_zoro_uplink_alert
		_zoro_mode_loss_alert

	elif [ "$health" = "CN" ]; then
		# CN exit detected: tunnel broken (exit IP == ISP IP).
		# ISP IP baseline check is done in check_vpn_health() at detection time.
		# Track consecutive CN across rotations: if every candidate has been
		# tried (one full rotation), the relay infrastructure is down and
		# further reconnects only add downtime.  Enter storm cooldown instead.
		_export_diag_state "$health"
		transient_count=0
		_healthy_consecutive=0
		_cn_consecutive=$((_cn_consecutive + 1))
		_run_advisory_diagnosis "$health" "" "$_auth_expired_this_cycle"
		_send_diagnosis_alert "$health"
		if [ "$_cn_consecutive" -ge "${#NODE_CANDIDATES[@]}" ]; then
			_enter_storm_cooldown "cn-exit-all-nodes"
			_cn_consecutive=0
		else
			fail_count=$((fail_count + 1))
			log "Health check failed (CN exit, tunnel broken), consecutive count: ${fail_count}, cn_rotation: ${_cn_consecutive}/${#NODE_CANDIDATES[@]}"
		fi

	else
		# health="" -- all external probes timed out; local state was OK (check_vpn_health
		# returns LOCAL_FAIL if local state is bad, so here local is confirmed healthy).
		# When ALL probes fail simultaneously, the VPN tunnel is definitively
		# down, not a transient network spike. Escalate directly to fail_count
		# for fast recovery (~2 min via 4 cycles vs ~12 min via transient
		# accumulation of 6 cycles each).
		_healthy_consecutive=0
		if _route_updater_active; then
			# Route updater download window: proxy saturation is expected.
			# Keep transient accumulation to avoid cascade-reconnect during
			# bulk downloads.
			transient_count=$((transient_count + 1))
			log "HEALTH_SUPPRESSED: route_updater active; all probes timed out (expected), transient ${transient_count}/${TRANSIENT_THRESHOLD}"
			if [ "$transient_count" -ge 2 ] && [ "$(cat "$DNS_STUCK_FILE" 2>/dev/null || echo 0)" -ge 4 ]; then
				_insert_dns_fallback
			fi
			if [ "$transient_count" -ge "$TRANSIENT_THRESHOLD" ]; then
				transient_count=0
			fi
		elif _control_probe; then
			# Local network OK + all probes timed out = VPN tunnel down.
			# Escalate directly to fail_count (bypasses transient accumulation).
			fail_count=$((fail_count + 1))
			transient_count=0
			log "All external probes timed out (local OK), escalating directly to fail_count: ${fail_count}"
		else
			# Local network also down: not a VPN-specific issue.
			# Keep transient accumulation to avoid reconnecting when the
			# problem is the ISP, not the VPN.
			transient_count=$((transient_count + 1))
			log "All probes timed out and local network down, transient ${transient_count}/${TRANSIENT_THRESHOLD}"
			if [ "$transient_count" -ge 2 ] && [ "$(cat "$DNS_STUCK_FILE" 2>/dev/null || echo 0)" -ge 4 ]; then
				_insert_dns_fallback
			fi
			if [ "$transient_count" -ge "$TRANSIENT_THRESHOLD" ]; then
				transient_count=0
				log "Transient threshold reached but local network down, resetting (not escalating)"
			fi
		fi
	fi

	# Periodic stats summary (every 6h, independent of health state)
	_now_stats=${now:-$(date +%s)}
	if [ $((_now_stats - ${_stats_last_report:-0})) -ge "$STATS_REPORT_INTERVAL" ]; then
		_report_stats
		_export_diag_state "${health:-unknown}"
	fi

	# Periodic surflare upgrade probe (every 6h, same cadence as stats).
	# Runs synchronously: blocks the health check during swap+verify (~150s).
	_now_upgrade=${now:-$(date +%s)}
	if [ $((_now_upgrade - ${_upgrade_last_probe:-0})) -ge "$SURFLARE_UPGRADE_INTERVAL" ]; then
		_upgrade_last_probe=$_now_upgrade
		_maybe_upgrade_surflare
	fi

	# Deferred diag state export (SIGUSR1 sets flag; nft may block in trap)
	if [ "${_export_diag_pending:-0}" -eq 1 ]; then
		_export_diag_state "${health:-unknown}"
		_export_diag_pending=0
	fi

	# Periodic fw4/masquerade health check. LAN-client CN-direct traffic
	# depends on it (see _check_fw4_health); fw4 restarts happen from
	# hotplug events this watchdog has no other visibility into.
	_now_fw4=$(date +%s)
	if [ $((_now_fw4 - ${_fw4_last_check:-0})) -ge "$FW4_CHECK_INTERVAL" ]; then
		_fw4_last_check=$_now_fw4
		_check_fw4_health || _recover_fw4
	fi

	_manage_trace "$health"
	_check_trace_alive
	_run_observability_probes

	# -- Shared reconnect path -----------------------------------------------
	# Triggered by: LOCAL_FAIL (immediate), CN failure, or transient escalation
	if [ "$fail_count" -ge "$FAIL_THRESHOLD" ]; then
		# Sliding window rate limiter: count all reconnects (success or
		# failure) in a 10-min window.  >3 = cycling, cool down.
		# Complements STORM_MAX (which only counts consecutive failures).
		_now_rc=$(date +%s)
		if [ "$_reconnect_window_start" -eq 0 ] || \
		   [ $((_now_rc - _reconnect_window_start)) -ge "$RECONNECT_RATE_WINDOW" ]; then
			_reconnect_window_start=$_now_rc
			_reconnect_window_count=0
		fi
		# Count ALL reconnects (successful or failed).  The primary target
		# is successful-but-short-lived reconnects: CGNAT kills relay 30-60s
		# after connect, health fails, reconnect again.  STORM_MAX only
		# counts consecutive failures and misses this pattern.
		_reconnect_window_count=$((_reconnect_window_count + 1))
		if [ "$_reconnect_window_count" -gt "$RECONNECT_RATE_MAX" ]; then
			log "Reconnect rate exceeded (${_reconnect_window_count}/${RECONNECT_RATE_MAX} in ${RECONNECT_RATE_WINDOW}s)"
			_enter_storm_cooldown "reconnect-rate-limit"
			_reconnect_window_start=0
			_reconnect_window_count=0
		else
			_prev_active_node="$_active_node"
			if [ "${_hold_exit_node:-0}" -eq 1 ]; then
				# Relay-path evidence set this on the way in: the
				# reconnect negotiates a fresh relay endpoint itself,
				# and rotating the exit would churn sessions at a
				# layer the failure never implicated.
				_hold_exit_node=0
				log "Node rotation held: relay-path failure, keeping exit ${_active_node}"
			else
				_rotate_node
			fi
			# If rotation actually moved to a different node, the previous
			# node-error state no longer applies: clear the proactive-rotation
			# cooldown and consecutive counter so the new node gets a fair check.
			if [ "$_active_node" != "${_prev_active_node:-}" ]; then
				_node_err_cooldown_until=0
				_node_err_consecutive=0
			fi
			# Adaptive backoff: double threshold after each reconnect so
			# relay-wide degradation does not churn through nodes every 2min.
			# Capped at FAIL_THRESHOLD_MAX; reset to base on healthy exit.
			if [ "$FAIL_THRESHOLD" -lt "$FAIL_THRESHOLD_MAX" ]; then
				FAIL_THRESHOLD=$((FAIL_THRESHOLD * 2))
				[ "$FAIL_THRESHOLD" -gt "$FAIL_THRESHOLD_MAX" ] && FAIL_THRESHOLD=$FAIL_THRESHOLD_MAX
				log "Backoff: next reconnect threshold raised to ${FAIL_THRESHOLD}"
			fi
			log "Consecutive failures: ${fail_count}, starting reconnect..."
			_send_alert "VPN reconnecting" \
				"fail=${fail_count} node=${NODE} health=${health}" \
				"no" "flap:vpn"
			_stats_reconnects=$((_stats_reconnects + 1))
			date +%s > /run/surflare_last_reconnect 2>/dev/null || true
			rm -f /run/surflare_auth_fail_signal 2>/dev/null || true
			connect_vpn
			rc=$?
			_block_unreachable_doh
			# Collect auth-fail signal from connect_vpn subshell (its variables are lost)
			if [ -f /run/surflare_auth_fail_signal ]; then
				_signal_type=$(cat /run/surflare_auth_fail_signal 2>/dev/null)
				rm -f /run/surflare_auth_fail_signal
				if [ "$_signal_type" = "subscription" ]; then
					log "Subscription expired, entering 1h cooldown (reconnect will not help)"
					sleep 3600 9>&- 200>&- &
					storm_sleep_pid=$!; wait "$storm_sleep_pid" || true; storm_sleep_pid=""
					continue
				elif [ "$_signal_type" = "fatal" ]; then
					auth_fail_count=$AUTH_FAIL_THRESHOLD
					log "FATAL auth failure from connect_vpn subshell"
				else
					auth_fail_count=$((auth_fail_count + 1))
					log "Auth failure from connect_vpn subshell (${auth_fail_count}/${AUTH_FAIL_THRESHOLD})"
				fi
				if [ "$auth_fail_count" -ge "$AUTH_FAIL_THRESHOLD" ]; then
					log "Auth failure threshold reached (${auth_fail_count}/${AUTH_FAIL_THRESHOLD}), forcing reconnect"
					fail_count=$FAIL_THRESHOLD
				fi
			fi
			if [ "$rc" -eq 2 ]; then
				# connect_vpn was skipped (another instance holds flock).
				# Reset fail_count to FAIL_THRESHOLD-1 so we retry once next cycle
				# instead of re-triggering every 30s and spamming the log.
				log "Reconnect skipped (flock held), will retry next cycle"
				_healthy_consecutive=0
				fail_count=$((FAIL_THRESHOLD - 1))
			elif [ "$rc" -eq 0 ]; then
				new_health=$(check_vpn_health)
				log "Post-reconnect health: ${new_health:-failed}"
				if [ "$new_health" = "OK" ] || \
				   { ! _health_is_failure "$new_health" && [ -n "$new_health" ]; }; then
					stop_packet_trace >/dev/null 2>&1
					fail_count=0
					reconnect_count=0
					transient_count=0
					auth_fail_count=0
					_cn_consecutive=0
					_transit_fail_count=0
					_transit_grace_ts=0
					_healthy_consecutive=0
					_remove_dns_fallback
					_update_server_endpoint
					if _killswitch_needs_install; then
						if _install_killswitch; then
							_killswitch_armed=1
						else
							log "WARN: Kill switch failed to install -- IP leak protection inactive"
						fi
					fi
					_install_cn_dns_direct
					_update_killswitch_server_ips
					# Restore LAN tproxy now that the new proxy is ready on :10800.
					_restore_tproxy
					_block_unreachable_doh
					if [ "$POST_RECONNECT_DNS_FLUSH" -eq 1 ] && [ "$PLATFORM" = "router" ]; then
						/etc/init.d/smartdns restart >/dev/null 2>&1 &&
							killall -HUP dnsmasq 2>/dev/null &&
							log "DNS cache flushed after reconnect" || true
					fi
					_update_bypass_devices
					_patch_surflare_icmp_lan
					_patch_surflare_self_dial_guard
					_record_connect "${_active_node}" "${new_health}"
					_start_proxy_log_monitor
				else
					_healthy_consecutive=0
					reconnect_count=$((reconnect_count + 1))
					log "Post-reconnect health check anomalous (reconnect_count=${reconnect_count})"
					maybe_reprobe_transit
					if [ "$reconnect_count" -ge "$STORM_MAX" ]; then
						# _enter_storm_cooldown already resets all counters
						# (reconnect_count, fail_count, transient_count).
						_enter_storm_cooldown "reconnect-health-anomalous"
					fi
				fi
			else
				_healthy_consecutive=0
				reconnect_count=$((reconnect_count + 1))
				if [ "$rc" -gt 128 ]; then
					log "Reconnect killed by signal $((rc - 128)) (reconnect_count=${reconnect_count})"
				else
					log "Reconnect attempt failed (reconnect_count=${reconnect_count})"
				fi
				maybe_reprobe_transit
				if [ "$reconnect_count" -ge "$STORM_MAX" ]; then
					_enter_storm_cooldown "connect-failure"
					transient_count=0
				fi
			fi
		fi		# closes rate-check else
	fi

	# Sync auto_bypass IPs to dns_enforce (devices may appear/expire between reconnects)
	_sync_dns_enforce_bypass

	# Repopulate bypass_devices if hotplug or firewall restart emptied the set.
	# Cost: one nft list + grep per cycle (~1ms). Full refresh only when empty.
	if [ -s "$BYPASS_LAN_MACS_FILE" ] && \
	   nft list table inet sw_lan_tproxy >/dev/null 2>&1 && \
	   ! nft list set inet sw_lan_tproxy bypass_devices 2>/dev/null | grep -qE '[0-9]+\.[0-9]'; then
		log "bypass_devices empty (hotplug rebuild?), repopulating"
		_update_bypass_devices
	fi

	# bypass_src is what the killswitch forward chain actually reads, and it
	# is not rebuilt with the table the way bypass_devices is.  After a
	# restart it stays empty until the next VPN reconnect, so a device that
	# is meant to bypass gets rejected and logged the whole time.
	#
	# Try once, then stop.  _update_bypass_devices flushes the set and only
	# refills it when a bypass MAC resolves, so while none resolve (DHCP
	# lease not in yet) the set stays empty.  A plain emptiness test would
	# call it again every cycle, flushing the set forever.  One failed try
	# suppresses further tries until the set is seen non-empty, which is
	# what a reconnect or a later lease leaves behind.
	if [ -s "$BYPASS_LAN_MACS_FILE" ] && \
	   nft list table inet killswitch >/dev/null 2>&1; then
		if nft list set inet killswitch bypass_src 2>/dev/null | grep -qE '[0-9]+\.[0-9]'; then
			_bypass_src_tried=0
		elif [ "${_bypass_src_tried:-0}" -eq 0 ]; then
			log "bypass_src empty, repopulating"
			_update_bypass_devices
			_bypass_src_tried=1
		fi
	fi

	# IPv6 prefixes change without a reconnect.  Compare the addresses
	# the neighbor table has for the bypass MACs with the set, and
	# refill when they differ.  An empty neighbor list is not a
	# difference: the table is briefly empty while a host is quiet.
	if [ -s "$BYPASS_LAN_MACS_FILE" ] && \
	   nft list table inet sw_lan_tproxy >/dev/null 2>&1; then
		_live6=$(ip -6 neigh show dev br-lan 2>/dev/null | awk '
			BEGIN { IGNORECASE = 1 }
			$1 ~ /^fe80/ { next }
			{
				line = " " toupper($0) " "
				if (line !~ / (REACHABLE|STALE|DELAY|PROBE) /)
					next
				for (i = 1; i < NF; i++)
					if ($i == "lladdr") addr[tolower($(i+1))] = addr[tolower($(i+1))] " " $1
			}
			END { for (m in addr) print m, addr[m] }')
		_want6=""
		while IFS= read -r _line; do
			_mac=$(echo "$_line" | awk '{print tolower($1)}' | tr -d '\r')
			case "$_mac" in '#'*|'') continue ;; esac
			_hit=$(echo "$_live6" | awk -v m="$_mac" '$1==m{$1=""; print}')
			[ -n "$_hit" ] && _want6="$_want6 $_hit"
		done < "$BYPASS_LAN_MACS_FILE"
		_have6=$(nft list set inet sw_lan_tproxy bypass_devices6 2>/dev/null) && _ok6=1 || _ok6=0
		_havek=$(nft list set inet killswitch bypass_src6 2>/dev/null) && _okk=1 || _okk=0
		_pat='([0-9a-fA-F]{0,4}:){2,7}[0-9a-fA-F]{0,4}(\.[0-9]{1,3}){0,4}'
		_have6=$(printf '%s\n' "$_have6" | grep -oE "$_pat")
		_havek=$(printf '%s\n' "$_havek" | grep -oE "$_pat")
		_ws=$(echo "$_want6" | tr ' ' '\n' | grep . | sort -u | tr '\n' ' ')
		_hs=$(echo "$_have6" | tr ' ' '\n' | grep . | sort -u | tr '\n' ' ')
		_hk=$(echo "$_havek" | tr ' ' '\n' | grep . | sort -u | tr '\n' ' ')
		# Each set is filled on its own.  An address can be in the tproxy
		# set and still missing from the killswitch set, and the forward
		# chain rejects it there.
		_miss_t=""; _miss_k=""
		for _a in $_ws; do
			case " $_hs " in *" $_a "*) ;; *) _miss_t="$_miss_t $_a" ;; esac
			case " $_hk " in *" $_a "*) ;; *) _miss_k="$_miss_k $_a" ;; esac
		done
		if [ "$_ok6" = 1 ] && [ -n "$_miss_t" ]; then
			log "bypass_devices6 missing $_miss_t"
			nft add element inet sw_lan_tproxy bypass_devices6 \
				"{ $(echo $_miss_t | tr ' ' ',') }" 2>/dev/null || \
				log "WARN: bypass_devices6 add failed ($_miss_t)"
		fi
		if [ "$_okk" = 1 ] && [ -n "$_miss_k" ]; then
			nft add element inet killswitch bypass_src6 \
				"{ $(echo $_miss_k | tr ' ' ',') }" 2>/dev/null || true
		fi
	fi

	# Adaptive interval -- shorter poll when degraded for faster recovery.
	# 10s floor: probe overlap possible (7 x 12s max-time) but each cycle
	# uses independent temp files and PIDs -- no correctness issue.
	if [ "${transient_count:-0}" -gt 0 ] || [ "${fail_count:-0}" -gt 0 ]; then
		# DEGRADED: poll local state every 2s for fast failure detection.
		# Full check_vpn_health runs at loop top; this only cuts sleep short
		# when local state is definitively dead (process gone, socket closed).
		_dg_elapsed=0
		storm_sleep_pid=""
		while [ "$_dg_elapsed" -lt "$DEGRADED_INTERVAL" ]; do
			sleep 2 9>&- 200>&- & storm_sleep_pid=$!
			wait "$storm_sleep_pid" || true
			storm_sleep_pid=""
			_dg_elapsed=$((_dg_elapsed + 2))
			if (( run_health_check_now )); then break; fi
			if ! check_vpn_local_state; then
				log "DEGRADED fast-path: local state failed, skipping remaining wait"
				break
			fi
		done
	else
		sleep "$CHECK_INTERVAL" 9>&- 200>&- & storm_sleep_pid=$!
		wait "$storm_sleep_pid" || true
		storm_sleep_pid=""
	fi
	if (( run_health_check_now )); then
		run_health_check_now=0
		log "EARLY_WARN: running immediate health check (detector USR1)"
	fi
done
