#!/usr/bin/env bash
# Workstream G (SPEC §13/§14/§17): run every suite and report honestly.
#
#   1. swift test  — Packages/RsvpEngine, Packages/EpubKit,
#                    Packages/PdfIngestion, Packages/Acceptance
#   2. xcodebuild test — QuickReader app (QuickReaderTests and
#                    QuickReaderWidgetTests) on an iPhone simulator:
#                    "Will Standard iPhone 17 Pro Max" when installed,
#                    otherwise the first available iPhone simulator
#                    (loudly announced; override with SIM_NAME=...).
#
# Each suite tees to a log under .build/acceptance-logs/ (gitignored).
# The summary prints PASS/FAIL + test counts per suite and the script
# exits nonzero if ANY suite fails. Re-running is idempotent.
#
# Env knobs: SIM_NAME, TEST_LOG_DIR, REGENERATE_PROJECT=1 (run
# `xcodegen generate` first), SKIP_APP=1 (packages only, for slow hosts).
set -uo pipefail

# NOTE: on Will's Mac `grep` on PATH is a ripgrep-flavoured shim (bgrep)
# that rejects -E; use system grep for POSIX -E semantics when present.
if [ -x /usr/bin/grep ]; then GREP=/usr/bin/grep; else GREP=grep; fi

# XCTest summary lines, including the optional skipped-test clause:
#   Executed 47 tests, with 4 tests skipped and 0 failures
#   Executed 1 test, with 1 failure
XCTEST_LINE_RE='Executed [0-9]+ tests?, with ([0-9]+ tests? skipped and )?[0-9]+ failures?'

xctest_count_from_line() {
  printf '%s' "$1" | sed -E 's/.*Executed ([0-9]+).*/\1/'
}

xctest_failures_from_line() {
  printf '%s' "$1" | sed -E 's/.* ([0-9]+) failures? \(.*$/\1/'
}

xctest_skipped_from_line() {
  case "$1" in
    *skipped*) printf '%s' "$1" | sed -E 's/.* ([0-9]+) tests? skipped.*/\1/' ;;
    *) echo 0 ;;
  esac
}

format_xctest_counts() {
  local n="$1" skipped="$2" failures="$3"
  local tests_word="tests" skip_word="tests" fail_word="failures"
  [ "$n" -eq 1 ] && tests_word="test"
  [ "$skipped" -eq 1 ] && skip_word="test"
  [ "$failures" -eq 1 ] && fail_word="failure"
  if [ "$skipped" -gt 0 ]; then
    echo "$n $tests_word, with $skipped $skip_word skipped and $failures $fail_word"
  else
    echo "$n $tests_word, with $failures $fail_word"
  fi
}

format_xctest_line() {
  printf '%s\n' "$1" | sed -E 's/^[[:space:]]*Executed //; s/ \(.*$//'
}

# Executed lines that immediately follow a matching Test Suite passed/failed line.
xctest_lines_after_suite() {
  local log="$1" suite_re="$2"
  "$GREP" -A1 -E "$suite_re" "$log" 2>/dev/null | "$GREP" -E "$XCTEST_LINE_RE" || true
}

# Sum XCTest Executed lines. Empty 0-test wrappers are ignored when a real
# total is also present so mixed Swift Testing logs stay readable.
summarize_xctest_lines() {
  local lines="$1"
  local line n skipped failures
  local total=0 total_skipped=0 total_failures=0 nonzero=0 last_nonzero=""

  while IFS= read -r line; do
    [ -n "$line" ] || continue
    n="$(xctest_count_from_line "$line")"
    skipped="$(xctest_skipped_from_line "$line")"
    failures="$(xctest_failures_from_line "$line")"
    case "$n" in (*[!0-9]*|"") n=0 ;; esac
    case "$skipped" in (*[!0-9]*|"") skipped=0 ;; esac
    case "$failures" in (*[!0-9]*|"") failures=0 ;; esac
    if [ "$n" -gt 0 ]; then
      nonzero=$((nonzero + 1))
      last_nonzero="$line"
      total=$((total + n))
      total_skipped=$((total_skipped + skipped))
      total_failures=$((total_failures + failures))
    fi
  done <<EOF
$lines
EOF

  if [ "$nonzero" -eq 1 ]; then
    format_xctest_line "$last_nonzero"
    echo "$total"
  elif [ "$nonzero" -gt 1 ]; then
    format_xctest_counts "$total" "$total_skipped" "$total_failures"
    echo "$total"
  else
    echo ""
    echo 0
  fi
}

extract_count() {
  local log="$1"
  local xctest_lines="" xctest_summary="" xctest_fmt="" xn=0 sn=0
  local swift_lines="" swift_line="" n=0
  local max_line="" max_n=-1

  # XCTest: prefer the bundle total. `tail -1` is wrong once a log has
  # several suites, and the last per-suite line is often smaller than
  # `Test Suite 'All tests'` / `*.xctest`. If neither bundle marker is
  # present, the maximum Executed count is the safest remaining total:
  # a suite cannot exceed the bundle, and tail -1 can land on a short suite.
  xctest_lines="$(xctest_lines_after_suite "$log" "Test Suite 'All tests' (passed|failed)")"
  if [ -z "$xctest_lines" ]; then
    xctest_lines="$(xctest_lines_after_suite "$log" "Test Suite '[^']+\\.xctest' (passed|failed)")"
  fi
  if [ -n "$xctest_lines" ]; then
    xctest_summary="$(summarize_xctest_lines "$xctest_lines")"
    xctest_fmt="$(printf '%s\n' "$xctest_summary" | sed -n '1p')"
    xn="$(printf '%s\n' "$xctest_summary" | sed -n '2p')"
  else
    while IFS= read -r xctest_lines; do
      [ -n "$xctest_lines" ] || continue
      n="$(xctest_count_from_line "$xctest_lines")"
      case "$n" in (*[!0-9]*|"") n=0 ;; esac
      if [ "$n" -gt "$max_n" ]; then
        max_n="$n"
        max_line="$xctest_lines"
      fi
    done <<EOF
$("$GREP" -E "$XCTEST_LINE_RE" "$log" 2>/dev/null || true)
EOF
    if [ "$max_n" -gt 0 ]; then
      xctest_fmt="$(format_xctest_line "$max_line")"
      xn="$max_n"
    fi
  fi

  # Swift Testing: sum every non-empty "Test run with N tests" line so
  # QuickReaderTests and QuickReaderWidgetTests both count. Ignore
  # "Test run with 0 tests" so an empty trailing run cannot hide a real total.
  swift_lines="$("$GREP" -E 'Test run with [0-9]+ tests?' "$log" 2>/dev/null || true)"
  while IFS= read -r swift_line; do
    [ -n "$swift_line" ] || continue
    n="$(printf '%s' "$swift_line" | sed -E 's/.*Test run with ([0-9]+).*/\1/')"
    case "$n" in (*[!0-9]*|"") n=0 ;; esac
    if [ "$n" -gt 0 ]; then
      sn=$((sn + n))
    fi
  done <<EOF
$swift_lines
EOF

  case "$xn" in (*[!0-9]*|"") xn=0 ;; esac
  case "$sn" in (*[!0-9]*|"") sn=0 ;; esac

  if [ "$xn" -gt 0 ] && [ "$sn" -gt 0 ]; then
    echo "$xctest_fmt; $sn tests (Swift Testing)"
  elif [ "$xn" -gt 0 ]; then
    echo "$xctest_fmt"
  elif [ "$sn" -gt 0 ]; then
    echo "$sn tests (Swift Testing)"
  else
    echo "see log"
  fi
}

# Fixture checks source this file to reuse extract_count without running suites.
if [ "${BASH_SOURCE[0]}" != "$0" ]; then
  return 0
fi

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LOG_DIR="${TEST_LOG_DIR:-$ROOT/.build/acceptance-logs}"
# Setup failures must be loud (issue #158): without -e, an unchecked
# mkdir/mktemp would let the run continue into confusing downstream errors.
mkdir -p "$LOG_DIR" || { echo "ERROR: cannot create log directory: $LOG_DIR" >&2; exit 1; }
RUN_DIR="$(mktemp -d "$LOG_DIR/run-XXXXXX")" || { echo "ERROR: cannot create run directory under: $LOG_DIR" >&2; exit 1; }

NAMES=()
RESULTS=()
COUNTS=()
LOGS=()
FAILURES=0

run_suite() {
  local name="$1" log="$RUN_DIR/$2.log"
  shift 2
  echo "================================================================"
  echo "SUITE: $name"
  echo "LOG:   $log"
  echo "================================================================"
  "$@" 2>&1 | tee "$log"
  local rc=$?
  local count
  count="$(extract_count "$log")"
  NAMES+=("$name")
  COUNTS+=("$count")
  LOGS+=("$log")
  if [ "$rc" -eq 0 ]; then
    RESULTS+=("PASS")
    echo "PASS: $name ($count)"
  else
    RESULTS+=("FAIL (exit $rc)")
    FAILURES=$((FAILURES + 1))
    echo "FAIL: $name (exit $rc) — see $log"
  fi
}

if [ "${REGENERATE_PROJECT:-}" = "1" ]; then
  if ! command -v xcodegen >/dev/null 2>&1; then
    echo "ERROR: REGENERATE_PROJECT=1 but xcodegen was not found on PATH." >&2
    exit 1
  fi
  echo "Running xcodegen generate (REGENERATE_PROJECT=1)..."
  if ! (cd "$ROOT" && xcodegen generate); then
    echo "ERROR: xcodegen generate failed." >&2
    exit 1
  fi
fi

for pkg in RsvpEngine EpubKit PdfIngestion Acceptance; do
  run_suite "$pkg (swift test)" "$pkg" bash -c "cd '$ROOT/Packages/$pkg' && swift test"
done

if [ "${SKIP_APP:-}" = "1" ]; then
  echo "SKIP_APP=1: skipping the xcodebuild app suite."
else
  SIM_NAME="${SIM_NAME:-Will Standard iPhone 17 Pro Max}"
  AVAILABLE="$(xcrun simctl list devices available 2>/dev/null || true)"
  # Fixed-string match (issue #158): SIM_NAME must not be read as a regex.
  if ! printf '%s\n' "$AVAILABLE" | "$GREP" -Fq -- "$SIM_NAME ("; then
    FALLBACK="$(printf '%s\n' "$AVAILABLE" \
      | sed -n 's/^[[:space:]]*\([^()]*iPhone[^()]*\) ([0-9A-Fa-f-]*) .*/\1/p' \
      | head -1 | sed 's/[[:space:]]*$//')"
    if [ -n "$FALLBACK" ]; then
      echo "WARNING: simulator '$SIM_NAME' is not installed on this Mac;"
      echo "         falling back to '$FALLBACK'. Install Will Standard iPhone 17 Pro Max or set SIM_NAME."
      SIM_NAME="$FALLBACK"
    else
      echo "WARNING: no iPhone simulator available; app suite will fail."
    fi
  fi

  run_suite "QuickReader app (xcodebuild, $SIM_NAME)" "QuickReaderApp" \
    xcodebuild test \
      -project "$ROOT/QuickReader.xcodeproj" \
      -scheme QuickReader \
      -destination "platform=iOS Simulator,name=$SIM_NAME" \
      -derivedDataPath "$ROOT/.build/DerivedData-acceptance" \
      CODE_SIGNING_ALLOWED=NO
fi

echo
echo "================================================================"
echo "SUMMARY"
echo "================================================================"
for i in "${!NAMES[@]}"; do
  printf '%-28s %-14s %s\n' "${NAMES[$i]}" "${RESULTS[$i]}" "${COUNTS[$i]}"
  printf '%-28s %s\n' "" "${LOGS[$i]}"
done
echo "Logs: $RUN_DIR"

if [ "$FAILURES" -ne 0 ]; then
  echo "RESULT: FAIL ($FAILURES suite(s) failed)"
  exit 1
fi
echo "RESULT: PASS (all suites)"
