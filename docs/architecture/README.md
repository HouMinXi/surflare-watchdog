# EasyLAN Egress Architecture Diagrams

This directory contains the Scalable Vector Graphics (SVG) architecture diagrams for **EasyLAN Egress**. Each file uses layered system zones, orthogonal signal routing, and explicit protocol markers.

- [surflare-arch-01-system.svg](surflare-arch-01-system.svg) (identical to [../architecture.svg](../architecture.svg)): Four-column system overview covering managed and bypassed LAN clients, kernel `nftables` chains and policy routing, user-space daemons and proxies, upstream WAN exits, and dual-route alerting.
- [surflare-arch-02-state-machine.svg](surflare-arch-02-state-machine.svg): Boot sequence (`START=18` bootlock through `START=95` watchdog), dual `SESSION_MODE` state graphs (`surflare` session mode and `retired` sessionless mode), and the five-stage atomic bundle deployment and deadman rollback pipeline.
- [surflare-arch-03-health-check.svg](surflare-arch-03-health-check.svg): Multi-plane detection (Surflare Layer 1 and Layer 2 probes, Zoro uplink monitoring, SmartDNS and `fw4` checks, and `scripts/easylan_client_probe.py`), synchronous pre-recovery snapshots (`_capture_first_fault()` writing `first_fault.json` and `current_episode.json` in parallel, separate from `diag_state.json`), and direct dual-route alerting (`deploy/x500/alert-bridge.py` with 24-hour class deduplication plus CN WAN ServerChan fallback).
- [surflare-arch-04-packet-flow.svg](surflare-arch-04-packet-flow.svg): First-match evaluation inside `inet sw_lan_tproxy` prerouting, branching across direct returns, `zoro-xray` (`:7895`), `surflare-proxy` (`:10800`) or `surflare-retired` TCP reset, `inet killswitch`, and `inet fw4` WAN masquerade.
- [surflare-arch-05-dns-flow.svg](surflare-arch-05-dns-flow.svg): Internet Control Message Protocol (ICMP) rejection of non-local port `53` queries (exempting `@vpn_bypass`), forced local resolution through `dnsmasq` and SmartDNS `:6053`, direct domestic DNS over TLS (DoT) and DNS over HTTPS (DoH) queries compared to tunneled foreign DNS, the five non-interval one-hour host hash sets guarded by `_guard_cn_domain_ranges`, and bounded SmartDNS cold recovery (`SMARTDNS_RECOVERY_MAX=3` in `SMARTDNS_RECOVERY_WINDOW=600s`).

## Preview Index

### 1. System Overview

![EasyLAN Egress System Architecture](surflare-arch-01-system.svg)

### 2. Lifecycle State Machine and Atomic Deployment

![EasyLAN Egress Lifecycle State Machine](surflare-arch-02-state-machine.svg)

### 3. Detection, First-Fault Preservation, and Dual-Route Alerting

![EasyLAN Egress Detection and Alerting](surflare-arch-03-health-check.svg)

### 4. LAN Packet Classification and Egress Pipeline

![EasyLAN Egress Packet Classification](surflare-arch-04-packet-flow.svg)

### 5. Split DNS, Non-Interval Cache Guard, and Bounded Cold Recovery

![EasyLAN Egress Split DNS and Recovery](surflare-arch-05-dns-flow.svg)

## Related Documentation

- [Main Repository README](../../README.md)
- [Zoro Manual Exit and Sessionless Operation](../zoro-and-sessionless.md)
- [Observability, DNS Guard, and Alerting](../observability-and-recovery.md)
- [Operations, Atomic Deployment, and Constraints](../operations-and-deployment.md)
- [Legacy Router Setup Notes](../../router/README.md)
