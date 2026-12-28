#!/usr/bin/env bash
# heal-claude-json. Run: bash tests/run-unit.sh tests/unit/heal-claude-json.sh
set -uo pipefail
S="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/scripts/heal-claude-json.sh"
export HOME; HOME="$(mktemp -d)"; trap 'rm -rf "$HOME"' EXIT; mkdir -p "$HOME/.claude/backups"; cd "$HOME/.claude/backups" || exit 1
fails=0; is() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "FAIL: $1: want [$2] got [$3]" >&2; fails=1; fi; }
echo '{"n":1}' > .claude.json.backup.1; touch -d '2 hours ago' .claude.json.backup.1
echo '{"n":2}' > .claude.json.backup.2; touch -d '1 hour ago' .claude.json.backup.2; echo '{"n":' > .claude.json.backup.3
echo '{"n":9}' > ~/.claude.json; bash "$S"; is "a good file is left alone" '{"n":9}' "$(cat ~/.claude.json)"
echo '{"n":9,"x":' > ~/.claude.json; ino="$(stat -c %i ~/.claude.json)"; bash "$S" 2>/dev/null
is "newest valid backup is back" '{"n":2}' "$(cat ~/.claude.json)"; is "same file (it is a mount)" "$ino" "$(stat -c %i ~/.claude.json)"
is "damaged file is kept" '{"n":9,"x":' "$(cat .claude.json.damaged.*)"
rm -f .claude.json.backup.*; echo '{' > ~/.claude.json; bash "$S" 2>/dev/null; is "no backup: untouched" '{' "$(cat ~/.claude.json)"
[ "$fails" = 0 ] && echo "heal-claude-json: all passed" || exit 1
