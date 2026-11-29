# Tests that are not part of the suite

`scripts/run-tests.sh` runs `tests/test_*.sh`. Anything else here is run by hand,
and this file is the reason it is not an oversight: a harness nobody runs looks
like coverage until someone asks which assertion it protects.

Three entries qualify, all because they cannot run unattended on a laptop:

| File | Why it is manual | How to run it |
|---|---|---|
| `ded-exit-inject.sh` | needs `jq` and a captured sing-box config to inject into; the default fixture is committed but a real config is the useful input | `tests/ded-exit-inject.sh [captured-config.json]` on the router |
| `probe_rca_test.sh` | needs root and the live router: it captures routing diagnostics, not assertions on code | `sudo bash tests/probe_rca_test.sh` on the router |
| `range_writer_lab.py --merge-check` | needs git 2.40 or newer for `merge-tree --merge-base` (older git fails at `merge-tree` with exit 1), the sibling worktrees under `.worktrees/` that only exist on the machine that assembled the merge, and no active machine-local git state (non-comment patterns in `.git/info/{exclude,attributes,sparse-checkout,grafts}` or `shallow`, or `filter.*`, `include`/`includeIf`, `core.worktree`, or `core.bare=true` in local git config; git default comment-only templates are accepted); missing worktrees, unreadable repository/scratch workspace, or active local state prints `SKIP:` and exits 2 | `python3 tests/range_writer_lab.py --merge-check --out-dir <dir>` on a clean checkout with those worktrees. On this repository (whose `.git/info/exclude` carries local patterns), pass `--allow-local-state` to proceed: it prints `WARN:` naming the active state, records `machine_local_state` in the archive, and marks the `PASS` line |

Everything else that used to be here was moved into the suite once it turned
out to be self-contained: `run_smoke_tests.sh` (now
`test_cross_validate_smoke.sh`), `tui-picker-loop.sh` (now
`test_tui_picker_loop.sh`), `inject_tproxy_self_dial_guard.sh` (now
`test_tproxy_self_dial_injections.sh`) and `midnight_wrap_inject.sh` (now
`test_midnight_wrap_inject.sh`, which reports SKIP without root).

`tests/test_suite_isolation.sh` checks that every `tests/*.sh` outside the
`test_*` naming is named in this file, so a new manual harness has to be
declared rather than silently escaping the suite.

The Python labs are reached the same way, each through its own `test_*.sh` wrapper:
`smartdns_recovery_lab.py`, `first_fault_alert_lab.py`, `easylan_client_monitoring_lab.py`
(through `test_easylan_client_monitoring_netns.sh`), `range_writer_exit_codes_lab.py`
(through `test_range_writer_exit_codes.sh`, which stubs the two modes and needs no
worktrees, netns or root) and `range_writer_eol_lab.py` (through
`test_range_writer_eol.sh`, which needs git and proves the checkout pin with a
counterfactual). The rest of `range_writer_lab.py` goes through
`test_range_writer_netns.sh`; only its `--merge-check` mode is manual, and
`test_suite_isolation.sh` cannot police that because it only inspects `tests/*.sh`.

Three files carry the `test_` prefix but are Python, so the suite never picks them up
and the isolation check skips them: `test_bridge_dedup.py`, `test_probe_relays.py` and
`test_ripe_fetch_wait.py`. They are listed here so they are not mistaken for coverage.
