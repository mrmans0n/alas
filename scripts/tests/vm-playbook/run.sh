#!/usr/bin/env bash
# Runs the alas-host-dev script that .alas/vm/linux.yml installs in Linux VMs, with a fake
# swift, to pin when it rebuilds from scratch.
set -euo pipefail

repo_root="$(cd "$(dirname "$0")/../../.." && pwd)"
tmpdir="$(mktemp -d)"
trap 'rm -rf "$tmpdir"' EXIT

# The script is the copy task's `content: |` block; it ends at the first line indented less.
script="${tmpdir}/alas-host-dev"
awk '
  /dest: \/usr\/local\/bin\/alas-host-dev$/ { found = 1; next }
  found && !inside && /content: \|$/ { inside = 1; next }
  inside && /^$/ { print ""; next }
  inside && !/^          / { exit }
  inside { print substr($0, 11) }
' "${repo_root}/.alas/vm/linux.yml" > "$script"
grep -q 'usage: alas-host-dev' "$script" || { echo "alas-host-dev not found in linux.yml" >&2; exit 1; }

src="${tmpdir}/src"
mkdir -p "$src"
touch "${src}/Package.swift"
sed -i.bak \
  -e "s|^src=.*|src=${src}|" \
  -e "s|^swift=.*|swift=${tmpdir}/swift|" \
  "$script"

# Fails like a build cut short when .build/stale exists, like a compile error when asked to.
cat > "${tmpdir}/swift" <<SCRIPT
#!/bin/sh
echo call >> "${tmpdir}/calls"
pkg="\$3"
if [ -e "\$pkg/.build/stale" ]; then
  echo "clang: error: no such file or directory: '\$pkg/.build/out/ACPSessionManager.o'"
  exit 1
fi
if [ -e "${tmpdir}/compile-error" ]; then
  echo "error: cannot find 'x' in scope"
  exit 1
fi
mkdir -p "\$pkg/.build"
SCRIPT
chmod +x "${tmpdir}/swift"

export XDG_CACHE_HOME="${tmpdir}/cache"
pkg="${XDG_CACHE_HOME}/alas-host-dev"

# A build description naming a missing object: one clean retry.
mkdir -p "${pkg}/.build"
touch "${pkg}/.build/stale"
rm -f "${tmpdir}/calls"
sh "$script" --build > "${tmpdir}/stale.log" 2>&1 || { cat "${tmpdir}/stale.log" >&2; echo "stale build state did not recover" >&2; exit 1; }
[ "$(wc -l < "${tmpdir}/calls")" -eq 2 ] || { echo "expected two builds after stale state" >&2; exit 1; }
[ ! -e "${pkg}/.build/stale" ] || { echo "stale .build was kept" >&2; exit 1; }

# An ordinary compile error: fails at once and keeps .build.
touch "${tmpdir}/compile-error" "${pkg}/.build/keep"
rm -f "${tmpdir}/calls"
if sh "$script" --build > "${tmpdir}/error.log" 2>&1; then
  echo "a compile error did not fail alas-host-dev" >&2
  exit 1
fi
[ "$(wc -l < "${tmpdir}/calls")" -eq 1 ] || { echo "a compile error was retried" >&2; exit 1; }
[ -e "${pkg}/.build/keep" ] || { echo "a compile error deleted .build" >&2; exit 1; }

echo "vm playbook harness: ok"
