# surflare-watchdog

A resilient watchdog system for [Surflare VPN](https://www.surflare.com) on Linux.
Monitors tunnel health, rotates nodes on failure, and uses surflare-proxy's own
internal urltest results for real-time node health — zero VPN disruption required.

---

## DNS cache guard

SmartDNS writes individual resolved addresses per lookup into five dynamic DNS
host-cache sets (`cn_domain_ips`, `cn6_domain_ips`, `surflare_control`,
`gmail_smtp`, `gmail_smtp6`). In SmartDNS builds where concurrent resolver
threads share one unlocked netlink socket without `nlmsg_seq` matching (such as
`1.2026.07.07-1842`), `_nftset_get_flags()` races omit the closing
`NFT_SET_ELEM_INTERVAL_END` (`IP+1`) element; on `flags interval` sets backed by
`nft_set_rbtree`, kernel `nft_rbtree_commit()` merges orphan start entries into
wide `[IP_A, next_IP)` spans on one table while the peer table keeps single
IPs (which blackholed GitHub and Google on 2026-11-11), and single-byte end
increment drops `.255` and `:xxff` addresses. All five dynamic DNS host-cache
sets now use non-interval `flags timeout; timeout 1h;` hash sets while prefix
sets (`cn_direct`, `cn6_direct`, `bypass_ipv4`, `bypass_ipv6`, `ts_control`,
`lan_ranges`, `lan6_ranges`) retain `flags interval`. `_killswitch_needs_install`
migrates pre-existing interval-typed host sets in `killswitch` from the
embedded heredoc (and `_install_killswitch()` atomically mirrors valid
single-host entries from live `sw_lan_tproxy` so independent `killswitch`
rebuilds cannot drop cached flows), while `_cleanup_on_startup` and
`_lan_tproxy_needs_restore` migrate `sw_lan_tproxy` host sets when a valid
non-interval template is present on disk.

The watchdog also keeps `_guard_cn_domain_ranges()` active once per
`CN_DOMAIN_GUARD_INTERVAL` seconds whenever the loop reaches its normal path;
diagnostic mode and probe deferral skip the whole cycle. It repairs a defect by
rebuilding any affected set in one transaction (flushing every configured copy
and adding back the union of healthy entries) rather than deleting individual
elements. A set whose peer copy is missing, or whose listing cannot be parsed,
is skipped and paged instead of narrowed, because rebuilding from a partial view
is what creates the one-sided state the guard exists to remove.

Pages are throttled per outcome and cause. The repaired page stays off the
fallback channel. A missing peer copy, a missing table, or a listing that
cannot be understood also goes to the fallback channel, on an eight-times
longer window, which holds each cause to three pages a day. The fallback
channel itself allows three pages a day in total and logs the refusal when it
is reached, so two persistent causes still exhaust it in about eight hours. A
repair that was attempted and failed stays on the base window and counts
against that budget. The `inspect` and `tables` causes behave the same way.

## System Architecture

```mermaid
graph TB
    subgraph Internet["Internet"]
        ISP["ISP<br/>(CGNAT)"]
        Relay["Surflare Relay<br/>(Transit)"]
        Exit["Surflare Exit<br/>(6 NA Nodes)"]
        CDN["CDN Targets"]
    end

    subgraph N100["iStoreOS Router (x86_64, 8GB)"]
        subgraph KernelSpace["Kernel Space"]
            PPPoE["pppoe-wan"]
            NFT_KS["inet killswitch<br/>filter +20, policy DROP<br/>0x1/0xff accept"]
            NFT_SF["inet surflare<br/>route mangle -150<br/>mark 0x1 catchall"]
            NFT_TP["inet sw_lan_tproxy<br/>prerouting TCP tproxy<br/>UDP/443 REJECT"]
            NFT_DNS["ip dns_enforce<br/>LAN dport 53 redirect"]
            NFT_MOAT["inet surflare_moat<br/>SYN injection detect"]
            NFT_FW4["inet fw4<br/>masquerade srcnat_wan<br/>forward + input rules"]
            IPRULE["ip rule fwmark 0x1<br/>lookup table 100"]
            BPF["BPF cgroup2<br/>KEEPIDLE clamp 30s"]
        end

        subgraph UserSpace["User Space"]
            WD["surflare_watchdog.sh<br/>lifecycle, health, reconnect<br/>fw4 monitor, instance lock, obs: fd/nft/ct"]
            PROXY["surflare-proxy<br/>sing-box, tproxy inbound<br/>SO_MARK=0xff, proxy_rule_set"]
            CLI["surflare CLI<br/>(auth, connect --daemon)"]
            SDNS["SmartDNS<br/>(domestic/foreign split)"]
            DNSMASQ["dnsmasq"]
        end
    end

    subgraph LAN["LAN Devices"]
        BRLAN["br-lan"]
        Phones["Phones"]
        Laptops["Laptops"]
        Desktop["Desktops"]
        APs["Access Points"]
    end

    Phones & Laptops & Desktop --> BRLAN
    BRLAN --> NFT_TP
    NFT_TP -->|"TCP tproxy<br/>mark 0x1"| PROXY
    NFT_TP -->|"UDP/443 REJECT<br/>(force HTTP/2)"| BRLAN
    NFT_TP -->|"CN direct<br/>(return)"| NFT_FW4
    PROXY -->|"0xff direct"| NFT_SF
    PROXY -->|"0x1 VPN"| NFT_SF
    NFT_SF --> NFT_KS
    NFT_KS -->|"accept"| PPPoE
    NFT_FW4 -->|"masquerade"| PPPoE
    PPPoE --> ISP
    ISP --> Relay
    Relay --> Exit
    Exit --> CDN

    WD -->|"manages"| CLI
    WD -->|"monitors"| PROXY
    WD -->|"installs"| NFT_KS
    WD -->|"restores"| NFT_TP
    WD -->|"monitors fw4"| NFT_FW4
    CLI -->|"creates"| NFT_SF
    CLI -->|"spawns"| PROXY

    BRLAN --> NFT_DNS
    NFT_DNS --> DNSMASQ
    DNSMASQ --> SDNS
    BPF -.->|"socket layer"| PROXY
```

> **[High-resolution SVG](docs/architecture.svg)** -- full architecture diagram with traffic flow.

**Key insight:** surflare-proxy already runs sing-box urltest outbounds for every
node and transit combination, using the local CN IP as the probe source. Errors
are logged; successes are silent (DEBUG level). `surflare_log_health.sh` reads
these errors to determine node health — no active probing, no VPN disruption.

---

## How They Work Together

### Normal operation

```
[every 3 min — cron]
surflare_log_health.sh
      |-- tail last 2MB of /var/log/surflare/surflare-proxy.log
      |-- count urltest errors per node/transit combo in last 10 min
      |-- errors > 10  => mark unhealthy
      '-- write /run/surflare_node_health.json (atomic, 0600)

[every 30s]
surflare_early_detector.sh samples ss metrics
      |-- cwnd <= 1  (+2 pts per connection)
      |-- rto > 8000 (+2 pts per connection)
      |-- backoff >= 3 (+2 pts per connection)
      '-- if total score >= 16: SIGUSR1 -> watchdog wakes immediately

[every 30s, or on SIGUSR1]
surflare_watchdog.sh health check
      |-- curl probes (2 targets, parallel, --max-time 8)
      |-- PASS: log "VPN healthy"
      '-- FAIL: _rotate_node()
                |-- reads /run/surflare_node_health.json
                |-- skips candidates with > 10 urltest errors
                '-- connect to next healthy candidate
```

### Tunnel failure and fast recovery

```
Tunnel degrades silently
      |
early_detector sees cwnd/rto/backoff worsen  (within 30s)
      |
SIGUSR1 sent to watchdog PID
      |
watchdog interrupts sleep, runs health check immediately
      |
health check fails -> _rotate_node()
      |
reads pre-computed node health, skips confirmed-dead nodes on first try
      |
connects to next healthy candidate

Before:  detect 120s + try each node serially (8s each)
After:   detect <30s + skip dead nodes immediately
```

---

## DNS Architecture

```mermaid
flowchart TB
    LAN["LAN Device<br/>DNS query :53"]

    subgraph DNSEnforce["ip dns_enforce"]
        ENF_CHK{"src in<br/>bypass_devices?"}
        ENF_REDIR["redirect dport 53<br/>to local resolver"]
        ENF_PASS["pass through<br/>(device manages own DNS)"]
    end

    LAN --> ENF_CHK
    ENF_CHK -->|no| ENF_REDIR
    ENF_CHK -->|yes| ENF_PASS

    subgraph LocalDNS["Local DNS Stack"]
        DNSMASQ["dnsmasq :53<br/>(cache, LAN relay)"]

        subgraph SmartDNS["SmartDNS :6053"]
            SDNS_ROUTE{"Domain<br/>classification"}

            subgraph DomGroup["Domestic Group"]
                DOM_DOT["DoT/DoH to domestic<br/>DNS providers"]
                DOM_DIRECT["DIRECT via ISP<br/>(no VPN, no mark)"]
            end

            subgraph ForGroup["Foreign Group"]
                FOR_UDP["UDP :53 to<br/>public resolvers"]
                FOR_MARK["OUTPUT chain<br/>dport 53 mark 0x1"]
                FOR_VPN["via VPN tunnel<br/>(encrypted)"]
            end

            subgraph Bootstrap["Bootstrap DNS"]
                BOOT["domestic plain UDP<br/>-exclude-default-group<br/>(resolves upstream hostnames)"]
            end
        end

        subgraph DoHProxy["https-dns-proxy (3 instances)"]
            DOH_ALI[":5053 domestic DoH"]
            DOH_CF[":5054 CDN DoH"]
            DOH_PUB[":5055 domestic DoH"]
            DOH_MARK["OUTPUT chain<br/>dport 443 mark 0x1<br/>via VPN tunnel"]
        end
    end

    ENF_REDIR --> DNSMASQ
    DNSMASQ --> SDNS_ROUTE
    DNSMASQ --> DOH_ALI & DOH_CF & DOH_PUB

    SDNS_ROUTE -->|"domestic<br/>domains"| DOM_DOT
    SDNS_ROUTE -->|"foreign<br/>domains"| FOR_UDP
    SDNS_ROUTE -->|"bootstrap"| BOOT

    DOM_DOT --> DOM_DIRECT
    FOR_UDP --> FOR_MARK --> FOR_VPN
    DOH_ALI & DOH_CF & DOH_PUB --> DOH_MARK

    subgraph ProxyDNS["sing-box Internal DNS (SO_MARK=0xff)"]
        SB_DNS_ROUTE{"Query type"}
        SB_DIRECT_DNS["domestic resolvers<br/>DoT/DoH DIRECT<br/>(0xff accept, via ISP)"]
        SB_REMOTE_DNS["foreign DoH<br/>via urltest outbound<br/>(through relay tunnel)"]
        SB_REJECT["blocked endpoints<br/>tcp 443 REJECT<br/>(nft rule at chain head)"]
    end

    SB_DNS_ROUTE -->|"internal domains<br/>captive portal"| SB_DIRECT_DNS
    SB_DNS_ROUTE -->|"tproxy-in foreign"| SB_REMOTE_DNS
    SB_DNS_ROUTE -->|"blocked DoH<br/>endpoints"| SB_REJECT
    SB_REJECT -->|"ECONNREFUSED<br/>instant fallback"| SB_DIRECT_DNS

    subgraph NftSet["SmartDNS nftset Integration"]
        NFTSET_RESOLVE["domestic domains on<br/>foreign CDN resolved"]
        NFTSET_ADD["resolved IPs added to<br/>domestic_domain_ips set<br/>(1h timeout)"]
        NFTSET_SYNC["watchdog syncs set<br/>tproxy -> killswitch<br/>(every 600s)"]
        NFTSET_BYPASS["killswitch accepts<br/>these IPs as domestic"]
    end

    SDNS_ROUTE -.->|"nftset<br/>trigger"| NFTSET_RESOLVE
    NFTSET_RESOLVE --> NFTSET_ADD --> NFTSET_SYNC --> NFTSET_BYPASS
```

LAN devices must use the router as their DNS server. `ip dns_enforce` rejects
any direct DNS queries to external resolvers. SmartDNS splits domestic and
foreign domains: domestic queries go direct via ISP (DoT), foreign queries
are encrypted through the VPN tunnel. Resolved domestic IPs are injected into
nftsets for tproxy bypass.

---

## Three-Mode State Machine

The watchdog operates in three modes, selected by the `MODE` variable in
`/etc/surflare/mode.conf` (survives redeploy on iStoreOS overlay). Each mode
differs in which nftables tables are created and how traffic is routed.

### Mode overview

| Mode | Target | Value | Traffic path |
|------|--------|-------|-------------|
| **Router Rule** | N100 router (default) | `rule` | LAN tproxy + cn_direct POPULATED + sing-box CN split |
| **Router Global** | N100 router (alt) | `global` | LAN tproxy + cn_direct POPULATED (CN bypass at nft layer) |
| **Laptop Global** | Z66 laptop | `global` | No tproxy, no dns_enforce; local traffic only |

cn_direct is loaded in ALL modes (belt-and-suspenders with sing-box geoip,
which misses some cloud CDN APAC ranges). In rule mode, cn_direct hits go
direct via ISP; misses still reach sing-box for app-layer CN split. Laptop
Global skips LAN-facing tables entirely (no tproxy, no dns_enforce) since
there is no downstream LAN.

---

### nftables table ownership

The watchdog and the surflare binary each own specific nftables tables. This
matrix shows who creates, manages, and tears down each table.

```
+--------------------+-------------------+-----------------+-----------------+-----------------+
| Table              | Owner             | Router Rule     | Router Global   | Laptop Global   |
+--------------------+-------------------+-----------------+-----------------+-----------------+
| inet surflare      | surflare binary   | output chain    | same + watchdog | same as router  |
|                    |                   | (fwmark route)  | adds cn_ipv4/   | global          |
|                    |                   | + prerouting    | cn_ipv6 sets    |                 |
|                    |                   | (tproxy :10800) | + accept rules  |                 |
|                    |                   | + server_ports  |                 |                 |
|                    |                   | + icmp drop     |                 |                 |
+--------------------+-------------------+-----------------+-----------------+-----------------+
| inet killswitch    | watchdog          | output (policy  | same            | same            |
|                    |                   | drop, server_ips|                 |                 |
|                    |                   | /bypass)        |                 |                 |
|                    |                   | + forward (LAN  |                 |                 |
|                    |                   | protection)     |                 |                 |
+--------------------+-------------------+-----------------+-----------------+-----------------+
| inet sw_lan_tproxy | watchdog          | prerouting (LAN | same            | same as router  |
|                    |                   | TCP tproxy      |                 | global          |
|                    |                   | :10800, QUIC    |                 |                 |
|                    |                   | reject),        |                 |                 |
|                    |                   | cn_direct       |                 |                 |
|                    |                   | POPULATED       |                 |                 |
+--------------------+-------------------+-----------------+-----------------+-----------------+
| ip dns_enforce     | watchdog          | DNS enforcement | same            | NOT CREATED     |
|                    |                   | (LAN DNS thru   |                 | (laptop)        |
|                    |                   | router)         |                 |                 |
+--------------------+-------------------+-----------------+-----------------+-----------------+
| inet surflare_moat | watchdog          | FIN/RST window  | same            | same            |
|                    |                   | detection       |                 |                 |
+--------------------+-------------------+-----------------+-----------------+-----------------+
| inet fw4           | OpenWrt fw4       | masquerade +    | same            | NOT CREATED     |
|                    | service           | forward rules;  |                 | (laptop)        |
|                    |                   | watchdog        |                 |                 |
|                    |                   | monitors +      |                 |                 |
|                    |                   | auto-recovers   |                 |                 |
+--------------------+-------------------+-----------------+-----------------+-----------------+
| inet watchdog_trace| watchdog          | packet trace    | same            | same            |
|                    |                   | diagnostics     |                 |                 |
+--------------------+-------------------+-----------------+-----------------+-----------------+
| inet               | bootlock init     | boot-time       | same            | NOT CREATED     |
| surflare_boot_lock | script (S18)      | lockdown,       |                 | (laptop)        |
|                    |                   | removed by      |                 |                 |
|                    |                   | watchdog or     |                 |                 |
|                    |                   | self-destructs  |                 |                 |
|                    |                   | at 120s         |                 |                 |
+--------------------+-------------------+-----------------+-----------------+-----------------+
```

---

### Main loop state machine

The main loop runs every `CHECK_INTERVAL` (default 30s). Each iteration
follows this decision tree:

```mermaid
stateDiagram-v2
    [*] --> STOPPED

    STOPPED --> STARTUP: init script start

    state STARTUP {
        [*] --> setup_moat: _setup_kernel_moat()
        setup_moat --> cleanup: _cleanup_on_startup()
        cleanup --> dns_enforce: _ensure_dns_enforce()
        dns_enforce --> install_ks: _install_killswitch()\nfresh 0x1+0xff permanent
        install_ks --> get_isp: _get_isp_ip()
        get_isp --> [*]
    }

    STARTUP --> MAIN_LOOP

    state MAIN_LOOP {
        [*] --> check_local: detect local VPN state
        check_local --> connect: state lost
        check_local --> health_cycle: state OK
        health_cycle --> check_local: sleep CHECK_INTERVAL\n30s normal / 15s degraded
    }

    state CONNECT_VPN {
        [*] --> flush_surflare: 1. flush inet surflare
        flush_surflare --> unarm_ks: 2. delete killswitch\n(API access)
        unarm_ks --> auth: 3. refresh_auth()\nreactive, event-driven
        auth --> daemon: 4. surflare connect\n--daemon
        daemon --> rearm_ks: 5. _install_killswitch()\nfresh
        rearm_ks --> phase1: 6. Phase 1\nlocal state check\n20s timeout
        phase1 --> phase2: 7. Phase 2\ndata-plane ping\n60s timeout
        phase2 --> chnroute: 8. _setup_chnroute()
        chnroute --> tproxy: 9. _restore_tproxy()
        tproxy --> [*]
    }

    MAIN_LOOP --> CONNECT_VPN: state lost / fail_count >= 4

    state HEALTH_MONITOR {
        [*] --> local_check: Layer 1\nlocal state
        local_check --> probes: Layer 2\n7 parallel probes
        probes --> proxy_path: proxy path check\nvia tproxy
        proxy_path --> egress: tunnel egress check\n3 targets x 2 retries
        egress --> evaluate
        evaluate --> healthy: OK / TUNNEL_OK\nreset counters
        evaluate --> degraded: FAIL\nfail_count++
        degraded --> threshold: fail_count >= 4?
        threshold --> [*]: no, continue
    }

    CONNECT_VPN --> HEALTH_MONITOR: connected

    HEALTH_MONITOR --> RECONNECT: fail_count >= FAIL_THRESHOLD(4)

    state RECONNECT {
        [*] --> rotate: _rotate_node()\nround-robin candidates
        rotate --> storm_check: storm protection
        storm_check --> cooldown: 5 reconnects\nin window
        storm_check --> reconnect_vpn: under threshold
        cooldown --> reconnect_vpn: 600s cooldown\nrestore tproxy domestic bypass
        reconnect_vpn --> [*]
    }

    RECONNECT --> CONNECT_VPN: retry connection

    MAIN_LOOP --> STOP: SIGTERM / SIGINT

    state STOP {
        [*] --> stop_trace: stop_packet_trace()
        stop_trace --> teardown_nft: nftables teardown FIRST\n_full_teardown() or modular
        teardown_nft --> kill_procs: killall proxy\nsexpect, route_updater
        kill_procs --> wait_auth: auth wait\n5s timeout then SIGKILL
        wait_auth --> rm_pid: rm PIDFILE
        rm_pid --> [*]
    }

    STOP --> STOPPED: all clean
```

#### Health check detail

```mermaid
flowchart TB
    START["check_vpn_health()<br/>every 30s normal / 15s degraded"]

    subgraph L1["Layer 1: Local State Check"]
        LOCAL["check_vpn_local_state()"]
        L1_PROC{"proxy process<br/>alive?"}
        L1_NFT{"inet surflare<br/>table exists?"}
        L1_ROUTE{"fwmark ip rule<br/>exists?"}
        L1_OK["LOCAL OK"]
        L1_FAIL["LOCAL_FAIL"]
    end

    START --> LOCAL
    LOCAL --> L1_PROC
    L1_PROC -->|no| L1_FAIL
    L1_PROC -->|yes| L1_NFT
    L1_NFT -->|no| L1_FAIL
    L1_NFT -->|yes| L1_ROUTE
    L1_ROUTE -->|no| L1_FAIL
    L1_ROUTE -->|yes| L1_OK

    subgraph L2["Layer 2: Remote Probes (parallel)"]
        direction TB
        subgraph AllPids["all_pids group (first-success-wins kill)"]
            P1["Probe 1: Search Engine"]
            P2["Probe 2: CDN Trace"]
            P3["Probe 3: CDN Trace Alt"]
            P4["Probe 4: IP Echo A"]
            P5["Probe 5: IP Echo B"]
            P6["Probe 6: IP Echo C"]
        end
        subgraph Independent["Independent (G1 blindspot fix)"]
            P7["Probe 7: Proxy Path<br/>curl via OUTPUT chain<br/>fwmark 0x1 -> tproxy<br/>-> sing-box -> VPN"]
        end
    end

    L1_OK --> P1 & P2 & P3 & P4 & P5 & P6 & P7

    FIRST_WIN["First success from<br/>all_pids kills others"]
    P1 & P2 & P3 & P4 & P5 & P6 --> FIRST_WIN

    subgraph Evaluate["Result Evaluation"]
        CHK_EXIT["Check exit IP"]
        IS_DOM{"Exit IP is<br/>domestic?"}
        IS_OK["health=TUNNEL_OK"]
        IS_DOM_RESULT["health=DOMESTIC_EXIT<br/>deferred confirm<br/>(wait 3s for other probes)"]

        P7_CHK["Probe 7 result"]
        P7_FAIL{"Probe 7<br/>FAIL?"}
        EGRESS["_check_tunnel_egress()<br/>3 targets x 2 retries"]
        PROXY_BROKEN["health=PROXY_BROKEN"]
        EGRESS_OK["Single-target issue<br/>(CDN PoP routing)"]
    end

    FIRST_WIN --> CHK_EXIT
    CHK_EXIT --> IS_DOM
    IS_DOM -->|no| IS_OK
    IS_DOM -->|yes| IS_DOM_RESULT

    P7 --> P7_CHK
    P7_CHK --> P7_FAIL
    P7_FAIL -->|yes| EGRESS
    P7_FAIL -->|no| IS_OK
    EGRESS -->|all fail| PROXY_BROKEN
    EGRESS -->|some pass| EGRESS_OK

    subgraph Counters["Counter Logic"]
        HEALTHY["OK / TUNNEL_OK<br/>reset fail_count=0<br/>heartbeat log every 600s"]
        DEGRADED["DOMESTIC_EXIT<br/>LOCAL_FAIL<br/>PROXY_BROKEN<br/>fail_count++"]
        THRESH{"fail_count >=<br/>FAIL_THRESHOLD(4)?"}
        RECONNECT["Trigger RECONNECT"]
        CONTINUE["Continue monitoring"]
    end

    IS_OK --> HEALTHY
    EGRESS_OK --> HEALTHY
    IS_DOM_RESULT --> DEGRADED
    L1_FAIL --> DEGRADED
    PROXY_BROKEN --> DEGRADED

    DEGRADED --> THRESH
    THRESH -->|yes| RECONNECT
    THRESH -->|no| CONTINUE
```

---

### Auth lifecycle

Authentication runs in the background to avoid blocking the main health-check
loop. Errors are classified into three categories with different retry
strategies.

```
Reactive auth (event-driven, no periodic timer):

  The surflare binary manages JWT renewal internally (detour_refresh.go).
  Watchdog only calls refresh_auth when surflare status reports auth needed.

  Triggers (in connect_vpn, before surflare connect --daemon):

    1. surflare status: "not logged in" / "session expired"
       --> refresh_auth (up to LOGIN_RETRIES=5 with backoff)
    2. surflare status: "subscription not active"
       --> log warning, 1h cooldown, do NOT refresh
    3. surflare status timeout (rc=124) or error (rc!=0)
       --> treat as auth needed, attempt refresh_auth

  Signal file IPC (connect_vpn subshell -> main loop):

    /run/surflare_auth_fail_signal: "fatal" | "retryable" | "subscription"
      "subscription" --> 1h cooldown (reconnect won't help)
      "fatal"        --> auth_fail_count = threshold
      "retryable"    --> auth_fail_count++
      threshold hit  --> force reconnect

Error classification (_classify_auth_error):

  +---------------------------+-----------+----------------------------------+
  | Pattern                   | Class     | Action                           |
  +---------------------------+-----------+----------------------------------+
  | Too Many Requests / 429   | FATAL     | immediate break, rc=2            |
  | invalid username/password | FATAL     | immediate break, rc=2            |
  | Subscription expired      | FATAL     | immediate break, rc=2            |
  | Device limit              | FATAL     | immediate break, rc=2            |
  | Account check failed      | FATAL     | immediate break, rc=2            |
  | timeout / network error   | RETRYABLE | auth_fail_count++, retry         |
  +---------------------------+-----------+----------------------------------+

  Backoff: 3s --> 6s --> 12s --> 24s --> 48s (cap 60s)
```

---

### Crash recovery (_cleanup_on_startup)

On startup (or watchdog restart), the cleanup function first checks for an
inherited proxy: its process must be alive, port 10800 must listen, and the
`inet surflare` table must exist. When the loopback diagnostic inbound on
127.0.0.1:10808 is present, an HTTPS request through it must return 204 from
one of two independent targets within eight seconds per target. curl ignores
its default config file and proxy-bypass environment for this check. A running
but unresponsive diagnostic inbound cannot be rescued by a successful CLI ping.
Older installations without that inbound retain the bounded CLI ping check,
which must complete successfully and report zero packet loss.

A working proxy is adopted without killing it or clearing its routing table.
Otherwise the cleanup function restores a consistent state from any prior
crash or unclean shutdown. Steps execute in order:

```
 1. Kill stale surflare-proxy holding port 10800
 2. Clean stale PID file (check if process is actually dead)
 3. Remove stale lock file (unconditional)
 4. Kill zombie surflare processes (killall -9)
 5. Detect tombstoned tproxy
      - reject rules left behind from prior crash
      - restore tproxy rules from nft file
      - both modes: also repopulate cn_direct sets
 6. Clean orphaned watchdog_trace table
 7. Clean stale IPC files
      - /run/surflare_auth_fail_signal
      - /run/surflare_stale_warn
      - /run/surflare_auth_bg_active
 8. Flush inet surflare (binary's table)
 9. Ensure dns_enforce table (router only; skipped on laptop)
10. Clean ip rules (remove stale fwmark entries)
```

After cleanup, the watchdog proceeds to the normal main loop.

---

### Diagnostic mode (SIGUSR2)

Sending SIGUSR2 to the watchdog PID toggles diagnostic mode. This is useful
when you need to manually interact with the surflare CLI while keeping the
VPN tunnel and nftables rules alive.

```
  Normal operation               SIGUSR2 received
  +------------------+          +------------------+
  | _diag_mode = 0   | ------->| _diag_mode = 1   |
  | full health loop |          | sleep only       |
  +------------------+          +------------------+
         ^                              |
         |         SIGUSR2 again        |
         +------------------------------+

When _diag_mode=1:
  - Main loop sleeps CHECK_INTERVAL, skips all logic
  - nft tables stay active (killswitch, tproxy, moat)
  - User can run surflare CLI for manual diagnosis
  - Send USR2 again to resume normal operation
```

---

### IPC files

All IPC uses files under `/run/` (tmpfs). Writers and readers are listed
below. Crash recovery cleans stale files on startup.

```
+-----------------------------+--------------+--------------+-------------------+
| File                        | Writer       | Reader       | Cleaner           |
+-----------------------------+--------------+--------------+-------------------+
| surflare_watchdog.pid       | main loop    | USR1 trap,   | cleanup()         |
|                             | (echo $$)    | early_detect |                   |
+-----------------------------+--------------+--------------+-------------------+
| surflare_watchdog.lock      | connect_vpn  | connect_vpn  | crash recovery    |
|                             | (flock)      | (flock)      |                   |
+-----------------------------+--------------+--------------+-------------------+
| surflare_last_refresh       | auth success | stale-token  | never (persist)   |
+-----------------------------+--------------+--------------+-------------------+
| surflare_auth_fail_signal   | connect_vpn  | main loop    | crash recovery,   |
|                             | subshell     | reconnect    | reader            |
+-----------------------------+--------------+--------------+-------------------+
| surflare_stale_warn         | stale-token  | stale-token  | auth success,     |
|                             | check        | rate limit   | crash recovery    |
+-----------------------------+--------------+--------------+-------------------+
| surflare_auth_bg_active     | bg auth      | connect_vpn  | collector,        |
|                             | launch       | skip guard   | crash recovery    |
+-----------------------------+--------------+--------------+-------------------+
| surflare_detector.alive     | early_detect | main loop    | never             |
+-----------------------------+--------------+--------------+-------------------+
| surflare_watchdog.early_ack | USR1 trap    | early_detect | cleanup()         |
+-----------------------------+--------------+--------------+-------------------+
| surflare_503_state          | 503 monitor  | health check | _stop_proxy_log   |
|                             | (atomic mv)  | G2 override  | _monitor,         |
|                             |              |              | _full_teardown    |
+-----------------------------+--------------+--------------+-------------------+
```

All paths are relative to `/run/`. Files are mode 0600 and live on tmpfs
(no persistent storage needed).

---

## Components

### `surflare_watchdog.sh` -- Main daemon

| Feature | Detail |
|---|---|
| Health check | 7 parallel probes including Probe 7 (tproxy path through sing-box) |
| G1 blindspot | Probe 7 detects proxy path failure when direct probes succeed |
| G2 503 override | 503 monitor writes evidence to state file; health check overrides Probe 7 when count >= 10 within time window (ADR-0001) |
| Log-based skip | `_node_is_log_healthy()` skips nodes with recent urltest errors |
| Cascade fast-rotate | `reconnect_count >= 2` triggers rapid try of all candidates |
| Storm protection | `STORM_COOLDOWN=600s` after all candidates exhausted |
| Reconnect rate limit | Max 3 reconnects in 600s sliding window |
| Kill switch | nftables drops non-tunnel traffic while VPN is down |
| CN bypass | cn_direct (2344 CIDRs) + SmartDNS nftset (111K domains) for domestic traffic |
| BPF keepalive | Dual BPF programs clamp TCP keepalive to 30s (CGNAT NAT mapping preservation) |
| Fail-open | After 5 global auth failures, removes kill switch; retries with backoff |
| Early warn | USR1 trap wakes watchdog for immediate health check |
| fw4 health | `_check_fw4_health` every 300s, auto-recovery via `firewall reload` (preserves surflare table; restart would flush entire ruleset) |
| Instance lock | flock fd 200 prevents duplicate instances; cleanup gated on `_instance_lock_acquired` flag |

### `surflare_early_detector.sh` -- TCP degradation sensor

Polls `ss -tnp state established` every `MONITOR_INTERVAL=30s`. Scores each
surflare connection on three TCP metrics:

| Metric | Condition | Score |
|---|---|---|
| Congestion window | cwnd <= 1 | +2 pts |
| Retransmit timeout | rto > 8000 ms | +2 pts |
| Exponential backoff | backoff >= 3 | +2 pts |

When combined score reaches `DEGRADATION_THRESHOLD` (default 16), sends `SIGUSR1`
to the watchdog PID.

### `surflare_log_health.sh` -- Real-time node health monitor

Runs every 3 minutes via cron. Reads the last 2MB of
`/var/log/surflare/surflare-proxy.log` and extracts urltest error counts
for each node/transit combination.

**Why this works:** surflare-proxy (sing-box) runs urltest outbounds for all
node combinations using the local CN IP as the source. Failed probes are logged
at ERROR level; successful probes are silent. Error presence = unhealthy.
No VPN connection or disruption required.

Output: `/run/surflare_node_health.json` (mode 0600, tmpfs)

| Field | Meaning |
|---|---|
| `error_count` | urltest errors in the last 10 minutes |
| `urltest_healthy` | `error_count <= 10` |
| `last_error` | most recent error message (truncated to 120 chars) |

Watchdog uses `_node_is_log_healthy(node, transit)` to skip candidates
with `error_count > 10` during rotation. Stale file (> 20 min old) is
treated as healthy — cascade handles actual failures.

### `surflare_node_probe.sh` -- Manual diagnostic tool

**Not scheduled.** Run on demand to get a point-in-time assessment of all
configured nodes. Requires briefly disconnecting the current VPN session per
candidate (~26s per exit node, ~30s per transit node).

Records L4 TCP RTT, L7 TTFB, exit country, path-quality signals (SYN ratio,
RST injection, SACK rate), server IPs, and current urltest health status.
Results written to `/run/surflare_probe_results.json`.

---

## Dependencies

| Command | Package | Required by |
|---|---|---|
| `curl` | curl | watchdog, node_probe |
| `ss` | iproute2 | watchdog, early_detector |
| `nft` | nftables | watchdog |
| `flock` | util-linux | watchdog, node_probe |
| `pgrep` / `pkill` | procps | all |
| `python3` | python3 | log_health, node_probe |
| `surflare` / `surflare-proxy` | Surflare package | all |
| `/var/log/surflare/surflare-proxy.log` | written by surflare-proxy | log_health |

---

## Install

```bash
git clone git@github.com:HouMinXi/surflare-watchdog.git
cd surflare-watchdog
sudo bash install.sh
```

`install.sh` detects the init system (systemd / OpenRC / procd / runit), copies
scripts to `/usr/local/sbin/` (plus `/usr/bin/zoro-exit` on procd routers),
installs and enables services, and adds the log_health cron entry.

```bash
# Auth setup (optional — TPM2-backed password storage)
sudo bash ./setup_auth.sh

# Start
sudo systemctl start surflare-watchdog
sudo systemctl start surflare-early-detector
```

---

## Configuration

**`surflare_watchdog.sh`**

```bash
NODE="Dallas"
NODE_CANDIDATES=("Dallas" "Los Angeles" "Chicago" "New York" "Atlanta" "Miami")
MODE="rule"             # externalized to /etc/surflare/mode.conf on router
TRANSIT="auto"          # surflare picks relay automatically
CHECK_INTERVAL=30       # seconds between health checks
FAIL_THRESHOLD=4        # consecutive failures before reconnect
STORM_COOLDOWN=600      # seconds after all candidates exhausted
TPROXY_503_ROTATE_THRESHOLD=5  # inbound/tproxy 503s in health window -> rotate
                               # urltest 503s do not override Probe 7 or hold reconnect
```

**`surflare_early_detector.sh`**

```bash
MONITOR_INTERVAL=30       # seconds between ss samples
DEGRADATION_THRESHOLD=16  # combined score to fire SIGUSR1
COOLDOWN=300              # minimum seconds between signals
```

**`surflare_log_health.sh`**

```bash
DEFAULT_WINDOW=10   # minutes of log to scan for errors
# Called with: surflare_log_health.sh [--window-minutes N] [--out FILE]
```

---

## Usage

```bash
# Start services
sudo systemctl start surflare-watchdog
sudo systemctl start surflare-early-detector

# Live log
sudo dmesg -w | grep surflare

# Current node health (updated every 3 min by cron)
sudo python3 -m json.tool /run/surflare_node_health.json

# Manual diagnostic probe (disconnects VPN briefly)
sudo /usr/local/sbin/surflare_node_probe.sh
sudo python3 -m json.tool /run/surflare_probe_results.json
```

### Zoro manual exit (procd router installs only)

`install.sh` installs this switch only when it detects a procd/openwrt router.
The optional Zoro switch is a manual A/B path, not an automatic failover:

```bash
ssh root@192.168.100.1 /usr/bin/zoro-exit status
ssh root@192.168.100.1 /usr/bin/zoro-exit check
ssh root@192.168.100.1 /usr/bin/zoro-exit on
# on --force bypasses the missing-Surflare precondition
ssh root@192.168.100.1 /usr/bin/zoro-exit off
```

`on` requires an existing `/etc/init.d/zoro-xray` service and the xray config
`/etc/zoro-n100-primary.json`, and a live Surflare `:10800` rule unless
`--force` is used. The xray
config needs a tproxy inbound on `7895`, a loopback SOCKS inbound on `7890`,
and an outbound `sockopt.mark: 255`; without that mark the Surflare killswitch
drops the Zoro uplink. `on` probes the
Zoro uplink through xray SOCKS before changing nft, then inserts a Zoro tproxy
rule before the existing Surflare `:10800` rule. With `--force` and no
`:10800` rule, it inserts before the first `br-lan` TCP `reject` (the Surflare
tombstone or the IPv6 reject, which render alike) when one exists, otherwise
appends at the end of the chain. Surflare stays configured, but
it is not an automatic fallback: if xray or the Zoro node dies while the rule
is present, LAN TCP has no working exit until `off` removes the rule. With a
Surflare tombstone, `off --force` removes the Zoro rule but does not restore
connectivity; Surflare must recover first.

`off` removes the Zoro rule, the fwmark `0x2`/table 101 route, and stops
`/etc/init.d/zoro-xray`. If Surflare `:10800` is missing (tombstone), `off`
refuses by default; use `off --force` to remove the Zoro-only path. When nft
itself is unreadable, `off` refuses even with `--force`: stopping the service
while the rule may remain would blackhole LAN TCP.

`check` is read-only. `probe_scope=socks` means the probe uses xray's SOCKS
inbound `127.0.0.1:7890`, not the LAN tproxy path; its success proves the xray
outbound, not that LAN clients are already using it. When the four inspected
chains are present (`nft=ok`), it prints `mode`, `nft`, `probe_scope`, `route`,
`xray_listening`, `fallback`, `order`, `dns` (omitted on the two `mode=unknown`
paths and on clean `mode=off`), `probe_http`, and `probe`. When a required parent
table or chain is absent while `/etc/zoro-exit.requested` is `on`, it exits `4`
early with `mode=lost`, `nft=missing`, `probe_scope=socks`, `reason=no-table`,
`probe_http=skipped`, and `probe=skipped` (omitting `route`, `xray_listening`,
`fallback`, `order`, and `dns`). `dns` is a compatibility field for the presence
and ordering of the five installed router DNS rules, not proof that a query used
Zoro. Destination- and interface-scoped exemptions are intentionally preserved.
The separate DNS observation prints `probe_dns_scope=router-external-ipv4-udp`,
`probe_dns_target`, `probe_dns=ok|fail|skipped`, `probe_dns_egress=unverified`,
and `dns_lan=not-checked`, plus `probe_dns_reason` when the probe could not run.
`probe_dns_target` is the resolver the probe body actually sends to, printed from
the same constant the body reads, so a repointed probe cannot keep claiming the
documented scope. `probe_dns=ok` means that query received a matching transaction
id; it does not validate the full answer or identify its exit. `probe_dns=fail`
means the probe ran and did not get that reply; `probe_dns=skipped` means no verdict
was reached: the interpreter could not run (`probe_dns_reason=interpreter-unavailable`)
or the probe broke before a verdict (`probe_dns_reason=probe-error`). `probe=ok` therefore means
the SOCKS HTTP probe and this limited DNS check passed, not end-to-end LAN or Zoro
DNS egress acceptance. Return codes are 0, 1, 2, 3, or 4 (`reason=no-table` when a
required parent table or chain is absent while requested `on`). The block is printed
by `check` whether or not the probe ran, and by `status` always as `skipped`; its
position within the output is not part of the contract, so parse by key.

The rule-state field `dns` reports
`ok`; `missing` when a required rule is
gone; `misplaced` when a rule that can take DNS comes first -- a port-53 rule in
any spelling, or a rule that sets a mark, which is how the chain ends
(`meta l4proto { tcp, udp } meta mark set 0x1 accept` matches every DNS packet);
`residue` when the switch is asked off but our rules are still installed. Those
three broken states exit 1. `fallback=ok` means the Surflare `:10800` rule
string is present, not that Surflare is passing traffic. `mode=lost` means the
requested state in `/etc/zoro-exit.requested` is `on` but the rule or a parent
table/chain is gone. `check` exits 0 for a healthy on-state or a deliberate off,
1 for a broken on-state, for `mode=lost` with tables intact, or for an off that
left residue, 2 for usage, 3 when nft state is unreadable or the requested state
is unrecognized (`mode=unknown`), or 4 with `reason=no-table` when a required
parent table or chain is missing while requested `on`. A Surflare
table rebuild removes the inserted rule; the watchdog puts it back on its own.
`status` prints `mode`, `nft`, `route`, `xray_listening`, `surflare_10800`,
`order`, and `dns` whenever the mode is not `off`. It exits 1 for a missing
requested data rule, 4 with `reason=no-table` when a required parent is absent,
and 3 for an unreadable snapshot or unknown request (`mode=unknown`).

Two ownership models, decided by who declares the chain.

In the classifier chain `inet sw_lan_tproxy prerouting`, which this CLI manages,
the tag marks its slot: a tagged rule there is replaced by `on` and `ensure` and
removed by `off`, including stale variants that carry an extra selector. Nothing
tagged in that chain is reported as preserved, because the writers do not preserve
it.

In the shared chains (`inet surflare`, `inet killswitch`), declared by the watchdog
template, ownership is decided by the complete body. A tagged rule whose body is
not what this CLI installs is left in place, and `off` prints
`preserved_tagged_rules=<n>` with a warning, so a removal that keeps a foreign
tagged rule is reported rather than passed off as clean. `check` and `status` print
the same count when the required chains are present and readable; both return 4
early with `reason=no-table` if a parent table/chain is missing while requested `on`
(`check` still prints the `probe_dns_*` block and any non-zero `preserved_tagged_rules`
from remaining readable chains, whereas `status` omits `preserved_tagged_rules` on
early return).

An operator-added `counter` or `log` statement is decoration and does not change
ownership. `quota` does not: it changes what the rule matches, so a rule carrying
one is neither accepted as the installed rule nor removed as a foreign one.
Rule ownership, protocol classification, and data-rule detection also normalize
numeric protocol renderings (`meta l4proto 6/17`, `ip protocol 1`,
`ip6 nexthdr 58`, `meta nfproto 2/10`) emitted when `/etc/protocols` is absent or
under `nft -nn`.

The daemon watches the classifier data rule (not the shared-chain DNS pair). While
`/etc/zoro-exit.requested` says `on`, it
pages `surflare: Zoro uplink down` when the Zoro SOCKS uplink stops answering, but
only after matching the complete installed data rule (`iifname br-lan`, IPv4, TCP,
`tproxy ip to :<ZORO_TPROXY_PORT>`, `meta mark set <ZORO_TPROXY_MARK>`,
`ct mark set 0x00000200`) rather than the tag alone, and it tolerates a `counter`
or a `log` in any position. `tests/test_zoro_uplink_alert.sh` reconstructs both strings and
fails unless the daemon's expected rule equals the CLI's own, fragment for
fragment, so a one-sided change cannot pass; it also covers a counter-rendered
rule and a prefixed look-alike that contains the whole rule.

`off` exits 5 with `reason=service-stop-failed` when the service will not stop
(4 stays the contention code), and `on --repair` exits 3 with `health=unknown`
when the request file cannot be read, matching `ensure` instead of guessing
`off`.

### Sessionless mode (`SESSION_MODE=retired`)

Setting `SESSION_MODE=retired` in `/etc/surflare/mode.conf` (default `surflare`)
retires the Surflare session dependency (`surflare` / `surflare-proxy` / `:10800`)
so the watchdog acts purely as the household firewall and Zoro primary manager:
- Startup and the main loop skip `surflare` binary checks, proxy adoption, ISP
  IP fetches, VPN connects/reconnects, storm cooldowns, and release upgrades.
- `_restore_tproxy` and `hotplug-nftables-20-surflare-lan-tproxy` swap the LAN
  `:10800` catch for a fail-closed IPv4 TCP `reject with tcp reset` anchor
  while keeping CN direct, device bypass, and QUIC reject rules intact.
- `_ensure_retired_substrate` maintains `inet surflare` (`output` `type route`
  and `prerouting` `type filter`) with local, loopback, `0xff`, `@lan_ranges`,
  and `@cn_output` exemptions plus a router TCP `0x2` mark catch-all so Zoro's
  DNS and data rules work identically without an active Surflare session.
- `surflare-bootlock` skips arming only when `inet killswitch` contains active
  `reject` rules in both `forward` and `output` chains (an empty table no
  longer disables boot lock), and retains `surflare_boot_lock` past
  `BOOTLOCK_TIMEOUT` when `SESSION_MODE` is `retired` or `unknown` until an
  active killswitch replaces it.
- `stop_service()`, `cleanup()`, `deadman()`, and `--teardown` preserve all
  household nft tables when `SESSION_MODE=retired`; when `SESSION_MODE` is
  `unknown` (unrecognized syntax, unreadable, non-regular, or dangling-symlink
  `mode.conf`), startup fails closed and `--teardown`, `cleanup()`,
  `stop_service()`, `deadman()`, and `hotplug` refuse destructive teardown or
  `:10800` loading (`--teardown-all` remains the explicit override), while
  `--retire-session` performs a one-shot transition from session mode (refusing
  to run while another `surflare-watchdog` instance holds the singleton lock).
  `zoro-exit` `on` and `off` accept the retired IPv4 reject anchor (plus active
  `killswitch` for `off`) without `--force`, and fail closed on unrecognized
  `SESSION_MODE` values.

### Versioned bundle deployment (`scripts/surflare_deploy.sh`)

`scripts/surflare_deploy.sh` deploys a version-locked multi-file bundle resolved
from `scripts/installed-files.list` (the 6-file core release contract bundle by
default, or the full manifest with `--all`), rejecting bare single-file
arguments. Before mutating live files, it validates script syntax, checks
`NODE=`/`TRANSIT=` parity, verifies staged tarball SHA-256 checksums, snapshots
existing targets into `/etc/surflare/rollback-<release>/prev/` with a
standalone `rollback.sh`, and prompts. Each release is unpacked into an immutable
directory `/etc/surflare/releases/<release>/` (with `.bundle-release`), target
paths become relative symlinks through `/etc/surflare/current`, and `/etc/surflare/current`
flips atomically in one `mv -T -f` step so mixed generations are never exposed on
disk across install or rollback; running consumers (`surflare_watchdog.sh`,
`20-surflare-lan-tproxy`, and `/etc/init.d/surflare-watchdog`) resolve
`/proc/$$/fd/*` to stay pinned to their own release root across live
`--no-restart` upgrades (refusing `--no-restart` if an unpinned legacy daemon
is live, and stopping the old daemon cleanly before switching when restarting).
During install it arms an on-box detached deadman timer
(`/run/surflare_deploy.pending`) that runs `rollback.sh --deadman` if SSH drops
before post-restart PID, checksum/mode, and `zoro-exit` checks write
`COMMITTED`. Standalone `rollback.sh` (without `--deadman`) or
`surflare_deploy.sh --rollback` still restores the previous bundle even after
confirmation. During install or post-deploy verification failures, the client
reports exit `1` (`ROLLBACK VERIFIED`) when rollback is confirmed, `2`
(`ROLLBACK FAILED`) when rollback fails, and `3` (`UNKNOWN OUTCOME`) on
mid-flight disconnect or unconfirmed state; under `surflare_deploy.sh --rollback`,
it exits `0` on `ROLLBACK VERIFIED`, `1` when no active rollback snapshot is
found, `2` on `ROLLBACK FAILED`, and `3` on `UNKNOWN OUTCOME`.

`on`, `off` and `ensure` share `/var/lock/zoro-exit.lock`. CLI contention
waits about four seconds, then exits 4 with `health=busy`. The CLI holds that lock
for the whole of each mutation. The watchdog takes it at seven enrolled write
sites through `nft_apply_locked`; the DNS fallback cleanup also takes it around
its listing and deletes. The manifest's `wrapped` flag counts calls to that
wrapper, not the cleanup. Of the 113 enrolled sites, seven are wrapped and the
other 106 break down as 38 table/chain/set writes, 34 rule writes, 15 element
updates, 16 `nft -f` batch loads and 3 wrapper calls. Read-only `list`
calls are enrolled too and fall inside those buckets, so the totals count call
sites, not writes. What the lock protects is the CLI-versus-daemon race, not every
daemon write.

Three ways the cleanup can fail to take the lock are counted as deferred ticks:
the lock file cannot be opened (70), another writer holds it (75), or `flock` is
missing or not executable (126/127). The count lives in
`/run/surflare_dns_cleanup_defer` rather than in a shell variable, because
`connect_vpn` runs in a subshell whose state is discarded. When the count reaches
`_DNS_CLEANUP_MAX_DEFERRALS` (default 3) **and** the first deferral is at least
`_DNS_CLEANUP_MIN_DEFER_SECS` (default 60) old, the next attempt cleans without
the lock and says so in the log; a success clears the file. The age gate is what
stops a burst of unrelated attempts inside one tick from escalating. Codes 126
and 127 are defensive on a normally started daemon -- `flock` is in the
required-command list and a miss exits before the main loop -- so a source-only
run is the one path where they can be reached.

The cleanup must not be called while the caller already holds the lock, because a
second descriptor on the same file reads as contention. No caller does that
today, and the function cannot tell: a caller that holds it sees two deferrals and
then a body run under the held lock. Both are pinned in
`tests/test_nft_locked_callers.sh`, the second by a lock held from another
process.

Five kinds of daemon write are documented as running unlocked: the whole-teardown
paths taken by a normal stop and by explicit teardown; the boot-lock table removal
(`destroy table inet surflare_boot_lock`); element updates such as the
`bypass_src` pre-population; rule-level inserts/deletes such as the DNS fallback
exemption and the `surflare_moat` rules; and table-level work that builds or
removes a table of its own, namely `_setup_kernel_moat` and the
`delete table inet killswitch_swap` in `_update_killswitch_server_ips`. Nothing
else at table or chain level runs unlocked. Element and rule writes written as literal call sites are enrolled, so the drift
check sees them even though they do not hold the lock; those generated inside a
batch file are not. The inventory is a write-site drift detector, not
proof that a given write held the lock. Its wrapper
holds descriptor 8 only in a child, waits at most four seconds for contention,
and bounds the nft process to 15 seconds plus a one-second kill grace. Wrapper
exit 75 means contention; exit 70 means lock setup failed. Normal stop and
explicit teardown remain outside this lock. Fine-grained rule and set updates are not a promise
of global serialization.

`ensure` re-reads `/etc/zoro-exit.requested` under the lock. It reports
`health=ok`, `repaired`, `off`, `cleaned`, `deferred`, `busy`, `unknown` or
`failed`. A repair reason names the first detected repaired dimension: `data`, `route`,
`missing` or `misplaced`. Exit 4 with `health=deferred` distinguishes
`reason=no-table` from `reason=xray`; unreadable nft or route state exits 3
with `reason=nft-or-route`. Failed repair exits 1 and names `rules`, `route`, `anchor`, `data`, `cleanup` or `lock`.
Cleanup requires a successful hierarchy snapshot of the four owned chain
locations plus both policy-route components, with no owned residue remaining. A
successful parent listing distinguishes missing chains from failed reads; a
missing data table does not prevent cleaning DNS rules in the other tables.
`ensure` does not write intent, start a service, or probe the uplink.

The watchdog checks rule shape/order, routes, DNS and the listener. Repairs use
`ensure`, bounded by `ZORO_RESTORE_TIMEOUT` (default 25 seconds) and a one-second
kill grace. Only a dead-listener deferral takes the explicit `on --repair` path,
which may start xray and probe before arming; it rechecks intent under its lock
so a queued manual `off` wins. A normal repair is throttled for 300 seconds;
contention, table-rebuild deferral and timeout drop that throttle. Twenty
consecutive deferrals for the same cause page with that cause, including
missing parent tables reported by the CLI status entry. Off/cleaned
verdicts are not logged as restoration.

A failed Zoro uplink probe sends an asynchronous alert without removing the
manual rule. It records both the HTTP status code and the `curl` exit code
(`HTTP <code> (curl exit <rc>)`) so a non-zero transfer failure cannot hide
behind a stale response code, and Zoro uplink/mode-loss monitoring continues
even while Surflare health is outside `OK` (including during storm cooldowns).
The one-hour suppression window starts only after `_deliver_alert` reports
success, for both `zoro_uplink_down.stamp` and `zoro_mode_lost.stamp`. A failed
delivery retries on the next scheduled check without writing a stamp. Workers
serialize per channel on `ZORO_ALERT_STAMP_DIR` (directory lock for uplink and
`zoro_mode_lost.stamp.lock` for mode-loss) under `flock` and recheck the success
stamp while holding their lock so overlapping workers do not duplicate or starve
cross-channel pages. If locking or state storage is unavailable, the worker logs
a warning and still attempts delivery without claiming suppression.

Alert delivery (`_deliver_alert`) uses two independent out-of-band routes when
the monitored exit is down: the primary LAN alert bridge on W1
(`deploy/x500/alert-bridge.py` on `:8377`, dialed with `--noproxy '*'` and
requiring a non-empty bridge `"status"` JSON payload) which forwards via LAN
bypass and `fw4` masquerade, and a direct CN WAN ServerChan fallback resolved via
`cn_dns_direct` and exempted via `@cn_output`/`@bypass_ipv4`. ServerChan enforces
`SERVERCHAN_DAILY_CAP` under `flock` with rollback on failed sends and rejects
empty bodies, HTML error pages, and non-zero/missing `"code"`/`"errno"` status
even on HTTP 200.

## First-Fault Capture and Latest-State Separation

Synchronous pre-recovery snapshots live under `FIRST_FAULT_DIR`
(default `/var/log/surflare/first-fault`, `0700` directory / `0600` files) and
are recorded before destructive recovery (`_remove_surflare_table`,
`ip rule del`, `connect_vpn`, `firewall reload`, or `zoro-exit ensure`) mutates
live state across failure onsets (`AUTH_EXPIRED`, `LOCAL_FAIL`, `TCP_BLOCK`,
`PROXY_BROKEN`, `CN_EXIT`, `PROBE_TIMEOUT`, `WIFI_CRASH`, `EXIT_COUNTRY_BLOCKED`,
`TPROXY_503_DEGRADED`, `FW4_MASQUERADE_MISSING`, `ZORO_MODE_LOST`, and
`ZORO_UPLINK_DOWN`). Synthetic test injections (`_INJECT_FAULT`) are excluded.

- `first_fault.json` stays pinned to the initial unresolved fault for
  `FIRST_FAULT_RETENTION_S` (default `86400`s) across cascading faults, later
  healthy `/var/log/surflare/diag_state.json` exports, backward clock steps,
  and daemon restarts.
- `current_episode.json` tracks the latest distinct episode onset after prior
  episodes resolve on confirmed recovery, while `incidents/` retains up to
  `FIRST_FAULT_MAX_RECORDS` (default `10`) within-contract snapshots without
  evicting unexpired records.
- `/var/log/surflare/diag_state.json` remains the separate latest-state view
  consumed by advisory diagnosis and monitoring scripts, and
  `/var/log/surflare_events.jsonl` remains unchanged.

The host-only `scripts/check-nft-locked-writes.sh` uses Python and `shfmt`
(`SHFMT` may name an existing binary). It inventories exact shell command sites
in both programs that write nft under the shared lock -- the daemon
(`scripts/nft-write-sites.json`) and the CLI (`scripts/nft-write-sites-zoro-exit.json`)
-- including heredoc bodies and duplicate sites. Changed/new/unaccounted sites fail; missing tools or a parse failure are
errors. Literal `command`, `exec`, `env` and `timeout` prefixes are parsed
without executing them; unsupported options on those known launchers are errors,
not an empty inventory. For example, `env -S` requires separate inspection rather
than guessing the embedded command. Literal quote removal is applied before a
word is recognised, so `\nft`, `n\ft`, `e\nv` and `$'\x6e\x66\x74'` are the same
command the shell runs and are enrolled too. Brace expansion is refused with a
non-zero status instead: one written word can become several executed words, and
guessing them is worse than stopping. A spelling the gate cannot follow is
refused the same way rather than dropped: an indirection whose command argument
names nft (`eval`, `sudo`, `sh -c`, `busybox`, `xargs`) and a command
substitution that names the program are errors. An indirection whose command is
computed at run time (`sh -c "$CMD"`) cannot be enumerated by a source scan and
is not covered; the daemon uses that form for interactive expect sessions, so
rejecting it wholesale would make the check unusable. Enrollment identity hashes the arguments as
written, so respelling an enrolled site is reported as drift; for a pure
respelling the new-site and stale-site lines print identical text, and the source
line is what tells them apart. The gate does not execute shell input or prove
lock ownership, discover arbitrary aliases, or inspect the generated contents of
a batch-file variable.
Runtime caller tests and independent source review cover those limits.

## Formatting gate

`scripts/check-shfmt.sh` runs `shfmt` over every tracked script whose first line
names a shell (including `#!/usr/bin/env bash`) and compares the result with
`scripts/shfmt-baseline.txt`, which records how many lines each pre-existing file
still needs. A new script must be clean, a listed file may not get worse, a listed
file that becomes clean must lose its line, a record whose count is not a number or
which names a file that is gone fails the gate, and a missing formatter or a failed
`git ls-files` fails it too instead of passing nothing. Formats are tab separated
because a path may contain spaces. `--report` prints the current counts without
judging them.

The repository is not shfmt-formatted today: 114 files carry 12 836 changed
lines between them. The gate therefore ratchets — it stops the tree getting worse
and leaves a whole-tree reformat as its own change, since that rewrites every line
of those files and every branch open at the time.


The requested state persists in `/etc`; a reboot does not silently drop Zoro mode. Re-run `on` after reboot to restore the dataplane.
The Zoro rule must carry tproxy port `7895`, `meta mark set 0x00000002`, `ct
mark set 0x00000200`, `iifname "br-lan"`, and `l4proto tcp`; `on` replaces a
rule that does not match.

---

## Key Log Messages

| Message | Meaning |
|---|---|
| `VPN healthy: exit=US` | Periodic heartbeat |
| `EARLY_WARN_TRIGGERED` | Detector fired USR1; immediate health check started |
| `Node rotation: X -> Y (N/M)` | Switching to next candidate |
| `LOG_HEALTH: skipping X via Y (N errors)` | Node skipped due to recent urltest errors |
| `Storm protection triggered` | All candidates exhausted; cooling down |
| `Local VPN state lost` | Proxy process or routing rules missing |
| `G2: 503 storm override` | 503 monitor evidence overrode Probe 7; forcing reconnect |
| `503 storm: N urltest 503` | 503 monitor accumulated N errors; USR1 sent |
| `Proxy path broken` | Probe 7 or G1/G2 detected proxy failure |
| `early_detector_stale` | Detector heartbeat overdue |

---

## Supported Distributions

| Init system | Distros |
|---|---|
| systemd | Fedora, Ubuntu, Debian, Arch, RHEL, openSUSE |
| OpenRC | Alpine, Gentoo |
| procd | OpenWrt, iStoreOS (N100 router) |
| runit | Void Linux |

---

## N100 Router Deployment (iStoreOS / OpenWrt)

When deployed on an iStoreOS/OpenWrt router (procd init), `install.sh`
additionally installs a transparent proxy rule that routes **all LAN
devices** through the VPN without any per-device configuration.

### How it works

```mermaid
flowchart LR
    APP["LAN Device<br/>:443 TCP"] --> CHK1{"private IP?"}

    CHK1 -->|Yes| RET1["skip proxy"]
    CHK1 -->|No| CHK2{"bypass_devices?"}

    CHK2 -->|Yes| RET2["own VPN"]
    CHK2 -->|No| CHK3{"cn_direct?"}

    CHK3 -->|Yes| RET3["ISP direct"]
    CHK3 -->|No| CHK4{"DTLS 0xfefd?"}

    CHK4 -->|Yes| RET4["AnyConnect"]
    CHK4 -->|No| CHK5{"UDP/443?"}

    CHK5 -->|"QUIC"| REJECT["REJECT ICMP"]
    CHK5 -->|"TCP"| TPROXY["tproxy :10800<br/>mark 0x1"]

    TPROXY --> SINGBOX["sing-box urltest"]
    SINGBOX --> RELAY["Relay (Transit)"]
    RELAY --> EXIT["Exit (US/CA)"]
    EXIT --> DEST["Destination"]
```

All TCP traffic from `br-lan` that is NOT destined for private addresses
(`10/8`, `172.16/12`, `192.168/16`) is intercepted and transparently
proxied through `surflare-proxy` on port 10800. surflare-proxy applies
CN bypass and node routing before forwarding.

### Extra dependency

```bash
opkg install kmod-nft-tproxy
```

Required for the `tproxy` nft action on OpenWrt kernel modules.
Not needed on standard Linux (compiled in by default).

### What install.sh does on procd

In addition to the standard binary/service installation, `install.sh`
copies `surflare-lan-tproxy.nft` to `/etc/surflare-lan-tproxy.nft`.
The watchdog loads this file via `_restore_tproxy()` after every VPN
connect, so the rule is automatically re-applied on reconnect or restart.

### LAN bypass mechanisms

Devices that run their own VPN (e.g. Cisco AnyConnect) must bypass tproxy
entirely. The tproxy intercepts TCP 443 and routes it through surflare-proxy,
which breaks the VPN's TLS control channel even though the DTLS data channel
(UDP 443) is independently bypassed by the `0xfefd` detection rule.

**Configuration** (`/etc/surflare/bypass-macs.conf`):

```
# One MAC per line. IPs auto-resolved from /tmp/dhcp.leases.
00:11:22:33:44:55   # admin-PC Windows (.11)
00:66:77:88:99:aa   # Mac (.147) -- Cisco AnyConnect
```

**Traffic path for bypassed devices**:

```
LAN device -> br-lan
  -> sw_lan_tproxy prerouting: ip saddr @bypass_devices return (skip tproxy)
  -> killswitch forward: ip saddr @bypass_src accept
  -> fw4 forward: forward_lan -> accept_to_wan
  -> NAT masquerade -> pppoe-wan -> WAN (direct, no VPN)
```

**fw4 masquerade dependency**: CN-direct traffic (bypassed by `sw_lan_tproxy`
`return` rules) depends on fw4's `srcnat_wan` masquerade to NAT the source IP.
Without it, replies from the CN destination route to the private LAN IP and
never arrive. The watchdog monitors this every 300s via `_check_fw4_health`
and auto-recovers using `firewall reload` (not `restart` -- `fw4 restart`
flushes the entire nftables ruleset, deleting the surflare and
`sw_lan_tproxy` tables).

**What bypass covers**: all protocols (TCP, UDP, ICMP), all destinations.
Bypassed devices are synced to killswitch `bypass_src` (forward accept) and
`dns_enforce vpn_bypass` (DNS exemption). No log pollution: `ks-fwd-mon`
is short-circuited by `bypass_src accept` before the log rule.

The watchdog checks the configured IPv4 addresses and current leases each
maintenance cycle, even if the bypass sets are already nonempty. It sends
only changed sets in one transaction. An unavailable or recently rewritten
lease file defers the update until a later cycle. To remove entries from
the MAC list, edit the list; deleting the file is not a request to clear
existing exemptions.

**DTLS-only bypass** (UDP 443 detection, no config needed):

```
iifname "br-lan" udp dport 443 @th,72,16 0xfefd return
```

Every DTLS 1.2 record carries `0xFEFD` at byte 1-2 (protocol version),
so this matches ALL DTLS packets, not just the initial handshake. QUIC
versions never have `0xFEFD` at this offset, so QUIC rejection is unaffected.
This handles the DTLS data channel but NOT the TCP control channel -- devices
that use both (like AnyConnect) need `bypass-macs.conf` entries.

### Known iStoreOS / busybox constraints

| Constraint | Reason |
|---|---|
| `table ip` not `table inet` | `inet` + `ip saddr` in tproxy causes "conflicting protocols" error |
| `tproxy ip to 127.0.0.1:10800` | Bare `tproxy to :10800` silently fails for LAN forwarded packets |
| `pgrep surflare-proxy` (no `-x`) | busybox `pgrep -x` always returns 1 (known busybox bug) |
| `pgrep -f "/usr/bin/surflare"` in `wait_for_exit` | Plain `pgrep surflare` also matches watchdog bash (comm=`surflare_watchd`) |
| `tr '\n' ','` not `paste -sd, -` | `paste` not installed on iStoreOS |
| NTP skuid detected at runtime | iStoreOS uses user `ntp`; Fedora/RHEL use `chrony` |

---

## Service Management (systemd)

### Stop and disable all services

```bash
for svc in surflare-watchdog.service surflare-early-detector.service \
            surflare-route-updater.timer surflare-update.timer; do
  sudo systemctl stop    "$svc"
  sudo systemctl disable "$svc"
done
# Clean up any remaining processes and nft tables
sudo killall surflare surflare-proxy 2>/dev/null || true
sudo nft delete table inet surflare      2>/dev/null || true
sudo nft delete table inet surflare_moat 2>/dev/null || true
sudo nft delete table inet killswitch    2>/dev/null || true
```

### Re-enable and start

```bash
sudo systemctl enable --now surflare-watchdog.service
sudo systemctl enable --now surflare-early-detector.service
sudo systemctl enable --now surflare-route-updater.timer
sudo systemctl enable --now surflare-update.timer
```

### Check status

```bash
systemctl list-units | grep surflare          # active units
systemctl list-unit-files | grep surflare     # enabled/disabled state
sudo nft list tables | grep surflare          # nft tables (should exist when VPN connected)
pgrep -af surflare                            # running processes
```
