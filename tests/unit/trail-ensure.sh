#!/usr/bin/env bash
# trail-ensure: deterministic Trail-Code setup per project. Uses a stub `trail` that
# logs its arguments. Run: bash tests/run-unit.sh tests/unit/trail-ensure.sh
set -uo pipefail

ENSURE="${ENSURE:-$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)/scripts/trail-ensure.sh}"
T="$(mktemp -d)"; trap 'chmod -R u+w "$T" 2>/dev/null; rm -rf "$T"' EXIT
fails=0
check() { if [ "$2" = "$3" ]; then echo "  ok  $1"; else echo "FAIL: $1: expected [$2] got [$3]" >&2; fails=$((fails + 1)); fi; }

mkdir -p "$T/bin"
cat > "$T/bin/trail" <<'STUB'
#!/bin/sh
echo "$PWD|$*" >> "$TRAIL_LOG"
[ -n "${TRAIL_STDIN_LOG:-}" ] && cat >> "$TRAIL_STDIN_LOG"
[ -n "${TRAIL_STUB_TOUCH:-}" ] && echo '{}' >> "$PWD/$TRAIL_STUB_TOUCH"
[ -n "${TRAIL_STUB_FAIL:-}" ] && exit 1
exit 0
STUB
chmod +x "$T/bin/trail"
export PATH="$T/bin:$PATH" TRAIL_LOG="$T/log"
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t

mkrepo() { git init -q "$1" && (cd "$1" && echo a > a && git add a && git commit -qm init); }
run() { : > "$TRAIL_LOG"; OUT="$("$ENSURE" "$@" 2>&1)"; RC=$?; LOG="$(sed "s|$T/||" "$TRAIL_LOG" | tr '\n' ';')"; }
oneline() { [ "$(printf '%s\n' "$OUT" | wc -l)" = 1 ]; }

mkrepo "$T/plain"
run "$T/plain"
check "plain repo -> init" "plain|init --agents claude --yes;" "$LOG"
check "exit 0" 0 "$RC"; oneline || { echo "FAIL: not exactly one output line: $OUT" >&2; fails=$((fails+1)); }

mkrepo "$T/has"; mkdir "$T/has/.trail"
run "$T/has"
check ".trail present -> build" "has|build;" "$LOG"

mkrepo "$T/optout"; touch "$T/optout/.no-trail"
run "$T/optout"; check ".no-trail -> nothing" "" "$LOG"; check ".no-trail exit 0" 0 "$RC"
mkrepo "$T/envout"
: > "$TRAIL_LOG"; DEV_TRAIL=0 "$ENSURE" "$T/envout" >/dev/null 2>&1; check "DEV_TRAIL=0 -> nothing" "" "$(cat "$TRAIL_LOG")"

mkdir "$T/notgit"; run "$T/notgit"; check "non-git dir -> nothing" "" "$LOG"
HOME="$T/home"; mkdir -p "$HOME"; run "$HOME"; check "\$HOME -> nothing" "" "$LOG"
run /; check "/ -> nothing" "" "$LOG"; check "/ exit 0" 0 "$RC"

mkrepo "$T/subsrc"; mkrepo "$T/super"; mkdir "$T/super/.trail"
(cd "$T/super" && git -c protocol.file.allow=always submodule add -q "$T/subsrc" deps/sub && git commit -qm sub)
run "$T/super"; check "submodules -> follow-submodules" "super|build --follow-submodules;" "$LOG"

mkrepo "$T/nest"; mkdir "$T/nest/.trail"; mkrepo "$T/nest/external/dep"
run "$T/nest"; check "nested repos -> follow-nested-repos" "nest|build --follow-nested-repos;" "$LOG"

mkdir "$T/many"; mkrepo "$T/many/r1"; mkrepo "$T/many/r2"; mkdir "$T/many/r2/.trail"
run "$T/many"
check "folder of repos -> build at parent + init in child without .trail" \
    "many|build;many/r1|init --agents claude --yes;" "$LOG"

mkrepo "$T/failing"
: > "$TRAIL_LOG"; OUT="$(TRAIL_STUB_FAIL=1 "$ENSURE" "$T/failing" 2>&1)"; RC=$?
check "trail failure -> still exit 0" 0 "$RC"
oneline || { echo "FAIL: failure output not one line: $OUT" >&2; fails=$((fails+1)); }

git init -q "$T/nocommit"; run "$T/nocommit"; check "no commits -> init, exit 0" "nocommit|init --agents claude --yes;" "$LOG"; check "no commits rc" 0 "$RC"
mkrepo "$T/detached"; (cd "$T/detached" && git checkout -q --detach)
run "$T/detached"; check "detached HEAD rc" 0 "$RC"

mkrepo "$T/ro"; chmod -R a-w "$T/ro"
run "$T/ro"; check "read-only workspace rc" 0 "$RC"; chmod -R u+w "$T/ro"

mkrepo "$T/mcp"; echo '{}' > "$T/mcp/.mcp.json"; (cd "$T/mcp" && git add .mcp.json && git commit -qm mcp)
head_before="$(git -C "$T/mcp" rev-parse HEAD)"
: > "$TRAIL_LOG"; OUT="$(TRAIL_STUB_TOUCH=.mcp.json "$ENSURE" "$T/mcp" 2>&1)"; RC=$?
check "HEAD unchanged (never commits)" "$head_before" "$(git -C "$T/mcp" rev-parse HEAD)"
case "$OUT" in *".mcp.json"*) check "reports changed pre-existing file" ok ok ;; *) check "reports changed pre-existing file" "mentions .mcp.json" "$OUT" ;; esac
check "nothing staged" "" "$(git -C "$T/mcp" diff --cached --name-only)"

# --- review fixes: opt-out honoured everywhere, folder-of-repos reporting, stdin ---
mkrepo "$T/optroot"; touch "$T/optroot/.no-trail"; mkdir -p "$T/optroot/sub/deep"
run "$T/optroot/sub/deep"; check ".no-trail at the repo root is honoured from a subdirectory" "" "$LOG"
run "$T/optroot/sub"; check ".no-trail at the repo root, session in sub" "" "$LOG"

mkdir "$T/part"; mkrepo "$T/part/r1"; mkrepo "$T/part/r2"; touch "$T/part/r1/.no-trail"
run "$T/part"
check "child with .no-trail: no parent build, opted-out child skipped, other child init" \
    "part/r2|init --agents claude --yes;" "$LOG"

: > "$TRAIL_LOG"; OUT="$("$ENSURE" "$T/part" 2>&1)"
case "$OUT" in *"parent build done"*) check "summary does not claim a skipped parent build" "no claim" "$OUT" ;; *) check "summary does not claim a skipped parent build" ok ok ;; esac

# --- subset of a folder of repos: .no-trail or a .trail-repos list at the parent ---
idx() { jq -c '.children' "$1" 2>/dev/null || echo none; }
mkdir "$T/part3"; for r in a b c; do mkrepo "$T/part3/$r"; mkdir "$T/part3/$r/.trail"; done; touch "$T/part3/b/.no-trail"
run "$T/part3"
check "one .no-trail: the other children are still built" "part3/a|build;part3/c|build;" "$LOG"
check "one .no-trail: parent index lists only the others" '["a","c"]' "$(idx "$T/part3/graft/workspace.json")"

mkdir "$T/list"; for r in a b c d; do mkrepo "$T/list/$r"; done
mkdir "$T/list/a/.trail" "$T/list/.trail"
printf '# the pack\r\n\n  a \nc/   # trailing comment\ngone\n' > "$T/list/.trail-repos"
run "$T/list"
check ".trail-repos: only listed repos are touched" "list/a|build;list/c|init --agents claude --yes;" "$LOG"
check ".trail-repos: index in .trail/cache when the parent has .trail" '["a","c"]' "$(idx "$T/list/.trail/cache/workspace.json")"
check ".trail-repos: exit 0" 0 "$RC"; oneline || { echo "FAIL: not one line: $OUT" >&2; fails=$((fails+1)); }
case "$OUT" in *"2 not in .trail-repos"*) check ".trail-repos: says what was left out" ok ok ;; *) check ".trail-repos: says what was left out" "mentions 2 not listed" "$OUT" ;; esac
case "$OUT" in *"gone"*) check ".trail-repos: names a listed repo that does not exist" ok ok ;; *) check ".trail-repos: names a missing repo" "mentions gone" "$OUT" ;; esac

: > "$T/list/.trail-repos"; run "$T/list"
check "empty .trail-repos -> nothing" "" "$LOG"; check "empty .trail-repos exit 0" 0 "$RC"

mkdir "$T/rep"; mkrepo "$T/rep/c1"; echo base > "$T/rep/c1/.gitignore"
(cd "$T/rep/c1" && git add .gitignore && git commit -qm gi)
: > "$TRAIL_LOG"; OUT="$(TRAIL_STUB_TOUCH=.gitignore "$ENSURE" "$T/rep" 2>&1)"
case "$OUT" in *"c1/.gitignore"*) check "folder of repos reports modified tracked files" ok ok ;;
    *) check "folder of repos reports modified tracked files" "mentions c1/.gitignore" "$OUT" ;; esac
oneline || { echo "FAIL: folder-of-repos output not one line: $OUT" >&2; fails=$((fails+1)); }

# --- the block graft writes into every .gitignore below a folder of repos would leave
#     each repo dirty, and `land` and `dev-queue` stop at a dirty repo ---
graft_block() { printf "\n# graft's local graph cache \342\200\224 regenerable, not committed (run \`graft build\`).\n/graft/\n"; }
mkdir "$T/graft"; for r in none has own; do mkrepo "$T/graft/$r"; done
printf '\n\na\n\n\nnode_modules' > "$T/graft/has/.gitignore"; graft_block > "$T/graft/own/.gitignore"
for r in has own; do (cd "$T/graft/$r" && git add .gitignore && git commit -qm gi); done
graft_block > "$T/graft/none/.gitignore"; graft_block >> "$T/graft/has/.gitignore"
run "$T/graft"
for r in none has own; do
    check "graft's ignore block leaves '$r' clean" "" "$(git -C "$T/graft/$r" status --porcelain)"
    mkdir "$T/graft/$r/graft"; touch "$T/graft/$r/graft/x"
    check "graft/ is still ignored in '$r'" "" "$(git -C "$T/graft/$r" status --porcelain)"
done
check "a .gitignore made only for graft is removed" no "$([ -e "$T/graft/none/.gitignore" ] && echo yes || echo no)"
printf 'mine\n' > "$T/graft/none/.gitignore"; graft_block >> "$T/graft/none/.gitignore"; run "$T/graft"
check "the user's own uncommitted lines stay" "mine" "$(cat "$T/graft/none/.gitignore")"
mkrepo "$T/graft1"; graft_block > "$T/graft1/.gitignore"; run "$T/graft1"
check "same in a single repo" "" "$(git -C "$T/graft1" status --porcelain)"

mkdir "$T/deep"; for r in site sub/fw out; do mkrepo "$T/deep/$r"; graft_block > "$T/deep/$r/.gitignore"; done
touch "$T/deep/out/.no-trail"; run "$T/deep"
check "a repo two levels down is cleaned too" "" "$(git -C "$T/deep/sub/fw" status --porcelain)"
check "an opted-out repo is left alone" "?? .gitignore" "$(git -C "$T/deep/out" status --porcelain -- .gitignore)"

settings_block() { printf "\n# graft's local repository settings \342\200\224 not committed.\n/.graft/\n"; }
mkdir "$T/two"; for r in both one; do mkrepo "$T/two/$r"; done
{ echo node_modules; graft_block; } > "$T/two/one/.gitignore"; (cd "$T/two/one" && git add -A && git commit -qm gi)
{ graft_block; settings_block; } > "$T/two/both/.gitignore"; settings_block >> "$T/two/one/.gitignore"; run "$T/two"
for r in both one; do mkdir "$T/two/$r/.graft"; touch "$T/two/$r/.graft/x"
    check "graft's settings block leaves '$r' clean" "" "$(git -C "$T/two/$r" status --porcelain)"; done

mkrepo "$T/stdin"; : > "$T/stdin.log"
: > "$TRAIL_LOG"; echo SECRET-HOOK-INPUT | TRAIL_STDIN_LOG="$T/stdin.log" "$ENSURE" "$T/stdin" >/dev/null 2>&1
check "hook stdin is not passed on to trail" "" "$(cat "$T/stdin.log")"

# --- lock: a second run while one holds the lock skips at once, exit 0 ---
export TRAIL_ENSURE_LOCK="$T/lock"
mkrepo "$T/locked"
exec 8>>"$TRAIL_ENSURE_LOCK"; flock 8
run "$T/locked"
check "locked -> nothing run" "" "$LOG"; check "locked exit 0" 0 "$RC"
case "$OUT" in *"another trail-ensure"*) check "locked says why" ok ok ;; *) check "locked says why" "mentions another run" "$OUT" ;; esac
flock -u 8; exec 8>&-

# --- watch: a repo cloned into the workspace mid-session gets set up ---
waitlog() { # pattern seconds
    local _; for _ in $(seq 1 "$2"); do grep -q "$1" "$TRAIL_LOG" 2>/dev/null && return 0; sleep 0.5; done; return 1; }
mkdir "$T/ws"; mkrepo "$T/ws/old"; mkdir "$T/ws/old/.trail"
: > "$TRAIL_LOG"
DEV_TRAIL_WATCH_INTERVAL=1 "$ENSURE" --watch "$T/ws" > "$T/watch.out" 2>&1 & wpid=$!
sleep 3
check "watch: settled workspace, nothing new -> nothing run" "" "$(cat "$TRAIL_LOG")"
# Half-finished clone: .git present, no HEAD yet -> must not trigger.
git init -q "$T/ws/new"; echo a > "$T/ws/new/a"
sleep 3
check "watch: repo without HEAD (mid-clone) -> nothing run" "" "$(cat "$TRAIL_LOG")"
(cd "$T/ws/new" && git add a && git commit -qm init)
if waitlog "ws/new|init --agents claude --yes" 20; then check "watch: new repo -> init in it" ok ok
else check "watch: new repo -> init in it" "ws/new init" "$(cat "$TRAIL_LOG")"; fi
grep -q "^$T/ws|build" "$TRAIL_LOG" && check "watch: parent map rebuilt" ok ok || check "watch: parent map rebuilt" "ws build" "$(cat "$TRAIL_LOG")"
n="$(grep -c 'ws/new|init' "$TRAIL_LOG")"; sleep 4
check "watch: init runs once, not on every poll" "$n" "$(grep -c 'ws/new|init' "$TRAIL_LOG")"
kill "$wpid" 2>/dev/null; wait "$wpid" 2>/dev/null
: > "$TRAIL_LOG"; DEV_TRAIL=0 timeout 5 "$ENSURE" --watch "$T/ws" >/dev/null 2>&1
check "watch: DEV_TRAIL=0 exits at once" 0 "$?"

[ "$fails" -eq 0 ] || { echo "$fails failure(s)" >&2; exit 1; }
echo "trail-ensure: all passed"
