#!/usr/bin/env bash
# dev-agents and agent-feed. Run: bash tests/run-unit.sh tests/unit/dev-agents.sh
set -uo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
T="$(mktemp -d)"; export TMUX_TMPDIR="$T" HOME="$T/home" LAND_STATE="$T/state"; unset TMUX
trap 'tmux kill-server 2>/dev/null; rm -rf "$T"' EXIT
fails=0
is()  { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "FAIL: $1: want [$2] got [$3]" >&2; fails=$((fails + 1)); fi; }
has() { if grep -qF -- "$2" <<< "$3"; then echo "  ok  $1"; else echo "FAIL: $1: [$2] not in [$3]" >&2; fails=$((fails + 1)); fi; }

mkdir -p "$T/bin" "$T/my proj/sub" "$T/two"; git init -q "$T/my proj"
cp "$ROOT/scripts/dev-agents.sh" "$T/bin/dev-agents"; cp "$ROOT/scripts/agent-feed.py" "$T/bin/agent-feed"
chmod +x "$T/bin/"*; export PATH="$T/bin:$PATH" SHELL=/bin/bash

key="$(printf %s "$T/my proj" | sed 's/[^A-Za-z0-9]/-/g')"
sub="$HOME/.claude/projects/$key/s1/subagents"; mkdir -p "$sub" "$LAND_STATE/live"
echo '{"agentType":"checker"}' > "$sub/agent-abcdef123456.meta.json"
printf '%s\n' '{"type":"user","message":{"content":"hidden prompt"}}' \
    '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"Bash","input":{"command":"make\u001b[2Jtest"}}]}}' \
    '{"type":"assistant","message":{"content":[{"type":"text","text":"VERDICT: PASS abc"}]}}' \
    '{"type":"assistant","message":{"content":[{"type":"tool_use","name":"SubagentHandback","input":{"message":"handed back\nVERDICT: FAIL def"}}]}}' 'not json' > "$sub/agent-abcdef123456.jsonl"
out="$(agent-feed agents "$T/my proj" --once)"
has "names the agent" "checker abcdef12" "$out"; has "shows its commands" "> Bash: make" "$out"; has "shows the verdict" "VERDICT: PASS" "$out"; has "shows a handed-back report" "VERDICT: FAIL def" "$out"
is "prompt not shown" 0 "$(grep -c 'hidden' <<< "$out")"; is "terminal codes stripped" 0 "$(grep -c $'\033\[2J' <<< "$out")"
has "reads a stream" "VERDICT: PASS" "$(agent-feed stream < "$sub/agent-abcdef123456.jsonl")"
echo "mine" > "$LAND_STATE/live/my proj.log"; echo "other" > "$LAND_STATE/live/two.log"; echo "alien" > "$LAND_STATE/live/alien.log"
out="$(agent-feed checks "$T/my proj" --once)"; has "own repo's checks" mine "$out"; is "not another repo's" 0 "$(grep -c other <<< "$out")"
out="$(agent-feed checks "$T" --once)"; has "a parent folder shows its repos" other "$out"; is "but no foreign repo" 0 "$(grep -c alien <<< "$out")"

export DEV_AGENTS_DETACHED=1 DEV_AGENTS_CMD='echo chat-here $DEV_ROLE' DEV_AGENTS_WORKER='echo worker-here role=$DEV_ROLE queue=$DEV_QUEUE root=$DEV_QUEUE_ROOT' DEV_QUEUE=1
dev-agents "$T/my proj/sub"; sleep 2
is "four panes" 4 "$(tmux list-panes -t agents | wc -l)"
is "panes are labelled" "CHAT WORKER CHECKER CHECKS" "$(tmux list-panes -t agents -F '#{@role}' | sed 's/[: ].*//' | paste -sd' ')"
is "opens at the repo root" "$T/my proj" "$(tmux display -p -t agents '#{@dir}')"
has "chat pane knows its role" "chat-here chat" "$(tmux capture-pane -p -t agents.0)"
has "worker pane does not have it" "worker-here role= queue= root=$T/my" "$(tmux capture-pane -p -J -t agents.1)"
has "the bar shows tasks and usage" "claude-usage bar" "$(tmux show-options -v -t agents status-right)"
has "agent pane is live" "checker abcdef12" "$(tmux capture-pane -p -t agents.2)"
has "checks pane is live" "Checks" "$(tmux capture-pane -p -t agents.3)"
echo "new output" >> "$LAND_STATE/live/my proj.log"; sleep 2
has "checks pane follows" "new output" "$(tmux capture-pane -p -t agents.3)"
DEV_AGENTS_WORKER="sleep 100" dev-agents "$T/two" "$T/my proj"; sleep 1
tmux send-keys -t agents:two.1 C-c; sleep 1; tmux send-keys -t agents:two.1 'echo "still=$DEV_QUEUE_ROOT"' Enter; sleep 1
has "Ctrl-C leaves a shell in the worker pane" "still=$T/two" "$(tmux capture-pane -p -J -t agents:two.1)"
is "a second project adds a window, a repeated one does not" 2 "$(tmux list-windows -t agents | wc -l)"

[ "$fails" = 0 ] && echo "dev-agents: all passed" || exit 1
