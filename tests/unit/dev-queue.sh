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

echo "== tasks that build on others =="
Qd="$T/ws/.claude-notes/queue"; rm -rf "${Qd:?}"/0*
dev-queue add base >/dev/null
has "unknown task refused" "no such task" "$(dev-queue add --after 9 x 2>&1)"; is "and nothing queued" 1 "$(ls -d "$Qd"/0* | wc -l)"
has "says what it waits for" "after 001" "$(printf '## Request (exact words)\n\nuse "the" base\n\n## Builds on\nfoo()\n' | dev-queue add --after 1 -)"
is "a complete request is kept as it is" 1 "$(grep -c '^## Request' "$Qd/002/request.md")"
dev-queue add independent >/dev/null
has "a circle is refused" "waits for" "$(dev-queue after 1 2 2>&1)"
go "echo 'TASK: BLOCKED which?'" "( $(work web i1); $LAND ); echo 'TASK: DONE'"
is "waits for the blocked one" queued "$(st 002)"; is "the independent one overtakes it" 'done' "$(st 003)"; is "and the run ends" 0 "$rc"
s="$(dev-queue status)"; has "status: why it waits" "002  queued, waits for 001 (blocked): use" "$s"; has "status: the question" "which?" "$s"
has "status: last results" "003  independent -> web: landed" "$s"; has "status: no worker" "NOT RUNNING" "$s"
is "bar" "tasks: 1 waiting, 1 NEED YOU, worker off" "$(dev-queue bar)"
dev-queue answer 1 this >/dev/null; : > "$T/calls"
go "$(work plain b1); echo 'TASK: DONE'" "cd \$DEV_QUEUE_ROOT/plain; git switch -qc b2 b1; echo 2 >> a; git commit -qam b2; echo 'TASK: DONE'"
is "then it runs" 'done' "$(st 002)"; has "gets the other request" "001/request.md" "$(cat "$T/calls")"; has "and the branch to start from" "Branch b1, commit" "$(cat "$T/calls")"
has "landed work is recorded as such" landed "$(cat "$Qd/003/result")"
dev-queue add a >/dev/null; dev-queue add --after 4 b >/dev/null
has "cancel names who waits" "005" "$(dev-queue cancel 4)"; dev-queue after 5 >/dev/null; is "freed" "" "$(dev-queue status | grep 'waits for')"
has "a finished task cannot be cancelled" "is done" "$(dev-queue cancel 1 2>&1)"; dev-queue cancel 5 >/dev/null
go "echo no"; is "cancelled tasks do not run" "echo no" "$(cat "$T/script")"

git -C "$T/ws/plain" switch -q main; dev-queue add back >/dev/null; dev-queue add --after 6 on >/dev/null
go "$(work plain b6); git push -qu origin b6; git switch -q main; echo 'TASK: DONE'" "echo 'TASK: BLOCKED'"
is "worker went back to main itself: still done" 'done' "$(st 006)"; has "its branch is known" "on branch b6, pushed" "$(note 006)"; has "also to the next task" "Branch b6, commit" "$(cat "$T/calls")"
rm -rf "$Qd/006" "$Qd/007"

echo "== the worker in the background =="
dev-queue add leftovers >/dev/null; dev-queue add next >/dev/null
printf '%s\n' "echo junk >> \$DEV_QUEUE_ROOT/web/a; echo 'TASK: DONE'" "echo 'TASK: BLOCKED q'" CRASH CRASH "echo 'TASK: BLOCKED r'" > "$T/script"
DEV_QUEUE_POLL=0.2 DEV_QUEUE_RETRY=1 dev-queue run >/dev/null 2>&1 & wpid=$!
till() { local i; for i in $(seq 100); do "$@" && return; sleep 0.1; done; }
blocked() { [ "$(st "$1")" = blocked ]; }
till test -s "$Qd/hold"; has "holds on leftovers and says so" "ON HOLD. Task 006 ended with uncommitted" "$(dev-queue status)"; is "next one waits" queued "$(st 007)"
git -C "$T/ws/web" checkout -q -- a; till blocked 007; is "goes on once they are gone" blocked "$(st 007)"
sleep 0.5; has "worker alive" "Worker: idle" "$(dev-queue status)"
dev-queue add retry >/dev/null; till blocked 008; is "tries again when Claude does not start" blocked "$(st 008)"
kill "$wpid"; wait "$wpid" 2>/dev/null; sleep 0.5; has "worker gone: add says so" "NOT running" "$(dev-queue add x)"

echo "== chat hook =="
hook() { jq -nc --arg e "$1" --arg t "${2:-}" --arg c "${3:-}" '{hook_event_name:$e,tool_name:$t,tool_input:{command:$c}}' | DEV_ROLE="${ROLE-chat}" dev-queue chat-hook; }
out="$(hook SessionStart)"; has "session start: the role" "You are the CHAT" "$out"; has "session start: the tasks" "Open tasks:" "$out"
is "short" 1 "$([ "${#out}" -lt 4000 ] && echo 1)"
is "other sessions: silent" "" "$(ROLE='' hook SessionStart)$(ROLE='' hook PreToolUse Edit)"
has "refused: Edit" deny "$(hook PreToolUse Edit)"
for c in "git commit -m x" "cd fw && git -C a switch b" "mcu flash" "land verify"; do has "refused: $c" deny "$(hook PreToolUse Bash "$c")"; done
for c in "git show origin/main:a" "git log --oneline" "dev-queue add - <<< 'git commit'" "git fetch"; do is "allowed: $c" "" "$(hook PreToolUse Bash "$c")"; done

is "queue is invisible to git" "" "$(cd "$T/ws" && git init -q . && git status --porcelain -- .claude-notes)"

[ "$fails" = 0 ] && echo "dev-queue: all passed" || { echo "dev-queue: $fails failed" >&2; exit 1; }
