# EasyLAN Egress

**EasyLAN Egress** manages DNS resolution and controls how local-network and Linux host traffic crosses external uplinks. The system combines rule-based `nftables` classification and policy routing with dual-exit proxying, fail-closed killswitch gates, split encrypted DNS, pre-recovery first-fault capture, and atomic router deployments.

> [!NOTE]
> This repository started as `surflare-watchdog`. All deployed runtime file paths (`/etc/init.d/surflare-watchdog`, `/usr/local/sbin/surflare_watchdog.sh`), configuration directories (`/etc/surflare/`), service unit names (`surflare-watchdog`), and `nftables` table names (`sw_lan_tproxy`, `surflare`, `killswitch`) remain unchanged so live upgrades stay compatible.

## Capabilities at a Glance

| Capability | Summary | Implementation | Reference |
| :--- | :--- | :--- | :--- |
| Dual-exit routing | Supports optional local `zoro-xray` (`:7895`) ahead of Surflare `:10800`, or sessionless `SESSION_MODE=retired` | `router/zoro-exit`, `surflare_watchdog.sh` | [Zoro Manual Exit and Sessionless Operation](docs/zoro-and-sessionless.md) |
| Kernel safety gates | Blocks early-boot forwarding (`START=18`), drops unexempted router output, and enforces safe LAN forwarding | `surflare-bootlock`, `killswitch` chains | [Zoro Manual Exit and Sessionless Operation](docs/zoro-and-sessionless.md) |
| Split DNS and cache guard | Enforces local `:53` via SmartDNS `:6053`, guards five one-hour DNS sets against range corruption, and runs bounded cold recovery | `_guard_cn_domain_ranges`, `_manage_smartdns` | [Observability, DNS Guard, and Alerting](docs/observability-and-recovery.md) |
| First-fault capture and alerting | Records the initial failure under `flock` before recovery mutates state, then delivers alerts over a LAN bridge or CN WAN | `_capture_first_fault`, `_deliver_alert` | [Observability, DNS Guard, and Alerting](docs/observability-and-recovery.md) |
| Versioned bundle deployment | Unpacks immutable releases under `/etc/surflare/releases/`, switches `/etc/surflare/current`, and arms deadman rollback | `scripts/surflare_deploy.sh` | [Operations, Atomic Deployment, and Constraints](docs/operations-and-deployment.md) |
| Independent client measurement | Runs client-side DNS lookups and HTTP egress checks across warm caches, cold upstreams, and bypass clients | [scripts/easylan_client_probe.py](scripts/easylan_client_probe.py) | [Observability, DNS Guard, and Alerting](docs/observability-and-recovery.md) |

## Architecture

### System Overview

![EasyLAN Egress System Architecture](docs/architecture.svg)

`docs/architecture.svg` is identical to [docs/architecture/surflare-arch-01-system.svg](docs/architecture/surflare-arch-01-system.svg).

### LAN Packet Classification and Egress Pipeline

![EasyLAN Egress Packet Flow](docs/architecture/surflare-arch-04-packet-flow.svg)

### Split DNS, Cache Guard, and Cold Recovery

![EasyLAN Egress DNS Architecture](docs/architecture/surflare-arch-05-dns-flow.svg)

### Lifecycle State Machine and Atomic Deployment

![EasyLAN Egress State Machine](docs/architecture/surflare-arch-02-state-machine.svg)

### Detection, First-Fault Preservation, and Dual-Route Alerting

![EasyLAN Egress Health and Alerting](docs/architecture/surflare-arch-03-health-check.svg)

For diagram summaries and links to supporting technical documents, see [Architecture Diagrams Index](docs/architecture/README.md).

## Operating Modes and `nftables` Ownership

Two `MODE` routing profiles (`rule` and `global`), optional `SESSION_MODE=retired`, and standalone host execution (`PLATFORM=laptop`) govern traffic steering:

| Profile / Setting | Scope | Domestic vs. Foreign Routing | Proxy / Substrate Behavior |
| :--- | :--- | :--- | :--- |
| `MODE=rule` | Router LAN gateway (`br-lan`) | Kernel skips `@cn_direct`, `@cn6_direct`, `@cn_domain_ips`, `@cn6_domain_ips`, and device bypass sets; application rules split remaining CN traffic | Transparent proxy active on `:7895` (`zoro-exit` on) or `:10800`; rejects non-CN UDP `:443` Quick UDP Internet Connections (QUIC) while allowing Datagram Transport Layer Security (DTLS) `0xfefd` |
| `MODE=global` | Router LAN gateway (`br-lan`) | Kernel skips only LAN, CN, and bypass sets; all remaining non-CN TCP uses the active tunnel | Transparent proxy active; non-CN UDP `:443` QUIC rejected unless DTLS `0xfefd` matches |
| `SESSION_MODE=retired` | Router LAN gateway (`br-lan`) | Keeps full kernel CN/bypass split and SmartDNS groups without a Surflare session | Replaces `:10800` with a fail-closed IPv4 TCP reset anchor (`surflare-retired`); Zoro serves non-CN traffic when `zoro-exit` is on |
| `PLATFORM=laptop` | Single Linux workstation host | Defaults to `MODE=global`; host `output` policy routing steers non-CN traffic through the tunnel | No `br-lan` forwarding or LAN transparent proxy (`tproxy`) chain |

Kernel packet filtering divides across seven core routing and firewall tables (alongside `surflare_moat` and temporary diagnostic `watchdog_trace`):

| Table | Family / Priority | Managed By | Purpose |
| :--- | :--- | :--- | :--- |
| `sw_lan_tproxy` | `inet` (`mangle - 10`) | Watchdog + `20-surflare-lan-tproxy` + `zoro-exit` | Classifies `br-lan` traffic into direct returns, `:7895` (`0x2`), `:10800` (`0x1`) or `surflare-retired` reset, and QUIC/IPv6 resets |
| `surflare` | `inet` (`route -150`; `priority mangle` on `route`/`filter` chains in `retired` mode) | Watchdog + `zoro-exit` | Routes router-originated outbound packets to table `100` (`0x1`) or table `101` (`0x2`) and supplies the `retired` output substrate |
| `killswitch` | `inet` (`filter -10` fwd, `filter +20` out) | Watchdog + `zoro-exit` | Drops unexempted router `output` traffic during outages and enforces mirror-set checks on `forward` |
| `surflare_boot_lock` | `inet` (`forward -200`) | `surflare-bootlock` (`START=18`) | Locks non-LAN forwarding during early boot before `firewall` and the watchdog initialize |
| `dns_enforce` | `ip` (`mangle -20`) | Watchdog | Accepts `@vpn_bypass` or local router destinations on port `53` and rejects external port `53` queries with Internet Control Message Protocol (ICMP) port-unreachable |
| `cn_dns_direct` | `inet` (`route -160`) | Watchdog | Marks domestic upstream DNS over TLS (DoT) and DNS over HTTPS (DoH) queries to six Chinese DNS anycasts with `0xff` so SmartDNS bypasses tunnels |
| `fw4` | `inet` (`srcnat_wan`) | OpenWrt `firewall4` | Supplies WAN Network Address Translation (NAT) masquerading for returned domestic and bypass flows; health-checked every `300s` with `firewall reload` first and `firewall restart` fallback |

## Quick Start

### Install Packages and Service Units

```bash
chmod +x install.sh
sudo ./install.sh
```

On systemd Linux hosts (`Fedora`, `Ubuntu`, `Debian`, `Arch`, `Red Hat Enterprise Linux (RHEL)`, `openSUSE`), the installer sets up host-mode services and laptop diagnostic watchers. On OpenWrt / iStoreOS `procd` routers, the installer deploys `surflare-bootlock` (`START=18`), `surflare-watchdog` (`START=95`), the firewall hotplug script, and `/usr/bin/zoro-exit`. Full distribution support and runtime package lists appear in [Operations, Atomic Deployment, and Constraints](docs/operations-and-deployment.md).

### Configure Before First Start

1. Set a real node tag (`NODE=`) inside `/usr/local/sbin/surflare_watchdog.sh` (ships with `NODE="Chicago"`, or reads `DED_NODE=` when `ENABLED=1` in `/etc/surflare/dedicated.conf`); configuring the placeholder `NODE="your_node_tag"` exits `1` on startup.
2. Deploy SmartDNS rule templates from `router/smartdns/` (`custom.conf.example`, `force-foreign.conf.example`, `gmail-smtp.conf.example`, `surflare-control.conf.example`) and list bypass Media Access Control (MAC) addresses in `/etc/surflare/bypass-macs.conf` if needed.
3. Before calling `zoro-exit on`, verify `/etc/init.d/zoro-xray` and `/etc/zoro-n100-primary.json` exist on the router.

### Manage Services and Zoro Exit Switch

Control the OpenWrt or iStoreOS daemon and follow kernel log output:

```bash
/etc/init.d/surflare-watchdog start
/etc/init.d/surflare-watchdog stop
logread -e surflare
```

Operate the manual Zoro exit switch on routers:

```bash
/usr/bin/zoro-exit status
/usr/bin/zoro-exit check
/usr/bin/zoro-exit on
/usr/bin/zoro-exit off
```

Control the systemd service on Linux hosts:

```bash
sudo systemctl start surflare-watchdog
sudo systemctl stop surflare-watchdog
sudo journalctl -u surflare-watchdog -f
```

### Versioned Atomic Deployment

Deploy version-locked router bundles through `scripts/surflare_deploy.sh` instead of copying standalone scripts (`N100` env sets the default target host when `--remote` is omitted):

```bash
./scripts/surflare_deploy.sh --remote root@<router-ip>
./scripts/surflare_deploy.sh --all --remote root@<router-ip>
./scripts/surflare_deploy.sh --rollback --remote root@<router-ip>
```

### Raw Config Capture for Inject Tests

`tests/ded-exit-inject.sh` reads a captured `surflare-proxy` stdin JSON configuration as input. On routers running the `surflare-proxy` wrapper, pass `SURFLARE_DEBUG=1` in the process environment launching `surflare connect` or `surflare-proxy` to dump runtime configuration to `/tmp/singbox-config-dump.json` (mode `600`; exporting in an interactive shell alone does not affect an already running `procd` daemon). For unwrapped routers where `/usr/bin/surflare-proxy.real` does not yet exist, run `scripts/capture_surflare_config.sh` interactively on the router; it logs phases to stdout and saves the raw JSON file at `/tmp/surflare_config_<timestamp>.json`:

```bash
./scripts/capture_surflare_config.sh
```

See [Operations, Atomic Deployment, and Constraints](docs/operations-and-deployment.md) for deployment flags, deadman rollback, and raw capture details.

## Documentation Map

| Guide | Topics Covered |
| :--- | :--- |
| [Architecture Diagrams Index](docs/architecture/README.md) | Visual index of all five architecture diagrams (`surflare-arch-01` through `surflare-arch-05`) |
| [Zoro Manual Exit and Sessionless Operation](docs/zoro-and-sessionless.md) | `zoro-exit` command-line interface (CLI) contract, exit codes `0..5`, dual ownership models, `SESSION_MODE=retired`, bootlock, and safe teardown |
| [Observability, DNS Guard, and Alerting](docs/observability-and-recovery.md) | Health layers, early TCP detector, log-health scoring, DNS range guard, SmartDNS cold recovery, first-fault capture, dual-route alerting, and client probing |
| [Operations, Atomic Deployment, and Constraints](docs/operations-and-deployment.md) | Atomic bundle release layout, file-descriptor (FD) pinning, deadman rollback, crash adoption (`:10808`), auth error classification, `/run/` inter-process communication (IPC) table, LAN bypass, DTLS `0xfefd`, OpenWrt constraints, distributions, and gates |
| [Legacy Router Setup Notes](router/README.md) | Historical router setup notes (some examples predate `SESSION_MODE=retired` and bare `:10800` updates) |

## Verification, Lock Coverage, and Formatting Contracts

`tests/test_nft_inventory.py` and `scripts/check-nft-locked-writes.sh` verify alignment between runtime code and documentation. `on`, `off`, and `ensure` in `/usr/bin/zoro-exit` share `/var/lock/zoro-exit.lock` with the daemon. CLI contention waits about four seconds, then exits `4` with `health=busy`. The CLI holds that lock across each full mutation, while the daemon acquires it at seven enrolled write sites through `nft_apply_locked` and wraps DNS fallback cleanup around listing and deletion. Of the 113 enrolled sites in `scripts/nft-write-sites.json`, seven are wrapped and the other 106 break down as 38 table/chain/set writes, 34 rule writes, 15 element updates, 16 `nft -f` batch loads and 3 wrapper calls.

Three outcomes during DNS fallback cleanup increment a deferred tick counter stored in `/run/surflare_dns_cleanup_defer` instead of an in-memory shell variable (`connect_vpn` runs in a subshell whose state clears on exit): lock setup failure (exit `70`), contention (exit `75`), or missing `flock` (exit `126` or `127`). When the count reaches `_DNS_CLEANUP_MAX_DEFERRALS (default 3)` and the first deferral is at least `_DNS_CLEANUP_MIN_DEFER_SECS (default 60)` old, the next attempt cleans without holding the lock and logs the escalation. A successful cleanup removes `/run/surflare_dns_cleanup_defer`. For Zoro service shutdown failures, `zoro-exit off` exits `5` with `reason=service-stop-failed`.

Five kinds of daemon write run outside the shared lock because each owns an isolated table or exclusive lifecycle step: full teardown on normal stop or `--teardown`, early boot-lock removal (`destroy table inet surflare_boot_lock`), set element pre-population such as `bypass_src`, isolated rule inserts or deletes for DNS fallback exemptions and `surflare_moat`, and standalone table lifecycle writes (`_setup_kernel_moat` and `delete table inet killswitch_swap` inside `_update_killswitch_server_ips`). Complete behavioral contracts for `zoro-exit`, DNS cleanup, and `check-nft-locked-writes.sh` appear in [Zoro Manual Exit and Sessionless Operation](docs/zoro-and-sessionless.md) and [Operations, Atomic Deployment, and Constraints](docs/operations-and-deployment.md).

`scripts/shfmt-baseline.txt` records the existing exempted shell drift (`114` files, `12836` diff lines), while `scripts/check-shfmt.sh` scans all tracked shell scripts so no file adds formatting drift. [GitHub Actions continuous integration (CI)](.github/workflows/ci.yml) runs `static gates` (`shfmt`, `shellcheck`, and `check-nft-locked-writes.sh`) and `offline suite` (`scripts/run-tests.sh`) on pushes and pull requests without a `paths` filter. Run formatting, write-site drift, and behavioral checks before submitting changes:

```bash
./scripts/check-shfmt.sh
./scripts/check-nft-locked-writes.sh
python3 tests/test_nft_inventory.py
bash tests/test_nft_locked_callers.sh
```
