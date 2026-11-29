# Operations, Atomic Deployment, and Platform Constraints

Atomic bundle deployment, startup adoption, reactive authentication handling, inter-process communication (IPC) files under `/run/`, bypass synchronization, and embedded router constraints govern router lifecycle operations.

## Versioned Bundle Deployment and Deadman Rollback (`scripts/surflare_deploy.sh`)

`scripts/surflare_deploy.sh` installs checksum-verified sets of files so router upgrades never expose mixed generations across restarts or firewall hotplug events (`N100` env sets the default target host when `--remote` is omitted):

```bash
./scripts/surflare_deploy.sh --remote root@<router-ip>
./scripts/surflare_deploy.sh --all --remote root@<router-ip>
./scripts/surflare_deploy.sh --no-restart --remote root@<router-ip>
./scripts/surflare_deploy.sh --rollback --remote root@<router-ip>
```

### Deployment Workflow

1. **Preflight Validation**: Resolves the six-file core contract bundle from `scripts/installed-files.list` (or all 33 tracked artifacts with `--all`) and exits with an error on bare unbundled file arguments. Validates bash/ash syntax, Python abstract syntax tree (AST) compilation, and local-vs-live-remote `NODE=` / `TRANSIT=` parity against the target router.
2. **Stage and Snapshot**: Streams a tarball over Secure Copy (SCP) (`SCP_CMD` runs quoted without embedded flags; OpenSSH 9 and later default to Secure File Transfer Protocol (`SFTP`), which requires an SFTP server on the router such as `/usr/lib/sftp-server` or a wrapper script), verifies SHA-256 digests on the router, unpacks files into a temporary staging directory (`/tmp/surflare-stage-*`), and snapshots active prior files under `/etc/surflare/rollback-<release>/prev/` with a standalone `rollback.sh`.
3. **Atomic Switch and File-Descriptor Pinning**: Transfers the install step as a staged `remote-install.sh` file executed via `sh` (avoiding Dropbear command-line length limits), creates the immutable `/etc/surflare/releases/<release>/` directory marked by `.bundle-release`, points target symlinks through `/etc/surflare/current`, and flips `current` in one `mv -T -f` step on both install and rollback. Active consumers (`surflare_watchdog.sh`, `20-surflare-lan-tproxy`, and `/etc/init.d/surflare-watchdog`) resolve their active release directory from open `/proc/*/fd/*` file descriptors at startup, and `surflare_watchdog.sh` records `/run/surflare_watchdog.bundle_pin` so running daemons stay pinned to their release during `--no-restart` upgrades (rejecting `--no-restart` if an unpinned daemon is live).
4. **Deadman Timer and Commit**: Before flipping `/etc/surflare/current`, deployment arms `/run/surflare_deploy.pending`. When the Secure Shell (SSH) connection drops or post-flip verification (daemon process identifier (PID), manifest SHA-256 and file modes, `.bundle-release`, and executable or `sh -n` checks on `/usr/bin/zoro-exit`) fails, the deadman triggers `rollback.sh --deadman`. Verification completes by disarming the timer and writing `COMMITTED`. Standalone `rollback.sh` or `scripts/surflare_deploy.sh --rollback` restores the prior bundle even after commit.

### Deployment Exit Codes

| Invocation | Exit `0` | Exit `1` | Exit `2` | Exit `3` | Exit `4` |
| :--- | :--- | :--- | :--- | :--- | :--- |
| Normal install / upgrade | Deployed (`COMMITTED`) or operator declined `[y/N]` prompt | Preflight/SCP/staging abort, or `ROLLBACK VERIFIED` after post-flip failure | `ROLLBACK FAILED` | `UNKNOWN OUTCOME` (disconnect / unconfirmed) | `NOTHING RAN` (`APPLY_PUSH_FAILED`: unwritable `apply.out`, local write error, or `remote-install.sh` `SCP` failure during install push; router untouched) |
| Explicit `--rollback` | `ROLLBACK VERIFIED` | No active rollback snapshot found | `ROLLBACK FAILED` | `UNKNOWN OUTCOME` | Not used |

## Crash Recovery and Proxy Adoption

On startup in `SESSION_MODE=surflare`, `_cleanup_on_startup()` inspects the running environment before clearing transient state:

- Verifies live `surflare-proxy` PID, listening `tproxy` port `:10800`, active `inet surflare` table, and a live HTTPS `204` probe through the diagnostic loopback mixed inbound (`127.0.0.1:10808`).
- If every check passes, `_cleanup_on_startup()` adopts the running `surflare-proxy` process without restarting it, preventing connection drops across watchdog upgrades.
- Otherwise it cleans zombie `surflare` and `sexpect` processes and stale `/run/` IPC signals (retaining lock files and tombstoned `tproxy` rules while loading `cn_direct`), after which top-level startup initialization arms `ip dns_enforce` first, `inet killswitch` second, and `inet cn_dns_direct` third before entering the main loop to start `connect_vpn`.

## Reactive Authentication Error Classification

Authentication refreshes occur dynamically inside `connect_vpn` under `LOCK_FILE` (`/run/surflare_watchdog.lock`, `AUTH_FAIL_THRESHOLD=3`). `refresh_auth` retries transient failures up to `LOGIN_RETRIES=5` attempts with four inter-attempt sleeps (`3s -> 6s -> 12s -> 24s`, defensive cap `60s`):

| Error Signature | Classification | Watchdog Action |
| :--- | :--- | :--- |
| `Subscription not active` (`surflare status`) | Expired subscription | Writes `subscription` to `/run/surflare_auth_fail_signal`; main loop sleeps `3600s` without calling `refresh_auth` |
| `Too Many Requests / 429` (`refresh_auth`) | Fatal (`rc=2`) | Stops retries immediately (`AUTH_FATAL`); `connect_vpn` writes `fatal` to `/run/surflare_auth_fail_signal` and the parent loop sets `auth_fail_count=$AUTH_FAIL_THRESHOLD` |
| `invalid username/password` (`refresh_auth`) | Fatal (`rc=2`) | Same `fatal` signal handling as `429`; fix credentials manually |
| `Subscription expired` (`refresh_auth`) | Fatal (`rc=2`) | Same `fatal` signal handling as `429`; renew the subscription |
| `Device limit` (`refresh_auth`) | Fatal (`rc=2`) | Same `fatal` signal handling as `429`; clear stale device registrations |
| `Account check failed` (`refresh_auth`) | Fatal (`rc=2`) | Same `fatal` signal handling as `429`; inspect upstream authentication log |
| Network timeout / transient error | Transient | Increments `auth_fail_count` toward `AUTH_FAIL_THRESHOLD=3`; runs exponential backoff between attempts |

## Passive Diagnostic Mode (`SIGUSR2`)

Sending `SIGUSR2` to the live daemon toggles passive diagnostic mode:

- Suspends automatic VPN reconnect triggers, range-guard set rebuilds, and node rotation while continuing to log Layer 1 and Layer 2 metrics.
- Preserves live socket and firewall state for `tcpdump`, `ss`, or manual `curl` troubleshooting.
- Sending a second `SIGUSR2` (or restarting the daemon) resumes active remediation.

## Runtime IPC Files (`/run/`)

Watchdog-owned state files under `/run/` use restrictive mode `0600` under `umask 0077`, `surflare_log_health.sh` sets `0600` explicitly via `os.chmod` on `/run/surflare_node_health.json`, `surflare_early_detector.sh` creates `/run/surflare_detector.alive` under the service default `umask`, and `/run/surflare_deploy.pending` uses `chmod 644`:

| Path | Role |
| :--- | :--- |
| `/run/surflare_watchdog.pid` | Daemon PID file for reliable init shutdown |
| `/run/surflare_watchdog.instance.lock` | `flock` guard (fd `200`) preventing duplicate watchdog instances |
| `/run/surflare_watchdog.singleton.lock` | Startup and `deadman` singleton guard checked before orphan teardown |
| `/run/surflare_watchdog.lock` | `connect_vpn` reconnect mutex (`LOCK_FILE`, fd `9`) |
| `/run/surflare_watchdog.bundle_pin` | Active release pin (`PID`, `release_id`, `release_root`) verified by `--no-restart` deploys |
| `/run/surflare_last_refresh` | Timestamp of last watchdog-initiated authentication refresh |
| `/run/surflare_auth_fail_signal` | Status signal passed from `connect_vpn` subshell to main loop |
| `/run/surflare_detector.alive` | Heartbeat timestamp written by `surflare_early_detector.sh` on laptop hosts (default service `umask`) |
| `/run/surflare_watchdog.early_ack` | Acknowledgement touched when daemon handles `SIGUSR1` |
| `/run/surflare_503_state` | `STORM_503_STATE` counter tracking `urltest` `503` statistics (`http_503` for `tproxy` rotation comes from `/var/run/surflare_node_health.json`) |
| `/run/surflare_node_health.json` | JSON node and `tproxy` error report emitted by `surflare_log_health.sh` (explicit mode `0600`) |
| `/run/surflare_serverchan_count` | Daily ServerChan fallback quota counter protected by `flock` |
| `/run/surflare_dns_cleanup_defer` | Contention deferral counter/timestamp for DNS fallback cleanup inside `connect_vpn` |
| `/run/surflare_deploy.pending` | Mode `644` marker armed during atomic bundle swap; cleared on `COMMITTED` or deadman expiry |

## LAN Device Bypass, DTLS 1.2, and OpenWrt `fw4` Watch

- **MAC-Based Direct Bypass (`/etc/surflare/bypass-macs.conf`)**: Parses hardware Media Access Control (MAC) addresses, resolves IPv4 addresses from `/tmp/dhcp.leases` (skipping DHCPv6 entries with stability re-stat verification), resolves routable IPv6 neighbor addresses from `ip -6 neigh show dev br-lan`, and reconciles `@bypass_devices`, `@bypass_devices6`, `@bypass_src`, `@bypass_src6`, and `ip dns_enforce` `@vpn_bypass`.
- **Corporate VPN DTLS Exception**: `sw_lan_tproxy` detects Datagram Transport Layer Security (DTLS) 1.2 packets on IPv4 UDP port `443` (`@th,72,16 0xfefd`) and returns them direct while rejecting browser Quick UDP Internet Connections (QUIC) traffic so HTTPS drops cleanly to HTTP/2 TCP.
- **OpenWrt `firewall4` (`fw4`) Watch**: Every `300s`, the daemon verifies `inet fw4 srcnat_wan` Network Address Translation (NAT) masquerade rules. If unhealthy, it runs `/etc/init.d/firewall reload` first and falls back to `/etc/init.d/firewall restart` (followed by watchdog `nftables` recovery) if reload fails.

## Embedded Router Constraints (OpenWrt / iStoreOS / BusyBox)

| Constraint | Actual Behavior Implemented in Watchdog |
| :--- | :--- |
| Dual-stack `nftables` hooks | `sw_lan_tproxy` and `surflare` declare `table inet` with explicit `meta nfproto ipv4` / `ipv6` matches; `table ip` fails IPv6 filtering |
| Transparent `tproxy` target syntax | Templates omit the loopback address and write bare `tproxy ip to :10800` and `tproxy ip to :7895` (explicit `127.0.0.1:10800` triggers loopback rejection inside `sing-box`) |
| File descriptor limit (`nofile`) | `router/surflare-proxy` raises `ulimit -n 65535` on exec, and `_raise_proxy_fd_limit` raises the running `surflare-proxy.real` cap to `262144` via `prlimit` |
| BusyBox `pgrep` safety | `install.sh` installs `procps-ng-pkill` and avoids `procps-ng-pgrep` so native BusyBox `pgrep` stays intact; process checks inspect `/proc/<pid>/comm` directly |

## Testing, Capture, and Verification Tooling

- **Raw Config Capture**: On wrapped routers, pass `SURFLARE_DEBUG=1` in the process environment launching `surflare connect` or `surflare-proxy` to write `sing-box` stdin JSON to `/tmp/singbox-config-dump.json` (mode `600`; exporting in an interactive shell alone does not affect an already running `procd`-supervised daemon). On unwrapped routers where `/usr/bin/surflare-proxy.real` does not yet exist, run `./scripts/capture_surflare_config.sh` on the router to save raw stdin JSON to `/tmp/surflare_config_<timestamp>.json` (stdout prints phase logs).
- **Formatting Gate (`scripts/check-shfmt.sh`)**: Scans all tracked shell scripts against repository formatting rules and checks that no script grows past the exempted drift recorded in `scripts/shfmt-baseline.txt` (`114` baseline files, `12836` diff lines).
- **NFT Write-Site Drift Gate (`scripts/check-nft-locked-writes.sh`)**: Audits every shell-reachable `nft` call site in `surflare_watchdog.sh` and `router/zoro-exit` against `scripts/nft-write-sites.json` and `scripts/nft-write-sites-zoro-exit.json`.
- **GitHub Actions Continuous Integration (CI) (`.github/workflows/ci.yml`)**: Runs `static gates` (`shfmt`, `shellcheck`, and `check-nft-locked-writes.sh`) and `offline suite` (`scripts/run-tests.sh` on `ubuntu-24.04`, enforcing `hard_fails=0`, `broken=0`, and at least `90` tests run) without a `paths` filter so documentation-only pull requests still report required status checks.

## Supported Platforms and Dependencies

| Distribution / Init System | Mode | Required Packages |
| :--- | :--- | :--- |
| OpenWrt / iStoreOS (`procd`) | `rule`, `global`, `retired` | `bash`, `curl`, `ss` (plus BusyBox `flock` and `ip` via `ip-tiny`/`ip-full`), `nftables` (`nft`), `jq`, `procps-ng-pkill`, `coreutils-paste`, `coreutils-timeout`, `coreutils-grep`, `coreutils-sleep`, `coreutils-date`, `coreutils-nproc`, `conntrack`, `sexpect`, `python3`, `kmod-nft-tproxy`, `kmod-nfnetlink-log`, `smartdns`, `dnsmasq`, `logrotate` |
| Fedora / Ubuntu / Debian / Arch / Red Hat Enterprise Linux (RHEL) / openSUSE (`systemd`) | `PLATFORM=laptop` (`global`) or Linux gateway | `bash`, `curl`, `iproute2`, `nftables`, `util-linux`, `jq`, `procps`, `psmisc`, `python3` |
| Alpine / Gentoo (`OpenRC`), Void Linux (`runit`) | `PLATFORM=laptop` / Linux router | `bash`, `curl`, `iproute2`, `nftables`, `util-linux`, `jq`, `procps`, `psmisc`, `python3` |

## Related Documentation

- [Main Repository README](../README.md)
- [Architecture Diagrams Index](architecture/README.md)
- [Zoro Manual Exit and Sessionless Operation](zoro-and-sessionless.md)
- [Observability, DNS Guard, and Alerting](observability-and-recovery.md)
- [Legacy Router Setup Notes](../router/README.md)
- [Atomic Bundle Deploy Script](../scripts/surflare_deploy.sh)
- [Formatting Gate Script](../scripts/check-shfmt.sh)
- [Raw Config Capture Helper](../scripts/capture_surflare_config.sh)
- [GitHub Actions CI Workflow](../.github/workflows/ci.yml)
