#!/usr/bin/env bash
# heal-claude-json: put the newest valid backup back when ~/.claude.json is cut off.
# The file is a bind mount, so Claude cannot replace it in one step: a session killed
# while writing leaves half a file, and no session starts after that. The damaged file is
# kept next to the backups. Does nothing when the file is fine, or when there is no backup.
set -uo pipefail
f="$HOME/.claude.json"; dir="$HOME/.claude/backups"
[ -s "$f" ] || exit 0
for _ in 1 2 3; do jq -e . "$f" >/dev/null 2>&1 && exit 0; sleep 0.3; done   # not just mid-write
while IFS= read -r b; do
    jq -e . "$b" >/dev/null 2>&1 || continue
    cp "$f" "$dir/.claude.json.damaged.$(date +%s)" && cat "$b" > "$f" \
        && echo "WARN: ~/.claude.json was damaged; restored from $(basename "$b")" >&2
    exit
done < <(ls -t "$dir"/.claude.json.backup.* 2>/dev/null)
echo "WARN: ~/.claude.json is damaged and has no valid backup" >&2
