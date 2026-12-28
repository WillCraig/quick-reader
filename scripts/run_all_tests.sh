#!/usr/bin/env bash
# Workstream G (SPEC §13/§14/§17): run every suite and report honestly.
#
#   1. swift test  — Packages/RsvpEngine, Packages/EpubKit,
#                    Packages/PdfIngestion, Packages/Acceptance
#   2. xcodebuild test — QuickReader app (QuickReaderTests) on an
#                    iPhone simulator: "iPhone 17" when installed,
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

extract_count() {
  local log="$1"
  local xctest_line="" swift_line="" xn=0 sn=0

  # XCTest (swift test): last "Executed N tests, with M failures ..." line.
  xctest_line="$("$GREP" -E 'Executed [0-9]+ tests?, with [0-9]+ failures?' "$log" 2>/dev/null | tail -1)"
  [ -n "$xctest_line" ] && xn="$(printf '%s' "$xctest_line" | sed -E 's/.*Executed ([0-9]+).*/\1/')"

  # Swift Testing (app tests): "Test run with N tests in M suites passed".
  # A log can contain BOTH (an empty XCTest run plus Swift Testing), so
  # report whichever tally is larger rather than the first match.
  swift_line="$("$GREP" -E 'Test run with [0-9]+ tests?' "$log" 2>/dev/null | tail -1)"
  [ -n "$swift_line" ] && sn="$(printf '%s' "$swift_line" | sed -E 's/.*Test run with ([0-9]+).*/\1/')"

  case "$xn" in (*[!0-9]*|"") xn=0 ;; esac
  case "$sn" in (*[!0-9]*|"") sn=0 ;; esac

  if [ "$sn" -gt "$xn" ]; then
    echo "$sn tests (Swift Testing)"
  elif [ "$xn" -gt 0 ]; then
    printf '%s' "$xctest_line" | sed -E 's/^[[:space:]]*Executed ([0-9]+ tests?, with [0-9]+ failures?).*/\1/'
  elif [ "$sn" -gt 0 ]; then
    echo "$sn tests (Swift Testing)"
  else
    echo "see log"
  fi
}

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
  SIM_NAME="${SIM_NAME:-iPhone 17}"
  AVAILABLE="$(xcrun simctl list devices available 2>/dev/null || true)"
  # Fixed-string match (issue #158): SIM_NAME must not be read as a regex.
  if ! printf '%s\n' "$AVAILABLE" | "$GREP" -Fq -- "$SIM_NAME ("; then
    FALLBACK="$(printf '%s\n' "$AVAILABLE" \
      | sed -n 's/^[[:space:]]*\(iPhone[^()]*\) ([0-9A-Fa-f-]*) .*/\1/p' \
      | head -1 | sed 's/[[:space:]]*$//')"
    if [ -n "$FALLBACK" ]; then
      echo "WARNING: simulator '$SIM_NAME' is not installed on this Mac;"
      echo "         falling back to '$FALLBACK'. Install iPhone 17 or set SIM_NAME."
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
