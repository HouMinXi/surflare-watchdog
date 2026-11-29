# Zoro Manual Exit and Sessionless Operation

Manual exit switching through `/usr/bin/zoro-exit` steers `br-lan` TCP egress to port `:7895` ahead of Surflare `:10800`, or serves as primary egress when `SESSION_MODE=retired`.

## Manual Exit Switch (`/usr/bin/zoro-exit`)

`install.sh` deploys `/usr/bin/zoro-exit` (`router/zoro-exit`) on OpenWrt and iStoreOS `procd` routers. Enabling Zoro provides manual primary-exit switching; Surflare never acts as automatic backup if Zoro fails while active.

```bash
ssh root@<router-ip> /usr/bin/zoro-exit status
ssh root@<router-ip> /usr/bin/zoro-exit check
ssh root@<router-ip> /usr/bin/zoro-exit on
ssh root@<router-ip> /usr/bin/zoro-exit on --force
ssh root@<router-ip> /usr/bin/zoro-exit off
```

### Activation and Configuration Requirements (`on` and `on --repair`)

Enabling Zoro with `on` requires `/etc/init.d/zoro-xray`, configuration `/etc/zoro-n100-primary.json`, and an active `:10800` rule (or the `surflare-retired` IPv4 TCP reset anchor when `SESSION_MODE=retired`), unless you pass `--force`. Inside `/etc/zoro-n100-primary.json`, `xray` requires:

- A `tproxy` inbound listening on port `7895`
- A loopback `socks` inbound listening on `127.0.0.1:7890`
- An outbound `sockopt.mark: 255` (`0xff`) so `inet killswitch` exempts Zoro tunnel traffic

Before changing `nftables`, `on` probes the Zoro uplink through SOCKS version 5 (SOCKS5) `127.0.0.1:7890`. After the probe succeeds, `on` installs policy routing (`fwmark 0x2` to routing table `101`) and inserts the Zoro `tproxy ip to :7895` rule before the Surflare `:10800` `tproxy` rule (or retired IPv4 reject anchor). With `--force` and neither rule present, `on` inserts before the first `br-lan` TCP `reject` rule (tombstone or IPv6 reset), or appends to `sw_lan_tproxy` prerouting.

When `/etc/zoro-exit.requested` cannot be read reliably, `on --repair` exits `3` with `health=unknown`.

### Deactivation (`off`) and Exit `5`

`off` removes the Zoro `tproxy` classifier rule, removes `fwmark 0x2` / table `101` routing, clears shared-chain Zoro DNS exemptions, and stops `/etc/init.d/zoro-xray`.

- In `SESSION_MODE=surflare`, `off` exits with an error when the Surflare `:10800` rule is absent (for example, during a tombstone) unless you pass `--force`.
- In `SESSION_MODE=retired`, `off` requires both the `surflare-retired` IPv4 TCP reset anchor and an active `inet killswitch` table unless you pass `--force`.
- When `nft` output cannot be read, `off` exits with an error even when you pass `--force` so it does not stop `zoro-xray` while `nftables` keeps directing LAN TCP to `:7895`.
- When stopping `zoro-xray` fails after clearing rules cleanly, `off` exits `5` with `reason=service-stop-failed` (`4` stays reserved for lock contention or `no-table` / `xray` deferral).

## Read-Only Health Inspection (`status` and `check`)

`status` prints `mode`, `nft`, `route`, `xray_listening`, `surflare_10800` (inspecting `:10800` only, printing `no` in `retired` mode), `order`, `dns` (when `mode` is not `off`), and `probe_dns_*` fields (`skipped` in `status`). When `/etc/zoro-exit.requested` is `on` and fewer than four inspected chains exist, `status` exits `4` early with `mode=lost`, `nft=missing`, and `reason=no-table`, omitting `preserved_tagged_rules`.

`check` performs a read-only SOCKS probe against `127.0.0.1:7890` (`probe_scope=socks`) and a direct UDP DNS query observation (`probe_dns_*`) without mutating kernel state:

| Field | Meaning and Contract |
| :--- | :--- |
| `probe_scope=socks` | Proves probing uses `127.0.0.1:7890` (verifies `xray` outbound health, not LAN client `:7895` traffic) |
| `nft=ok` / `nft=missing` | Presence of all four inspected `nftables` chains (`sw_lan_tproxy`, `surflare` prerouting/output, `killswitch`) |
| `dns=ok\|missing\|misplaced\|residue` | Presence and ordering check for the five shared-chain Zoro DNS rules (`missing`, `misplaced`, or `residue` exits `1`) |
| `fallback=ok` / `fallback=missing` | Presence of the Surflare `:10800` `tproxy` rule text (`missing` in `retired` mode; not proof that Surflare passes packets) |
| `probe_dns_scope=router-external-ipv4-udp` | Fixed DNS probe scope; `probe_dns_target` prints the exact constant address dialed by the probe |
| `probe_dns=ok\|fail\|skipped` | `ok` verifies a matching DNS transaction ID reply; `skipped` pairs with `probe_dns_reason=interpreter-unavailable` or `probe-error` |
| `probe_dns_egress=unverified` | Note clarifying that local transaction ID confirmation does not prove Zoro tunnel egress |
| `dns_lan=not-checked` | Note clarifying that `check` does not verify downstream `br-lan` client DNS behavior |

Summary of `zoro-exit` return codes across `check`, `status`, `ensure`, and `off`:

| Exit Code | Meaning |
| :--- | :--- |
| `0` | Healthy requested `on` state or deliberate clean `off` |
| `1` | Broken `on` state, `mode=lost` with intact tables, `off` residue, or failed `ensure` repair (`rules`, `route`, `anchor`, `data`, `cleanup`, `lock`) |
| `2` | Invalid command-line interface (CLI) usage or arguments |
| `3` | Unreadable `nft` or route state (`reason=nft-or-route`) or unrecognized/unreadable `/etc/zoro-exit.requested` (`mode=unknown`) |
| `4` | Lock contention (`health=busy` after about four seconds) or `reason=no-table` / `reason=xray` (`health=deferred`, `mode=lost`) |
| `5` | `zoro-exit off` cleared rules cleanly, but `/etc/init.d/zoro-xray stop` failed (`reason=service-stop-failed`) |

## Two Rule Ownership Models

Rule management differs by who declares each `nftables` chain:

1. **Classifier Chain (`inet sw_lan_tproxy prerouting`)**: Owned directly by the routing writers. `on` and `ensure` replace any rule carrying the Zoro slot comment tag, and `off` deletes it, including stale variants carrying extra selectors. Nothing tagged in that chain reports as preserved.
2. **Shared Chains (`inet surflare`, `inet killswitch`)**: Declared by watchdog templates and shared across components. Ownership matches the **complete rule body**. When a tagged rule carries a body different from what `zoro-exit` installs, `zoro-exit off` leaves that foreign rule intact and prints `preserved_tagged_rules=<n>` with a warning. `check` prints any non-zero `preserved_tagged_rules` across readable chains.

Rules carrying operator-added `counter` or `log` statements still match ownership regardless of statement position. Adding a `quota` statement alters match semantics, so `zoro-exit` neither accepts a rule with `quota` as installed nor deletes it as foreign. Ownership matching, protocol checks, and data-rule detection normalize numeric kernel protocol outputs (`meta l4proto 6/17`, `ip protocol 1`, `ip6 nexthdr 58`, `meta nfproto 2/10`) emitted under `nft -nn` or when `/etc/protocols` is missing.

## Shared Lock and Watchdog Daemon Restoration

The CLI and watchdog serialize mutations on `/var/lock/zoro-exit.lock` (`nft_apply_locked`):

- `zoro-exit ensure` re-reads `/etc/zoro-exit.requested` under lock and outputs `health=ok`, `repaired` (`data`, `route`, `missing`, `misplaced`), `off`, `cleaned`, `deferred`, `busy`, `unknown`, or `failed`. It never writes intent, starts `zoro-xray`, or probes upstream exits.
- Cleanup under `ensure` checks a full hierarchy snapshot across all four owned chains and both policy-routing components so no partial residue remains. A missing `sw_lan_tproxy` table does not block clearing stale Zoro DNS rules in `surflare` or `killswitch`.
- The watchdog invokes `ensure` (bounded by `ZORO_RESTORE_TIMEOUT=25s` plus a one-second kill grace) when rule shape, order, routes, DNS rules, or listener state drift. Only a `deferred:xray` dead-listener verdict triggers explicit `on --repair`, which re-checks intent under lock so a concurrent manual `off` wins; if `on --repair` fails with a non-`4` exit code, the daemon bypasses the deferral counter and pages immediately. Exit `3` (`unknown`) clears `_zoro_rstamp`.
- Normal `ensure` repairs throttle at `300s` (bypassed on contention, `no-table`, `deferred:xray`, `unknown`, or timeout). Reaching 20 consecutive identical exit-`4` deferrals logs `cause=` locally and sends a static out-of-band Zoro mode-loss alert (note: the alert payload omits the local deferral cause string).
- While `/etc/zoro-exit.requested` is `on`, the daemon probes the Zoro SOCKS uplink every `ZORO_UPLINK_INTERVAL=300s`, including during Surflare storm cooldowns. Alerts report `surflare: Zoro uplink down` (`HTTP <code> (curl exit <rc>)`) only after matching the full classifier data rule (`iifname br-lan`, IPv4 TCP, `tproxy ip to :<ZORO_TPROXY_PORT>`, `meta mark set <ZORO_TPROXY_MARK>`, `ct mark set 0x00000200`), pinned byte-for-byte in `tests/test_zoro_uplink_alert.sh`.

## Lock-Coverage Inventory and Enforcement (`check-nft-locked-writes.sh`)

`scripts/check-nft-locked-writes.sh` statically audits exact `nft` write sites across `surflare_watchdog.sh` (`scripts/nft-write-sites.json`) and `router/zoro-exit` (`scripts/nft-write-sites-zoro-exit.json`) using `shfmt` and Python. It scans heredocs, tracks wrapper launchers (`command`, `exec`, `env`, `timeout`), unquotes escapes (`\nft`, `$'\x6e\x66\x74'`), and rejects brace expansion or suspicious indirections targeting `nft`. It verifies static write-site drift while `tests/test_nft_locked_callers.sh` verifies dynamic lock behavior at run time.

DNS fallback cleanup tracks lock failures in `/run/surflare_dns_cleanup_defer` because `connect_vpn` executes inside a subshell whose variables do not persist. Three lock-acquisition failures (setup error `70`, contention `75`, missing `flock` `126` or `127`) increment the counter. Once deferrals reach `_DNS_CLEANUP_MAX_DEFERRALS (default 3)` and the initial deferral age reaches `_DNS_CLEANUP_MIN_DEFER_SECS (default 60)`, cleanup proceeds unlocked with a log entry.

## Sessionless Mode (`SESSION_MODE=retired` and `unknown`)

Setting `SESSION_MODE=retired` in `/etc/surflare/mode.conf` (default `surflare`) retires the Surflare session dependency (`surflare`, `surflare-proxy`, and `:10800`) so the watchdog manages household firewalling, DNS maintenance, and optional Zoro routing alone.

Under `SESSION_MODE=retired`, startup and the main loop skip `surflare` binary verification, proxy adoption, ISP IP lookups, VPN connects, storm cooldowns, and proxy auto-upgrades. `_restore_tproxy` and `hotplug-nftables-20-surflare-lan-tproxy` swap `:10800` for a fail-closed IPv4 TCP `reject with tcp reset` anchor (`surflare-retired`) while preserving direct CN returns, bypass sets, Datagram Transport Layer Security (DTLS) exemptions, and Quick UDP Internet Connections (QUIC) and IPv6 resets.

`_ensure_retired_substrate` maintains `inet surflare` (`output` `type route` and `prerouting` `type filter priority mangle`) with `lo`, `0xff`, `fib daddr type local`, `@lan_ranges`, and `@cn_output` exemptions plus a router TCP `0x2` mark rule so Zoro DNS and probe egress work without an active Surflare session.

`surflare-bootlock` (`START=18`) skips arming only when `inet killswitch` holds active `reject` rules in both `forward` and `output` chains, and keeps `surflare_boot_lock` past `BOOTLOCK_TIMEOUT` when `SESSION_MODE` is `retired` or `unknown` until an active killswitch replaces it. In `SESSION_MODE=retired`, `stop_service()`, `cleanup()`, `deadman()`, and `--teardown` keep household firewall tables active.

If `/etc/surflare/mode.conf` has unrecognized syntax, cannot be read, is non-regular, or is a broken symlink, `_read_session_mode()` resolves `unknown`. Startup fails closed, while `--teardown`, `cleanup()`, `stop_service()`, `deadman()`, and hotplug scripts block destructive table removal and `:10800` loading (`--teardown-all` serves as explicit override). One-shot `--retire-session` acquires the instance lock, shuts down `surflare-proxy`, sets `SESSION_MODE=retired` in memory only, rebuilds the retired substrate, and keeps household `nftables` protection active without editing `/etc/surflare/mode.conf` (update `/etc/surflare/mode.conf` with `SESSION_MODE=retired` separately so restarts, firewall4 (`fw4`) hotplug, bootlock, and teardown persist sessionless mode).

## Related Documentation

- [Main Repository README](../README.md)
- [Architecture Diagrams Index](architecture/README.md)
- [Observability, DNS Guard, and Alerting](observability-and-recovery.md)
- [Operations, Atomic Deployment, and Constraints](operations-and-deployment.md)
- [Legacy Router Setup Notes](../router/README.md)
- [zoro-exit CLI Implementation](../router/zoro-exit)
- [Locked Write Inventory Gate](../scripts/check-nft-locked-writes.sh)
- [Zoro Uplink Alert Contract Test](../tests/test_zoro_uplink_alert.sh)
