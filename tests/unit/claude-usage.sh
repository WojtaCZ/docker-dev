#!/usr/bin/env bash
# claude-usage: reading the /usage screen, and the status bar. Run: bash tests/run-unit.sh tests/unit/claude-usage.sh
set -uo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/scripts/claude-usage.sh"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export CLAUDE_USAGE_STATE="$T"
U="$T/claude-usage"; cp "$SRC" "$U"; chmod +x "$U"
fails=0
is()  { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "FAIL: $1: want [$2] got [$3]" >&2; fails=$((fails + 1)); fi; }
cols() { cut -f1,2 | tr '\t' '|'; }

# Claude Code 2.1.358, 2026-12-28: the bars contain U+2503, which was taken for the name
out="$("$U" parse <<'SCREEN'
  Total code changes:     0 lines added, 0 lines removed
  Current session · 2x
  ▌   ┃                   ▌                          1% used
  Resets 3:40pm (UTC) · 28m of 5h
  Current week (all models) · 2x
  ██████████        ┃     ▌                          20% used
  Resets Jan 1, 2027, 10pm (UTC) · day 3 of 7
SCREEN
)"
is "session" "Current session · 2x|1" "$(sed -n 1p <<< "$out" | cols)"
is "week" "Current week (all models) · 2x|20" "$(sed -n 2p <<< "$out" | cols)"
is "reset" "3:40pm (UTC) · 28m of 5h" "$(sed -n 1p <<< "$out" | cut -f3)"
is "a bar nobody has seen yet" "Current session|7" "$(printf 'Current session\n◆◇⣿ 7%% used\n' | "$U" parse | cols)"
is "name on the same line" "Session (5h)|60" "$(printf 'Session (5h): ██░ 40%% left\n' | "$U" parse | cols)"

is "bar while the first sample loads" "5h ... | week ..." "$(touch "$T/bar-try"; "$U" bar)"
is "bar when that failed" "5h ? | week ?" "$(echo oops > "$T/probe.err"; "$U" bar)"
printf '%s\nCurrent week (Opus)\t77\t-\n' "$out" > "$T/last.tsv"
is "bar" "5h 1% | week 20%" "$("$U" bar)"
is "the pace is known again" 0 "$("$U" pace | grep -c VERDICT=UNKNOWN)"
touch -d "-1 hour" "$T/last.tsv"; is "an old sample says so" "5h 1% | week 20% (60 min old)" "$("$U" bar)"
mkdir "$T/bin"; printf '#!/bin/sh\necho x >> "%s/probes"\nexit 1\n' "$T" > "$T/bin/tmux"; cp "$T/bin/tmux" "$T/bin/claude"; chmod +x "$T/bin/"*
export PATH="$T/bin:$PATH"; rm -f "$T/bar-try"
"$U" bar >/dev/null; sleep 1; n="$(wc -l < "$T/probes")"; is "a stale sample is refreshed" 1 "$([ "$n" -gt 0 ] && echo 1)"
"$U" bar >/dev/null; sleep 1; is "but not at every call" "$n" "$(wc -l < "$T/probes")"

[ "$fails" = 0 ] && echo "claude-usage: all passed" || exit 1
