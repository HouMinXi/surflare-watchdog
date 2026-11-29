#!/usr/bin/env python3
"""Offline multi-netns lab and sibling merge verifier for the range writer.

Modes:
  --repro-and-fix  Inside unshare -Urn + 3 namespaces (client / router / wan),
                   run a clean-room C concurrent netlink writer faithfully
                   matching SmartDNS 168782f (unlocked nftset_fd, no nlmsg_seq,
                   .255/:xxff single-byte overflow), reproduce the pre-fix
                   interval blackhole, verify the repo's flags-timeout templates
                   and killswitch heredoc across data-plane + live migration.
  --merge-check    Verify 0-conflict merge of the range writer with the release
                   contract, client monitoring, SmartDNS recovery and first-fault
                   work, and a 5-way integration tree using isolated
                   temporary git objects (zero mutations to any repo/worktree).
"""
import argparse
import ctypes
import hashlib
import json
import os
import pathlib
import re
import shutil
import socket
import struct
import subprocess
import sys
import tempfile
import threading

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
DNS_CACHE_SETS_V4 = ("cn_domain_ips", "gmail_smtp", "surflare_control")
DNS_CACHE_SETS_V6 = ("cn6_domain_ips", "gmail_smtp6")
ALL_DNS_CACHE_SETS = DNS_CACHE_SETS_V4 + DNS_CACHE_SETS_V6

# Clean-room C concurrent netlink producer replicating SmartDNS 168782f nftset.c:
# - single unlocked static int nftset_fd shared across threads
# - _nftset_socket_request drains pending replies with MSG_DONTWAIT, sends with
#   NLM_F_ACK and time(NULL) nlmsg_seq without filtering replies by thread/seq
# - _nftset_get_flags failure or unexpected NEWSETELEM clears addr_end -> orphan
#   start element on interval-typed sets -> kernel rbtree merges into wide span
# - _nftset_process_setflags single-byte increment rejects .255 and :xxff
SMARTDNS_NETLINK_C = r"""
#define _GNU_SOURCE
#include <arpa/inet.h>
#include <errno.h>
#include <linux/netlink.h>
#include <linux/rtnetlink.h>
#include <linux/netfilter.h>
#include <linux/netfilter/nf_tables.h>
#include <linux/netfilter/nfnetlink.h>
#include <poll.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <time.h>
#include <unistd.h>

#define PAYLOAD_MAX 2048
#ifndef NFTA_DATA_VALUE
#define NFTA_DATA_VALUE 1
#endif

static int nftset_fd = -1;

struct nlmsgreq {
    struct nlmsghdr h;
    struct nfgenmsg m;
};

static int addattr(struct nlmsghdr *n, int maxlen, uint16_t type, const void *data, uint16_t alen) {
    int len = RTA_LENGTH(alen);
    if ((int)(NLMSG_ALIGN(n->nlmsg_len) + RTA_ALIGN(len)) > maxlen) {
        return -1;
    }
    struct rtattr *rta = (struct rtattr *)(((char *)n) + NLMSG_ALIGN(n->nlmsg_len));
    rta->rta_type = type;
    rta->rta_len = len;
    if (data && alen > 0) {
        memcpy(RTA_DATA(rta), data, alen);
    }
    n->nlmsg_len = NLMSG_ALIGN(n->nlmsg_len) + RTA_ALIGN(len);
    return 0;
}

static int addattr_str(struct nlmsghdr *n, int maxlen, uint16_t type, const char *s) {
    return addattr(n, maxlen, type, s, (uint16_t)(strlen(s) + 1));
}

static int addattr_u32(struct nlmsghdr *n, int maxlen, uint16_t type, uint32_t v) {
    return addattr(n, maxlen, type, &v, sizeof(v));
}

static struct rtattr *nest_start(struct nlmsghdr *n, int maxlen, uint16_t type) {
    struct rtattr *nest = (struct rtattr *)(((char *)n) + NLMSG_ALIGN(n->nlmsg_len));
    if (addattr(n, maxlen, type, NULL, 0) < 0) {
        return NULL;
    }
    return nest;
}

static void nest_end(struct nlmsghdr *n, struct rtattr *nest) {
    nest->rta_len = (unsigned short)((char *)n + NLMSG_ALIGN(n->nlmsg_len) - (char *)nest);
}

static int sock_init(void) {
    if (nftset_fd >= 0) {
        return 0;
    }
    int fd = socket(AF_NETLINK, SOCK_DGRAM | SOCK_CLOEXEC | SOCK_NONBLOCK, NETLINK_NETFILTER);
    if (fd < 0) {
        return -1;
    }
    struct sockaddr_nl addr;
    memset(&addr, 0, sizeof(addr));
    addr.nl_family = AF_NETLINK;
    if (bind(fd, (struct sockaddr *)&addr, sizeof(addr)) < 0) {
        close(fd);
        return -1;
    }
    nftset_fd = fd;
    return 0;
}

static int sock_req(void *msg, int msg_len, void *ret_msg, int ret_max) {
    if (sock_init() != 0) {
        return -1;
    }
    for (;;) {
        uint8_t sink[1024];
        if (recv(nftset_fd, sink, sizeof(sink), MSG_DONTWAIT) < 0) {
            break;
        }
    }
    for (int tries = 0; tries < 3; tries++) {
        if (send(nftset_fd, msg, (size_t)msg_len, 0) == msg_len) {
            break;
        }
        if (tries == 2) {
            return -1;
        }
        usleep(100);
    }
    if (!ret_msg || ret_max <= 0) {
        return 0;
    }
    struct pollfd pfd = { .fd = nftset_fd, .events = POLLIN, .revents = 0 };
    if (poll(&pfd, 1, 100) <= 0 || !(pfd.revents & POLLIN)) {
        return -1;
    }
    memset(ret_msg, 0, (size_t)ret_max);
    int len = 0, got = 0;
    for (;;) {
        int r = (int)recv(nftset_fd, (uint8_t *)ret_msg + len, (size_t)(ret_max - len), 0);
        if (r < 0) {
            if (errno == EAGAIN && got) {
                break;
            }
            return -1;
        }
        got = 1;
        len += r;
        if (len >= ret_max) {
            break;
        }
        struct nlmsghdr *nlh = (struct nlmsghdr *)ret_msg;
        if (nlh->nlmsg_type == NLMSG_ERROR) {
            struct nlmsgerr *err = (struct nlmsgerr *)NLMSG_DATA(nlh);
            if (err->error != 0) {
                errno = -err->error;
                return -1;
            }
            continue;
        }
        if (nlh->nlmsg_type == ((NFNL_SUBSYS_NFTABLES << 8) | NFT_MSG_NEWSETELEM)) {
            break;
        }
        if (nlh->nlmsg_type == ((NFNL_SUBSYS_NFTABLES << 8) | NFT_MSG_GETSETELEM)) {
            continue;
        }
        if ((nlh->nlmsg_type & (NFNL_SUBSYS_NFTABLES << 8)) && (nlh->nlmsg_type & NLMSG_DONE)) {
            break;
        }
        return -1;
    }
    return 0;
}

static int get_set_flags(int family, const char *table, const char *setname, uint32_t *flags) {
    uint8_t buf[PAYLOAD_MAX], res[PAYLOAD_MAX];
    memset(buf, 0, sizeof(buf));
    struct nlmsgreq *req = (struct nlmsgreq *)buf;
    req->h.nlmsg_len = NLMSG_LENGTH(sizeof(struct nfgenmsg));
    req->h.nlmsg_flags = NLM_F_REQUEST | NLM_F_ACK;
    req->h.nlmsg_type = (NFNL_SUBSYS_NFTABLES << 8) | NFT_MSG_GETSET;
    req->h.nlmsg_seq = (uint32_t)time(NULL);
    req->m.nfgen_family = (uint8_t)family;
    req->m.res_id = htons(NFNL_SUBSYS_NFTABLES);
    addattr_str(&req->h, PAYLOAD_MAX, NFTA_SET_ELEM_LIST_SET, setname);
    addattr_str(&req->h, PAYLOAD_MAX, NFTA_SET_ELEM_LIST_TABLE, table);
    if (sock_req(buf, (int)req->h.nlmsg_len, res, sizeof(res)) < 0) {
        return -1;
    }
    struct nlmsghdr *nlh = (struct nlmsghdr *)res;
    struct nfgenmsg *nfmsg = (struct nfgenmsg *)NLMSG_DATA(nlh);
    struct nfattr *nfa = (struct nfattr *)NFM_NFA(nfmsg);
    int attrlen = (int)nlh->nlmsg_len - (int)NLMSG_LENGTH(sizeof(*nfmsg));
    *flags = 0;
    for (; NFA_OK(nfa, attrlen); nfa = NFA_NEXT(nfa, attrlen)) {
        if (nfa->nfa_type == NFTA_SET_FLAGS) {
            *flags = ntohl(*(uint32_t *)NFA_DATA(nfa));
            break;
        }
    }
    return 0;
}

static int test_ip_exists(int family, const char *table, const char *setname, const uint8_t *addr, int alen) {
    uint8_t buf[PAYLOAD_MAX], res[PAYLOAD_MAX];
    memset(buf, 0, sizeof(buf));
    struct nlmsgreq *req = (struct nlmsgreq *)buf;
    req->h.nlmsg_len = NLMSG_LENGTH(sizeof(struct nfgenmsg));
    req->h.nlmsg_flags = NLM_F_REQUEST;
    req->h.nlmsg_type = (NFNL_SUBSYS_NFTABLES << 8) | NFT_MSG_GETSETELEM;
    req->h.nlmsg_seq = (uint32_t)time(NULL);
    req->m.nfgen_family = (uint8_t)family;
    req->m.res_id = htons(NFNL_SUBSYS_NFTABLES);
    addattr_str(&req->h, PAYLOAD_MAX, NFTA_SET_ELEM_LIST_TABLE, table);
    addattr_str(&req->h, PAYLOAD_MAX, NFTA_SET_ELEM_LIST_SET, setname);
    struct rtattr *nl = nest_start(&req->h, PAYLOAD_MAX, NLA_F_NESTED | NFTA_SET_ELEM_LIST_ELEMENTS);
    struct rtattr *ne = nest_start(&req->h, PAYLOAD_MAX, NLA_F_NESTED | NFTA_LIST_ELEM);
    struct rtattr *nk = nest_start(&req->h, PAYLOAD_MAX, NLA_F_NESTED | NFTA_SET_ELEM_KEY);
    addattr(&req->h, PAYLOAD_MAX, NFTA_DATA_VALUE, addr, (uint16_t)alen);
    nest_end(&req->h, nk);
    nest_end(&req->h, ne);
    nest_end(&req->h, nl);
    if (sock_req(buf, (int)req->h.nlmsg_len, res, sizeof(res)) < 0) {
        if (errno == ENOENT) {
            return 0;
        }
        return (errno == EAGAIN || errno == EWOULDBLOCK) ? 1 : 0;
    }
    return 1;
}

static int smartdns_nftset_add(const char *table, const char *setname, const uint8_t *addr, int alen, uint64_t timeout_s) {
    int family = NFPROTO_INET;
    if (test_ip_exists(family, table, setname, addr, alen)) {
        return 0;
    }
    uint8_t end_buf[16] = {0};
    const uint8_t *end_ptr = end_buf;
    int end_len = 0;
    uint32_t flags = 0;
    if (get_set_flags(family, table, setname, &flags) == 0) {
        if (flags & NFT_SET_INTERVAL) {
            if (alen == 4) {
                memcpy(end_buf, addr, 4);
                end_buf[3] = (uint8_t)(addr[3] + 1);
                if (end_buf[3] == 0) {
                    return -1;
                }
                end_len = 4;
            } else {
                memcpy(end_buf, addr, 16);
                end_buf[15] = (uint8_t)(addr[15] + 1);
                if (end_buf[15] == 0) {
                    return -1;
                }
                end_len = 16;
            }
        } else {
            end_ptr = NULL;
        }
    } else {
        end_ptr = NULL;
    }

    uint8_t buf[PAYLOAD_MAX];
    memset(buf, 0, sizeof(buf));
    uint8_t *p = buf;
    struct nlmsgreq *b = (struct nlmsgreq *)p;
    b->h.nlmsg_len = NLMSG_LENGTH(sizeof(struct nfgenmsg));
    b->h.nlmsg_flags = NLM_F_REQUEST;
    b->h.nlmsg_type = NFNL_MSG_BATCH_BEGIN;
    b->m.res_id = htons(NFNL_SUBSYS_NFTABLES);
    p += b->h.nlmsg_len;

    struct nlmsgreq *m = (struct nlmsgreq *)p;
    m->h.nlmsg_len = NLMSG_LENGTH(sizeof(struct nfgenmsg));
    m->h.nlmsg_flags = NLM_F_REQUEST | NLM_F_CREATE | NLM_F_ACK;
    m->h.nlmsg_type = (NFNL_SUBSYS_NFTABLES << 8) | NFT_MSG_NEWSETELEM;
    m->h.nlmsg_seq = (uint32_t)time(NULL);
    m->m.nfgen_family = (uint8_t)family;
    m->m.res_id = htons(NFNL_SUBSYS_NFTABLES);
    addattr_str(&m->h, PAYLOAD_MAX - (int)(p - buf), NFTA_SET_ELEM_LIST_TABLE, table);
    addattr_str(&m->h, PAYLOAD_MAX - (int)(p - buf), NFTA_SET_ELEM_LIST_SET, setname);
    struct rtattr *nl = nest_start(&m->h, PAYLOAD_MAX - (int)(p - buf), NLA_F_NESTED | NFTA_SET_ELEM_LIST_ELEMENTS);
    struct rtattr *ne = nest_start(&m->h, PAYLOAD_MAX - (int)(p - buf), NLA_F_NESTED | NFTA_LIST_ELEM);
    struct rtattr *nk = nest_start(&m->h, PAYLOAD_MAX - (int)(p - buf), NLA_F_NESTED | NFTA_SET_ELEM_KEY);
    addattr(&m->h, PAYLOAD_MAX - (int)(p - buf), NFTA_DATA_VALUE, addr, (uint16_t)alen);
    nest_end(&m->h, nk);
    if (timeout_s > 0 && (flags & NFT_SET_TIMEOUT)) {
        uint64_t ms = htobe64(timeout_s * 1000ULL);
        addattr(&m->h, PAYLOAD_MAX - (int)(p - buf), NFTA_SET_ELEM_TIMEOUT, &ms, sizeof(ms));
    }
    nest_end(&m->h, ne);
    if (end_ptr && end_len > 0) {
        struct rtattr *ni = nest_start(&m->h, PAYLOAD_MAX - (int)(p - buf), NLA_F_NESTED | NFTA_LIST_ELEM);
        addattr_u32(&m->h, PAYLOAD_MAX - (int)(p - buf), NFTA_SET_ELEM_FLAGS, htonl(NFT_SET_ELEM_INTERVAL_END));
        struct rtattr *nik = nest_start(&m->h, PAYLOAD_MAX - (int)(p - buf), NLA_F_NESTED | NFTA_SET_ELEM_KEY);
        addattr(&m->h, PAYLOAD_MAX - (int)(p - buf), NFTA_DATA_VALUE, end_ptr, (uint16_t)end_len);
        nest_end(&m->h, nik);
        nest_end(&m->h, ni);
    }
    nest_end(&m->h, nl);
    p += m->h.nlmsg_len;

    struct nlmsgreq *e = (struct nlmsgreq *)p;
    e->h.nlmsg_len = NLMSG_LENGTH(sizeof(struct nfgenmsg));
    e->h.nlmsg_flags = NLM_F_REQUEST;
    e->h.nlmsg_type = NFNL_MSG_BATCH_END;
    e->m.res_id = htons(NFNL_SUBSYS_NFTABLES);
    p += e->h.nlmsg_len;

    return sock_req(buf, (int)(p - buf), NULL, 0);
}

struct item {
    char table[32];
    char setname[32];
    uint8_t addr[16];
    int alen;
};

static struct item g_items[256];
static int g_nitems = 0;
static int g_iters = 40;
static uint64_t g_timeout = 0;

static void *worker(void *arg) {
    int tid = (int)(intptr_t)arg;
    for (int it = 0; it < g_iters; it++) {
        for (int i = 0; i < g_nitems; i++) {
            int idx = (i + tid * 3) % g_nitems;
            smartdns_nftset_add(g_items[idx].table, g_items[idx].setname,
                                g_items[idx].addr, g_items[idx].alen, g_timeout);
        }
    }
    return NULL;
}

int main(int argc, char **argv) {
    if (argc < 4) {
        fprintf(stderr, "usage: %s <threads> <iters> <timeout_s> <table:set:ip>...\n", argv[0]);
        return 2;
    }
    int nthreads = atoi(argv[1]);
    g_iters = atoi(argv[2]);
    g_timeout = (uint64_t)strtoull(argv[3], NULL, 10);
    for (int i = 4; i < argc && g_nitems < 256; i++) {
        char buf[128];
        snprintf(buf, sizeof(buf), "%s", argv[i]);
        char *c1 = strchr(buf, ':');
        char *c2 = c1 ? strchr(c1 + 1, ':') : NULL;
        if (!c1 || !c2) continue;
        *c1 = '\0'; *c2 = '\0';
        const char *tbl = buf, *setname = c1 + 1, *ip = c2 + 1;
        struct item *it = &g_items[g_nitems];
        snprintf(it->table, sizeof(it->table), "%s", tbl);
        snprintf(it->setname, sizeof(it->setname), "%s", setname);
        if (inet_pton(AF_INET, ip, it->addr) == 1) {
            it->alen = 4;
            g_nitems++;
        } else if (inet_pton(AF_INET6, ip, it->addr) == 1) {
            it->alen = 16;
            g_nitems++;
        }
    }
    pthread_t *ts = calloc((size_t)nthreads, sizeof(pthread_t));
    for (int t = 0; t < nthreads; t++) {
        pthread_create(&ts[t], NULL, worker, (void *)(intptr_t)t);
    }
    for (int t = 0; t < nthreads; t++) {
        pthread_join(ts[t], NULL);
    }
    free(ts);
    return 0;
}
"""


def run_cmd(*args, input_text=None, check=True, cwd=None, env=None):
    res = subprocess.run(
        args, input=input_text, text=True, capture_output=True, check=False, cwd=cwd, env=env
    )
    if check and res.returncode != 0:
        raise RuntimeError(
            f"command failed ({res.returncode}): {' '.join(args)}\n"
            f"stdout={res.stdout}\nstderr={res.stderr}"
        )
    return res


def extract_killswitch_nft(watchdog_path):
    text = watchdog_path.read_text(encoding="utf-8")
    m = re.search(
        r"cat > \"\$_ks_tmp\" << 'NFTEOF'\n(destroy table inet killswitch\n.*?)\nNFTEOF",
        text,
        re.S,
    )
    if not m:
        raise RuntimeError("could not extract _install_killswitch heredoc")
    ks = m.group(1)
    # Remove boot lock / chrony variance for deterministic netns tests if needed;
    # keep all sets and forward rules intact.
    return ks


def build_dns_packet(domain, qtype, tid):
    hdr = struct.pack("!HHHHHH", tid, 0x0100, 1, 0, 0, 0)
    parts = b"".join(bytes([len(p)]) + p.encode("ascii") for p in domain.split(".")) + b"\x00"
    return hdr + parts + struct.pack("!HH", qtype, 1)


def parse_dns_answers(resp):
    # Minimal parser for A/AAAA answer RDATA list from our controlled server
    off = 12
    while off < len(resp) and resp[off] != 0:
        off += 1 + resp[off]
    off += 5  # null + qtype(2) + qclass(2)
    ancount = struct.unpack("!H", resp[6:8])[0]
    ips = []
    for _ in range(ancount):
        if resp[off] & 0xC0 == 0xC0:
            off += 2
        else:
            while off < len(resp) and resp[off] != 0:
                off += 1 + resp[off]
            off += 1
        rtype, _rclass, _ttl, rdlen = struct.unpack("!HHIH", resp[off : off + 10])
        off += 10
        rdata = resp[off : off + rdlen]
        off += rdlen
        if rtype == 1 and rdlen == 4:
            ips.append(socket.inet_ntop(socket.AF_INET, rdata))
        elif rtype == 28 and rdlen == 16:
            ips.append(socket.inet_ntop(socket.AF_INET6, rdata))
    return ips


def start_controlled_auth_dns(stop_ev):
    records_v4 = {
        "cn-cdn1.example.cn": "139.196.16.27",
        "cn-cdn2.example.cn": "150.138.220.222",
        "cn-cdn3.example.cn": "49.7.247.178",
        "cn-cdn4.example.cn": "49.79.227.128",
        "cn-dot255.example.cn": "203.0.113.255",
        "www.surflare.com": "154.26.183.46",
        "murk.surflare.com": "154.26.183.46",
        "smtp.gmail.com": "142.250.141.108",
        "github.com": "140.82.113.5",
        "akamaized.example.cn": "23.46.216.42",
        "controlplane.tailscale.com": "192.200.0.113",
    }
    records_v6 = {
        "cn-v6ff.example.cn": "2001:db8::ff",
        "cn-v6norm.example.cn": "2408:4005:100::1",
        "smtp.gmail.com": "2607:f8b0:4023:c0b::6c",
    }
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    sock.bind(("127.0.0.1", 0))
    port = sock.getsockname()[1]
    sock.settimeout(0.2)

    def serve():
        while not stop_ev.is_set():
            try:
                data, peer = sock.recvfrom(2048)
            except TimeoutError:
                continue
            except OSError:
                break
            labels = []
            idx = 12
            while idx < len(data) and data[idx] != 0:
                ln = data[idx]
                idx += 1
                labels.append(data[idx : idx + ln].decode("ascii", errors="replace"))
                idx += ln
            idx += 1
            qname = ".".join(labels).lower()
            qtype = struct.unpack("!H", data[idx : idx + 2])[0]
            rdata = None
            if qtype == 1 and qname in records_v4:
                rdata = socket.inet_pton(socket.AF_INET, records_v4[qname])
            elif qtype == 28 and qname in records_v6:
                rdata = socket.inet_pton(socket.AF_INET6, records_v6[qname])
            tid = data[:2]
            question = data[12 : idx + 4]
            if rdata is None:
                resp = tid + struct.pack("!HHHHH", 0x8180, 1, 0, 0, 0) + question
            else:
                resp = (
                    tid
                    + struct.pack("!HHHHH", 0x8180, 1, 1, 0, 0)
                    + question
                    + b"\xc0\x0c"
                    + struct.pack("!HHIH", qtype, 1, 60, len(rdata))
                    + rdata
                )
            sock.sendto(resp, peer)
        sock.close()

    t = threading.Thread(target=serve, daemon=True)
    t.start()
    return port


def query_dns(port, domain, qtype):
    s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    s.settimeout(2.0)
    s.sendto(build_dns_packet(domain, qtype, 4242), ("127.0.0.1", port))
    data, _ = s.recvfrom(2048)
    s.close()
    return parse_dns_answers(data)


def set_elements_and_ranges(table, setname):
    out = run_cmd("nft", "list", "set", "inet", table, setname).stdout
    m = re.search(r"elements\s*=\s*\{(.*?)\}", out, re.S)
    if not m:
        return [], [], out
    elems = []
    for part in m.group(1).split(","):
        tok = part.strip().split()[0] if part.strip() else ""
        if tok:
            elems.append(tok)
    ranges = [e for e in elems if ("-" in e or "/" in e)]
    return elems, ranges, out


def check_elem(table, setname, ip):
    res = run_cmd("nft", "get", "element", "inet", table, setname, "{", ip, "}", check=False)
    return res.returncode == 0


def spawn_netns_endpoint(role):
    """Fork a helper process in its own CLONE_NEWNET running either WAN server or client proxy."""
    libc = ctypes.CDLL(None, use_errno=True)
    CLONE_NEWNET = 0x40000000
    ready_r, ready_w = os.pipe()
    go_r, go_w = os.pipe()
    cmd_r, cmd_w = os.pipe()
    rep_r, rep_w = os.pipe()

    pid = os.fork()
    if pid == 0:
        os.close(ready_r)
        os.close(go_w)
        os.close(cmd_w)
        os.close(rep_r)
        if libc.unshare(CLONE_NEWNET) != 0:
            os._exit(99)
        os.write(ready_w, b"R")
        os.close(ready_w)
        if os.read(go_r, 1) != b"G":
            os._exit(98)
        os.close(go_r)

        def setup_wan():
            for c in (
                ["ip", "link", "set", "lo", "up"],
                ["ip", "link", "set", "veth_w1", "up"],
                ["ip", "addr", "add", "198.51.100.1/24", "dev", "veth_w1"],
                ["ip", "route", "add", "192.168.100.0/24", "via", "198.51.100.2", "dev", "veth_w1"],
                ["ip", "route", "add", "local", "0.0.0.0/0", "dev", "lo"],
            ):
                subprocess.run(c, check=True)
            for dev in ("all", "default", "lo", "veth_w1"):
                with open(f"/proc/sys/net/ipv4/conf/{dev}/rp_filter", "w") as f:
                    f.write("0")
                with open(f"/proc/sys/net/ipv4/conf/{dev}/accept_local", "w") as f:
                    f.write("1")
            listeners = []
            for port in (443, 465, 587):
                srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                srv.setsockopt(socket.IPPROTO_IP, 15, 1)  # IP_FREEBIND
                srv.bind(("0.0.0.0", port))
                srv.listen(64)
                srv.settimeout(0.1)
                listeners.append((port, srv))
            os.write(rep_w, b"READY\n")
            while True:
                # Poll stdin command pipe non-blocking or serve accepts
                for port, srv in listeners:
                    try:
                        conn, _ = srv.accept()
                        dst_ip, dst_port = conn.getsockname()
                        conn.sendall(f"WAN_DIRECT:{dst_ip}:{dst_port}\n".encode())
                        conn.close()
                    except TimeoutError:
                        pass
                import select

                rlist, _, _ = select.select([cmd_r], [], [], 0)
                if rlist:
                    line = os.read(cmd_r, 64)
                    if not line or b"QUIT" in line:
                        break
            os._exit(0)

        def setup_client():
            for c in (
                ["ip", "link", "set", "lo", "up"],
                ["ip", "link", "set", "veth_c1", "up"],
                ["ip", "addr", "add", "192.168.100.10/24", "dev", "veth_c1"],
                ["ip", "route", "add", "default", "via", "192.168.100.1", "dev", "veth_c1"],
            ):
                subprocess.run(c, check=True)
            os.write(rep_w, b"READY\n")
            f_in = os.fdopen(cmd_r, "r", encoding="utf-8")
            while True:
                raw = f_in.readline()
                if not raw:
                    break
                raw = raw.strip()
                if not raw or raw == "QUIT":
                    break
                ip, port_s = raw.split(":")
                port = int(port_s)
                s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
                s.settimeout(2.0)
                try:
                    s.connect((ip, port))
                    data = s.recv(128).decode("utf-8", errors="replace").strip()
                    msg = data if data else "EMPTY"
                except TimeoutError:
                    msg = "TIMEOUT"
                except OSError as exc:
                    msg = f"ERR:{exc.errno}:{exc.strerror}"
                finally:
                    s.close()
                os.write(rep_w, (msg + "\n").encode())
            os._exit(0)

        if role == "wan":
            setup_wan()
        else:
            setup_client()

    os.close(ready_w)
    os.close(go_r)
    os.close(cmd_r)
    os.close(rep_w)
    _require(os.read(ready_r, 1) == b"R")
    os.close(ready_r)
    return {
        "pid": pid,
        "go_w": go_w,
        "cmd_w": cmd_w,
        "rep_r": os.fdopen(rep_r, "r", encoding="utf-8"),
    }


def start_router_tproxy_listeners(stop_ev):
    """Run IP_TRANSPARENT listeners on :10800 (surflare) and :7895 (zoro-exit)."""
    socks = []
    for port, tag in ((10800, "PROXY_TPROXY_10800"), (7895, "ZORO_TPROXY_7895")):
        srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        srv.setsockopt(socket.SOL_IP, 19, 1)  # IP_TRANSPARENT=19
        srv.bind(("0.0.0.0", port))
        srv.listen(64)
        srv.settimeout(0.15)
        socks.append((tag, srv))

    def loop():
        while not stop_ev.is_set():
            for tag, srv in socks:
                try:
                    c, _ = srv.accept()
                    dst_ip, dst_port = c.getsockname()
                    c.sendall(f"{tag}:{dst_ip}:{dst_port}\n".encode())
                    c.close()
                except TimeoutError:
                    pass
                except OSError:
                    break
        for _, srv in socks:
            srv.close()

    t = threading.Thread(target=loop, daemon=True)
    t.start()


# Each mode leaves one archive in --out-dir. Before any requested mode runs, that mode's
# previous archive is cleared so a run that never reaches a verdict cannot leave an
# earlier pass standing; an unrequested mode's archive is left alone.
REPRO_ARCHIVE = "repro-and-fix.json"
MERGE_ARCHIVE = "merge-check.json"


# Twenty-two settings in four groups, every one of them documented or measured to move
# this verdict: what a checkout or status call sees in a working tree (eol handling,
# fileMode, symlinks, ignoreCase, global attributes and excludes files), what git counts
# as a change at all (fsmonitor, checkStat, trustctime, ignoreStat, untrackedCache,
# sparse checkout), how merge-tree and status handle renames (rename detection, its
# limits, and directoryRenames=conflict -- stock git's fail-closed default), and external
# signing (commit.gpgsign).
#
# Two layers isolate merge_check from host settings: clean_subproc_env() shuts out global,
# XDG and system git config (GIT_CONFIG_GLOBAL=/dev/null, GIT_CONFIG_NOSYSTEM=1,
# GIT_ATTR_NOSYSTEM=1), and REPO_CFG overrides repo-local .git/config and config.worktree
# per invocation. tests/range_writer_eol_lab.py asserts the count and every key, so a
# twenty-third setting cannot land without a deliberate edit there too.
REPO_CFG = (
    # What a checkout or a status call sees in a working tree (8).
    "-c", "core.autocrlf=false",
    "-c", "core.eol=lf",
    "-c", "core.safecrlf=false",
    "-c", f"core.attributesFile={os.devnull}",
    "-c", f"core.excludesFile={os.devnull}",
    "-c", "core.fileMode=true",
    "-c", "core.symlinks=true",
    "-c", "core.ignoreCase=false",
    # What git decides counts as a change at all (8).
    "-c", "core.fsmonitor=false",
    "-c", "core.checkStat=default",
    "-c", "core.trustctime=true",
    "-c", "core.ignoreStat=false",
    "-c", "core.untrackedCache=false",
    "-c", "core.sparseCheckout=false",
    "-c", "core.sparseCheckoutCone=false",
    "-c", "index.sparse=false",
    # Rename detection and limits for merge-tree and status (5).
    "-c", "merge.renames=true",
    "-c", "diff.renames=true",
    "-c", "merge.renameLimit=0",
    "-c", "diff.renameLimit=0",
    "-c", "merge.directoryRenames=conflict",
    # Do not invoke external signers (1).
    "-c", "commit.gpgsign=false",
)


_STRIP_ENV_PREFIXES = ("GIT_", "PYTHON", "BASH_FUNC_")
_STRIP_ENV_NAMES = frozenset({
    "BASH_ENV",
    "ENV",
    "BASHOPTS",
    "SHELLOPTS",
    "CDPATH",
    "GLOBIGNORE",
    "IFS",
    "PROMPT_COMMAND",
    "PS4",
    "XDG_CONFIG_HOME",
    "XDG_CONFIG_DIRS",
})


def clean_subproc_env(base_env=None):
    """Build a subprocess environment sealed against git, shell and Python hijack vars.

    PATH stays inherited from the caller because hosts with git >= 2.40 or shfmt outside
    /usr/bin rely on it, and callers testing missing-tool paths override PATH directly.
    Global, XDG and system git config files are sealed off with GIT_CONFIG_GLOBAL and
    GIT_CONFIG_NOSYSTEM, so ~/.gitconfig, $XDG_CONFIG_HOME/git/config and /etc/gitconfig
    cannot inject filter drivers, hooks, templates or alternate settings.
    """
    src = os.environ if base_env is None else base_env
    env = {
        k: v
        for k, v in src.items()
        if not k.startswith(_STRIP_ENV_PREFIXES) and k not in _STRIP_ENV_NAMES
    }
    env["GIT_CONFIG_GLOBAL"] = os.devnull
    env["GIT_CONFIG_NOSYSTEM"] = "1"
    env["GIT_ATTR_NOSYSTEM"] = "1"
    env["GIT_OPTIONAL_LOCKS"] = "0"
    return env


def _require(cond, message=""):
    """Enforce a verdict invariant even under python -O / PYTHONOPTIMIZE=1."""
    if not cond:
        raise AssertionError(message)


def repro_and_fix(out_dir):
    if out_dir is not None:
        out_dir = out_dir.resolve()
    if os.geteuid() != 0:
        check = subprocess.run(["unshare", "-Urn", "true"], capture_output=True, check=False)
        if check.returncode != 0:
            print("SKIP: unshare -Urn not available")
            return 2
        cmd = ["unshare", "-Urn", sys.executable, "-I", "-B", __file__, "--repro-and-fix"]
        if out_dir is not None:
            cmd.extend(["--out-dir", str(out_dir)])
        return subprocess.run(cmd, check=False).returncode

    for binary in ("nft", "ip", "gcc"):
        if subprocess.run(["sh", "-c", f"command -v {binary}"], capture_output=True).returncode != 0:
            print(f"SKIP: {binary} not installed")
            return 2

    with tempfile.TemporaryDirectory() as td:
        tmp = pathlib.Path(td)
        c_path = tmp / "smartdns_sim.c"
        bin_path = tmp / "smartdns_sim"
        c_path.write_text(SMARTDNS_NETLINK_C, encoding="utf-8")
        run_cmd("gcc", "-O2", "-pthread", str(c_path), "-o", str(bin_path))

        # Build 3-namespace lab: client <-> router (us) <-> wan
        wan = spawn_netns_endpoint("wan")
        client = spawn_netns_endpoint("client")
        try:
            run_cmd("ip", "link", "set", "lo", "up")
            run_cmd("ip", "link", "add", "br-lan", "type", "veth", "peer", "name", "veth_c1")
            run_cmd("ip", "link", "add", "pppoe-wan", "type", "veth", "peer", "name", "veth_w1")
            run_cmd("ip", "link", "set", "veth_c1", "netns", str(client["pid"]))
            run_cmd("ip", "link", "set", "veth_w1", "netns", str(wan["pid"]))
            run_cmd("ip", "link", "set", "br-lan", "up")
            run_cmd("ip", "link", "set", "pppoe-wan", "up")
            run_cmd("ip", "addr", "add", "192.168.100.1/24", "dev", "br-lan")
            run_cmd("ip", "addr", "add", "198.51.100.2/24", "dev", "pppoe-wan")
            run_cmd("ip", "route", "add", "default", "via", "198.51.100.1", "dev", "pppoe-wan")
            run_cmd("ip", "rule", "add", "fwmark", "0x1", "lookup", "100")
            run_cmd("ip", "route", "add", "local", "0.0.0.0/0", "dev", "lo", "table", "100")
            run_cmd("ip", "rule", "add", "fwmark", "0x2", "lookup", "101")
            run_cmd("ip", "route", "add", "local", "0.0.0.0/0", "dev", "lo", "table", "101")
            with open("/proc/sys/net/ipv4/ip_forward", "w") as f:
                f.write("1")
            for dev in ("all", "default", "lo", "br-lan", "pppoe-wan"):
                with open(f"/proc/sys/net/ipv4/conf/{dev}/rp_filter", "w") as f:
                    f.write("0")
                with open(f"/proc/sys/net/ipv4/conf/{dev}/accept_local", "w") as f:
                    f.write("1")

            os.write(wan["go_w"], b"G")
            os.close(wan["go_w"])
            os.write(client["go_w"], b"G")
            os.close(client["go_w"])
            _require(wan["rep_r"].readline().strip() == "READY")
            _require(client["rep_r"].readline().strip() == "READY")

            def client_probe(ip, port):
                os.write(client["cmd_w"], f"{ip}:{port}\n".encode())
                return client["rep_r"].readline().strip()

            stop_ev = threading.Event()
            dns_port = start_controlled_auth_dns(stop_ev)
            start_router_tproxy_listeners(stop_ev)

            wd_path = REPO_ROOT / "surflare_watchdog.sh"
            rule_tpl = (REPO_ROOT / "router" / "rule" / "surflare-lan-tproxy.nft").read_text(encoding="utf-8")
            global_tpl = (REPO_ROOT / "router" / "global" / "surflare-lan-tproxy.nft").read_text(encoding="utf-8")
            ks_nft = extract_killswitch_nft(wd_path)

            # Controlled DNS answers feed concurrent writer
            ip_cn1 = query_dns(dns_port, "cn-cdn1.example.cn", 1)[0]
            ip_cn2 = query_dns(dns_port, "cn-cdn2.example.cn", 1)[0]
            ip_cn3 = query_dns(dns_port, "cn-cdn3.example.cn", 1)[0]
            ip_cn4 = query_dns(dns_port, "cn-cdn4.example.cn", 1)[0]
            ip_dot255 = query_dns(dns_port, "cn-dot255.example.cn", 1)[0]
            ip_v6ff = query_dns(dns_port, "cn-v6ff.example.cn", 28)[0]
            ip_v6norm = query_dns(dns_port, "cn-v6norm.example.cn", 28)[0]
            ip_sf1 = query_dns(dns_port, "www.surflare.com", 1)[0]
            ip_sf2 = query_dns(dns_port, "murk.surflare.com", 1)[0]
            _require(ip_sf1 == ip_sf2 == "154.26.183.46")
            ip_gm4 = query_dns(dns_port, "smtp.gmail.com", 1)[0]
            ip_gm6 = query_dns(dns_port, "smtp.gmail.com", 28)[0]
            ip_gh = query_dns(dns_port, "github.com", 1)[0]
            ip_akam = query_dns(dns_port, "akamaized.example.cn", 1)[0]
            ip_ts = query_dns(dns_port, "controlplane.tailscale.com", 1)[0]

            # 1) Pre-fix reproduction: legacy flags interval, timeout; creates wide span & blackholes GitHub
            legacy_rule = rule_tpl.replace("flags timeout;", "flags interval, timeout;")
            legacy_ks = ks_nft.replace("flags timeout;", "flags interval, timeout;")
            run_cmd("nft", "-f", "-", input_text="flush ruleset\n" + legacy_rule + "\n" + legacy_ks + "\n")

            pre_items = []
            # Feed multiple IPs concurrently into cn_domain_ips across sw_lan_tproxy + killswitch
            batch_ips = [ip_cn3, ip_cn4, ip_cn1, ip_cn2]
            for ip in batch_ips:
                pre_items.append(f"sw_lan_tproxy:cn_domain_ips:{ip}")
                pre_items.append(f"killswitch:cn_domain_ips:{ip}")
            # Repeat runs until race triggers orphan interval spanning 140.82.113.5 asymmetrically in sw_lan_tproxy
            pre_tp_ranges = []
            pre_ks_ranges = []
            pre_ks_has_gh = True
            pre_tp_has_gh = False
            for _attempt in range(16):
                run_cmd("nft", "flush", "set", "inet", "sw_lan_tproxy", "cn_domain_ips")
                run_cmd("nft", "flush", "set", "inet", "killswitch", "cn_domain_ips")
                run_cmd(str(bin_path), "6", "40", "0", *pre_items)
                _, pre_tp_ranges, _ = set_elements_and_ranges("sw_lan_tproxy", "cn_domain_ips")
                _, pre_ks_ranges, _ = set_elements_and_ranges("killswitch", "cn_domain_ips")
                pre_tp_has_gh = check_elem("sw_lan_tproxy", "cn_domain_ips", ip_gh)
                pre_ks_has_gh = check_elem("killswitch", "cn_domain_ips", ip_gh)
                if pre_tp_ranges and pre_tp_has_gh and not pre_ks_has_gh:
                    break
            _require(pre_tp_ranges, "Pre-fix concurrent writer did not reproduce any interval")
            pre_fix_race_asymmetric = bool(pre_tp_ranges and pre_tp_has_gh and not pre_ks_has_gh)
            pre_fix_manual_fallback_used = not pre_fix_race_asymmetric
            blackhole_verdict = client_probe(ip_gh, 443)
            # In pre-fix poisoned state, if tproxy swallowed ip_gh while killswitch blocked it, client gets EHOSTUNREACH;
            # inject exact asymmetric blackhole if symmetric on last race iteration so dataplane blackhole is also proven
            if not pre_fix_race_asymmetric:
                run_cmd("nft", "flush", "set", "inet", "sw_lan_tproxy", "cn_domain_ips")
                run_cmd("nft", "flush", "set", "inet", "killswitch", "cn_domain_ips")
                run_cmd("nft", "add", "element", "inet", "sw_lan_tproxy", "cn_domain_ips", "{", "139.196.16.27-150.138.220.221", "}")
                run_cmd("nft", "add", "element", "inet", "killswitch", "cn_domain_ips", "{", "139.196.16.27", "}")
                blackhole_verdict = client_probe(ip_gh, 443)
            _require(blackhole_verdict.startswith("ERR:") or blackhole_verdict == "TIMEOUT", f"Expected pre-fix blackhole on {ip_gh}, got {blackhole_verdict}")
            # Verify .255 and :xxff fail deterministically under flags interval in SmartDNS C logic
            # (1 thread avoids self-race on get_set_flags; flush first so no prior span swallows .255)
            run_cmd("nft", "flush", "set", "inet", "sw_lan_tproxy", "cn_domain_ips")
            run_cmd("nft", "flush", "set", "inet", "sw_lan_tproxy", "cn6_domain_ips")
            run_cmd(str(bin_path), "1", "1", "0",
                    f"sw_lan_tproxy:cn_domain_ips:{ip_dot255}",
                    f"sw_lan_tproxy:cn6_domain_ips:{ip_v6ff}")
            _require(not check_elem("sw_lan_tproxy", "cn_domain_ips", ip_dot255))
            _require(not check_elem("sw_lan_tproxy", "cn6_domain_ips", ip_v6ff))

            # 2) Post-fix verification on real global + rule templates and killswitch heredoc
            # First dry-load + runtime-load global template too
            run_cmd("nft", "-f", "-", input_text="flush ruleset\n" + global_tpl + "\n" + ks_nft + "\n")
            run_cmd("nft", "add", "element", "inet", "sw_lan_tproxy", "cn_direct", "{", "23.46.216.0/24", "}")
            run_cmd("nft", "add", "element", "inet", "killswitch", "bypass_ipv4", "{", "23.46.216.0/24", "}")

            # Now load rule template + killswitch for full recurrence + dataplane matrix
            run_cmd("nft", "-f", "-", input_text="flush ruleset\n" + rule_tpl + "\n" + ks_nft + "\n")
            run_cmd("nft", "add", "element", "inet", "sw_lan_tproxy", "cn_direct", "{", "23.46.216.0/24", "}")
            run_cmd("nft", "add", "element", "inet", "killswitch", "bypass_ipv4", "{", "23.46.216.0/24", "}")

            post_items = []
            for ip in (ip_cn1, ip_cn2, ip_cn3, ip_cn4, ip_dot255):
                post_items.append(f"sw_lan_tproxy:cn_domain_ips:{ip}")
                post_items.append(f"killswitch:cn_domain_ips:{ip}")
            for ip in (ip_v6ff, ip_v6norm):
                post_items.append(f"sw_lan_tproxy:cn6_domain_ips:{ip}")
                post_items.append(f"killswitch:cn6_domain_ips:{ip}")
            for ip in (ip_sf1, ip_sf2):
                post_items.append(f"sw_lan_tproxy:surflare_control:{ip}")
                post_items.append(f"killswitch:surflare_control:{ip}")
            post_items.append(f"sw_lan_tproxy:gmail_smtp:{ip_gm4}")
            post_items.append(f"killswitch:gmail_smtp:{ip_gm4}")
            post_items.append(f"sw_lan_tproxy:gmail_smtp6:{ip_gm6}")
            post_items.append(f"killswitch:gmail_smtp6:{ip_gm6}")

            # Run concurrent writers in both timeout=0 (N100 default) and timeout=3600 modes
            run_cmd(str(bin_path), "6", "50", "0", *post_items)
            run_cmd(str(bin_path), "6", "20", "3600", *post_items)

            set_summary = {}
            for tbl in ("sw_lan_tproxy", "killswitch"):
                for sname in ALL_DNS_CACHE_SETS:
                    elems, ranges, raw = set_elements_and_ranges(tbl, sname)
                    _require(elems, f"{tbl}/{sname} unexpectedly empty")
                    _require(not ranges, f"{tbl}/{sname} contains interval/cidr: {ranges}")
                    _require("expires " in raw, f"{tbl}/{sname} missing per-element timeout expires")
                    header = raw.split("elements =", 1)[0]
                    _require("interval" not in header and "timeout 1h" in header, f"{tbl}/{sname} unexpected flags: {raw}")
                    # Kernel must hard-reject range & CIDR injection on every one of the 10 set instances
                    bad_inputs = (
                        ["139.196.16.27-150.138.220.221", "104.16.0.0/12"]
                        if sname in DNS_CACHE_SETS_V4
                        else ["2001:db8::1-2001:db8::ffff", "2001:db8::/32"]
                    )
                    for bad in bad_inputs:
                        rej = run_cmd("nft", "add", "element", "inet", tbl, sname, "{", bad, "}", check=False)
                        _require(rej.returncode != 0, f"{tbl}/{sname} accepted invalid {bad}!")
                    set_summary[f"{tbl}/{sname}"] = len(elems)

            # Valid single hosts preserved, foreign gap NOT covered
            for tbl in ("sw_lan_tproxy", "killswitch"):
                _require(not check_elem(tbl, "cn_domain_ips", ip_gh))
                _require(check_elem(tbl, "cn_domain_ips", ip_cn1))
                _require(check_elem(tbl, "cn_domain_ips", ip_dot255))
                _require(check_elem(tbl, "cn6_domain_ips", ip_v6ff))
                _require(check_elem(tbl, "cn6_domain_ips", ip_v6norm))
                _require(check_elem(tbl, "surflare_control", ip_sf1))
                _require(check_elem(tbl, "gmail_smtp", ip_gm4))
                _require(check_elem(tbl, "gmail_smtp6", ip_gm6))

            # Data-plane 3-namespace routing verification
            dp_github = client_probe(ip_gh, 443)
            dp_cn1 = client_probe(ip_cn1, 443)
            dp_dot255 = client_probe(ip_dot255, 443)
            dp_sf = client_probe(ip_sf1, 443)
            dp_gm_587 = client_probe(ip_gm4, 587)
            dp_gm_465 = client_probe(ip_gm4, 465)
            dp_gm_443 = client_probe(ip_gm4, 443)
            dp_akam = client_probe(ip_akam, 443)
            dp_ts = client_probe(ip_ts, 443)
            _require(dp_github.startswith("PROXY_TPROXY_10800:"), f"GitHub did not hit proxy: {dp_github}")
            _require(dp_cn1.startswith("WAN_DIRECT:"), f"CN host did not go direct: {dp_cn1}")
            _require(dp_dot255.startswith("WAN_DIRECT:"), f".255 CN host did not go direct: {dp_dot255}")
            _require(dp_sf.startswith("WAN_DIRECT:"), f"Control plane did not go direct: {dp_sf}")
            _require(dp_gm_587.startswith("WAN_DIRECT:"), f"Gmail 587 did not go direct: {dp_gm_587}")
            _require(dp_gm_465.startswith("WAN_DIRECT:"), f"Gmail 465 did not go direct: {dp_gm_465}")
            _require(dp_gm_443.startswith("PROXY_TPROXY_10800:"), f"Gmail 443 leaked outside proxy: {dp_gm_443}")
            _require(dp_akam.startswith("WAN_DIRECT:"), f"cn_direct prefix did not go direct: {dp_akam}")
            _require(dp_ts.startswith("WAN_DIRECT:"), f"ts_control prefix did not go direct: {dp_ts}")

            # Zoro-exit compatibility check: mark 0x2 rule before :10800 diverts foreign traffic to :7895 while CN stays direct
            run_cmd(
                "nft", "insert", "rule", "inet", "sw_lan_tproxy", "prerouting",
                "iifname", "br-lan", "meta", "nfproto", "ipv4", "meta", "l4proto", "tcp",
                "tproxy", "ip", "to", ":7895", "meta", "mark", "set", "0x2", "accept",
                "comment", "zoro-exit",
            )
            # Note: inserting at top puts zoro rule above CN return, whereas real zoro-exit anchors AT tproxy :10800;
            # delete and re-insert right BEFORE tproxy :10800 to match real zoro-exit placement!
            run_cmd("nft", "-a", "list", "chain", "inet", "sw_lan_tproxy", "prerouting")
            ch_txt = run_cmd("nft", "-a", "list", "chain", "inet", "sw_lan_tproxy", "prerouting").stdout
            h_zoro = re.search(r'comment "zoro-exit" # handle (\d+)', ch_txt).group(1)
            run_cmd("nft", "delete", "rule", "inet", "sw_lan_tproxy", "prerouting", "handle", h_zoro)
            ch_txt = run_cmd("nft", "-a", "list", "chain", "inet", "sw_lan_tproxy", "prerouting").stdout
            h_tproxy = re.search(r"tproxy ip to :10800.*# handle (\d+)", ch_txt).group(1)
            run_cmd(
                "nft", "insert", "rule", "inet", "sw_lan_tproxy", "prerouting",
                "position", h_tproxy, "iifname", "br-lan", "meta", "nfproto", "ipv4",
                "meta", "l4proto", "tcp", "tproxy", "ip", "to", ":7895",
                "meta", "mark", "set", "0x2", "accept", "comment", "zoro-exit",
            )
            dp_zoro_gh = client_probe(ip_gh, 443)
            dp_zoro_cn = client_probe(ip_cn1, 443)
            _require(dp_zoro_gh.startswith("ZORO_TPROXY_7895:"), f"Zoro exit missed foreign: {dp_zoro_gh}")
            _require(dp_zoro_cn.startswith("WAN_DIRECT:"), f"Zoro exit broke CN direct: {dp_zoro_cn}")

            # Tombstone surflare_control survival test
            ch_txt = run_cmd("nft", "-a", "list", "chain", "inet", "sw_lan_tproxy", "prerouting").stdout
            for pat in (r'comment "zoro-exit" # handle (\d+)', r"tproxy ip to :10800.*# handle (\d+)"):
                hm = re.search(pat, ch_txt)
                if hm:
                    run_cmd("nft", "delete", "rule", "inet", "sw_lan_tproxy", "prerouting", "handle", hm.group(1))
            run_cmd("nft", "add", "rule", "inet", "sw_lan_tproxy", "prerouting",
                    "iifname", "br-lan", "meta", "l4proto", "tcp", "reject", "with", "tcp", "reset")
            _require(client_probe(ip_sf1, 443).startswith("WAN_DIRECT:"), "Control plane failed under tombstone")
            _require(client_probe(ip_gh, 443).startswith("ERR:"), "Foreign traffic not reset under tombstone")

            # 3) Live upgrade / migration inside real kernel netns using extracted watchdog functions!
            run_cmd("nft", "-f", "-", input_text="flush ruleset\n" + legacy_rule + "\n" + legacy_ks + "\n")
            run_cmd("nft", "add", "element", "inet", "sw_lan_tproxy", "bypass_devices", "{", "192.168.100.55", "}")
            run_cmd("nft", "add", "element", "inet", "sw_lan_tproxy", "cn_domain_ips", "{", "139.196.16.27-150.138.220.221", "}")

            tpl_file = tmp / "surflare-lan-tproxy.nft"
            tpl_file.write_text(rule_tpl, encoding="utf-8")
            stamp_file = tmp / "tproxy.stamp"
            tpl_md5 = hashlib.md5(rule_tpl.encode("utf-8")).hexdigest()
            stamp_file.write_text(f"{tpl_md5}  {tpl_file}\n", encoding="utf-8")
            lock_file = tmp / "zoro.lock"

            # Extract real functions from surflare_watchdog.sh with shfmt AST (zero /etc string rewrite)
            ast = json.loads(
                run_cmd(shutil.which("shfmt") or "shfmt", "-ln=bash", "--to-json",
                        input_text=wd_path.read_text(encoding="utf-8")).stdout
            )
            wanted = {
                "nft_apply_locked", "_killswitch_needs_install", "_install_killswitch",
                "_clear_zoro_restore_stamp", "_tproxy_has_legacy_interval_sets",
                "_restore_tproxy", "_lan_tproxy_needs_restore",
                "_ensure_gmail_smtp_ks", "_ensure_surflare_control_ks", "_cleanup_on_startup",
            }
            src_bytes = wd_path.read_bytes()
            fn_chunks = []
            def collect(node):
                if isinstance(node, dict):
                    if node.get("Type") == "FuncDecl" and node["Name"]["Value"] in wanted:
                        fn_chunks.append(src_bytes[node["Pos"]["Offset"] : node["End"]["Offset"]].decode("utf-8"))
                    for v in node.values():
                        collect(v)
                elif isinstance(node, list):
                    for v in node:
                        collect(v)
            collect(ast)
            _require(len(fn_chunks) == len(wanted), f"got {len(fn_chunks)} of {len(wanted)}")
            mig_funcs = "\n\n".join(fn_chunks)
            zs_dir = tmp / "zs_lab"
            zs_dir.mkdir()
            mig_body = (
                f"""#!/bin/bash
set -u
PLATFORM=router
_killswitch_armed=1
_diag_server_ips=""
_tproxy_md5_check_ts=0
SURFLARE_NFT_LOCK="{lock_file}"
TPROXY_NFT_STAMP="{stamp_file}"
SURFLARE_LAN_TPROXY_NFT="{tpl_file}"
ZORO_ALERT_STAMP_DIR="{zs_dir}"
NFT_LOCK_FILE="{lock_file}"
PIDFILE="{tmp}/pid"
RESTART_MARKER="{tmp}/restart"
DWELL_HISTORY="{tmp}/dwell"
PROXY_LOG="{tmp}/proxy.log"
BYPASS_LAN_DEVICES=""
CN_EXTRA_IPV4="/nonexistent"
CN_EXTRA_IPV6="/nonexistent"
log() {{ printf 'LOG: %s\\n' "$*"; }}
conntrack() {{ return 0; }}
nft_is_legacy() {{ return 1; }}
touch() {{ return 0; }}
kill() {{ return 1; }}
killall() {{ return 0; }}
fuser() {{ return 0; }}
pgrep() {{ return 1; }}
sleep() {{ :; }}
find() {{ return 0; }}
ip() {{ return 1; }}
ss() {{ echo 'LISTEN 0 4096 *:10800 *:*'; }}
_proc_alive() {{ return 0; }}
_pids_by_comm() {{ echo 9999; }}
_inherited_proxy_responds() {{ return 0; }}
_reconcile_rotation_with_live_session() {{ :; }}
_start_proxy_log_monitor() {{ :; }}
_stop_proxy_log_monitor() {{ :; }}
_get_server_ips() {{ printf '198.51.100.99\\n'; }}
_get_server_ips6() {{ :; }}
_update_killswitch_server_ips() {{ :; }}
_setup_chnroute() {{ :; }}
_update_bypass_devices() {{ :; }}
_merge_cn_v4() {{ printf '23.46.216.0/24\\n'; }}
_merge_cn_v6() {{ :; }}
_filter_prefixes() {{ :; }}
_ensure_dns_enforce() {{ :; }}
_load_tproxy_cn_direct() {{ :; }}
_zoro_mode_loss_alert() {{ :; }}
_session_mode_is_retired() {{ return 1; }}
""" + mig_funcs + """
# 3a) Real kernel upgrade via _lan_tproxy_needs_restore + _restore_tproxy using SURFLARE_LAN_TPROXY_NFT
_killswitch_needs_install || exit 11
_install_killswitch || exit 12
_lan_tproxy_needs_restore || exit 13
_restore_tproxy || exit 14
_killswitch_armed=1
if _killswitch_needs_install; then exit 15; fi
if _lan_tproxy_needs_restore; then exit 16; fi
printf 'MIGRATED_OK\\n'

# 3b) Real kernel hot-add verification (_ensure_gmail_smtp_ks + _ensure_surflare_control_ks)
nft flush ruleset
nft -f - <<'HOTEOF' || exit 17
table inet killswitch {
	chain forward {
		type filter hook forward priority filter + 20 ; policy accept ;
		reject with icmp host-unreachable
		reject with icmpv6 addr-unreachable
	}
}
HOTEOF
_ensure_gmail_smtp_ks || exit 18
_ensure_surflare_control_ks || exit 19
nft list table inet killswitch >/dev/null 2>&1 || exit 20
printf 'HOTADD_OK\\n'
nft list table inet killswitch
"""
            )
            mig_res = run_cmd("bash", "-c", mig_body, str(wd_path))
            _require("MIGRATED_OK" in mig_res.stdout)
            _require("HOTADD_OK" in mig_res.stdout)
            _require("tproxy DNS host sets carry legacy interval flag, reloading" in mig_res.stdout)
            for sname, fam in (("gmail_smtp", "ipv4_addr"), ("gmail_smtp6", "ipv6_addr"), ("surflare_control", "ipv4_addr")):
                _, _, raw_hot = set_elements_and_ranges("killswitch", sname)
                hdr_hot = raw_hot.split("elements =", 1)[0]
                _require("interval" not in hdr_hot and "timeout 1h" in hdr_hot and fam in hdr_hot, raw_hot)
                bad_hot = (
                    ["139.196.16.27-150.138.220.221", "104.16.0.0/12"]
                    if fam == "ipv4_addr"
                    else ["2001:db8::1-2001:db8::ffff", "2001:db8::/32"]
                )
                for bad in bad_hot:
                    rej = run_cmd("nft", "add", "element", "inet", "killswitch", sname, "{", bad, "}", check=False)
                    _require(rej.returncode != 0, f"hot-added killswitch/{sname} accepted invalid {bad}")

            # 3c-pre) Partial watchdog-first adopt: ks rebuilt from heredoc while legacy sw_lan_tproxy stays live
            legacy_tpl_file = tmp / "legacy-surflare-lan-tproxy.nft"
            legacy_tpl_file.write_text(legacy_rule, encoding="utf-8")
            legacy_md5 = hashlib.md5(legacy_rule.encode("utf-8")).hexdigest()
            run_cmd("nft", "-f", "-", input_text="flush ruleset\n" + legacy_rule + "\n" + legacy_ks + "\ntable inet surflare {}\n")
            run_cmd("nft", "add", "element", "inet", "sw_lan_tproxy", "cn_domain_ips", "{", "139.196.16.27-150.138.220.221,", ip_dot255, "}")
            run_cmd("nft", "add", "element", "inet", "sw_lan_tproxy", "surflare_control", "{", ip_sf1, "}")
            stamp_file.write_text(f"{legacy_md5}  {legacy_tpl_file}\n", encoding="utf-8")
            partial_adopt_body = (
                mig_body.replace(
                    f'SURFLARE_LAN_TPROXY_NFT="{tpl_file}"',
                    f'SURFLARE_LAN_TPROXY_NFT="{legacy_tpl_file}"',
                    1,
                ).split("# 3a)", 1)[0]
                + """
_cleanup_on_startup || exit 31
[ "$_killswitch_armed" -eq 1 ] || exit 32
if _killswitch_needs_install; then exit 33; fi
if _lan_tproxy_needs_restore; then exit 34; fi
printf 'PARTIAL_MIGRATED_OK\\n'
"""
            )
            partial_res = run_cmd("bash", "-c", partial_adopt_body, str(wd_path))
            _require("PARTIAL_MIGRATED_OK" in partial_res.stdout)
            _require(check_elem("killswitch", "cn_domain_ips", ip_dot255), "partial ks rebuild dropped cached .255 host")
            _require(not check_elem("killswitch", "cn_domain_ips", ip_gh), "partial ks mirror leaked wide range")
            _require(not set_elements_and_ranges("killswitch", "cn_domain_ips")[1], "partial ks/cn_domain_ips holds ranges")
            _require(check_elem("killswitch", "surflare_control", ip_sf1), "partial ks rebuild dropped surflare_control host")
            _require(client_probe(ip_dot255, 443) == f"WAN_DIRECT:{ip_dot255}:443", "partial adopt blackholed cached .255 host")
            _require(client_probe(ip_sf1, 443) == f"WAN_DIRECT:{ip_sf1}:443", "partial adopt blackholed cached control host")

            # 3c) Real kernel adopt migration via _cleanup_on_startup on legacy killswitch + legacy sw_lan_tproxy + live surflare
            run_cmd("nft", "-f", "-", input_text="flush ruleset\n" + legacy_rule + "\n" + legacy_ks + "\ntable inet surflare {}\n")
            run_cmd("nft", "add", "element", "inet", "sw_lan_tproxy", "bypass_devices", "{", "192.168.100.55", "}")
            run_cmd("nft", "add", "element", "inet", "sw_lan_tproxy", "cn_domain_ips", "{", "139.196.16.27-150.138.220.221", "}")
            stamp_file.write_text(f"{tpl_md5}  {tpl_file}\n", encoding="utf-8")
            adopt_body = mig_body.split("# 3a)", 1)[0] + """
_cleanup_on_startup || exit 21
[ "$_killswitch_armed" -eq 1 ] || exit 24
if _killswitch_needs_install; then exit 22; fi
if _lan_tproxy_needs_restore; then exit 23; fi
printf 'ADOPT_MIGRATED_OK\\n'
"""
            adopt_res = run_cmd("bash", "-c", adopt_body, str(wd_path))
            _require("ADOPT_MIGRATED_OK" in adopt_res.stdout)
            _require("Startup: tproxy DNS host sets carry legacy interval flag, will restore" in adopt_res.stdout)
            # Check bypass_devices survived and interval is gone in both tables
            bp_dump = run_cmd("nft", "list", "set", "inet", "sw_lan_tproxy", "bypass_devices").stdout
            _require("192.168.100.55" in bp_dump)
            _require(not check_elem("sw_lan_tproxy", "cn_domain_ips", ip_gh))
            for tbl in ("sw_lan_tproxy", "killswitch"):
                for sname in ALL_DNS_CACHE_SETS:
                    _, _, raw = set_elements_and_ranges(tbl, sname)
                    header = raw.split("elements =", 1)[0]
                    _require("interval" not in header and "timeout 1h" in header)

            stop_ev.set()
            summary = {
                "pre_fix_intervals": pre_tp_ranges,
                "pre_fix_ks_intervals": pre_ks_ranges,
                "pre_fix_race_tp_has_gh": pre_tp_has_gh,
                "pre_fix_race_ks_has_gh": pre_ks_has_gh,
                "pre_fix_race_asymmetric": pre_fix_race_asymmetric,
                "pre_fix_manual_fallback_used": pre_fix_manual_fallback_used,
                "pre_fix_blackhole": blackhole_verdict,
                "post_fix_element_counts": set_summary,
                "dataplane": {
                    "github_443": dp_github,
                    "cn1_443": dp_cn1,
                    "dot255_443": dp_dot255,
                    "surflare_control_443": dp_sf,
                    "gmail_587": dp_gm_587,
                    "gmail_465": dp_gm_465,
                    "gmail_443": dp_gm_443,
                    "cn_direct_443": dp_akam,
                    "ts_control_443": dp_ts,
                    "zoro_github_443": dp_zoro_gh,
                    "zoro_cn1_443": dp_zoro_cn,
                },
                "hotadd_sets_verified": ["gmail_smtp", "gmail_smtp6", "surflare_control"],
                "live_migration": "MIGRATED_OK",
                "partial_adopt_migration": "PARTIAL_MIGRATED_OK",
                "adopt_migration": "ADOPT_MIGRATED_OK",
            }
            if out_dir is not None:
                # Same rule as the merge archive: this is evidence, not the verdict.
                try:
                    out_dir.mkdir(parents=True, exist_ok=True)
                    (out_dir / REPRO_ARCHIVE).write_text(
                        json.dumps(summary, indent=2) + "\n", encoding="utf-8"
                    )
                except OSError as ex:
                    print(f"WARN: repro finished but the archive could not be written "
                          f"under {out_dir}: {ex}")
            print("RANGE_WRITER_NETNS_LAB: PASS")
            return 0
        finally:
            for ep in (client, wan):
                try:
                    os.write(ep["cmd_w"], b"QUIT\n")
                    os.close(ep["cmd_w"])
                except OSError:
                    pass
                try:
                    ep["rep_r"].close()
                except OSError:
                    pass
                try:
                    os.waitpid(ep["pid"], 0)
                except OSError:
                    pass


def _strip_zoro_funcs_to_base(base_src, integrated_src):
    """Replace the integrated worktree's pre-84a969fc Zoro span with the base span, so
    the 5-way merge sees the same starting point as the others."""
    b_start = base_src.index("_zoro_mode_loss_alert() {")
    b_end = base_src.index("NFT_LOCK_FILE=", b_start)
    p_start = integrated_src.index("_zoro_mode_loss_alert() {")
    p_end = integrated_src.index("NFT_LOCK_FILE=", p_start)
    return integrated_src[:p_start] + base_src[b_start:b_end] + integrated_src[p_end:]


def effective_patterns(path):
    """The lines of an ignore, attributes, sparse or ancestry file that would act.

    Blank lines and `#` comments do not: `git init` and `git clone` write a six-line
    commented template into info/exclude, so treating any non-empty file as machine state
    refuses clean checkouts. An unreadable file is not harmless, so it comes back as a
    description string rather than an empty list, and callers treat that as tainted too.
    """
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError as ex:
        return f"unreadable ({ex.__class__.__name__})"
    return [
        line for line in text.splitlines()
        if line.strip() and not line.lstrip().startswith("#")
    ]


def _strip_git_config_comment(line):
    """Strip an unquoted `#` or `;` comment from one git-config line."""
    in_quotes = False
    escaped = False
    for idx, ch in enumerate(line):
        if escaped:
            escaped = False
            continue
        if ch == "\\":
            escaped = True
            continue
        if ch == '"':
            in_quotes = not in_quotes
            continue
        if not in_quotes and ch in ("#", ";"):
            return line[:idx]
    return line


def local_git_config_taints(path):
    """Find repo-local git config entries that REPO_CFG cannot safely override.

    Global, XDG and system config files are sealed off by clean_subproc_env(), so only
    repo-local `.git/config` and per-worktree `config.worktree` remain in play. Keys that
    can arm external filter drivers (`filter.*`), pull in arbitrary config files
    (`include`, `includeIf`), redirect a worktree root (`core.worktree`), or flip a
    checked-out repo to bare (`core.bare = true`) are flagged. Standard local entries
    such as `core.bare = false` and `core.hooksPath` (neutralized per checkout) are not.
    Unreadable files fail closed as tainted.
    """
    try:
        text = path.read_text(encoding="utf-8", errors="replace")
    except OSError as ex:
        return [f"{path} is unreadable ({ex.__class__.__name__})"]

    findings = []
    section = ""
    for raw in text.splitlines():
        line = _strip_git_config_comment(raw).strip()
        if not line:
            continue
        if line.startswith("[") and "]" in line:
            close = line.index("]")
            header = line[1:close].strip()
            sec_name = re.split(r"[\s.]", header, maxsplit=1)[0].strip('"').lower()
            section = "core" if header.lower() == "core" else ("" if sec_name == "core" else sec_name)
            if sec_name in ("filter", "include", "includeif"):
                findings.append(f"{path} defines [{header}]")
            line = line[close + 1:].strip()
            if not line:
                continue
        if section == "core":
            if "=" in line:
                key, val = line.split("=", 1)
                key = key.strip().lower()
                val = val.strip().strip('"').lower()
                if key == "worktree":
                    findings.append(f"{path} sets core.worktree")
                elif key == "bare" and val not in ("false", "no", "off", "0"):
                    findings.append(f"{path} sets core.bare={val or '<empty>'}")
            else:
                key = line.strip().lower()
                if key == "worktree":
                    findings.append(f"{path} sets core.worktree")
                elif key == "bare":
                    findings.append(f"{path} sets core.bare=<implicit true>")
    return findings


def _worktree_git_dir(wt):
    """Resolve a worktree's own gitdir from its `.git` file or directory, if readable."""
    dot_git = pathlib.Path(wt) / ".git"
    if dot_git.is_dir():
        return dot_git
    if dot_git.is_file():
        try:
            first = dot_git.read_text(encoding="utf-8", errors="replace").splitlines()[0].strip()
        except (OSError, IndexError):
            return None
        if first.startswith("gitdir:"):
            raw = first[len("gitdir:"):].strip()
            target = pathlib.Path(raw)
            return target if target.is_absolute() else (pathlib.Path(wt) / target).resolve()
    return None


def collect_local_git_state(git_common, worktree_paths=(), scratch_git=None):
    """Collect active machine-local git state that REPO_CFG cannot override."""
    git_common = pathlib.Path(git_common)
    tainted = []

    pattern_files = [
        git_common / "info" / "exclude",
        git_common / "info" / "attributes",
        git_common / "info" / "sparse-checkout",
        git_common / "info" / "grafts",
        git_common / "shallow",
    ]
    if scratch_git is not None:
        pattern_files.append(pathlib.Path(scratch_git) / "info" / "attributes")

    for candidate in pattern_files:
        if not candidate.exists():
            continue
        patterns = effective_patterns(candidate)
        if isinstance(patterns, str):
            tainted.append(f"{candidate} is {patterns}")
        elif patterns:
            tainted.append(f"{candidate} holds {len(patterns)} pattern(s)")

    config_files = []
    seen_cfg = set()

    def add_cfg(cfg_path):
        if cfg_path.exists():
            key = str(cfg_path.resolve()) if cfg_path.is_symlink() else str(cfg_path)
            if key not in seen_cfg:
                seen_cfg.add(key)
                config_files.append(cfg_path)

    add_cfg(git_common / "config")
    add_cfg(git_common / "config.worktree")
    for wt in worktree_paths:
        gd = _worktree_git_dir(wt)
        if gd is not None:
            add_cfg(gd / "config.worktree")

    for cfg_path in config_files:
        tainted.extend(local_git_config_taints(cfg_path))
    return tainted


def _first_stderr_line(ex):
    """Extract git's actual stderr diagnostic from a run_cmd RuntimeError, if present."""
    msg = str(ex).strip()
    if not msg:
        return ex.__class__.__name__
    marker = "\nstderr="
    if marker in msg:
        stderr_part = msg.split(marker, 1)[1].strip()
        if stderr_part:
            return stderr_part.splitlines()[0].strip()
    return msg.splitlines()[0].strip()


def merge_check(out_dir, allow_local_state=False):
    """Verify zero-conflict merges with release contract, client monitoring,
    SmartDNS recovery, first-fault, integrated, and the 5-way combination."""
    base_commit = "b9ae290529349240d689625df379cf411baf5dd1"
    wt_root = (
        REPO_ROOT.parents[1] / ".worktrees"
        if REPO_ROOT.parent.name == ".worktrees"
        else REPO_ROOT / ".worktrees"
    )
    siblings = {
        "release-contract": wt_root / "easylan-phase1-release-contract",
        "client-monitoring": wt_root / "easylan-client-monitoring",
        "smartdns-recovery": wt_root / "easylan-smartdns-recovery",
        "first-fault-alert": wt_root / "easylan-first-fault-alert",
        "integrated": wt_root / "easylan-agy-integrated",
    }
    # A plain directory here is worse than a missing one: git -C walks up to the main
    # repository, so the merge compares a tree with itself and reports a clean pass.
    missing = sorted(
        path.name
        for path in siblings.values()
        if not path.is_dir() or not (path / ".git").exists()
    )
    if missing:
        # These worktrees exist only on the machine that assembled the merge and are
        # removed once the work is delivered, so a run here cannot check the merge at
        # all. Name what is unusable and the root it was expected under. The archive
        # was already cleared before either mode started.
        print(
            f"SKIP: merge-check needs each sibling under {wt_root} to be a git worktree; "
            f"missing or not a worktree: {', '.join(missing)}"
        )
        return 2

    try:
        td_ctx = tempfile.TemporaryDirectory()
    except OSError as ex:
        print(f"SKIP: merge-check cannot create scratch workspace: {ex}")
        return 2

    with td_ctx as td:
        tdir = pathlib.Path(td)
        scratch_git = tdir / "scratch.git"
        # An empty template directory means git copies no hooks, no info/exclude and no
        # info/attributes into the scratch repository, so a template directory cannot
        # inject anything into the trees this function builds.
        empty_dir = tdir / "empty"
        empty_dir.mkdir()
        # Subprocesses must not inherit git, shell startup or Python override variables.
        # clean_subproc_env() strips GIT_*, PYTHON*, BASH_ENV/ENV/BASHOPTS/SHELLOPTS and
        # XDG_CONFIG_*, then seals global, XDG and system git config with
        # GIT_CONFIG_GLOBAL=/dev/null, GIT_CONFIG_NOSYSTEM=1 and GIT_ATTR_NOSYSTEM=1.
        # REPO_CFG pins the remaining per-invocation knobs against repo-local config, and
        # collect_local_git_state() refuses machine-local git-dir files and unpinnable
        # repo-local directives unless --allow-local-state is passed.
        repo_env = clean_subproc_env()

        # These two run before any guard could speak, and they are where a wrong-shape
        # run would surface: git refuses another user's checkout with "dubious
        # ownership" (exit 128), and a host without git raises FileNotFoundError.
        # run_cmd turns both into exceptions, which would leave a traceback and rc 1
        # where the rest of this function reports SKIP and rc 2.
        try:
            run_cmd(
                "git", *REPO_CFG, "init", "--bare", f"--template={empty_dir}",
                str(scratch_git), env=repo_env,
            )
            git_common = run_cmd(
                "git", *REPO_CFG, "-C", str(REPO_ROOT), "rev-parse",
                "--path-format=absolute", "--git-common-dir",
                env=repo_env,
            ).stdout.strip()
        except (RuntimeError, OSError) as ex:
            print(
                "SKIP: merge-check cannot read this repository: "
                f"{_first_stderr_line(ex)}"
                "; it needs a checkout this user owns and a working git"
            )
            return 2

        tainted = collect_local_git_state(
            git_common,
            worktree_paths=(REPO_ROOT, *siblings.values()),
            scratch_git=scratch_git,
        )
        if tainted:
            detail = "; ".join(tainted)
            detail += ". Machine-local git state is not repository content, so a verdict "
            detail += "here would describe this machine rather than the tree"
            if not allow_local_state:
                print(
                    "SKIP: machine-local git state can change this verdict: " + detail
                    + "; clean it, or pass --allow-local-state to accept the risk"
                )
                return 2
            print(f"WARN: proceeding with machine-local git state in play: {detail}")

        try:
            (scratch_git / "objects" / "info" / "alternates").write_text(
                str(pathlib.Path(git_common) / "objects") + "\n", encoding="utf-8"
            )
        except OSError as ex:
            print(f"SKIP: merge-check cannot wire scratch alternates: {ex}")
            return 2
        env_scratch = dict(
            repo_env,
            GIT_DIR=str(scratch_git),
            GIT_AUTHOR_NAME="Lab",
            GIT_AUTHOR_EMAIL="lab@example.invalid",
            GIT_COMMITTER_NAME="Lab",
            GIT_COMMITTER_EMAIL="lab@example.invalid",
        )

        base_tree = run_cmd(
            "git", *REPO_CFG, "-C", str(REPO_ROOT), "rev-parse", f"{base_commit}^{{tree}}", env=repo_env
        ).stdout.strip()

        def write_worktree_into_scratch(wt, overrides=None):
            ov = overrides or {}
            with tempfile.NamedTemporaryFile() as idx:
                e = dict(env_scratch, GIT_INDEX_FILE=idx.name)
                head_tree = run_cmd("git", *REPO_CFG, "-C", str(wt), "rev-parse", "HEAD^{tree}", env=repo_env).stdout.strip()
                run_cmd("git", *REPO_CFG, f"--work-tree={wt}", "read-tree", head_tree, env=e, cwd=str(wt))
                raw_z = subprocess.check_output(
                    ["git", *REPO_CFG, "-C", str(wt), "status", "--porcelain=v1", "-z", "-uall"],
                    env=repo_env,
                )
                tokens = raw_z.split(b"\x00")
                i = 0
                while i < len(tokens):
                    rec = tokens[i]
                    i += 1
                    if not rec:
                        continue
                    st = rec[:2].decode("utf-8", errors="replace")
                    p = rec[3:].decode("utf-8", errors="surrogateescape")
                    if st[0] in ("R", "C") and i < len(tokens):
                        # Next NUL token is original path in -z output
                        orig_p = tokens[i].decode("utf-8", errors="surrogateescape")
                        i += 1
                        if orig_p != "CLAUDE.md" and not orig_p.startswith(".planning/") and orig_p not in ov:
                            run_cmd("git", *REPO_CFG, f"--work-tree={wt}", "update-index", "--remove", orig_p, env=e, cwd=str(wt))
                    if p == "CLAUDE.md" or p.startswith(".planning/") or p in ov:
                        continue
                    if "D" in st:
                        run_cmd("git", *REPO_CFG, f"--work-tree={wt}", "update-index", "--remove", p, env=e, cwd=str(wt))
                    elif (wt / p).is_file() or (wt / p).is_symlink():
                        run_cmd("git", *REPO_CFG, f"--work-tree={wt}", "update-index", "--add", p, env=e, cwd=str(wt))
                for rel, content in ov.items():
                    blob = run_cmd("git", *REPO_CFG, "hash-object", "-w", "--stdin", input_text=content, env=e).stdout.strip()
                    mode = "100755" if rel.endswith(".sh") else "100644"
                    run_cmd("git", *REPO_CFG, "update-index", "--cacheinfo", f"{mode},{blob},{rel}", env=e)
                tree = run_cmd("git", *REPO_CFG, f"--work-tree={wt}", "write-tree", env=e, cwd=str(wt)).stdout.strip()
                commit = run_cmd(
                    "git", *REPO_CFG, "commit-tree", tree, "-p", base_commit, "-m", wt.name, env=e
                ).stdout.strip()
                return commit, tree

        candidate_commit, candidate_tree = write_worktree_into_scratch(REPO_ROOT)
        _require(candidate_tree != base_tree, "range-writer candidate tree unexpectedly matches base")
        sib_commits = {}
        results = {}
        for name, wt in siblings.items():
            sc, st = write_worktree_into_scratch(wt)
            _require(st != base_tree, f"sibling {name} tree unexpectedly matches base ({st})")
            sib_commits[name] = sc
            res = run_cmd(
                "git", *REPO_CFG, "merge-tree", "--write-tree", f"--merge-base={base_commit}", candidate_commit, sc,
                check=False, env=env_scratch,
            )
            results[f"range-writer+{name}"] = {
                "rc": res.returncode,
                "sib_tree": st,
                "tree": res.stdout.strip().splitlines()[0] if res.returncode == 0 else res.stderr,
            }
            _require(res.returncode == 0, f"Merge conflict range-writer+{name}: {res.stdout}\n{res.stderr}")

        # 5-way integration: normalized integrated + first-fault + range writer
        # combined with git merge-tree --write-tree
        base_wd = run_cmd(
            "git", *REPO_CFG, "-C", str(REPO_ROOT), "show", f"{base_commit}:surflare_watchdog.sh", env=repo_env
        ).stdout
        base_uplink = run_cmd(
            "git", *REPO_CFG, "-C", str(REPO_ROOT), "show", f"{base_commit}:tests/test_zoro_uplink_alert.sh",
            env=repo_env,
        ).stdout
        base_shfmt = run_cmd(
            "git", *REPO_CFG, "-C", str(REPO_ROOT), "show", f"{base_commit}:scripts/shfmt-baseline.txt",
            env=repo_env,
        ).stdout
        integrated_norm_c, _ = write_worktree_into_scratch(
            siblings["integrated"],
            overrides={
                "surflare_watchdog.sh": _strip_zoro_funcs_to_base(
                    base_wd, (siblings["integrated"] / "surflare_watchdog.sh").read_text(encoding="utf-8")
                ),
                "tests/test_zoro_uplink_alert.sh": base_uplink,
                "scripts/shfmt-baseline.txt": base_shfmt,
            },
        )
        m1 = run_cmd(
            "git", *REPO_CFG, "merge-tree", "--write-tree", f"--merge-base={base_commit}",
            integrated_norm_c, sib_commits["first-fault-alert"], check=False, env=env_scratch,
        )
        _require(m1.returncode == 0, f"5-way merge conflict (integrated + first-fault): {m1.stdout}\n{m1.stderr}")
        t1 = m1.stdout.strip().splitlines()[0]
        cm1 = run_cmd(
            "git", *REPO_CFG, "commit-tree", t1, "-p", integrated_norm_c, "-p", sib_commits["first-fault-alert"],
            "-m", "integrated+first-fault", env=env_scratch,
        ).stdout.strip()
        m2 = run_cmd(
            "git", *REPO_CFG, "merge-tree", "--write-tree", f"--merge-base={base_commit}",
            cm1, candidate_commit, check=False, env=env_scratch,
        )
        _require(m2.returncode == 0, f"5-way merge conflict adding the range writer: {m2.stdout}\n{m2.stderr}")
        merged_tree = m2.stdout.strip().splitlines()[0]

        merged_dir = tdir / "merged5"
        merged_dir.mkdir()
        # The only call in this function that runs a hook, so it also pins hooksPath
        # to the empty template directory.
        run_cmd(
            "git", *REPO_CFG, "-c", f"core.hooksPath={empty_dir}",
            f"--work-tree={merged_dir}", "checkout", merged_tree, "--", ".",
            env=env_scratch, cwd=str(merged_dir),
        )
        run_cmd(
            "bash", "--noprofile", "--norc", "-n",
            str(merged_dir / "surflare_watchdog.sh"),
            env=repo_env,
        )
        wd_lines = (merged_dir / "surflare_watchdog.sh").read_text(encoding="utf-8")
        m_ks = re.search(r"^_killswitch_needs_install\(\) \{\n.*?\n^\}", wd_lines, re.M | re.S)
        _require(m_ks, "missing _killswitch_needs_install in 5-way merge")
        ks_len = len(m_ks.group(0).splitlines())
        _require(ks_len <= 60, f"_killswitch_needs_install in 5-way merge grew to {ks_len} > 60 lines")
        _require(
            "# nft get element (exact kernel set membership check on cn_domain_ips)" in wd_lines,
            "missing cn_domain_ips exact membership check comment in 5-way merge",
        )

        # Resolve shfmt via PATH, falling back to ~/.local/bin/shfmt only for SHFMT
        # itself. Do not prepend ~/.local/bin to PATH, which would let a local binary
        # shadow python3 or bash when running the gate script.
        shfmt_bin = shutil.which("shfmt", path=repo_env.get("PATH")) or str(
            pathlib.Path.home() / ".local" / "bin" / "shfmt"
        )
        env_gate = dict(repo_env, SHFMT=shfmt_bin)
        run_cmd(
            "bash", "--noprofile", "--norc",
            str(merged_dir / "scripts/check-nft-locked-writes.sh"),
            cwd=str(merged_dir), env=env_gate,
        )

        # A run that accepted machine-local state must say so in the artifact, or the
        # evidence reads exactly like one that had nothing to accept.
        results["machine_local_state"] = tainted or "none"
        results["5way"] = {
            "rc": 0,
            "tree": merged_tree,
            "killswitch_needs_install_lines": ks_len,
            "nft_write_sites": "OK",
        }
        if out_dir is not None:
            # The archive is evidence, not the verdict. Failing to write it must not
            # turn a completed merge into a traceback with no output.
            try:
                out_dir.mkdir(parents=True, exist_ok=True)
                (out_dir / MERGE_ARCHIVE).write_text(
                    json.dumps(results, indent=2) + "\n", encoding="utf-8"
                )
            except OSError as ex:
                print(f"WARN: merge finished but the archive could not be written under "
                      f"{out_dir}: {ex}")
        print(json.dumps(results, indent=2))
        print(
                "RANGE_WRITER_MERGE_CHECK: PASS"
                + (" (machine-local git state accepted)" if allow_local_state and tainted else "")
            )
        return 0


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--repro-and-fix", action="store_true")
    parser.add_argument("--merge-check", action="store_true")
    parser.add_argument(
        "--allow-local-state",
        action="store_true",
        help="proceed even when the git directory carries active machine-local state (excludes, attributes, sparse, grafts, shallow, or unpinnable local config)",
    )
    parser.add_argument("--out-dir", type=pathlib.Path, default=None)
    args = parser.parse_args()
    if not args.repro_and_fix and not args.merge_check:
        parser.error("specify --repro-and-fix and/or --merge-check")
    # A run either verifies the merge or states that it cannot, whichever mode ends up
    # running. Clear the archives before either mode starts: clearing them inside
    # merge_check alone would leave an earlier pass standing whenever the other mode
    # fails first and merge_check is never reached. When the directory refuses the
    # removal the archive stays on disk, which no amount of code here can change; the
    # run then reports a skip naming the archive it could not clear, so the leftover is
    # visible at the exit code and in the message rather than silently believed.
    if args.out_dir is not None:
        requested = [
            archive
            for archive, wanted in ((REPRO_ARCHIVE, args.repro_and_fix),
                                    (MERGE_ARCHIVE, args.merge_check))
            if wanted
        ]
        for archive in requested:
            try:
                (args.out_dir / archive).unlink()
            except FileNotFoundError:
                pass
            except OSError as ex:
                print(f"SKIP: cannot clear the previous {archive} under {args.out_dir}: {ex}")
                sys.exit(2)

    # Two different things suppress in this loop, and they are not the same rule: a
    # failure stops the remaining modes because its verdict already decides the run,
    # while a skip does not, because the other mode still has something to report.
    # A failure outranks a skip at the end: exit 2 says nothing was verified, which
    # would bury a real failure, so it is only used when nothing failed.
    rc = 0
    skipped = 0
    modes = (
        (args.repro_and_fix, repro_and_fix, {}),
        (args.merge_check, merge_check, {"allow_local_state": args.allow_local_state}),
    )
    for wanted, mode, extra in modes:
        if not wanted or rc != 0:
            continue
        r = mode(args.out_dir, **extra)
        if r == 2:
            skipped += 1
        elif r != 0:
            rc = r
    if rc == 0 and skipped:
        rc = 2
    sys.exit(rc)


if __name__ == "__main__":
    main()
