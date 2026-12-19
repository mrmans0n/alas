#!/usr/bin/env bash
set -euo pipefail
. "$(dirname "$0")/lib.sh"
trap teardown_sandbox EXIT

setup_sandbox

# Spin up a SECOND worktree against the same fake submodule but its own
# .build dir. Both will compute the same fingerprint.
SRCROOT2="${SANDBOX}/srcroot2"
mkdir -p "${SRCROOT2}/.build"
ln -s "${SRCROOT}/ThirdParty" "${SRCROOT2}/ThirdParty"
cp "${SRCROOT}/mise.toml" "${SRCROOT2}/mise.toml"

# Slow the stub down so the race is observable.
run_slow() {
  local srcroot="$1"
  env -i HOME="${SANDBOX}/home" PATH="${PATH}" \
    SRCROOT="${srcroot}" ALAS_ZIG_BIN="${STUB_ZIG}" \
    ALAS_GHOSTTY_CACHE_DIR="${CACHE_DIR}" \
    STUB_ZIG_INVOCATION_LOG="${STUB_LOG}" \
    STUB_ZIG_SLEEP=2 \
    "${BUILD_SCRIPT}"
}

run_slow "${SRCROOT}" &
pid1=$!
sleep 0.2  # let pid1 acquire the lock
run_slow "${SRCROOT2}" &
pid2=$!
wait "${pid1}"
wait "${pid2}"

assert_eq "$(stub_invocations)" "1" "exactly one zig invocation under concurrency"

arch="$(uname -m)"
fp="$(ls "${CACHE_DIR}/${arch}")"
# Expect exactly one entry (the published one). No lock dir, no staging dirs.
[ "$(echo "${fp}" | wc -l | tr -d ' ')" = "1" ] || fail "expected one cache entry"
assert_not_exists "${CACHE_DIR}/${arch}/${fp}.lock"
[ -z "$(find "${CACHE_DIR}/${arch}" -maxdepth 1 -name "${fp}.tmp.*" -print -quit)" ] \
  || fail "leftover staging dir"

# Both worktrees have populated artifacts.
assert_dir_exists "${SRCROOT}/.build/ghostty/GhosttyKit.xcframework"
assert_dir_exists "${SRCROOT2}/.build/ghostty/GhosttyKit.xcframework"

# Force publication between a contender's failed mkdir and its lock-dir check.
# The real mkdir sees EEXIST, but the winner has released the lock by the time
# the caller observes it. Reuse the published artifacts instead of rebuilding.
entry="${CACHE_DIR}/${arch}/${fp}"
mv "${entry}" "${SANDBOX}/pending-entry"
mkdir "${entry}.lock" "${SANDBOX}/bin" "${SANDBOX}/srcroot3"
ln -s "${SRCROOT}/ThirdParty" "${SANDBOX}/srcroot3/ThirdParty"
cp "${SRCROOT}/mise.toml" "${SANDBOX}/srcroot3/mise.toml"
cat > "${SANDBOX}/bin/mkdir" <<'EOF'
#!/usr/bin/env bash
if [ "$#" -eq 1 ] && [ "$1" = "${HANDOFF_ENTRY}.lock" ] \
   && [ ! -e "${HANDOFF_DONE}" ]; then
  /bin/mkdir "$@" 2>/dev/null
  rc=$?
  [ "${rc}" -ne 0 ] || exit 99
  /bin/mv "${HANDOFF_PENDING}" "${HANDOFF_ENTRY}" || exit 98
  /bin/rmdir "$1" || exit 97
  : > "${HANDOFF_DONE}"
  exit "${rc}"
fi
exec /bin/mkdir "$@"
EOF
chmod +x "${SANDBOX}/bin/mkdir"
env -i HOME="${SANDBOX}/home" PATH="${SANDBOX}/bin:${PATH}" \
  SRCROOT="${SANDBOX}/srcroot3" ALAS_ZIG_BIN="${STUB_ZIG}" \
  ALAS_GHOSTTY_CACHE_DIR="${CACHE_DIR}" \
  STUB_ZIG_INVOCATION_LOG="${STUB_LOG}" \
  HANDOFF_ENTRY="${entry}" HANDOFF_PENDING="${SANDBOX}/pending-entry" \
  HANDOFF_DONE="${SANDBOX}/handoff-done" "${BUILD_SCRIPT}"
assert_file_exists "${SANDBOX}/handoff-done"
assert_eq "$(stub_invocations)" "1" "released lock still reuses the winner's artifacts"
assert_dir_exists "${SANDBOX}/srcroot3/.build/ghostty/GhosttyKit.xcframework"
assert_not_exists "${entry}.lock"
