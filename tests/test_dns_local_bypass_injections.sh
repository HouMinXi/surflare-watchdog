#!/bin/bash
# Defect injection for tests/test_dns_local_bypass.sh.
#
# Each injection reproduces one way the local-destination DNS bypass regresses and
# must turn a named assertion red.  Variants are cut from the real script, so a
# moved anchor fails loudly instead of the injection quietly testing a stale copy.
# Only $TMP is written.
set -u
cd "$(dirname "$0")/.." || exit 1
SRC=surflare_watchdog.sh
SRC_ZORO=router/zoro-exit
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
fail=0
arms=0

run() { WD="$1" bash tests/test_dns_local_bypass.sh 2>&1; }
run_zoro() { ZORO_TEST_SCRIPT="$1" bash tests/test_zoro_exit_check.sh 2>&1; }

base=$(run "$SRC")
base_rc=$?
if [ "$base_rc" -eq 0 ] && printf '%s\n' "$base" | grep -Eq '^RESULT: [1-9][0-9]* passed, 0 failed$'; then
	echo "PASS: baseline green"
else
	echo "FAIL: baseline not green"
	printf '%s\n' "$base"
	fail=1
fi

# variant <name> <old-key> <new-key> [source] -> writes $TMP/<name>.sh
variant() {
	local name="$1" old new src="${4:-$SRC}"
	old=$(cat "tests/fixtures/inject/dns-$2.old")
	new=$(cat "tests/fixtures/inject/dns-$3.new")
	/usr/bin/python3 - "$src" "$TMP/$name.sh" "$old" "$new" <<'PY'
import io, sys
src, dst, old, new = sys.argv[1:5]
text = io.open(src, encoding="utf-8").read()
if text.count(old) != 1:
    sys.stderr.write("anchor appears %d times\n" % text.count(old))
    raise SystemExit(1)
io.open(dst, "w", encoding="utf-8").write(text.replace(old, new, 1))
PY
	if [ ! -s "$TMP/$name.sh" ]; then
		echo "FAIL (inject): $name -- anchor lost, injection not applied"
		fail=1
		return 1
	fi
}

# mutate <file> <old-key> <new-key> -> applies one more replacement in place
mutate() {
	local file="$1"
	if ! /usr/bin/python3 - "$file" "tests/fixtures/inject/dns-$2.old" "tests/fixtures/inject/dns-$3.new" <<'PY'; then
import io, sys
path, oldf, newf = sys.argv[1:4]
text = io.open(path, encoding="utf-8").read()
old = io.open(oldf, encoding="utf-8").read()
new = io.open(newf, encoding="utf-8").read()
if text.count(old) != 1:
    sys.stderr.write("second anchor appears %d times\n" % text.count(old))
    raise SystemExit(1)
io.open(path, "w", encoding="utf-8").write(text.replace(old, new, 1))
PY
		echo "FAIL (inject): a second anchor was lost, so the arm below never runs"
		fail=1
		return 1
	fi
}

expect_red() {
	local label="$1" file="$2" needle="$3" out rc
	out=$(run "$file")
	rc=$?
	if [ "$rc" -ne 0 ] && printf '%s' "$out" | grep -q "FAIL: .*$needle" &&
		! printf '%s' "$out" | grep -Eq 'command not found|syntax error|unbound variable'; then
		echo "PASS (inject): $label"
		printf '%s\n' "$label" >>"$TMP/ran.log"
		arms=$((arms + 1))
	else
		echo "FAIL (inject): $label -- expected a red '$needle'"
		printf '%s\n' "$label" >>"$TMP/ran.log"
		printf '%s\n' "$out" | grep '^FAIL' | head -5
		fail=1
	fi
}

variant comment-supplies-the-port comment-supplies-the-port comment-supplies-the-port &&
	expect_red "a comment must not supply the port spec" "$TMP/comment-supplies-the-port.sh" \
		'the DNS predicate said'

variant predicate-becomes-substring predicate-becomes-substring predicate-becomes-substring &&
	expect_red "the predicate must not be a substring test" "$TMP/predicate-becomes-substring.sh" \
		'the DNS predicate said'

# Reuse independently prevents a rewrite too; neutralize it to isolate the
# steady-state zero sentinel rather than claiming a single-carrier withdrawal.
variant zero-read-as-a-line-number zero-read-as-a-line-number zero-read-as-a-line-number &&
	mutate "$TMP/zero-read-as-a-line-number.sh" no-reuse no-reuse &&
	expect_red "0 must read as 'no DNS rule', not as a line number" "$TMP/zero-read-as-a-line-number.sh" \
		'a chain with no DNS rule was treated as drift'

variant no-dns-ordering-clause no-dns-ordering-clause no-dns-ordering-clause &&
	expect_red "the steady state must reject a copy that sits behind a DNS rule" "$TMP/no-dns-ordering-clause.sh" \
		'the drifted copy was not moved'

variant insert-ignores-the-guard insert-ignores-the-guard insert-ignores-the-guard &&
	expect_red "the accept must be placed under the guard" "$TMP/insert-ignores-the-guard.sh" \
		'did not land under the guard'

variant guard-last-goes-to-the-head guard-last-goes-to-the-head guard-last-goes-to-the-head &&
	expect_red "a guard that ends the chain must get the accept appended" "$TMP/guard-last-goes-to-the-head.sh" \
		'the guard-last chain did not settle'

# Both clears have to go: the steady-state branch returns early, so each one alone
# still clears the latch on the other path.
variant latch-never-cleared latch-never-cleared latch-never-cleared &&
	mutate "$TMP/latch-never-cleared.sh" latch-end-clear latch-end-clear &&
	expect_red "a healthy pass must clear the latch" "$TMP/latch-never-cleared.sh" \
		'the latch did not behave as a once-per-cause note'

# The steady-state branch has its own clear, and only a steady pass reaches it.
variant steady-latch-not-cleared steady-latch-not-cleared steady-latch-not-cleared &&
	expect_red "a steady pass must clear the latch on its own branch" "$TMP/steady-latch-not-cleared.sh" \
		'the steady branch left the latch set'

# The call moved below the guard's early returns, not deleted: this is the shape
# the first version of this fix shipped.
variant call-below-the-early-returns call-removed call-removed &&
	mutate "$TMP/call-below-the-early-returns.sh" call-moved-end call-moved-end &&
	expect_red "the hook must call the bypass on a healthy pass" "$TMP/call-below-the-early-returns.sh" \
		'the hook skipped the bypass on a healthy pass'

# Each of the three report paths has to fire for its own shape.
variant vanished-not-reported vanished-not-reported vanished-not-reported &&
	expect_red "a vanished rule must be reported" "$TMP/vanished-not-reported.sh" \
		'a vanished rule went unreported'
# Both placement confirmation and the final order check report this condition.
variant behind-dns-not-reported behind-dns-not-reported behind-dns-not-reported &&
	mutate "$TMP/behind-dns-not-reported.sh" no-placement-report no-placement-report &&
	expect_red "an accept below the DNS rules must be reported" "$TMP/behind-dns-not-reported.sh" \
		'an accept below the DNS rules went unreported'
variant guard-below-not-reported guard-below-not-reported guard-below-not-reported &&
	expect_red "an accept above the guard must be reported" "$TMP/guard-below-not-reported.sh" \
		'an accept above the guard went unreported'

# The other component's reader: dropping its comment strip must redden the case
# that feeds it a competitor whose comment mentions the exemption.
# The consumer honours its test seams only for a copy whose parent directory is
# named `router` with a sibling `tests/`.  A copy in $TMP silently runs the real
# tools, fails a hundred cases and still prints the needle this arm greps, so the
# shape below is what makes the arm mean anything.
mkdir -p "$TMP/consumer/router" "$TMP/consumer/tests"
: >"$TMP/consumer/tests/test_zoro_exit_check.sh"
variant zoro-comment-strip zoro-comment-strip zoro-comment-strip router/zoro-exit
# Control first: the same path shape with the shipped reader must be green, or the
# arm below proves nothing about the strip.
cp "$SRC_ZORO" "$TMP/consumer/router/zoro-exit"
chmod +x "$TMP/consumer/router/zoro-exit"
control=$(run_zoro "$TMP/consumer/router/zoro-exit")
control_rc=$?
if [ "$control_rc" -eq 0 ] && printf '%s\n' "$control" | grep -Eq '^pass=[1-9][0-9]* fail=0$'; then
	echo "PASS (inject): the consumer suite is green at the seam path"
	printf '%s\n' "the consumer suite is green at the seam path" >>"$TMP/ran.log"
	arms=$((arms + 1))
else
	echo "FAIL (inject): the consumer suite is not green even unmutated -- the arm below cannot mean anything"
	printf '%s\n' "$control" | grep -E '^(FAIL|pass=)' | head -3
	fail=1
fi
cp "$TMP/zoro-comment-strip.sh" "$TMP/consumer/router/zoro-exit"
chmod +x "$TMP/consumer/router/zoro-exit"
out=$(run_zoro "$TMP/consumer/router/zoro-exit")
out_rc=$?
if [ "$out_rc" -ne 0 ] && printf '%s\n' "$out" | grep -q '^FAIL a comment hid a competitor'; then
	echo "PASS (inject): a comment must not hide a competitor"
	printf '%s\n' "a comment must not hide a competitor" >>"$TMP/ran.log"
	arms=$((arms + 1))
else
	echo "FAIL (inject): a comment must not hide a competitor -- expected that red"
	printf '%s\n' "$out" | grep '^FAIL' | head -3
	fail=1
fi

# A rule carrying our tag but selecting something else must be replaced, not
# adopted; without the body clause it stays forever.
variant body-not-checked body-not-checked body-not-checked &&
	expect_red "a tagged rule with the wrong body must be replaced" "$TMP/body-not-checked.sh" \
		'with the wrong body was adopted'

# A handle from another table generation must never be used to delete.
variant no-generation-check no-generation-check no-generation-check &&
	expect_red "a stale handle must not be used to delete" "$TMP/no-generation-check.sh" \
		'a handle without the tag was used to delete'

# The inserted rule must carry the selector the symptom needs, not a narrower one.
variant insert-narrowed-selector insert-narrowed-selector insert-narrowed-selector &&
	expect_red "the inserted selector must be the one the symptom needs" "$TMP/insert-narrowed-selector.sh" \
		'is not the expected selector'

# A prefixed matcher carrying our tag is a different rule and must be replaced.
variant body-check-unanchored body-check-unanchored body-check-unanchored &&
	expect_red "the body check must be anchored" "$TMP/body-check-unanchored.sh" \
		'a tagged copy with a prefix matcher was adopted'

# A duplicate of the right rule must be removed.
variant no-copy-count-clause no-copy-count-clause no-copy-count-clause &&
	expect_red "the duplicate must be removed" "$TMP/no-copy-count-clause.sh" \
		'the duplicate was left in the chain'

# A second insert cause must not be swallowed by the first.
variant shared-latch-key shared-latch-key shared-latch-key &&
	expect_red "each insert cause must report" "$TMP/shared-latch-key.sh" \
		'a cause was swallowed'

# A failure that says nothing must still carry a reason.
variant no-silent-reason no-silent-reason no-silent-reason &&
	expect_red "a silent failure must still carry a reason" "$TMP/no-silent-reason.sh" \
		'an empty reason'

# A named port set is unknown, and unknown must count as DNS.
variant named-set-not-dns named-set-not-dns named-set-not-dns &&
	expect_red "a named port set must count as DNS" "$TMP/named-set-not-dns.sh" \
		'the DNS predicate said'

# The latch sweep must run before that function's early return.
variant sweep-removed sweep-removed sweep-removed &&
	expect_red "the latch sweep must run before the early return" "$TMP/sweep-removed.sh" \
		'the sweep is missing or sits behind the early return'

# Every reader has to see a rule nft wrapped over several lines as one rule.
variant physical-line-reader physical-line-reader physical-line-reader &&
	expect_red "a wrapped rule must be read as one rule" "$TMP/physical-line-reader.sh" \
		'a wrapped rule made the accept land elsewhere'

# A DNS rule above the guard cannot be fixed by rewriting, so it must not be retried.
variant no-foreign-dns-stop no-foreign-dns-stop no-foreign-dns-stop &&
	expect_red "a foreign DNS rule above the guard must stop the rewrite" \
		"$TMP/no-foreign-dns-stop.sh" 'caused rewriting'

variant delete-failure-named-as-the-guard delete-failure-named-as-the-guard delete-failure-named-as-the-guard &&
	expect_red "a removal failure must be reported under the DNS name" "$TMP/delete-failure-named-as-the-guard.sh" \
		'the removal failure was misattributed'

variant dns-index-always-1 dns-index-always-1 dns-index-always-1 &&
	expect_red "a DNS index that is always one must not read as steady" \
		"$TMP/dns-index-always-1.sh" 'disturbed the steady state'

# The arm count is pinned: an arm that stops running looks exactly like an arm
# that passes, and this harness exists because that happened.
variant delete-before-replacement delete-before-replacement delete-before-replacement &&
	expect_red "replacement must precede deletion" "$TMP/delete-before-replacement.sh" \
		'a failed replacement removed the previous protection'

variant unreadable-insert-not-reported unreadable-insert-not-reported unreadable-insert-not-reported &&
	expect_red "an unreadable insert confirmation must be reported" "$TMP/unreadable-insert-not-reported.sh" \
		'an unreadable confirmation allowed cleanup or went unreported'

variant unreadable-delete-not-reported unreadable-delete-not-reported unreadable-delete-not-reported &&
	expect_red "an unreadable cleanup read must be reported" "$TMP/unreadable-delete-not-reported.sh" \
		'an unreadable chain after cleanup lost protection or went unreported'

variant header-not-filtered header-not-filtered header-not-filtered &&
	expect_red "chain metadata must not become the first rule" "$TMP/header-not-filtered.sh" \
		'the accept churned while the guard was absent'

# Every arm named here must produce a verdict in this run: an arm whose anchor was
# lost prints nothing, and a silent arm used to look exactly like a passing one.
missing=0
while IFS= read -r label; do
	[ -n "$label" ] || continue
	grep -qxF "$label" "$TMP/ran.log" || {
		echo "FAIL: the arm '$label' produced no verdict"
		missing=$((missing + 1))
	}
done <<'ARMS'
a comment must not supply the port spec
the predicate must not be a substring test
0 must read as 'no DNS rule', not as a line number
the steady state must reject a copy that sits behind a DNS rule
the accept must be placed under the guard
a guard that ends the chain must get the accept appended
a healthy pass must clear the latch
a steady pass must clear the latch on its own branch
the hook must call the bypass on a healthy pass
a vanished rule must be reported
an accept below the DNS rules must be reported
an accept above the guard must be reported
a tagged rule with the wrong body must be replaced
a stale handle must not be used to delete
the inserted selector must be the one the symptom needs
the body check must be anchored
the duplicate must be removed
each insert cause must report
a silent failure must still carry a reason
a named port set must count as DNS
the latch sweep must run before the early return
a wrapped rule must be read as one rule
a foreign DNS rule above the guard must stop the rewrite
a removal failure must be reported under the DNS name
a DNS index that is always one must not read as steady
replacement must precede deletion
an unreadable insert confirmation must be reported
an unreadable cleanup read must be reported
chain metadata must not become the first rule
the consumer suite is green at the seam path
a comment must not hide a competitor
ARMS
if [ "$missing" -gt 0 ]; then
	echo "FAIL: $missing arm(s) never ran"
	fail=1
fi
if [ "$fail" -eq 0 ]; then
	printf 'INJECTION_ARMS: %s verdicts (including one green control)\n' "$arms"
	echo "ALL DNS INJECTIONS DETECTED"
else
	echo "RESULT: injections missed"
fi
exit "$fail"
