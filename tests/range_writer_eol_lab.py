"""Isolation and structural guards for `range_writer_lab.merge_check`.

`range_writer_lab.merge_check` checks a merged tree out into a working tree and reads
those bytes back for shell syntax, killswitch extraction and nft write-site checks. A
verdict that depends on how the host happens to be configured is not a verdict.

This lab polices both layers with counterfactuals and AST guards:
1. Static AST guards (need no git): every non-bash spawn inside `merge_check` (and
   every literal `"git"` spawn outside it) spreads `REPO_CFG`, every `--work-tree` spawn
   in `merge_check` passes `cwd`, every spawn inside `merge_check` passes an `env`
   derived from `clean_subproc_env()`, and `range_writer_lab.py` contains zero `assert`
   statements.
2. Pure-Python guards (need no git): `_require` fails even under `PYTHONOPTIMIZE=1`,
   `clean_subproc_env` strips git/shell/Python hijack variables and blocks `BASH_ENV`,
   and `collect_local_git_state` flags active patterns, grafts, shallow markers, and
   unpinnable repo-local config while accepting stock commented templates.
3. Git counterfactuals: `REPO_CFG` pins all 22 keys and prevents CRLF rewrites and
   hidden untracked files; `clean_subproc_env()` seals `~/.gitconfig` (and strips
   `XDG_CONFIG_HOME`) so a global `filter.*` driver cannot rewrite checked-out bytes.
"""

import ast
import os
import pathlib
import shutil
import subprocess
import sys
import tempfile

HERE = pathlib.Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))

import range_writer_lab as lab


_ALLOWED_SCRATCH_GIT_KEYS = frozenset({
    "GIT_DIR",
    "GIT_INDEX_FILE",
    "GIT_AUTHOR_NAME",
    "GIT_AUTHOR_EMAIL",
    "GIT_COMMITTER_NAME",
    "GIT_COMMITTER_EMAIL",
})

_DICT_MUTATOR_METHODS = frozenset({
    "update",
    "setdefault",
    "__setitem__",
    "__ior__",
    "pop",
    "popitem",
    "clear",
    "__delitem__",
})


def _is_safe_env_key(key):
    """True for a literal env key outside the stripped git/shell/Python hijack sets."""
    return (
        isinstance(key, str)
        and not key.startswith(lab._STRIP_ENV_PREFIXES)
        and key not in lab._STRIP_ENV_NAMES
    )


def _is_allowed_override_key(key):
    """True for keys allowed as explicit overrides on a clean env (safe keys plus the
    six scratch-repo git keys set for isolated merge_check operations)."""
    return _is_safe_env_key(key) or key in _ALLOWED_SCRATCH_GIT_KEYS


def clean_env(home):
    """Isolated env with a controlled HOME for testing REPO_CFG against hostile ~/.gitconfig."""
    env = {k: v for k, v in os.environ.items() if _is_safe_env_key(k)}
    env["HOME"] = str(home)
    env["GIT_CONFIG_NOSYSTEM"] = "1"
    env["GIT_ATTR_NOSYSTEM"] = "1"
    return env


def build(root):
    repo = root / "repo"
    repo.mkdir()
    home = root / "home"
    home.mkdir()
    empty_tpl = root / "empty_tpl"
    empty_tpl.mkdir()
    (home / ".gitconfig").write_text(
        "[core]\n\tautocrlf = true\n\tattributesFile = %s\n\texcludesFile = %s\n"
        % (home / "attrs", home / "ignores"),
        encoding="utf-8",
    )
    (home / "attrs").write_text("* text eol=crlf\n", encoding="utf-8")
    (home / "ignores").write_text("hidden.sh\n", encoding="utf-8")
    # Isolate setup from host templates, hooks and signing settings; only the deliberate
    # hostile ~/.gitconfig in `home` varies between pinned and loose runs.
    run = lambda *a, **kw: subprocess.run(
        a, cwd=str(repo), check=True, capture_output=True, text=True,
        env=clean_env(home), **kw,
    )
    run("git", "init", "-q", f"--template={empty_tpl}", ".")
    run("git", "config", "user.email", "lab@example.invalid")
    run("git", "config", "user.name", "Lab")
    (repo / "sample.sh").write_bytes(b"line1\nline2\nZORO {\n")
    # Untracked, and invisible to `status -uall` under a hostile excludesFile.
    (repo / "hidden.sh").write_bytes(b"untracked\n")
    run("git", "add", "sample.sh")
    run("git", "-c", f"core.hooksPath={empty_tpl}", "-c", "commit.gpgsign=false",
        "commit", "-qm", "base")
    tree = run("git", "rev-parse", "HEAD^{tree}").stdout.strip()
    return repo, home, tree


def checkout(work_tree, repo, home, tree, cfg_args):
    work_tree.mkdir()
    argv = ["git"] + list(cfg_args) + [
        f"--work-tree={work_tree}", "checkout", tree, "--", ".",
    ]
    subprocess.run(argv, cwd=str(repo), env=clean_env(home), check=True,
                   capture_output=True, text=True)
    return (work_tree / "sample.sh").read_bytes()


_SPAWN_FUNCS = frozenset({
    "run_cmd",
    "subprocess.run",
    "subprocess.check_output",
    "subprocess.check_call",
    "subprocess.Popen",
})


def _callee_name(node):
    if isinstance(node, ast.Name):
        return node.id
    if isinstance(node, ast.Attribute) and isinstance(node.value, ast.Name):
        return f"{node.value.id}.{node.attr}"
    return ""


def _spawn_calls(root_node):
    return [
        node for node in ast.walk(root_node)
        if isinstance(node, ast.Call) and _callee_name(node.func) in _SPAWN_FUNCS
    ]


def _first_cmd_literal(call_node):
    """Return the literal executable string of a spawn call, or None if non-literal."""
    if not call_node.args:
        return None
    first = call_node.args[0]
    if isinstance(first, (ast.List, ast.Tuple)) and first.elts:
        first = first.elts[0]
    if isinstance(first, ast.Constant) and isinstance(first.value, str):
        return first.value
    return None


def _is_repo_cfg_seq(expr):
    """True for REPO_CFG, list(REPO_CFG) or tuple(REPO_CFG)."""
    if isinstance(expr, ast.Name) and expr.id == "REPO_CFG":
        return True
    if (
        isinstance(expr, ast.Call)
        and isinstance(expr.func, ast.Name)
        and expr.func.id in ("list", "tuple")
        and len(expr.args) == 1
        and not expr.keywords
        and isinstance(expr.args[0], ast.Name)
        and expr.args[0].id == "REPO_CFG"
    ):
        return True
    return False


def _expr_spreads_repo_cfg(expr):
    """True when expr spreads REPO_CFG into argv (`*REPO_CFG`, `*list(REPO_CFG)`,
    `*tuple(REPO_CFG)`, or list/tuple concatenation `... + list(REPO_CFG)`)."""
    if isinstance(expr, ast.Starred):
        return _is_repo_cfg_seq(expr.value)
    if isinstance(expr, (ast.List, ast.Tuple)):
        return any(_expr_spreads_repo_cfg(elt) for elt in expr.elts)
    if isinstance(expr, ast.BinOp) and isinstance(expr.op, ast.Add):
        return (
            _is_repo_cfg_seq(expr.left)
            or _is_repo_cfg_seq(expr.right)
            or _expr_spreads_repo_cfg(expr.left)
            or _expr_spreads_repo_cfg(expr.right)
        )
    return False


def _args_reference_repo_cfg(call_node):
    """True only when REPO_CFG is spread into the call's command arguments."""
    return any(_expr_spreads_repo_cfg(arg) for arg in call_node.args)


def call_sites_missing_pin():
    """Sorted line numbers of unpinned git spawns across range_writer_lab.py.

    Inside `merge_check`, every spawn whose executable is not literally `"bash"` is
    required to reference `REPO_CFG` in its AST arguments (so aliasing `"git"` into a
    variable cannot hide an unpinned git call). Outside `merge_check`, any spawn whose
    literal executable is `"git"` is also checked. Returns `(missing_lines, pinned_count)`.
    """
    tree = ast.parse((HERE / "range_writer_lab.py").read_text(encoding="utf-8"))
    mc = next(n for n in ast.walk(tree)
              if isinstance(n, ast.FunctionDef) and n.name == "merge_check")
    mc_spawns = _spawn_calls(mc)
    mc_ids = {id(n) for n in mc_spawns}

    missing = set()
    pinned_count = 0
    for node in mc_spawns:
        exe = _first_cmd_literal(node)
        if exe == "bash":
            continue
        if _args_reference_repo_cfg(node):
            pinned_count += 1
        else:
            missing.add(node.lineno)

    for node in _spawn_calls(tree):
        if id(node) in mc_ids:
            continue
        if _first_cmd_literal(node) == "git" and not _args_reference_repo_cfg(node):
            missing.add(node.lineno)

    return sorted(missing), pinned_count


def work_tree_calls_without_cwd():
    """Sorted line numbers of `--work-tree` spawns in merge_check that omit `cwd`."""
    tree = ast.parse((HERE / "range_writer_lab.py").read_text(encoding="utf-8"))
    mc = next(n for n in ast.walk(tree)
              if isinstance(n, ast.FunctionDef) and n.name == "merge_check")

    def is_work_tree(arg):
        for sub in ast.walk(arg):
            if isinstance(sub, ast.Constant) and isinstance(sub.value, str) and "work-tree=" in sub.value:
                return True
        return False

    missing = set()
    seen = 0
    for node in _spawn_calls(mc):
        if not any(is_work_tree(a) for a in node.args):
            continue
        seen += 1
        if not any(kw.arg == "cwd" for kw in node.keywords):
            missing.add(node.lineno)
    return sorted(missing), seen


def module_assert_lines():
    """Sorted line numbers of `assert` statements anywhere in range_writer_lab.py."""
    tree = ast.parse((HERE / "range_writer_lab.py").read_text(encoding="utf-8"))
    return sorted({n.lineno for n in ast.walk(tree) if isinstance(n, ast.Assert)})


def _is_clean_env_expr(expr, clean_names):
    """True when expr is a known clean env name, `clean_subproc_env()`, or
    `dict(<clean>, k=v, ...)` with allowed override keys and no `**` unpacking."""
    if isinstance(expr, ast.Name):
        return expr.id in clean_names
    if isinstance(expr, ast.Call) and isinstance(expr.func, ast.Name):
        if expr.func.id == "clean_subproc_env":
            return True
        if (
            expr.func.id == "dict"
            and len(expr.args) == 1
            and all(kw.arg is not None and _is_allowed_override_key(kw.arg) for kw in expr.keywords)
            and _is_clean_env_expr(expr.args[0], clean_names)
        ):
            return True
    return False


def _store_names(target):
    """Return all variable names bound or subscript-mutated by an assignment/for/with
    target (excluding names read only inside a subscript index)."""
    names = set()
    if isinstance(target, ast.Name):
        names.add(target.id)
    elif isinstance(target, ast.Subscript) and isinstance(target.value, ast.Name):
        names.add(target.value.id)
    elif isinstance(target, (ast.Tuple, ast.List)):
        for elt in target.elts:
            names.update(_store_names(elt))
    elif isinstance(target, ast.Starred):
        names.update(_store_names(target.value))
    return names


def _scratch_git_keys_used():
    """The `GIT_*` keys `merge_check` really injects through `dict(<clean>, ...)`.

    Deriving the set from the audited source keeps `_ALLOWED_SCRATCH_GIT_KEYS` honest in
    both directions: a key the whitelist permits but `merge_check` never sets is dead
    permission, and a key `merge_check` starts setting must be reviewed before it is
    allowed through.
    """
    tree = ast.parse((HERE / "range_writer_lab.py").read_text(encoding="utf-8"))
    mc = next(n for n in ast.walk(tree)
              if isinstance(n, ast.FunctionDef) and n.name == "merge_check")
    used = set()
    for node in ast.walk(mc):
        if (
            isinstance(node, ast.Call)
            and isinstance(node.func, ast.Name)
            and node.func.id == "dict"
        ):
            used.update(
                kw.arg for kw in node.keywords if kw.arg and kw.arg.startswith("GIT_")
            )
    return frozenset(used)


def _mutators_called(source):
    """Attribute-call names actually invoked in `source`, read from its AST.

    Comment mentions and string literals deliberately do not count: the coverage check
    below must not be satisfiable by writing `# e.copy(` next to a spawn.
    """
    called = set()
    for node in ast.walk(ast.parse(source)):
        if isinstance(node, ast.Call) and isinstance(node.func, ast.Attribute):
            called.add(node.func.attr)
    return frozenset(called)


def _covered_mutators(samples):
    """Guard-set mutators that at least one bad sample really calls."""
    covered = set()
    for _label, _snip, _bad in samples:
        if _bad:
            covered |= _mutators_called(_snip) & _DICT_MUTATOR_METHODS
    return covered


def _sample(body_lines):
    """Synthetic `merge_check` source for the env-audit self-check, one statement per line."""
    return "def merge_check():\n" + "".join(f"    {line}\n" for line in body_lines)


def merge_check_env_audit(src=None):
    """Return `(bad_spawn_lines, offending_bindings)` for spawns inside `merge_check`.

    A local env name qualifies as clean only when every `=` / `:=` assignment to it
    derives from `clean_subproc_env()` (or `dict(<clean>, k=v)` with allowed override
    keys and no `**` unpacking), and any in-place item set (`env["K"] = v`) or
    `.update(K=v)` touches only allowed literal keys. Rebinding via `for`/`with`/`except`,
    tuple-unpacking subscripts, dynamic item sets, hijack keys, `.update(os.environ)`, or
    other dict mutators (`setdefault`, `__setitem__`, `__ior__`, `pop`, `popitem`,
    `clear`, `__delitem__`), the unbound form `dict.<mutator>(env, ...)`, or deleting a
    binding that names the env (`del env`, `del env["K"]`) taints the name and records the
    offending line number. Aliasing joins names when the right-hand side is itself a name
    (`alt = env`, `alt: dict = env`, `(alt := env)`, `a = b = env`), so a mutation through
    any of them taints the whole group; a single-target alias whose right-hand side is a
    call keeps its own value and is not joined, while a multi-target assignment from a call
    taints every target. Rebinding or deleting a name inside a group also taints
    the whole group, which over-reports rather than under-reports. Attribute deletion
    (`del env.attr`) cannot change a dict's contents and is left alone.

    `src` overrides the audited source text so the self-check below can feed synthetic
    snippets; with the default `None` the real `range_writer_lab.py` on disk is audited.
    """
    text = (HERE / "range_writer_lab.py").read_text(encoding="utf-8") if src is None else src
    tree = ast.parse(text)
    mc = next(n for n in ast.walk(tree)
              if isinstance(n, ast.FunctionDef) and n.name == "merge_check")

    assigns_by_name = {}   # name -> list[(lineno, value_expr)]
    taint_lines = {}       # name -> set[lineno]
    alias_edges = []       # (alias, original) from plain `alias = original` assignments

    def mark_taint(name, lineno):
        taint_lines.setdefault(name, set()).add(lineno)

    for node in ast.walk(mc):
        if isinstance(node, ast.Assign):
            value_is_name = isinstance(node.value, ast.Name)
            for tgt in node.targets:
                if isinstance(tgt, ast.Name) and value_is_name:
                    # `alt = env` and `a = b = env` all name the same dict, so the names are
                    # joined and a mutation through any of them taints the whole group.
                    alias_edges.append((tgt.id, node.value.id))
                    assigns_by_name.setdefault(tgt.id, []).append((node.lineno, node.value))
                elif isinstance(tgt, ast.Name) and len(node.targets) == 1:
                    assigns_by_name.setdefault(tgt.id, []).append((node.lineno, node.value))
                elif (
                    isinstance(tgt, ast.Subscript)
                    and isinstance(tgt.value, ast.Name)
                    and len(node.targets) == 1
                ):
                    key_node = tgt.slice
                    if not (isinstance(key_node, ast.Constant) and _is_allowed_override_key(key_node.value)):
                        mark_taint(tgt.value.id, node.lineno)
                else:
                    for name in _store_names(tgt):
                        mark_taint(name, node.lineno)
        elif isinstance(node, ast.AnnAssign):
            if isinstance(node.target, ast.Name):
                if node.value is not None:
                    if isinstance(node.value, ast.Name):
                        alias_edges.append((node.target.id, node.value.id))
                    assigns_by_name.setdefault(node.target.id, []).append((node.lineno, node.value))
            elif isinstance(node.target, ast.Subscript) and isinstance(node.target.value, ast.Name):
                key_node = node.target.slice
                if not (isinstance(key_node, ast.Constant) and _is_allowed_override_key(key_node.value)):
                    mark_taint(node.target.value.id, node.lineno)
        elif isinstance(node, ast.AugAssign):
            for name in _store_names(node.target):
                mark_taint(name, node.lineno)
        elif isinstance(node, ast.Delete):
            # `del env["GIT_CONFIG_GLOBAL"]` unseals the env exactly as `pop` does, so any
            # deleted binding taints the name; `_store_names` covers plain and subscript targets.
            for tgt in node.targets:
                for name in _store_names(tgt):
                    mark_taint(name, node.lineno)
        elif isinstance(node, ast.For):
            for name in _store_names(node.target):
                mark_taint(name, node.lineno)
        elif isinstance(node, ast.With):
            for item in node.items:
                if item.optional_vars is not None:
                    for name in _store_names(item.optional_vars):
                        mark_taint(name, node.lineno)
        elif isinstance(node, ast.ExceptHandler) and node.name:
            mark_taint(node.name, node.lineno)
        elif isinstance(node, ast.NamedExpr) and isinstance(node.target, ast.Name):
            if isinstance(node.value, ast.Name):
                alias_edges.append((node.target.id, node.value.id))
            assigns_by_name.setdefault(node.target.id, []).append((node.lineno, node.value))
        elif (
            isinstance(node, ast.Call)
            and isinstance(node.func, ast.Attribute)
            and node.func.attr in _DICT_MUTATOR_METHODS
            and isinstance(node.func.value, ast.Name)
        ):
            call_target = node.func.value.id
            if call_target == "dict" and node.args and isinstance(node.args[0], ast.Name):
                # Unbound form `dict.update(env, ...)`: the env rides in the first positional
                # argument, so the call is never a safe override and the argument is tainted.
                mark_taint(node.args[0].id, node.lineno)
                continue
            safe_kw_only = (
                node.func.attr == "update"
                and not node.args
                and all(kw.arg is not None and _is_allowed_override_key(kw.arg) for kw in node.keywords)
            )
            if not safe_kw_only:
                mark_taint(call_target, node.lineno)

    parent = {}

    def find(name):
        parent.setdefault(name, name)
        while parent[name] != name:
            parent[name] = parent[parent[name]]
            name = parent[name]
        return name

    for alias, original in alias_edges:
        ra, ro = find(alias), find(original)
        if ra != ro:
            parent[ra] = ro
    groups = {}
    for name in set(parent) | set(taint_lines):
        groups.setdefault(find(name), set()).add(name)
    for members in groups.values():
        shared = set()
        for member in members:
            shared |= taint_lines.get(member, set())
        if shared:
            for member in members:
                taint_lines.setdefault(member, set()).update(shared)

    clean_names = set()
    changed = True
    while changed:
        changed = False
        for name, entries in assigns_by_name.items():
            if name in clean_names or name in taint_lines:
                continue
            if entries and all(_is_clean_env_expr(v, clean_names) for _, v in entries):
                clean_names.add(name)
                changed = True

    bad = set()
    offending = {}
    for node in _spawn_calls(mc):
        env_kw = next((kw for kw in node.keywords if kw.arg == "env"), None)
        if env_kw is None or not _is_clean_env_expr(env_kw.value, clean_names):
            bad.add(node.lineno)
            if env_kw is not None:
                for sub in ast.walk(env_kw.value):
                    if isinstance(sub, ast.Name):
                        bad_lines = set(taint_lines.get(sub.id, ()))
                        for ln, v in assigns_by_name.get(sub.id, ()):
                            if not _is_clean_env_expr(v, clean_names):
                                bad_lines.add(ln)
                        if bad_lines:
                            offending[sub.id] = sorted(bad_lines)
    return sorted(bad), offending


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

    # 1. Static AST guards -- run even on hosts without git.
    missing_pins, pinned_count = call_sites_missing_pin()
    check("every git call carries REPO_CFG in AST args (and >= 21 pinned in merge_check)",
          missing_pins == [] and pinned_count >= 21,
          f"unpinned={missing_pins} pinned_count={pinned_count}")
    missing_cwd, wt_count = work_tree_calls_without_cwd()
    check("every --work-tree call resolves its pathspec via cwd (and >= 6 calls checked)",
          missing_cwd == [] and wt_count >= 6,
          f"missing_cwd={missing_cwd} wt_count={wt_count}")
    assert_lines = module_assert_lines()
    check("range_writer_lab.py uses no assert statements (immune to PYTHONOPTIMIZE=1 / -O)",
          assert_lines == [], f"asserts at lines {assert_lines}")
    unenv_lines, env_offenders = merge_check_env_audit()
    env_detail = f"missing or uncleaned env= at lines {unenv_lines}"
    if env_offenders:
        env_detail += f"; offending bindings={env_offenders}"
    check("every spawn inside merge_check passes an env derived from clean_subproc_env()",
          unenv_lines == [], env_detail)
    forbidden_overrides = (
        "BASH_ENV", "ENV", "PYTHONOPTIMIZE", "XDG_CONFIG_HOME",
        "GIT_WORK_TREE", "GIT_OBJECT_DIRECTORY", "GIT_CONFIG_GLOBAL", "GIT_CONFIG_NOSYSTEM",
    )
    leaked_keys = [k for k in forbidden_overrides if _is_allowed_override_key(k)]
    check("env override whitelist rejects hijack and repo-redirecting git keys",
          leaked_keys == [], f"unexpectedly allowed: {leaked_keys}")
    used_scratch_keys = _scratch_git_keys_used()
    check("scratch git-key whitelist is exactly the set merge_check injects",
          _ALLOWED_SCRATCH_GIT_KEYS == used_scratch_keys,
          f"whitelist={sorted(_ALLOWED_SCRATCH_GIT_KEYS)} used={sorted(used_scratch_keys)}")
    audit_samples = (
        ("safe subscript", _sample([
            "e = clean_subproc_env()",
            'e["EXTRA"] = "1"',
            'run_cmd("git", env=e)',
        ]), False),
        ("dict BASH_ENV kwarg", _sample([
            "e = clean_subproc_env()",
            'e2 = dict(e, BASH_ENV="/e")',
            'run_cmd("git", env=e2)',
        ]), True),
        ("tuple-unpacked subscript", _sample([
            "e = clean_subproc_env()",
            'e["BASH_ENV"], _x = "/e", 1',
            'run_cmd("git", env=e)',
        ]), True),
        ("setdefault mutator", _sample([
            "e = clean_subproc_env()",
            'e.setdefault("BASH_ENV", "/e")',
            'run_cmd("git", env=e)',
        ]), True),
        ("__setitem__ mutator", _sample([
            "e = clean_subproc_env()",
            'e.__setitem__("BASH_ENV", "/e")',
            'run_cmd("git", env=e)',
        ]), True),
        ("__ior__ mutator", _sample([
            "e = clean_subproc_env()",
            'e |= {"BASH_ENV": "/e"}',
            'run_cmd("git", env=e)',
        ]), True),
        ("pop mutator", _sample([
            "e = clean_subproc_env()",
            'e.pop("GIT_CONFIG_GLOBAL", None)',
            'run_cmd("git", env=e)',
        ]), True),
        ("clear mutator", _sample([
            "e = clean_subproc_env()",
            "e.clear()",
            'run_cmd("git", env=e)',
        ]), True),
        ("popitem mutator", _sample([
            "e = clean_subproc_env()",
            "e.popitem()",
            'run_cmd("git", env=e)',
        ]), True),
        ("update positional mapping", _sample([
            "e = clean_subproc_env()",
            'e.update({"BASH_ENV": "/e"})',
            'run_cmd("git", env=e)',
        ]), True),
        ("__ior__ explicit call", _sample([
            "e = clean_subproc_env()",
            'e.__ior__({"BASH_ENV": "/e"})',
            'run_cmd("git", env=e)',
        ]), True),
        ("__delitem__ explicit call", _sample([
            "e = clean_subproc_env()",
            'e.__delitem__("GIT_CONFIG_GLOBAL")',
            'run_cmd("git", env=e)',
        ]), True),
        ("unbound dict setitem", _sample([
            "e = clean_subproc_env()",
            'dict.__setitem__(e, "BASH_ENV", "/e")',
            'run_cmd("git", env=e)',
        ]), True),
        ("unbound dict update", _sample([
            "e = clean_subproc_env()",
            'dict.update(e, BASH_ENV="/e")',
            'run_cmd("git", env=e)',
        ]), True),
        ("unbound dict clear", _sample([
            "e = clean_subproc_env()",
            "dict.clear(e)",
            'run_cmd("git", env=e)',
        ]), True),
        ("clean env reached through an alias", _sample([
            "e = clean_subproc_env()",
            "alt = e",
            'run_cmd("git", env=alt)',
        ]), False),
        ("mutation through an alias", _sample([
            "e = clean_subproc_env()",
            "alt = e",
            'alt.setdefault("BASH_ENV", "/e")',
            'run_cmd("git", env=e)',
        ]), True),
        ("mutation through an annotated alias", _sample([
            "e = clean_subproc_env()",
            "alt: dict = e",
            'alt.setdefault("BASH_ENV", "/e")',
            'run_cmd("git", env=e)',
        ]), True),
        ("mutation through a walrus alias", _sample([
            "e = clean_subproc_env()",
            "(alt := e)",
            'alt.setdefault("BASH_ENV", "/e")',
            'run_cmd("git", env=e)',
        ]), True),
        ("clean env reached through a chained alias", _sample([
            "e = clean_subproc_env()",
            "a = b = e",
            'run_cmd("git", env=a)',
        ]), False),
        ("mutation through a chained alias", _sample([
            "e = clean_subproc_env()",
            "a = b = e",
            'a.setdefault("BASH_ENV", "/e")',
            'run_cmd("git", env=e)',
        ]), True),
        ("attribute deletion does not taint", _sample([
            "e = clean_subproc_env()",
            "del e.attr",
            'run_cmd("git", env=e)',
        ]), False),
        ("subscript deletion", _sample([
            "e = clean_subproc_env()",
            'del e["GIT_CONFIG_GLOBAL"]',
            'run_cmd("git", env=e)',
        ]), True),
        ("multi-target deletion", _sample([
            "e = clean_subproc_env()",
            "f = clean_subproc_env()",
            "del e, f",
            'run_cmd("git", env=e)',
        ]), True),
        ("multi-target deletion, last name used", _sample([
            "e = clean_subproc_env()",
            "f = clean_subproc_env()",
            "del e, f",
            'run_cmd("git", env=f)',
        ]), True),
        ("name deletion", _sample([
            "e = clean_subproc_env()",
            "del e",
            'run_cmd("git", env=e)',
        ]), True),
    )
    exercised_mutators = _covered_mutators(audit_samples)
    check("every dict mutator in the guard set is exercised by a bad sample (AST, not text)",
          exercised_mutators == set(_DICT_MUTATOR_METHODS),
          f"unexercised={sorted(set(_DICT_MUTATOR_METHODS) - exercised_mutators)}")
    decoy_source = (
        "# e.popitem(\n"
        "note = 'e.popitem('\n"
        'run_cmd("git", env=e)\n'
    )
    decoy = _covered_mutators((("decoy", decoy_source, True),))
    check("mutator coverage ignores mentions that are only a comment or a string",
          decoy == frozenset(), f"decoy counted {sorted(decoy)}")
    audit_mismatches = []
    for label, sample, expect_bad in audit_samples:
        s_bad, s_off = merge_check_env_audit(sample)
        got_bad = bool(s_bad) and (bool(s_off) or not expect_bad)
        if got_bad != expect_bad:
            audit_mismatches.append((label, s_bad, s_off))
    check("env audit self-check catches hijack kwargs, mutators, deletions, unpacked subscripts",
          audit_mismatches == [], f"mismatches={audit_mismatches}")

    # 2. Pure-Python guards -- run even on hosts without git.
    opt_env = dict(os.environ, PYTHONOPTIMIZE="1")
    opt_res = subprocess.run(
        [sys.executable, "-B", "-O", "-c",
         f"import sys; sys.path.insert(0, {str(HERE)!r}); "
         "import range_writer_lab as lab; lab._require(False, 'boom')"],
        env=opt_env, capture_output=True, text=True, check=False,
    )
    check("_require still raises AssertionError under PYTHONOPTIMIZE=1 and -O",
          opt_res.returncode != 0 and "AssertionError: boom" in opt_res.stderr,
          f"rc={opt_res.returncode} stderr={opt_res.stderr!r}")

    hostile_base = {
        "PATH": os.environ.get("PATH", ""),
        "GIT_DIR": "/tmp/evil",
        "GIT_WORK_TREE": "/tmp/evil",
        "BASH_ENV": "/tmp/evil.sh",
        "ENV": "/tmp/evil.sh",
        "BASHOPTS": "xtrace",
        "SHELLOPTS": "xtrace",
        "PYTHONPATH": "/tmp/evil",
        "PYTHONOPTIMIZE": "1",
        "XDG_CONFIG_HOME": "/tmp/evil_xdg",
        "BASH_FUNC_foo%%": "() { echo hi; }",
    }
    sealed = lab.clean_subproc_env(hostile_base)
    check("clean_subproc_env strips git/shell/Python hijack vars and seals git config",
          all(k not in sealed for k in (
              "GIT_DIR", "GIT_WORK_TREE", "BASH_ENV", "ENV", "BASHOPTS",
              "SHELLOPTS", "PYTHONPATH", "PYTHONOPTIMIZE", "XDG_CONFIG_HOME",
              "BASH_FUNC_foo%%",
          ))
          and sealed.get("GIT_CONFIG_GLOBAL") == os.devnull
          and sealed.get("GIT_CONFIG_NOSYSTEM") == "1"
          and sealed.get("GIT_ATTR_NOSYSTEM") == "1"
          and sealed.get("GIT_OPTIONAL_LOCKS") == "0",
          f"got keys={sorted(sealed)}")

    bash_bin = shutil.which("bash")
    if bash_bin:
        with tempfile.TemporaryDirectory() as td:
            hijack = pathlib.Path(td) / "hijack.sh"
            hijack.write_text("exit 0\n", encoding="utf-8")
            failing = pathlib.Path(td) / "fail.sh"
            failing.write_text("exit 7\n", encoding="utf-8")
            raw_env = dict(os.environ, BASH_ENV=str(hijack))
            r_hijacked = subprocess.run([bash_bin, str(failing)], env=raw_env,
                                        capture_output=True, check=False)
            r_sealed = subprocess.run([bash_bin, "--noprofile", "--norc", str(failing)],
                                      env=lab.clean_subproc_env(raw_env),
                                      capture_output=True, check=False)
            check("clean_subproc_env blocks BASH_ENV hijack (with counterfactual)",
                  r_hijacked.returncode == 0 and r_sealed.returncode == 7,
                  f"hijacked={r_hijacked.returncode} sealed={r_sealed.returncode}")
    else:
        print("SKIP: bash is not installed, BASH_ENV check not run")

    with tempfile.TemporaryDirectory() as td:
        root = pathlib.Path(td)
        probe = root / "exclude"
        probe.write_text("# stock comment written by git init\n#\n\n", encoding="utf-8")
        check("a comment-only exclude file is not machine state",
              lab.effective_patterns(probe) == [], f"got {lab.effective_patterns(probe)}")
        probe.write_text("# header\n*.log\n", encoding="utf-8")
        check("one real pattern is machine state",
              lab.effective_patterns(probe) == ["*.log"], f"got {lab.effective_patterns(probe)}")
        unreadable = root / "dir-as-exclude"
        unreadable.mkdir()
        check("an unreadable file counts as machine state rather than as harmless",
              isinstance(lab.effective_patterns(unreadable), str),
              f"got {lab.effective_patterns(unreadable)}")

        # collect_local_git_state: normal repo passes; grafts, shallow, sparse, filters,
        # include, core.worktree, core.bare=true and config.worktree each trigger taint.
        gc = root / "common"
        (gc / "info").mkdir(parents=True)
        (gc / "info" / "exclude").write_text("# stock git template\n\n", encoding="utf-8")
        (gc / "config").write_text(
            "[core]\n\tfilemode = true\n\tbare = false\n\thooksPath = /opt/hooks\n",
            encoding="utf-8",
        )
        wt_dir = root / "wt1"
        wt_gd = gc / "worktrees" / "wt1"
        wt_dir.mkdir()
        wt_gd.mkdir(parents=True)
        (wt_dir / ".git").write_text(f"gitdir: {wt_gd}\n", encoding="utf-8")
        check("clean repo config and commented exclude pass collect_local_git_state",
              lab.collect_local_git_state(gc, worktree_paths=(wt_dir,)) == [],
              f"got {lab.collect_local_git_state(gc, worktree_paths=(wt_dir,))}")

        (gc / "info" / "grafts").write_text("0" * 40 + "\n", encoding="utf-8")
        check("info/grafts is flagged as machine-local state",
              any("grafts" in item for item in lab.collect_local_git_state(gc, (wt_dir,))),
              f"got {lab.collect_local_git_state(gc, (wt_dir,))}")
        (gc / "info" / "grafts").unlink()

        (gc / "shallow").write_text("1" * 40 + "\n", encoding="utf-8")
        check("shallow marker is flagged as machine-local state",
              any("shallow" in item for item in lab.collect_local_git_state(gc, (wt_dir,))),
              f"got {lab.collect_local_git_state(gc, (wt_dir,))}")
        (gc / "shallow").unlink()

        for label, snippet, needle in (
            ("local filter driver", '[filter "lfs"]\n\tsmudge = evil\n', "filter"),
            ("legacy dotted filter section", '[filter.poison]\n\tsmudge = evil\n', "filter.poison"),
            ("local include section", '[include]\n\tpath = /tmp/x\n', "include"),
            ("legacy dotted includeIf section", '[includeIf.gitdir:/]\n\tpath = /tmp/x\n', "includeIf.gitdir:/"),
            ("worktree core.worktree", '[core]\n\tworktree = /tmp/other\n', "core.worktree"),
            ("worktree core.bare=true", '[core]\n\tbare = true\n', "core.bare"),
            ("worktree implicit core.bare", '[core]\n\tbare\n', "core.bare"),
        ):
            (wt_gd / "config.worktree").write_text(snippet, encoding="utf-8")
            got = lab.collect_local_git_state(gc, worktree_paths=(wt_dir,))
            check(f"{label} in config.worktree is flagged",
                  any(needle in item for item in got), f"got {got}")
        for label, snippet in (
            ("dotted [core.sub] subsection", '[core.sub]\n\tworktree = /tmp/x\n\tbare = true\n'),
            ('quoted [core "sub"] subsection', '[core "sub"]\n\tworktree = /tmp/x\n\tbare = true\n'),
        ):
            (wt_gd / "config.worktree").write_text(snippet, encoding="utf-8")
            got = lab.collect_local_git_state(gc, worktree_paths=(wt_dir,))
            check(f"{label} is not misclassified as [core]", got == [], f"got {got}")

        (wt_gd / "config.worktree").write_text(
            '[core.sub]\n\tworktree = /tmp/x\n[core]\n\tworktree = /tmp/real\n',
            encoding="utf-8",
        )
        got = lab.collect_local_git_state(gc, worktree_paths=(wt_dir,))
        check("real [core] following [core.sub] is still flagged",
              any("core.worktree" in item for item in got), f"got {got}")
        (wt_gd / "config.worktree").unlink()

    # 3. Git-dependent checks and counterfactuals.
    if shutil.which("git") is None:
        print("RESULT: %d passed, %d failed" % (passed, failed))
        print("SKIP: git is not installed, the git behavioural checks were not run")
        return 2 if failed == 0 else 1

    wanted = (
        # what a checkout or a status call sees (8)
        "core.autocrlf=false", "core.eol=lf", "core.safecrlf=false",
        f"core.attributesFile={os.devnull}", f"core.excludesFile={os.devnull}",
        "core.fileMode=true", "core.symlinks=true", "core.ignoreCase=false",
        # what counts as a change at all (8)
        "core.fsmonitor=false", "core.checkStat=default", "core.trustctime=true",
        "core.ignoreStat=false", "core.untrackedCache=false",
        "core.sparseCheckout=false", "core.sparseCheckoutCone=false", "index.sparse=false",
        # rename detection and limits for merge-tree and status (5)
        "merge.renames=true", "diff.renames=true", "merge.renameLimit=0",
        "diff.renameLimit=0", "merge.directoryRenames=conflict",
        # signing (1)
        "commit.gpgsign=false",
    )
    check("the module pins all 22 settings that change what git sees",
          len(lab.REPO_CFG) == 2 * len(wanted)
          and all(k in lab.REPO_CFG for k in wanted),
          f"REPO_CFG={lab.REPO_CFG}")

    with tempfile.TemporaryDirectory() as td:
        root = pathlib.Path(td)
        repo, home, tree = build(root)
        pinned = checkout(root / "pinned", repo, home, tree, lab.REPO_CFG)
        check("with the pin, a hostile configuration cannot rewrite the bytes",
              b"\r\n" not in pinned, f"got {pinned!r}")
        loose = checkout(root / "loose", repo, home, tree, ())
        check("without the pin, the same configuration does produce CRLF "
              "(so the pin is what protects the verdict)",
              b"\r\n" in loose, f"got {loose!r}")

    def status_names(repo, home, cfg_args):
        argv = ["git"] + list(cfg_args) + ["status", "--porcelain=v1", "-z", "-uall"]
        out = subprocess.run(argv, cwd=str(repo), env=clean_env(home), check=True,
                             capture_output=True).stdout
        return sorted(p for p in out.decode("utf-8", "replace").split("\0") if p)

    with tempfile.TemporaryDirectory() as td:
        root = pathlib.Path(td)
        repo, home, _ = build(root)
        pinned = status_names(repo, home, lab.REPO_CFG)
        loose = status_names(repo, home, ())
        check("with the pin, a hostile excludes file cannot hide files from status",
              any("hidden.sh" in name for name in pinned), f"got {pinned}")
        check("without the pin, the same configuration does hide it "
              "(so the pin is what protects the file set)",
              not any("hidden.sh" in name for name in loose), f"got {loose}")

    # Counterfactual: clean_subproc_env() seals global ~/.gitconfig filter drivers via
    # GIT_CONFIG_GLOBAL=/dev/null (HOME stays in env, so only that seal blocks it).
    with tempfile.TemporaryDirectory() as td:
        root = pathlib.Path(td)
        fake_home = root / "home"
        fake_home.mkdir()
        empty_tpl = root / "empty_tpl"
        empty_tpl.mkdir()
        (fake_home / ".gitconfig").write_text(
            '[filter "poison"]\n\tsmudge = sed s/hello/POISONED/g\n\tclean = cat\n',
            encoding="utf-8",
        )
        repo = root / "repo"
        repo.mkdir()
        unsealed = {
            "PATH": os.environ.get("PATH", ""),
            "HOME": str(fake_home),
            "GIT_CONFIG_NOSYSTEM": "1",
        }
        sealed_env = lab.clean_subproc_env(unsealed)
        subprocess.run(["git", "init", "-q", f"--template={empty_tpl}", "."],
                       cwd=repo, env=sealed_env, check=True)
        subprocess.run(["git", "config", "user.email", "lab@example.invalid"],
                       cwd=repo, env=sealed_env, check=True)
        subprocess.run(["git", "config", "user.name", "Lab"],
                       cwd=repo, env=sealed_env, check=True)
        (repo / ".gitattributes").write_text("*.txt filter=poison\n", encoding="utf-8")
        (repo / "a.txt").write_bytes(b"hello\n")
        subprocess.run(["git", "add", "."], cwd=repo, env=sealed_env, check=True)
        subprocess.run(["git", "-c", f"core.hooksPath={empty_tpl}", "-c", "commit.gpgsign=false",
                        "commit", "-qm", "init"], cwd=repo, env=sealed_env, check=True)
        tr = subprocess.run(["git", "rev-parse", "HEAD^{tree}"], cwd=repo, env=sealed_env,
                            capture_output=True, text=True, check=True).stdout.strip()
        co_bad = root / "co_bad"
        co_bad.mkdir()
        subprocess.run(["git", f"--work-tree={co_bad}", "checkout", tr, "--", "."],
                       cwd=repo, env=unsealed, check=True)
        co_good = root / "co_good"
        co_good.mkdir()
        subprocess.run(["git", f"--work-tree={co_good}", "checkout", tr, "--", "."],
                       cwd=repo, env=sealed_env, check=True)
        check("clean_subproc_env seals global ~/.gitconfig filter drivers (with counterfactual)",
              (co_bad / "a.txt").read_bytes() == b"POISONED\n"
              and (co_good / "a.txt").read_bytes() == b"hello\n",
              f"unsealed={(co_bad / 'a.txt').read_bytes()!r} sealed={(co_good / 'a.txt').read_bytes()!r}")

    print(f"RESULT: {passed} passed, {failed} failed")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
