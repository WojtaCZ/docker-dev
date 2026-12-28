#!/usr/bin/env bash
# land: the gate between a feature branch and origin/<base>.
# Run: bash tests/run-unit.sh tests/unit/land.sh
set -uo pipefail

ROOT="${ROOT:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)}"
T="$(mktemp -d)"; trap 'tmux kill-server 2>/dev/null; rm -rf "$T"' EXIT
export LAND_STATE="$T/state" LAND_SYSFS="$T/usb" HOME="$T/home" CLAUDECODE=1
export GIT_CONFIG_GLOBAL="$T/gitconfig" GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME" "$LAND_SYSFS" "$T/bin"
cp "$ROOT/scripts/land.sh" "$T/bin/land"; chmod +x "$T/bin/land"; export PATH="$T/bin:$PATH"
git config --global user.name t; git config --global user.email t@example.invalid
git config --global init.defaultBranch main; git config --global advice.detachedHead false

fails=0
ok()  { echo "  ok  $*"; }
bad() { echo "FAIL: $*" >&2; fails=$((fails + 1)); }
# expect <name> <rc> <text or ""> <cmd...>
expect() {
    local name="$1" want="$2" text="$3" out rc; shift 3
    out="$("$@" 2>&1)"; rc=$?
    if [ "$rc" = "$want" ] && grep -qF -- "$text" <<< "$out"; then ok "$name"
    else bad "$name: rc=$rc (want $want), want text [$text], got: $out"; fi
}
is() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1: want [$2] got [$3]"; fi; }

# fresh <config json or ""> : new repo $R on branch feat, one commit ahead of origin/main
n=0
fresh() {
    n=$((n + 1)); O="$T/o$n.git"; R="$T/r$n"
    git init -q --bare "$O"; git init -q "$R"; cd "$R" || exit 1
    git remote add origin "$O"
    echo base > code.txt; echo "ok" > result
    [ -z "$1" ] || printf '%s\n' "$1" > .land.json
    git add -A; git commit -qm base; env -u CLAUDECODE git push -q origin main
    git switch -qc feat; echo "change $n" >> code.txt; git commit -qam "change $n"
}
sha() { git rev-parse HEAD; }
remote() { git --git-dir="$O" rev-parse main; }
verdict() { # verdict PASS|FAIL <sha> [agent_type]
    jq -n --arg m "looked at it

VERDICT: $1 $2" --arg a "${3:-checker}" '{hook_event_name:"SubagentStop",agent_type:$a,last_assistant_message:$m}' | land hook
}
CFG='{"base":"main","verify":["grep -qx ok result"]}'

echo "== happy path =="
fresh "$CFG"; s="$(sha)"
expect "verify passes and asks for the checker" 0 "land check" land verify
expect "without dev-agents: prompt for a subagent" 0 "..$s" land check 'do it'
expect "no verdict: refused" 1 "checker" land
verdict PASS "$s"
expect "lands" 0 "git revert" land
is "origin/main is the checked commit" "$s" "$(remote)"
is "back on base" main "$(git branch --show-current)"
is "local base moved" "$s" "$(sha)"

echo "== refusals =="
fresh ""; expect "not opted in" 3 "not opted in" land
expect "verify, not opted in" 3 "not opted in" land verify
fresh '{"base":"main","verify":[]}'; expect "empty verify list" 1 "verify" land verify
fresh "$CFG"; echo x >> code.txt; expect "dirty tree" 1 "uncommitted" land verify
fresh "$CFG"; echo x > new.c; expect "untracked source file" 1 "new.c" land verify
fresh "$CFG"; mkdir -p .trail; echo x > .trail/a; expect "Trail files do not count as dirty" 0 "" land verify
fresh "$CFG"; verdict PASS "$(sha)"; expect "never verified" 1 "land verify" land
fresh "$CFG"; echo no > result; git commit -qam broken; expect "failing check" 1 "FAILED" land verify
verdict PASS "$(sha)"; expect "failed verify cannot land" 1 "land verify" land
fresh "$CFG"; land verify >/dev/null 2>&1; verdict PASS "$(sha)"; echo y >> code.txt; git commit -qam more
land verify >/dev/null 2>&1; expect "verdict for an older commit is stale" 1 "checker" land
fresh "$CFG"; land verify >/dev/null 2>&1; verdict PASS "$(sha)" general-purpose
expect "only the checker's verdict counts" 1 "checker" land
fresh "$CFG"; land verify >/dev/null 2>&1; verdict FAIL "$(sha)"; verdict PASS "$(sha)"
expect "FAIL sticks to its commit" 1 "FAIL" land
handback() { # auto mode: the verdict is only in the transcript
    jq -nc --arg m "report

VERDICT: $1 $2" '{type:"assistant",message:{content:[{type:"tool_use",name:"SubagentHandback",input:{message:$m}}]}}' > "$T/transcript.jsonl"
    echo '{"type":"user","message":{"content":"x"}}' >> "$T/transcript.jsonl"
    jq -n --arg t "$T/transcript.jsonl" '{hook_event_name:"SubagentStop",agent_type:"checker",last_assistant_message:"Done.",agent_transcript_path:$t}' | land hook
}
fresh "$CFG"; land verify >/dev/null 2>&1
jq -n --arg m "VERDICT: PASS $(sha)" '{hook_event_name:"Stop",last_assistant_message:$m}' | land hook
expect "the writer cannot approve itself" 1 "checker" land
fresh "$CFG"; land verify >/dev/null 2>&1; handback FAIL "$(sha)"; expect "handed-back FAIL counts" 1 "FAIL" land
fresh "$CFG"; land verify >/dev/null 2>&1; handback PASS "$(sha)"; expect "handed-back PASS lands" 0 "git revert" land
fresh "$CFG"; git push -qu origin feat; land verify >/dev/null 2>&1; verdict PASS "$(sha)"; expect "a pushed branch lands" 0 "git revert" land
is "and is deleted on origin" "" "$(git --git-dir="$O" branch --list feat)"
fresh "$CFG"; git push -qu origin feat; git --git-dir="$O" branch other feat; git switch -qc tmp; git commit -q --allow-empty -m theirs; git push -q origin tmp:feat; git switch -q feat
land verify >/dev/null 2>&1; verdict PASS "$(sha)"; expect "a branch somebody else pushed to" 0 "git revert" land
is "is kept" "feat" "$(git --git-dir="$O" branch --list feat | tr -d ' *')"
fresh "$CFG"; git switch -q main; expect "on the base branch" 1 "branch" land verify

echo "== the verdict answers one request =="
fresh "$CFG"; land verify >/dev/null 2>&1; land check "add x" >/dev/null 2>&1; verdict PASS "$(sha)"
expect "same request: PASS stands" 0 "checker: PASS" land check "add x"
expect "changed request: checked again" 0 "Request: add y" land check "add y"
expect "and the old PASS is gone" 1 "checker has not passed" land
verdict FAIL "$(sha)"; expect "rewording does not lift a FAIL" 1 "already failed" land check "add z"
expect "and it cannot land" 1 "FAIL" land
fresh "$CFG"; land verify >/dev/null 2>&1; mkdir -p .claude-notes sub; printf 'the words\n- `x` -> 1\n' > .claude-notes/request.md
expect "a request file is sent as text" 0 'Request: the words' land check .claude-notes/request.md
verdict PASS "$(sha)"; cd sub || exit 1
expect "relative to the caller's directory" 0 "checker: PASS" land check ../.claude-notes/request.md
echo more >> ../.claude-notes/request.md; expect "edited file: checked again" 0 "- \`x\` -> 1" land check ../.claude-notes/request.md
expect "missing request file" 1 "no such request file" land check nope.md; cd ..
: > .claude-notes/request.md; expect "empty request file" 1 "give the request" land check .claude-notes/request.md

echo "== base moved =="
fresh "$CFG"; land verify >/dev/null 2>&1; verdict PASS "$(sha)"
git clone -q "$O" "$T/other$n"; (cd "$T/other$n" && echo z > z.txt && git add -A && git commit -qm other && env -u CLAUDECODE git push -q)
b="$(remote)"; expect "moved base refused" 1 "moved" land; is "remote untouched" "$b" "$(remote)"

echo "== a change cannot loosen its own gate =="
fresh '{"base":"main","verify":["false"]}'
echo '{"base":"main","verify":["true"]}' > .land.json; git commit -qam "loosen"
expect "old config still applies" 1 "FAILED" land verify
fresh "$CFG"; echo '{"base":"main","verify":["true"]}' > .land.json; git commit -qam "loosen"
land verify >/dev/null 2>&1; verdict PASS "$(sha)"; expect "config change is not landed" 1 ".land.json" land

fresh "$CFG"; echo '{"base":"main","verify":["grep -qx ok result","echo extra-check"]}' > .land.json; git commit -qam "stricter"
expect "added check runs at once" 0 "extra-check" land verify; verdict PASS "$(sha)"; expect "adding checks lands" 0 "git revert" land
fresh "$CFG"; echo '{"base":"main","verify":["false","grep -qx ok result"]}' > .land.json; git commit -qam "stricter"
expect "an added check can fail" 1 "FAILED" land verify
fresh ""; echo '{"base":"main","verify":["grep -qx ok result"]}' > .land.json; git add -A; git commit -qm setup
expect "first setup: verified by its own checks" 0 "land check" land verify; expect "still needs the checker" 1 "checker" land
verdict PASS "$(sha)"; expect "first setup lands" 0 "git revert" land

echo "== retries are bounded =="
fresh "$CFG"
for i in 1 2 3; do echo "$i" >> code.txt; git commit -qam "try $i"; verdict FAIL "$(sha)"; done
echo 4 >> code.txt; git commit -qam "try 4"
expect "third FAIL stops verify" 1 "report to the user" land verify
expect "user can reset" 0 "" land reset
expect "verify works after reset" 0 "" land verify

fresh "$CFG"
for i in 1 2 3; do echo "$i" >> code.txt; git commit -q --amend -am "try $i"; land verify >/dev/null 2>&1; verdict FAIL "$(sha)"; done
echo 4 >> code.txt; git commit -q --amend -am "try 4"
expect "amending does not reset the limit" 1 "report to the user" land verify
expect "user can reset amended tries" 0 "" land reset; expect "and go on" 0 "" land verify

echo "== the printed undo works =="
undo() { # land, run the printed command, compare with the tree before
    local old cmd; old="$(remote)"
    land verify >/dev/null 2>&1; verdict PASS "$(sha)"; cmd="$(land 2>&1 | sed -n 's/^Undo with: //p')"
    bash -c "$cmd" >/dev/null 2>&1; is "$1" "$(git rev-parse "$old^{tree}")" "$(git rev-parse 'HEAD^{tree}')"
}
fresh "$CFG"; echo more >> code.txt; git commit -qam second; undo "linear change"
fresh "$CFG"; git clone -q "$O" "$T/m$n"; (cd "$T/m$n" && echo z > z.txt && git add -A && git commit -qm other && env -u CLAUDECODE git push -q)
git fetch -q; git merge -q --no-edit origin/main; undo "change with a merge"

echo "== docs only =="
fresh "$CFG"; git reset -q --hard main; echo hi > README.md; git add -A; git commit -qm docs
expect "docs need no checker" 0 "no checker" land verify; expect "check knows it too" 0 "no checker" land check x; expect "docs land" 0 "git revert" land
fresh "$CFG"; git reset -q --hard main; echo hi > CLAUDE.md; git add -A; git commit -qm claude
expect "CLAUDE.md is not docs" 0 "land check" land verify
fresh '{"base":"main","verify":["true"]}'; git reset -q --hard main; git mv code.txt notes.md; git commit -qm rename
expect "source renamed to .md is not docs" 0 "land check" land verify

echo "== pre-push =="
fresh "$CFG"; land init >/dev/null 2>&1
expect "Claude cannot push base" 1 "land" git push origin HEAD:main
expect "Claude cannot push a tag" 1 "land" git push origin HEAD:refs/tags/v1
expect "Claude can push a branch" 0 "" git push origin feat
expect "the user can push base" 0 "" env -u CLAUDECODE git push origin HEAD:main
fresh "$CFG"; echo '#!/bin/sh' > .git/hooks/pre-push; expect "existing hook is kept" 1 "pre-push" land init
is "hook unchanged" '#!/bin/sh' "$(cat .git/hooks/pre-push)"
fresh ""; git remote set-head origin main; expect "init on a feature branch guards the real base" 0 "for base 'main'" land init
fresh "$CFG"; git config core.hooksPath .husky; expect "core.hooksPath is respected" 1 "hooksPath" land init

echo "== guard =="
guard() { jq -n --arg c "$1" --arg d "$PWD" '{hook_event_name:"PreToolUse",tool_name:"Bash",cwd:$d,tool_input:{command:$c}}' | land hook | jq -r '.hookSpecificOutput.permissionDecision // "none"' 2>/dev/null; }
fresh "$CFG"
for c in 'git push --no-verify origin feat' 'gh pr merge 3 --squash' 'land reset' 'echo x | land hook' 'cd x && land allow-bench' 'LAND_SHA=1 git push' 'git -c core.hooksPath=/x push'; do is "denied: $c" deny "$(guard "$c")"; done
for c in 'git push origin feat' 'land verify' 'gh pr view 3' 'grep -r "land" .'; do is "allowed: $c" "" "$(guard "$c")"; done
is "notes that mention the command are allowed" "" "$(guard "cat > n.md <<'EOF'
land reset
EOF
echo 'ask for: land reset'")"
is "a command after a heredoc is still seen" deny "$(guard "cat > n.md <<EOF
x
EOF
land reset")"
cd "$T" && is "denied from the parent folder" deny "$(guard "cd $(basename "$R") && gh pr merge 3")"
fresh ""; mkdir -p "$T/alone"; mv "$R" "$T/alone/r"; cd "$T/alone/r" || exit 1; is "repo without .land.json: no guard" "" "$(guard 'gh pr merge 3')"
mcp() { jq -n --arg r "$1" --arg d "$PWD" '{hook_event_name:"PreToolUse",tool_name:"mcp__github__merge_pull_request",cwd:$d,tool_input:{owner:"me",repo:$r}}' | land hook | jq -r '.hookSpecificOutput.permissionDecision // "none"' 2>/dev/null; }
fresh "$CFG"; git remote set-url origin git@github.com:me/thing.git
is "GitHub MCP merge denied" deny "$(mcp thing)"; is "GitHub MCP merge elsewhere allowed" "" "$(mcp other)"
expect "garbage on stdin is harmless" 0 "" sh -c 'echo garbage | land hook'

echo "== checker in its own pane =="
export TMUX_TMPDIR="$T"; unset TMUX
cat > "$T/bin/fake-checker" <<'EOF'
#!/bin/bash
# $1 = brief. Acts like a Claude session: reports through the Stop hook, then stays open.
printf '%s\n---\n' "$1" >> "$FAKE/brief"
sha="$(sed -n 's/^Range: .*\.\.//p' <<< "$1")"
[ "$(cat "$FAKE/mode")" = silent ] && msg="no idea" || msg="read it

VERDICT: $(cat "$FAKE/mode") $sha"
jq -n --arg m "$msg" '{hook_event_name:"Stop",agent_type:"checker",last_assistant_message:$m}' | land hook
sleep 100
EOF
printf '#!/bin/sh\ncat "$FAKE/pace"\n' > "$T/bin/claude-usage"; chmod +x "$T/bin/claude-usage"; echo VERDICT=OK > "$T/pace"
chmod +x "$T/bin/fake-checker"; export FAKE="$T" LAND_CHECKER_CMD=fake-checker LAND_CHECK_TIMEOUT=15
fresh "$CFG"; other="$R"; fresh "$CFG"
tmux new-session -d -s agents -x 120 -y 40 -c "$R" "sleep 1000"; tmux set-option -w -t agents @dir "$R"
pane="$(tmux split-window -d -h -P -F '#{pane_id}' -t agents "sleep 1000")"; tmux set-option -p -t "$pane" @kind checker
expect "check before verify" 1 "land verify" land check "make it so"
land verify >/dev/null 2>&1; echo FAIL > "$T/mode"
echo VERDICT=CRITICAL > "$T/pace"; expect "no checker when usage is critical" 1 "CRITICAL" land check x; echo VERDICT=OK > "$T/pace"
expect "FAIL is reported" 1 "VERDICT: FAIL" land check "make it so"
is "the request reaches the checker" 1 "$(grep -c '^Request: make it so$' "$T/brief")"
echo PASS > "$T/mode"; expect "same commit is not checked twice" 1 "FAIL" land check "make it so"
is "one session so far" 1 "$(grep -c -- '^---$' "$T/brief")"
echo e >> code.txt; git commit -qam e; land verify >/dev/null 2>&1
expect "PASS for one request" 0 "VERDICT: PASS" land check "first"; expect "another request gets its own session" 0 "VERDICT: PASS" land check "second"
is "the second request reached a checker" 1 "$(grep -c '^Request: second$' "$T/brief")"
echo f >> code.txt; git commit -qam f; land verify >/dev/null 2>&1
expect "the next commit passes" 0 "VERDICT: PASS" land check "it's \"quoted\" \$HOME \`x\`"
is "quotes survive" 1 "$(grep -cF 'Request: it'"'"'s "quoted" $HOME `x`' "$T/brief")"
expect "and lands" 0 "git revert" land
git switch -qc feat3; echo g >> code.txt; git commit -qam g; land verify >/dev/null 2>&1; echo silent > "$T/mode"
expect "no verdict is not a pass" 1 "without a verdict" land check x; expect "cannot land" 1 "checker" land
cd "$other" && land verify >/dev/null 2>&1; expect "another repo does not take this pane" 0 "Spawn the checker subagent" land check x
tmux kill-server
cd "$R" && git commit -q --allow-empty -m w && land verify >/dev/null 2>&1; up="$(dirname "$R")"
printf '#!/bin/bash\npwd > "$FAKE/cwd"; echo "Trust this folder?"; sleep 100\n' > "$T/bin/fake-checker"
( cd "$up" && DEV_AGENTS_SESSION=up DEV_AGENTS_DETACHED=1 DEV_AGENTS_CMD="sleep 1000" dev-agents . )
LAND_CHECK_TIMEOUT=3 expect "a stuck checker shows its pane" 4 "Trust this folder" land check x
is "it starts in the window's folder" "$up" "$(cat "$T/cwd")"
tmux kill-server
# dev-queue: nobody can answer "Trust this folder?", so the checker runs with -p, like the writer
printf '#!/bin/bash\nprintf "%%s|key=%%s|wait=%%s\\n" "$*" "${ANTHROPIC_API_KEY:-}" "${CLAUDE_CODE_RETRY_WATCHDOG:-}" > "$FAKE/claude-args"; fake-verdict "${@: -1}"\n' > "$T/bin/claude"
printf '#!/bin/bash\nsha="$(sed -n "s/^Range: .*\\.\\.//p" <<< "$1")"; jq -n --arg m "VERDICT: PASS $sha" "{hook_event_name:\\"Stop\\",agent_type:\\"checker\\",last_assistant_message:\\$m}" | land hook\n' > "$T/bin/fake-verdict"
printf '#!/bin/sh\ncat\n' > "$T/bin/agent-feed"; chmod +x "$T/bin/"*
( cd "$up" && ANTHROPIC_API_KEY=k DEV_AGENTS_SESSION=q DEV_AGENTS_DETACHED=1 DEV_AGENTS_CMD="sleep 1000" dev-agents . )
( unset LAND_CHECKER_CMD; export DEV_QUEUE=1 CLAUDE_CODE_RETRY_WATCHDOG=1; git commit -q --allow-empty -m q; land verify >/dev/null 2>&1; LAND_CHECK_TIMEOUT=10 land check x > "$T/qout" 2>&1; echo $? > "$T/qrc" )
is "queue: the checker gives a verdict" 0 "$(cat "$T/qrc")"
is "queue: it runs without a terminal" 1 "$(grep -c -- '-p .*--agent checker .*--permission-prompts none' "$T/claude-args")"
is "queue: no API key, waits out the limit" 1 "$(grep -c '|key=|wait=1$' "$T/claude-args")"
tmux kill-server; rm "$T/bin/claude" "$T/bin/agent-feed"; unset TMUX_TMPDIR LAND_CHECKER_CMD

echo "== bench =="
probe() { mkdir -p "$LAND_SYSFS/$1"; echo "$2" > "$LAND_SYSFS/$1/idVendor"; echo "$3" > "$LAND_SYSFS/$1/idProduct"; echo "$4" > "$LAND_SYSFS/$1/serial"; echo "${5:-probe}" > "$LAND_SYSFS/$1/product"; }
B='{"base":"main","verify":["true"],"bench":{"probe":"AAA1","commands":["echo flashed >> ../flash.log"]}}'
BP='{"base":"main","verify":["true"],"bench":{"probe":"AAA1","commands":["echo $LAND_PROBE >> ../flash.log"]}}'
flashed() { [ -f "$T/flash.log" ] && cat "$T/flash.log"; rm -f "$T/flash.log"; }
fresh "$B"; expect "probe absent: refused" 1 "not connected" land verify; is "nothing flashed" "" "$(flashed)"
probe 1-1 0483 3754 AAA1
expect "only this probe: flashes" 0 "" land verify; is "flashed once" flashed "$(flashed)"
probe 1-2 0483 3748 BBB2
echo a >> code.txt; git commit -qam a
expect "second probe, command not pinned: refused" 1 'LAND_PROBE' land verify; is "nothing flashed" "" "$(flashed)"
probe 1-2 0483 3748 ""; echo b >> code.txt; git commit -qam b
expect "second probe without a serial still counts" 1 'LAND_PROBE' land verify
fresh "$BP"; expect "second probe, command pinned: flashes" 0 "" land verify; is "pinned serial used" AAA1 "$(flashed)"
fresh "$BP"; git reset -q --hard main; echo d > a.md; git add -A; git commit -qm d
expect "docs do not flash" 0 "" land verify; is "nothing flashed" "" "$(flashed)"
fresh "$BP"; echo '{}' > .mcu-profile.json; git add -A; git commit -qm p
expect "changed flash commands: refused" 1 "allow-bench" land verify; is "nothing flashed" "" "$(flashed)"
expect "user allows this commit" 0 "" land allow-bench; expect "then it flashes" 0 "" land verify; is "flashed" AAA1 "$(flashed)"
fresh "$BP"; git switch -q main; echo '{"flash":"x","testFail":"P"}' > .mcu-profile.json; git add -A; git commit -qm p; env -u CLAUDECODE git push -q origin main; git switch -qC feat
echo '{"flash":"x","testFail":"P","testPass":"OK"}' > .mcu-profile.json; git commit -qam tp; expect "setting testPass needs no user" 0 "" land verify; is "flashed" AAA1 "$(flashed)"
echo '{"flash":"y","testFail":"P","testPass":"OK"}' > .mcu-profile.json; git commit -qam fl; expect "changing the flash command does" 1 "allow-bench" land verify; is "nothing flashed" "" "$(flashed)"
fresh "$BP"; echo 'FLASH->OPTR = 0;' > ob.c; git add -A; git commit -qm ob
expect "option-byte code: refused" 1 "allow-bench" land verify; is "nothing flashed" "" "$(flashed)"
BF='{"base":"main","verify":["true"],"bench":{"probe":"AAA1","commands":["echo $LAND_PROBE >> ../flash.log"],"paths":["fw/"]}}'
fresh "$BF"; expect "change outside bench.paths: no board" 0 "board not needed" land verify; is "nothing flashed" "" "$(flashed)"
mkdir -p fw; echo x > fw/a.c; git add -A; git commit -qm fw; expect "change below bench.paths: board" 0 "" land verify; is "flashed" AAA1 "$(flashed)"
git config --global protocol.file.allow always
git init -q "$T/lib"; (cd "$T/lib" && echo a > a.c && git add -A && git commit -qm a)
fresh "$BP"; git switch -q main; git submodule -q add "$T/lib" lib; git commit -qm sub; env -u CLAUDECODE git push -q origin main; git switch -qC feat
(cd lib && echo 'FLASH->OPTR = 1;' >> a.c && git commit -qam ob); git commit -qam "bump lib"
expect "option bytes inside a submodule: refused" 1 "allow-bench" land verify; is "nothing flashed" "" "$(flashed)"
fresh '{"base":"main","verify":["true"],"bench":{"probe":"AAA1","commands":["false $LAND_PROBE"]}}'
expect "bench failure: refused" 1 "FAILED" land verify; verdict PASS "$(sha)"; expect "and cannot land" 1 "land verify" land

[ "$fails" = 0 ] && echo "land: all passed" || { echo "land: $fails failed" >&2; exit 1; }
