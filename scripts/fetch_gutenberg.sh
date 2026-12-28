#!/usr/bin/env bash
# Fetch SPEC §13 fixture 1 — Mill, "Utilitarianism" (Project Gutenberg
# #11224, public domain) — as EPUB + TXT into FixturesLocal/.
#
# LEGAL/CLEANLINESS RULES:
#  - Downloads land in Packages/Acceptance/FixturesLocal/, which is
#    gitignored by the .gitignore inside that directory. Real book bytes
#    NEVER enter git. Do not copy them elsewhere in the repo.
#  - This script only fetches; it never modifies tracked files.
#
# Usage: scripts/fetch_gutenberg.sh [dest-dir]
#        FORCE=1 scripts/fetch_gutenberg.sh   # re-download even if present
#        GUTENBERG_ID=11224                    # override (default verified)
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
DEST="${1:-${FIXTURES_LOCAL:-$REPO_ROOT/Packages/Acceptance/FixturesLocal}}"
ID="${GUTENBERG_ID:-11224}"

# Pinned SHA-256 for the default ID 11224. Verified 2026-12-28 against
# the exact cache URLs used below. If upstream legitimately changes,
# update these constants to the new hashes (compute with
# `shasum -a 256 <file>`).
EXPECTED_EPUB_11224="4dfeaaa049754eb11800b36e208bde6c3d371a034b7a8e226947668207dc5f65"
EXPECTED_TXT_11224="2b2e413b8df7d42790546a6c636802f10da3ee472cc94a85d3e12204b6385241"

# Backstop cleanup: fetch_one() records its temp path here (a global,
# because `tmp` is a function-local) and clears it after a successful
# mv. The EXIT trap removes any leftover temp file if the script exits
# unexpectedly under `set -e`. Explicit per-step cleanup below is the
# primary mechanism; this trap is belt-and-suspenders.
CURRENT_TMP=""
cleanup_tmp() {
  if [ -n "${CURRENT_TMP:-}" ]; then
    rm -f "$CURRENT_TMP"
  fi
}
trap cleanup_tmp EXIT

# Print the SHA-256 hex digest of "$1". Prefers `shasum -a 256`, falls
# back to `sha256sum`. Returns nonzero if neither tool is available.
sha256_of() {
  local file="$1"
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$file" | awk '{print $1}'
  elif command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$file" | awk '{print $1}'
  else
    return 1
  fi
}

mkdir -p "$DEST"

fetch_one() {
  local name="$1" url="$2" magic="$3" expected="${4:-}"
  local out="$DEST/$name"
  if [ -s "$out" ] && [ "${FORCE:-}" != "1" ]; then
    # Skipping must not silently accept a corrupted/changed file for
    # the pinned ID: verify the existing file too.
    if [ -n "$expected" ]; then
      local existing_actual
      if ! existing_actual="$(sha256_of "$out")"; then
        echo "error: cannot verify $out: neither shasum nor sha256sum found; install one (e.g. via Homebrew/coreutils) and retry" >&2
        return 1
      fi
      if [ "$existing_actual" != "$expected" ]; then
        echo "error: checksum mismatch for existing file $out" >&2
        echo "  expected (pinned): $expected" >&2
        echo "  actual:            $existing_actual" >&2
        echo "The file may be corrupted or upstream may have changed. Re-download with FORCE=1 scripts/fetch_gutenberg.sh, or if upstream legitimately changed, update the EXPECTED_*_11224 constants at the top of scripts/fetch_gutenberg.sh." >&2
        return 1
      fi
      echo "present, skipping: $out (FORCE=1 to re-download) [checksum verified: $existing_actual]"
    else
      local existing_unpinned
      if existing_unpinned="$(sha256_of "$out")"; then
        echo "present, skipping: $out (FORCE=1 to re-download)"
        echo "warning: unpinned download (GUTENBERG_ID=$ID); sha256: $existing_unpinned" >&2
      else
        echo "present, skipping: $out (FORCE=1 to re-download)"
        echo "warning: unpinned download (GUTENBERG_ID=$ID); cannot compute sha256 (no shasum/sha256sum found)" >&2
      fi
    fi
    return 0
  fi
  echo "downloading $url"
  local tmp="$out.tmp.$$"
  CURRENT_TMP="$tmp"
  if ! curl -fSL --retry 3 --connect-timeout 20 -o "$tmp" "$url"; then
    echo "error: download failed from $url" >&2
    rm -f "$tmp"
    CURRENT_TMP=""
    return 1
  fi
  if [ ! -s "$tmp" ]; then
    echo "error: empty download from $url" >&2
    rm -f "$tmp"
    CURRENT_TMP=""
    return 1
  fi
  local head2
  if ! head2="$(head -c 2 "$tmp" | od -An -tx1 | tr -d ' \n')"; then
    echo "error: could not inspect download from $url" >&2
    rm -f "$tmp"
    CURRENT_TMP=""
    return 1
  fi
  if [ "$magic" = "PK" ] && [ "$head2" != "504b" ]; then
    echo "error: $url did not return a zip/EPUB (magic $head2)" >&2
    rm -f "$tmp"
    CURRENT_TMP=""
    return 1
  fi
  if [ -n "$expected" ]; then
    local actual
    if ! actual="$(sha256_of "$tmp")"; then
      echo "error: cannot verify download from $url: neither shasum nor sha256sum found; install one (e.g. via Homebrew/coreutils) and retry" >&2
      rm -f "$tmp"
      CURRENT_TMP=""
      return 1
    fi
    if [ "$actual" != "$expected" ]; then
      echo "error: checksum mismatch for $url" >&2
      echo "  expected (pinned): $expected" >&2
      echo "  actual:            $actual" >&2
      echo "If upstream legitimately changed, update the EXPECTED_*_11224 constants at the top of scripts/fetch_gutenberg.sh to the new hash." >&2
      rm -f "$tmp"
      CURRENT_TMP=""
      return 1
    fi
    echo "checksum verified: $actual"
  else
    local unpinned_actual
    if unpinned_actual="$(sha256_of "$tmp")"; then
      echo "warning: unpinned download (GUTENBERG_ID=$ID); sha256: $unpinned_actual" >&2
    else
      echo "warning: unpinned download (GUTENBERG_ID=$ID); cannot compute sha256 (no shasum/sha256sum found)" >&2
    fi
  fi
  if ! mv "$tmp" "$out"; then
    echo "error: could not save $tmp to $out" >&2
    rm -f "$tmp"
    CURRENT_TMP=""
    return 1
  fi
  CURRENT_TMP=""
  echo "saved: $out ($(wc -c < "$out" | tr -d ' ') bytes)"
}

# Primary Gutenberg cache URLs for ID 11224 (verified live at authoring:
# pg11224.epub is application/epub+zip, pg11224.txt is text/plain).
EPUB_EXPECTED=""
TXT_EXPECTED=""
if [ "$ID" = "11224" ]; then
  EPUB_EXPECTED="$EXPECTED_EPUB_11224"
  TXT_EXPECTED="$EXPECTED_TXT_11224"
fi
fetch_one "pg${ID}.epub" "https://www.gutenberg.org/cache/epub/${ID}/pg${ID}.epub" "PK" "$EPUB_EXPECTED"
fetch_one "pg${ID}.txt" "https://www.gutenberg.org/cache/epub/${ID}/pg${ID}.txt" "text" "$TXT_EXPECTED"

trap - EXIT
CURRENT_TMP=""
echo
echo "Done. Files are in $DEST (gitignored — never commit them)."
echo "TXT header/footer stripping is v1.1 ingestion (SPEC §7.3); v1 uses the EPUB."
