#!/usr/bin/env bash
# `mcu test` must not pass a board that says nothing, also when it runs without a terminal.
# Runs inside a container with jq, socat and picocom: bash tests/run-unit.sh tests/unit/mcu-test.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
MCU="${MCU:-$ROOT/embedded/run-profile-task.sh}"
T="$(mktemp -d)"; trap 'kill $(jobs -p) 2>/dev/null; rm -rf "$T"' EXIT
cd "$T" || exit 1
fails=0
# expect <name> <rc> <text> <profile json> : run `mcu test` like land's bench does
expect() {
    local out rc
    rm -f flashed; printf '%s\n' "$4" > .mcu-profile.json
    out="$(bash "$MCU" test < /dev/null 2>&1)"; rc=$?
    if [ "$rc" = "$2" ] && grep -qF -- "$3" <<< "$out"; then echo "  ok  $1"
    else echo "FAIL: $1: rc=$rc (want $2), want text [$3], got: $out" >&2; fails=$((fails + 1)); fi
}
p() { jq -n --arg s "$1" --arg f "${3:-touch flashed}" --argjson t "$2" '{core:"cortex-m4",testTimeout:2,flash:$f,serial:$s} + $t'; }

expect "no testPass: refused" 1 "no testPass" "$(p 'echo hi' '{"testFail":"PANIC"}')"
[ ! -e flashed ] && echo "  ok  and nothing was flashed" || { echo "FAIL: flashed without testPass" >&2; fails=$((fails + 1)); }
expect "expected output passes" 0 "PASS" "$(p 'echo SELFTEST OK' '{"testPass":"SELFTEST OK","testFail":"PANIC"}')"
expect "silence fails" 1 "never matched" "$(p 'sleep 5' '{"testPass":"SELFTEST OK","testFail":"PANIC"}')"
expect "missing port fails" 1 "never matched" "$(p 'cat /dev/nope' '{"testPass":"SELFTEST OK"}')"
expect "testFail wins over testPass" 1 "matched testFail" "$(p 'echo SELFTEST OK; echo PANIC' '{"testPass":"SELFTEST OK","testFail":"PANIC"}')"
expect "failed flash fails" 1 "flashing" "$(p 'echo SELFTEST OK' '{"testPass":"SELFTEST OK"}' false)"

if command -v socat >/dev/null && command -v picocom >/dev/null; then
    socat pty,raw,echo=0,link="$T/a" pty,raw,echo=0,link="$T/b" & sleep 0.5
    ( while sleep 0.2; do echo "SELFTEST OK" > "$T/b"; done ) 2>/dev/null &
    for f in "$ROOT"/embedded/profiles/*.json; do
        serial="$(jq -r .serial "$f")"
        expect "$(basename "$f") reads the port without a terminal" 0 "PASS" "$(p "$serial" "{\"PORT\":\"$T/a\",\"testPass\":\"SELFTEST OK\"}")"
    done
else echo "  skip  picocom over a pty (socat or picocom missing)"; fi

[ "$fails" = 0 ] || { echo "$fails failure(s)" >&2; exit 1; }
echo "mcu-test: all passed"
