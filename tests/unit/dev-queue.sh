#!/usr/bin/env bash
# dev-queue with a fake `claude`. Run: bash tests/run-unit.sh tests/unit/dev-queue.sh
set -uo pipefail

SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
export HOME="$T/home" DEV_QUEUE_ROOT="$T/ws" FAKE="$T" GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1 DEV_QUEUE_PACE_POLL=0.1
export ANTHROPIC_API_KEY=must-not-be-used; unset DEV_NOTIFY_URL
mkdir -p "$HOME" "$T/bin" "$T/ws"
git config --global user.name t; git config --global user.email t@example.invalid; git config --global init.defaultBranch main
cp "$SRC/scripts/dev-queue.sh" "$T/bin/dev-queue"; cp "$SRC/scripts/agent-feed.py" "$T/bin/agent-feed"
cat > "$T/bin/claude" <<'FAKE'
#!/bin/bash
# Runs the next line of $FAKE/script as the "work"; its output is the final message.
printf '%s|key=%s\n' "$*" "${ANTHROPIC_API_KEY:-}" >> "$FAKE/calls"
line="$(head -1 "$FAKE/script")"; sed -i 1d "$FAKE/script"
[ "$line" = CRASH ] && { echo boom >&2; exit 1; }
[ "$line" = LIMIT ] && { echo '{"type":"result","subtype":"success","is_error":true,"result":"limit"}'; exit 1; }
[ "$line" = KILL ] && { kill -9 "$(cat "$FAKE/runner")"; exit 1; }
jq -nc --arg r "$(eval "$line" 2>&1)" '{type:"result",subtype:"success",is_error:false,result:$r}'
FAKE
printf '#!/bin/sh\nn=$(cat "$FAKE/crit" 2>/dev/null || echo 0)\n[ "$n" -gt 0 ] && { echo $((n-1)) > "$FAKE/crit"; echo VERDICT=CRITICAL; } || echo VERDICT=OK\n' > "$T/bin/claude-usage"
chmod +x "$T/bin/"*; export PATH="$T/bin:$PATH"

fails=0
is()  { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "FAIL: $1: want [$2] got [$3]" >&2; fails=$((fails + 1)); fi; }
has() { if grep -qF -- "$2" <<< "$3"; then echo "  ok  $1"; else echo "FAIL: $1: [$2] not in [$3]" >&2; fails=$((fails + 1)); fi; }
st()  { cat "$T/ws/.claude-notes/queue/$1/state"; }
note() { cat "$T/ws/.claude-notes/queue/$1/note"; }
repo() { # repo <name> [opted in]
    git init -q --bare "$T/$1.git"; git init -q "$T/ws/$1"; ( cd "$T/ws/$1" || exit 1; git remote add origin "$T/$1.git"
    echo x > a; [ -z "${2:-}" ] || echo '{"base":"main","verify":["true"]}' > .land.json
    git add -A; git commit -qm base; git push -qu origin main; git remote set-head origin main ); }
work() { echo "cd \$DEV_QUEUE_ROOT/$1; git switch -qc $2; echo $2 >> a; git commit -qam $2"; }
LAND='git push -q origin HEAD:main; git switch -q main; git merge -q --ff-only @{-1}'
go() { printf '%s\n' "$@" > "$T/script"; out="$(dev-queue run --once 2>&1)"; rc=$?; }
repo fw 1; repo web 1; repo plain

echo "== add =="
has "empty request refused" "give the request" "$(dev-queue add "  " 2>&1)"
has "numbered" "001" "$(cd "$T/ws/fw" && dev-queue add "it's \"quoted\" \$HOME")"
has "words kept" "it's \"quoted\" \$HOME" "$(cat "$T/ws/.claude-notes/queue/001/request.md")"
is "remembers the repo" "$T/ws/fw" "$(cat "$T/ws/.claude-notes/queue/001/from")"

echo "== done is checked =="
go "( $(work fw t1); $LAND ); ( $(work web t1); $LAND ); echo 'TASK: DONE'"
is "two repos landed: done" 'done' "$(st 001)"; has "names both" "web: landed" "$(note 001)"; has "names both" "fw: landed" "$(note 001)"
has "headless, auto mode" "--permission-mode auto --permission-prompts none" "$(cat "$T/calls")"; has "no API key" "|key=" "$(cat "$T/calls")"
is "API key not passed on" 0 "$(grep -c must-not "$T/calls")"
dev-queue add two >/dev/null; go "( $(work fw t2); $LAND ); $(work web t2); echo 'TASK: DONE'"
is "half landed: failed" failed "$(st 002)"; has "says which" "web:" "$(note 002)"; is "repo back on main" main "$(git -C "$T/ws/web" branch --show-current)"
dev-queue add three >/dev/null; go "echo 'TASK: DONE'"; is "nothing changed: failed" failed "$(st 003)"
dev-queue add four >/dev/null; go "$(work plain t4); echo 'TASK: DONE'"
is "repo not opted in: done on a branch" 'done' "$(st 004)"; has "and says so" "not landed" "$(note 004)"; has "a branch only on this disk is named" "NOT PUSHED" "$(note 004)"
git -C "$T/ws/plain" switch -q main; dev-queue add pushed >/dev/null; go "$(work plain t4b); git push -qu origin t4b; echo 'TASK: DONE'"
is "pushed branch: done" 'done' "$(st 005)"; has "and says pushed" "on branch t4b, pushed, not landed" "$(note 005)"; rm -rf "$T/ws/.claude-notes/queue/005"

echo "== blocked and answered =="
dev-queue add five >/dev/null; dev-queue add six >/dev/null
go "$(work fw t5); echo 'TASK: BLOCKED which unit?'" "( $(work fw t6); $LAND ); echo '**TASK: DONE**'"
is "set aside" blocked "$(st 005)"; has "question kept" "which unit?" "$(dev-queue list)"; is "the next task ran" 'done' "$(st 006)"
has "only blocked tasks take answers" "not blocked" "$(dev-queue answer 6 x 2>&1)"
dev-queue answer 5 use percent >/dev/null; : > "$T/calls"
go "( cd \$DEV_QUEUE_ROOT/fw; git switch -q t5; git merge -q -X ours --no-edit main; $LAND ); echo 'TASK: DONE'"
is "goes on after the answer" 'done' "$(st 005)"; has "same session" "--resume" "$(cat "$T/calls")"; has "answer reaches it" "use percent" "$(cat "$T/calls")"
has "answer is in the request file" "use percent" "$(cat "$T/ws/.claude-notes/queue/005/request.md")"

echo "== trouble =="
dev-queue add seven >/dev/null; go "echo hm" "echo 'TASK: BLOCKED x'"; is "no TASK line: asked once more" blocked "$(st 007)"
dev-queue add eight >/dev/null; go "echo a" "echo b" "echo c"; is "never a result: failed" failed "$(st 008)"
dev-queue add nine >/dev/null; go LIMIT CRASH; is "Claude does not run: stop" 1 "$rc"; is "task stays queued" queued "$(st 009)"
echo 2 > "$T/crit"; go "echo 'TASK: PAUSED'; echo 2 > \$FAKE/crit; echo 'TASK: PAUSED'" "echo 'TASK: BLOCKED y'"
has "waits while the pace is critical" "waiting for the window" "$out"; is "and goes on" blocked "$(st 009)"
dev-queue add ten >/dev/null; echo KILL > "$T/script"
bash -c 'echo $$ > "$FAKE/runner"; exec dev-queue run --once' >/dev/null 2>&1; is "runner killed: still marked running" running "$(st 010)"; sleep 0.5
go "echo 'TASK: BLOCKED z'"; is "the next run takes it up" blocked "$(st 010)"
dev-queue add eleven >/dev/null; dev-queue add twelve >/dev/null; go "echo junk >> \$DEV_QUEUE_ROOT/web/a; echo 'TASK: DONE'"
is "uncommitted leftovers stop the queue" 1 "$rc"; is "task failed" failed "$(st 011)"; is "next one untouched" queued "$(st 012)"
: > "$T/ws/web/.mcp.json"; mkdir -p "$T/ws/web/.superpowers"; : > "$T/ws/web/.superpowers/x"; : > "$T/ws/web/.ignore"; git -C "$T/ws/web" checkout -q -- a
go "( $(work web t12); $LAND ); echo 'TASK: DONE'"; is "files of tools around the work are not leftovers" 'done' "$(st 012)"
dev-queue add thirteen >/dev/null; mkdir "$T/ws/fresh"; echo x > "$T/ws/fresh/a"
go "cd \$DEV_QUEUE_ROOT/fresh; git init -q; git add -A; git commit -qm base; git switch -qc t13; echo '{\"base\":\"main\",\"verify\":[\"true\"]}' > .land.json; git add -A; git commit -qm t13; echo 'TASK: DONE'"
is "repo without a remote: done on a branch" 'done' "$(st 013)"; has "and says why" "no remote" "$(note 013)"
is "queue is invisible to git" "" "$(cd "$T/ws" && git init -q . && git status --porcelain -- .claude-notes)"

[ "$fails" = 0 ] && echo "dev-queue: all passed" || { echo "dev-queue: $fails failed" >&2; exit 1; }
