#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/alas-update-cask.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/Casks"

(
  cd "$WORK"
  VERSION=9.8.7 \
  SHA_ARM="$(printf 'a%.0s' {1..64})" \
  SHA_INTEL="$(printf 'b%.0s' {1..64})" \
  SHA_HOST_ARM="$(printf 'c%.0s' {1..64})" \
  SHA_HOST_INTEL="$(printf 'd%.0s' {1..64})" \
    python3 "$ROOT/.github/workflows/update-cask.py"
)

for cask in alas alas-host; do
  file="$WORK/Casks/$cask.rb"
  test -s "$file"
  test "$(grep -Fxc '  depends_on macos: :sequoia' "$file")" = 1
  ! grep -Fq 'depends_on macos: :sonoma' "$file"
  grep -Fq 'version "9.8.7"' "$file"
done

printf 'update-cask macOS minimum: ok\n'
