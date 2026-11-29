#!/usr/bin/env python3
"""Unit tests and fix-site bug injections for the range writer."""
import argparse
import os
import pathlib
import re
import shutil
import subprocess
import tempfile

import lib_set_block

REPO_ROOT = pathlib.Path(__file__).resolve().parents[1]
DNS_SETS_V4 = ("cn_domain_ips", "gmail_smtp", "surflare_control")
DNS_SETS_V6 = ("cn6_domain_ips", "gmail_smtp6")
ALL_DNS_SETS = ("cn_domain_ips", "cn6_domain_ips", "gmail_smtp", "gmail_smtp6", "surflare_control")


def extract_func(src, name):
    lines = src.splitlines(keepends=True)
    header = f"{name}() {{"
    start = None
    heredoc_end = None
    strip_tabs = False
    for idx, ln in enumerate(lines):
        if start is None:
            if ln.rstrip("\r\n") == header:
                start = idx
            continue
        if heredoc_end is not None:
            cur = ln.lstrip("\t") if strip_tabs else ln
            if cur.rstrip("\r\n") == heredoc_end:
                heredoc_end = None
                strip_tabs = False
            continue
        if not ln.lstrip().startswith("#"):
            m_hd = re.search(r"<<(-?)\s*['\"]?([A-Za-z_][A-Za-z0-9_]*)['\"]?(?:\s|$)", ln)
            if m_hd:
                strip_tabs = bool(m_hd.group(1))
                heredoc_end = m_hd.group(2)
                continue
        if ln.rstrip("\r\n") == "}":
            return "".join(lines[start : idx + 1])
    raise AssertionError(f"function {name} not found")


def extract_killswitch_heredoc(src):
    m = re.search(
        r"cat > \"\$_ks_tmp\" << 'NFTEOF'\n(destroy table inet killswitch\n.*?)\nNFTEOF",
        src,
        re.S,
    )
    assert m, "_install_killswitch heredoc not found"
    return m.group(1)


def assert_set_flags_timeout_no_interval(masked_body, label):
    assert re.search(r"\bflags\b", masked_body), f"{label}: missing flags declaration"
    flags_m = re.search(r"\bflags\s+([^;\n]+)", masked_body)
    assert flags_m, f"{label}: unparseable flags line in {masked_body!r}"
    flag_words = [w.strip() for w in flags_m.group(1).split(",") if w.strip()]
    assert "timeout" in flag_words, f"{label}: missing timeout flag ({flag_words})"
    assert "interval" not in flag_words, f"{label}: forbidden interval flag present ({flag_words})"
    assert "dynamic" not in flag_words, f"{label}: unexpected dynamic flag ({flag_words})"
    assert re.search(r"\btimeout\s+1h\b", masked_body), f"{label}: expected timeout 1h ({masked_body!r})"


def assert_set_has_interval(masked_body, label):
    flags_m = re.search(r"\bflags\s+([^;\n]+)", masked_body)
    assert flags_m, f"{label}: missing flags on prefix set"
    flag_words = [w.strip() for w in flags_m.group(1).split(",") if w.strip()]
    assert "interval" in flag_words, f"{label}: prefix set lost interval flag ({flag_words})"


def check_static_tree(root):
    rule_path = root / "router/rule/surflare-lan-tproxy.nft"
    global_path = root / "router/global/surflare-lan-tproxy.nft"
    wd_path = root / "surflare_watchdog.sh"
    rule_txt = rule_path.read_text(encoding="utf-8")
    global_txt = global_path.read_text(encoding="utf-8")
    wd_txt = wd_path.read_text(encoding="utf-8")
    ks_txt = extract_killswitch_heredoc(wd_txt)

    # 1. Both tproxy templates: all 5 DNS sets non-interval, 3 prefix sets keep interval, plus non-comment parity
    def flat_non_comment(t):
        return [ln for ln in t.splitlines() if ln.strip() and not ln.lstrip().startswith("#")]

    for label, txt in (("rule.nft", rule_txt), ("global.nft", global_txt), ("killswitch_heredoc", ks_txt)):
        masked = lib_set_block.strip_and_scan(txt)
        for sname in ALL_DNS_SETS:
            body = lib_set_block.extract_block(masked, sname)
            assert body is not None, f"{label}: missing set {sname}"
            want_fam = "ipv4_addr" if sname in DNS_SETS_V4 else "ipv6_addr"
            assert re.search(rf"\btype\s+{want_fam}\b", body), f"{label}/{sname}: wrong family"
            assert_set_flags_timeout_no_interval(body, f"{label}/{sname}")
        for pname in ("cn_direct", "cn6_direct", "ts_control") if label != "killswitch_heredoc" else (
            "bypass_ipv4", "bypass_ipv6", "ts_control", "lan_ranges", "lan6_ranges"
        ):
            pbody = lib_set_block.extract_block(masked, pname)
            assert pbody is not None, f"{label}: missing prefix set {pname}"
            assert_set_has_interval(pbody, f"{label}/{pname}")

    assert flat_non_comment(rule_txt) == flat_non_comment(global_txt), "rule and global tproxy templates drifted"

    # 2. Hot-add nft add set declarations inside surflare_watchdog.sh
    for fn_name, sname, fam in (
        ("_ensure_gmail_smtp_ks", "gmail_smtp", "ipv4_addr"),
        ("_ensure_gmail_smtp_ks", "gmail_smtp6", "ipv6_addr"),
        ("_ensure_surflare_control_ks", "surflare_control", "ipv4_addr"),
    ):
        fn_body = extract_func(wd_txt, fn_name)
        no_comment_fn = "\n".join(
            ln for ln in fn_body.splitlines() if not ln.lstrip().startswith("#")
        )
        m_q = re.search(
            rf"nft\s+add\s+set\s+inet\s+killswitch\s+{re.escape(sname)}(?:\s|\\\n)*'([^']+)'",
            no_comment_fn,
        )
        assert m_q, f"{fn_name}: missing quoted nft add set for {sname}"
        q_body = m_q.group(1)
        assert re.search(rf"\btype\s+{fam}\b", q_body), f"{fn_name}/{sname}: wrong family"
        assert_set_flags_timeout_no_interval(q_body, f"{fn_name}/{sname}")

    # 3. _killswitch_needs_install length <= 60, which keeps the install branch short
    #    enough that the limit stays a real limit rather than a formality
    ks_needs_fn = extract_func(wd_txt, "_killswitch_needs_install")
    assert len(ks_needs_fn.splitlines()) <= 60, f"_killswitch_needs_install too long: {len(ks_needs_fn.splitlines())}"

    # 4. Defense-in-depth guard stays intact
    assert "_guard_cn_domain_ranges() {" in wd_txt


def run_behavioral_tests(root, verbose=True):
    wd_path = root / "surflare_watchdog.sh"
    wd_txt = wd_path.read_text(encoding="utf-8")
    rule_tpl = (root / "router/rule/surflare-lan-tproxy.nft").read_text(encoding="utf-8")
    ks_needs_fn = extract_func(wd_txt, "_killswitch_needs_install")
    ks_install_fn = extract_func(wd_txt, "_install_killswitch")
    clear_stamp_fn = extract_func(wd_txt, "_clear_zoro_restore_stamp")
    tp_has_legacy_fn = extract_func(wd_txt, "_tproxy_has_legacy_interval_sets")
    tp_restore_fn = extract_func(wd_txt, "_restore_tproxy")
    tp_needs_fn = extract_func(wd_txt, "_lan_tproxy_needs_restore")
    startup_fn = extract_func(wd_txt, "_cleanup_on_startup")
    gmail_fn = extract_func(wd_txt, "_ensure_gmail_smtp_ks")
    ctrl_fn = extract_func(wd_txt, "_ensure_surflare_control_ks")

    bb_path = shutil.which("busybox") or (
        "/usr/bin/busybox" if pathlib.Path("/usr/bin/busybox").exists() else None
    )
    assert bb_path, "busybox binary required to verify BusyBox awk parity"

    with tempfile.TemporaryDirectory() as td:
        tmp = pathlib.Path(td)
        fake_bin = tmp / "bin"
        fake_bin.mkdir()
        bb_bin = tmp / "bb_bin"
        bb_bin.mkdir()
        os.symlink(bb_path, bb_bin / "awk")

        # Stateful nft stub configurable via env KS_DUMP / TP_DUMP / TP_APPLY_TARGET / KS_APPLY_TARGET
        nft_stub = fake_bin / "nft"
        nft_stub.write_text(
            """#!/bin/bash
[ -n "${NFT_LOG:-}" ] && printf '%s\\n' "$*" >> "$NFT_LOG"
case "$1" in
-f)
    if [ -n "${TP_APPLY_TARGET:-}" ] && [ -f "$2" ] && grep -q 'destroy table inet sw_lan_tproxy' "$2" 2>/dev/null; then
        grep -v '^destroy table inet sw_lan_tproxy$' "$2" > "$TP_APPLY_TARGET"
    fi
    if [ -n "${KS_APPLY_TARGET:-}" ] && [ -f "$2" ] && grep -q 'destroy table inet killswitch' "$2" 2>/dev/null; then
        cp "$2" "$KS_APPLY_TARGET"
    fi
    exit 0 ;;
esac
case "$1 $2" in
"list tables")
    [ "${HAS_KS:-1}" = 1 ] && echo "table inet killswitch"
    [ "${HAS_TP:-1}" = 1 ] && echo "table inet sw_lan_tproxy"
    [ "${HAS_SF:-1}" = 1 ] && echo "table inet surflare"
    exit 0 ;;
"list table")
    if [ "$4" = "killswitch" ]; then
        [ "${HAS_KS:-1}" = 1 ] || exit 1
        cat "$KS_DUMP"
        exit 0
    elif [ "$4" = "sw_lan_tproxy" ]; then
        [ "${HAS_TP:-1}" = 1 ] || exit 1
        cat "$TP_DUMP"
        exit 0
    elif [ "$4" = "surflare" ]; then
        [ "${HAS_SF:-1}" = 1 ] || exit 1
        exit 0
    else
        exit 1
    fi ;;
"list chain")
    if [ "$4" = "sw_lan_tproxy" ] && [ "$5" = "prerouting" ]; then
        if [ "${USE_TP_DUMP_CHAIN:-0}" = 1 ]; then
            grep -v '^[[:space:]]*#' "$TP_DUMP"
        else
            [ "${TP_TOMB:-0}" = 1 ] && echo 'reject with tcp reset' || echo 'tproxy ip to :10800'
        fi
        exit 0
    elif [ "$4" = "killswitch" ] && [ "$5" = "forward" ]; then
        cat "${KS_FWD_DUMP:-$KS_DUMP}"
        exit 0
    fi ;;
"add set"|"add element"|"add rule"|"insert rule"|"delete table")
    exit 0 ;;
esac
exit 0
""",
            encoding="utf-8",
        )
        nft_stub.chmod(0o755)

        def make_ks_dump(legacy_set=None, multiline=False, with_elements=False, decoy=False, omit_flags_on_clean=False):
            lines = [
                "table inet killswitch {",
                "\tchain forward {",
                "\t\treject with icmp host-unreachable",
                "\t}",
                "\tchain output {",
                "\t\treject with icmp port-unreachable",
                "\t}",
                "\tset derp_asia { type ipv4_addr; elements = { 101.132.101.215 } }",
                "\tset ts_control { type ipv4_addr; flags interval; elements = { 192.200.0.0/24 } }",
            ]
            for s in ALL_DNS_SETS:
                fam = "ipv4_addr" if s in DNS_SETS_V4 else "ipv6_addr"
                fl = "flags interval,timeout" if s == legacy_set else ("" if omit_flags_on_clean else "flags timeout")
                el = (
                    "\t\telements = { 1.1.1.1 expires 59m59s }"
                    if (with_elements and s in DNS_SETS_V4)
                    else ""
                )
                if multiline:
                    lines.append(f"\tset {s} {{")
                    lines.append(f"\t\ttype {fam}")
                    if fl:
                        lines.append(f"\t\t{fl}")
                    lines.append("\t\ttimeout 1h")
                    if el:
                        lines.append(el)
                    lines.append("\t}")
                else:
                    fl_part = f" {fl};" if fl else ""
                    lines.append(f"\tset {s} {{ type {fam};{fl_part} timeout 1h; }}")
            if decoy:
                lines.append("\t# set cn_domain_ips { flags interval, timeout; }")
                lines.append("\tset cn_domain_ips_extra { type ipv4_addr; flags interval; }")
            lines.append("}")
            return "\n".join(lines) + "\n"

        def make_tp_dump(legacy_set=None, multiline=False, decoy=False):
            lines = [
                "table inet sw_lan_tproxy {",
                "\tset ts_control { type ipv4_addr; flags interval; elements = { 192.200.0.0/24 } }",
                "\tset cn_direct { type ipv4_addr; flags interval; }",
            ]
            for s in ALL_DNS_SETS:
                fam = "ipv4_addr" if s in DNS_SETS_V4 else "ipv6_addr"
                fl = "flags interval,timeout" if s == legacy_set else "flags timeout"
                if multiline:
                    lines.append(f"\tset {s} {{")
                    lines.append(f"\t\ttype {fam}")
                    lines.append(f"\t\t{fl}")
                    lines.append("\t\ttimeout 1h")
                    lines.append("\t}")
                else:
                    lines.append(f"\tset {s} {{ type {fam}; {fl}; timeout 1h; }}")
            if decoy:
                lines.append("\t# set gmail_smtp { flags interval, timeout; }")
                lines.append("\tset cn_domain_ips_custom { type ipv4_addr; flags interval; }")
            lines.append("}")
            return "\n".join(lines) + "\n"

        ks_dump_p = tmp / "ks.dump"
        tp_dump_p = tmp / "tp.dump"
        tpl_p = tmp / "tpl.nft"
        tpl_p.write_text(rule_tpl, encoding="utf-8")
        stamp_p = tmp / "tproxy.stamp"
        md5 = subprocess.check_output(["md5sum", str(tpl_p)], text=True).split()[0]
        stamp_p.write_text(f"{md5}  /etc/surflare-lan-tproxy.nft\n", encoding="utf-8")

        def run_ks_check(dump_text, mask=0o022, path_prefix=""):
            ks_dump_p.write_text(dump_text, encoding="utf-8")
            body = (
                f"umask {mask:03o}\nlog() {{ :; }}\n_killswitch_armed=1\n"
                + ks_needs_fn
                + '\nif _killswitch_needs_install; then echo "0 $_killswitch_armed"; else echo "1 $_killswitch_armed"; fi\n'
            )
            env = {
                "PATH": f"{path_prefix}{fake_bin}:/usr/local/bin:/usr/bin:/bin",
                "KS_DUMP": str(ks_dump_p),
            }
            res = subprocess.run(["bash", "-c", body, str(wd_path)], env=env, text=True, capture_output=True, check=True)
            return res.stdout.strip()

        def run_tp_check(dump_text, disk_tpl_path, path_prefix="", md5_ts=None, stamp_override=None):
            tp_dump_p.write_text(dump_text, encoding="utf-8")
            if stamp_override is not None:
                stamp_p.write_text(stamp_override, encoding="utf-8")
            elif disk_tpl_path.is_file():
                m = subprocess.check_output(["md5sum", str(disk_tpl_path)], text=True).split()[0]
                stamp_p.write_text(f"{m}  {disk_tpl_path}\n", encoding="utf-8")
            ts_expr = "$(date +%s)" if md5_ts is None else str(md5_ts)
            script = tmp / "run_tp.sh"
            script.write_text(
                f'log() {{ :; }}\nTPROXY_NFT_STAMP="{stamp_p}"\n_tproxy_md5_check_ts={ts_expr}\n'
                f'SURFLARE_LAN_TPROXY_NFT="{disk_tpl_path}"\n'
                + tp_has_legacy_fn + "\n" + tp_needs_fn
                + "\n_lan_tproxy_needs_restore\n",
                encoding="utf-8",
            )
            env = {
                "PATH": f"{path_prefix}{fake_bin}:/usr/local/bin:/usr/bin:/bin",
                "TP_DUMP": str(tp_dump_p),
            }
            return subprocess.run(["bash", str(script)], env=env, text=True, capture_output=True, check=False).returncode

        # Negative and edge-case templates used by both _lan_tproxy_needs_restore and _cleanup_on_startup
        tpl_with_comment = tmp / "tpl_comment.nft"
        tpl_with_comment.write_text("# flags interval, timeout comment only\n" + rule_tpl, encoding="utf-8")
        empty_tpl = tmp / "empty.nft"
        empty_tpl.write_text("", encoding="utf-8")
        legacy_disk_tpl = tmp / "legacy.nft"
        legacy_disk_tpl.write_text(rule_tpl.replace("flags timeout;", "flags interval, timeout;"), encoding="utf-8")
        notable_tpl = tmp / "notable.nft"
        notable_tpl.write_text("# no table\n", encoding="utf-8")
        wrong_table_tpl = tmp / "wrong_table.nft"
        wrong_table_tpl.write_text(
            rule_tpl.replace("table inet sw_lan_tproxy {", "table inet killswitch {", 1),
            encoding="utf-8",
        )
        partial_tpl = tmp / "partial.nft"
        partial_tpl.write_text(re.sub(r"set surflare_control \{.*?\}", "", rule_tpl, flags=re.S), encoding="utf-8")
        dup_set_tpl = tmp / "dup_set.nft"
        dup_set_tpl.write_text(
            rule_tpl.replace(
                "table inet sw_lan_tproxy {",
                "table inet sw_lan_tproxy {\n\tset cn_domain_ips { type ipv4_addr; flags timeout; timeout 1h; }",
                1,
            ),
            encoding="utf-8",
        )
        unclosed_set_tpl = tmp / "unclosed_set.nft"
        unclosed_set_tpl.write_text(
            "table inet sw_lan_tproxy {\n"
            "\tset cn_domain_ips { type ipv4_addr; flags timeout; timeout 1h; }\n"
            "\tset cn6_domain_ips { type ipv6_addr; flags timeout; timeout 1h; }\n"
            "\tset gmail_smtp { type ipv4_addr; flags timeout; timeout 1h; }\n"
            "\tset gmail_smtp6 { type ipv6_addr; flags timeout; timeout 1h; }\n"
            "\tset surflare_control { type ipv4_addr; flags timeout; timeout 1h;\n",
            encoding="utf-8",
        )
        bad_tpls = (
            tmp / "missing.nft",
            empty_tpl,
            legacy_disk_tpl,
            notable_tpl,
            wrong_table_tpl,
            partial_tpl,
            dup_set_tpl,
            unclosed_set_tpl,
        )

        def run_adopt(
            ks_dump_text,
            tp_dump_text,
            disk_tpl_path,
            stamp_dir=None,
            path_prefix="",
            ks_install_rc=0,
            restore_rc=0,
            stamp_override=None,
        ):
            ks_dump_p.write_text(ks_dump_text, encoding="utf-8")
            tp_dump_p.write_text(tp_dump_text, encoding="utf-8")
            calls_p = tmp / "adopt.calls"
            if calls_p.exists():
                calls_p.unlink()
            # Stamp matches disk_tpl_path unless overridden so md5 check does not mask legacy-interval cases
            if stamp_override is not None:
                stamp_p.write_text(stamp_override, encoding="utf-8")
            elif disk_tpl_path.is_file():
                m = subprocess.check_output(["md5sum", str(disk_tpl_path)], text=True).split()[0]
                stamp_p.write_text(f"{m}  {disk_tpl_path}\n", encoding="utf-8")
            else:
                stamp_p.write_text("deadbeef\n", encoding="utf-8")
            if stamp_dir is None:
                zs_dir = str(tmp / "zs_default")
                pathlib.Path(zs_dir).mkdir(parents=True, exist_ok=True)
            else:
                zs_dir = str(stamp_dir)
            runner = tmp / "adopt.sh"
            runner.write_text(
                f"""#!/bin/bash
set -u
PLATFORM=router
CALLS="{calls_p}"
PIDFILE="{tmp}/pid"
RESTART_MARKER="{tmp}/restart"
DWELL_HISTORY="{tmp}/dwell"
TPROXY_NFT_STAMP="{stamp_p}"
PROXY_LOG="{tmp}/proxy.log"
SURFLARE_LAN_TPROXY_NFT="{disk_tpl_path}"
ZORO_ALERT_STAMP_DIR="{zs_dir}"
_killswitch_armed=0
record() {{ printf '%s\\n' "$*" >> "$CALLS"; }}
log() {{ record "log:$*"; }}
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
_install_killswitch() {{ record install_killswitch; return {ks_install_rc}; }}
_update_killswitch_server_ips() {{ record update_ks_server_ips; }}
_setup_chnroute() {{ record setup_chnroute; }}
_ensure_dns_enforce() {{ :; }}
_ensure_gmail_smtp_ks() {{ :; }}
_ensure_surflare_control_ks() {{ :; }}
_load_tproxy_cn_direct() {{ :; }}
_restore_tproxy() {{ record restore_tproxy; return {restore_rc}; }}
_update_bypass_devices() {{ record update_bypass_devices; }}
_zoro_mode_loss_alert() {{ record zoro_mode_loss_alert; }}
"""
                + ks_needs_fn.replace('"$0"', f'"{wd_path}"')
                + "\n"
                + clear_stamp_fn
                + "\n"
                + tp_has_legacy_fn
                + "\n"
                + startup_fn
                + '\n_cleanup_on_startup\nrecord "ks_armed=$_killswitch_armed"\n',
                encoding="utf-8",
            )
            env = {
                "PATH": f"{path_prefix}{fake_bin}:/usr/local/bin:/usr/bin:/bin",
                "KS_DUMP": str(ks_dump_p),
                "TP_DUMP": str(tp_dump_p),
            }
            res = subprocess.run(["bash", str(runner)], env=env, text=True, capture_output=True, check=False)
            assert res.returncode == 0, f"adopt.sh rc={res.returncode} stderr={res.stderr!r}"
            return calls_p.read_text(encoding="utf-8").splitlines()

        # Verify GNU awk and BusyBox awk identically across ks_needs_install, _lan_tproxy_needs_restore, and _cleanup_on_startup
        for awk_name, prefix in (("gawk", ""), ("busybox", f"{bb_bin}:")):
            # umask 022 / 077 + nft 1.1.1 omitted-flags form + decoys
            for mask in (0o022, 0o077):
                out_ok = run_ks_check(make_ks_dump(decoy=True), mask, prefix)
                assert out_ok == "1 1", f"[{awk_name}] healthy ks_needs_install failed (mask={mask:03o}): {out_ok!r}"
            assert run_ks_check(make_ks_dump(decoy=True, multiline=True, omit_flags_on_clean=True), 0o022, prefix) == "1 1"
            for s in ALL_DNS_SETS:
                for ml in (False, True):
                    out = run_ks_check(make_ks_dump(legacy_set=s, multiline=ml, with_elements=True), 0o022, prefix)
                    assert out == "0 0", f"[{awk_name}] _killswitch_needs_install missed {s} (ml={ml}): {out}"

            # _lan_tproxy_needs_restore standalone checks
            assert run_tp_check(make_tp_dump(decoy=True), tpl_p, prefix) == 1
            assert run_tp_check(make_tp_dump(legacy_set="cn_domain_ips"), tpl_with_comment, prefix) == 0
            for s in ALL_DNS_SETS:
                for ml in (False, True):
                    assert run_tp_check(make_tp_dump(legacy_set=s, multiline=ml, decoy=True), tpl_p, prefix) == 0, (
                        f"[{awk_name}] missed {s} (ml={ml})"
                    )
            for bad_path in bad_tpls:
                assert run_tp_check(make_tp_dump(legacy_set="cn_domain_ips"), bad_path, prefix) == 1, (
                    f"[{awk_name}] anti-loop failed on {bad_path}"
                )

            # _cleanup_on_startup adopt matrix (clean, ks-only legacy, tp-only legacy + decoy/multiline/comment, negative disk templates)
            c_clean = run_adopt(make_ks_dump(decoy=True), make_tp_dump(decoy=True), tpl_p, path_prefix=prefix)
            assert "install_killswitch" not in c_clean and "restore_tproxy" not in c_clean, c_clean
            assert "ks_armed=1" in c_clean, c_clean

            zs_real = tmp / f"zs_real_{awk_name}"
            zs_real.mkdir(parents=True, exist_ok=True)
            rs_file = zs_real / "zoro_mode_restore.stamp"
            rs_file.write_text("ok\n", encoding="utf-8")
            c_ks_leg = run_adopt(
                make_ks_dump(legacy_set="surflare_control", multiline=True),
                make_tp_dump(),
                tpl_p,
                stamp_dir=zs_real,
                path_prefix=prefix,
            )
            assert "install_killswitch" in c_ks_leg
            assert "update_ks_server_ips" in c_ks_leg
            assert "setup_chnroute" in c_ks_leg
            assert "update_bypass_devices" in c_ks_leg
            assert "zoro_mode_loss_alert" in c_ks_leg
            assert "ks_armed=1" in c_ks_leg, c_ks_leg
            assert "restore_tproxy" not in c_ks_leg
            assert c_ks_leg.index("install_killswitch") < c_ks_leg.index("update_ks_server_ips") < c_ks_leg.index("setup_chnroute")
            assert c_ks_leg.index("update_bypass_devices") < c_ks_leg.index("zoro_mode_loss_alert")
            assert not rs_file.exists(), "regular zoro_mode_restore.stamp was not removed after killswitch rebuild"

            for ml in (False, True):
                c_tp_leg = run_adopt(make_ks_dump(), make_tp_dump(legacy_set="gmail_smtp", multiline=ml, decoy=True), tpl_p, path_prefix=prefix)
                assert "restore_tproxy" in c_tp_leg and "update_bypass_devices" in c_tp_leg, c_tp_leg
                assert "install_killswitch" not in c_tp_leg
                assert "ks_armed=1" in c_tp_leg, c_tp_leg
            assert "restore_tproxy" in run_adopt(make_ks_dump(), make_tp_dump(legacy_set="cn_domain_ips"), tpl_with_comment, path_prefix=prefix)
            for bad_path in bad_tpls:
                c_bad = run_adopt(make_ks_dump(), make_tp_dump(legacy_set="cn_domain_ips"), bad_path, path_prefix=prefix)
                assert "restore_tproxy" not in c_bad, f"[{awk_name}] adopt anti-loop failed on {bad_path}: {c_bad}"

        # Symlink zoro_mode_restore.stamp refusal + symlinked stamp dir trailing-slash refusal in adopt _ks_rebuilt=1
        zs_sym = tmp / "zs_sym"
        zs_sym.mkdir()
        victim = tmp / "victim.keep"
        victim.write_text("preserve\n", encoding="utf-8")
        sym_stamp = zs_sym / "zoro_mode_restore.stamp"
        os.symlink(victim, sym_stamp)
        c_sym = run_adopt(make_ks_dump(legacy_set="cn_domain_ips"), make_tp_dump(), tpl_p, stamp_dir=zs_sym)
        assert "ks_armed=1" in c_sym, c_sym
        assert sym_stamp.is_symlink() and victim.read_text(encoding="utf-8") == "preserve\n"

        zs_real_target = tmp / "zs_real_target"
        zs_real_target.mkdir()
        target_stamp = zs_real_target / "zoro_mode_restore.stamp"
        target_stamp.write_text("keep_dir_sym\n", encoding="utf-8")
        zs_dir_sym = tmp / "zs_dir_sym"
        os.symlink(zs_real_target, zs_dir_sym)
        c_dir_sym = run_adopt(
            make_ks_dump(legacy_set="cn_domain_ips"),
            make_tp_dump(),
            tpl_p,
            stamp_dir=f"{zs_dir_sym}/",
        )
        assert "ks_armed=1" in c_dir_sym, c_dir_sym
        assert target_stamp.read_text(encoding="utf-8") == "keep_dir_sym\n"

        # Combined adopt (_ks_rebuilt=1 && _tproxy_needs_restore=1), _restore_tproxy failure fallback, and _install_killswitch failure
        zs_both = tmp / "zs_both"
        zs_both.mkdir()
        (zs_both / "zoro_mode_restore.stamp").write_text("ok\n", encoding="utf-8")
        c_both_ok = run_adopt(
            make_ks_dump(legacy_set="cn_domain_ips"),
            make_tp_dump(legacy_set="cn_domain_ips"),
            tpl_p,
            stamp_dir=zs_both,
            restore_rc=0,
        )
        assert not (zs_both / "zoro_mode_restore.stamp").exists()
        assert "ks_armed=1" in c_both_ok, c_both_ok
        assert c_both_ok.index("install_killswitch") < c_both_ok.index("restore_tproxy") < c_both_ok.index("update_bypass_devices")
        assert "zoro_mode_loss_alert" not in c_both_ok, f"redundant standalone zoro restore on _restore_tproxy success: {c_both_ok}"

        c_both_fail = run_adopt(
            make_ks_dump(legacy_set="cn_domain_ips"),
            make_tp_dump(legacy_set="cn_domain_ips"),
            tpl_p,
            restore_rc=1,
        )
        assert "ks_armed=1" in c_both_fail, c_both_fail
        assert "install_killswitch" in c_both_fail and "restore_tproxy" in c_both_fail
        assert "update_bypass_devices" in c_both_fail and "zoro_mode_loss_alert" in c_both_fail

        zs_ks_fail = tmp / "zs_ks_fail"
        zs_ks_fail.mkdir()
        (zs_ks_fail / "zoro_mode_restore.stamp").write_text("keep\n", encoding="utf-8")
        c_ks_fail = run_adopt(
            make_ks_dump(legacy_set="cn_domain_ips"),
            make_tp_dump(),
            tpl_p,
            stamp_dir=zs_ks_fail,
            ks_install_rc=1,
        )
        assert "install_killswitch" in c_ks_fail
        assert "ks_armed=0" in c_ks_fail, c_ks_fail
        assert "setup_chnroute" not in c_ks_fail and "zoro_mode_loss_alert" not in c_ks_fail
        assert (zs_ks_fail / "zoro_mode_restore.stamp").exists()

        # SURFLARE_LAN_TPROXY_NFT unmasked md5-drift checks using distinct override content (independent of /etc/surflare-lan-tproxy.nft)
        rule_md5 = subprocess.check_output(["md5sum", str(tpl_p)], text=True).split()[0]
        drift_tpl = tmp / "override_drift.nft"
        drift_tpl.write_text(rule_tpl + "\n# override-drift\n", encoding="utf-8")
        assert run_tp_check(make_tp_dump(), drift_tpl, md5_ts=0, stamp_override=f"{rule_md5}  {drift_tpl}\n") == 0, (
            "_lan_tproxy_needs_restore ignored SURFLARE_LAN_TPROXY_NFT md5 mismatch"
        )
        c_adopt_md5 = run_adopt(make_ks_dump(), make_tp_dump(), drift_tpl, stamp_override=f"{rule_md5}  {drift_tpl}\n")
        assert "restore_tproxy" in c_adopt_md5 and "update_bypass_devices" in c_adopt_md5

        # SURFLARE_LAN_TPROXY_NFT round-trip: stale stamp -> _lan_tproxy_needs_restore (0) -> _restore_tproxy writes rt_md5 -> 2nd unmasked check returns 1
        rt_tpl = tmp / "override_tpl.nft"
        rt_tpl.write_text(rule_tpl + "\n# override-test\n", encoding="utf-8")
        rt_dump = tmp / "rt_tp.dump"
        rt_dump.write_text(make_tp_dump(legacy_set="cn_domain_ips"), encoding="utf-8")
        rt_stamp = tmp / "rt.stamp"
        rt_md5 = subprocess.check_output(["md5sum", str(rt_tpl)], text=True).split()[0]
        assert rt_md5 != rule_md5
        rt_stamp.write_text("deadbeef\n", encoding="utf-8")
        rt_script = tmp / "rt_roundtrip.sh"
        rt_script.write_text(
            f"""#!/bin/bash
set -u
log() {{ :; }}
nft_apply_locked() {{ shift; "$@"; }}
_session_mode_is_retired() {{ return "${{TEST_RETIRED_MODE:-1}}"; }}
_load_tproxy_cn_direct() {{ :; }}
_zoro_mode_loss_alert() {{ :; }}
TPROXY_NFT_STAMP="{rt_stamp}"
SURFLARE_LAN_TPROXY_NFT="{rt_tpl}"
_tproxy_md5_check_ts=0
"""
            + tp_has_legacy_fn + "\n" + tp_restore_fn + "\n" + tp_needs_fn
            + """
_lan_tproxy_needs_restore || exit 11
_restore_tproxy || exit 12
_tproxy_md5_check_ts=0
if _lan_tproxy_needs_restore; then exit 13; fi
exit 0
""",
            encoding="utf-8",
        )
        rt_res = subprocess.run(
            ["bash", str(rt_script)],
            env={
                "PATH": f"{fake_bin}:/usr/local/bin:/usr/bin:/bin",
                "TP_DUMP": str(rt_dump),
                "TP_APPLY_TARGET": str(rt_dump),
            },
            text=True,
            capture_output=True,
            check=False,
        )
        assert rt_res.returncode == 0, f"SURFLARE_LAN_TPROXY_NFT round-trip failed rc={rt_res.returncode} stderr={rt_res.stderr!r}"
        assert rt_stamp.read_text(encoding="utf-8").split()[0] == rt_md5

        # Retired-mode round-trip: legacy interval sets are detected and reloaded with surflare-retired anchor.
        ret_dump = tmp / "ret_tp.dump"
        ret_dump.write_text(
            make_tp_dump(legacy_set="cn_domain_ips").replace(
                "\tset ts_control",
                "\tchain prerouting {\n"
                "\t\tiifname \"br-lan\" meta l4proto tcp reject with tcp reset comment \"surflare-retired\"\n"
                "\t}\n\tset ts_control",
                1,
            ),
            encoding="utf-8",
        )
        ret_stamp = tmp / "ret.stamp"
        ret_stamp.write_text(f"{rule_md5}  {tpl_p}\n", encoding="utf-8")
        ret_script = tmp / "ret_roundtrip.sh"
        ret_script.write_text(
            f"""#!/bin/bash
set -u
SESSION_MODE=retired
log() {{ :; }}
nft_apply_locked() {{ shift; "$@"; }}
_session_mode_is_retired() {{ return 0; }}
_load_tproxy_cn_direct() {{ :; }}
_zoro_mode_loss_alert() {{ :; }}
TPROXY_NFT_STAMP="{ret_stamp}"
SURFLARE_LAN_TPROXY_NFT="{tpl_p}"
_tproxy_md5_check_ts=$(date +%s)
"""
            + tp_has_legacy_fn + "\n" + tp_restore_fn + "\n" + tp_needs_fn
            + """
_lan_tproxy_needs_restore || exit 31
_restore_tproxy || exit 32
grep -q 'comment "surflare-retired"' "$TP_APPLY_TARGET" || exit 33
if grep -q 'tproxy ip to :10800' "$TP_APPLY_TARGET"; then exit 34; fi
if _lan_tproxy_needs_restore; then exit 35; fi
exit 0
""",
            encoding="utf-8",
        )
        ret_res = subprocess.run(
            ["bash", str(ret_script)],
            env={
                "PATH": f"{fake_bin}:/usr/local/bin:/usr/bin:/bin",
                "TP_DUMP": str(ret_dump),
                "TP_APPLY_TARGET": str(ret_dump),
                "USE_TP_DUMP_CHAIN": "1",
            },
            text=True,
capture_output=True,
check=False,
        )
        assert ret_res.returncode == 0, (
            f"SESSION_MODE=retired round-trip failed rc={ret_res.returncode} stderr={ret_res.stderr!r}"
        )

        # _restore_tproxy rejects empty and missing templates before invoking nft_apply_locked or nft
        for neg_path in (empty_tpl, tmp / "missing.nft"):
            neg_log = tmp / "neg_restore_nft.log"
            if neg_log.exists():
                neg_log.unlink()
            neg_script = tmp / "neg_restore.sh"
            neg_script.write_text(
                f"""#!/bin/bash
set -u
log() {{ :; }}
nft() {{ printf 'nft:%s\\n' "$*" >> "{neg_log}"; return 0; }}
nft_apply_locked() {{ printf 'locked:%s\\n' "$*" >> "{neg_log}"; shift; "$@"; }}
_session_mode_is_retired() {{ return "${{TEST_RETIRED_MODE:-1}}"; }}
_load_tproxy_cn_direct() {{ :; }}
_zoro_mode_loss_alert() {{ :; }}
TPROXY_NFT_STAMP="{rt_stamp}"
SURFLARE_LAN_TPROXY_NFT="{neg_path}"
"""
                + tp_restore_fn
                + "\n_restore_tproxy\n",
                encoding="utf-8",
            )
            neg_res = subprocess.run(["bash", str(neg_script)], text=True, capture_output=True, check=False)
            assert neg_res.returncode == 1, f"_restore_tproxy did not reject {neg_path}: rc={neg_res.returncode}"
            assert not neg_log.exists(), f"_restore_tproxy touched nft on {neg_path}: {neg_log.read_text()}"

        # _restore_tproxy clears zoro_mode_restore.stamp before calling _zoro_mode_loss_alert
        # only when _load_ok == 1, so a fresh killswitch stamp (<300s) does not suppress Zoro recovery
        clear_zoro_fn = extract_func(wd_txt, "_clear_zoro_restore_stamp")
        zoro_alert_fn = extract_func(wd_txt, "_zoro_mode_loss_alert")
        zstamp_dir = tmp / "zoro_stamp_rt"
        zstamp_dir.mkdir()
        zstate_f = tmp / "zoro_state"
        zstate_f.write_text("on\n", encoding="utf-8")
        ztp_stamp = tmp / "ztp_tproxy.stamp"
        zcalls_f = tmp / "zoro_calls"
        zbin_f = tmp / "fake_zoro_exit"
        zbin_f.write_text(
            f"""#!/bin/bash
if [ "${{1:-}}" = "status" ]; then
\tprintf 'mode=lost\\nnft=missing\\nreason=no-table\\n'
\texit 4
fi
if [ "${{1:-}}" = "ensure" ]; then
\tprintf 'ensure\\n' >> "{zcalls_f}"
\tprintf 'health=repaired\\nreason=none\\n'
\texit 0
fi
exit 0
""",
            encoding="utf-8",
        )
        zbin_f.chmod(0o755)
        ztp_script = tmp / "ztp_clear.sh"
        ztp_script.write_text(
            f"""#!/bin/bash
set -u
log() {{ :; }}
_deliver_alert() {{ :; }}
_session_mode_is_retired() {{ return "${{TEST_RETIRED_MODE:-1}}"; }}
_load_tproxy_cn_direct() {{ :; }}
nft() {{ return 0; }}
nft_apply_locked() {{
\tif [ "${{FAKE_LOCK_RC:-0}}" -ne 0 ]; then
\t\treturn "$FAKE_LOCK_RC"
\tfi
\treturn 0
}}
ZORO_STATE_FILE="{zstate_f}"
ZORO_EXIT_BIN="{zbin_f}"
ZORO_ALERT_STAMP_DIR="{zstamp_dir}"
TPROXY_NFT_STAMP="{ztp_stamp}"
SURFLARE_LAN_TPROXY_NFT="{tpl_p}"
export ZORO_STATE_FILE ZORO_EXIT_BIN ZORO_ALERT_STAMP_DIR
"""
            + clear_zoro_fn
            + "\n"
            + zoro_alert_fn
            + "\n"
            + tp_restore_fn
            + """
_zoro_mode_loss_alert
[ -f "$ZORO_ALERT_STAMP_DIR/zoro_mode_restore.stamp" ] || exit 21
_zoro_mode_loss_alert
[ "$(wc -l < "$ZCALLS_F" | tr -d ' ')" -eq 1 ] || exit 22
FAKE_LOCK_RC=75 _restore_tproxy && exit 23
[ -f "$ZORO_ALERT_STAMP_DIR/zoro_mode_restore.stamp" ] || exit 24
[ "$(wc -l < "$ZCALLS_F" | tr -d ' ')" -eq 1 ] || exit 25
FAKE_LOCK_RC=0 _restore_tproxy || exit 26
[ "$(wc -l < "$ZCALLS_F" | tr -d ' ')" -eq 2 ] || exit 27
exit 0
""",
            encoding="utf-8",
        )
        ztp_res = subprocess.run(
            ["bash", str(ztp_script)],
            env={"PATH": "/usr/local/bin:/usr/bin:/bin", "ZCALLS_F": str(zcalls_f)},
            text=True,
            capture_output=True,
            check=False,
        )
        assert ztp_res.returncode == 0, (
            f"_restore_tproxy zoro stamp clearing check failed rc={ztp_res.returncode} "
            f"stdout={ztp_res.stdout!r} stderr={ztp_res.stderr!r}"
        )

        # Healthy-tick migration ordering check: killswitch rebuild precedes tproxy restore and covers ks failure + tproxy-only + _killswitch_armed
        m_healthy = re.search(
            r"\n\t\t_remove_dns_fallback\n\t\t_patch_surflare_icmp_lan\n\t\t_patch_surflare_self_dial_guard\n(.*?\n\t\t_install_cn_dns_direct)\n",
            wd_txt,
            re.S,
        )
        assert m_healthy, "healthy-tick migration block not found"
        healthy_block = m_healthy.group(1)
        for ks_need, ks_rc, tp_need, init_armed, expect_armed, expect_order in (
            (
                0,
                0,
                0,
                0,
                1,
                [
                    "install_killswitch",
                    "update_ks_server_ips",
                    "clear_zoro_stamp",
                    "restore_tproxy",
                    "update_bypass_devices",
                    "ensure_gmail_smtp_ks",
                    "ensure_surflare_control_ks",
                    "install_cn_dns_direct",
                ],
            ),
            (
                0,
                0,
                1,
                1,
                1,
                [
                    "install_killswitch",
                    "update_ks_server_ips",
                    "clear_zoro_stamp",
                    "update_bypass_devices",
                    "ensure_gmail_smtp_ks",
                    "ensure_surflare_control_ks",
                    "install_cn_dns_direct",
                ],
            ),
            (
                0,
                1,
                0,
                1,
                0,
                [
                    "install_killswitch",
                    "restore_tproxy",
                    "update_bypass_devices",
                    "ensure_gmail_smtp_ks",
                    "ensure_surflare_control_ks",
                    "install_cn_dns_direct",
                ],
            ),
            (
                0,
                1,
                1,
                0,
                0,
                [
                    "install_killswitch",
                    "ensure_gmail_smtp_ks",
                    "ensure_surflare_control_ks",
                    "install_cn_dns_direct",
                ],
            ),
            (
                1,
                0,
                0,
                1,
                1,
                [
                    "restore_tproxy",
                    "update_bypass_devices",
                    "ensure_gmail_smtp_ks",
                    "ensure_surflare_control_ks",
                    "install_cn_dns_direct",
                ],
            ),
            (
                1,
                0,
                1,
                1,
                1,
                [
                    "ensure_gmail_smtp_ks",
                    "ensure_surflare_control_ks",
                    "install_cn_dns_direct",
                ],
            ),
        ):
            h_calls = tmp / "healthy.calls"
            h_armed = tmp / "healthy.armed"
            h_sh = tmp / "healthy.sh"
            h_sh.write_text(
                f"""#!/bin/bash
set -u
CALLS="{h_calls}"
: > "$CALLS"
_killswitch_armed={init_armed}
log() {{ :; }}
_killswitch_needs_install() {{ [ "$_killswitch_armed" -eq 0 ] && return 0; [ {ks_need} -eq 0 ] && _killswitch_armed=0; return {ks_need}; }}
_install_killswitch() {{ printf 'install_killswitch\\n' >> "$CALLS"; return {ks_rc}; }}
_update_killswitch_server_ips() {{ printf 'update_ks_server_ips\\n' >> "$CALLS"; }}
_clear_zoro_restore_stamp() {{ printf 'clear_zoro_stamp\\n' >> "$CALLS"; }}
_lan_tproxy_needs_restore() {{ return {tp_need}; }}
_restore_tproxy() {{ printf 'restore_tproxy\\n' >> "$CALLS"; }}
_update_bypass_devices() {{ printf 'update_bypass_devices\\n' >> "$CALLS"; }}
_ensure_gmail_smtp_ks() {{ printf 'ensure_gmail_smtp_ks\\n' >> "$CALLS"; }}
_ensure_surflare_control_ks() {{ printf 'ensure_surflare_control_ks\\n' >> "$CALLS"; }}
_install_cn_dns_direct() {{ printf 'install_cn_dns_direct\\n' >> "$CALLS"; }}
{healthy_block}
printf '%s\\n' "$_killswitch_armed" > "{h_armed}"
""",
                encoding="utf-8",
            )
            subprocess.run(["bash", str(h_sh)], check=True, text=True, capture_output=True)
            got_h = h_calls.read_text(encoding="utf-8").splitlines()
            got_armed = int(h_armed.read_text(encoding="utf-8").strip())
            assert got_h == expect_order, (
                f"healthy-tick order mismatch ({ks_need},{ks_rc},{tp_need},{init_armed}): {got_h}"
            )
            assert got_armed == expect_armed, (
                f"healthy-tick armed mismatch ({ks_need},{ks_rc},{tp_need},{init_armed}): {got_armed}"
            )

        # Retired startup & main-loop Seam B checks: _killswitch_needs_install triggers rebuild and syncs _update_bypass_devices.
        m_ret_startup = re.search(
            r"\n(_startup_ks_need=0\n.*?\nunset _startup_ks_need _startup_ks_rebuilt)\n",
            wd_txt,
            re.S,
        )
        assert m_ret_startup, "retired startup block not found"
        ret_startup_block = m_ret_startup.group(1)
        for ks_present, ks_need, ks_rc, tp_need, expect_armed, expect_order in (
            (
                1,
                0,
                0,
                1,
                1,
                [
                    "install_killswitch",
                    "ensure_gmail_smtp_ks",
                    "ensure_surflare_control_ks",
                    "install_cn_dns_direct",
                    "ensure_retired_substrate",
                    "update_bypass_devices",
                    "zoro_mode_loss_alert",
                ],
            ),
            (
                0,
                0,
                0,
                1,
                1,
                [
                    "install_killswitch",
                    "ensure_gmail_smtp_ks",
                    "ensure_surflare_control_ks",
                    "install_cn_dns_direct",
                    "ensure_retired_substrate",
                    "update_bypass_devices",
                    "zoro_mode_loss_alert",
                ],
            ),
            (
                1,
                0,
                0,
                0,
                1,
                [
                    "install_killswitch",
                    "ensure_gmail_smtp_ks",
                    "ensure_surflare_control_ks",
                    "install_cn_dns_direct",
                    "ensure_retired_substrate",
                    "restore_tproxy",
                    "update_bypass_devices",
                ],
            ),
            (
                1,
                0,
                1,
                1,
                0,
                [
                    "install_killswitch",
                    "ensure_gmail_smtp_ks",
                    "ensure_surflare_control_ks",
                    "install_cn_dns_direct",
                    "ensure_retired_substrate",
                    "zoro_mode_loss_alert",
                ],
            ),
            (
                1,
                1,
                0,
                1,
                1,
                [
                    "ensure_gmail_smtp_ks",
                    "ensure_surflare_control_ks",
                    "install_cn_dns_direct",
                    "ensure_retired_substrate",
                    "zoro_mode_loss_alert",
                ],
            ),
        ):
            rs_calls = tmp / "ret_startup.calls"
            rs_armed = tmp / "ret_startup.armed"
            rs_sh = tmp / "ret_startup.sh"
            rs_sh.write_text(
                f"""#!/bin/bash
set -u
CALLS="{rs_calls}"
: > "$CALLS"
_killswitch_armed=0
log() {{ :; }}
nft() {{ [ {ks_present} -eq 1 ] && [ "$*" = "list table inet killswitch" ] && return 0; return 1; }}
_session_mode_is_retired() {{ return 0; }}
_killswitch_needs_install() {{ [ "$_killswitch_armed" -eq 0 ] && return 0; [ {ks_need} -eq 0 ] && _killswitch_armed=0; return {ks_need}; }}
_install_killswitch() {{ printf 'install_killswitch\\n' >> "$CALLS"; return {ks_rc}; }}
_ensure_gmail_smtp_ks() {{ printf 'ensure_gmail_smtp_ks\\n' >> "$CALLS"; }}
_ensure_surflare_control_ks() {{ printf 'ensure_surflare_control_ks\\n' >> "$CALLS"; }}
_install_cn_dns_direct() {{ printf 'install_cn_dns_direct\\n' >> "$CALLS"; }}
_ensure_retired_substrate() {{ printf 'ensure_retired_substrate\\n' >> "$CALLS"; return 0; }}
_lan_tproxy_needs_restore() {{ return {tp_need}; }}
_tproxy_cn_direct_needs_load() {{ return 1; }}
_load_tproxy_cn_direct() {{ :; }}
_restore_tproxy() {{ printf 'restore_tproxy\\n' >> "$CALLS"; return 0; }}
_update_bypass_devices() {{ printf 'update_bypass_devices\\n' >> "$CALLS"; }}
_zoro_mode_loss_alert() {{ printf 'zoro_mode_loss_alert\\n' >> "$CALLS"; }}
{ret_startup_block}
printf '%s\\n' "$_killswitch_armed" > "{rs_armed}"
""",
                encoding="utf-8",
            )
            subprocess.run(["bash", str(rs_sh)], check=True, text=True, capture_output=True)
            got_rs = rs_calls.read_text(encoding="utf-8").splitlines()
            got_rs_armed = int(rs_armed.read_text(encoding="utf-8").strip())
            assert got_rs == expect_order, (
                f"retired-startup order mismatch ({ks_present},{ks_need},{ks_rc},{tp_need}): {got_rs}"
            )
            assert got_rs_armed == expect_armed, (
                f"retired-startup armed mismatch ({ks_present},{ks_need},{ks_rc},{tp_need}): {got_rs_armed}"
            )

        m_ret_loop = re.search(
            r'\n(\t\thealth="retired"\n.*?\n\t\tunset _cn_cur _now_cn_retry)\n',
            wd_txt,
            re.S,
        )
        assert m_ret_loop, "retired main-loop block not found"
        ret_loop_block = m_ret_loop.group(1)
        for ks_present, ks_need, ks_rc, tp_need, init_armed, expect_armed, expect_order in (
            (
                1,
                0,
                0,
                1,
                1,
                1,
                [
                    "remove_dns_fallback",
                    "install_killswitch",
                    "ensure_gmail_smtp_ks",
                    "ensure_surflare_control_ks",
                    "ensure_retired_substrate",
                    "update_bypass_devices",
                ],
            ),
            (
                0,
                0,
                0,
                1,
                0,
                1,
                [
                    "remove_dns_fallback",
                    "install_killswitch",
                    "ensure_gmail_smtp_ks",
                    "ensure_surflare_control_ks",
                    "ensure_retired_substrate",
                    "update_bypass_devices",
                ],
            ),
            (
                1,
                0,
                0,
                0,
                1,
                1,
                [
                    "remove_dns_fallback",
                    "install_killswitch",
                    "ensure_gmail_smtp_ks",
                    "ensure_surflare_control_ks",
                    "ensure_retired_substrate",
                    "restore_tproxy",
                    "update_bypass_devices",
                ],
            ),
            (
                1,
                0,
                1,
                1,
                1,
                0,
                [
                    "remove_dns_fallback",
                    "install_killswitch",
                    "ensure_gmail_smtp_ks",
                    "ensure_surflare_control_ks",
                    "ensure_retired_substrate",
                ],
            ),
            (
                0,
                0,
                1,
                1,
                0,
                0,
                [
                    "remove_dns_fallback",
                    "install_killswitch",
                    "ensure_gmail_smtp_ks",
                    "ensure_surflare_control_ks",
                    "ensure_retired_substrate",
                ],
            ),
            (
                1,
                1,
                0,
                1,
                1,
                1,
                [
                    "remove_dns_fallback",
                    "ensure_gmail_smtp_ks",
                    "ensure_surflare_control_ks",
                    "ensure_retired_substrate",
                ],
            ),
        ):
            rl_calls = tmp / "ret_loop.calls"
            rl_armed = tmp / "ret_loop.armed"
            rl_sh = tmp / "ret_loop.sh"
            rl_sh.write_text(
                f"""#!/bin/bash
set -u
CALLS="{rl_calls}"
: > "$CALLS"
_killswitch_armed={init_armed}
_cn_cur=0
_now_cn_retry=0
log() {{ :; }}
nft() {{
	[ "$*" = "list table inet cn_dns_direct" ] && return 0
	[ {ks_present} -eq 1 ] && [ "$*" = "list table inet killswitch" ] && return 0
	return 1
}}
_session_mode_is_retired() {{ return 0; }}
_remove_dns_fallback() {{ printf 'remove_dns_fallback\\n' >> "$CALLS"; }}
_killswitch_needs_install() {{ [ "$_killswitch_armed" -eq 0 ] && return 0; [ {ks_need} -eq 0 ] && _killswitch_armed=0; return {ks_need}; }}
_install_killswitch() {{ printf 'install_killswitch\\n' >> "$CALLS"; return {ks_rc}; }}
_ensure_gmail_smtp_ks() {{ printf 'ensure_gmail_smtp_ks\\n' >> "$CALLS"; }}
_ensure_surflare_control_ks() {{ printf 'ensure_surflare_control_ks\\n' >> "$CALLS"; }}
_install_cn_dns_direct() {{ printf 'install_cn_dns_direct\\n' >> "$CALLS"; }}
_ensure_retired_substrate() {{ printf 'ensure_retired_substrate\\n' >> "$CALLS"; }}
_lan_tproxy_needs_restore() {{ return {tp_need}; }}
_tproxy_cn_direct_needs_load() {{ return 1; }}
_load_tproxy_cn_direct() {{ :; }}
_restore_tproxy() {{ printf 'restore_tproxy\\n' >> "$CALLS"; }}
_update_bypass_devices() {{ printf 'update_bypass_devices\\n' >> "$CALLS"; }}
{ret_loop_block}
printf '%s\\n' "$_killswitch_armed" > "{rl_armed}"
""",
                encoding="utf-8",
            )
            subprocess.run(["bash", str(rl_sh)], check=True, text=True, capture_output=True)
            got_rl = rl_calls.read_text(encoding="utf-8").splitlines()
            got_rl_armed = int(rl_armed.read_text(encoding="utf-8").strip())
            assert got_rl == expect_order, (
                f"retired-loop order mismatch ({ks_present},{ks_need},{ks_rc},{tp_need},{init_armed}): {got_rl}"
            )
            assert got_rl_armed == expect_armed, (
                f"retired-loop armed mismatch ({ks_present},{ks_need},{ks_rc},{tp_need},{init_armed}): {got_rl_armed}"
            )

        # Hot-add helpers emit all 3 sets with flags timeout and never interval
        hot_log = tmp / "hot.nft.log"
        hot_sh = tmp / "hot.sh"
        hot_sh.write_text(
            "PLATFORM=router\nlog() { :; }\n"
            + gmail_fn + "\n" + ctrl_fn + "\n"
            + "_ensure_gmail_smtp_ks\n_ensure_surflare_control_ks\n",
            encoding="utf-8",
        )
        ks_dump_p.write_text(make_ks_dump(), encoding="utf-8")
        subprocess.run(
            ["bash", str(hot_sh)],
            env={
                "PATH": f"{fake_bin}:/usr/local/bin:/usr/bin:/bin",
                "NFT_LOG": str(hot_log),
                "KS_DUMP": str(ks_dump_p),
            },
            check=True,
            capture_output=True,
        )
        hlog = hot_log.read_text(encoding="utf-8")
        add_lines = [ln for ln in hlog.splitlines() if ln.startswith("add set ")]
        assert len(add_lines) == 3, f"expected 3 hot-add set commands, got {add_lines!r}"
        seen_hot = set()
        for line in add_lines:
            m_hot = re.search(r"add set inet killswitch (\S+)", line)
            assert m_hot, line
            seen_hot.add(m_hot.group(1))
            assert "flags timeout" in line and "interval" not in line, line
        assert seen_hot == {"gmail_smtp", "gmail_smtp6", "surflare_control"}, seen_hot

        # _install_killswitch DNS cache mirroring under both GNU and BusyBox awk + fail-closed bad-quote handling
        tp_mirror_dump = """table inet sw_lan_tproxy {
\t# set cn_domain_ips { type ipv4_addr; flags timeout; timeout 1h; elements = { 192.0.2.99 } }
\tset cn_direct { type ipv4_addr; flags interval; elements = { 23.46.216.1 } }
\tset bypass_devices { type ipv4_addr; elements = { 192.168.100.55 } }
\tset derp_asia { type ipv4_addr; elements = { 101.132.101.215 } }
\tset cn_domain_ips {
\t\ttype ipv4_addr
\t\tflags interval, timeout
\t\ttimeout 1h
\t\telements = { 203.0.113.255, 139.196.16.27 timeout 1h comment "192.0.2.88,
\t\t\t198.51.100.77", 49.7.247.178-255.255.255.255, 198.51.100.1 - 198.51.100.9,
\t\t\t104.16.0.0/12, 256.1.1.1, 010.1.1.1, 198.51.100.42 bogus, }
\t}
\tset cn6_domain_ips {
\t\ttype ipv6_addr
\t\tflags timeout
\t\ttimeout 1h
\t\telements = { 2001:db8::ff comment "2001:db8::88 }", ::ffff:203.0.113.255 expires 12m, 2001:4860:4860:1:2:3:4:8888, 2001:4860:4860:1:2:3:4:8888:9, 2001:4860:4860:1:2:3:4:gggg, 2001:db8::1-2001:db8::ffff, 2001:db8::/32, 2001:db8:::1, 2001:db8::gggg }
\t}
\tset gmail_smtp { type ipv4_addr; flags timeout; timeout 1h; elements = { 142.250.141.108 } }
\tset gmail_smtp6 { type ipv6_addr; flags timeout; timeout 1h; elements = { 2607:f8b0:400e:c00::6d } }
\tset surflare_control { type ipv4_addr; flags timeout; timeout 1h; elements = { 154.26.183.46 expires 10m } }
}
"""
        want_mirrored = {
            ("cn_domain_ips", "203.0.113.255"),
            ("cn_domain_ips", "139.196.16.27"),
            ("cn6_domain_ips", "2001:db8::ff"),
            ("cn6_domain_ips", "::ffff:203.0.113.255"),
            ("cn6_domain_ips", "2001:4860:4860:1:2:3:4:8888"),
            ("gmail_smtp", "142.250.141.108"),
            ("gmail_smtp6", "2607:f8b0:400e:c00::6d"),
            ("surflare_control", "154.26.183.46"),
        }
        tp_mirror_p = tmp / "tp_mirror.dump"
        tp_mirror_p.write_text(tp_mirror_dump, encoding="utf-8")
        ks_batch_p = tmp / "ks_mirror.batch"
        ks_mirror_sh = tmp / "ks_mirror.sh"
        ks_mirror_sh.write_text(
            """#!/bin/bash
set -u
log() { :; }
conntrack() { return 0; }
_ensure_dns_enforce() { :; }
nft_apply_locked() { shift; "$@"; }
BYPASS_LAN_DEVICES=""
_diag_server_ips=127.0.0.1
"""
            + ks_install_fn
            + "\n_install_killswitch\n",
            encoding="utf-8",
        )
        for awk_name, prefix in (("gawk", ""), ("busybox", f"{bb_bin}:")):
            if ks_batch_p.exists():
                ks_batch_p.unlink()
            res_m = subprocess.run(
                ["bash", str(ks_mirror_sh)],
                env={
                    "PATH": f"{prefix}{fake_bin}:/usr/local/bin:/usr/bin:/bin",
                    "KS_DUMP": str(ks_dump_p),
                    "TP_DUMP": str(tp_mirror_p),
                    "KS_APPLY_TARGET": str(ks_batch_p),
                },
                text=True,
                capture_output=True,
                check=False,
            )
            assert res_m.returncode == 0, f"[{awk_name}] _install_killswitch failed rc={res_m.returncode} stderr={res_m.stderr!r}"
            got_mirrored = set()
            for ln in ks_batch_p.read_text(encoding="utf-8").splitlines():
                if ln.startswith("add element inet killswitch "):
                    mm = re.fullmatch(r"add element inet killswitch (\S+) \{ (\S+) timeout 1h \}", ln)
                    assert mm, f"[{awk_name}] unexpected add element line: {ln!r}"
                    pair = (mm.group(1), mm.group(2))
                    assert pair not in got_mirrored, f"[{awk_name}] duplicate mirrored pair: {pair}"
                    got_mirrored.add(pair)
            assert got_mirrored == want_mirrored, f"[{awk_name}] mirrored mismatch: got={got_mirrored!r} want={want_mirrored!r}"

        tp_badq_dump = """table inet sw_lan_tproxy {
\tset cn_domain_ips { type ipv4_addr; flags timeout; timeout 1h; elements = { 203.0.113.255 } }
\tset gmail_smtp {
\t\ttype ipv4_addr
\t\tflags timeout
\t\ttimeout 1h
\t\telements = { 142.250.141.108 comment "bad \\" 192.0.2.77" }
\t}
}
"""
        tp_badq_p = tmp / "tp_badq.dump"
        tp_badq_p.write_text(tp_badq_dump, encoding="utf-8")
        for awk_name, prefix in (("gawk", ""), ("busybox", f"{bb_bin}:")):
            if ks_batch_p.exists():
                ks_batch_p.unlink()
            res_bq = subprocess.run(
                ["bash", str(ks_mirror_sh)],
                env={
                    "PATH": f"{prefix}{fake_bin}:/usr/local/bin:/usr/bin:/bin",
                    "KS_DUMP": str(ks_dump_p),
                    "TP_DUMP": str(tp_badq_p),
                    "KS_APPLY_TARGET": str(ks_batch_p),
                },
                text=True,
                capture_output=True,
                check=False,
            )
            assert res_bq.returncode == 0, f"[{awk_name}] bad_quote stderr={res_bq.stderr!r}"
            bq_lines = [ln for ln in ks_batch_p.read_text(encoding="utf-8").splitlines() if ln.startswith("add element inet killswitch ")]
            assert bq_lines == ["add element inet killswitch cn_domain_ips { 203.0.113.255 timeout 1h }"], (
                f"[{awk_name}] unexpected bad_quote output: {bq_lines!r}"
            )

        mirror_quote_cases = (
            (
                "trailing_escaped_backslash_no_bleed",
                """table inet sw_lan_tproxy {
\tset cn_domain_ips { type ipv4_addr; flags timeout; timeout 1h; elements = { 203.0.113.255 comment "foo\\\\" } }
\tset cn6_domain_ips { type ipv6_addr; flags timeout; timeout 1h; elements = { 2001:db8::ff } }
\tset gmail_smtp { type ipv4_addr; flags timeout; timeout 1h; elements = { 142.250.141.108 } }
\tset gmail_smtp6 { type ipv6_addr; flags timeout; timeout 1h; elements = { 2607:f8b0:400e:c00::6d } }
\tset surflare_control { type ipv4_addr; flags timeout; timeout 1h; elements = { 154.26.183.46 } }
}
""",
                [
                    "add element inet killswitch cn6_domain_ips { 2001:db8::ff timeout 1h }",
                    "add element inet killswitch gmail_smtp { 142.250.141.108 timeout 1h }",
                    "add element inet killswitch gmail_smtp6 { 2607:f8b0:400e:c00::6d timeout 1h }",
                    "add element inet killswitch surflare_control { 154.26.183.46 timeout 1h }",
                ],
            ),
            (
                "unclosed_quote_no_cross_set_bleed",
                """table inet sw_lan_tproxy {
\tset cn_domain_ips {
\t\ttype ipv4_addr
\t\tflags timeout
\t\ttimeout 1h
\t\telements = { 203.0.113.255 comment "unclosed }
\t}
\tset cn6_domain_ips { type ipv6_addr; flags timeout; timeout 1h; elements = { 2001:db8::ff } }
\tset gmail_smtp { type ipv4_addr; flags timeout; timeout 1h; elements = { 142.250.141.108 } }
}
""",
                [
                    "add element inet killswitch cn6_domain_ips { 2001:db8::ff timeout 1h }",
                    "add element inet killswitch gmail_smtp { 142.250.141.108 timeout 1h }",
                ],
            ),
            (
                "internal_quote_bad_closing_delim_rejected",
                """table inet sw_lan_tproxy {
\tset cn_domain_ips { type ipv4_addr; flags timeout; timeout 1h; elements = { 8.8.8.8 comment "x "a, 140.82.113.5" y" } }
\tset gmail_smtp { type ipv4_addr; flags timeout; timeout 1h; elements = { 142.250.141.108 } }
}
""",
                [
                    "add element inet killswitch gmail_smtp { 142.250.141.108 timeout 1h }",
                ],
            ),
            (
                "internal_quote_comma_second_open_rejected",
                """table inet sw_lan_tproxy {
\tset cn_domain_ips { type ipv4_addr; flags timeout; timeout 1h; elements = { 8.8.8.8 comment "x ", 140.82.113.5 " y" } }
\tset gmail_smtp { type ipv4_addr; flags timeout; timeout 1h; elements = { 142.250.141.108 } }
}
""",
                [
                    "add element inet killswitch gmail_smtp { 142.250.141.108 timeout 1h }",
                ],
            ),
            (
                "multiline_post_quote_trailing_text_rejected",
                """table inet sw_lan_tproxy {
\tset cn_domain_ips {
\t\ttype ipv4_addr
\t\tflags timeout
\t\ttimeout 1h
\t\telements = { 8.8.8.8 comment "x"
a, 140.82.113.5 }
\t}
\tset gmail_smtp { type ipv4_addr; flags timeout; timeout 1h; elements = { 142.250.141.108 } }
}
""",
                [
                    "add element inet killswitch gmail_smtp { 142.250.141.108 timeout 1h }",
                ],
            ),
            (
                "benign_last_element_multiline_comment_kept",
                """table inet sw_lan_tproxy {
\tset cn_domain_ips {
\t\ttype ipv4_addr
\t\tflags timeout
\t\ttimeout 1h
\t\telements = { 203.0.113.255 comment "benign"
\t\t}
\t}
\tset gmail_smtp { type ipv4_addr; flags timeout; timeout 1h; elements = { 142.250.141.108 } }
}
""",
                [
                    "add element inet killswitch cn_domain_ips { 203.0.113.255 timeout 1h }",
                    "add element inet killswitch gmail_smtp { 142.250.141.108 timeout 1h }",
                ],
            ),
        )
        for case_name, dump_txt, want_lines in mirror_quote_cases:
            case_p = tmp / f"tp_{case_name}.dump"
            case_p.write_text(dump_txt, encoding="utf-8")
            for awk_name, prefix in (("gawk", ""), ("busybox", f"{bb_bin}:")):
                if ks_batch_p.exists():
                    ks_batch_p.unlink()
                res_qc = subprocess.run(
                    ["bash", str(ks_mirror_sh)],
                    env={
                        "PATH": f"{prefix}{fake_bin}:/usr/local/bin:/usr/bin:/bin",
                        "KS_DUMP": str(ks_dump_p),
                        "TP_DUMP": str(case_p),
                        "KS_APPLY_TARGET": str(ks_batch_p),
                    },
                    text=True,
                    capture_output=True,
                    check=False,
                )
                assert res_qc.returncode == 0, f"[{awk_name}/{case_name}] stderr={res_qc.stderr!r}"
                got_lines = [
                    ln for ln in ks_batch_p.read_text(encoding="utf-8").splitlines()
                    if ln.startswith("add element inet killswitch ")
                ]
                assert got_lines == want_lines, (
                    f"[{awk_name}/{case_name}] got={got_lines!r} want={want_lines!r}"
                )

    if verbose:
        print("BEHAVIORAL + STATIC CHECKS: PASS")


def build_injections():
    """Return 46 mutations (rw01..rw46; single-site except rw19 modifying both templates) covering every changed set declaration, hot-add helper, guard, and migration/mirroring path."""
    inj = []
    # rw01..rw10: re-introduce interval to each of the 5 DNS sets in rule and global tproxy templates
    for idx_t, rel in enumerate(("router/rule/surflare-lan-tproxy.nft", "router/global/surflare-lan-tproxy.nft")):
        for idx_s, sname in enumerate(ALL_DNS_SETS, start=1):
            num = idx_t * 5 + idx_s
            def make_tpl_mut(r=rel, s=sname):
                def mut(root):
                    p = root / r
                    txt = p.read_text(encoding="utf-8")
                    out, n = re.subn(
                        rf"(set {re.escape(s)} \{{[^}}]*?\bflags )timeout;",
                        r"\1interval, timeout;",
                        txt,
                        count=1,
                        flags=re.S,
                    )
                    assert n == 1, f"mutation missed {r}:{s}"
                    p.write_text(out, encoding="utf-8")
                return mut
            inj.append((f"rw{num:02d}_{pathlib.Path(rel).parent.name}_{sname}_interval", make_tpl_mut()))

    # rw11..rw15: re-introduce interval to each of the 5 DNS sets inside _install_killswitch heredoc
    for idx_s, sname in enumerate(ALL_DNS_SETS, start=11):
        def make_ks_mut(s=sname):
            def mut(root):
                p = root / "surflare_watchdog.sh"
                txt = p.read_text(encoding="utf-8")
                out, n = re.subn(
                    rf"(set {re.escape(s)}\s+\{{[^}}]*\bflags )timeout;",
                    r"\1interval, timeout;",
                    txt,
                    count=1,
                )
                assert n == 1, f"mutation missed killswitch:{s}"
                p.write_text(out, encoding="utf-8")
            return mut
        inj.append((f"rw{idx_s:02d}_killswitch_{sname}_interval", make_ks_mut()))

    # rw16..rw18: re-introduce interval in _ensure_gmail_smtp_ks (v4, v6) & _ensure_surflare_control_ks
    for num, sname, fam in (
        (16, "gmail_smtp", "ipv4_addr"),
        (17, "gmail_smtp6", "ipv6_addr"),
        (18, "surflare_control", "ipv4_addr"),
    ):
        def make_hot_mut(s=sname, f=fam):
            def mut(root):
                p = root / "surflare_watchdog.sh"
                txt = p.read_text(encoding="utf-8")
                # Replace only inside the specific nft add set call for sname
                pat = rf"(nft add set inet killswitch {re.escape(s)} \\\n\t\t'\{{ type {f}; flags )timeout;( timeout 1h; \}}')"
                out, n = re.subn(pat, r"\1interval, timeout;\2", txt, count=1)
                assert n == 1, f"mutation missed hot-add {s}"
                p.write_text(out, encoding="utf-8")
            return mut
        inj.append((f"rw{num:02d}_hotadd_{sname}_interval", make_hot_mut()))

    # rw19: accidentally strip interval from authorized prefix set cn_direct
    def mut_rw19(root):
        for r in ("router/rule/surflare-lan-tproxy.nft", "router/global/surflare-lan-tproxy.nft"):
            p = root / r
            txt = p.read_text(encoding="utf-8")
            out, n = re.subn(
                r"(set cn_direct \{[^}]*\bflags )interval;",
                r"\1timeout;",
                txt,
                count=1,
                flags=re.S,
            )
            assert n == 1
            p.write_text(out, encoding="utf-8")
    inj.append(("rw19_prefix_set_cn_direct_lost_interval", mut_rw19))

    # rw20: delete legacy-interval check from _killswitch_needs_install()
    def mut_rw20(root):
        p = root / "surflare_watchdog.sh"
        txt = p.read_text(encoding="utf-8")
        needle = '\t\ts && /(^|[[:space:];{])flags([[:space:]]|[[:space:]][^;}]*[[:space:],;])interval([[:space:],;}]|$)/ { bad = 1 }\n'
        marker = "_killswitch_needs_install() {"
        next_marker = "\n_install_killswitch()"
        s_idx = txt.index(marker)
        e_idx = txt.index(next_marker, s_idx)
        body = txt[s_idx:e_idx]
        assert body.count(needle) == 1
        p.write_text(txt[:s_idx] + body.replace(needle, "", 1) + txt[e_idx:], encoding="utf-8")
    inj.append(("rw20_killswitch_needs_install_no_interval_check", mut_rw20))

    # rw21: disable legacy-interval check inside _lan_tproxy_needs_restore()
    def mut_rw21(root):
        p = root / "surflare_watchdog.sh"
        txt = p.read_text(encoding="utf-8")
        marker = "_lan_tproxy_needs_restore() {"
        pos = txt.index(marker)
        head, tail = txt[:pos], txt[pos:]
        needle = "\tif command -v _tproxy_has_legacy_interval_sets >/dev/null 2>&1 && _tproxy_has_legacy_interval_sets; then\n"
        assert needle in tail
        tail = tail.replace(needle, "\tif false; then\n", 1)
        p.write_text(head + tail, encoding="utf-8")
    inj.append(("rw21_lan_tproxy_needs_restore_no_reload", mut_rw21))

    # rw22: disable anti-loop END predicate inside _tproxy_has_legacy_interval_sets()
    def mut_rw22(root):
        p = root / "surflare_watchdog.sh"
        txt = p.read_text(encoding="utf-8")
        needle = "\t\t\texit !(cnt == 5 && !dup && !bad && d == 0)\n"
        assert txt.count(needle) == 1
        p.write_text(txt.replace(needle, "\t\t\texit 0\n", 1), encoding="utf-8")
    inj.append(("rw22_tproxy_has_legacy_missing_antiloop", mut_rw22))

    # rw23: delete _killswitch_needs_install upgrade call in _cleanup_on_startup adopt path
    def mut_rw23(root):
        p = root / "surflare_watchdog.sh"
        txt = p.read_text(encoding="utf-8")
        needle = "\t\t\tif _killswitch_needs_install; then\n\t\t\t\tif _install_killswitch; then\n\t\t\t\t\t_killswitch_armed=1\n\t\t\t\t\t_ks_rebuilt=1\n\t\t\t\tfi\n\t\t\tfi\n"
        assert txt.count(needle) == 1
        p.write_text(txt.replace(needle, "", 1), encoding="utf-8")
    inj.append(("rw23_adopt_missing_killswitch_migration", mut_rw23))

    # rw24: replace legacy-interval _tproxy_needs_restore=1 with no-op in _cleanup_on_startup adopt path
    def mut_rw24(root):
        p = root / "surflare_watchdog.sh"
        txt = p.read_text(encoding="utf-8")
        needle = '\t\t\t\t_tproxy_needs_restore=1\n\t\t\t\tlog "Startup: tproxy DNS host sets carry legacy interval flag, will restore"\n'
        assert txt.count(needle) == 1
        p.write_text(txt.replace(needle, "\t\t\t\t:\n", 1), encoding="utf-8")
    inj.append(("rw24_adopt_missing_tproxy_migration", mut_rw24))

    # rw25: remove duplicate-set !dup check from _tproxy_has_legacy_interval_sets()
    def mut_rw25(root):
        p = root / "surflare_watchdog.sh"
        txt = p.read_text(encoding="utf-8")
        needle = "exit !(cnt == 5 && !dup && !bad && d == 0)"
        assert txt.count(needle) == 1
        p.write_text(txt.replace(needle, "exit !(cnt == 5 && !bad && d == 0)", 1), encoding="utf-8")
    inj.append(("rw25_duplicate_set_guard_removed", mut_rw25))

    # rw26: omit _zoro_mode_loss_alert when adopt rebuilds killswitch alone (_ks_rebuilt=1)
    def mut_rw26(root):
        p = root / "surflare_watchdog.sh"
        txt = p.read_text(encoding="utf-8")
        needle = (
            '\t\tif [ "$_ks_rebuilt" -eq 1 ] && [ "$_tp_restored" -eq 0 ]; then\n'
            "\t\t\tif command -v _zoro_mode_loss_alert >/dev/null 2>&1; then\n"
            "\t\t\t\t_zoro_mode_loss_alert || true\n"
            "\t\t\tfi\n"
            "\t\tfi\n"
        )
        assert txt.count(needle) == 1
        p.write_text(txt.replace(needle, "\t\t:\n", 1), encoding="utf-8")
    inj.append(("rw26_adopt_ks_rebuilt_missing_zoro_restore", mut_rw26))

    # rw27: hardcode /etc/surflare-lan-tproxy.nft inside _restore_tproxy()
    def mut_rw27(root):
        p = root / "surflare_watchdog.sh"
        txt = p.read_text(encoding="utf-8")
        needle = '_restore_tproxy() {\n\tlocal _lan_tproxy_nft="${SURFLARE_LAN_TPROXY_NFT:-/etc/surflare-lan-tproxy.nft}"'
        assert txt.count(needle) == 1
        p.write_text(txt.replace(needle, '_restore_tproxy() {\n\tlocal _lan_tproxy_nft="/etc/surflare-lan-tproxy.nft"', 1), encoding="utf-8")
    inj.append(("rw27_restore_tproxy_ignores_override", mut_rw27))

    # rw28: skip calling _tproxy_has_legacy_interval_sets() inside _cleanup_on_startup()
    def mut_rw28(root):
        p = root / "surflare_watchdog.sh"
        txt = p.read_text(encoding="utf-8")
        needle = '\t\t\tif [ "$_tproxy_needs_restore" -eq 0 ] && _tproxy_has_legacy_interval_sets; then\n'
        assert txt.count(needle) == 1
        p.write_text(txt.replace(needle, "\t\t\tif false; then\n", 1), encoding="utf-8")
    inj.append(("rw28_adopt_missing_legacy_helper_call", mut_rw28))

    # rw29: hardcode /etc/surflare-lan-tproxy.nft in _cleanup_on_startup() md5 drift check
    def mut_rw29(root):
        p = root / "surflare_watchdog.sh"
        txt = p.read_text(encoding="utf-8")
        needle = '_cur_md5=$(md5sum "${SURFLARE_LAN_TPROXY_NFT:-/etc/surflare-lan-tproxy.nft}" 2>/dev/null | awk \'{print $1}\')'
        assert txt.count(needle) == 1
        p.write_text(txt.replace(needle, "_cur_md5=$(md5sum /etc/surflare-lan-tproxy.nft 2>/dev/null | awk '{print $1}')", 1), encoding="utf-8")
    inj.append(("rw29_startup_md5_ignores_override", mut_rw29))

    # rw30: drop SURFLARE_LAN_TPROXY_NFT override in _lan_tproxy_needs_restore() md5 check
    def mut_rw30(root):
        p = root / "surflare_watchdog.sh"
        txt = p.read_text(encoding="utf-8")
        needle = '\t\t[ -n "${SURFLARE_LAN_TPROXY_NFT:-}" ] && _cur=$(md5sum "$SURFLARE_LAN_TPROXY_NFT" 2>/dev/null | awk \'{print $1}\')\n'
        assert txt.count(needle) == 1
        p.write_text(txt.replace(needle, "", 1), encoding="utf-8")
    inj.append(("rw30_tproxy_needs_restore_md5_ignores_override", mut_rw30))

    # rw31: restore inverted healthy-tick order (tproxy restore BEFORE killswitch rebuild)
    def mut_rw31(root):
        p = root / "surflare_watchdog.sh"
        txt = p.read_text(encoding="utf-8")
        m_blk = re.search(
            r"(\n\t\t_healthy_ks_rebuilt=0\n.*?\n\t\telif \[ \"\$_healthy_ks_rebuilt\" -eq 1 \]; then\n\t\t\t_update_bypass_devices\n\t\tfi)",
            txt,
            re.S,
        )
        assert m_blk, "healthy-tick migration block missing for rw31"
        inverted = """
\t\tif _lan_tproxy_needs_restore; then
\t\t\t_restore_tproxy
\t\t\t_update_bypass_devices
\t\tfi
\t\tif _killswitch_needs_install; then
\t\t\tif _install_killswitch; then
\t\t\t\t_killswitch_armed=1
\t\t\tfi
\t\tfi"""
        p.write_text(txt.replace(m_blk.group(1), inverted, 1), encoding="utf-8")
    inj.append(("rw31_healthy_tick_inverted_ks_after_tproxy", mut_rw31))

    # rw32: gate adopt Zoro fallback on _tproxy_needs_restore == 0 instead of _tp_restored == 0
    def mut_rw32(root):
        p = root / "surflare_watchdog.sh"
        txt = p.read_text(encoding="utf-8")
        needle = '\t\tif [ "$_ks_rebuilt" -eq 1 ] && [ "$_tp_restored" -eq 0 ]; then\n'
        assert txt.count(needle) == 1
        p.write_text(
            txt.replace(needle, '\t\tif [ "$_ks_rebuilt" -eq 1 ] && [ "$_tproxy_needs_restore" -eq 0 ]; then\n', 1),
            encoding="utf-8",
        )
    inj.append(("rw32_adopt_restore_fail_skips_zoro_fallback", mut_rw32))

    # rw33: drop emptiness (-s) guard from _restore_tproxy() template precheck
    def mut_rw33(root):
        p = root / "surflare_watchdog.sh"
        txt = p.read_text(encoding="utf-8")
        needle = '\tif [ ! -f "$_lan_tproxy_nft" ] || [ ! -r "$_lan_tproxy_nft" ] || [ ! -s "$_lan_tproxy_nft" ]; then\n'
        assert txt.count(needle) == 1
        p.write_text(
            txt.replace(needle, '\tif [ ! -f "$_lan_tproxy_nft" ] || [ ! -r "$_lan_tproxy_nft" ]; then\n', 1),
            encoding="utf-8",
        )
    inj.append(("rw33_restore_tproxy_missing_size_guard", mut_rw33))

    # rw34: drop table inet sw_lan_tproxy header check in _tproxy_has_legacy_interval_sets()
    def mut_rw34(root):
        p = root / "surflare_watchdog.sh"
        txt = p.read_text(encoding="utf-8")
        needle = '\tgrep -Eq \'^[[:space:]]*table[[:space:]]+inet[[:space:]]+sw_lan_tproxy([[:space:]{]|$)\' "$_tp_nft" || return 1\n'
        assert txt.count(needle) == 1
        p.write_text(txt.replace(needle, "", 1), encoding="utf-8")
    inj.append(("rw34_tproxy_has_legacy_missing_table_guard", mut_rw34))

    # rw35: disable DNS host-cache mirroring inside _install_killswitch()
    def mut_rw35(root):
        p = root / "surflare_watchdog.sh"
        txt = p.read_text(encoding="utf-8")
        needle = '\tif _tp_live=$(nft list table inet sw_lan_tproxy 2>/dev/null) && [ -n "$_tp_live" ]; then\n'
        assert txt.count(needle) == 1
        p.write_text(txt.replace(needle, "\tif false; then\n", 1), encoding="utf-8")
    inj.append(("rw35_install_killswitch_no_dns_cache_mirror", mut_rw35))

    # rw36: bypass range/CIDR + strict IP validation inside _install_killswitch() mirror parser
    def mut_rw36(root):
        p = root / "surflare_watchdog.sh"
        txt = p.read_text(encoding="utf-8")
        needle = (
            '\t\t\t\t\t\t\t\t\tif (e == "" || index(e, "-") > 0 || index(e, "/") > 0) continue\n'
            '\t\t\t\t\t\t\t\t\tnt = split(e, tok, /[[:space:]]+/)\n'
            '\t\t\t\t\t\t\t\t\tip = tok[1]\n'
            '\t\t\t\t\t\t\t\t\tif (nt > 1 && tok[2] !~ /^(timeout|expires|counter|comment)$/) continue\n'
            '\t\t\t\t\t\t\t\t\tok_ip = is_v6 ? valid_v6(ip) : valid_v4(ip)\n'
        )
        repl = (
            '\t\t\t\t\t\t\t\t\tif (e == "") continue\n'
            '\t\t\t\t\t\t\t\t\tnt = split(e, tok, /[[:space:]]+/)\n'
            '\t\t\t\t\t\t\t\t\tip = tok[1]\n'
            '\t\t\t\t\t\t\t\t\tok_ip = 1\n'
        )
        assert txt.count(needle) == 1
        p.write_text(txt.replace(needle, repl, 1), encoding="utf-8")
    inj.append(("rw36_install_killswitch_mirror_allows_ranges", mut_rw36))

    # rw37: drop fail-closed escaped-quote guard inside _install_killswitch() mirror parser
    def mut_rw37(root):
        p = root / "surflare_watchdog.sh"
        txt = p.read_text(encoding="utf-8")
        needle = "\t\t\t\t\tif (bad_q) set_bad = 1\n"
        assert txt.count(needle) == 1
        p.write_text(txt.replace(needle, "", 1), encoding="utf-8")
    inj.append(("rw37_install_killswitch_mirror_bad_quote_leaks", mut_rw37))

    # rw38: skip valid_v6() validation inside _install_killswitch() mirror parser
    def mut_rw38(root):
        p = root / "surflare_watchdog.sh"
        txt = p.read_text(encoding="utf-8")
        needle = "\t\t\t\t\t\t\t\t\tok_ip = is_v6 ? valid_v6(ip) : valid_v4(ip)\n"
        assert txt.count(needle) == 1
        p.write_text(
            txt.replace(needle, "\t\t\t\t\t\t\t\t\tok_ip = is_v6 ? 1 : valid_v4(ip)\n", 1),
            encoding="utf-8",
        )
    inj.append(("rw38_install_killswitch_mirror_skips_v6_check", mut_rw38))

    # rw39: drop tok[2] attribute whitelist inside _install_killswitch() mirror parser
    def mut_rw39(root):
        p = root / "surflare_watchdog.sh"
        txt = p.read_text(encoding="utf-8")
        needle = "\t\t\t\t\t\t\t\t\tif (nt > 1 && tok[2] !~ /^(timeout|expires|counter|comment)$/) continue\n"
        assert txt.count(needle) == 1
        p.write_text(txt.replace(needle, "", 1), encoding="utf-8")
    inj.append(("rw39_install_killswitch_mirror_allows_bogus_attr", mut_rw39))

    # rw40: drop unclosed-brace depth check (d == 0) in _tproxy_has_legacy_interval_sets()
    def mut_rw40(root):
        p = root / "surflare_watchdog.sh"
        txt = p.read_text(encoding="utf-8")
        needle = "\t\t\texit !(cnt == 5 && !dup && !bad && d == 0)\n"
        assert txt.count(needle) == 1
        p.write_text(txt.replace(needle, "\t\t\texit !(cnt == 5 && !dup && !bad)\n", 1), encoding="utf-8")
    inj.append(("rw40_tproxy_has_legacy_missing_brace_guard", mut_rw40))

    # rw41: skip valid_v4() validation inside _install_killswitch() mirror parser
    def mut_rw41(root):
        p = root / "surflare_watchdog.sh"
        txt = p.read_text(encoding="utf-8")
        needle = "\t\t\t\t\t\t\t\t\tok_ip = is_v6 ? valid_v6(ip) : valid_v4(ip)\n"
        assert txt.count(needle) == 1
        p.write_text(
            txt.replace(needle, "\t\t\t\t\t\t\t\t\tok_ip = is_v6 ? valid_v6(ip) : 1\n", 1),
            encoding="utf-8",
        )
    inj.append(("rw41_install_killswitch_mirror_skips_v4_check", mut_rw41))

    # rw42: skip clearing zoro_mode_restore.stamp inside _restore_tproxy()
    def mut_rw42(root):
        p = root / "surflare_watchdog.sh"
        txt = p.read_text(encoding="utf-8")
        needle = (
            '\tif [ "$_load_ok" -eq 1 ] && command -v _clear_zoro_restore_stamp >/dev/null 2>&1; then\n'
            "\t\t_clear_zoro_restore_stamp\n"
            "\tfi\n"
        )
        assert txt.count(needle) == 1
        p.write_text(txt.replace(needle, "", 1), encoding="utf-8")
    inj.append(("rw42_restore_tproxy_missing_clear_zoro_stamp", mut_rw42))

    # rw43: revert retired main-loop killswitch guard to missing-table only (skipping _killswitch_needs_install)
    def mut_rw43(root):
        p = root / "surflare_watchdog.sh"
        txt = p.read_text(encoding="utf-8")
        needle = "\t\tif _killswitch_needs_install || nft list table inet surflare_boot_lock >/dev/null 2>&1; then\n"
        assert txt.count(needle) == 1
        p.write_text(
            txt.replace(
                needle,
                "\t\tif ! nft list table inet killswitch >/dev/null 2>&1 || nft list table inet surflare_boot_lock >/dev/null 2>&1; then\n",
                1,
            ),
            encoding="utf-8",
        )
    inj.append(("rw43_retired_loop_missing_ks_needs_install", mut_rw43))

    # rw44: remove Seam B _update_bypass_devices repopulation from retired main-loop branch
    def mut_rw44(root):
        p = root / "surflare_watchdog.sh"
        txt = p.read_text(encoding="utf-8")
        needle = '\t\t\tif [ "$_retired_ks_rebuilt" -eq 1 ]; then\n\t\t\t\t_update_bypass_devices\n\t\t\tfi\n'
        assert txt.count(needle) == 1
        p.write_text(txt.replace(needle, "", 1), encoding="utf-8")
    inj.append(("rw44_retired_loop_missing_seam_b_bypass_sync", mut_rw44))

    # rw45: revert retired startup killswitch guard to boot_lock-only (skipping _killswitch_needs_install)
    def mut_rw45(root):
        p = root / "surflare_watchdog.sh"
        txt = p.read_text(encoding="utf-8")
        needle = (
            "elif _session_mode_is_retired; then\n"
            "\t_killswitch_armed=1\n"
            "\tif _killswitch_needs_install || nft list table inet surflare_boot_lock >/dev/null 2>&1; then\n"
            "\t\t_startup_ks_need=1\n"
            "\tfi\n"
        )
        assert txt.count(needle) == 1
        p.write_text(
            txt.replace(
                needle,
                "elif _session_mode_is_retired; then\n"
                "\t_killswitch_armed=1\n"
                "\tif nft list table inet surflare_boot_lock >/dev/null 2>&1; then\n"
                "\t\t_startup_ks_need=1\n"
                "\tfi\n",
                1,
            ),
            encoding="utf-8",
        )
    inj.append(("rw45_retired_startup_missing_ks_needs_install", mut_rw45))

    # rw46: remove Seam B _update_bypass_devices repopulation from retired startup branch
    def mut_rw46(root):
        p = root / "surflare_watchdog.sh"
        txt = p.read_text(encoding="utf-8")
        needle = '\t\tif [ "$_startup_ks_rebuilt" -eq 1 ]; then\n\t\t\t_update_bypass_devices\n\t\tfi\n'
        assert txt.count(needle) == 1
        p.write_text(txt.replace(needle, "", 1), encoding="utf-8")
    inj.append(("rw46_retired_startup_missing_seam_b_bypass_sync", mut_rw46))

    return inj


def run_injections():
    injections = build_injections()
    killed = 0
    for name, mutator in injections:
        with tempfile.TemporaryDirectory() as td:
            mroot = pathlib.Path(td) / "repo"
            shutil.copytree(REPO_ROOT / "router", mroot / "router")
            (mroot / "surflare_watchdog.sh").write_text(
                (REPO_ROOT / "surflare_watchdog.sh").read_text(encoding="utf-8"), encoding="utf-8"
            )
            mutator(mroot)
            caught = False
            try:
                check_static_tree(mroot)
                run_behavioral_tests(mroot, verbose=False)
            except AssertionError as exc:
                caught = True
                if name.startswith("rw43_"):
                    assert "retired-loop order mismatch (1,0,0,1,1):" in str(exc), (
                        f"rw43 killed for wrong vector: {exc}"
                    )
                print(f"INJECTION {name}: KILLED ({exc})")
            if not caught:
                raise AssertionError(f"SURVIVED injection {name}!")
            if name.startswith("rw16_") or name.startswith("rw17_") or name.startswith("rw18_"):
                beh_caught = False
                try:
                    run_behavioral_tests(mroot, verbose=False)
                except AssertionError:
                    beh_caught = True
                assert beh_caught, f"behavioral suite failed to kill hot-add mutation {name}"
            killed += 1
    print(f"INJECTIONS: {killed}/{len(injections)} killed")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--injections", action="store_true")
    args = parser.parse_args()
    check_static_tree(REPO_ROOT)
    run_behavioral_tests(REPO_ROOT, verbose=True)
    if args.injections:
        run_injections()


if __name__ == "__main__":
    main()
