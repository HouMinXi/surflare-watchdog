#!/bin/bash
# Delivery success, rather than an attempted page, starts the suppression window.
# Host test: requires Python's pidfd_open/pidfd_send_signal and kernel support.
set -u
cd "$(dirname "$0")/.." || exit 1
WD=${WD:-surflare_watchdog.sh}
if ! command -v python3 >/dev/null 2>&1; then
	echo 'SKIP: Python 3 is required for the delivery process checks'
	exit 2
fi
python3 - "$WD" <<'PY'
import hashlib
import os
from pathlib import Path
import re
import select
import signal
import subprocess
import sys
import tempfile
import time

source_path = Path(sys.argv[1]).resolve()
source = source_path.read_bytes()
pattern = rb'^_zoro_uplink_alert\(\) \{\n.*?^\}\n'
functions = re.findall(pattern, source, re.M | re.S)
assert len(functions) == 1, 'expected one complete uplink function'
passed = failed = 0
children = []


def check(condition, name):
    global passed, failed
    if condition:
        passed += 1
        print('PASS: ' + name, flush=True)
    else:
        failed += 1
        print('FAIL: ' + name, flush=True)


with tempfile.TemporaryDirectory(prefix='zoro-delivery-') as directory:
    root = Path(directory)
    helper = root / 'helper.sh'
    helper.write_bytes(functions[0])
    driver = root / 'drive.sh'
    driver.write_text('''#!/bin/bash
set -u
. "$1"
CASE_DIR=$2
RESULT=$3
RUN=$4
MODE=$5
ZORO_STATE_FILE="$CASE_DIR/requested"
ZORO_ALERT_STAMP_DIR="$CASE_DIR/stamps"
ZORO_UPLINK_INTERVAL=0
ZORO_UPLINK_SUPPRESS=3600
nft() { printf '%s\\n' 'iifname "br-lan" meta nfproto ipv4 meta l4proto tcp tproxy ip to :7895 meta mark set 0x00000002 ct mark set 0x00000200 accept comment "zoro-exit"'; }
curl() { printf 000; }
switch_cmd() { printf '%s\\n' "$*" >> "$CASE_DIR/off-calls"; }
log() { printf '%s\\n' "$*" >> "$CASE_DIR/$RUN.log"; }
case "$MODE" in
missing-flock)
    command() {
        if [ "$#" -eq 2 ] && [ "$1" = -v ] && [ "$2" = flock ]; then
            return 1
        fi
        builtin command "$@"
    }
    ;;
open-failure)
    mkdir() {
        /bin/mkdir "$@" || return $?
        /bin/rmdir "$ZORO_ALERT_STAMP_DIR"
    }
    ;;
lock-error)
    flock() {
        [ -d "/proc/$BASHPID/fd/7" ] || return 74
        printf '%s\\n' "$*" >> "$CASE_DIR/flock-calls"
        return 73
    }
    ;;
esac
_deliver_alert() {
    printf '%s\\n' "$RUN" >> "$CASE_DIR/attempts"
    if [ "$MODE" = stamp-failure ]; then
        date() { printf 'incomplete'; return 1; }
        touch() { return 1; }
    fi
    if [ "$MODE" = descendant ]; then
        /bin/bash -c '
            printf "%s\\n" "$BASHPID" > "$1/$2.descendant"
            : > "$1/$2.ready"
            for ((attempt = 0; attempt < 500; attempt++)); do
                [ ! -e "$1/release" ] || exit 0
                /bin/sleep 0.02
            done
            exit 124
        ' _ "$CASE_DIR" "$RUN"
        return "$RESULT"
    fi
    if [ "$MODE" = block ]; then
        : > "$CASE_DIR/$RUN.ready"
        for ((attempt = 0; attempt < 500; attempt++)); do
            [ ! -e "$CASE_DIR/release" ] || return "$RESULT"
            /bin/sleep 0.02
        done
        return 124
    fi
    return "$RESULT"
}
_zoro_uplink_alert
helper_rc=$?
worker=${!:-}
printf '%s\\n' "$worker" > "$CASE_DIR/$RUN.worker"
printf '%s\\n' "$helper_rc" > "$CASE_DIR/$RUN.helper"
: > "$CASE_DIR/$RUN.returned"
worker_rc=none
if [ -n "$worker" ]; then
    if wait "$worker"; then worker_rc=0; else worker_rc=$?; fi
fi
printf '%s\\n' "$worker_rc" > "$CASE_DIR/$RUN.exit"
''')
    syntax = subprocess.run(['/bin/bash', '-n', str(driver)], capture_output=True)
    assert syntax.returncode == 0 and not syntax.stderr, syntax.stderr
    syntax = subprocess.run(['/bin/bash', '-n', str(helper)], capture_output=True)
    assert syntax.returncode == 0 and not syntax.stderr, syntax.stderr
    env = {'PATH': '/usr/local/bin:/usr/bin:/bin', 'HOME': str(root),
           'TMPDIR': str(root), 'LC_ALL': 'C'}

    def case(name):
        path = root / name
        path.mkdir()
        (path / 'requested').write_text('on\n')
        return path

    def launch(path, status, run, mode='now'):
        stdout = (path / (run + '.stdout')).open('wb')
        stderr = (path / (run + '.stderr')).open('wb')
        try:
            proc = subprocess.Popen(
                ['/bin/bash', str(driver), str(helper), str(path), str(status), run, mode],
                env=env, stdin=subprocess.DEVNULL, stdout=stdout, stderr=stderr,
                start_new_session=True)
        finally:
            stdout.close()
            stderr.close()
        children.append(proc)
        return proc

    def finish(proc, path, run, killed=False, collect_stderr=False):
        try:
            rc = proc.wait(timeout=15)
        except subprocess.TimeoutExpired as exc:
            raise AssertionError('delivery child exceeded its deadline: ' + run) from exc
        assert rc == 0, (run, rc, (path / (run + '.stderr')).read_text())
        assert (path / (run + '.helper')).read_text().strip() == '0'
        err = (path / (run + '.stderr')).read_text()
        if not collect_stderr:
            assert not err or killed and 'Killed' in err, (run, err)
        assert not (path / 'off-calls').exists(), 'delivery switched the manual rule'
        return err

    def run(path, status, name):
        proc = launch(path, status, name)
        finish(proc, path, name)

    def await_file(proc, path):
        limit = time.monotonic() + 8
        while not path.exists():
            assert proc.poll() is None, ('child exited before handshake', path)
            assert time.monotonic() < limit, ('missing handshake', path)
            time.sleep(0.01)

    def attempts(path):
        item = path / 'attempts'
        return item.read_text().splitlines() if item.exists() else []

    try:
        path = case('failed-then-recovered')
        run(path, 1, 'failed')
        stamp = path / 'stamps/zoro_uplink_down.stamp'
        check(attempts(path) == ['failed'] and not stamp.exists(),
              'failed delivery leaves no successful-page stamp')
        run(path, 0, 'recovered')
        check(attempts(path) == ['failed', 'recovered'] and stamp.is_file(),
              'fresh process retries after failed delivery')
        before = stamp.stat().st_mtime_ns if stamp.exists() else None
        run(path, 0, 'suppressed')
        check(attempts(path) == ['failed', 'recovered'] and stamp.is_file()
              and stamp.stat().st_mtime_ns == before,
              'successful delivery suppresses another fresh process')

        path = case('concurrent')
        first = launch(path, 0, 'first', 'block')
        await_file(first, path / 'first.ready')
        await_file(first, path / 'first.returned')
        stamp = path / 'stamps/zoro_uplink_down.stamp'
        check(not stamp.exists(), 'in-flight delivery has no successful-page stamp')
        second = launch(path, 0, 'second')
        finish(second, path, 'second')
        check(attempts(path) == ['first'], 'overlapping worker does not duplicate delivery')
        (path / 'release').touch()
        finish(first, path, 'first')
        check(stamp.is_file(), 'completed delivery records its success')
        run(path, 0, 'after-completion')
        check(attempts(path) == ['first'], 'lock release retains successful suppression')

        path = case('worker-exit')
        first = launch(path, 0, 'interrupted', 'descendant')
        await_file(first, path / 'interrupted.ready')
        await_file(first, path / 'interrupted.returned')
        worker = int((path / 'interrupted.worker').read_text())
        descendant = int((path / 'interrupted.descendant').read_text())
        assert worker > 1 and os.getpgid(worker) == first.pid
        assert descendant > 1 and os.getpgid(descendant) == first.pid
        descriptor = os.pidfd_open(descendant)
        try:
            os.kill(worker, signal.SIGKILL)
            finish(first, path, 'interrupted', killed=True)
            stamp = path / 'stamps/zoro_uplink_down.stamp'
            check(not stamp.exists(), 'interrupted worker leaves no successful-page stamp')
            run(path, 0, 'while-descendant-active')
            check(attempts(path) == ['interrupted'] and not stamp.exists(),
                  'inherited lock prevents a duplicate while the delivery child remains active')
            (path / 'release').touch()
            exited, _, _ = select.select([descriptor], [], [], 5)
            assert exited, 'delivery descendant did not exit after release'
        finally:
            if not select.select([descriptor], [], [], 0)[0]:
                signal.pidfd_send_signal(descriptor, signal.SIGTERM)
                exited, _, _ = select.select([descriptor], [], [], 2)
                if not exited:
                    signal.pidfd_send_signal(descriptor, signal.SIGKILL)
                    exited, _, _ = select.select([descriptor], [], [], 2)
                assert exited, 'owned delivery descendant survived cleanup'
            os.close(descriptor)
        run(path, 0, 'replacement')
        check(attempts(path) == ['interrupted', 'replacement'] and stamp.is_file(),
              'kernel releases the lock after every delivery holder exits')

        path = case('stamp-write-failure')
        stamp_dir = path / 'stamps'
        stamp_dir.mkdir()
        stamp = stamp_dir / 'zoro_uplink_down.stamp'
        stamp.write_text('previous-success\n')
        old = time.time() - 3601
        os.utime(stamp, (old, old))
        prior_bytes = stamp.read_bytes()
        prior_mtime = stamp.stat().st_mtime_ns
        first = launch(path, 0, 'failed-stamp', 'stamp-failure')
        finish(first, path, 'failed-stamp')
        check(stamp.read_bytes() == prior_bytes and stamp.stat().st_mtime_ns == prior_mtime
              and 'success stamp could not be saved' in (path / 'failed-stamp.log').read_text(),
              'failed timestamp creation preserves the previous success stamp')
        run(path, 0, 'retry-stamp')
        check(attempts(path) == ['failed-stamp', 'retry-stamp']
              and stamp.read_bytes() == prior_bytes
              and stamp.stat().st_mtime_ns > prior_mtime,
              'failed success-stamp update does not suppress a fresh process')

        path = case('expired')
        run(path, 0, 'old')
        stamp = path / 'stamps/zoro_uplink_down.stamp'
        if stamp.is_file():
            old = time.time() - 3601
            os.utime(stamp, (old, old))
            run(path, 0, 'new')
            check(attempts(path) == ['old', 'new'],
                  'expired successful stamp allows another page')
        else:
            check(False, 'expiry fixture created a successful-page stamp')

        for mode, warning in [
            ('state-obstructed', 'Zoro alert state unavailable'),
            ('missing-flock', 'Zoro alert state unavailable'),
            ('open-failure', 'cannot open Zoro alert directory'),
            ('lock-error', 'Zoro alert lock failed'),
        ]:
            path = case(mode)
            stamp_dir = path / 'stamps'
            stamp = stamp_dir / 'zoro_uplink_down.stamp'
            if mode == 'state-obstructed':
                stamp_dir.write_text('obstructed-state\n')
            elif mode in ('missing-flock', 'lock-error'):
                stamp_dir.mkdir()
                stamp.write_text('previous-success\n')
                old = time.time() - 3601
                os.utime(stamp, (old, old))
            prior = (stamp.read_bytes(), stamp.stat().st_mtime_ns) if stamp.exists() else None
            errors = []
            for name in ['first', 'retry']:
                proc = launch(path, 0, name, mode)
                errors.append(finish(proc, path, name, collect_stderr=True))
            log_texts = [(path / (name + '.log')).read_text() for name in ['first', 'retry']]
            unchanged = ((stamp.read_bytes(), stamp.stat().st_mtime_ns) == prior
                         if stamp.exists() else prior is None)
            retained = (stamp_dir.read_text() == 'obstructed-state\n'
                        if mode == 'state-obstructed' else True)
            lock_calls = path / 'flock-calls'
            lock_observed = (lock_calls.read_text().splitlines() == ['-n 7', '-n 7']
                             if mode == 'lock-error' and lock_calls.exists()
                             else mode != 'lock-error')
            check(attempts(path) == ['first', 'retry'] and unchanged and retained
                  and not any(errors) and lock_observed and all(warning in text and
                      'delivery will not be suppressed' in text for text in log_texts),
                  mode + ' warns and retries delivery without changing a success stamp')
    finally:
        for proc in children:
            if proc.poll() is None:
                os.killpg(proc.pid, signal.SIGTERM)
                try:
                    proc.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    os.killpg(proc.pid, signal.SIGKILL)
                    proc.wait(timeout=2)
        assert all(proc.poll() is not None for proc in children)
    assert helper.read_bytes() == functions[0]
    assert source_path.read_bytes() == source
    assert hashlib.sha256(helper.read_bytes()).digest() == hashlib.sha256(functions[0]).digest()
assert passed + failed == 17, (passed, failed)
print(f'RESULT: {passed} passed, {failed} failed')
sys.exit(1 if failed else 0)
PY
