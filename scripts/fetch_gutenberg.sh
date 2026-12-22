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

mkdir -p "$DEST"

fetch_one() {
  local name="$1" url="$2" magic="$3"
  local out="$DEST/$name"
  if [ -s "$out" ] && [ "${FORCE:-}" != "1" ]; then
    echo "present, skipping: $out (FORCE=1 to re-download)"
    return 0
  fi
  echo "downloading $url"
  local tmp="$out.tmp.$$"
  curl -fSL --retry 3 --connect-timeout 20 -o "$tmp" "$url"
  if [ ! -s "$tmp" ]; then
    echo "error: empty download from $url" >&2
    rm -f "$tmp"
    return 1
  fi
  local head2
  head2="$(head -c 2 "$tmp" | od -An -tx1 | tr -d ' \n')"
  if [ "$magic" = "PK" ] && [ "$head2" != "504b" ]; then
    echo "error: $url did not return a zip/EPUB (magic $head2)" >&2
    rm -f "$tmp"
    return 1
  fi
  mv "$tmp" "$out"
  echo "saved: $out ($(wc -c < "$out" | tr -d ' ') bytes)"
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$out"
  fi
}

# Primary Gutenberg cache URLs for ID 11224 (verified live at authoring:
# pg11224.epub is application/epub+zip, pg11224.txt is text/plain).
fetch_one "pg${ID}.epub" "https://www.gutenberg.org/cache/epub/${ID}/pg${ID}.epub" "PK"
fetch_one "pg${ID}.txt" "https://www.gutenberg.org/cache/epub/${ID}/pg${ID}.txt" "text"

echo
echo "Done. Files are in $DEST (gitignored — never commit them)."
echo "TXT header/footer stripping is v1.1 ingestion (SPEC §7.3); v1 uses the EPUB."
