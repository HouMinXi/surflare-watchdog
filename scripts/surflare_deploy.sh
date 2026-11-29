#!/usr/bin/env bash
# Deploy the version-locked release contract router bundle (or full router manifest
# with --all) to N100 with local pre-flight syntax checks, remote staging +
# checksum verification, pre-mutation snapshot backup, an on-box detached
# deadman auto-rollback timer, post-restart verification, and rollback.sh.
#
# Runs from the developer machine (Z66 or Mac), NOT on N100.
# bypass-macs.conf is intentionally excluded from scripts/installed-files.list:
# the router holds live household MACs while this repo holds placeholders.
# shellcheck disable=SC2029  # client-side variables expand cleanly into commands

set -euo pipefail

N100="${N100:-root@192.168.100.1}"
SSH_CMD="${SSH_CMD:-ssh}"
SCP_CMD="${SCP_CMD:-scp}"
# SCP_CMD is used quoted, so it must name one command, not "scp -O". That means the
# copy runs in whatever protocol this scp defaults to, and OpenSSH 9 and later default
# to SFTP, which needs an sftp server on the box (/usr/lib/sftp-server here). A box
# without one copies nothing; point SCP_CMD at a wrapper script if that ever happens.
DEPLOY_MODE="${DEPLOY_MODE:-rule}"
DEPLOY_WAIT="${DEPLOY_WAIT:-30}"
DEPLOY_CONFIRM_TIMEOUT="${DEPLOY_CONFIRM_TIMEOUT:-}"
REMOTE_ROOT="${REMOTE_ROOT:-}"
NO_RESTART=0
FORCE=0
DEPLOY_ALL=0
ROLLBACK_OPT=0
DEPLOY_REPO="${DEPLOY_REPO:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
_DEPLOY_WORK=""
_BUNDLE_SRCS=()
_BUNDLE_DESTS=()
_BUNDLE_MODES=()
_RELEASE_ID=""
_LOCAL_TGZ=""
_REMOTE_STAGE_TGZ=""
_REMOTE_STAGE_DIR=""
_REMOTE_BACKUP_DIR=""

CORE_BUNDLE_KEYS=(
	"surflare_watchdog.sh"
	"router/zoro-exit"
	"router/services/procd/surflare-watchdog"
	"router/services/procd/surflare-bootlock"
	"router/rule/hotplug-nftables-20-surflare-lan-tproxy"
	"router/@MODE@/surflare-lan-tproxy.nft"
)

# Print NODE= and TRANSIT= values from a watchdog file, one per line,
# quotes kept, trailing comments stripped.  Missing lines print nothing.
_cfg_vals() {
	{
		grep -m1 '^NODE=' "$1"
		grep -m1 '^TRANSIT=' "$1"
	} 2>/dev/null |
		sed 's/[[:space:]]*#.*$//' || true
}

# Refuse when local NODE=/TRANSIT= differ from live (I10).  The live box
# may be mid-soak on spliced values (e.g. a dedicated-IP trial); an
# unguarded deploy would silently revert that soak.  --force overrides,
# but still asks.
# $1 = local cfg vals, $2 = live cfg vals, $3 = force flag
_live_cfg_guard() {
	[ "$1" = "$2" ] && return 0
	echo "NODE=/TRANSIT= differ between local file and live N100:" >&2
	printf '  local: %s\n' "$1" >&2
	printf '  live : %s\n' "$2" >&2
	if [ "$3" -ne 1 ]; then
		echo "FATAL: refusing to deploy. Splice the live values into the local file, or re-run with --force." >&2
		return 1
	fi
	read -r -p "--force given. Overwrite live NODE=/TRANSIT= with local values? [y/N] " _fc
	if [ "${_fc,,}" != "y" ]; then
		echo "Aborted."
		return 1
	fi
	return 0
}

usage() {
	cat >&2 <<'EOF'
Usage: surflare_deploy.sh [--mode rule|global] [--all] [--no-restart] [--force]
                          [--rollback] [--repo DIR] [--remote HOST]
                          [--confirm-timeout SECS]
Installs the versioned router bundle from scripts/installed-files.list.
Single bare file arguments are rejected so version-coupled scripts never skew.
EOF
}

_is_core_entry() {
	local _key="$1" _k
	for _k in "${CORE_BUNDLE_KEYS[@]}"; do
		[ "$_key" = "$_k" ] && return 0
	done
	return 1
}

_check_local_syntax() {
	local _file="$1" _shebang
	_shebang=$(head -1 "$_file" 2>/dev/null || true)
	case "$_file" in
	*.py)
		PYTHONDONTWRITEBYTECODE=1 python3 -B -c 'import ast, pathlib, sys; ast.parse(pathlib.Path(sys.argv[1]).read_bytes(), filename=sys.argv[1])' "$_file"
		return $?
		;;
	esac
	case "$_shebang" in
	*bash*)
		bash -n "$_file"
		;;
	*sh*)
		sh -n "$_file" || return 1
		if command -v busybox >/dev/null 2>&1; then
			busybox ash -n "$_file" || return 1
		fi
		;;
	*)
		test -s "$_file"
		;;
	esac
}

_rb_lock_acquire_sh() {
	local _mode="$1"
	local _bak_var _err_pfx _rb_ok_pfx="" _done_guard _pre_guard=""
	if [ "$_mode" = "rollback" ]; then
		_bak_var="BACKUP_DIR"
		_err_pfx="ROLLBACK ERROR"
		_done_guard='[ "${DEADMAN_RB:-0}" -eq 1 ] && [ -f "${BACKUP_DIR}/COMMITTED" ] && exit 0
[ -f "${BACKUP_DIR}/ROLLED_BACK" ] && exit 0'
		_pre_guard="${_done_guard}"
	else
		_bak_var="BAK"
		_err_pfx="FATAL"
		if [ "$_mode" = "verify" ]; then
			_rb_ok_pfx="VERIFY_ROLLBACK_OK"
		else
			_rb_ok_pfx="APPLY_ROLLBACK_OK"
		fi
		_done_guard="if [ -f \"\${BAK}/ROLLED_BACK\" ]; then
    echo \"WARN: deadman already rolled back \${REL}\" >&2
    rm -f \"\${R}/run/surflare_restarting\" 2>/dev/null || true
    rm -rf \"\$STAGE\" \"\$TGZ\"
    [ \"\${_v_locked:-0}\" -eq 1 ] && rm -rf \"\$LOCK_DIR\" 2>/dev/null || true
    _v_locked=0
    echo \"${_rb_ok_pfx}:\${REL}\"
    exit 1
fi"
	fi
	[ -n "$_pre_guard" ] && printf '%s\n' "$_pre_guard"
	cat <<LOCKEOF
LOCK_DIR="\${${_bak_var}}/.rb.lock"
_rb_pid_alive() {
    kill -0 "\$1" 2>/dev/null || return 1
    if [ -r "/proc/\$1/status" ]; then
        grep -q '^State:[[:space:]]*Z' "/proc/\$1/status" 2>/dev/null && return 1
    fi
    return 0
}
_rb_reclaim_cleanup() {
    if [ "\$_v_locked" -eq 1 ]; then
        rm -rf "\$LOCK_DIR" 2>/dev/null || true
    elif [ "\$_v_reclaim" -eq 1 ]; then
        rm -rf "\${LOCK_DIR}/reclaim" 2>/dev/null || true
    elif [ "\$_v_takeover" -eq 1 ]; then
        rmdir "\${LOCK_DIR}/reclaim/takeover" 2>/dev/null || true
    fi
    _v_locked=0
    _v_reclaim=0
    _v_takeover=0
}
_rb_reclaim_retry() {
    [ "\$_stale_retry" -lt 3 ] || return 1
    _stale_retry=\$((_stale_retry + 1))
    _rp=\$(cat "\${LOCK_DIR}/reclaim/pid" 2>/dev/null || true)
    case "\$_rp" in
        ''|*[!0-9]*)
            if mkdir "\${LOCK_DIR}/reclaim/takeover" 2>/dev/null; then
                _v_takeover=1
                sleep 1
                _cur_rp=\$(cat "\${LOCK_DIR}/reclaim/pid" 2>/dev/null || true)
                case "\$_cur_rp" in
                    ''|*[!0-9]*)
                        if mv "\${LOCK_DIR}/reclaim" "\${LOCK_DIR}/reclaim.stale.\$\$" 2>/dev/null; then
                            _v_takeover=0
                            rm -rf "\${LOCK_DIR}/reclaim.stale.\$\$" 2>/dev/null || true
                            _vi=30
                            return 0
                        fi ;;
                esac
                rmdir "\${LOCK_DIR}/reclaim/takeover" 2>/dev/null || true
                _v_takeover=0
            fi ;;
        *)
            if ! _rb_pid_alive "\$_rp" && mkdir "\${LOCK_DIR}/reclaim/takeover" 2>/dev/null; then
                _v_takeover=1
                _cur_rp=\$(cat "\${LOCK_DIR}/reclaim/pid" 2>/dev/null || true)
                if [ "\$_cur_rp" = "\$_rp" ] && ! _rb_pid_alive "\$_cur_rp"; then
                    if mv "\${LOCK_DIR}/reclaim" "\${LOCK_DIR}/reclaim.stale.\$\$" 2>/dev/null; then
                        _v_takeover=0
                        rm -rf "\${LOCK_DIR}/reclaim.stale.\$\$" 2>/dev/null || true
                        _vi=30
                        return 0
                    fi
                fi
                rmdir "\${LOCK_DIR}/reclaim/takeover" 2>/dev/null || true
                _v_takeover=0
            fi ;;
    esac
    _vi=20
    sleep 1
    return 0
}
_v_locked=0
_v_reclaim=0
_v_takeover=0
_vi=0
_stale_retry=0
trap '_rb_reclaim_cleanup' EXIT
trap '_rb_reclaim_cleanup; exit 129' HUP
trap '_rb_reclaim_cleanup; exit 130' INT
trap '_rb_reclaim_cleanup; exit 143' TERM
while ! mkdir "\$LOCK_DIR" 2>/dev/null; do
${_done_guard}
    if [ "\$_vi" -ge 30 ]; then
        _hp=\$(cat "\${LOCK_DIR}/pid" 2>/dev/null || true)
        case "\$_hp" in
            ''|*[!0-9]*)
                if mkdir "\${LOCK_DIR}/reclaim" 2>/dev/null; then
                    _v_reclaim=1
                    printf '%s\n' "\$\$" > "\${LOCK_DIR}/reclaim/pid" 2>/dev/null || true
                    sleep 1
                    _cur_hp=\$(cat "\${LOCK_DIR}/pid" 2>/dev/null || true)
                    case "\$_cur_hp" in
                        ''|*[!0-9]*)
                            if mv "\$LOCK_DIR" "\${LOCK_DIR}.stale.\$\$" 2>/dev/null; then
                                _v_reclaim=0
                                rm -rf "\${LOCK_DIR}.stale.\$\$" 2>/dev/null || true
                                _vi=0
                                _stale_retry=0
                                continue
                            fi
                            ;;
                    esac
                    rm -rf "\${LOCK_DIR}/reclaim" 2>/dev/null || true
                    _v_reclaim=0
                fi
                _rb_reclaim_retry && continue
                echo "${_err_pfx}: lock held without valid PID after 30s" >&2
                exit 1 ;;
            *)
                if ! _rb_pid_alive "\$_hp"; then
                    if mkdir "\${LOCK_DIR}/reclaim" 2>/dev/null; then
                        _v_reclaim=1
                        printf '%s\n' "\$\$" > "\${LOCK_DIR}/reclaim/pid" 2>/dev/null || true
                        _cur_hp=\$(cat "\${LOCK_DIR}/pid" 2>/dev/null || true)
                        if [ "\$_cur_hp" = "\$_hp" ] && ! _rb_pid_alive "\$_cur_hp"; then
                            if mv "\$LOCK_DIR" "\${LOCK_DIR}.stale.\$\$" 2>/dev/null; then
                                _v_reclaim=0
                                rm -rf "\${LOCK_DIR}.stale.\$\$" 2>/dev/null || true
                                _vi=0
                                _stale_retry=0
                                continue
                            fi
                        fi
                        rm -rf "\${LOCK_DIR}/reclaim" 2>/dev/null || true
                        _v_reclaim=0
                    fi
                    _rb_reclaim_retry && continue
                fi
                echo "${_err_pfx}: active lock held by PID \${_hp} after 30s" >&2
                exit 1 ;;
        esac
    fi
    _vi=\$((_vi + 1))
    sleep 1
done
_v_locked=1
_v_reclaim=0
_v_takeover=0
printf '%s\n' "\$\$" > "\${LOCK_DIR}/pid" 2>/dev/null || true
trap '[ "\$_v_locked" -eq 1 ] && rm -rf "\$LOCK_DIR" 2>/dev/null || true' EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM
${_done_guard}
LOCKEOF
}

_remote_live_unpinned_check_sh() {
	cat <<'PINCEOF'
_wd_live=0
_wd_pid=""
if [ -f "${R}/run/surflare_watchdog.pid" ]; then
    _wd_pid=$(cat "${R}/run/surflare_watchdog.pid" 2>/dev/null || true)
    case "$_wd_pid" in
        ''|*[!0-9]*|0|1) ;;
        *)
            if kill -0 "$_wd_pid" 2>/dev/null; then
                if [ ! -r "/proc/${_wd_pid}/status" ] || ! grep -q '^State:[[:space:]]*Z' "/proc/${_wd_pid}/status" 2>/dev/null; then
                    _wd_live=1
                fi
            fi
            ;;
    esac
fi
if [ "$_wd_live" -eq 0 ] && [ -z "$R" ] && [ -d /proc ]; then
    for _p in /proc/[0-9]*; do
        _pid=${_p#/proc/}
        [ "$_pid" = "$$" ] && continue
        if tr '\0' ' ' < "${_p}/cmdline" 2>/dev/null | grep -qE '(^|[ /])surflare_watchdog\.sh( |$)'; then
            _wd_live=1
            _wd_pid="$_pid"
            break
        fi
    done
fi
if [ "$_wd_live" -eq 1 ]; then
    _pin_ok=0
    _ppid=''
    _prel=''
    _proot=''
    if [ -f "${R}/run/surflare_watchdog.bundle_pin" ]; then
        IFS='	' read -r _ppid _prel _proot < "${R}/run/surflare_watchdog.bundle_pin" 2>/dev/null || {
            _ppid=''
            _prel=''
            _proot=''
        }
        if [ "$_ppid" = "$_wd_pid" ] && [ -n "$_prel" ] && [ -n "$_proot" ] && [ -s "${_proot}/.bundle-release" ]; then
            _pin_ok=1
        fi
    fi
    if [ "$_pin_ok" -ne 1 ]; then
        echo "FATAL: live unpinned watchdog running (PID ${_wd_pid}); cannot safely switch bundle with --no-restart (re-run without --no-restart)" >&2
        exit 4
    fi
fi
PINCEOF
}

_stop_and_drain_watchdog_sh() {
	local _ind="${1:-}"
	sed "s/^/${_ind}/" <<'WDSTOPEOF'
_wp_alive() {
    kill -0 "$1" 2>/dev/null || return 1
    if [ -r "/proc/$1/status" ]; then
        grep -q '^State:[[:space:]]*Z' "/proc/$1/status" 2>/dev/null && return 1
    fi
    return 0
}
_old_wp=''
if [ -f "${R}/run/surflare_watchdog.pid" ]; then
    _cand_wp=$(cat "${R}/run/surflare_watchdog.pid" 2>/dev/null || true)
    case "$_cand_wp" in
        ''|*[!0-9]*|0|1) ;;
        *) _wp_alive "$_cand_wp" && _old_wp="$_cand_wp" ;;
    esac
fi
if [ -z "$_old_wp" ] && [ -z "$R" ] && [ -d /proc ]; then
    for _p in /proc/[0-9]*; do
        _pid=${_p#/proc/}
        [ "$_pid" = "$$" ] && continue
        _wp_alive "$_pid" || continue
        if tr '\0' ' ' < "${_p}/cmdline" 2>/dev/null | grep -qE '(^|[ /])surflare_watchdog\.sh( |$)'; then
            _old_wp="$_pid"
            break
        fi
    done
fi
mkdir -p "${R}/run" 2>/dev/null || true
: > "${R}/run/surflare_restarting" 2>/dev/null || true
REMOTE_ROOT="${R}" "${R}/etc/init.d/surflare-watchdog" stop >/dev/null 2>&1 9>&- || true
case "$_old_wp" in
    ''|*[!0-9]*|0|1) ;;
    *)
        if sleep 0.1 2>/dev/null; then
            _wi_max=100
            _wi_step=0.1
        else
            _wi_max=11
            _wi_step=1
        fi
        _wi=0
        while [ "$_wi" -lt "$_wi_max" ] && _wp_alive "$_old_wp"; do
            sleep "$_wi_step"
            _wi=$((_wi + 1))
        done
        if _wp_alive "$_old_wp"; then
            _kill_ok=1
            if [ -z "$R" ] && [ -r "/proc/${_old_wp}/cmdline" ]; then
                tr '\0' ' ' < "/proc/${_old_wp}/cmdline" 2>/dev/null | grep -qE '(^|[ /])surflare_watchdog\.sh( |$)' || _kill_ok=0
            fi
            [ "$_kill_ok" -eq 1 ] && kill "$_old_wp" 2>/dev/null || true
        fi
        ;;
esac
if command -v flock >/dev/null 2>&1 && [ -f "${R}/run/surflare_watchdog.instance.lock" ]; then
    (
        exec 8>>"${R}/run/surflare_watchdog.instance.lock" 2>/dev/null || exit 0
        if sleep 0.1 2>/dev/null; then
            _fl_max=80
            _fl_step=0.1
        else
            _fl_max=9
            _fl_step=1
        fi
        _fl_i=0
        while ! flock -n 8 2>/dev/null; do
            _fl_i=$((_fl_i + 1))
            [ "$_fl_i" -ge "$_fl_max" ] && break
            sleep "$_fl_step"
        done
    )
fi
WDSTOPEOF
}

_write_rollback_script() {
	local _dst="$1"
	cat >"$_dst" <<'RBEOF'
#!/bin/sh
set -u
umask 022

BACKUP_DIR=$(cd "$(dirname "$0")" && pwd)
R="${REMOTE_ROOT:-}"
NO_RESTART_RB=0
DEADMAN_RB=0

while [ $# -gt 0 ]; do
    case "$1" in
        --deadman) DEADMAN_RB=1; shift ;;
        --remote-root) R="$2"; shift 2 ;;
        --no-restart) NO_RESTART_RB=1; shift ;;
        *) shift ;;
    esac
done
RBEOF
	_rb_lock_acquire_sh rollback >>"$_dst"
	cat >>"$_dst" <<'RBEOF'

if [ "$NO_RESTART_RB" -eq 1 ] && [ "$DEADMAN_RB" -eq 0 ]; then
RBEOF
	_remote_live_unpinned_check_sh >>"$_dst"
	cat >>"$_dst" <<'RBEOF'
fi

if [ -f "${BACKUP_DIR}/STAGED_ONLY" ]; then
    echo "ROLLBACK ERROR: bundle staging was never applied (${BACKUP_DIR})" >&2
    exit 1
fi

MANIFEST="${BACKUP_DIR}/BACKUP_MANIFEST.tsv"
if [ ! -f "$MANIFEST" ]; then
    echo "ROLLBACK ERROR: missing ${MANIFEST}" >&2
    exit 1
fi

if [ "$NO_RESTART_RB" -eq 0 ] && [ -x "${R}/etc/init.d/surflare-watchdog" ]; then
RBEOF
	_stop_and_drain_watchdog_sh "    " >>"$_dst"
	cat >>"$_dst" <<'RBEOF'
fi

_flip_current_rb() {
    _fcr_tgt="$1"
    rm -f "${R}/etc/surflare/current.rb.$$" 2>/dev/null || true
    if ln -s "$_fcr_tgt" "${R}/etc/surflare/current.rb.$$" 2>/dev/null && \
        mv -T -f "${R}/etc/surflare/current.rb.$$" "${R}/etc/surflare/current" 2>/dev/null; then
        return 0
    fi
    rm -f "${R}/etc/surflare/current.rb.$$" 2>/dev/null || true
    ln -sfn "$_fcr_tgt" "${R}/etc/surflare/current" 2>/dev/null
}

_rel_cur_set=0
_remove_cur=0
if [ -f "${BACKUP_DIR}/prev_current_target" ]; then
    _pct=$(cat "${BACKUP_DIR}/prev_current_target" 2>/dev/null || true)
    if [ -n "$_pct" ]; then
        case "$_pct" in
            /*) _abs_pct="$_pct" ;;
            *) _abs_pct="${R}/etc/surflare/${_pct}" ;;
        esac
        if [ -d "$_abs_pct" ]; then
            mkdir -p "${R}/etc/surflare"
            chmod 755 "${R}/etc/surflare" 2>/dev/null || true
            if [ -d "${BACKUP_DIR}/prev" ]; then
                if [ -d "${R}/etc/surflare/$(basename "$BACKUP_DIR")/prev" ]; then
                    _prev_rel_tmp="$(basename "$BACKUP_DIR")/prev"
                else
                    _prev_rel_tmp="${BACKUP_DIR}/prev"
                fi
                _flip_current_rb "$_prev_rel_tmp" || true
            fi
            while IFS='	' read -r had_prev mode dest was_link link_target; do
                [ -n "$dest" ] || continue
                [ "$had_prev" = "1" ] || continue
                rel=${dest#/}
                src="${BACKUP_DIR}/prev/${rel}"
                pdst="${_abs_pct}/${rel}"
                [ -f "$src" ] || continue
                if [ ! -f "$pdst" ] || [ "$(sha256sum "$pdst" 2>/dev/null | cut -d' ' -f1)" != "$(sha256sum "$src" | cut -d' ' -f1)" ]; then
                    mkdir -p "$(dirname "$pdst")" 2>/dev/null || true
                    _ptmp="${pdst}.rb.$$"
                    rm -f "$_ptmp" 2>/dev/null || true
                    if cp "$src" "$_ptmp" && chmod "$mode" "$_ptmp" && mv -f "$_ptmp" "$pdst"; then
                        :
                    else
                        rm -f "$_ptmp" 2>/dev/null || true
                    fi
                fi
            done < "$MANIFEST"
            if _flip_current_rb "$_pct"; then
                _rel_cur_set=1
            fi
        fi
    fi
elif [ -f "${BACKUP_DIR}/had_no_current_link" ]; then
    _remove_cur=1
    if [ -d "${BACKUP_DIR}/prev" ]; then
        mkdir -p "${R}/etc/surflare"
        chmod 755 "${R}/etc/surflare" 2>/dev/null || true
        if [ -d "${R}/etc/surflare/$(basename "$BACKUP_DIR")/prev" ]; then
            _prev_rel_cur="$(basename "$BACKUP_DIR")/prev"
        else
            _prev_rel_cur="${BACKUP_DIR}/prev"
        fi
        _flip_current_rb "$_prev_rel_cur" || true
    fi
fi

fail_cnt=0
while IFS='	' read -r had_prev mode dest was_link link_target; do
    [ -n "$dest" ] || continue
    rel=${dest#/}
    target="${R}${dest}"
    rm -f "${target}.new."* "${target}.rb."* 2>/dev/null || true
    if [ "${was_link:-0}" = "1" ] && [ -n "${link_target:-}" ] && [ "$_rel_cur_set" -eq 1 ]; then
        mkdir -p "$(dirname "$target")" || {
            fail_cnt=$((fail_cnt + 1))
            continue
        }
        tmp="${target}.rb.$$"
        if ln -s "$link_target" "$tmp" && mv -f "$tmp" "$target"; then
            if [ "$had_prev" = "1" ]; then
                if [ ! -f "${BACKUP_DIR}/prev/${rel}" ]; then
                    echo "ROLLBACK ERROR: missing backup copy ${BACKUP_DIR}/prev/${rel}" >&2
                    fail_cnt=$((fail_cnt + 1))
                elif [ ! -f "$target" ] || [ "$(sha256sum "$target" | cut -d' ' -f1)" != "$(sha256sum "${BACKUP_DIR}/prev/${rel}" | cut -d' ' -f1)" ]; then
                    echo "ROLLBACK ERROR: restored symlink hash mismatch on ${target}" >&2
                    fail_cnt=$((fail_cnt + 1))
                fi
            fi
        else
            rm -f "$tmp" 2>/dev/null || true
            echo "ROLLBACK ERROR: failed restoring symlink ${target}" >&2
            fail_cnt=$((fail_cnt + 1))
        fi
    elif [ "$had_prev" = "1" ]; then
        src="${BACKUP_DIR}/prev/${rel}"
        if [ ! -f "$src" ]; then
            echo "ROLLBACK ERROR: missing backup copy ${src}" >&2
            fail_cnt=$((fail_cnt + 1))
            continue
        fi
        mkdir -p "$(dirname "$target")" || {
            fail_cnt=$((fail_cnt + 1))
            continue
        }
        tmp="${target}.rb.$$"
        if cp "$src" "$tmp" && chmod "$mode" "$tmp" && mv -f "$tmp" "$target"; then
            if [ "$(sha256sum "$target" | cut -d' ' -f1)" != "$(sha256sum "$src" | cut -d' ' -f1)" ]; then
                echo "ROLLBACK ERROR: restored hash mismatch on ${target}" >&2
                fail_cnt=$((fail_cnt + 1))
            fi
        else
            rm -f "$tmp" 2>/dev/null || true
            echo "ROLLBACK ERROR: failed restoring ${target}" >&2
            fail_cnt=$((fail_cnt + 1))
        fi
    else
        rm -f "$target" || fail_cnt=$((fail_cnt + 1))
    fi
done < "$MANIFEST"

if [ "$_remove_cur" -eq 1 ] && [ "$fail_cnt" -eq 0 ]; then
    rm -f "${R}/etc/surflare/current" 2>/dev/null || true
fi

if [ -f "${BACKUP_DIR}/prev_bundle_version" ]; then
    mkdir -p "${R}/etc/surflare" 2>/dev/null || true
    _bv_tmp="${R}/etc/surflare/bundle-version.rb.$$"
    if cp "${BACKUP_DIR}/prev_bundle_version" "$_bv_tmp" 2>/dev/null && chmod 644 "$_bv_tmp" 2>/dev/null && mv -f "$_bv_tmp" "${R}/etc/surflare/bundle-version" 2>/dev/null; then
        :
    else
        rm -f "$_bv_tmp" 2>/dev/null || true
        fail_cnt=$((fail_cnt + 1))
    fi
elif [ -f "${BACKUP_DIR}/had_no_bundle_version" ]; then
    rm -f "${R}/etc/surflare/bundle-version" 2>/dev/null || true
fi

if [ "$NO_RESTART_RB" -eq 0 ] && [ -x "${R}/etc/init.d/surflare-watchdog" ]; then
    if ! REMOTE_ROOT="${R}" "${R}/etc/init.d/surflare-watchdog" restart >/dev/null 2>&1 9>&-; then
        echo "ROLLBACK ERROR: watchdog restart exited non-zero" >&2
        fail_cnt=$((fail_cnt + 1))
    fi
    rm -f "${R}/run/surflare_restarting" 2>/dev/null || true
fi

if [ "$fail_cnt" -ne 0 ]; then
    echo "ROLLBACK ERROR: ${fail_cnt} restore failure(s)" >&2
    exit 1
fi

rm -f "${BACKUP_DIR}/COMMITTED" 2>/dev/null || true
date -u +%Y-%m-%dT%H:%M:%SZ > "${BACKUP_DIR}/ROLLED_BACK" 2>/dev/null || : > "${BACKUP_DIR}/ROLLED_BACK"
rm -f "${R}/run/surflare_deploy.pending" 2>/dev/null || true
echo "ROLLBACK OK: restored previous state from ${BACKUP_DIR}"
exit 0
RBEOF
	chmod 755 "$_dst"
}

_write_deadman_script() {
	local _dst="$1"
	cat >"$_dst" <<'DMEOF'
#!/bin/sh
set -u
umask 022

TIMEOUT="${1:?}"
BAK="${2:?}"
R="${3:-}"
REL="${4:?}"
NO_RESTART_DM="${5:-0}"

trap '' HUP INT TERM
sleep "$TIMEOUT"
[ -f "${BAK}/COMMITTED" ] && exit 0
[ -f "${BAK}/ROLLED_BACK" ] && exit 0
[ -f "${R}/run/surflare_deploy.pending" ] || exit 0
_cur=$(cat "${R}/run/surflare_deploy.pending" 2>/dev/null || true)
[ "$_cur" = "$REL" ] || exit 0
_dm_rb_flag='--deadman'
[ "$NO_RESTART_DM" = "1" ] && _dm_rb_flag='--deadman --no-restart'
REMOTE_ROOT="$R" sh "${BAK}/rollback.sh" $_dm_rb_flag >> "${BAK}/deadman.log" 2>&1 || true
DMEOF
	chmod 755 "$_dst"
}

_rb_lock_commit_sh() {
	local _rb_ok_pfx="VERIFY_ROLLBACK_OK"
	[ "${1:-}" = "apply" ] && _rb_ok_pfx="APPLY_ROLLBACK_OK"
	cat <<COMMEOF
if [ -f "\${BAK}/ROLLED_BACK" ]; then
    echo "WARN: deadman already rolled back \${REL}" >&2
    rm -f "\${R}/run/surflare_restarting" 2>/dev/null || true
    rm -rf "\$STAGE" "\$TGZ"
    [ "\${_v_locked:-0}" -eq 1 ] && rm -rf "\$LOCK_DIR" 2>/dev/null || true
    _v_locked=0
    echo "${_rb_ok_pfx}:\${REL}"
    exit 1
fi
: > "\${BAK}/COMMITTED"
rm -f "\${R}/run/surflare_deploy.pending"
rm -rf "\$STAGE" "\$TGZ"
rm -rf "\$LOCK_DIR" 2>/dev/null || true
_v_locked=0
COMMEOF
}

_rb_unlock_and_rollback_sh() {
	local _phase="$1" _indent="${2:-    }" _flag_expr="${3:-}"
	local _done_tag="VERIFY_ROLLBACK_OK" _fail_tag="VERIFY_ROLLBACK_FAILED"
	if [ "$_phase" = "apply" ]; then
		_done_tag="APPLY_ROLLBACK_OK"
		_fail_tag="APPLY_ROLLBACK_FAILED"
	fi
	local _call='REMOTE_ROOT="$R" sh "${BAK}/rollback.sh"'
	[ -n "$_flag_expr" ] && _call="${_call} ${_flag_expr}"
	sed "s/^/${_indent}/" <<RBEOF
rm -f "\${R}/run/surflare_restarting" 2>/dev/null || true
if [ "\${_v_locked:-0}" -eq 1 ]; then
    rm -rf "\$LOCK_DIR" 2>/dev/null || true
    _v_locked=0
fi
if ${_call} && [ -f "\${BAK}/ROLLED_BACK" ]; then
    echo "${_done_tag}:\${REL}"
else
    echo "${_fail_tag}:\${REL}"
fi
rm -rf "\$STAGE" "\$TGZ"
exit 1
RBEOF
}

_run_remote_rollback() {
	local _work _rc=0 _rb_flag=""
	umask 022
	case "$REMOTE_ROOT" in
	*[\'\"[:space:]]*)
		echo "FATAL: invalid REMOTE_ROOT='$REMOTE_ROOT'" >&2
		exit 1
		;;
	esac
	[ "$NO_RESTART" -eq 1 ] && _rb_flag="--no-restart"
	_DEPLOY_WORK="$(mktemp -d)"
	_work="$_DEPLOY_WORK"
	trap 'rm -rf "${_DEPLOY_WORK:-}"' EXIT
	if "$SSH_CMD" -n "$N100" "R='$REMOTE_ROOT'; RB_FLAG='$_rb_flag'
set -u
umask 022
_rb_dir=''
if [ -f \"\${R}/run/surflare_deploy.pending\" ]; then
    _pend=\$(cat \"\${R}/run/surflare_deploy.pending\" 2>/dev/null || true)
    if [ -n \"\$_pend\" ] && [ -x \"\${R}/etc/surflare/rollback-\${_pend}/rollback.sh\" ] && [ ! -f \"\${R}/etc/surflare/rollback-\${_pend}/STAGED_ONLY\" ]; then
        _rb_dir=\"\${R}/etc/surflare/rollback-\${_pend}\"
    fi
fi
if [ -z \"\$_rb_dir\" ] && [ -f \"\${R}/etc/surflare/bundle-version\" ]; then
    _bv=\$(cat \"\${R}/etc/surflare/bundle-version\" 2>/dev/null || true)
    if [ -n \"\$_bv\" ] && [ -x \"\${R}/etc/surflare/rollback-\${_bv}/rollback.sh\" ] && [ ! -f \"\${R}/etc/surflare/rollback-\${_bv}/ROLLED_BACK\" ] && [ ! -f \"\${R}/etc/surflare/rollback-\${_bv}/STAGED_ONLY\" ]; then
        _rb_dir=\"\${R}/etc/surflare/rollback-\${_bv}\"
    fi
fi
if [ -z \"\$_rb_dir\" ]; then
    for _cand in \"\${R}\"/etc/surflare/rollback-*/rollback.sh; do
        [ -x \"\$_cand\" ] || continue
        _cand_dir=\$(dirname \"\$_cand\")
        [ -f \"\${_cand_dir}/ROLLED_BACK\" ] && continue
        [ -f \"\${_cand_dir}/STAGED_ONLY\" ] && continue
        [ -f \"\${_cand_dir}/COMMITTED\" ] || continue
        _rb_dir=\"\$_cand_dir\"
    done
fi
if [ -z \"\$_rb_dir\" ]; then
    echo 'ROLLBACK_NONE_FOUND'
    exit 1
fi
if REMOTE_ROOT=\"\$R\" sh \"\${_rb_dir}/rollback.sh\" \$RB_FLAG && [ -f \"\${_rb_dir}/ROLLED_BACK\" ] && [ ! -f \"\${_rb_dir}/COMMITTED\" ]; then
    echo \"DEPLOY_ROLLBACK_OK:\${_rb_dir}\"
    exit 0
fi
echo \"DEPLOY_ROLLBACK_FAILED:\${_rb_dir}\"
exit 2
" >"${_work}/rb.out"; then
		_rc=0
	else
		_rc=$?
	fi
	cat "${_work}/rb.out"
	if [ "$_rc" -eq 0 ] && grep -q '^DEPLOY_ROLLBACK_OK:' "${_work}/rb.out"; then
		echo "ROLLBACK VERIFIED: previous release restored from $(sed -n 's/^DEPLOY_ROLLBACK_OK://p' "${_work}/rb.out" | head -n1)"
		return 0
	elif grep -q '^ROLLBACK_NONE_FOUND$' "${_work}/rb.out"; then
		echo "FATAL: no active rollback snapshot available on ${N100}" >&2
		return 1
	elif grep -q '^DEPLOY_ROLLBACK_FAILED:' "${_work}/rb.out"; then
		echo "ROLLBACK FAILED: remote restore did not complete cleanly" >&2
		return 2
	else
		echo "UNKNOWN OUTCOME: rollback command lost connection or exited (${_rc}) without confirming state" >&2
		return 3
	fi
}

_parse_and_validate_args() {
	while [ $# -gt 0 ]; do
		case "$1" in
		--no-restart)
			NO_RESTART=1
			shift
			;;
		--force)
			FORCE=1
			shift
			;;
		--all)
			DEPLOY_ALL=1
			shift
			;;
		--rollback)
			ROLLBACK_OPT=1
			shift
			;;
		--mode)
			[ $# -ge 2 ] || {
				echo "FATAL: --mode requires an argument" >&2
				exit 1
			}
			DEPLOY_MODE="$2"
			shift 2
			;;
		--repo)
			[ $# -ge 2 ] || {
				echo "FATAL: --repo requires an argument" >&2
				exit 1
			}
			DEPLOY_REPO="$2"
			shift 2
			;;
		--remote)
			[ $# -ge 2 ] || {
				echo "FATAL: --remote requires an argument" >&2
				exit 1
			}
			N100="$2"
			shift 2
			;;
		--confirm-timeout)
			[ $# -ge 2 ] || {
				echo "FATAL: --confirm-timeout requires an argument" >&2
				exit 1
			}
			DEPLOY_CONFIRM_TIMEOUT="$2"
			shift 2
			;;
		-h | --help)
			usage
			exit 0
			;;
		--*)
			echo "FATAL: unknown option: $1" >&2
			usage
			exit 1
			;;
		*)
			echo "FATAL: bare unbundled file argument rejected ($1); deploy the versioned bundle via --mode / --all" >&2
			exit 1
			;;
		esac
	done

	case "$DEPLOY_MODE" in
	rule | global) ;;
	*)
		echo "FATAL: invalid DEPLOY_MODE='$DEPLOY_MODE' (expected rule or global)" >&2
		exit 1
		;;
	esac

	if [ "$ROLLBACK_OPT" -eq 1 ]; then
		_run_remote_rollback
		exit $?
	fi

	case "$REMOTE_ROOT" in
	*[\'\"[:space:]]*)
		echo "FATAL: invalid REMOTE_ROOT='$REMOTE_ROOT'" >&2
		exit 1
		;;
	esac

	case "$DEPLOY_WAIT" in
	'' | *[!0-9]* | 0)
		echo "FATAL: invalid DEPLOY_WAIT='$DEPLOY_WAIT' (must be positive integer)" >&2
		exit 1
		;;
	esac

	if [ -z "$DEPLOY_CONFIRM_TIMEOUT" ]; then
		DEPLOY_CONFIRM_TIMEOUT=$((DEPLOY_WAIT + 60))
	fi
	case "$DEPLOY_CONFIRM_TIMEOUT" in
	'' | *[!0-9]* | 0)
		echo "FATAL: invalid DEPLOY_CONFIRM_TIMEOUT='$DEPLOY_CONFIRM_TIMEOUT' (must be positive integer)" >&2
		exit 1
		;;
	esac
	if [ "$DEPLOY_CONFIRM_TIMEOUT" -le "$DEPLOY_WAIT" ]; then
		echo "FATAL: DEPLOY_CONFIRM_TIMEOUT ($DEPLOY_CONFIRM_TIMEOUT) must be greater than DEPLOY_WAIT ($DEPLOY_WAIT)" >&2
		exit 1
	fi
}

_collect_and_verify_bundle() {
	local _list="${DEPLOY_REPO}/scripts/installed-files.list"
	if [ ! -f "$_list" ]; then
		echo "FATAL: manifest list not found: $_list" >&2
		exit 1
	fi

	_BUNDLE_SRCS=()
	_BUNDLE_DESTS=()
	_BUNDLE_MODES=()
	local _core_matched=0
	local _raw_src _src _dest _mode
	while IFS=: read -r _raw_src _dest _mode; do
		[ -n "${_raw_src:-}" ] || continue
		case "$_raw_src" in \#*) continue ;; esac
		if [ "$DEPLOY_ALL" -eq 0 ]; then
			_is_core_entry "$_raw_src" || continue
			_core_matched=$((_core_matched + 1))
		fi
		_src="${_raw_src//@MODE@/$DEPLOY_MODE}"
		if [ ! -f "${DEPLOY_REPO}/${_src}" ] || [ ! -s "${DEPLOY_REPO}/${_src}" ]; then
			echo "FATAL: missing or empty bundle file: ${DEPLOY_REPO}/${_src}" >&2
			exit 1
		fi
		_BUNDLE_SRCS+=("$_src")
		_BUNDLE_DESTS+=("$_dest")
		_BUNDLE_MODES+=("$_mode")
	done <"$_list"

	if [ "$DEPLOY_ALL" -eq 0 ] && [ "$_core_matched" -ne "${#CORE_BUNDLE_KEYS[@]}" ]; then
		echo "FATAL: expected ${#CORE_BUNDLE_KEYS[@]} core bundle entries in ${_list}, found ${_core_matched}" >&2
		exit 1
	fi
	if [ "${#_BUNDLE_SRCS[@]}" -eq 0 ]; then
		echo "FATAL: bundle selection is empty" >&2
		exit 1
	fi

	echo "Validating syntax (${#_BUNDLE_SRCS[@]} files, mode=${DEPLOY_MODE})..."
	local _i
	for ((_i = 0; _i < ${#_BUNDLE_SRCS[@]}; _i++)); do
		if ! _check_local_syntax "${DEPLOY_REPO}/${_BUNDLE_SRCS[$_i]}"; then
			echo "FATAL: syntax check failed on ${_BUNDLE_SRCS[$_i]}, aborting deploy" >&2
			exit 1
		fi
	done
	echo "Syntax OK"

	local _local_wd="${DEPLOY_REPO}/surflare_watchdog.sh"
	local _remote_wd="${REMOTE_ROOT}/usr/local/sbin/surflare_watchdog.sh"

	# Step 1.5: live-cfg guard. Runs BEFORE any remote mutation so a refusal leaves
	# the target byte-identical.
	echo "Comparing NODE=/TRANSIT= against live N100..."
	local _local_cfg _remote_raw _remote_cfg
	if ! _remote_raw="$("$SSH_CMD" -n "$N100" "{ grep -m1 '^NODE=' '$_remote_wd'; grep -m1 '^TRANSIT=' '$_remote_wd'; } 2>/dev/null")"; then
		echo "FATAL: cannot reach N100 to compare NODE=/TRANSIT=" >&2
		exit 1
	fi
	_local_cfg="$(_cfg_vals "$_local_wd")"
	_remote_cfg="$(printf '%s\n' "$_remote_raw" | sed 's/[[:space:]]*#.*$//')"
	if ! _live_cfg_guard "$_local_cfg" "$_remote_cfg" "$FORCE"; then
		exit 1
	fi
}

_build_bundle_archive() {
	# Build versioned bundle archive locally.
	_DEPLOY_WORK="$(mktemp -d)"
	local _work="$_DEPLOY_WORK"
	local _pkg="${_work}/pkg"
	mkdir -p "${_pkg}/payload"
	local _manifest="${_pkg}/MANIFEST.tsv"
	: >"$_manifest"

	local _i _src _dest _mode _sha _md5 _rel
	for ((_i = 0; _i < ${#_BUNDLE_SRCS[@]}; _i++)); do
		_src="${_BUNDLE_SRCS[$_i]}"
		_dest="${_BUNDLE_DESTS[$_i]}"
		_mode="${_BUNDLE_MODES[$_i]}"
		_rel="${_dest#/}"
		mkdir -p "${_pkg}/payload/$(dirname "$_rel")"
		cp "${DEPLOY_REPO}/${_src}" "${_pkg}/payload/${_rel}"
		chmod "$_mode" "${_pkg}/payload/${_rel}"
		_sha="$(sha256sum "${DEPLOY_REPO}/${_src}" | cut -d' ' -f1)"
		_md5="$(md5sum "${DEPLOY_REPO}/${_src}" | cut -d' ' -f1)"
		printf '%s\t%s\t%s\t%s\t%s\n' "$_rel" "$_dest" "$_mode" "$_sha" "$_md5" >>"$_manifest"
	done

	local _short_sha="nogit"
	if command -v git >/dev/null 2>&1 && git -C "$DEPLOY_REPO" rev-parse --short HEAD >/dev/null 2>&1; then
		_short_sha="$(git -C "$DEPLOY_REPO" rev-parse --short HEAD)"
	fi
	local _bundle_hash
	_bundle_hash="$(sha256sum "$_manifest" | cut -d' ' -f1 | cut -c1-8)"
	_RELEASE_ID="$(date -u +%Y%m%dT%H%M%SZ)-${_short_sha}-${_bundle_hash}"

	cat >"${_pkg}/VERSION" <<VEOF
RELEASE_ID=${_RELEASE_ID}
DEPLOY_MODE=${DEPLOY_MODE}
DEPLOY_ALL=${DEPLOY_ALL}
FILE_COUNT=${#_BUNDLE_SRCS[@]}
VEOF
	_write_rollback_script "${_pkg}/rollback.sh"
	_write_deadman_script "${_pkg}/deadman.sh"

	_LOCAL_TGZ="${_work}/bundle.tar.gz"
	tar -C "$_pkg" -czf "$_LOCAL_TGZ" .

	_REMOTE_STAGE_TGZ="${REMOTE_ROOT}/tmp/surflare-bundle-${_RELEASE_ID}.tar.gz"
	_REMOTE_STAGE_DIR="${REMOTE_ROOT}/tmp/surflare-stage-${_RELEASE_ID}"
	_REMOTE_BACKUP_DIR="${REMOTE_ROOT}/etc/surflare/rollback-${_RELEASE_ID}"
}

_stage_remote_bundle() {
	local _release_id="$_RELEASE_ID"
	local _remote_stage_tgz="$_REMOTE_STAGE_TGZ"
	local _remote_stage_dir="$_REMOTE_STAGE_DIR"
	local _remote_backup_dir="$_REMOTE_BACKUP_DIR"

	echo "Staging bundle ${_release_id} on ${N100}..."
	"$SSH_CMD" -n "$N100" "mkdir -p '${REMOTE_ROOT}/tmp'" || {
		echo "FATAL: failed to prepare remote tmp directory" >&2
		exit 1
	}

	# Feed scp /dev/null so its underlying ssh cannot drain caller's stdin.
	if ! "$SCP_CMD" "$_LOCAL_TGZ" "${N100}:${_remote_stage_tgz}" </dev/null; then
		echo "FATAL: scp failed" >&2
		exit 1
	fi

	# Stage, verify checksums, and snapshot existing live files BEFORE any mutation.
	local _live_unpinned_chk=""
	if [ "$NO_RESTART" -eq 1 ]; then
		_live_unpinned_chk=$(_remote_live_unpinned_check_sh)
	fi
	local _stage_rc=0
	"$SSH_CMD" -n "$N100" "R='$REMOTE_ROOT'; STAGE='$_remote_stage_dir'; TGZ='$_remote_stage_tgz'; BAK='$_remote_backup_dir'; REL='$_release_id'; NO_RESTART='$NO_RESTART'
set -eu
umask 022
${_live_unpinned_chk}
mkdir -p \"\${R}/etc/surflare\" \"\${R}/run\"
chmod 755 \"\${R}/etc/surflare\" \"\${R}/run\"
if [ -f \"\${R}/run/surflare_deploy.pending\" ]; then
    _pend=\$(cat \"\${R}/run/surflare_deploy.pending\" 2>/dev/null || true)
    if [ -n \"\$_pend\" ] && [ -f \"\${R}/etc/surflare/rollback-\${_pend}/STAGED_ONLY\" ]; then
        rm -rf \"\${R}/etc/surflare/rollback-\${_pend}\" \"\${R}/run/surflare_deploy.pending\" 2>/dev/null || true
    elif [ -n \"\$_pend\" ] && [ -x \"\${R}/etc/surflare/rollback-\${_pend}/rollback.sh\" ]; then
        _pend_flags='--deadman'
        [ \"\$NO_RESTART\" -eq 1 ] && _pend_flags='--deadman --no-restart'
        REMOTE_ROOT=\"\$R\" sh \"\${R}/etc/surflare/rollback-\${_pend}/rollback.sh\" \$_pend_flags || {
            echo \"FATAL: failed recovering previous pending deploy \$_pend\" >&2
            rm -rf \"\$STAGE\" \"\$TGZ\"
            exit 2
        }
        rm -f \"\${R}/run/surflare_deploy.pending\" 2>/dev/null || true
    fi
fi
mkdir -p \"\$STAGE\" \"\$BAK/prev\"
chmod 755 \"\$STAGE\" \"\$BAK\" \"\$BAK/prev\"
for _so in \"\${R}\"/etc/surflare/rollback-*/STAGED_ONLY; do
    [ -f \"\$_so\" ] || continue
    _so_d=\$(dirname \"\$_so\")
    [ \"\$_so_d\" = \"\$BAK\" ] && continue
    rm -rf \"\$_so_d\" 2>/dev/null || true
done
tar -xzf \"\$TGZ\" -C \"\$STAGE\"
while IFS='	' read -r rel dest mode sha md5; do
    [ -n \"\$rel\" ] || continue
    f=\"\${STAGE}/payload/\${rel}\"
    [ -f \"\$f\" ] || { echo \"FATAL: missing staged file \$rel\" >&2; exit 2; }
    got=\$(sha256sum \"\$f\" | cut -d' ' -f1)
    [ \"\$got\" = \"\$sha\" ] || { echo \"FATAL: checksum mismatch for \$rel\" >&2; rm -rf \"\$STAGE\" \"\$TGZ\"; exit 2; }
done < \"\${STAGE}/MANIFEST.tsv\"
cp \"\${STAGE}/rollback.sh\" \"\${BAK}/rollback.sh\"
cp \"\${STAGE}/deadman.sh\" \"\${BAK}/deadman.sh\"
chmod 755 \"\${BAK}/rollback.sh\" \"\${BAK}/deadman.sh\"
cp \"\${STAGE}/VERSION\" \"\${BAK}/VERSION\"
cp \"\${STAGE}/MANIFEST.tsv\" \"\${BAK}/MANIFEST.tsv\"
chmod 644 \"\${BAK}/VERSION\" \"\${BAK}/MANIFEST.tsv\"
: > \"\${BAK}/BACKUP_MANIFEST.tsv\"
chmod 644 \"\${BAK}/BACKUP_MANIFEST.tsv\"
if [ -L \"\${R}/etc/surflare/current\" ]; then
    readlink \"\${R}/etc/surflare/current\" > \"\${BAK}/prev_current_target\"
    chmod 644 \"\${BAK}/prev_current_target\"
    if [ -d \"\${R}/etc/surflare/current/.\" ]; then
        cp -rp \"\${R}/etc/surflare/current/.\" \"\${BAK}/prev/\" 2>/dev/null || true
    fi
else
    : > \"\${BAK}/had_no_current_link\"
    chmod 644 \"\${BAK}/had_no_current_link\"
fi
while IFS='	' read -r rel dest mode sha md5; do
    [ -n \"\$rel\" ] || continue
    live=\"\${R}\${dest}\"
    if [ -L \"\$live\" ]; then
        _ltarg=\$(readlink \"\$live\" 2>/dev/null || true)
        if [ -f \"\$live\" ]; then
            mkdir -p \"\${BAK}/prev/\$(dirname \"\$rel\")\"
            rm -f \"\${BAK}/prev/\${rel}\"
            cp -L \"\$live\" \"\${BAK}/prev/\${rel}\"
            chmod \"\$mode\" \"\${BAK}/prev/\${rel}\"
            printf '1\t%s\t%s\t1\t%s\n' \"\$mode\" \"\$dest\" \"\$_ltarg\" >> \"\${BAK}/BACKUP_MANIFEST.tsv\"
        else
            printf '0\t%s\t%s\t1\t%s\n' \"\$mode\" \"\$dest\" \"\$_ltarg\" >> \"\${BAK}/BACKUP_MANIFEST.tsv\"
        fi
    elif [ -f \"\$live\" ]; then
        mkdir -p \"\${BAK}/prev/\$(dirname \"\$rel\")\"
        rm -f \"\${BAK}/prev/\${rel}\"
        cp \"\$live\" \"\${BAK}/prev/\${rel}\"
        chmod \"\$mode\" \"\${BAK}/prev/\${rel}\"
        printf '1\t%s\t%s\t0\t\n' \"\$mode\" \"\$dest\" >> \"\${BAK}/BACKUP_MANIFEST.tsv\"
    else
        printf '0\t%s\t%s\t0\t\n' \"\$mode\" \"\$dest\" >> \"\${BAK}/BACKUP_MANIFEST.tsv\"
    fi
done < \"\${STAGE}/MANIFEST.tsv\"
if [ -f \"\${R}/etc/surflare/bundle-version\" ]; then
    cp \"\${R}/etc/surflare/bundle-version\" \"\${BAK}/prev_bundle_version\"
    chmod 644 \"\${BAK}/prev_bundle_version\"
else
    : > \"\${BAK}/had_no_bundle_version\"
    chmod 644 \"\${BAK}/had_no_bundle_version\"
fi
: > \"\${BAK}/STAGED_ONLY\"
chmod 644 \"\${BAK}/STAGED_ONLY\"
echo \"STAGED_OK:\$REL\"
" || _stage_rc=$?
	if [ "$_stage_rc" -ne 0 ]; then
		if [ "$_stage_rc" -eq 4 ]; then
			exit 1
		fi
		echo "FATAL: remote staging or checksum verification failed (no live files altered)" >&2
		exit 1
	fi

	echo "Staged ${_release_id}. Watchdog diff preview (first 50 lines):"
	"$SSH_CMD" -n "$N100" "diff -u '${_remote_backup_dir}/prev/usr/local/sbin/surflare_watchdog.sh' '${_remote_stage_dir}/payload/usr/local/sbin/surflare_watchdog.sh' 2>/dev/null | head -50" || true
}

_cleanup_staged_abort() {
	local _sig_rc="$1"
	"$SSH_CMD" -n "$N100" "rm -rf '${_REMOTE_STAGE_DIR}' '${_REMOTE_STAGE_TGZ}' '${_REMOTE_BACKUP_DIR}'" </dev/null >/dev/null 2>&1 || true
	rm -rf "${_DEPLOY_WORK:-}" >/dev/null 2>&1 || true
	exit "$_sig_rc"
}

_confirm_install_or_abort() {
	local _confirm=""
	if [ "$NO_RESTART" -eq 0 ]; then
		trap '_cleanup_staged_abort 129' HUP
		trap '_cleanup_staged_abort 130' INT
		trap '_cleanup_staged_abort 143' TERM
		read -r -p "Install bundle ${_RELEASE_ID} and restart watchdog on N100? [y/N] " _confirm || _confirm=""
		trap - HUP INT TERM
		if [ "${_confirm,,}" != "y" ]; then
			echo "Aborted by user."
			"$SSH_CMD" -n "$N100" "rm -rf '${_REMOTE_STAGE_DIR}' '${_REMOTE_STAGE_TGZ}' '${_REMOTE_BACKUP_DIR}'" </dev/null >/dev/null 2>&1 || true
			exit 0
		fi
	fi
}

_apply_remote_bundle() {
	local _work="$_DEPLOY_WORK"
	local _release_id="$_RELEASE_ID"
	local _remote_stage_dir="$_REMOTE_STAGE_DIR"
	local _remote_stage_tgz="$_REMOTE_STAGE_TGZ"
	local _remote_backup_dir="$_REMOTE_BACKUP_DIR"

	# Arm detached deadman timer, build immutable versioned release directory,
	# point symlinks through /etc/surflare/current, atomically flip current,
	# verify post-swap manifest, and restart watchdog (unless --no-restart).
	# Rollback scripts and commit steps serialize on ${BAK}/.rb.lock.
	local _rb_enter _rb_enter_ind _rb_commit_apply _stop_wd_sh _rb_fail_swap _rb_fail_restart
	_rb_enter=$(_rb_lock_acquire_sh apply)
	_rb_enter_ind=$(printf '%s\n' "$_rb_enter" | sed 's/^/    /')
	_rb_commit_apply=$(_rb_lock_commit_sh apply)
	_stop_wd_sh=$(_stop_and_drain_watchdog_sh "        ")
	_rb_fail_swap=$(_rb_unlock_and_rollback_sh apply "    " '$_rb_flag')
	_rb_fail_restart=$(_rb_unlock_and_rollback_sh apply "        ")
	echo "Installing bundle ${_release_id} (deadman=${DEPLOY_CONFIRM_TIMEOUT}s)..."
	local _apply_rc=0
	local _install_cmd
	_install_cmd="R='$REMOTE_ROOT'; STAGE='$_remote_stage_dir'; TGZ='$_remote_stage_tgz'; BAK='$_remote_backup_dir'; REL='$_release_id'; TIMEOUT='$DEPLOY_CONFIRM_TIMEOUT'; NO_RESTART='$NO_RESTART'
set -u
umask 022
_v_locked=0
LOCK_DIR=\"\${BAK}/.rb.lock\"
mkdir -p \"\${R}/run\" \"\${R}/tmp\" \"\${R}/etc/surflare\" \"\${R}/etc/surflare/releases\"
chmod 755 \"\${R}/run\" \"\${R}/etc/surflare\" \"\${R}/etc/surflare/releases\"
rm -f \"\${BAK}/STAGED_ONLY\" \"\${BAK}/COMMITTED\" \"\${BAK}/ROLLED_BACK\"
printf '%s\n' \"\$REL\" > \"\${R}/run/surflare_deploy.pending\"
chmod 644 \"\${R}/run/surflare_deploy.pending\" 2>/dev/null || true

if command -v setsid >/dev/null 2>&1; then
    setsid sh \"\${BAK}/deadman.sh\" \"\$TIMEOUT\" \"\$BAK\" \"\$R\" \"\$REL\" \"\$NO_RESTART\" 9>&- </dev/null >\"\${BAK}/deadman.log\" 2>&1 &
else
    sh \"\${BAK}/deadman.sh\" \"\$TIMEOUT\" \"\$BAK\" \"\$R\" \"\$REL\" \"\$NO_RESTART\" 9>&- </dev/null >\"\${BAK}/deadman.log\" 2>&1 &
fi

_link_manifest_target() {
    _lmt_rel=\"\$1\"
    _lmt_dest=\"\$2\"
    _lmt_dst=\"\${R}\${_lmt_dest}\"
    mkdir -p \"\$(dirname \"\$_lmt_dst\")\" || return 1
    chmod 755 \"\$(dirname \"\$_lmt_dst\")\" 2>/dev/null || true
    _lmt_d=\$(dirname \"\$_lmt_dest\")
    _lmt_up=\"\"
    while [ \"\$_lmt_d\" != \"/\" ] && [ -n \"\$_lmt_d\" ]; do
        _lmt_up=\"../\${_lmt_up}\"
        _lmt_d=\$(dirname \"\$_lmt_d\")
    done
    _lmt_val=\"\${_lmt_up}etc/surflare/current/\${_lmt_rel}\"
    _lmt_tmp=\"\${_lmt_dst}.new.\$\$\"
    rm -f \"\$_lmt_tmp\" 2>/dev/null || true
    if ln -s \"\$_lmt_val\" \"\$_lmt_tmp\" && mv -f \"\$_lmt_tmp\" \"\$_lmt_dst\"; then
        return 0
    fi
    rm -f \"\$_lmt_tmp\" 2>/dev/null || true
    return 1
}

_flip_current_apply() {
    _fca_tgt=\"\$1\"
    rm -f \"\${R}/etc/surflare/current.new.\$\$\" 2>/dev/null || true
    if ln -s \"\$_fca_tgt\" \"\${R}/etc/surflare/current.new.\$\$\" 2>/dev/null &&
        mv -T -f \"\${R}/etc/surflare/current.new.\$\$\" \"\${R}/etc/surflare/current\" 2>/dev/null; then
        return 0
    fi
    rm -f \"\${R}/etc/surflare/current.new.\$\$\" 2>/dev/null || true
    ln -sfn \"\$_fca_tgt\" \"\${R}/etc/surflare/current\" 2>/dev/null
}

swap_all() {
    REL_DIR=\"\${R}/etc/surflare/releases/\${REL}\"
    mkdir -p \"\$REL_DIR\" || return 1
    chmod 755 \"\$REL_DIR\" || return 1
    if [ -L \"\${R}/etc/surflare/current\" ] && [ -d \"\${R}/etc/surflare/current/.\" ]; then
        cp -rp \"\${R}/etc/surflare/current/.\" \"\${REL_DIR}/\" 2>/dev/null || true
    fi
    while IFS='	' read -r rel dest mode sha md5; do
        [ -n \"\$rel\" ] || continue
        src=\"\${STAGE}/payload/\${rel}\"
        rdst=\"\${REL_DIR}/\${rel}\"
        mkdir -p \"\$(dirname \"\$rdst\")\" || return 1
        chmod 755 \"\$(dirname \"\$rdst\")\" 2>/dev/null || true
        rm -f \"\$rdst\" 2>/dev/null || true
        cp \"\$src\" \"\$rdst\" && chmod \"\$mode\" \"\$rdst\" || return 1
        got=\$(sha256sum \"\$rdst\" | cut -d' ' -f1)
        [ \"\$got\" = \"\$sha\" ] || return 1
    done < \"\${STAGE}/MANIFEST.tsv\"
    rm -f \"\${REL_DIR}/.bundle-release\" 2>/dev/null || true
    printf '%s\n' \"\$REL\" > \"\${REL_DIR}/.bundle-release\" && chmod 644 \"\${REL_DIR}/.bundle-release\" || return 1

${_rb_enter_ind}

    if [ ! -L \"\${R}/etc/surflare/current\" ]; then
        _flip_current_apply \"rollback-\${REL}/prev\" || return 1
    fi

    : > \"\${STAGE}/prelinked\"
    while IFS='	' read -r rel dest mode sha md5; do
        [ -n \"\$rel\" ] || continue
        [ -e \"\${R}/etc/surflare/current/\${rel}\" ] || continue
        _link_manifest_target \"\$rel\" \"\$dest\" || return 1
        printf '%s\n' \"\$rel\" >> \"\${STAGE}/prelinked\"
    done < \"\${STAGE}/MANIFEST.tsv\"

    if [ \"\$NO_RESTART\" -eq 0 ] && [ -x \"\${R}/etc/init.d/surflare-watchdog\" ]; then
${_stop_wd_sh}
    fi

    _flip_current_apply \"releases/\${REL}\" || return 1

    while IFS='	' read -r rel dest mode sha md5; do
        [ -n \"\$rel\" ] || continue
        grep -qxF \"\$rel\" \"\${STAGE}/prelinked\" 2>/dev/null && continue
        _link_manifest_target \"\$rel\" \"\$dest\" || return 1
    done < \"\${STAGE}/MANIFEST.tsv\"

    while IFS='	' read -r rel dest mode sha md5; do
        [ -n \"\$rel\" ] || continue
        dst=\"\${R}\${dest}\"
        [ -f \"\$dst\" ] || return 1
        got=\$(sha256sum \"\$dst\" | cut -d' ' -f1)
        [ \"\$got\" = \"\$sha\" ] || return 1
        _chk_m=\$(stat -L -c '%a' \"\$dst\" 2>/dev/null || true)
        if [ -n \"\$_chk_m\" ] && [ \"\$_chk_m\" != \"\${mode#0}\" ]; then
            return 1
        fi
    done < \"\${STAGE}/MANIFEST.tsv\"

    _bv_tmp=\"\${R}/etc/surflare/bundle-version.new.\$\$\"
    printf '%s\n' \"\$REL\" > \"\$_bv_tmp\" && chmod 644 \"\$_bv_tmp\" && mv -f \"\$_bv_tmp\" \"\${R}/etc/surflare/bundle-version\" || {
        rm -f \"\$_bv_tmp\" 2>/dev/null || true
        return 1
    }
    return 0
}

if ! swap_all; then
    echo \"FATAL: bundle swap failed, rolling back immediately\" >&2
    _rb_flag=''
    [ \"\$NO_RESTART\" -eq 1 ] && _rb_flag='--no-restart'
${_rb_fail_swap}
fi

if [ \"\$NO_RESTART\" -eq 1 ]; then
${_rb_commit_apply}
    echo \"APPLY_NO_RESTART_OK:\$REL\"
    exit 0
fi

echo \"Restarting watchdog...\"
if [ -x \"\${R}/etc/init.d/surflare-watchdog\" ]; then
    REMOTE_ROOT=\"\$R\" \"\${R}/etc/init.d/surflare-watchdog\" restart 9>&- || {
        echo \"FATAL: watchdog restart failed, rolling back\" >&2
${_rb_fail_restart}
    }
    rm -f \"\${R}/run/surflare_restarting\" 2>/dev/null || true
fi
if [ \"\${_v_locked:-0}\" -eq 1 ]; then
    rm -rf \"\$LOCK_DIR\" 2>/dev/null || true
    _v_locked=0
fi
echo \"APPLY_OK:\$REL\"
	"
	# dropbear ends the session with "String too long" and runs nothing at all when
	# the command line is over its length limit, which this install script had grown
	# past. The script now travels as a file and the session only carries its path,
	# so a long install cannot be silently refused.
	#
	# apply.out is emptied first and a failed copy is reported as its own outcome:
	# otherwise the script reads a file that was never written (and, under `set -e`,
	# dies at `cat` before it can say so), or a copy that failed leaves an old script
	# on the box and the next run executes the previous version while reporting success.
	# A bare truncation would abort the whole script under `set -e` if the work
	# directory became unwritable (ENOSPC, read-only remount), which is the silent
	# death the comment above is about; classify it instead.
	# `:` is a special builtin: a redirection failure on it makes a POSIX shell exit
	# outright, so `if !` cannot classify it under dash. printf is a regular builtin and
	# truncates the same way, and the stderr suppressor comes first so a failed open
	# prints nothing.
	if ! printf '' 2>/dev/null >"${_work}/apply.out"; then
		echo "APPLY_PUSH_FAILED:${_release_id}" >&2
		echo "the install script could not be prepared: ${_work}/apply.out is not writable" >&2
		echo "NOTHING RAN: nothing was sent to ${N100}, so the box is untouched (bundle=${_release_id}, backup=${_remote_backup_dir})" >&2
		exit 4
	fi
	rm -f "${_work}/remote-install.sh"
	if ! printf '%s\n' "$_install_cmd" >"${_work}/remote-install.sh"; then
		echo "APPLY_PUSH_FAILED:${_release_id}" >"${_work}/apply.out"
		echo "the install script could not be written locally" >>"${_work}/apply.out"
		_apply_rc=4
	elif ! "$SCP_CMD" "${_work}/remote-install.sh" "${N100}:${_remote_stage_dir}/remote-install.sh" </dev/null 2>>"${_work}/apply.out"; then
		# Append: the scp below writes its stderr here, and truncating would throw away
		# the only copy of why the copy failed (auth, routing, no sftp-server).
		echo "APPLY_PUSH_FAILED:${_release_id}" >>"${_work}/apply.out"
		echo "the install script could not be copied to ${N100}" >>"${_work}/apply.out"
		_apply_rc=4
	elif "$SSH_CMD" -n "$N100" "sh '${_remote_stage_dir}/remote-install.sh'" >"${_work}/apply.out"; then
		_apply_rc=0
	else
		_apply_rc=$?
	fi
	# `set -e` would end the script here if the file were missing, before the
	# classification below could report what happened.
	cat "${_work}/apply.out" 2>/dev/null || true

	if [ "$_apply_rc" -eq 4 ] && grep -q "^APPLY_PUSH_FAILED:${_release_id}$" "${_work}/apply.out"; then
		echo "NOTHING RAN: the install script never reached ${N100}, so the box is untouched (bundle=${_release_id}, backup=${_remote_backup_dir})" >&2
		exit 4
	fi
	if [ "$_apply_rc" -ne 0 ]; then
		if grep -q "^APPLY_ROLLBACK_OK:${_release_id}$" "${_work}/apply.out"; then
			echo "ROLLBACK VERIFIED: remote install step failed; previous release restored from ${_remote_backup_dir}" >&2
			exit 1
		elif grep -q "^APPLY_ROLLBACK_FAILED:${_release_id}$" "${_work}/apply.out"; then
			echo "ROLLBACK FAILED: remote install step failed AND rollback failed (backup=${_remote_backup_dir})" >&2
			exit 2
		else
			echo "UNKNOWN OUTCOME: remote install step lost connection or exited (${_apply_rc}) without confirming state (bundle=${_release_id}, backup=${_remote_backup_dir}; deadman=${DEPLOY_CONFIRM_TIMEOUT}s)" >&2
			exit 3
		fi
	fi

	if [ "$NO_RESTART" -eq 1 ]; then
		if ! grep -q "^APPLY_NO_RESTART_OK:${_release_id}$" "${_work}/apply.out"; then
			echo "UNKNOWN OUTCOME: --no-restart install exited cleanly without confirmation marker (bundle=${_release_id}, backup=${_remote_backup_dir})" >&2
			exit 3
		fi
		echo "Deploy complete (--no-restart). Bundle ${_release_id} verified on ${N100}, backup in ${_remote_backup_dir}."
		echo "To restart manually:  ssh $N100 /etc/init.d/surflare-watchdog restart"
		exit 0
	fi
	if ! grep -q "^APPLY_OK:${_release_id}$" "${_work}/apply.out"; then
		echo "UNKNOWN OUTCOME: remote install exited cleanly without APPLY_OK marker (bundle=${_release_id}, backup=${_remote_backup_dir})" >&2
		exit 3
	fi
}

_verify_remote_bundle() {
	local _work="$_DEPLOY_WORK"
	local _release_id="$_RELEASE_ID"
	local _remote_stage_dir="$_REMOTE_STAGE_DIR"
	local _remote_stage_tgz="$_REMOTE_STAGE_TGZ"
	local _remote_backup_dir="$_REMOTE_BACKUP_DIR"

	echo "Waiting ${DEPLOY_WAIT}s for crash and health check..."
	sleep "$DEPLOY_WAIT"

	# Fresh SSH connection verifies PID, installed bundle manifest, and zoro-exit integrity,
	# then disarms deadman (COMMITTED) or triggers rollback.sh on any failure.
	local _rb_enter_verify _rb_commit_verify _rb_fail_verify
	_rb_enter_verify=$(_rb_lock_acquire_sh verify)
	_rb_commit_verify=$(_rb_lock_commit_sh verify)
	_rb_fail_verify=$(_rb_unlock_and_rollback_sh verify "    ")
	local _verify_rc=0
	if "$SSH_CMD" -n "$N100" "R='$REMOTE_ROOT'; STAGE='$_remote_stage_dir'; TGZ='$_remote_stage_tgz'; BAK='$_remote_backup_dir'; REL='$_release_id'
set -u
umask 022
${_rb_enter_verify}
fail_msg=''
_wd_pid=\$(cat \"\${R}/run/surflare_watchdog.pid\" 2>/dev/null || true)
case \"\$_wd_pid\" in
    ''|*[!0-9]*|0|1) fail_msg='watchdog pid missing or invalid' ;;
    *)
        if ! _rb_pid_alive \"\$_wd_pid\"; then
            fail_msg='watchdog process not alive'
        fi
        ;;
esac
if [ -z \"\$fail_msg\" ]; then
    if [ ! -f \"\${BAK}/MANIFEST.tsv\" ]; then
        fail_msg='missing backup manifest'
    elif [ ! -s \"\${R}/etc/surflare/releases/\${REL}/.bundle-release\" ]; then
        fail_msg='missing installed .bundle-release marker'
    else
        while IFS='	' read -r rel dest mode sha md5; do
            [ -n \"\$rel\" ] || continue
            dst=\"\${R}\${dest}\"
            if [ ! -f \"\$dst\" ]; then
                fail_msg=\"missing installed file \${dest}\"
                break
            fi
            got=\$(sha256sum \"\$dst\" | cut -d' ' -f1)
            if [ \"\$got\" != \"\$sha\" ]; then
                fail_msg=\"checksum drift on \${dest}\"
                break
            fi
            got_mode=\$(stat -L -c '%a' \"\$dst\" 2>/dev/null || true)
            if [ -n \"\$got_mode\" ] && [ \"\$got_mode\" != \"\${mode#0}\" ]; then
                fail_msg=\"mode drift on \${dest} (got \${got_mode}, expected \${mode#0})\"
                break
            fi
        done < \"\${BAK}/MANIFEST.tsv\"
    fi
fi
if [ -z \"\$fail_msg\" ] && [ -f \"\${R}/usr/bin/zoro-exit\" ]; then
    if [ ! -x \"\${R}/usr/bin/zoro-exit\" ] || ! sh -n \"\${R}/usr/bin/zoro-exit\" >/dev/null 2>&1; then
        fail_msg='zoro-exit missing executable or failed sh -n'
    fi
fi
if [ -n \"\$fail_msg\" ]; then
    echo \"WARN: post-deploy verification failed (\$fail_msg)\" >&2
${_rb_fail_verify}
fi
${_rb_commit_verify}
echo \"VERIFIED_COMMITTED:\$REL\"
" >"${_work}/verify.out"; then
		_verify_rc=0
	else
		_verify_rc=$?
	fi
	cat "${_work}/verify.out"

	if [ "$_verify_rc" -ne 0 ] || ! grep -q "^VERIFIED_COMMITTED:${_release_id}$" "${_work}/verify.out"; then
		if grep -q "^VERIFY_ROLLBACK_OK:${_release_id}$" "${_work}/verify.out"; then
			echo "ROLLBACK VERIFIED: post-deploy check failed; previous release restored from ${_remote_backup_dir}" >&2
			exit 1
		elif grep -q "^VERIFY_ROLLBACK_FAILED:${_release_id}$" "${_work}/verify.out"; then
			echo "ROLLBACK FAILED: post-deploy check failed AND rollback failed from ${_remote_backup_dir}" >&2
			exit 2
		else
			echo "UNKNOWN OUTCOME: post-deploy verification lost connection or exited (${_verify_rc}) without confirming state (bundle=${_release_id}, backup=${_remote_backup_dir}; deadman=${DEPLOY_CONFIRM_TIMEOUT}s)" >&2
			exit 3
		fi
	fi

	echo "Deploy OK -- bundle ${_release_id} committed and watchdog running (PID file verified)"
}

_check_box_tool() { # $1 = tool, $2 = what a mismatch means
	# `out` needs its own assignment: `local out rc=0` leaves `out` unset, and under
	# `set -u` the `[ -z "$out" ]` below then aborts a deploy that succeeded.
	local out="" rc=0
	"$(dirname "$0")/$1" --remote "$N100" --mode "$DEPLOY_MODE" >/dev/null 2>&1 || rc=$?
	case $rc in
	0) ;;
	2) out="could not check: $2" ;;
	126 | 127) out="$1 is missing or not executable; nothing was checked" ;;
	*) out="$2; run $(dirname "$0")/$1 --remote $N100" ;;
	esac
	[ -z "$out" ] || echo "WARN: $out"
}

_run_post_deploy_audits() {
	if [ -z "$REMOTE_ROOT" ]; then
		_check_box_tool surflare_drift_check.sh "other installed files differ from this tree"
		_check_box_tool surflare_upgrade_audit.sh "some installed files would not survive a firmware upgrade"
	fi
}

main() {
	umask 022
	trap 'rm -rf "${_DEPLOY_WORK:-}"' EXIT
	_parse_and_validate_args "$@"
	_collect_and_verify_bundle
	_build_bundle_archive
	_stage_remote_bundle
	_confirm_install_or_abort
	_apply_remote_bundle
	_verify_remote_bundle
	_run_post_deploy_audits
	rm -rf "$_DEPLOY_WORK"
	_DEPLOY_WORK=""
}

# Sourceable for tests: main runs only when executed, not when sourced.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
	main "$@"
fi
