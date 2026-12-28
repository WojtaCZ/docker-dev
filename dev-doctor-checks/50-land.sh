#!/usr/bin/env bash
# dev-doctor checks for autonomous landing. Emits STATUS|name|detail lines.

set -uo pipefail

emit() { echo "$1|$2|$3"; }

for b in land dev-agents dev-queue agent-feed heal-claude-json tmux; do
    if command -v "$b" >/dev/null 2>&1; then emit OK "$b" "$(command -v "$b")"; else emit FAIL "$b" "$b is not on PATH"; fi
done
if [ -f "$HOME/.claude/agents/checker.md" ]; then
    emit OK "checker agent" "$HOME/.claude/agents/checker.md"
else
    emit FAIL "checker agent" "missing, so nothing can land"
fi
