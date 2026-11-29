# Observability, DNS Guard, Cold Recovery, and Alerting

EasyLAN Egress verifies proxy health across kernel and tunnel layers, protects dynamic DNS sets from netlink interval corruption, recovers hung SmartDNS resolvers under bounded budgets, captures pre-recovery initial faults, and delivers alerts over independent out-of-band routes.

## Layered Health Checks and Reconnection Triggers

Health checks run in two layers inside `HEALTH_MONITOR` (`CHECK_INTERVAL=30s` when healthy, `DEGRADED_INTERVAL=10s` when degraded):

- **Layer 1 (`LOCAL_FAIL`)**: Verifies a live `surflare-proxy` process identifier (PID), listening `:10800`, `inet surflare` table, and `fwmark 0x1 lookup 100` routing (`check_vpn_local_state`). `sw_lan_tproxy` is audited separately during table maintenance.
- **Layer 2 (Seven Parallel Probes)**: Runs seven concurrent HTTP/Transport Layer Security (TLS) probes (first valid pass succeeds). Probe 7 tests `connectivitycheck.gstatic.com/generate_204` through `inet surflare` (`output` -> loopback -> `prerouting :10800` -> `surflare-proxy`), logs misses diagnostically when primary probes succeed, and never triggers `PROXY_BROKEN` alone without `tproxy` `503` evidence.
- **Confirmation, Grace Windows, and Storm Triggers**: When CN failures occur, the polling loop waits at least three seconds until the concurrent Google witness finishes (or the 13-second polling deadline expires) before accepting `CN`. `_control_probe()` tests domestic WAN connectivity directly (`114.114.114.114:53` and `223.5.5.5:53`, `SO_MARK=0xff`, `CONTROL_PROBE_TIMEOUT=3s`). `EGRESS_DEGRADED_TIMEOUT=5s` logs latency degradation, and three `EGRESS_DEAD_TIMEOUT=15s` misses within `EGRESS_STREAK_WINDOW=900s` flip to `PROXY_BROKEN`, subject to `PROXY_BROKEN_GRACE=240s` before teardown. Five inbound `tproxy` HTTP `503` errors (`TPROXY_503_ROTATE_THRESHOLD=5`) override `OK` or `TUNNEL_OK` verdicts to `PROXY_BROKEN` (applying `PROXY_BROKEN_GRACE=240s` and setting `_hold_exit_node=1` unless congestion hold expired so reconnect negotiates a fresh relay without churning exit cities), whereas non-CN International Organization for Standardization (ISO) country-code verdicts fall through to `TPROXY_503_DEGRADED` and raise `fail_count` directly to `FAIL_THRESHOLD`. Reconnect storms (`STORM_COOLING=600s` behind `_tombstone_tproxy`) trigger on five unconfirmed reconnects, exceeding `RECONNECT_RATE_MAX=3` reconnects in `600s`, all nodes exiting in CN, or `NODE_ERR_STORM_CONSECUTIVE=7` consecutive all-unhealthy probe evaluations (active node reaches at least `50` `urltest` errors in `600s` with every candidate exceeding `10` errors).

### Auxiliary Watchers (`surflare_early_detector.sh`, `surflare_log_health.sh`, Node Probe)

| Component | Cadence / Trigger | Mechanism | Action |
| :--- | :--- | :--- | :--- |
| Early TCP Detector (`surflare_early_detector.sh`) | `MONITOR_INTERVAL=30s`, `COOLDOWN=300s` on Linux hosts (not installed on `procd` routers) | Scores `ss` socket anomalies (`cwnd<=1`, `rto>8000`, `backoff>=3`; `DEGRADATION_THRESHOLD=16`) | Signals daemon via `SIGUSR1` |
| Log Health Scorer (`surflare_log_health.sh`) | Three-minute cron reading trailing `2 MB` of `/var/log/surflare/surflare-proxy.log` | Marks any node with one or more `urltest` errors in `DEFAULT_WINDOW=10` min unhealthy in `/run/surflare_node_health.json` (mode `0600`) | Daemon `_node_is_log_healthy` skips candidates exceeding `10` errors (`>20` minutes stale treated healthy); `_handle_proactive_node_rotation` treats probe error counts reaching `NODE_ERR_ROTATE_THRESHOLD=50` within `NODE_HEALTH_WINDOW=600s` as non-fatal without rotating nodes, and triggers relay-wide storm cooldown after `NODE_ERR_STORM_CONSECUTIVE=7` all-unhealthy cycles |
| Node Probe (`laptop/surflare_node_probe.sh`) | Manual root diagnostic on non-`procd` Linux hosts (aborts with exit `2` when VPN is disconnected) | Holds `/run/surflare_probe.active` to pause daemon checks, benchmarks candidate exit and transit relays, and restores the original session | Writes ranked results to `/run/surflare_probe_results.json` (mode `0600`) and prints advisory rotation recommendations |

## Split DNS, Non-Interval Hash Sets, and Range Guard

`ip dns_enforce` (`filter` prerouting at `mangle - 20`) accepts port `53` traffic from `@vpn_bypass` clients or addressed to local router IPs (`fib daddr type local`), and rejects external `br-lan` port `53` attempts with Internet Control Message Protocol (ICMP) port-unreachable. Router `dnsmasq` (`:53`) forwards client queries to `SmartDNS` (`127.0.0.1:6053`):

- **Domestic Group**: Uses encrypted DNS over TLS (DoT `:853`) and DNS over HTTPS (DoH `:443`) upstreams. `inet cn_dns_direct` (`route -160`) stamps six Chinese DNS anycasts with `0xff` to bypass tunnels directly onto `pppoe-wan` (DoH hostnames rely on `@cn_output` matching once resolved). Answers populate dynamic nftsets across both `sw_lan_tproxy` and `killswitch`. Bootstrap plain-UDP servers (`-exclude-default-group`) resolve DoT/DoH hostnames cold.
- **Foreign Group**: Sends UDP port `53` lookups through `inet surflare output`, steering queries across the active tunnel (`0x2` Zoro or `0x1` Surflare) to prevent domestic DNS poisoning and GeoDNS drift.

### Non-Interval Host Hash Sets vs. Prefix Interval Sets

Five dynamic cache sets populated by SmartDNS use **non-interval single-host hash semantics** (`flags timeout; timeout 1h;`):

- `cn_domain_ips`
- `cn6_domain_ips`
- `gmail_smtp`
- `gmail_smtp6`
- `surflare_control`

Prefix sets (`cn_direct`, `cn6_direct`, `bypass_ipv4`, `bypass_ipv6`, `ts_control`, `lan_ranges`) retain `flags interval`. Migrating SmartDNS host caches off `flags interval` rbtree stops netlink races where unlocked concurrent updates dropped `NFT_SET_ELEM_INTERVAL_END` and merged orphan start addresses into wide Classless Inter-Domain Routing (CIDR) blackholes. During startup and rule verification, `_killswitch_needs_install` and `_lan_tproxy_needs_restore` upgrade legacy interval declarations cleanly, and `_install_killswitch()` mirrors valid single-host elements live from `sw_lan_tproxy`.

### Periodic Guard (`_guard_cn_domain_ranges`)

Every `CN_DOMAIN_GUARD_INTERVAL=60s` (`diag` and `node_probe` modes skip this check), `_guard_cn_domain_ranges` audits all five cache pairs:

- Flags any interval entry spanning `CN_DOMAIN_MIN_SPAN=2` or more addresses (or IPv6 prefixes shorter than `/128`).
- Rebuilds affected sets in one transaction (flush plus union of healthy entries), restoring mirror parity between `sw_lan_tproxy` and `killswitch` as part of that rebuild (pure single-IP mirror drift alone is not flagged).
- When all configured tables are absent, logs `INFO: no configured table present, cache not inspected` without alerting; when a peer copy is missing (`absent_copy`), partial table is absent (`absent_table`), or listings fail to parse (`parse`), skips rebuilding and dispatches an out-of-band alert applying an `8x` fallback suppression multiplier to preserve the daily cap.

## Bounded SmartDNS Cold Recovery (`_manage_smartdns`)

`_manage_smartdns` probes `127.0.0.1:6053` directly for valid `A` answers (`SMARTDNS_MISS_THRESHOLD=2` consecutive misses), distinguishing hung PIDs, timeouts, `SERVFAIL` replies, and empty responses from valid tunnel outages.

When active recovery triggers, the daemon completes these steps:

1. Restarts SmartDNS (escalating to `SIGKILL` if `procd` stop hangs) and flushes both SmartDNS and `dnsmasq` caches so stale warm answers never hide broken upstream resolution.
2. Only if the post-restart check or PID verification still fails, restores verified SmartDNS OpenWrt configuration snapshots and runs a second restart and cache flush.
3. Enforces an episode and window ceiling of `SMARTDNS_RECOVERY_MAX=3` attempts per `SMARTDNS_RECOVERY_WINDOW=600s`, recording rows in a bounded 50-line JSON Lines (JSONL) ledger (`rows[-49:]`).
4. Once exhausted, stops restart loops, maintains passive background watch on `:6053`, and sends one pre-stamped alert (`SmartDNS recovery budget exhausted`, `SMARTDNS_ALERT_SUPPRESS=3600`). When `:6053` responds cleanly again, counters reset and `dnsmasq` cache flushes automatically.

## First-Fault Capture and Mutable Latest-State View

Synchronous fault snapshots under `FIRST_FAULT_DIR` (`/var/log/surflare/first-fault`, directory `0700`, files `0600`) record root cause state **before** destructive recovery commands (`_remove_surflare_table`, `ip rule del`, `connect_vpn`, `firewall reload`, or `zoro-exit ensure`) mutate live state.

The daemon captures snapshots across 12 failure onsets (`AUTH_EXPIRED`, `LOCAL_FAIL`, `TCP_BLOCK`, `PROXY_BROKEN`, `CN_EXIT`, `PROBE_TIMEOUT`, `WIFI_CRASH`, `EXIT_COUNTRY_BLOCKED`, `TPROXY_503_DEGRADED`, `FW4_MASQUERADE_MISSING`, `ZORO_MODE_LOST`, `ZORO_UPLINK_DOWN`), excluding synthetic `_INJECT_FAULT` runs:

| Artifact | Purpose and Guarantee |
| :--- | :--- |
| `first_fault.json` | Written under `flock` with symlink guards; pinned to the initial unresolved fault for `FIRST_FAULT_RETENTION_S` (default `86400s`) across secondary cascades, clock rollbacks, daemon restarts, and healthy exports |
| `current_episode.json` | Written alongside `first_fault.json` at onset; tracks the latest episode and stays on disk after `_resolve_first_fault_episode` clears `<plane>_active=0` in `episode.state` until the next fault overwrites it |
| `incidents/` and `incidents.jsonl` | Keeps up to `FIRST_FAULT_MAX_RECORDS` (default `10`) within-contract snapshots without evicting unexpired evidence, plus a 200-line audit index |
| `/var/log/surflare/diag_state.json` | Holds the mutable live-status snapshot read by diagnosis tools, kept separate from pinned `first_fault.json` evidence |
| `/var/log/surflare_events.jsonl` | Appends event records independently of initial fault retention |

## Dual-Route Out-of-Band Alerting (`_deliver_alert`)

Detector handlers invoke `_deliver_alert` directly (including SmartDNS exhaustion, which does not call `_capture_first_fault`). Zoro alert workers serialize under per-channel `flock` locks (directory lock on `ZORO_ALERT_STAMP_DIR` for `zoro_uplink_down.stamp`, and `zoro_mode_lost.stamp.lock` for `zoro_mode_lost.stamp`) and write their one-hour suppression stamp **only after** delivery succeeds, so failed Zoro sends retry next cycle. `smartdns_exhausted.stamp` writes pre-dispatch (`SMARTDNS_ALERT_SUPPRESS=3600`).

1. **Primary Route (LAN Alert Bridge)**: Posts JSON over `br-lan` (`killswitch output` `@lan_ranges`) to `ALERT_BRIDGE_URL` (default LAN bridge `:8377/alert`, implemented by `deploy/x500/alert-bridge.py`). Uses `curl --noproxy '*'` and shared-secret `X-Bridge-Token` authentication independently of WAN tunnels or DNS state. `alert-bridge.py` enforces 24-hour (`86400s`) rolling deduplication keyed by `class` (or parenthetical-stripped `title`) and responds with JSON `"status"` `"ok"`, `"suppressed"`, or `"error"` (`_deliver_alert` accepts `"ok"`, `"suppressed"`, or `"deduped"`).
2. **Fallback Route (Direct CN ServerChan)**: The alert worker uses this route only when the primary bridge fails and fallback alerts are active. Lookups use `cn_dns_direct` and `@cn_output` / `@bypass_ipv4`. Each attempt reserves against `SERVERCHAN_DAILY_CAP=3` under `flock` (rolling back the count immediately on HTTP/transfer errors) and rejects HTML error pages or missing/non-zero JSON `"code"` / `"errno"` even on HTTP `200`.

## Independent Client Measurement (`scripts/easylan_client_probe.py`)

`scripts/easylan_client_probe.py` acts as an external client-perspective harness (`dns`, `data`, and `batch` subcommands) independent of upstream daemon logs:

- Tests UDP and TCP DNS across cold upstream lookups and warm `dnsmasq` / SmartDNS caches over IPv4 and IPv6
- Evaluates DNS resolution and HTTP data forwarding across ordinary managed devices and bypass-listed clients
- Provides pass/fail checks for post-deploy and failure-injection regression tests without mutating router state

## Key Runtime Log Messages

Daemon logs write through `<6>surflare_watchdog:` (`logread -e surflare` / `journalctl`) without `[INFO]`/`[WARN]`/`[ERR]` brackets (only explicit `WARN:` / `ERROR:` / `CRITICAL:` message prefixes where coded):

| Pattern | Meaning |
| :--- | :--- |
| `Local VPN state lost (process/nftables/routing), triggering immediate reconnect` | Layer 1 local check detected missing `surflare-proxy`, `:10800`, `inet surflare`, or `fwmark 0x1 lookup 100` |
| `All external probes timed out (local OK), escalating directly to fail_count: <N>` | Layer 2 probes timed out with domestic `_control_probe` healthy |
| `Consecutive failures: <N>, starting reconnect...` | `fail_count` reached `FAIL_THRESHOLD` and entered `connect_vpn` |
| `CN deferred confirmed: google witness finished (timing on record)` | Delayed Google check finished cleanly while resolving initial CN probe signal |
| `AUTH_FATAL: ...` / `Auth token refresh failed: fatal error` | Fatal authentication error (`refresh_auth` returns `2`; `connect_vpn` writes `fatal` to `/run/surflare_auth_fail_signal` and the parent loop sets `auth_fail_count=$AUTH_FAIL_THRESHOLD`) |
| `Session: node=...` / `VPN ready after <N>s...` | Handshake, settle verification, and tunnel ready state completed |
| `Startup: adopting running proxy (PID=<pid>)` | `_cleanup_on_startup` adopted an already healthy `surflare-proxy` instance without restart |
| `EARLY_WARN: ...` / `EARLY_WARN_TRIGGERED: detector requested immediate health check` | `surflare_early_detector.sh` signaled `SIGUSR1` for immediate Layer 2 evaluation |

## Related Documentation

- [Main Repository README](../README.md)
- [Architecture Diagrams Index](architecture/README.md)
- [Zoro Manual Exit and Sessionless Operation](zoro-and-sessionless.md)
- [Operations, Atomic Deployment, and Constraints](operations-and-deployment.md)
- [Alert Bridge Implementation](../deploy/x500/alert-bridge.py)
- [Client Contract Probe Harness](../scripts/easylan_client_probe.py)
