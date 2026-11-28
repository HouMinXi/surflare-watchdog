"""Exit-code precedence, archive clearing and flag wiring in the range writer lab.

Both modes can run in one process, and the run answers one question: did anything fail,
and did anything get verified at all? A failure decides the run and stops the remaining
mode. A skip stops nothing, but only decides the run when nothing failed. Exit 2 means
"nothing was verified", so using it for a run that also failed would bury the failure.

Driving main() with stubbed modes covers those combinations without worktrees, netns or
root. The stubs also make the archive clearing observable: before any requested mode
starts, its own prior archive is gone while an unrequested mode's archive stays untouched.
"""

import contextlib
import io
import os
import pathlib
import sys
import tempfile

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import range_writer_lab as lab

# Written out here on purpose rather than read from lab: if the module renamed or stopped
# clearing one of these files, every check below would notice instead of shrinking along
# with the constant.
EXPECTED_ARCHIVES = ("repro-and-fix.json", "merge-check.json")


def drive(argv, repro_rc, merge_rc):
    """Run main() with stubbed modes.

    Returns (exit code, modes actually called, stdout, entry snapshots, merge kwargs).
    The fourth element records which archives still existed at the moment each mode was
    entered, so "cleared before the modes run" is observed directly instead of inferred
    from their absence afterwards.
    """
    calls = []
    entry = []
    merge_kwargs = []

    def note(out_dir, which):
        calls.append(which)
        if out_dir is None:
            entry.append((which, None))
            return
        left = [n for n in EXPECTED_ARCHIVES if (pathlib.Path(out_dir) / n).exists()]
        entry.append((which, left))

    def stub_repro(out_dir, **kwargs):
        note(out_dir, "repro")
        return repro_rc

    def stub_merge(out_dir, **kwargs):
        note(out_dir, "merge")
        merge_kwargs.append(dict(kwargs))
        return merge_rc

    saved_argv = sys.argv
    saved_repro, saved_merge = lab.repro_and_fix, lab.merge_check
    lab.repro_and_fix, lab.merge_check = stub_repro, stub_merge
    sys.argv = ["range_writer_lab.py"] + list(argv)
    buf = io.StringIO()
    try:
        with contextlib.redirect_stdout(buf):
            try:
                lab.main()
            except SystemExit as ex:
                return ex.code, calls, buf.getvalue(), entry, merge_kwargs
            return None, calls, buf.getvalue(), entry, merge_kwargs
    finally:
        sys.argv = saved_argv
        lab.repro_and_fix, lab.merge_check = saved_repro, saved_merge


def main():
    passed = failed = 0

    def check(name, ok, detail=""):
        nonlocal passed, failed
        if ok:
            passed += 1
            print(f"ok   {name}")
        else:
            failed += 1
            print(f"FAIL {name} {detail}")

    both = ("--repro-and-fix", "--merge-check")

    # (argv, repro rc, merge rc, expected exit code, expected modes called)
    cases = [
        (both, 0, 0, 0, ["repro", "merge"]),
        (both, 1, 0, 1, ["repro"]),
        (both, 2, 0, 2, ["repro", "merge"]),
        (both, 0, 2, 2, ["repro", "merge"]),
        (both, 2, 1, 1, ["repro", "merge"]),
        (both, 1, 2, 1, ["repro"]),
        (("--merge-check",), 1, 2, 2, ["merge"]),
    ]
    with tempfile.TemporaryDirectory() as td:
        for argv, repro_rc, merge_rc, want_rc, want_calls in cases:
            got_rc, calls, _, _, _ = drive(list(argv) + ["--out-dir", td], repro_rc, merge_rc)
            label = f"rc repro={repro_rc} merge={merge_rc} -> {want_rc}"
            check(label, got_rc == want_rc, f"got {got_rc}")
            check(label + " (modes)", calls == want_calls, f"got {calls}")

    # When both modes are requested, neither archive may survive any outcome of the run.
    for repro_rc, merge_rc in ((0, 0), (1, 0), (2, 0), (0, 1)):
        with tempfile.TemporaryDirectory() as td:
            stale = [pathlib.Path(td) / name for name in EXPECTED_ARCHIVES]
            for path in stale:
                path.write_text('{"pass": true}\n', encoding="utf-8")
            _, _, _, entry, _ = drive(list(both) + ["--out-dir", td], repro_rc, merge_rc)
            left = [p.name for p in stale if p.exists()]
            check(f"archives cleared by the end of the run (repro={repro_rc} merge={merge_rc})",
                  left == [], f"left behind: {left}")
            for name in EXPECTED_ARCHIVES:
                check(f"  {name} was present before the run and is gone after",
                      not (pathlib.Path(td) / name).exists(), "still there")
            # Observed from inside the stubs during this same run, not from a re-run:
            # a re-run would see an already-clean directory and pass for free.
            for which, saw in entry:
                check(f"  {which} was entered with no archive from an earlier run",
                      saw == [], f"saw {saw}")

    # A single-mode run clears only its own archive and leaves the other mode's intact.
    for flag, mode_name, cleared_name, kept_name in (
        ("--merge-check", "merge", EXPECTED_ARCHIVES[1], EXPECTED_ARCHIVES[0]),
        ("--repro-and-fix", "repro", EXPECTED_ARCHIVES[0], EXPECTED_ARCHIVES[1]),
    ):
        with tempfile.TemporaryDirectory() as td:
            for name in EXPECTED_ARCHIVES:
                (pathlib.Path(td) / name).write_text('{"pass": true}\n', encoding="utf-8")
            _, calls, _, entry, _ = drive([flag, "--out-dir", td], 0, 0)
            check(f"single-mode {flag} clears {cleared_name} before entry and keeps {kept_name}",
                  calls == [mode_name]
                  and entry == [(mode_name, [kept_name])]
                  and not (pathlib.Path(td) / cleared_name).exists()
                  and (pathlib.Path(td) / kept_name).exists(),
                  f"calls={calls} entry={entry}")

    # --allow-local-state reaches merge_check as allow_local_state, default False.
    with tempfile.TemporaryDirectory() as td:
        _, _, _, _, kw_default = drive(["--merge-check", "--out-dir", td], 0, 0)
        _, _, _, _, kw_flag = drive(["--merge-check", "--allow-local-state", "--out-dir", td], 0, 0)
        check("--merge-check passes allow_local_state=False by default",
              kw_default == [{"allow_local_state": False}], f"got {kw_default}")
        check("--merge-check --allow-local-state passes allow_local_state=True",
              kw_flag == [{"allow_local_state": True}], f"got {kw_flag}")

    # An --out-dir that cannot be cleaned is a skip with a reason, not a traceback.
    if os.geteuid() == 0:
        # Root can write to a 0555 directory, so the check cannot be built. Say so
        # rather than quietly reporting one fewer assertion.
        print("SKIP: running as root, cannot build a directory that refuses removal")
    else:
        with tempfile.TemporaryDirectory() as td:
            victim = pathlib.Path(td) / EXPECTED_ARCHIVES[1]
            victim.write_text("{}\n", encoding="utf-8")
            pathlib.Path(td).chmod(0o555)
            try:
                got_rc, calls, out, _, _ = drive(list(both) + ["--out-dir", td], 0, 0)
                check("read-only archive dir reports a skip",
                      got_rc == 2 and out.startswith("SKIP:") and calls == [],
                      f"rc={got_rc} calls={calls} out={out[:60]!r}")
            finally:
                pathlib.Path(td).chmod(0o755)

    print(f"RESULT: {passed} passed, {failed} failed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
