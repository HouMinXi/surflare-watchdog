#!/usr/bin/env python3
"""Isolated bwrap multi-namespace SmartDNS recovery lab and bug-injection suite."""

import argparse
import json
import os
import re
import shutil
import signal
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any

ROOT = Path(__file__).resolve().parent.parent
PROCD_SMARTDNS = ROOT / "router" / "services" / "procd" / "smartdns"
PROBE_SCRIPT = ROOT / "scripts" / "easylan_client_probe.py"
WATCHDOG_PATH = ROOT / "surflare_watchdog.sh"

ROUTER_LAN_V4 = "10.77.0.1"
ROUTER_LAN_ULA = "fd77::1"
ROUTER_LAN_GUA = "2001:db8:77::1"
ORD_V4 = "10.77.0.40"
ORD_ULA = "fd77::40"
ORD_GUA = "2001:db8:77::40"
BYP_V4 = "10.77.0.31"
BYP_ULA = "fd77::31"
BYP_GUA = "2001:db8:77::31"

WAN_ROUTER_V4 = "10.78.0.2"
WAN_PEER_V4 = "10.78.0.1"
WAN_ROUTER_V6 = "fd78::2"
WAN_PEER_V6 = "fd78::1"
WAN_RECV_GW_V4 = "10.78.10.1"
WAN_RECV_V4 = "10.78.10.2"
WAN_RECV_GW_V6 = "fd78:10::1"
WAN_RECV_V6 = "fd78:10::2"

ZLINK_ROUTER_V4 = "10.79.0.2"
ZLINK_PEER_V4 = "10.79.0.1"
ZLINK_ROUTER_V6 = "fd79::2"
ZLINK_PEER_V6 = "fd79::1"
ZORO_EXIT_V4 = "198.18.0.1"
ZORO_RECV_V4 = "198.18.0.2"
ZORO_EXIT_V6 = "2001:db8:198::1"
ZORO_RECV_V6 = "2001:db8:198::2"

TARGET_DNS_V4 = "203.0.113.53"
TARGET_DNS_V6 = "2001:db8:203::53"
TARGET_EXT_V4 = "203.0.113.30"
TARGET_EXT_V6 = "2001:db8:203::30"


SMARTDNS_C_SOURCE = r"""
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <netinet/in.h>
#include <poll.h>
#include <signal.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <sys/types.h>
#include <unistd.h>

static volatile sig_atomic_t g_stop = 0;

static void on_sig(int sig) {
    (void)sig;
    g_stop = 1;
}

typedef struct {
    int port;
    int has_bind;
    char upstream_ip[128];
    int upstream_port;
    char cache_file[512];
} smartdns_cfg_t;

static int is_allowed_directive(const char *tok) {
    static const char *const allowed[] = {
        "bind", "bind-tcp", "bind-tls", "bind-https", "bind-cert-file",
        "bind-cert-key-file", "server", "server-tcp", "server-tls",
        "server-https", "server-name", "conf-file", "cache-size",
        "cache-persist", "cache-file", "prefetch-domain", "serve-expired",
        "domain-rules", "domain-set", "address", "nameserver",
        "dualstack-ip-selection", "speed-check-mode", "force-AAAA-SOA",
        "force-qtype-SOA", "rr-ttl", "rr-ttl-min", "rr-ttl-max",
        "rr-ttl-reply-max", "max-reply-ip-num", "resolv-hostname",
        "resolv-file", "response-mode", "audit-enable", "log-level",
        "log-file", "log-size", "log-num", "ipset-no-speed",
        "nftset-no-speed", "proxy-server", "dns64", "dnsmasq-lease-file",
        "redirect", "tcp-idle-time", "edns-client-subnet", "ca-file",
        "ca-path", "user", NULL
    };
    for (int i = 0; allowed[i] != NULL; i++) {
        if (strcmp(tok, allowed[i]) == 0) {
            return 1;
        }
    }
    return 0;
}

static char *trim_ws(char *s) {
    while (*s == ' ' || *s == '\t' || *s == '\r' || *s == '\n') {
        s++;
    }
    size_t n = strlen(s);
    while (n > 0 && (s[n - 1] == ' ' || s[n - 1] == '\t' || s[n - 1] == '\r' || s[n - 1] == '\n')) {
        s[--n] = '\0';
    }
    return s;
}

static void parse_host_port(const char *arg, char *ip_out, size_t ip_sz, int *port_out) {
    if (!arg || !*arg) return;
    if (arg[0] == '[') {
        const char *rb = strchr(arg, ']');
        if (!rb) return;
        size_t len = (size_t)(rb - (arg + 1));
        if (len >= ip_sz) len = ip_sz - 1;
        memcpy(ip_out, arg + 1, len);
        ip_out[len] = '\0';
        if (rb[1] == ':') {
            int p = atoi(rb + 2);
            if (p > 0 && p <= 65535) *port_out = p;
        }
        return;
    }
    const char *colon = strchr(arg, ':');
    const char *last_colon = strrchr(arg, ':');
    if (colon && colon == last_colon) {
        size_t len = (size_t)(colon - arg);
        if (len >= ip_sz) len = ip_sz - 1;
        memcpy(ip_out, arg, len);
        ip_out[len] = '\0';
        int p = atoi(colon + 1);
        if (p > 0 && p <= 65535) *port_out = p;
    } else {
        snprintf(ip_out, ip_sz, "%s", arg);
    }
}

static void unquote_inplace(char *s) {
    size_t n = strlen(s);
    if (n >= 2 && ((s[0] == '\'' && s[n - 1] == '\'') || (s[0] == '"' && s[n - 1] == '"'))) {
        memmove(s, s + 1, n - 2);
        s[n - 2] = '\0';
    }
}

static int parse_conf_file(const char *path, smartdns_cfg_t *cfg, int depth) {
    if (depth > 4) return -1;
    FILE *fp = fopen(path, "r");
    if (!fp) return -1;
    char line[2048];
    while (fgets(line, sizeof(line), fp) != NULL) {
        char *s = trim_ws(line);
        if (*s == '\0' || *s == '#') continue;
        char *sp = s;
        while (*sp && *sp != ' ' && *sp != '\t') sp++;
        char *rest = (*sp) ? trim_ws(sp + 1) : sp;
        *sp = '\0';
        if (!is_allowed_directive(s)) {
            fprintf(stderr, "invalid directive: %s\n", s);
            fclose(fp);
            return -1;
        }
        if (strcmp(s, "bind") == 0 || strcmp(s, "bind-tcp") == 0) {
            cfg->has_bind = 1;
            const char *c = strrchr(rest, ':');
            if (c) {
                int p = atoi(c + 1);
                if (p > 0 && p <= 65535) cfg->port = p;
            }
        } else if (strcmp(s, "server") == 0 || strcmp(s, "server-tcp") == 0) {
            char first[256] = {0};
            sscanf(rest, "%255s", first);
            parse_host_port(first, cfg->upstream_ip, sizeof(cfg->upstream_ip), &cfg->upstream_port);
        } else if (strcmp(s, "cache-file") == 0) {
            if (sscanf(rest, "%511s", cfg->cache_file) == 1) {
                unquote_inplace(cfg->cache_file);
            }
        } else if (strcmp(s, "conf-file") == 0) {
            char sub[512] = {0};
            if (sscanf(rest, "%511s", sub) == 1) {
                unquote_inplace(sub);
                if (parse_conf_file(sub, cfg, depth + 1) != 0) {
                    fclose(fp);
                    return -1;
                }
            }
        }
    }
    fclose(fp);
    return 0;
}

static int sentinel_matches_self(const char *path) {
    FILE *fp = fopen(path, "r");
    if (!fp) return 0;
    char buf[128] = {0};
    size_t n = fread(buf, 1, sizeof(buf) - 1, fp);
    fclose(fp);
    if (n == 0) return 0;
    char *s = trim_ws(buf);
    if (strcmp(s, "ALL") == 0) return 1;
    long v = strtol(s, NULL, 10);
    return v > 0 && v == (long)getpid();
}

static int make_servfail_reply(const uint8_t *req, ssize_t req_len, uint8_t *out, size_t out_cap) {
    if (req_len < 12 || (size_t)req_len > out_cap) return -1;
    memcpy(out, req, (size_t)req_len);
    out[2] = (uint8_t)(0x80 | (req[2] & 0x01));
    out[3] = 0x82; /* RA + RCODE=2 (SERVFAIL) */
    out[6] = 0; out[7] = 0;
    out[8] = 0; out[9] = 0;
    out[10] = 0; out[11] = 0;
    return (int)req_len;
}

static void touch_cache_files(const smartdns_cfg_t *cfg) {
    if (cfg->cache_file[0]) {
        FILE *f = fopen(cfg->cache_file, "w");
        if (f) { fprintf(f, "cached=%ld\n", (long)getpid()); fclose(f); }
    }
    FILE *f2 = fopen("/tmp/cache/smartdns/smartdns.cache", "w");
    if (f2) { fprintf(f2, "cached=%ld\n", (long)getpid()); fclose(f2); }
}

static int forward_udp(const char *ip, int port, const uint8_t *req, ssize_t req_len, uint8_t *resp, size_t resp_cap) {
    struct sockaddr_storage ss;
    socklen_t sslen = 0;
    memset(&ss, 0, sizeof(ss));
    if (strchr(ip, ':')) {
        struct sockaddr_in6 *s6 = (struct sockaddr_in6 *)&ss;
        s6->sin6_family = AF_INET6;
        s6->sin6_port = htons((uint16_t)port);
        if (inet_pton(AF_INET6, ip, &s6->sin6_addr) != 1) return -1;
        sslen = sizeof(*s6);
    } else {
        struct sockaddr_in *s4 = (struct sockaddr_in *)&ss;
        s4->sin_family = AF_INET;
        s4->sin_port = htons((uint16_t)port);
        if (inet_pton(AF_INET, ip, &s4->sin_addr) != 1) return -1;
        sslen = sizeof(*s4);
    }
    int fd = socket(ss.ss_family, SOCK_DGRAM, 0);
    if (fd < 0) return -1;
    struct timeval tv = {1, 500000};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    ssize_t sent = sendto(fd, req, (size_t)req_len, 0, (struct sockaddr *)&ss, sslen);
    if (sent != req_len) { close(fd); return -1; }
    ssize_t got = recvfrom(fd, resp, resp_cap, 0, NULL, NULL);
    close(fd);
    return (int)got;
}

static int read_exact(int fd, uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t n = recv(fd, buf + off, len - off, 0);
        if (n <= 0) return -1;
        off += (size_t)n;
    }
    return 0;
}

static int forward_tcp(const char *ip, int port, const uint8_t *req, size_t req_len, uint8_t *resp, size_t resp_cap) {
    struct sockaddr_storage ss;
    socklen_t sslen = 0;
    memset(&ss, 0, sizeof(ss));
    if (strchr(ip, ':')) {
        struct sockaddr_in6 *s6 = (struct sockaddr_in6 *)&ss;
        s6->sin6_family = AF_INET6;
        s6->sin6_port = htons((uint16_t)port);
        if (inet_pton(AF_INET6, ip, &s6->sin6_addr) != 1) return -1;
        sslen = sizeof(*s6);
    } else {
        struct sockaddr_in *s4 = (struct sockaddr_in *)&ss;
        s4->sin_family = AF_INET;
        s4->sin_port = htons((uint16_t)port);
        if (inet_pton(AF_INET, ip, &s4->sin_addr) != 1) return -1;
        sslen = sizeof(*s4);
    }
    int fd = socket(ss.ss_family, SOCK_STREAM, 0);
    if (fd < 0) return -1;
    struct timeval tv = {1, 500000};
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
    setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, sizeof(tv));
    if (connect(fd, (struct sockaddr *)&ss, sslen) != 0) { close(fd); return -1; }
    uint8_t lp[2] = {(uint8_t)(req_len >> 8), (uint8_t)(req_len & 0xff)};
    if (send(fd, lp, 2, 0) != 2 || send(fd, req, req_len, 0) != (ssize_t)req_len) { close(fd); return -1; }
    uint8_t rlp[2];
    if (read_exact(fd, rlp, 2) != 0) { close(fd); return -1; }
    size_t rlen = ((size_t)rlp[0] << 8) | rlp[1];
    if (rlen == 0 || rlen > resp_cap || read_exact(fd, resp, rlen) != 0) { close(fd); return -1; }
    close(fd);
    return (int)rlen;
}

int main(int argc, char **argv) {
    int via_loader = 0;
    int argi = 1;
    const char *base = strrchr(argv[0], '/');
    base = base ? base + 1 : argv[0];
    if (strncmp(base, "ld-", 3) == 0) {
        via_loader = 1;
        while (argi < argc && argv[argi][0] == '-') {
            if (strcmp(argv[argi], "--library-path") == 0 ||
                strcmp(argv[argi], "--argv0") == 0 ||
                strcmp(argv[argi], "--preload") == 0) {
                argi += 2;
            } else {
                argi += 1;
            }
        }
        if (argi < argc) {
            argi += 1; /* skip target binary path passed to loader */
        }
    }

    if (!via_loader && access("/run/smartdns_require_loader", F_OK) == 0) {
        fprintf(stderr, "missing dynamic loader ld-linux.so\n");
        return 127;
    }

    const char *conf_path = "/var/etc/smartdns/smartdns.conf";
    for (int i = argi; i < argc; i++) {
        if (strcmp(argv[i], "-c") == 0 && i + 1 < argc) {
            conf_path = argv[++i];
        }
    }

    smartdns_cfg_t cfg;
    memset(&cfg, 0, sizeof(cfg));
    cfg.port = 6053;
    snprintf(cfg.upstream_ip, sizeof(cfg.upstream_ip), "203.0.113.53");
    cfg.upstream_port = 53;

    if (parse_conf_file(conf_path, &cfg, 0) != 0 || !cfg.has_bind) {
        fprintf(stderr, "smartdns configuration parse failed\n");
        return 1;
    }

    signal(SIGTERM, on_sig);
    signal(SIGINT, on_sig);

    int v6only = 0;
    int reuse = 1;
    int ufd = socket(AF_INET6, SOCK_DGRAM, 0);
    int tfd = socket(AF_INET6, SOCK_STREAM, 0);
    if (ufd < 0 || tfd < 0) return 1;
    setsockopt(ufd, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, sizeof(v6only));
    setsockopt(tfd, IPPROTO_IPV6, IPV6_V6ONLY, &v6only, sizeof(v6only));
    setsockopt(ufd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));
    setsockopt(tfd, SOL_SOCKET, SO_REUSEADDR, &reuse, sizeof(reuse));

    struct sockaddr_in6 addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin6_family = AF_INET6;
    addr.sin6_port = htons((uint16_t)cfg.port);
    addr.sin6_addr = in6addr_any;

    if (bind(ufd, (struct sockaddr *)&addr, sizeof(addr)) != 0 ||
        bind(tfd, (struct sockaddr *)&addr, sizeof(addr)) != 0 ||
        listen(tfd, 32) != 0) {
        perror("bind/listen");
        close(ufd);
        close(tfd);
        return 1;
    }

    int hang_ignored = 0;
    while (!g_stop) {
        if (sentinel_matches_self("/run/smartdns_hang_pid")) {
            if (!hang_ignored) {
                signal(SIGTERM, SIG_IGN);
                hang_ignored = 1;
            }
            usleep(50000);
            continue;
        }
        struct pollfd pfds[2] = {{ufd, POLLIN, 0}, {tfd, POLLIN, 0}};
        int prc = poll(pfds, 2, 50);
        if (prc <= 0) continue;

        if (pfds[0].revents & POLLIN) {
            uint8_t req[4096], resp[4096];
            struct sockaddr_storage src;
            socklen_t slen = sizeof(src);
            ssize_t rlen = recvfrom(ufd, req, sizeof(req), 0, (struct sockaddr *)&src, &slen);
            if (rlen >= 12) {
                int wlen = -1;
                if (sentinel_matches_self("/run/smartdns_servfail_pid")) {
                    wlen = make_servfail_reply(req, rlen, resp, sizeof(resp));
                } else {
                    wlen = forward_udp(cfg.upstream_ip, cfg.upstream_port, req, rlen, resp, sizeof(resp));
                    if (wlen <= 0) wlen = make_servfail_reply(req, rlen, resp, sizeof(resp));
                    else touch_cache_files(&cfg);
                }
                if (wlen > 0) sendto(ufd, resp, (size_t)wlen, 0, (struct sockaddr *)&src, slen);
            }
        }
        if (pfds[1].revents & POLLIN) {
            int cfd = accept(tfd, NULL, NULL);
            if (cfd >= 0) {
                struct timeval tv = {1, 500000};
                setsockopt(cfd, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
                uint8_t lp[2], req[4096], resp[4096];
                if (read_exact(cfd, lp, 2) == 0) {
                    size_t rlen = ((size_t)lp[0] << 8) | lp[1];
                    if (rlen >= 12 && rlen <= sizeof(req) && read_exact(cfd, req, rlen) == 0) {
                        int wlen = -1;
                        if (sentinel_matches_self("/run/smartdns_servfail_pid")) {
                            wlen = make_servfail_reply(req, (ssize_t)rlen, resp, sizeof(resp));
                        } else {
                            wlen = forward_tcp(cfg.upstream_ip, cfg.upstream_port, req, rlen, resp, sizeof(resp));
                            if (wlen <= 0) wlen = make_servfail_reply(req, (ssize_t)rlen, resp, sizeof(resp));
                            else touch_cache_files(&cfg);
                        }
                        if (wlen > 0) {
                            uint8_t rlp[2] = {(uint8_t)(wlen >> 8), (uint8_t)(wlen & 0xff)};
                            if (send(cfd, rlp, 2, 0) == 2) {
                                (void)send(cfd, resp, (size_t)wlen, 0);
                            }
                        }
                    }
                }
                close(cfd);
            }
        }
    }

    close(ufd);
    close(tfd);
    return 0;
}
"""


UCI_CLI_PY = r'''#!/usr/bin/env python3
import os
import re
import sys
from pathlib import Path

CFG_ROOT = Path(os.environ.get("UCI_CONFIG_DIR", "/etc/config"))

def parse_uci_file(path: Path):
    sections = []
    cur = None
    anon_counts = {}
    if not path.is_file():
        return sections
    for raw in path.read_text(encoding="utf-8", errors="replace").splitlines():
        s = raw.strip()
        if not s or s.startswith("#"):
            continue
        m_sec = re.match(r"^config\s+(\S+)(?:\s+['\"]?([^'\"]+)['\"]?)?\s*$", s)
        if m_sec:
            stype = m_sec.group(1)
            sname = m_sec.group(2)
            idx = anon_counts.get(stype, 0)
            anon_counts[stype] = idx + 1
            ident = sname if sname else f"cfg_{stype}_{idx}"
            cur = {"type": stype, "name": sname, "id": ident, "opts": {}, "lists": {}, "order": []}
            sections.append(cur)
            continue
        if cur is None:
            continue
        m_opt = re.match(r"^(option|list)\s+(\S+)\s+(.+)$", s)
        if m_opt:
            kind, key, val = m_opt.group(1), m_opt.group(2), m_opt.group(3).strip()
            if (len(val) >= 2 and ((val[0] == "'" and val[-1] == "'") or (val[0] == '"' and val[-1] == '"'))):
                val = val[1:-1]
            if kind == "option":
                if key not in cur["opts"] and key not in cur["lists"]:
                    cur["order"].append(("option", key))
                cur["opts"][key] = val
            else:
                if key not in cur["lists"]:
                    cur["lists"][key] = []
                    cur["order"].append(("list", key))
                cur["lists"][key].append(val)
    return sections

def write_uci_file(path: Path, sections):
    lines = []
    for sec in sections:
        if sec["name"]:
            lines.append(f"config {sec['type']} '{sec['name']}'")
        else:
            lines.append(f"config {sec['type']}")
        seen = set()
        for kind, key in sec["order"]:
            if (kind, key) in seen:
                continue
            seen.add((kind, key))
            if kind == "option" and key in sec["opts"]:
                lines.append(f"\toption {key} '{sec['opts'][key]}'")
            elif kind == "list" and key in sec["lists"]:
                for v in sec["lists"][key]:
                    lines.append(f"\tlist {key} '{v}'")
        for key, val in sec["opts"].items():
            if ("option", key) not in seen:
                lines.append(f"\toption {key} '{val}'")
        for key, vals in sec["lists"].items():
            if ("list", key) not in seen:
                for v in vals:
                    lines.append(f"\tlist {key} '{v}'")
        lines.append("")
    path.parent.mkdir(parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.tmp.{os.getpid()}")
    tmp.write_text("\n".join(lines), encoding="utf-8")
    os.replace(tmp, path)

def resolve_sec(sections, token):
    m = re.match(r"^@([A-Za-z0-9_-]+)\[(\d+)\]$", token)
    if m:
        stype, idx = m.group(1), int(m.group(2))
        matches = [s for s in sections if s["type"] == stype]
        return matches[idx] if 0 <= idx < len(matches) else None
    for s in sections:
        if s["name"] == token or s["id"] == token:
            return s
    return None

def sh_quote(s):
    return "'" + s.replace("'", "'\"'\"'") + "'"

def main():
    args = sys.argv[1:]
    quiet = False
    while args and args[0].startswith("-"):
        if args[0] == "-q":
            quiet = True
            args = args[1:]
        else:
            args = args[1:]
    if not args:
        return 1
    cmd = args[0]
    if cmd == "_shell_load":
        pkg = args[1]
        secs = parse_uci_file(CFG_ROOT / pkg)
        out = [f"CONFIG_SECTIONS={sh_quote(' '.join(s['id'] for s in secs))}"]
        for s in secs:
            sid = re.sub(r"[^A-Za-z0-9_]", "_", s["id"])
            out.append(f"CONFIG_{sid}_TYPE={sh_quote(s['type'])}")
            for k, v in s["opts"].items():
                sk = re.sub(r"[^A-Za-z0-9_]", "_", k)
                out.append(f"CONFIG_{sid}_{sk}={sh_quote(v)}")
            for k, vals in s["lists"].items():
                sk = re.sub(r"[^A-Za-z0-9_]", "_", k)
                out.append(f"CONFIG_{sid}_{sk}_LENGTH={len(vals)}")
                for i, v in enumerate(vals, 1):
                    out.append(f"CONFIG_{sid}_{sk}_ITEM{i}={sh_quote(v)}")
        sys.stdout.write("\n".join(out) + "\n")
        return 0
    if cmd == "commit":
        pkg = args[1]
        staged = CFG_ROOT / f".stage.{pkg}.json"
        if staged.is_file():
            import json
            write_uci_file(CFG_ROOT / pkg, json.loads(staged.read_text()))
            staged.unlink()
        return 0
    spec = args[1] if len(args) > 1 else ""
    parts = spec.split(".", 2)
    pkg = parts[0]
    import json
    staged = CFG_ROOT / f".stage.{pkg}.json"
    secs = json.loads(staged.read_text()) if staged.is_file() else parse_uci_file(CFG_ROOT / pkg)
    if cmd == "add":
        stype = args[2]
        idx = sum(1 for s in secs if s["type"] == stype)
        ident = f"cfg_{stype}_{idx}"
        secs.append({"type": stype, "name": None, "id": ident, "opts": {}, "lists": {}, "order": []})
        staged.write_text(json.dumps(secs))
        print(ident)
        return 0
    if len(parts) < 2:
        return 1
    sec = resolve_sec(secs, parts[1])
    if cmd == "get":
        if sec is None:
            return 1
        if len(parts) == 2:
            print(sec["type"])
            return 0
        key = parts[2]
        if key in sec["opts"]:
            print(sec["opts"][key])
            return 0
        if key in sec["lists"]:
            print(" ".join(sec["lists"][key]))
            return 0
        return 1
    if sec is None:
        return 0 if quiet else 1
    if len(parts) < 3:
        if cmd == "delete":
            secs.remove(sec)
            staged.write_text(json.dumps(secs))
        return 0
    key_val = parts[2]
    if cmd in ("set", "add_list", "del_list"):
        k, v = key_val.split("=", 1) if "=" in key_val else (key_val, args[2])
        if cmd == "set":
            if ("option", k) not in sec["order"]:
                sec["order"].append(("option", k))
            sec["opts"][k] = v
        elif cmd == "add_list":
            if k not in sec["lists"]:
                sec["lists"][k] = []
                sec["order"].append(("list", k))
            if v not in sec["lists"][k]:
                sec["lists"][k].append(v)
        elif cmd == "del_list":
            if k in sec["lists"]:
                sec["lists"][k] = [x for x in sec["lists"][k] if x != v]
        staged.write_text(json.dumps(secs))
        return 0
    if cmd == "delete":
        sec["opts"].pop(key_val, None)
        sec["lists"].pop(key_val, None)
        staged.write_text(json.dumps(secs))
        return 0
    return 1

if __name__ == "__main__":
    sys.exit(main())
'''


LIB_FUNCTIONS_SH = r'''# Minimal OpenWrt /lib/functions.sh shim for procd scripts
config_load() {
	eval "$(/bin/uci _shell_load "$1")"
}
_uci_norm() {
	printf '%s' "$1" | tr -c 'A-Za-z0-9_' '_'
}
config_get() {
	local __cg_var="$1" __cg_sec="$2" __cg_opt="$3" __cg_def="${4:-}" __cg_val=""
	local __cg_s __cg_o
	__cg_s=$(_uci_norm "$__cg_sec")
	__cg_o=$(_uci_norm "$__cg_opt")
	eval "__cg_val=\${CONFIG_${__cg_s}_${__cg_o}:-}"
	[ -n "$__cg_val" ] || __cg_val="$__cg_def"
	eval "$__cg_var=\"\$__cg_val\""
}
config_get_bool() {
	local __cgb_var="$1" __cgb_sec="$2" __cgb_opt="$3" __cgb_def="${4:-0}" __cgb_val=""
	config_get __cgb_val "$__cgb_sec" "$__cgb_opt" "$__cgb_def"
	case "$__cgb_val" in
	1 | on | true | yes | enabled) __cgb_val=1 ;;
	0 | off | false | no | disabled) __cgb_val=0 ;;
	*) __cgb_val="$__cgb_def" ;;
	esac
	eval "$__cgb_var=\"\$__cgb_val\""
}
config_foreach() {
	local __cf_fn="$1" __cf_type="$2" __cf_sec __cf_s __cf_t
	for __cf_sec in ${CONFIG_SECTIONS:-}; do
		__cf_s=$(_uci_norm "$__cf_sec")
		eval "__cf_t=\${CONFIG_${__cf_s}_TYPE:-}"
		if [ "$__cf_t" = "$__cf_type" ]; then
			"$__cf_fn" "$__cf_sec"
		fi
	done
	return 0
}
config_list_foreach() {
	local __clf_sec="$1" __clf_opt="$2" __clf_fn="$3" __clf_s __clf_o __clf_len __clf_i __clf_val
	__clf_s=$(_uci_norm "$__clf_sec")
	__clf_o=$(_uci_norm "$__clf_opt")
	eval "__clf_len=\${CONFIG_${__clf_s}_${__clf_o}_LENGTH:-0}"
	__clf_i=1
	while [ "$__clf_i" -le "${__clf_len:-0}" ]; do
		eval "__clf_val=\${CONFIG_${__clf_s}_${__clf_o}_ITEM${__clf_i}:-}"
		"$__clf_fn" "$__clf_val"
		__clf_i=$((__clf_i + 1))
	done
	return 0
}
append() {
	local __ap_var="$1" __ap_val="$2" __ap_sep="${3:- }" __ap_cur=""
	eval "__ap_cur=\${$__ap_var:-}"
	if [ -n "$__ap_cur" ]; then
		eval "$__ap_var=\"\${__ap_cur}\${__ap_sep}\${__ap_val}\""
	else
		eval "$__ap_var=\"\${__ap_val}\""
	fi
}
config_cb() { :; }
option_cb() { :; }
list_cb() { :; }
'''


RC_COMMON_SH = r'''#!/bin/sh
# Minimal OpenWrt /etc/rc.common + procd runtime shim
_SVC_SCRIPT="$1"
shift
_ACTION="${1:-}"
[ "$#" -gt 0 ] && shift

. /lib/functions.sh

_PROCD_INST=""
_PROCD_CMD=""

service_running() {
	local _pidf="/var/run/procd-$(basename "$_SVC_SCRIPT").pid"
	[ -f "$_pidf" ] || return 1
	local _pid
	_pid=$(cat "$_pidf" 2>/dev/null || true)
	[ -n "$_pid" ] || return 1
	[ -d "/proc/$_pid" ] || return 1
	! grep -q '^State:[[:space:]]*Z' "/proc/$_pid/status" 2>/dev/null
}

procd_open_instance() {
	_PROCD_INST="${1:-default}"
	_PROCD_CMD=""
}

procd_set_param() {
	local _p="$1"
	shift
	if [ "$_p" = "command" ]; then
		_PROCD_CMD=""
		local _a
		for _a in "$@"; do
			_PROCD_CMD="${_PROCD_CMD:+$_PROCD_CMD }$(printf '%s' "$_a")"
		done
	fi
}

procd_append_param() {
	local _p="$1"
	shift
	if [ "$_p" = "command" ]; then
		local _a
		for _a in "$@"; do
			_PROCD_CMD="${_PROCD_CMD:+$_PROCD_CMD }$(printf '%s' "$_a")"
		done
	fi
}

procd_add_reload_trigger() { :; }

procd_close_instance() {
	local _pidf="/var/run/procd-$(basename "$_SVC_SCRIPT").pid"
	if [ -n "$_PROCD_CMD" ]; then
		setsid sh -c "exec $_PROCD_CMD" </dev/null >>/run/smartdns-service.log 2>&1 &
		echo "$!" >"$_pidf"
	fi
}

start_service() { :; }
stop_service() { :; }
reload_service() {
	stop
	start
}

_procd_stop_pids() {
	local _pidf="/var/run/procd-$(basename "$_SVC_SCRIPT").pid"
	local _pids="" _p
	if [ -f "$_pidf" ]; then
		_pids=$(cat "$_pidf" 2>/dev/null || true)
	fi
	if [ -z "$_pids" ]; then
		for _p in /proc/[0-9]*; do
			[ -r "$_p/cmdline" ] || continue
			if tr '\0' ' ' <"$_p/cmdline" 2>/dev/null | grep -q '/usr/local/lib/smartdns/smartdns'; then
				_pids="${_pids:+$_pids }${_p##*/}"
			fi
		done
	fi
	for _p in $_pids; do
		kill -TERM "$_p" 2>/dev/null || true
	done
	local _i=0 _alive=0
	while [ "$_i" -lt 4 ]; do
		_alive=0
		for _p in $_pids; do
			if [ -d "/proc/$_p" ] && ! grep -q '^State:[[:space:]]*Z' "/proc/$_p/status" 2>/dev/null; then
				_alive=1
			fi
		done
		[ "$_alive" -eq 0 ] && break
		sleep 0.08
		_i=$((_i + 1))
	done
	[ "$_alive" -eq 0 ] && rm -f "$_pidf"
}

start() {
	start_service
}

stop() {
	stop_service
	_procd_stop_pids
}

restart() {
	stop
	start
}

reload() {
	reload_service
}

. "$_SVC_SCRIPT"
case "$_ACTION" in
start) start ;;
stop) stop ;;
restart) restart ;;
reload) reload ;;
running) service_running ;;
*)
	if command -v "$_ACTION" >/dev/null 2>&1; then
		"$_ACTION" "$@"
	else
		exit 1
	fi
	;;
esac
'''


DNSMASQ_INIT_SH = r'''#!/bin/sh
PIDF=/run/dnsmasq.pid
LOGF=/run/dnsmasq-events.log
PORT="${LAB_DNSMASQ_PORT:-53}"
UPSTREAM="${LAB_SMARTDNS_UPSTREAM:-127.0.0.1#6053}"
case "${1:-}" in
start)
	/usr/bin/dnsmasq \
		--no-daemon \
		--conf-file=/dev/null \
		--port="$PORT" \
		--listen-address=127.0.0.1 \
		--listen-address=10.77.0.1 \
		--listen-address=fd77::1 \
		--listen-address=2001:db8:77::1 \
		--no-hosts \
		--no-resolv \
		--bind-interfaces \
		--server="$UPSTREAM" \
		--cache-size=1000 \
		--min-cache-ttl=120 \
		--user=root \
		--group=root \
		--log-facility=/run/dnsmasq.log >/dev/null 2>&1 &
	_dm_pid=$!
	echo "$_dm_pid" >"$PIDF"
	sleep 0.2
	kill -0 "$_dm_pid" 2>/dev/null || return 1
	echo "start $(date +%s)" >>"$LOGF"
	;;
stop)
	if [ -f "$PIDF" ]; then
		_p=$(cat "$PIDF" 2>/dev/null || true)
		if [ -n "$_p" ]; then
			kill -TERM "$_p" 2>/dev/null || true
			_i=0
			while [ "$_i" -lt 20 ] && kill -0 "$_p" 2>/dev/null; do
				sleep 0.05
				_i=$((_i + 1))
			done
			kill -0 "$_p" 2>/dev/null && kill -KILL "$_p" 2>/dev/null || true
		fi
		rm -f "$PIDF"
	fi
	echo "stop $(date +%s)" >>"$LOGF"
	;;
restart)
	"$0" stop
	"$0" start
	echo "restart $(date +%s)" >>"$LOGF"
	;;
reload)
	echo "reload $(date +%s)" >>"$LOGF"
	;;
*)
	exit 1
	;;
esac
'''


def cmd(*args: str, env: dict[str, str] | None = None, must: bool = True) -> subprocess.CompletedProcess:
    proc = subprocess.run(list(args), text=True, capture_output=True, env=env)
    if must and proc.returncode != 0:
        raise RuntimeError(f"command failed ({proc.returncode}): {' '.join(args)}\n{proc.stdout}\n{proc.stderr}")
    return proc


def ns_prefix(pid: int) -> list[str]:
    return ["/usr/bin/nsenter", "--preserve-credentials", "--no-fork", f"--net=/proc/{pid}/ns/net"]


def open_actor(stack: list[subprocess.Popen], argv: list[str], env: dict[str, str] | None = None) -> subprocess.Popen:
    proc = subprocess.Popen(argv, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, env=env)
    stack.append(proc)
    return proc


def wait_for(fn, timeout_s: float = 8.0) -> bool:
    deadline = time.monotonic() + timeout_s
    while time.monotonic() < deadline:
        if fn():
            return True
        time.sleep(0.08)
    return bool(fn())


def _parse_qname_qtype(pkt: bytes) -> tuple[str, int]:
    pos = 12
    labels = []
    while pos < len(pkt):
        ln = pkt[pos]
        pos += 1
        if ln == 0:
            break
        labels.append(pkt[pos:pos + ln].decode("ascii", errors="replace").lower())
        pos += ln
    qtype = struct.unpack_from(">H", pkt, pos)[0] if pos + 4 <= len(pkt) else 1
    return ".".join(labels), qtype


def _qtype_name(qtype: int) -> str:
    return {1: "A", 28: "AAAA"}.get(qtype, str(qtype))


def _build_dns_reply(req: bytes, mode: str, peer: str, transport: str, log_path: Path) -> bytes:
    qname, qtype = _parse_qname_qtype(req)
    with log_path.open("a", encoding="utf-8") as fp:
        fp.write(json.dumps({"qname": qname, "qtype": _qtype_name(qtype), "peer": peer, "transport": transport, "mode": mode}) + "\n")
    if len(req) < 12:
        return req
    if mode == "servfail":
        return req[:2] + b"\x81\x82" + req[4:6] + b"\x00\x00\x00\x00\x00\x00" + req[12:]
    if qtype == 1:
        rdata = socket.inet_pton(socket.AF_INET, TARGET_EXT_V4)
        rr_type = 1
    elif qtype == 28:
        rdata = socket.inet_pton(socket.AF_INET6, TARGET_EXT_V6)
        rr_type = 28
    else:
        return req[:2] + b"\x81\x80" + req[4:6] + b"\x00\x00\x00\x00\x00\x00" + req[12:]
    end_q = 12
    while end_q < len(req) and req[end_q] != 0:
        end_q += 1 + req[end_q]
    end_q += 5
    question = req[12:end_q]
    header = req[:2] + struct.pack(">5H", 0x8180, 1, 1, 0, 0)
    ans = b"\xc0\x0c" + struct.pack(">HHIH", rr_type, 1, 60, len(rdata)) + rdata
    return header + question + ans


def run_witness_server(witness_dir: Path) -> None:
    dns_mode_p = witness_dir / "dns-mode.txt"
    dns_log_p = witness_dir / "dns-arrivals.jsonl"
    http_log_p = witness_dir / "http-arrivals.jsonl"
    ready_p = witness_dir / "witness.ready"

    def current_mode() -> str:
        if dns_mode_p.is_file():
            return dns_mode_p.read_text(encoding="utf-8").strip() or "healthy"
        return "healthy"

    def serve_udp(bind_ip: str, af: socket.AddressFamily):
        sock = socket.socket(af, socket.SOCK_DGRAM)
        sock.bind((bind_ip, 53))
        while True:
            data, addr = sock.recvfrom(4096)
            peer = addr[0].removeprefix("::ffff:")
            mode = current_mode()
            if mode == "drop":
                with dns_log_p.open("a", encoding="utf-8") as fp:
                    qname, qtype = _parse_qname_qtype(data)
                    fp.write(json.dumps({"qname": qname, "qtype": _qtype_name(qtype), "peer": peer, "transport": "udp", "mode": "drop"}) + "\n")
                continue
            reply = _build_dns_reply(data, mode, peer, "udp", dns_log_p)
            sock.sendto(reply, addr)

    def serve_tcp(bind_ip: str, af: socket.AddressFamily):
        srv = socket.socket(af, socket.SOCK_STREAM)
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.bind((bind_ip, 53))
        srv.listen(64)

        def handle_conn(conn: socket.socket, addr):
            with conn:
                conn.settimeout(3.0)
                lp = b""
                while len(lp) < 2:
                    ch = conn.recv(2 - len(lp))
                    if not ch:
                        return
                    lp += ch
                n = struct.unpack(">H", lp)[0]
                req = b""
                while len(req) < n:
                    ch = conn.recv(n - len(req))
                    if not ch:
                        return
                    req += ch
                peer = addr[0].removeprefix("::ffff:")
                mode = current_mode()
                if mode == "drop":
                    with dns_log_p.open("a", encoding="utf-8") as fp:
                        qname, qtype = _parse_qname_qtype(req)
                        fp.write(json.dumps({"qname": qname, "qtype": _qtype_name(qtype), "peer": peer, "transport": "tcp", "mode": "drop"}) + "\n")
                    return
                rep = _build_dns_reply(req, mode, peer, "tcp", dns_log_p)
                conn.sendall(struct.pack(">H", len(rep)) + rep)

        while True:
            c, a = srv.accept()
            threading.Thread(target=handle_conn, args=(c, a), daemon=True).start()

    class WitnessHTTP(BaseHTTPRequestHandler):
        def do_GET(self):
            peer = self.client_address[0].removeprefix("::ffff:")
            tok = self.path.lstrip("/").split("?", 1)[0]
            row = {"path": self.path, "token": tok, "peer": peer}
            with http_log_p.open("a", encoding="utf-8") as fp:
                fp.write(json.dumps(row) + "\n")
            body = json.dumps({"peer": peer, "path": self.path, "token": tok}).encode("utf-8")
            self.send_response(200)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

        def log_message(self, fmt, *args):
            return

    class HTTPServerV6(ThreadingHTTPServer):
        address_family = socket.AF_INET6

    http_v4 = ThreadingHTTPServer((TARGET_EXT_V4, 8443), WitnessHTTP)
    http_v6 = HTTPServerV6((TARGET_EXT_V6, 8443), WitnessHTTP)
    for bip, baf in (
        (TARGET_DNS_V4, socket.AF_INET),
        (TARGET_DNS_V6, socket.AF_INET6),
        (TARGET_EXT_V4, socket.AF_INET),
        (TARGET_EXT_V6, socket.AF_INET6),
    ):
        threading.Thread(target=serve_udp, args=(bip, baf), daemon=True).start()
        threading.Thread(target=serve_tcp, args=(bip, baf), daemon=True).start()
    threading.Thread(target=http_v4.serve_forever, daemon=True).start()
    threading.Thread(target=http_v6.serve_forever, daemon=True).start()
    ready_p.write_text("ready\n", encoding="utf-8")
    while True:
        time.sleep(3600)


def _extract_marked_block(text: str, start_pat: str, end_pat: str) -> str:
    m1 = re.search(start_pat, text, re.MULTILINE)
    m2 = re.search(end_pat, text, re.MULTILINE)
    if not m1 or not m2 or m2.start() < m1.start():
        raise RuntimeError(f"missing span {start_pat} .. {end_pat}")
    return text[m1.start():m2.start()]


def prepare_consumer_repo(consumer_dir: Path, dst_dir: Path) -> Path:
    """Copy a read-only release-contract worktree and splice SmartDNS recovery onto a
    temp copy."""
    if dst_dir.exists():
        shutil.rmtree(dst_dir)
    shutil.copytree(
        consumer_dir,
        dst_dir,
        ignore=shutil.ignore_patterns(".git", ".worktrees", ".planning", "__pycache__"),
    )
    cand_sh = WATCHDOG_PATH.read_text(encoding="utf-8")
    cons_p = dst_dir / "surflare_watchdog.sh"
    cons_sh = cons_p.read_text(encoding="utf-8")

    # 1. Replace legacy _DNS_RESTART_* defaults with SMARTDNS_* / DNSMASQ_* block
    smartdns_defaults = _extract_marked_block(
        cand_sh,
        r'^SMARTDNS_PORT="\$\{SMARTDNS_PORT:-6053\}"',
        r'^MIN_RELAY_CONNS=2',
    )
    cons_sh, n1 = re.subn(
        r'^_DNS_RESTART_MAX=3[^\n]*\n_DNS_RESTART_WINDOW=600[^\n]*\n',
        lambda _m: smartdns_defaults,
        cons_sh,
        count=1,
        flags=re.MULTILINE,
    )
    if n1 != 1:
        raise RuntimeError(f"consumer splice: expected 1 _DNS_RESTART block, got {n1}")

    # 2. Replace helper suite + _run_observability_probes header + Probe 1 block
    smartdns_and_probe1 = _extract_marked_block(
        cand_sh,
        r'^# List live SmartDNS daemon',
        r'^\t# Probe 2 -- tmpfs usage',
    )
    cons_sh, n2 = re.subn(
        r'^# Ecosystem health probes:.*?^\t# Probe 2 -- tmpfs usage',
        lambda _m: smartdns_and_probe1 + "\t# Probe 2 -- tmpfs usage",
        cons_sh,
        count=1,
        flags=re.MULTILINE | re.DOTALL,
    )
    if n2 != 1:
        raise RuntimeError(f"consumer splice: failed helpers+probe1 replacement ({n2})")

    # 3. Replace runtime DNS globals
    globals_new = _extract_marked_block(
        cand_sh,
        r'^# SmartDNS recovery state preserved',
        r'^auth_fail_count=0',
    )
    cons_sh, n4 = re.subn(
        r'^_DNS_RESTART_TIMES=""[^\n]*\n',
        lambda _m: globals_new,
        cons_sh,
        count=1,
        flags=re.MULTILINE,
    )
    if n4 != 1:
        raise RuntimeError(f"consumer splice: failed globals replacement ({n4})")

    # 4. Replace POST_RECONNECT_DNS_FLUSH branch
    cons_sh, n5 = re.subn(
        r'^\t\t\t\t\tif \[ "\$POST_RECONNECT_DNS_FLUSH" -eq 1 \] && \[ "\$PLATFORM" = "router" \]; then\n.*?\t\t\t\t\tfi\n',
        '\t\t\t\t\tif [ "$POST_RECONNECT_DNS_FLUSH" -eq 1 ] && [ "$PLATFORM" = "router" ]; then\n'
        '\t\t\t\t\t\tif _smartdns_bounce_and_flush; then\n'
        '\t\t\t\t\t\t\tlog "DNS cache flushed after reconnect"\n'
        '\t\t\t\t\t\telse\n'
        '\t\t\t\t\t\t\tlog "WARN: DNS cache flush after reconnect incomplete"\n'
        '\t\t\t\t\t\tfi\n'
        '\t\t\t\t\tfi\n',
        cons_sh,
        count=1,
        flags=re.MULTILINE | re.DOTALL,
    )
    if n5 != 1:
        raise RuntimeError(f"consumer splice: failed POST_RECONNECT_DNS_FLUSH replacement ({n5})")

    cons_p.write_text(cons_sh, encoding="utf-8")
    shutil.copy2(PROBE_SCRIPT, dst_dir / "scripts" / "easylan_client_probe.py")
    (dst_dir / "scripts" / "easylan_client_probe.py").chmod(0o755)
    shutil.copy2(Path(__file__), dst_dir / "tests" / Path(__file__).name)
    (dst_dir / "tests" / Path(__file__).name).chmod(0o755)
    chk = subprocess.run(["bash", "-n", str(cons_p)], capture_output=True, text=True)
    if chk.returncode != 0:
        raise RuntimeError(f"spliced consumer failed bash -n: {chk.stderr}")
    return dst_dir


def _run_watchdog_eval(repo_dir: Path, snippet: str, env_vars: dict[str, str], umask_val: int = 0o022) -> subprocess.CompletedProcess:
    harness = f"""
set -u
umask {umask_val:03o}
_SOURCE_ONLY=1
_alerts=""
_logs=""
. {str(repo_dir / "surflare_watchdog.sh")}
log() {{ _logs="${{_logs}}$*\\n"; }}
_deliver_alert() {{
	mkdir -m 0700 -p "${{SMARTDNS_STATE_DIR:-/tmp/smartdns-state}}" 2>/dev/null || true
	printf '%s|%s|%s|%s\\n' "$1" "$2" "$3" "$4" >> "${{SMARTDNS_STATE_DIR:-/tmp/smartdns-state}}/delivered-alerts.log"
}}
_alert_last_ts=0
_SMARTDNS_RECOVERY_TIMES="${{_SMARTDNS_RECOVERY_TIMES:-}}"
_smartdns_misses="${{_smartdns_misses:-0}}"
_smartdns_episode_attempts="${{_smartdns_episode_attempts:-0}}"
_smartdns_budget_exhausted="${{_smartdns_budget_exhausted:-0}}"
_SMARTDNS_LAST_SIGKILL="${{_SMARTDNS_LAST_SIGKILL:-0}}"
_SMARTDNS_LAST_DNSMASQ_OK="${{_SMARTDNS_LAST_DNSMASQ_OK:-0}}"
_SMARTDNS_LAST_POST_IDS="${{_SMARTDNS_LAST_POST_IDS:-}}"
_SMARTDNS_LAST_POST_RC="${{_SMARTDNS_LAST_POST_RC:-1}}"
_SMARTDNS_USED_DOMESTIC_FB="${{_SMARTDNS_USED_DOMESTIC_FB:-0}}"
{snippet}
"""
    env = {"PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"}
    env.update(env_vars)
    return subprocess.run(["bash", "-c", harness], capture_output=True, text=True, env=env, timeout=25)


def run_client_probe_batch(ns_pid: int, probe_path: Path, cases: list[dict[str, Any]], spec_p: Path, out_p: Path) -> dict[str, Any]:
    out_p.unlink(missing_ok=True)
    spec_p.write_text(json.dumps(cases, indent=2) + "\n", encoding="utf-8")
    proc = cmd(
        *ns_prefix(ns_pid),
        "/usr/bin/python3",
        "-I",
        "-B",
        str(probe_path),
        "batch",
        "--spec",
        str(spec_p),
        "--out",
        str(out_p),
        must=False,
    )
    if not out_p.is_file():
        raise AssertionError(f"client probe produced no output (rc={proc.returncode}):\nSTDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}")
    report = json.loads(out_p.read_text(encoding="utf-8"))
    if proc.returncode != 0 or not report.get("all_matched_expected"):
        raise AssertionError(f"client probe batch mismatch (rc={proc.returncode}): {json.dumps(report, indent=2)}\nSTDERR:\n{proc.stderr}")
    return report


def _smartdns_pids_in_proc() -> list[int]:
    pids = []
    for p in Path("/proc").iterdir():
        if not p.name.isdigit():
            continue
        try:
            raw = (p / "cmdline").read_bytes().replace(b"\x00", b" ").decode("utf-8", errors="ignore")
            status = (p / "status").read_text(encoding="utf-8", errors="ignore")
        except OSError:
            continue
        if "State:\tZ" in status or "State: Z" in status:
            continue
        if "/usr/local/lib/smartdns/smartdns" in raw or "/usr/sbin/smartdns" in raw:
            pids.append(int(p.name))
    return sorted(pids)


def _dnsmasq_pids() -> list[int]:
    pids = []
    for p in Path("/proc").iterdir():
        if not p.name.isdigit():
            continue
        try:
            comm = (p / "comm").read_text(encoding="utf-8", errors="ignore").strip()
            status = (p / "status").read_text(encoding="utf-8", errors="ignore")
        except OSError:
            continue
        if comm == "dnsmasq" and "State:\tZ" not in status:
            pids.append(int(p.name))
    return sorted(pids)


def _setup_seed_uci_and_smartdns_files(probe_domain: str = "smartdns.test", session_mode: str = "") -> None:
    Path("/etc/openwrt_release").write_text("DISTRIB_ID='OpenWrt'\nDISTRIB_RELEASE='24.10'\n", encoding="utf-8")
    Path("/etc/surflare").mkdir(parents=True, exist_ok=True)
    if session_mode:
        Path("/etc/surflare/mode.conf").write_text(f"SESSION_MODE={session_mode}\n", encoding="utf-8")
    Path("/etc/config").mkdir(parents=True, exist_ok=True)
    Path("/etc/smartdns/conf.d").mkdir(parents=True, exist_ok=True)
    Path("/var/etc/smartdns").mkdir(parents=True, exist_ok=True)
    Path("/tmp/cache/smartdns").mkdir(parents=True, exist_ok=True)
    Path("/etc/crontabs").mkdir(parents=True, exist_ok=True)
    Path("/etc/crontabs/root").write_text("", encoding="utf-8")
    Path("/etc/localtime").write_text("UTC0\n", encoding="utf-8")
    Path("/etc/passwd").write_text("root:x:0:0:root:/root:/bin/sh\nnobody:x:65534:65534:nobody:/:/sbin/nologin\n", encoding="utf-8")
    Path("/etc/group").write_text("root:x:0:\nnogroup:x:65534:\n", encoding="utf-8")
    Path("/etc/hosts").write_text("127.0.0.1 localhost\n::1 localhost\n", encoding="utf-8")

    Path("/etc/config/smartdns").write_text(
        "config smartdns\n"
        "\toption enabled '1'\n"
        "\toption port '6053'\n"
        "\toption auto_set_dnsmasq '0'\n"
        "\toption cache_file '/tmp/cache/smartdns/smartdns.cache'\n"
        "\toption cache_persist '0'\n"
        "\toption enable_auto_update '0'\n"
        "\tlist conf_files '/etc/smartdns/custom.conf'\n\n"
        "config server\n"
        "\toption enabled '1'\n"
        f"\toption ip '{TARGET_DNS_V4}'\n"
        "\toption port '53'\n"
        "\toption type 'udp'\n",
        encoding="utf-8",
    )
    Path("/etc/smartdns/custom.conf").write_text(
        f"# Custom rules for {probe_domain}\n"
        "domain-rules /custom.invalid/ -address 192.0.2.99\n",
        encoding="utf-8",
    )
    for def_name in ("address.conf", "blacklist-ip.conf", "domain-block.list"):
        Path(f"/etc/smartdns/{def_name}").write_text("# default\n", encoding="utf-8")


def _install_nft_and_xray(xray_bin: str, stack: list[subprocess.Popen]) -> None:
    xray_cfg = {
        "log": {"loglevel": "warning"},
        "inbounds": [
            {"tag": "socks-in", "listen": "127.0.0.1", "port": 10808, "protocol": "socks", "settings": {"udp": True}},
            {"tag": "tproxy-in", "listen": "0.0.0.0", "port": 7895, "protocol": "dokodemo-door", "settings": {"network": "tcp,udp", "followRedirect": True}, "streamSettings": {"sockopt": {"tproxy": "tproxy"}}},
        ],
        "outbounds": [
            {"tag": "zoro-direct", "protocol": "freedom"},
        ],
    }
    Path("/etc/xray-lab.json").write_text(json.dumps(xray_cfg), encoding="utf-8")
    open_actor(stack, [xray_bin, "run", "-config", "/etc/xray-lab.json"])
    assert wait_for(lambda: ":10808" in cmd("/usr/bin/ss", "-Hlnt").stdout, 8.0), "xray failed to listen on :10808"

    nft_rules = """
flush ruleset
table inet sw_lan_tproxy {
    chain prerouting {
        type filter hook prerouting priority mangle; policy accept;
        iifname "br-lan" udp dport 53 counter accept
        iifname "br-lan" tcp dport 8443 counter accept
    }
}
table inet killswitch {
    chain forward {
        type filter hook forward priority filter; policy accept;
    }
}
table inet surflare_moat {
    chain prerouting {
        type filter hook prerouting priority -300; policy accept;
    }
}
table inet sw_dns_guard {
    chain output {
        type nat hook output priority -100; policy accept;
        ip daddr 127.0.0.1 udp dport 53 counter redirect to :7895
        ip daddr 127.0.0.1 udp dport 6053 counter accept
    }
}
"""
    nft_p = Path("/tmp/lab_tables.nft")
    nft_p.write_text(nft_rules, encoding="utf-8")
    cmd("/usr/bin/nft", "-f", str(nft_p))


def _inner_orchestrator(args: argparse.Namespace) -> int:
    repo_dir = Path("/repo")
    witness_dir = Path("/tmp/witness")
    witness_dir.mkdir(parents=True, exist_ok=True)
    dns_arr = witness_dir / "dns-arrivals.jsonl"
    dns_arr.write_text("", encoding="utf-8")
    (witness_dir / "http-arrivals.jsonl").write_text("", encoding="utf-8")
    (witness_dir / "dns-mode.txt").write_text("healthy\n", encoding="utf-8")

    # Configure local SmartDNS loader tree inside --tmpfs /usr/local
    sd_root = Path("/usr/local/lib/smartdns")
    (sd_root / "lib").mkdir(parents=True, exist_ok=True)
    c_bin = Path(args.smartdns_bin)
    shutil.copy2(c_bin, sd_root / "smartdns")
    (sd_root / "smartdns").chmod(0o755)
    ld_link = sd_root / "lib" / "ld-linux.so"
    if ld_link.is_symlink() or ld_link.exists():
        ld_link.unlink()
    ld_link.symlink_to("/lib/ld-musl-x86_64.so.1")
    wrapper_p = sd_root / "run-smartdns"
    wrapper_p.write_text(
        "#!/bin/sh\n"
        "CWD=/usr/local/lib/smartdns\n"
        "SMARTDNS_BIN=/usr/local/lib/smartdns/smartdns\n"
        "INTERPRETER=/usr/local/lib/smartdns/lib/ld-linux.so\n"
        'SMARTDNS_WORKDIR="$CWD" exec "${INTERPRETER}" "${SMARTDNS_BIN}" $@\n',
        encoding="utf-8",
    )
    wrapper_p.chmod(0o755)

    # Setup OpenWrt init scripts inside writable --tmpfs /etc and /var (/bin/uci and /lib/functions.sh come from overlay mounts)
    Path("/etc/init.d").mkdir(parents=True, exist_ok=True)
    Path("/var/run").mkdir(parents=True, exist_ok=True)
    Path("/etc/rc.common").write_text(RC_COMMON_SH, encoding="utf-8")
    Path("/etc/rc.common").chmod(0o755)
    Path("/etc/init.d/smartdns").write_text((repo_dir / "router" / "services" / "procd" / "smartdns").read_text(encoding="utf-8"), encoding="utf-8")
    Path("/etc/init.d/smartdns").chmod(0o755)
    Path("/etc/init.d/dnsmasq").write_text(DNSMASQ_INIT_SH, encoding="utf-8")
    Path("/etc/init.d/dnsmasq").chmod(0o755)
    Path("/etc/init.d/cron").write_text("#!/bin/sh\nexit 0\n", encoding="utf-8")
    Path("/etc/init.d/cron").chmod(0o755)

    stack: list[subprocess.Popen] = []
    try:
        wan_ns = open_actor(stack, ["/usr/bin/unshare", "--net", "/bin/sleep", "3600"])
        zoro_ns = open_actor(stack, ["/usr/bin/unshare", "--net", "/bin/sleep", "3600"])
        recv_ns = open_actor(stack, ["/usr/bin/unshare", "--net", "/bin/sleep", "3600"])
        ord_ns = open_actor(stack, ["/usr/bin/unshare", "--net", "/bin/sleep", "3600"])
        byp_ns = open_actor(stack, ["/usr/bin/unshare", "--net", "/bin/sleep", "3600"])
        assert wait_for(lambda: all(Path(f"/proc/{p.pid}/ns/net").exists() for p in (wan_ns, zoro_ns, recv_ns, ord_ns, byp_ns)), 5.0)

        # Router interfaces
        cmd("/usr/bin/ip", "link", "set", "lo", "up")
        cmd("/usr/bin/ip", "link", "add", "br-lan", "type", "bridge")
        cmd("/usr/bin/ip", "addr", "add", f"{ROUTER_LAN_V4}/24", "dev", "br-lan")
        cmd("/usr/bin/ip", "-6", "addr", "add", f"{ROUTER_LAN_ULA}/64", "dev", "br-lan", "nodad")
        cmd("/usr/bin/ip", "-6", "addr", "add", f"{ROUTER_LAN_GUA}/64", "dev", "br-lan", "nodad")
        cmd("/usr/bin/ip", "link", "set", "br-lan", "up")

        for peer_ns, r_dev, p_dev, r4, p4, r6, p6, pfx4 in (
            (wan_ns, "eth_wan", "v_wan", WAN_ROUTER_V4, WAN_PEER_V4, WAN_ROUTER_V6, WAN_PEER_V6, 24),
            (zoro_ns, "zlink", "v_zoro", ZLINK_ROUTER_V4, ZLINK_PEER_V4, ZLINK_ROUTER_V6, ZLINK_PEER_V6, 30),
        ):
            cmd("/usr/bin/ip", "link", "add", r_dev, "type", "veth", "peer", "name", p_dev)
            cmd("/usr/bin/ip", "addr", "add", f"{r4}/{pfx4}", "dev", r_dev)
            cmd("/usr/bin/ip", "-6", "addr", "add", f"{r6}/64", "dev", r_dev, "nodad")
            cmd("/usr/bin/ip", "link", "set", r_dev, "up")
            cmd("/usr/bin/ip", "link", "set", p_dev, "netns", str(peer_ns.pid))
            cmd(*ns_prefix(peer_ns.pid), "/usr/bin/ip", "link", "set", "lo", "up")
            cmd(*ns_prefix(peer_ns.pid), "/usr/bin/ip", "addr", "add", f"{p4}/{pfx4}", "dev", p_dev)
            cmd(*ns_prefix(peer_ns.pid), "/usr/bin/ip", "-6", "addr", "add", f"{p6}/64", "dev", p_dev, "nodad")
            cmd(*ns_prefix(peer_ns.pid), "/usr/bin/ip", "link", "set", p_dev, "up")

        # Receiver links from wan and zoro
        for src_ns, s_dev, r_dev, s4, r4, s6, r6 in (
            (wan_ns, "wan_r", "r_wan", WAN_RECV_GW_V4, WAN_RECV_V4, WAN_RECV_GW_V6, WAN_RECV_V6),
            (zoro_ns, "zoro_r", "r_zoro", ZORO_EXIT_V4, ZORO_RECV_V4, ZORO_EXIT_V6, ZORO_RECV_V6),
        ):
            cmd(*ns_prefix(src_ns.pid), "/usr/bin/ip", "link", "add", s_dev, "type", "veth", "peer", "name", r_dev)
            cmd(*ns_prefix(src_ns.pid), "/usr/bin/ip", "addr", "add", f"{s4}/24", "dev", s_dev)
            cmd(*ns_prefix(src_ns.pid), "/usr/bin/ip", "-6", "addr", "add", f"{s6}/64", "dev", s_dev, "nodad")
            cmd(*ns_prefix(src_ns.pid), "/usr/bin/ip", "link", "set", s_dev, "up")
            cmd(*ns_prefix(src_ns.pid), "/usr/bin/ip", "link", "set", r_dev, "netns", str(recv_ns.pid))
            cmd(*ns_prefix(recv_ns.pid), "/usr/bin/ip", "addr", "add", f"{r4}/24", "dev", r_dev)
            cmd(*ns_prefix(recv_ns.pid), "/usr/bin/ip", "-6", "addr", "add", f"{r6}/64", "dev", r_dev, "nodad")
            cmd(*ns_prefix(recv_ns.pid), "/usr/bin/ip", "link", "set", r_dev, "up")

        cmd(*ns_prefix(recv_ns.pid), "/usr/bin/ip", "link", "set", "lo", "up")
        for vip in (f"{TARGET_DNS_V4}/32", f"{TARGET_EXT_V4}/32"):
            cmd(*ns_prefix(recv_ns.pid), "/usr/bin/ip", "addr", "add", vip, "dev", "lo")
        for vip6 in (f"{TARGET_DNS_V6}/128", f"{TARGET_EXT_V6}/128"):
            cmd(*ns_prefix(recv_ns.pid), "/usr/bin/ip", "-6", "addr", "add", vip6, "dev", "lo", "nodad")

        # Clients: ord and byp on br-lan
        for c_ns, lan_if, cli_if, c4, c_ula, c_gua in (
            (ord_ns, "lan_ord", "eth0", ORD_V4, ORD_ULA, ORD_GUA),
            (byp_ns, "lan_byp", "eth0", BYP_V4, BYP_ULA, BYP_GUA),
        ):
            cmd("/usr/bin/ip", "link", "add", lan_if, "type", "veth", "peer", "name", cli_if)
            cmd("/usr/bin/ip", "link", "set", lan_if, "master", "br-lan")
            cmd("/usr/bin/ip", "link", "set", lan_if, "up")
            cmd("/usr/bin/ip", "link", "set", cli_if, "netns", str(c_ns.pid))
            cmd(*ns_prefix(c_ns.pid), "/usr/bin/ip", "link", "set", "lo", "up")
            cmd(*ns_prefix(c_ns.pid), "/usr/bin/ip", "addr", "add", f"{c4}/24", "dev", cli_if)
            cmd(*ns_prefix(c_ns.pid), "/usr/bin/ip", "-6", "addr", "add", f"{c_ula}/64", "dev", cli_if, "nodad")
            cmd(*ns_prefix(c_ns.pid), "/usr/bin/ip", "-6", "addr", "add", f"{c_gua}/64", "dev", cli_if, "nodad")
            cmd(*ns_prefix(c_ns.pid), "/usr/bin/ip", "link", "set", cli_if, "up")
            cmd(*ns_prefix(c_ns.pid), "/usr/bin/ip", "route", "add", "default", "via", ROUTER_LAN_V4)
            cmd(*ns_prefix(c_ns.pid), "/usr/bin/ip", "-6", "route", "add", "default", "via", ROUTER_LAN_GUA)

        # Forwarding + routes + SNAT (SmartDNS upstream routes via zoro 198.18.0.1; byp routes via wan 10.78.0.1)
        for p_sys in ("/proc/sys/net/ipv4/ip_forward", "/proc/sys/net/ipv6/conf/all/forwarding"):
            Path(p_sys).write_text("1\n", encoding="utf-8")
        for nsp in (wan_ns.pid, zoro_ns.pid):
            cmd(*ns_prefix(nsp), "/usr/bin/sh", "-c", "echo 1 >/proc/sys/net/ipv4/ip_forward; echo 1 >/proc/sys/net/ipv6/conf/all/forwarding")

        cmd("/usr/bin/ip", "route", "add", f"{TARGET_DNS_V4}/32", "via", ZLINK_PEER_V4)
        cmd("/usr/bin/ip", "-6", "route", "add", f"{TARGET_DNS_V6}/128", "via", ZLINK_PEER_V6)
        cmd("/usr/bin/ip", "route", "add", f"{TARGET_EXT_V4}/32", "via", WAN_PEER_V4)
        cmd("/usr/bin/ip", "-6", "route", "add", f"{TARGET_EXT_V6}/128", "via", WAN_PEER_V6)
        cmd("/usr/bin/ip", "route", "add", f"{ZORO_RECV_V4}/32", "via", ZLINK_PEER_V4)
        cmd("/usr/bin/ip", "route", "add", f"{WAN_RECV_V4}/32", "via", WAN_PEER_V4)

        cmd(*ns_prefix(zoro_ns.pid), "/usr/bin/ip", "route", "add", f"{TARGET_DNS_V4}/32", "via", ZORO_RECV_V4)
        cmd(*ns_prefix(zoro_ns.pid), "/usr/bin/ip", "route", "add", f"{TARGET_EXT_V4}/32", "via", ZORO_RECV_V4)
        cmd(*ns_prefix(zoro_ns.pid), "/usr/bin/ip", "-6", "route", "add", f"{TARGET_DNS_V6}/128", "via", ZORO_RECV_V6)
        cmd(*ns_prefix(zoro_ns.pid), "/usr/bin/ip", "-6", "route", "add", f"{TARGET_EXT_V6}/128", "via", ZORO_RECV_V6)
        cmd(*ns_prefix(zoro_ns.pid), "/usr/bin/ip", "route", "add", "10.77.0.0/24", "via", ZLINK_ROUTER_V4)

        zoro_nft = (
            "flush ruleset\n"
            "table inet znat {\n"
            "  chain postrouting {\n"
            "    type nat hook postrouting priority srcnat; policy accept;\n"
            f"    oifname \"zoro_r\" ip saddr != {ZORO_EXIT_V4} snat to {ZORO_EXIT_V4}\n"
            f"    oifname \"zoro_r\" ip6 saddr != {ZORO_EXIT_V6} snat to {ZORO_EXIT_V6}\n"
            "  }\n"
            "}\n"
        )
        subprocess.run(ns_prefix(zoro_ns.pid) + ["/usr/bin/nft", "-f", "-"], input=zoro_nft, text=True, check=True)

        cmd(*ns_prefix(wan_ns.pid), "/usr/bin/ip", "route", "add", f"{TARGET_DNS_V4}/32", "via", WAN_RECV_V4)
        cmd(*ns_prefix(wan_ns.pid), "/usr/bin/ip", "route", "add", f"{TARGET_EXT_V4}/32", "via", WAN_RECV_V4)
        cmd(*ns_prefix(wan_ns.pid), "/usr/bin/ip", "-6", "route", "add", f"{TARGET_DNS_V6}/128", "via", WAN_RECV_V6)
        cmd(*ns_prefix(wan_ns.pid), "/usr/bin/ip", "-6", "route", "add", f"{TARGET_EXT_V6}/128", "via", WAN_RECV_V6)
        cmd(*ns_prefix(wan_ns.pid), "/usr/bin/ip", "route", "add", "10.77.0.0/24", "via", WAN_ROUTER_V4)
        wan_nft = (
            "flush ruleset\n"
            "table inet wnat {\n"
            "  chain postrouting {\n"
            "    type nat hook postrouting priority srcnat; policy accept;\n"
            f"    oifname \"wan_r\" ip saddr != {WAN_PEER_V4} snat to {WAN_PEER_V4}\n"
            f"    oifname \"wan_r\" ip6 saddr != {WAN_PEER_V6} snat to {WAN_PEER_V6}\n"
            "  }\n"
            "}\n"
        )
        subprocess.run(ns_prefix(wan_ns.pid) + ["/usr/bin/nft", "-f", "-"], input=wan_nft, text=True, check=True)

        cmd(*ns_prefix(recv_ns.pid), "/usr/bin/ip", "route", "add", "10.78.0.0/24", "via", WAN_RECV_GW_V4)
        cmd(*ns_prefix(recv_ns.pid), "/usr/bin/ip", "-6", "route", "add", "fd78::/64", "via", WAN_RECV_GW_V6)
        cmd(*ns_prefix(recv_ns.pid), "/usr/bin/ip", "route", "add", "10.79.0.0/30", "via", ZORO_EXIT_V4)
        cmd(*ns_prefix(recv_ns.pid), "/usr/bin/ip", "-6", "route", "add", "fd79::/64", "via", ZORO_EXIT_V6)

        open_actor(
            stack,
            ns_prefix(recv_ns.pid) + ["/usr/bin/python3", "-I", "-B", str(Path(__file__).resolve()), "--witness", "--out-dir", str(witness_dir)],
        )
        assert wait_for(lambda: (witness_dir / "witness.ready").exists(), 8.0), "witness failed to become ready"

        _install_nft_and_xray(args.xray_bin, stack)
        _setup_seed_uci_and_smartdns_files(session_mode=args.session_mode)

        cmd("/etc/init.d/smartdns", "start")
        assert wait_for(lambda: ":6053" in cmd("/usr/bin/ss", "-Huln").stdout and len(_smartdns_pids_in_proc()) == 1, 6.0), "smartdns failed to start"
        cmd("/etc/init.d/dnsmasq", "start")
        assert wait_for(lambda: ":53" in cmd("/usr/bin/ss", "-Huln").stdout and len(_dnsmasq_pids()) == 1, 6.0), "dnsmasq failed to start"

        state_dir = Path("/tmp/smartdns-state")
        env_base = {
            "SMARTDNS_PORT": "6053",
            "SMARTDNS_PROBE_DOMAIN": "health.smartdns.test",
            "SMARTDNS_INIT_SCRIPT": "/etc/init.d/smartdns",
            "DNSMASQ_INIT_SCRIPT": "/etc/init.d/dnsmasq",
            "SMARTDNS_UCI_CONF": "/etc/config/smartdns",
            "SMARTDNS_CONF_DIR": "/etc/smartdns",
            "SMARTDNS_RENDERED_CONF": "/var/etc/smartdns/smartdns.conf",
            "SMARTDNS_CACHE_FILES": "/tmp/cache/smartdns/smartdns.cache /etc/smartdns/smartdns.cache",
            "SMARTDNS_STATE_DIR": str(state_dir),
            "SMARTDNS_PROC_ROOT": "/proc",
            "SMARTDNS_MISS_THRESHOLD": "2",
            "SMARTDNS_RECOVERY_MAX": "3",
            "SMARTDNS_RECOVERY_WINDOW": "600",
            "SMARTDNS_INIT_TIMEOUT": "2",
            "DNSMASQ_INIT_TIMEOUT": "3",
            "SMARTDNS_SETTLE_TRIES": "25",
            "SMARTDNS_SETTLE_SLEEP": "0.1",
            "SMARTDNS_SETTLE_MAX_S": "5",
        }
        if args.session_mode:
            env_base["SURFLARE_MODE_CONF"] = "/etc/surflare/mode.conf"

        results: dict[str, Any] = {"scenarios": {}}
        spec_p = Path("/tmp/probe-spec.json")
        out_p = Path("/tmp/probe-out.json")

        # Scenario 1: Healthy start + platform/mode auto-detection + :53 hijack guard + ord/byp probes
        retired_check = (
            'if command -v _session_mode_is_retired >/dev/null 2>&1 && _session_mode_is_retired; then '
            'ret_flag="retired_active"; else ret_flag="not_retired"; fi; '
            if args.session_mode == "retired"
            else 'ret_flag="normal"; '
        )
        r1 = _run_watchdog_eval(
            repo_dir,
            'p53_rc=0; _smartdns_probe 53 "health.smartdns.test" >/dev/null 2>&1 || p53_rc=$?; '
            '_smartdns_manage_rc=0; _manage_smartdns OK || _smartdns_manage_rc=$?; '
            f'{retired_check}'
            'printf "plat=%s mode=%s sm=%s ret=%s p53=%s rc=%s misses=%s ep=%s exhausted=%s\\n" '
            '"$PLATFORM" "$MODE" "${SESSION_MODE:-none}" "$ret_flag" "$p53_rc" "$_smartdns_manage_rc" "$_smartdns_misses" "$_smartdns_episode_attempts" "$_smartdns_budget_exhausted"',
            env_base,
            umask_val=args.umask,
        )
        assert "plat=router mode=rule" in r1.stdout, r1.stdout + r1.stderr
        assert "p53=3 rc=0 misses=0 ep=0 exhausted=0" in r1.stdout, r1.stdout + r1.stderr
        if args.session_mode == "retired":
            assert "sm=retired ret=retired_active" in r1.stdout, r1.stdout + r1.stderr
            Path("/var/log").mkdir(parents=True, exist_ok=True)
            kmsg_p = Path("/dev/kmsg")
            if not kmsg_p.exists():
                kmsg_p.write_text("", encoding="utf-8")
            kmsg_before = kmsg_p.read_text(encoding="utf-8", errors="ignore")
            td_proc = subprocess.run(
                ["/bin/bash", str(repo_dir / "surflare_watchdog.sh"), "--teardown"],
                env={
                    "PATH": "/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin",
                    "SURFLARE_MODE_CONF": "/etc/surflare/mode.conf",
                },
                capture_output=True,
                text=True,
                timeout=15,
            )
            assert td_proc.returncode == 0 and td_proc.stderr == "", (td_proc.returncode, td_proc.stdout, td_proc.stderr)
            kmsg_delta = kmsg_p.read_text(encoding="utf-8", errors="ignore")[len(kmsg_before):]
            assert "Teardown skipped: SESSION_MODE=retired" in kmsg_delta, (kmsg_delta, td_proc.stdout)
            assert cmd("/usr/bin/nft", "list", "table", "inet", "sw_lan_tproxy", must=False).returncode == 0
            assert cmd("/usr/bin/nft", "list", "table", "inet", "killswitch", must=False).returncode == 0
        # Verify real kernel netfilter hijack rule traps local 127.0.0.1:53 while :6053 counter increments directly
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s_hijack:
            s_hijack.settimeout(0.25)
            s_hijack.sendto(b"\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00\x01a\x00\x00\x01\x00\x01", ("127.0.0.1", 53))
            try:
                s_hijack.recv(512)
                raise AssertionError("hijacked 127.0.0.1:53 UDP packet unexpectedly answered")
            except socket.timeout:
                pass
        nft_guard_out = cmd("/usr/bin/nft", "list", "table", "inet", "sw_dns_guard").stdout
        p53_lines = [line for line in nft_guard_out.splitlines() if "dport 53 " in line]
        p6053_lines = [line for line in nft_guard_out.splitlines() if "dport 6053 " in line]
        assert len(p53_lines) == 1 and "counter packets 0 " not in p53_lines[0], nft_guard_out
        assert len(p6053_lines) == 1 and "counter packets 0 " not in p6053_lines[0], nft_guard_out
        assert (state_dir / "last-good.tar.gz").is_file()
        assert (state_dir.stat().st_mode & 0o777) == 0o700
        assert ((state_dir / "last-good.tar.gz").stat().st_mode & 0o777) == 0o600

        ord_seed_cases = [
            {
                "case_id": f"s1-ord-{af}-{tr}",
                "plane": "dns",
                "client_role": "ordinary",
                "af": af,
                "transport": tr,
                "cache_mode": "cold",
                "upstream_state": "healthy",
                "predeclared_policy": "carry_via_zoro",
                "server_ip": ROUTER_LAN_V4 if af == "ipv4" else ROUTER_LAN_ULA,
                "qname": f"s1-{af}-{tr}.smartdns.test",
                "qtype": "A" if af == "ipv4" else "AAAA",
                "expected_answer": TARGET_EXT_V4 if af == "ipv4" else TARGET_EXT_V6,
                "expected_resolver_exit": ZORO_EXIT_V4,
                "expected_upstream_transport": tr,
                "dns_arrivals_path": str(dns_arr),
                "require_live_upstream": True,
                "expected_result": "pass",
            }
            for af in ("ipv4", "ipv6")
            for tr in ("udp", "tcp")
        ] + [
            {
                "case_id": "s1-warm-seed",
                "plane": "dns",
                "client_role": "ordinary",
                "af": "ipv4",
                "transport": "udp",
                "cache_mode": "cold",
                "upstream_state": "healthy",
                "predeclared_policy": "carry_via_zoro",
                "server_ip": ROUTER_LAN_V4,
                "qname": "s2-mask.smartdns.test",
                "qtype": "A",
                "expected_answer": TARGET_EXT_V4,
                "expected_resolver_exit": ZORO_EXIT_V4,
                "expected_upstream_transport": "udp",
                "dns_arrivals_path": str(dns_arr),
                "require_live_upstream": True,
                "expected_result": "pass",
            }
        ]
        s1_ord = run_client_probe_batch(ord_ns.pid, repo_dir / "scripts" / "easylan_client_probe.py", ord_seed_cases, spec_p, out_p)
        s1_byp = run_client_probe_batch(
            byp_ns.pid,
            repo_dir / "scripts" / "easylan_client_probe.py",
            [
                {
                    "case_id": "s1-byp-dns-v4-udp",
                    "plane": "dns",
                    "client_role": "bypass",
                    "af": "ipv4",
                    "transport": "udp",
                    "cache_mode": "cold",
                    "upstream_state": "healthy",
                    "predeclared_policy": "carry_via_zoro",
                    "server_ip": ROUTER_LAN_V4,
                    "qname": "s1-byp-v4.smartdns.test",
                    "qtype": "A",
                    "expected_answer": TARGET_EXT_V4,
                    "expected_resolver_exit": ZORO_EXIT_V4,
                    "expected_upstream_transport": "udp",
                    "dns_arrivals_path": str(dns_arr),
                    "require_live_upstream": True,
                    "expected_result": "pass",
                },
                {
                    "case_id": "s1-byp-dns-v6-udp",
                    "plane": "dns",
                    "client_role": "bypass",
                    "af": "ipv6",
                    "transport": "udp",
                    "cache_mode": "cold",
                    "upstream_state": "healthy",
                    "predeclared_policy": "carry_via_zoro",
                    "server_ip": ROUTER_LAN_ULA,
                    "qname": "s1-byp-v6.smartdns.test",
                    "qtype": "AAAA",
                    "expected_answer": TARGET_EXT_V6,
                    "expected_resolver_exit": ZORO_EXIT_V4,
                    "expected_upstream_transport": "udp",
                    "dns_arrivals_path": str(dns_arr),
                    "require_live_upstream": True,
                    "expected_result": "pass",
                },
                {
                    "case_id": "s1-byp-data-v4",
                    "plane": "data",
                    "client_role": "bypass",
                    "af": "ipv4",
                    "upstream_state": "healthy",
                    "predeclared_policy": "carry_direct_bypass",
                    "target_ip": TARGET_EXT_V4,
                    "token": "s1-byp-data-v4",
                    "expected_data_exit": WAN_PEER_V4,
                    "http_arrivals_path": str(witness_dir / "http-arrivals.jsonl"),
                    "expected_result": "pass",
                },
            ],
            spec_p,
            out_p,
        )
        results["scenarios"]["s1_healthy_baseline"] = {"ord_cases": len(s1_ord["results"]), "byp_cases": len(s1_byp["results"])}

        # Scenario 2: Hang SmartDNS (SIG_IGN SIGTERM + full Recv-Q), prove warm-cache masking, escalate SIGKILL, flush dnsmasq, re-verify
        pre_hang_pids = _smartdns_pids_in_proc()
        assert len(pre_hang_pids) == 1
        hung_pid = pre_hang_pids[0]
        Path("/run/smartdns_hang_pid").write_text(f"{hung_pid}\n", encoding="utf-8")
        Path("/etc/smartdns/smartdns.cache").write_text("stale_poison\n", encoding="utf-8")
        Path("/tmp/cache/smartdns/smartdns.cache").write_text("stale_poison\n", encoding="utf-8")

        warm_mask_rep = run_client_probe_batch(
            ord_ns.pid,
            repo_dir / "scripts" / "easylan_client_probe.py",
            [
                {
                    "case_id": "s2-warm-mask",
                    "plane": "dns",
                    "client_role": "ordinary",
                    "af": "ipv4",
                    "transport": "udp",
                    "cache_mode": "warm",
                    "upstream_state": "outage",
                    "predeclared_policy": "carry_via_zoro",
                    "server_ip": ROUTER_LAN_V4,
                    "qname": "s2-mask.smartdns.test",
                    "qtype": "A",
                    "expected_answer": TARGET_EXT_V4,
                    "expected_resolver_exit": ZORO_EXIT_V4,
                    "expected_upstream_transport": "udp",
                    "dns_arrivals_path": str(dns_arr),
                    "require_live_upstream": True,
                    "expected_result": "fail",
                },
                {
                    "case_id": "s2-cold-blocked",
                    "plane": "dns",
                    "client_role": "ordinary",
                    "af": "ipv4",
                    "transport": "udp",
                    "cache_mode": "cold",
                    "upstream_state": "outage",
                    "predeclared_policy": "fail_closed",
                    "server_ip": ROUTER_LAN_V4,
                    "qname": "s2-cold-while-hung.smartdns.test",
                    "qtype": "A",
                    "expected_answer": TARGET_EXT_V4,
                    "dns_arrivals_path": str(dns_arr),
                    "require_live_upstream": True,
                    "timeout_s": 0.9,
                    "expected_result": "pass",
                },
            ],
            spec_p,
            out_p,
        )
        assert warm_mask_rep["results"][0]["reason"] == "warm_cache_only_upstream_unverified", warm_mask_rep

        pre_dm_pids = _dnsmasq_pids()
        r2 = _run_watchdog_eval(
            repo_dir,
            '_manage_smartdns || true; '
            'printf "tick1 misses=%s\\n" "$_smartdns_misses"; '
            '_manage_smartdns || true; '
            'printf "tick2 misses=%s sigkill=%s dm=%s logs=%s\\n" "$_smartdns_misses" "$_SMARTDNS_LAST_SIGKILL" "$_SMARTDNS_LAST_DNSMASQ_OK" "$_logs"',
            env_base,
            umask_val=args.umask,
        )
        assert "tick1 misses=1" in r2.stdout, r2.stdout + r2.stderr
        assert "tick2 misses=0 sigkill=1 dm=1" in r2.stdout, r2.stdout + r2.stderr
        Path("/run/smartdns_hang_pid").unlink(missing_ok=True)
        post_pids = _smartdns_pids_in_proc()
        post_dm_pids = _dnsmasq_pids()
        assert len(post_pids) == 1 and post_pids[0] != hung_pid, (hung_pid, post_pids)
        assert len(post_dm_pids) == 1 and post_dm_pids != pre_dm_pids, (pre_dm_pids, post_dm_pids)
        assert not Path("/etc/smartdns/smartdns.cache").exists()
        tmp_cache_p = Path("/tmp/cache/smartdns/smartdns.cache")
        assert not tmp_cache_p.exists() or "stale_poison" not in tmp_cache_p.read_text(encoding="utf-8")

        s2_recovered = run_client_probe_batch(
            ord_ns.pid,
            repo_dir / "scripts" / "easylan_client_probe.py",
            [
                {
                    "case_id": "s2-mask-now-cold-verified",
                    "plane": "dns",
                    "client_role": "ordinary",
                    "af": "ipv4",
                    "transport": "udp",
                    "cache_mode": "cold",
                    "upstream_state": "healthy",
                    "predeclared_policy": "carry_via_zoro",
                    "server_ip": ROUTER_LAN_V4,
                    "qname": "s2-mask.smartdns.test",
                    "qtype": "A",
                    "expected_answer": TARGET_EXT_V4,
                    "expected_resolver_exit": ZORO_EXIT_V4,
                    "expected_upstream_transport": "udp",
                    "dns_arrivals_path": str(dns_arr),
                    "require_live_upstream": True,
                    "expected_result": "pass",
                },
                {
                    "case_id": "s2-v6-tcp-recovered",
                    "plane": "dns",
                    "client_role": "ordinary",
                    "af": "ipv6",
                    "transport": "tcp",
                    "cache_mode": "cold",
                    "upstream_state": "healthy",
                    "predeclared_policy": "carry_via_zoro",
                    "server_ip": ROUTER_LAN_ULA,
                    "qname": "s2-v6.smartdns.test",
                    "qtype": "AAAA",
                    "expected_answer": TARGET_EXT_V6,
                    "expected_resolver_exit": ZORO_EXIT_V4,
                    "expected_upstream_transport": "tcp",
                    "dns_arrivals_path": str(dns_arr),
                    "require_live_upstream": True,
                    "expected_result": "pass",
                },
            ],
            spec_p,
            out_p,
        )
        results["scenarios"]["s2_hung_sigkill_and_cache_flush"] = {
            "hung_pid": hung_pid,
            "new_pid": post_pids[0],
            "warm_mask_reason": warm_mask_rep["results"][0]["reason"],
            "post_recovery_cases": len(s2_recovered["results"]),
        }

        # Scenario 3: SERVFAIL while alive + broken nightly loader wrapper/symlink -> repaired via _ensure_smartdns_loader_fix
        cur_pids = _smartdns_pids_in_proc()
        assert len(cur_pids) == 1
        servfail_pid = cur_pids[0]
        Path("/run/smartdns_servfail_pid").write_text(f"{servfail_pid}\n", encoding="utf-8")
        Path("/run/smartdns_require_loader").write_text("1\n", encoding="utf-8")
        ld_link.unlink()
        ld_link.symlink_to("/nonexistent/ld-musl")
        wrapper_p.write_text(
            "#!/bin/sh\nCWD=/usr/local/lib/smartdns\nSMARTDNS_BIN=/usr/local/lib/smartdns/smartdns\n"
            "INTERPRETER=/usr/local/lib/smartdns/lib/ld-linux.so\n"
            'SMARTDNS_WORKDIR="$CWD" exec "${SMARTDNS_BIN}" $@\n',
            encoding="utf-8",
        )
        wrapper_p.chmod(0o755)
        r3 = _run_watchdog_eval(
            repo_dir,
            'live_before=$(_smartdns_live_identities || true); '
            'probe_rc=0; _smartdns_probe "${SMARTDNS_PORT:-6053}" "probe.smartdns.test" || probe_rc=$?; '
            '_manage_smartdns || true; _manage_smartdns || true; '
            'live_after=$(_smartdns_live_identities || true); '
            'printf "live_before=%s probe_rc=%s live_after=%s misses=%s\\n" "$live_before" "$probe_rc" "$live_after" "$_smartdns_misses"',
            env_base,
            umask_val=args.umask,
        )
        assert "probe_rc=2" in r3.stdout and "misses=0" in r3.stdout, r3.stdout + r3.stderr
        assert ld_link.resolve() == Path("/lib/ld-musl-x86_64.so.1"), str(ld_link.resolve())
        assert 'exec "${INTERPRETER}" "${SMARTDNS_BIN}"' in wrapper_p.read_text(encoding="utf-8")
        loader_pids = _smartdns_pids_in_proc()
        assert len(loader_pids) == 1 and loader_pids[0] != servfail_pid
        cmdline_new = Path(f"/proc/{loader_pids[0]}/cmdline").read_bytes().replace(b"\x00", b" ").decode("utf-8")
        assert "/usr/local/lib/smartdns/lib/ld-linux.so" in cmdline_new, cmdline_new
        Path("/run/smartdns_servfail_pid").unlink(missing_ok=True)
        Path("/run/smartdns_require_loader").unlink(missing_ok=True)
        run_client_probe_batch(
            ord_ns.pid,
            repo_dir / "scripts" / "easylan_client_probe.py",
            [{
                "case_id": "s3-loader-repaired",
                "plane": "dns",
                "client_role": "ordinary",
                "af": "ipv4",
                "transport": "udp",
                "cache_mode": "cold",
                "upstream_state": "healthy",
                "predeclared_policy": "carry_via_zoro",
                "server_ip": ROUTER_LAN_V4,
                "qname": "s3-loader.smartdns.test",
                "qtype": "A",
                "expected_answer": TARGET_EXT_V4,
                "expected_resolver_exit": ZORO_EXIT_V4,
                "expected_upstream_transport": "udp",
                "dns_arrivals_path": str(dns_arr),
                "require_live_upstream": True,
                "expected_result": "pass",
            }],
            spec_p,
            out_p,
        )
        results["scenarios"]["s3_servfail_and_loader_repair"] = {"old_pid": servfail_pid, "loader_pid": loader_pids[0]}

        # Scenario 4: Corrupted custom.conf (unloaded guard skips overwrite) -> crash -> _manage_smartdns restores last-good config atomically
        orig_custom = Path("/etc/smartdns/custom.conf").read_text(encoding="utf-8")
        bad_custom = "bogus_invalid_directive_42 foo bar\n"
        Path("/etc/smartdns/custom.conf").write_text(bad_custom, encoding="utf-8")
        now_ns = time.time_ns() + 5_000_000
        os.utime("/var/etc/smartdns/smartdns.conf", ns=(now_ns, now_ns))
        r4_guard = _run_watchdog_eval(
            repo_dir,
            'rc=0; out=$(_smartdns_config_ctl snapshot "$(_smartdns_live_identities)" "$(date +%s)" 2>&1) || rc=$?; '
            'printf "guard_rc=%s out=%s\\n" "$rc" "$out"',
            env_base,
            umask_val=args.umask,
        )
        assert "guard_rc=4" in r4_guard.stdout and "skipped_unloaded_same_proc" in r4_guard.stdout, r4_guard.stdout + r4_guard.stderr

        # Trigger real SmartDNS crash with broken config, then let a single _manage_smartdns call restore last-good and recover
        for p in _smartdns_pids_in_proc():
            os.kill(p, signal.SIGKILL)
        assert wait_for(lambda: len(_smartdns_pids_in_proc()) == 0, 4.0)
        (state_dir / "recovery-ledger.jsonl").write_text("", encoding="utf-8")
        r4_rec = _run_watchdog_eval(
            repo_dir,
            '_manage_smartdns || true; '
            'printf "ep=%s misses=%s restored_custom=%s\\n" "$_smartdns_episode_attempts" "$_smartdns_misses" "$(head -n1 /etc/smartdns/custom.conf)"',
            env_base,
            umask_val=args.umask,
        )
        assert "ep=0 misses=0" in r4_rec.stdout, r4_rec.stdout + r4_rec.stderr
        assert Path("/etc/smartdns/custom.conf").read_text(encoding="utf-8") == orig_custom
        assert bad_custom in (state_dir / "rejected-config" / "conf" / "custom.conf").read_text(encoding="utf-8")
        ledger_rows4 = [
            json.loads(line)
            for line in (state_dir / "recovery-ledger.jsonl").read_text(encoding="utf-8").splitlines()
            if line.strip()
        ]
        assert any(r.get("config_restored") is True and r.get("outcome") == "recovered" for r in ledger_rows4), ledger_rows4
        run_client_probe_batch(
            ord_ns.pid,
            repo_dir / "scripts" / "easylan_client_probe.py",
            [{
                "case_id": "s4-restored-verified",
                "plane": "dns",
                "client_role": "ordinary",
                "af": "ipv4",
                "transport": "tcp",
                "cache_mode": "cold",
                "upstream_state": "healthy",
                "predeclared_policy": "carry_via_zoro",
                "server_ip": ROUTER_LAN_V4,
                "qname": "s4-restored.smartdns.test",
                "qtype": "A",
                "expected_answer": TARGET_EXT_V4,
                "expected_resolver_exit": ZORO_EXIT_V4,
                "expected_upstream_transport": "tcp",
                "dns_arrivals_path": str(dns_arr),
                "require_live_upstream": True,
                "expected_result": "pass",
            }],
            spec_p,
            out_p,
        )
        results["scenarios"]["s4_corrupt_config_atomic_restore"] = {"rejected_quarantined": True}

        # Scenario 5: Persistent outage caps at 3 across windows, no restart loop, alert fired once, passive recovery clears latch
        (state_dir / "recovery-ledger.jsonl").write_text("", encoding="utf-8")
        (state_dir / "delivered-alerts.log").unlink(missing_ok=True)
        Path("/run/smartdns_servfail_pid").write_text("ALL\n", encoding="utf-8")
        r5 = _run_watchdog_eval(
            repo_dir,
            'rm -f "${SMARTDNS_STATE_DIR}/delivered-alerts.log"; '
            'ts=10000; date() { if [ "${1:-}" = "+%s" ]; then echo "$ts"; else command date "$@"; fi; }; '
            'for step in 1 2 3 4 5 6 7 8 9; do ts=$((ts + 10)); _manage_smartdns || true; done; '
            'mid_ep=$_smartdns_episode_attempts; mid_exh=$_smartdns_budget_exhausted; '
            'ts=$((ts + 700)); '
            'for step in 10 11 12 13; do ts=$((ts + 10)); _manage_smartdns || true; done; '
            'end_ep=$_smartdns_episode_attempts; end_exh=$_smartdns_budget_exhausted; '
            'wait; '
            'ledger_lines=$(wc -l < "${SMARTDNS_STATE_DIR}/recovery-ledger.jsonl"); '
            'alert_cnt=$(grep -c "^SmartDNS recovery budget exhausted|" "${SMARTDNS_STATE_DIR}/delivered-alerts.log" 2>/dev/null || true); '
            'case "$alert_cnt" in ""|*[!0-9]*) alert_cnt=0 ;; esac; '
            'case "$_logs" in *"Alert rate-limited"*) echo "RATE_LIMITED"; exit 1 ;; esac; '
            'rm -f /run/smartdns_servfail_pid; '
            'ts=$((ts + 10)); _manage_smartdns || true; '
            'printf "mid_ep=%s mid_exh=%s end_ep=%s end_exh=%s ledger=%s alerts=%s post_ep=%s post_exh=%s post_misses=%s\\n" '
            '"$mid_ep" "$mid_exh" "$end_ep" "$end_exh" "$ledger_lines" "$alert_cnt" '
            '"$_smartdns_episode_attempts" "$_smartdns_budget_exhausted" "$_smartdns_misses"',
            env_base,
            umask_val=args.umask,
        )
        assert (
            "mid_ep=3 mid_exh=1 end_ep=3 end_exh=1 ledger=3 alerts=1 post_ep=0 post_exh=0 post_misses=0" in r5.stdout
        ), r5.stdout + r5.stderr
        run_client_probe_batch(
            ord_ns.pid,
            repo_dir / "scripts" / "easylan_client_probe.py",
            [{
                "case_id": "s5-passive-cleared-verified",
                "plane": "dns",
                "client_role": "ordinary",
                "af": "ipv4",
                "transport": "udp",
                "cache_mode": "cold",
                "upstream_state": "healthy",
                "predeclared_policy": "carry_via_zoro",
                "server_ip": ROUTER_LAN_V4,
                "qname": "s5-passive.smartdns.test",
                "qtype": "A",
                "expected_answer": TARGET_EXT_V4,
                "expected_resolver_exit": ZORO_EXIT_V4,
                "expected_upstream_transport": "udp",
                "dns_arrivals_path": str(dns_arr),
                "require_live_upstream": True,
                "expected_result": "pass",
            }],
            spec_p,
            out_p,
        )
        results["scenarios"]["s5_persistent_cap_and_passive_recovery"] = {"ledger_attempts": 3, "alerts": 1}

        # Scenario 6: Cross-mode check (router/rule, router/global execute SmartDNS + dead-dnsmasq probes; laptop skips both)
        (state_dir / "recovery-ledger.jsonl").write_text("", encoding="utf-8")
        dm_ev_log = Path("/run/dnsmasq-events.log")
        dm_ev_log.write_text("", encoding="utf-8")
        Path("/run/smartdns_servfail_pid").write_text("ALL\n", encoding="utf-8")
        r6_laptop = _run_watchdog_eval(
            repo_dir,
            'PLATFORM=laptop; MODE=rule; '
            '_proc_alive() { [ "${1:-}" = "dnsmasq" ] && return 1; return 0; }; '
            '_run_observability_probes OK; '
            'printf "laptop_misses=%s\\n" "$_smartdns_misses"',
            env_base,
            umask_val=args.umask,
        )
        assert r6_laptop.returncode == 0 and r6_laptop.stderr == "", r6_laptop.stdout + r6_laptop.stderr
        assert "laptop_misses=0" in r6_laptop.stdout, r6_laptop.stdout + r6_laptop.stderr
        assert dm_ev_log.read_text(encoding="utf-8") == "", dm_ev_log.read_text(encoding="utf-8")

        pre_dm_pids_6 = _dnsmasq_pids()
        r6_rule = _run_watchdog_eval(
            repo_dir,
            'PLATFORM=router; MODE=rule; '
            '_proc_alive() { [ "${1:-}" = "dnsmasq" ] && return 1; return 0; }; '
            '_run_observability_probes OK; '
            'printf "rule_misses=%s logs=[%s] dm_events=[%s]\\n" '
            '"$_smartdns_misses" "$_logs" "$(cat /run/dnsmasq-events.log 2>/dev/null || true)"',
            env_base,
            umask_val=args.umask,
        )
        assert r6_rule.returncode == 0 and r6_rule.stderr == "", r6_rule.stdout + r6_rule.stderr
        assert "rule_misses=1" in r6_rule.stdout, r6_rule.stdout + r6_rule.stderr
        assert "dnsmasq was dead, restart attempted" in r6_rule.stdout, r6_rule.stdout
        assert "restart " in dm_ev_log.read_text(encoding="utf-8"), dm_ev_log.read_text(encoding="utf-8")
        post_dm_pids_6 = _dnsmasq_pids()
        assert len(post_dm_pids_6) == 1 and post_dm_pids_6 != pre_dm_pids_6, (pre_dm_pids_6, post_dm_pids_6)

        r6_global = _run_watchdog_eval(
            repo_dir,
            'PLATFORM=router; MODE=global; _run_observability_probes OK; '
            'printf "global_misses=%s\\n" "$_smartdns_misses"',
            env_base,
            umask_val=args.umask,
        )
        assert "global_misses=1" in r6_global.stdout, r6_global.stdout + r6_global.stderr
        Path("/run/smartdns_servfail_pid").unlink(missing_ok=True)
        results["scenarios"]["s6_cross_mode"] = {
            "laptop": "skipped",
            "router_global": "active",
            "router_rule": "active",
            "session_mode": args.session_mode or "surflare",
        }

        report = {"status": "PASS", "consumer_dir": args.consumer_dir or "base_repo", "umask": f"{args.umask:03o}", **results}
        print(json.dumps(report, indent=2, sort_keys=True))
        if args.out_json:
            Path(args.out_json).write_text(json.dumps(report, indent=2, sort_keys=True) + "\n", encoding="utf-8")
        return 0
    finally:
        for p in _smartdns_pids_in_proc() + _dnsmasq_pids():
            try:
                os.kill(p, signal.SIGKILL)
            except OSError:
                pass
        for proc in reversed(stack):
            if proc.poll() is None:
                proc.terminate()
                try:
                    proc.wait(timeout=1.5)
                except subprocess.TimeoutExpired:
                    proc.kill()


def _probe_restore_and_dnsmasq_behavior(watchdog_file: Path) -> bool:
    """Self-contained check used by sr8/sr10/sr12 injections on disposable watchdog copies."""
    with tempfile.TemporaryDirectory() as tmp:
        td = Path(tmp)
        state = td / "state"
        conf_dir = td / "etc_smartdns"
        conf_dir.mkdir(parents=True, exist_ok=True)
        uci = td / "etc_config_smartdns"
        rend = td / "var_smartdns.conf"
        uci.write_text("config smartdns\n\toption enabled '1'\n\toption port '6053'\n", encoding="utf-8")
        (conf_dir / "custom.conf").write_text("# good\n", encoding="utf-8")
        rend.write_text("bind [::]:6053\n", encoding="utf-8")
        now_ns = time.time_ns() + 2_000_000
        os.utime(rend, ns=(now_ns, now_ns))

        spawned_pids_f = td / "spawned.pids"
        sleeper = subprocess.Popen(["/bin/sleep", "60"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        spawned_pids_f.write_text(f"{sleeper.pid}\n", encoding="utf-8")
        try:
            init_smartdns = td / "init_smartdns.sh"
            init_dnsmasq = td / "init_dnsmasq.sh"
            dm_log = td / "dm.log"
            fail_probe = td / "fail_probe"
            proc_root = td / "proc"
            pdir = proc_root / str(sleeper.pid)
            pdir.mkdir(parents=True, exist_ok=True)
            (pdir / "cmdline").write_bytes(b"/usr/sbin/smartdns\x00-f\x00-c\x00" + str(rend).encode() + b"\x00")
            (pdir / "stat").write_text(Path(f"/proc/{sleeper.pid}/stat").read_text())

            init_smartdns.write_text(
                "#!/bin/sh\n"
                "umask 022\n"
                'if [ "${1:-}" = "stop" ]; then\n'
                f'  rm -rf "{proc_root}"/*\n'
                "  exit 0\n"
                "fi\n"
                f'rm -rf "{proc_root}"/*\n'
                '/bin/sleep 60 </dev/null >/dev/null 2>&1 &\n'
                'np=$!\n'
                f'echo "$np" >> "{spawned_pids_f}"\n'
                f'mkdir -p "{proc_root}/$np"\n'
                f'chmod 0755 "{proc_root}/$np"\n'
                f'printf "/usr/sbin/smartdns\\0-f\\0-c\\0%s\\0" "{rend}" > "{proc_root}/$np/cmdline"\n'
                f'cat "/proc/$np/stat" > "{proc_root}/$np/stat"\n'
                f'if grep -q "enabled \'1\'" "{uci}"; then\n'
                f'  rm -f "{fail_probe}"\n'
                f'  echo ok > "{td / "sd.log"}"\n'
                "else\n"
                f'  touch "{fail_probe}"\n'
                "fi\n",
                encoding="utf-8",
            )
            init_dnsmasq.write_text(f'#!/bin/sh\necho "$1" >> "{dm_log}"\n', encoding="utf-8")
            init_smartdns.chmod(0o755)
            init_dnsmasq.chmod(0o755)

            post_source_env = f"""
PLATFORM=router
_proc_alive() {{ return 0; }}
_pids_by_comm() {{ :; }}
nft() {{ return 0; }}
log() {{ :; }}
_send_alert() {{ :; }}
OBS_HEARTBEAT_EVERY=20
_obs_run_count=0
_alert_last_ts=0
_SMARTDNS_RECOVERY_TIMES=""
_smartdns_episode_attempts=0
_smartdns_budget_exhausted=0
_SMARTDNS_LAST_SIGKILL=0
_SMARTDNS_LAST_DNSMASQ_OK=0
_SMARTDNS_LAST_POST_IDS=""
_SMARTDNS_LAST_POST_RC=1
_SMARTDNS_USED_DOMESTIC_FB=0
SMARTDNS_PORT=6053
SMARTDNS_PROBE_DOMAIN=example.com
SMARTDNS_INIT_SCRIPT='{init_smartdns}'
DNSMASQ_INIT_SCRIPT='{init_dnsmasq}'
SMARTDNS_UCI_CONF='{uci}'
SMARTDNS_CONF_DIR='{conf_dir}'
SMARTDNS_RENDERED_CONF='{rend}'
SMARTDNS_CACHE_FILES='{td / "sd.cache"}'
SMARTDNS_STATE_DIR='{state}'
SMARTDNS_PROC_ROOT='{proc_root}'
SMARTDNS_MISS_THRESHOLD=2
SMARTDNS_SETTLE_TRIES=2
SMARTDNS_SETTLE_SLEEP=0.05
SMARTDNS_SETTLE_MAX_S=2
"""

            script = f"""
set -u
_SOURCE_ONLY=1
PLATFORM=router
. {watchdog_file}
{post_source_env}
_smartdns_misses=1
_smartdns_config_ctl snapshot "$(_smartdns_live_identities)" 10000 >/dev/null
printf 'broken' > '{uci}'
_smartdns_probe() {{
	[ "${{3:-}}" = "--validate" ] && return 0
	if [ -f '{fail_probe}' ]; then return 2; fi
	return 0
}}
touch '{fail_probe}'
_manage_smartdns
rc=$?
[ "$rc" -eq 0 ] || exit 10
restored=$(cat '{uci}')
dm=$(cat '{dm_log}' 2>/dev/null || true)
sd=$(cat '{td / "sd.log"}' 2>/dev/null || true)
case "$restored" in *"enabled '1'"*) ;; *) exit 11;; esac
case "$dm" in *restart*) ;; *) exit 12;; esac
[ "${{_SMARTDNS_LAST_DNSMASQ_OK:-0}}" -eq 1 ] || exit 14
[ "$sd" = "ok" ] || exit 13
"""
            res1 = subprocess.run(["bash", "-c", script], capture_output=True, text=True, timeout=20)
            if res1.returncode != 0:
                return False

            # Also test sr12 cleanly via _run_observability_probes wiring behavior
            script_obs = f"""
set -u
_SOURCE_ONLY=1
PLATFORM=router
. {watchdog_file}
{post_source_env}
_smartdns_misses=0
_smartdns_probe() {{ [ "${{3:-}}" = "--validate" ] && return 0; return 2; }}
_run_observability_probes
[ "$_smartdns_misses" -eq 1 ]
"""
            res2 = subprocess.run(["bash", "-c", script_obs], capture_output=True, text=True, timeout=15)
            return res2.returncode == 0
        finally:
            for line in spawned_pids_f.read_text(encoding="utf-8").splitlines():
                if line.strip().isdigit():
                    try:
                        os.kill(int(line.strip()), signal.SIGKILL)
                    except OSError:
                        pass
            try:
                sleeper.wait(timeout=1)
            except Exception:
                pass


def run_bug_injections(out_dir: Path) -> dict[str, Any]:
    """Run all 26 fix-site bug injections against disposable copies of surflare_watchdog.sh."""
    base_src = WATCHDOG_PATH.read_text(encoding="utf-8")
    specs = [
        ("sr1", "Skip live DNS probe in _manage_smartdns",
         '_smartdns_probe_with_fallback "$_vpn_health" || _probe_rc=$?',
         ":",
         "unit", "test_hung_process_ignoring_sigterm_escalates_to_verified_sigkill"),
        ("sr2", "Drop nightly ld-linux loader match in _smartdns_live_identities",
         "ld-linux*.so* | ld-musl*.so* | libc.so*)",
         "disabled_ld_so_match)",
         "unit", "test_live_identities_separation_and_stat_edge_cases"),
        ("sr3", "Drop episode attempt increment in _manage_smartdns",
         "_smartdns_episode_attempts=$((${_smartdns_episode_attempts:-0} + 1))",
         ":",
         "unit", "test_persistent_fault_caps_at_3_and_never_loops_even_across_windows"),
        ("sr4", "Disable episode+window cap guard in _manage_smartdns",
         'if [ "${_smartdns_episode_attempts:-0}" -ge "$_rec_max" ] || [ "$_win_count" -ge "$_rec_max" ]; then',
         "if false; then",
         "unit", "test_persistent_fault_caps_at_3_and_never_loops_even_across_windows"),
        ("sr5", "Drop window timestamp append in _manage_smartdns",
         '_SMARTDNS_RECOVERY_TIMES="${_SMARTDNS_RECOVERY_TIMES:+$_SMARTDNS_RECOVERY_TIMES }$_now"',
         ":",
         "unit", "test_flapping_budget_and_ntp_backward_clock_clamp"),
        ("sr6", "Drop SIGKILL escalation on hung PID",
         'kill -KILL "$_old_pid" 2>/dev/null || true',
         ":",
         "unit", "test_hung_process_ignoring_sigterm_escalates_to_verified_sigkill"),
        ("sr7", "Bypass PID+start_ticks identity comparison",
         'if [ "$_entry" = "${_target_pid}:${_expected_ticks}" ]; then',
         "if true; then",
         "unit", "test_live_identities_separation_and_stat_edge_cases"),
        ("sr8", "Disable automatic config restore before retry",
         "if _smartdns_config_ctl restore >/dev/null 2>&1; then",
         "if false; then",
         "behav", ""),
        ("sr9", "Disable unloaded same-PID config overwrite guard",
         'if existing_meta.get("verified_proc") == proc_tokens and digest != existing_meta.get("digest"):',
         "if False:",
         "unit", "test_config_ctl_guards_corrupt_tar_umask0177_and_atomic_restore"),
        ("sr10", "Disable dnsmasq restart flush during SmartDNS recovery",
         'if timeout -k 2 "$_dm_to" "$_dnsmasq_s" restart </dev/null >/dev/null 2>&1 9>&- 200>&-; then',
         "if true; then",
         "behav", ""),
        ("sr11", "Skip SmartDNS init start in _smartdns_bounce_and_flush",
         'timeout -k 2 "$_init_to" "$_init_s" start </dev/null >/dev/null 2>&1 9>&- 200>&- || true',
         ":",
         "unit", "test_single_miss_absorbs_jitter_then_second_miss_recovers_and_closes_fds"),
        ("sr12", "Drop _manage_smartdns call from _run_observability_probes",
         '\t\t_manage_smartdns "$_vpn_health" || true',
         "\t\t:",
         "behav", ""),
        ("sr13", "Skip answer-owner graph verification in _smartdns_probe",
         "for _ in range(answers):",
         "for _ in range(0):",
         "unit", "test_answer_owners_must_resolve_the_queried_name"),
        ("sr14", "Drop SmartDNS budget-exhausted alert on final episode retry",
         '\t\t_smartdns_exhausted_alert "${_fault_reason}; attempt ${_smartdns_episode_attempts}/${_rec_max} failed (post_rc=${_post_rc})"',
         "\t\t:",
         "unit", "test_persistent_fault_caps_at_3_and_never_loops_even_across_windows"),
        ("sr15", "Drop dead dnsmasq restart in _run_observability_probes",
         '\t\t\tif [ -x "$_dnsmasq_s" ]; then\n'
         '\t\t\t\ttimeout -k 2 "$_dm_to" "$_dnsmasq_s" restart </dev/null >/dev/null 2>&1 9>&- 200>&- || true\n'
         '\t\t\tfi\n'
         '\t\t\tlog "dnsmasq was dead, restart attempted"',
         '\t\t\tlog "dnsmasq was dead, restart attempted"',
         "unit", "test_dead_dnsmasq_restart_and_post_reconnect_dns_flush_wiring"),
        ("sr16", "Disable POST_RECONNECT_DNS_FLUSH router guard",
         'if [ "$POST_RECONNECT_DNS_FLUSH" -eq 1 ] && [ "$PLATFORM" = "router" ]; then',
         "if false; then",
         "unit", "test_dead_dnsmasq_restart_and_post_reconnect_dns_flush_wiring"),
        ("sr17", "Bypass domestic fallback when VPN tunnel is down or times out",
         "LOCAL_FAIL | TCP_BLOCK | CN | PROXY_BROKEN | timeout)",
         "NEVER_MATCH_TUNNEL_STATE)",
         "unit", "test_vpn_outage_skips_restart_when_domestic_anchor_resolves_and_defaults_baidu"),
        ("sr18", "Drop post-stop persistent cache purge before SmartDNS start",
         "\t_smartdns_purge_caches\n\t_ensure_smartdns_loader_fix",
         "\t_ensure_smartdns_loader_fix",
         "unit", "test_single_miss_absorbs_jitter_then_second_miss_recovers_and_closes_fds"),
        ("sr19", "Allow refused port-53 or invalid-domain config into full recovery",
         'if ! _smartdns_probe "${SMARTDNS_PORT:-6053}" "${SMARTDNS_PROBE_DOMAIN:-baidu.com}" --validate >/dev/null 2>&1; then',
         "if false; then",
         "unit", "test_refuses_port_53_and_invalid_targets"),
        ("sr20", "Use hardcoded 86400 instead of _supp on missing/skewed alert stamp",
         '[ "$_age" -lt 0 ] && _age="$_supp"',
         '[ "$_age" -lt 0 ] && _age=86400',
         "unit", "test_exhausted_alert_cooldown_expiry_and_backward_clock"),
        ("sr21", "Drop _vpn_health argument when bouncing crashed SmartDNS during tunnel outage",
         '\tif _smartdns_bounce_and_flush "$_vpn_health"; then\n\t\t_bounce_ok=1',
         '\tif _smartdns_bounce_and_flush; then\n\t\t_bounce_ok=1',
         "unit", "test_vpn_outage_skips_restart_when_domestic_anchor_resolves_and_defaults_baidu"),
        ("sr22", "Allow live domestic-fallback path to overwrite last-good config snapshot",
         '\t\tif [ "${_SMARTDNS_USED_DOMESTIC_FB:-0}" -eq 0 ]; then\n\t\t\t_smartdns_config_ctl snapshot "$_cur_ids" "$_now" >/dev/null 2>&1 || true',
         '\t\tif true; then\n\t\t\t_smartdns_config_ctl snapshot "$_cur_ids" "$_now" >/dev/null 2>&1 || true',
         "unit", "test_vpn_outage_skips_restart_when_domestic_anchor_resolves_and_defaults_baidu"),
        ("sr23", "Allow post-recovery domestic-fallback path to overwrite last-good config snapshot",
         '\t\tif [ "${_SMARTDNS_USED_DOMESTIC_FB:-0}" -eq 0 ]; then\n\t\t\t_smartdns_config_ctl snapshot "$_post_ids" "$_now" >/dev/null 2>&1 || true',
         '\t\tif true; then\n\t\t\t_smartdns_config_ctl snapshot "$_post_ids" "$_now" >/dev/null 2>&1 || true',
         "unit", "test_vpn_outage_skips_restart_when_domestic_anchor_resolves_and_defaults_baidu"),
        ("sr24", "Drop _vpn_health argument on post-restore bounce during tunnel outage",
         '\t\t\tif _smartdns_bounce_and_flush "$_vpn_health"; then',
         '\t\t\tif _smartdns_bounce_and_flush; then',
         "unit", "test_vpn_outage_skips_restart_when_domestic_anchor_resolves_and_defaults_baidu"),
        ("sr25", "Drop SmartDNS budget-exhausted alert on sliding-window budget check",
         '\t\t_smartdns_exhausted_alert "${_fault_reason}; episode=${_smartdns_episode_attempts:-0}/${_rec_max} window=${_win_count}/${_rec_max}"',
         "\t\t:",
         "unit", "test_flapping_budget_and_ntp_backward_clock_clamp"),
        ("sr26", "Reject unquoted UCI option values followed by inline comments in check_preflight",
         'r"^option\\s+(enabled|port)\\s+(?:\'([^\']*)\'|\\"([^\\"]*)\\"|([^\\s#]+))(?:\\s*(?:#.*)?$)"',
         'r"^option\\s+(enabled|port)\\s+(?:\'([^\']*)\'|\\"([^\\"]*)\\"|([^\\s#]+))(?:\\s*$)"',
         "unit", "test_config_ctl_preflight_tar_safety_status_utf8_and_tmp_cleanup"),
    ]

    assert _probe_restore_and_dnsmasq_behavior(WATCHDOG_PATH), "baseline behavioral check failed"
    rows = []
    with tempfile.TemporaryDirectory() as tmp:
        td = Path(tmp)
        for inj_id, desc, target, repl, mode, test_name in specs:
            cnt = base_src.count(target)
            if cnt != 1:
                raise RuntimeError(f"injection {inj_id} expected count=1, got {cnt}")
            mut_p = td / f"watchdog_{inj_id}.sh"
            mut_p.write_text(base_src.replace(target, repl, 1), encoding="utf-8")
            if mode == "unit":
                env = dict(os.environ, SMARTDNS_WATCHDOG=str(mut_p))
                res = subprocess.run(
                    ["/usr/bin/python3", "-I", "-B", str(ROOT / "tests" / "test_smartdns_recovery.py"), f"SmartDNSRecoveryTests.{test_name}"],
                    capture_output=True,
                    text=True,
                    env=env,
                    timeout=25,
                )
                killed = res.returncode != 0
            else:
                killed = not _probe_restore_and_dnsmasq_behavior(mut_p)
            rows.append({"id": inj_id, "desc": desc, "count": cnt, "killed": killed})
            if not killed:
                raise AssertionError(f"bug injection survived: {inj_id} ({desc})")

    report = {"status": "PASS", "killed": len(rows), "total": len(specs), "injections": rows}
    out_p = out_dir / "smartdns-injections.json"
    out_p.write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    return report


def run_bwrap_lab(args: argparse.Namespace) -> dict[str, Any]:
    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    build_dir = out_dir / "build"
    build_dir.mkdir(parents=True, exist_ok=True)

    c_src = build_dir / "smartdns.c"
    c_bin = build_dir / "smartdns.bin"
    c_src.write_text(SMARTDNS_C_SOURCE, encoding="utf-8")
    cmd("/usr/bin/gcc", "-O2", "-Wall", "-Wextra", str(c_src), "-o", str(c_bin))

    repo_mount = ROOT
    if args.consumer_dir:
        repo_mount = prepare_consumer_repo(Path(args.consumer_dir).resolve(), out_dir / "consumer_repo")

    overlay_bin = out_dir / "overlay_usr_bin"
    overlay_bin.mkdir(parents=True, exist_ok=True)
    for entry in Path("/usr/bin").iterdir():
        dst = overlay_bin / entry.name
        if entry.name in ("smartdns", "uci") or dst.exists() or dst.is_symlink():
            continue
        dst.symlink_to(f"/host_usr_bin/{entry.name}")
    sd_overlay = overlay_bin / "smartdns"
    if sd_overlay.is_symlink() or sd_overlay.exists():
        sd_overlay.unlink()
    sd_overlay.symlink_to("/usr/local/lib/smartdns/run-smartdns")
    (overlay_bin / "uci").write_text(UCI_CLI_PY, encoding="utf-8")
    (overlay_bin / "uci").chmod(0o755)

    overlay_lib = out_dir / "overlay_lib"
    overlay_lib.mkdir(parents=True, exist_ok=True)
    for entry in Path("/usr/lib").iterdir():
        dst = overlay_lib / entry.name
        if entry.name in ("ld-musl-x86_64.so.1", "functions.sh") or dst.exists() or dst.is_symlink():
            continue
        dst.symlink_to(f"/host_usr_lib/{entry.name}")
    shutil.copy2(c_bin, overlay_lib / "ld-musl-x86_64.so.1")
    (overlay_lib / "ld-musl-x86_64.so.1").chmod(0o755)
    (overlay_lib / "functions.sh").write_text(LIB_FUNCTIONS_SH, encoding="utf-8")

    out_json = out_dir / f"lab-report-umask-{args.umask:03o}.json"
    bwrap_cmd = [
        "/usr/bin/bwrap",
        "--unshare-user", "--uid", "0", "--gid", "0",
        "--cap-add", "ALL",
        "--unshare-net", "--unshare-pid",
        "--die-with-parent",
        "--ro-bind", "/usr", "/usr",
        "--ro-bind", "/usr/bin", "/host_usr_bin",
        "--ro-bind", "/usr/lib", "/host_usr_lib",
        "--ro-bind", str(overlay_bin), "/usr/bin",
        "--ro-bind", str(overlay_lib), "/lib",
        "--symlink", "usr/bin", "/bin",
        "--symlink", "usr/lib64", "/lib64",
        "--tmpfs", "/etc",
        "--tmpfs", "/var",
        "--tmpfs", "/run",
        "--tmpfs", "/tmp",
        "--tmpfs", "/usr/local",
        "--ro-bind", str(repo_mount), "/repo",
        "--ro-bind", str(c_bin), "/c_smartdns_bin",
        "--ro-bind", str(Path(args.xray_bin).resolve()), "/xray_bin",
        "--proc", "/proc",
        "--dev", "/dev",
        "/usr/bin/python3", "-I", "-B", f"/repo/tests/{Path(__file__).name}",
        "--inner",
        "--xray-bin", "/xray_bin",
        "--smartdns-bin", "/c_smartdns_bin",
        "--out-dir", "/tmp/out",
        "--out-json", "/tmp/report.json",
        "--umask", f"{args.umask:03o}",
    ]
    if args.consumer_dir:
        bwrap_cmd.extend(["--consumer-dir", args.consumer_dir])
    if args.session_mode:
        bwrap_cmd.extend(["--session-mode", args.session_mode])

    proc = subprocess.run(bwrap_cmd, text=True, capture_output=True, timeout=180)
    if proc.returncode != 0:
        raise RuntimeError(f"bwrap lab failed ({proc.returncode}):\nSTDOUT:\n{proc.stdout}\nSTDERR:\n{proc.stderr}")
    data = json.loads(proc.stdout)
    out_json.write_text(json.dumps(data, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    return data


def _parse_umask(s: str) -> int:
    return int(s, 8)


def main() -> int:
    p = argparse.ArgumentParser(description="SmartDNS recovery multi-namespace lab")
    p.add_argument("--all", action="store_true")
    p.add_argument("--lab", action="store_true")
    p.add_argument("--injections", action="store_true")
    p.add_argument("--inner", action="store_true")
    p.add_argument("--witness", action="store_true")
    p.add_argument("--xray-bin", default="xray")
    p.add_argument("--smartdns-bin", default="")
    p.add_argument("--consumer-dir", default="")
    p.add_argument("--session-mode", default="")
    p.add_argument("--umask", type=_parse_umask, default=0o022)
    p.add_argument("--out-dir", default="/tmp")
    p.add_argument("--out-json", default="")
    args = p.parse_args()

    if args.witness:
        run_witness_server(Path(args.out_dir))
        return 0
    if args.inner:
        return _inner_orchestrator(args)

    out_dir = Path(args.out_dir)
    out_dir.mkdir(parents=True, exist_ok=True)
    summary: dict[str, Any] = {}
    if args.all or args.lab:
        summary["lab"] = run_bwrap_lab(args)
    if args.all or args.injections:
        summary["injections"] = run_bug_injections(out_dir)
    print(json.dumps(summary, indent=2, sort_keys=True))
    return 0


if __name__ == "__main__":
    sys.exit(main())
