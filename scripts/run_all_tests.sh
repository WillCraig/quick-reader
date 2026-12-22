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

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
LOG_DIR="${TEST_LOG_DIR:-$ROOT/.build/acceptance-logs}"
mkdir -p "$LOG_DIR"
STAMP="$(date +%Y%m%d-%H%M%S)"
RUN_DIR="$LOG_DIR/run-$STAMP"
mkdir -p "$RUN_DIR"

NAMES=()
RESULTS=()
COUNTS=()
LOGS=()
FAILURES=0

extract_count() {
  local log="$1"
  local line
  # XCTest (swift test): last "Executed N tests, with M failures ..." line.
  line="$(grep -E 'Executed [0-9]+ tests?, with [0-9]+ failures?' "$log" 2>/dev/null | tail -1)"
  if [ -n "$line" ]; then
    echo "$line" | sed -E 's/^[[:space:]]*Executed ([0-9]+ tests?, with [0-9]+ failures?).*/\1/'
    return
  fi
  # Swift Testing (app tests): "Test run with N tests in M suites passed".
  line="$(grep -E 'Test run with [0-9]+ tests?' "$log" 2>/dev/null | tail -1)"
  if [ -n "$line" ]; then
    echo "$line" | sed -E 's/.*(Test run with [0-9]+ tests?).*/\1/'
    return
  fi
  echo "see log"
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

if [ "${REGENERATE_PROJECT:-}" = "1" ] && command -v xcodegen >/dev/null 2>&1; then
  echo "Running xcodegen generate (REGENERATE_PROJECT=1)..."
  (cd "$ROOT" && xcodegen generate)
fi

for pkg in RsvpEngine EpubKit PdfIngestion Acceptance; do
  run_suite "$pkg (swift test)" "$pkg" bash -c "cd '$ROOT/Packages/$pkg' && swift test"
done

if [ "${SKIP_APP:-}" = "1" ]; then
  echo "SKIP_APP=1: skipping the xcodebuild app suite."
else
  SIM_NAME="${SIM_NAME:-iPhone 17}"
  AVAILABLE="$(xcrun simctl list devices available 2>/dev/null || true)"
  if ! printf '%s\n' "$AVAILABLE" | grep -Eq "^[[:space:]]*${SIM_NAME}[[:space:]]*\("; then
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
      -derivedDataPath "$ROOT/.build/DerivedData-acceptance"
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
