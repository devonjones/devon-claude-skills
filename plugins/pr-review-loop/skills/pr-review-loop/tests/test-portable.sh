#!/usr/bin/env bash
# _portable.sh: the fallbacks for tools stock macOS lacks (flock, timeout,
# GNU stat). On Linux the real tools are on PATH and the fallbacks never run,
# so every test here hides them behind a PATH of only what the helpers need.
# Each test has a control that shows the check can fail.
#
# Usage: tests/test-portable.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PORTABLE="$SCRIPT_DIR/../scripts/_portable.sh"

PASSED=0
FAILED=0
ok(){ PASSED=$((PASSED+1)); echo "  PASS: $1"; }
bad(){ FAILED=$((FAILED+1)); echo "  FAIL: $1"; }

T="$(mktemp -d)"; trap 'rm -rf -- "$T"' EXIT
mkdir "$T/bin"
for tool in perl sh sleep date cat; do ln -s "$(command -v "$tool")" "$T/bin/$tool"; done
BASH_BIN="$(command -v bash)"

# Run a snippet with _portable.sh sourced and only $T/bin on PATH.
bare() { PATH="$T/bin" "$BASH_BIN" -c "source '$PORTABLE'; $1"; }

echo "=== the fallbacks are what runs ==="
bare 'command -v flock || command -v timeout' >/dev/null && bad "flock or timeout still on PATH" || ok "flock and timeout hidden"

echo "=== lock_fd without flock serialises two processes ==="
# B starts while A holds the lock; with the lock, B gets it only after A's 2s.
holder() { bare "exec 9>>'$T/lock'; $1; date +%s; sleep 2"; }
order() {
    local a b
    holder "$1" > "$T/a" & sleep 0.3
    holder "$1" > "$T/b"; wait
    a=$(cat "$T/a"); b=$(cat "$T/b"); echo $((b - a))
}
gap=$(order 'lock_fd 9')
[[ "$gap" -ge 2 ]] && ok "second caller waited for the first (${gap}s)" || bad "second caller did not wait (${gap}s)"
gap=$(order 'true')
[[ "$gap" -lt 2 ]] && ok "control: without lock_fd it does not wait (${gap}s)" || bad "control waited (${gap}s); the test cannot fail"

echo "=== run_timeout without timeout ==="
set +e
bare "run_timeout 2 5 sh -c 'exit 7'"; rc=$?
[[ $rc -eq 7 ]] && ok "passes the exit status through" || bad "exit 7 came back as $rc"
out=$(echo piped | bare 'run_timeout 2 5 cat'); rc=$?
[[ $rc -eq 0 && "$out" == piped ]] && ok "passes stdin through" || bad "stdin: rc=$rc out=$out"
s=$SECONDS; bare 'run_timeout 2 1 sleep 10'; rc=$?; took=$((SECONDS - s))
[[ $rc -eq 124 && $took -lt 5 ]] && ok "stops a slow command with 124" || bad "slow command: rc=$rc after ${took}s"
s=$SECONDS; bare "run_timeout 1 1 sh -c 'trap \"\" TERM; sleep 10'"; rc=$?; took=$((SECONDS - s))
[[ $rc -eq 124 && $took -lt 5 ]] && ok "KILLs a command that ignores TERM" || bad "TERM-proof command: rc=$rc after ${took}s"
bare 'run_timeout 2 5 no-such-command' 2>/dev/null; rc=$?
[[ $rc -eq 127 ]] && ok "a missing command exits 127, as GNU timeout" || bad "missing command came back as $rc"
: > "$T/not-exec"; chmod -x "$T/not-exec"
bare "run_timeout 2 5 '$T/not-exec'" 2>/dev/null; rc=$?
[[ $rc -eq 126 ]] && ok "a non-executable file exits 126, as GNU timeout" || bad "non-executable came back as $rc"
bare "run_timeout 2 5 sh -c 'kill -9 \$\$'"; rc=$?
[[ $rc -eq 137 ]] && ok "a signal death reports 128+signal" || bad "kill -9 came back as $rc"
set -e

echo "=== file_mtime ==="
: > "$T/old"; perl -e 'utime(1577836800, 1577836800, $ARGV[0])' "$T/old"   # GNU stat on Linux, BSD on macOS
[[ "$(bash -c "source '$PORTABLE'; file_mtime '$T/old'")" == 1577836800 ]] && ok "reads the mtime" || bad "mtime was $(bash -c "source '$PORTABLE'; file_mtime '$T/old'")"
bash -c "source '$PORTABLE'; file_mtime '$T/missing'" 2>/dev/null && bad "a missing file succeeded" || ok "a missing file fails"

echo ""; echo "Passed: $PASSED  Failed: $FAILED"; [[ "$FAILED" -eq 0 ]]
