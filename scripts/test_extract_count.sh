#!/usr/bin/env bash
# Fixture check for extract_count in run_all_tests.sh.
# Proves the summary uses XCTest bundle totals and sums Swift Testing runs.
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
# shellcheck source=scripts/run_all_tests.sh
source "$ROOT/scripts/run_all_tests.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/extract-count.XXXXXX")" || {
  echo "ERROR: cannot create temp dir" >&2
  exit 1
}
trap 'rm -rf "$TMP"' EXIT

FAILURES=0

assert_count() {
  local name="$1" log="$2" expected="$3"
  local actual
  actual="$(extract_count "$log")"
  if [ "$actual" = "$expected" ]; then
    echo "PASS: $name"
  else
    echo "FAIL: $name"
    echo "  expected: $expected"
    echo "  actual:   $actual"
    FAILURES=$((FAILURES + 1))
  fi
}

# Multiple XCTest suites; last per-suite line is not the bundle total.
# All tests includes skipped tests, which the old regex ignored.
cat > "$TMP/multi-xctest-skipped.log" <<'EOF'
Test Suite 'PdfIngestionTests' passed at 2026-12-28 21:21:32.595.
	 Executed 35 tests, with 3 tests skipped and 0 failures (0 unexpected) in 38.763 (38.766) seconds
Test Suite 'PdfOptionValidationTests' passed at 2026-12-28 21:21:32.597.
	 Executed 11 tests, with 0 failures (0 unexpected) in 0.002 (0.002) seconds
Test Suite 'TuringLocalFixtureTests' passed at 2026-12-28 21:21:32.598.
	 Executed 1 test, with 1 test skipped and 0 failures (0 unexpected) in 0.000 (0.000) seconds
Test Suite 'PdfIngestionTests.xctest' passed at 2026-12-28 21:21:32.598.
	 Executed 47 tests, with 4 tests skipped and 0 failures (0 unexpected) in 38.765 (38.769) seconds
Test Suite 'All tests' passed at 2026-12-28 21:21:32.598.
	 Executed 47 tests, with 4 tests skipped and 0 failures (0 unexpected) in 38.765 (38.771) seconds
✔ Test run with 0 tests in 0 suites passed after 0.001 seconds.
EOF
assert_count "XCTest All tests total with skipped suites" \
  "$TMP/multi-xctest-skipped.log" \
  "47 tests, with 4 tests skipped and 0 failures"

# Last matching non-skipped per-suite line is 2; bundle total is 28.
cat > "$TMP/acceptance-shape.log" <<'EOF'
Test Suite 'SentencePeekTests' passed at 2026-12-28 21:21:56.547.
	 Executed 6 tests, with 0 failures (0 unexpected) in 0.001 (0.001) seconds
Test Suite 'TextAcceptanceTests' passed at 2026-12-28 21:21:56.549.
	 Executed 2 tests, with 0 failures (0 unexpected) in 0.001 (0.001) seconds
Test Suite 'AcceptanceTests.xctest' passed at 2026-12-28 21:21:56.549.
	 Executed 28 tests, with 1 test skipped and 0 failures (0 unexpected) in 3.878 (3.880) seconds
Test Suite 'All tests' passed at 2026-12-28 21:21:56.549.
	 Executed 28 tests, with 1 test skipped and 0 failures (0 unexpected) in 3.878 (3.881) seconds
EOF
assert_count "XCTest All tests total beats last per-suite line" \
  "$TMP/acceptance-shape.log" \
  "28 tests, with 1 test skipped and 0 failures"

# All tests is present, but a later per-suite line would fool tail -1.
cat > "$TMP/all-tests-not-last.log" <<'EOF'
Test Suite 'All tests' passed at 2026-12-28 21:20:16.963.
	 Executed 131 tests, with 0 failures (0 unexpected) in 0.019 (0.026) seconds
Test Suite 'TokenizerTests' passed at 2026-12-28 21:20:16.963.
	 Executed 54 tests, with 0 failures (0 unexpected) in 0.009 (0.012) seconds
EOF
assert_count "prefer All tests even when it is not the last Executed line" \
  "$TMP/all-tests-not-last.log" \
  "131 tests, with 0 failures"

# No All tests; use the .xctest bundle total.
cat > "$TMP/xctest-bundle-only.log" <<'EOF'
Test Suite 'TokenizerTests' passed at 2026-12-28 21:20:16.963.
	 Executed 54 tests, with 0 failures (0 unexpected) in 0.009 (0.012) seconds
Test Suite 'RsvpEngineTests.xctest' passed at 2026-12-28 21:20:16.963.
	 Executed 131 tests, with 0 failures (0 unexpected) in 0.019 (0.025) seconds
Test Suite 'ChunkAndCursorTests' passed at 2026-12-28 21:20:17.000.
	 Executed 12 tests, with 0 failures (0 unexpected) in 0.002 (0.002) seconds
EOF
assert_count "prefer .xctest bundle total when All tests is absent" \
  "$TMP/xctest-bundle-only.log" \
  "131 tests, with 0 failures"

# Neither All tests nor .xctest: maximum Executed count, not tail -1.
cat > "$TMP/max-fallback.log" <<'EOF'
Test Suite 'TokenizerTests' passed at 2026-12-28 21:20:16.963.
	 Executed 54 tests, with 0 failures (0 unexpected) in 0.009 (0.012) seconds
Test Suite 'ChunkAndCursorTests' passed at 2026-12-28 21:20:17.000.
	 Executed 12 tests, with 0 failures (0 unexpected) in 0.002 (0.002) seconds
EOF
assert_count "max Executed count fallback when no bundle total exists" \
  "$TMP/max-fallback.log" \
  "54 tests, with 0 failures"

# Two Swift Testing targets plus empty XCTest wrappers and a 0-test run.
cat > "$TMP/two-swift-testing.log" <<'EOF'
Test Suite 'All tests' started at 2026-12-28 21:22:36.659.
Test Suite 'All tests' passed at 2026-12-28 21:22:36.659.
	 Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.001) seconds
✔ Test run with 357 tests in 73 suites passed after 2.922 seconds.
Test Suite 'All tests' started at 2026-12-28 21:22:40.613.
Test Suite 'All tests' passed at 2026-12-28 21:22:40.613.
	 Executed 0 tests, with 0 failures (0 unexpected) in 0.000 (0.001) seconds
✔ Test run with 7 tests in 1 suite passed after 0.016 seconds.
✔ Test run with 0 tests in 0 suites passed after 0.001 seconds.
EOF
assert_count "sum Swift Testing totals and ignore empty runs" \
  "$TMP/two-swift-testing.log" \
  "364 tests (Swift Testing)"

# A log with both a real XCTest total and Swift Testing totals reports both.
cat > "$TMP/mixed-frameworks.log" <<'EOF'
Test Suite 'All tests' passed at 2026-12-28 21:20:16.963.
	 Executed 12 tests, with 0 failures (0 unexpected) in 0.019 (0.026) seconds
✔ Test run with 5 tests in 1 suite passed after 0.010 seconds.
✔ Test run with 3 tests in 1 suite passed after 0.004 seconds.
EOF
assert_count "report XCTest and Swift Testing totals together" \
  "$TMP/mixed-frameworks.log" \
  "12 tests, with 0 failures; 8 tests (Swift Testing)"

# Singular XCTest wording still formats.
cat > "$TMP/singular-xctest.log" <<'EOF'
Test Suite 'All tests' failed at 2026-12-28 21:20:16.963.
	 Executed 1 test, with 1 failure (0 unexpected) in 0.001 (0.001) seconds
EOF
assert_count "singular XCTest failure line" \
  "$TMP/singular-xctest.log" \
  "1 test, with 1 failure"

cat > "$TMP/empty.log" <<'EOF'
no test summary here
EOF
assert_count "missing totals fall back to see log" \
  "$TMP/empty.log" \
  "see log"

if [ "$FAILURES" -ne 0 ]; then
  echo "RESULT: FAIL ($FAILURES fixture(s) failed)"
  exit 1
fi
echo "RESULT: PASS (all extract_count fixtures)"
