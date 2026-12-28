#!/usr/bin/env bash
# dev-queue: hand over feature requests; one unattended Claude session works off each.
#
#   dev-queue add [--after <id>[,<id>]] "<request>"
#                                   queue a request ("-" reads stdin). --after: it needs those tasks done first
#   dev-queue status                short: the worker, open tasks, questions, the last results
#   dev-queue list                  every task, its state and what came of it
#   dev-queue show <id>             one task: its request file and what came of it
#   dev-queue after <id> [<id>...]  change what a waiting task waits for (none: nothing)
#   dev-queue cancel <id>           drop a task that is not running
#   dev-queue run [--once]          work the queue here; --once stops when nothing can run
#   dev-queue watch                 the same as dev-agents: chat, worker, checker, checks
#   dev-queue bar                   counts for a status bar
#   dev-queue chat-hook             Claude Code hook of the chat in dev-agents (DEV_ROLE=chat)
#   dev-queue answer <id> "<text>"  answer a blocked task, or tell a failed one what to do; it is queued again
#
# One task at a time. A request may touch several repos below the workspace. This script
# uses no tokens. It does not believe "done": it looks whether the work is on origin.
# A blocked or failed task is set aside with its question, and the next one starts, except
# tasks that wait for it. A request that starts with "## Request" is kept as it is.
# The session waits for the 5-hour limit by itself; if this script dies, `run` resumes.
#
# Env: DEV_QUEUE_ROOT  workspace (default: /workspace, else this repo or directory)
#      DEV_NOTIFY_URL  gets a short POST when a task ends (e.g. an ntfy topic URL)
# State: <workspace>/.claude-notes/queue/<id>/: request.md, state, note, after (ids), result
# (repo, branch, commit, landed|branch), progress.md (the worker's notes). Tests: tests/unit/dev-queue.sh
set -uo pipefail

if [ -n "${DEV_QUEUE_ROOT:-}" ]; then ROOT="$DEV_QUEUE_ROOT"
elif [ -d /workspace ]; then ROOT=/workspace
else ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"; fi
ROOT="$(cd "$ROOT" 2>/dev/null && pwd -P)" || { echo "dev-queue: no such directory" >&2; exit 1; }
Q="$ROOT/.claude-notes/queue"
MAX_WAIT_MS=19800000   # 5.5 h: waits out the 5-hour limit, not a weekly one
POLL="${DEV_QUEUE_POLL:-3}"
RETRY="${DEV_QUEUE_RETRY:-300}"   # Claude did not start: try again after this many seconds
export DEV_QUEUE=1      # claude-usage: stop at 90 % used, not at a projection

die() { echo "dev-queue: $*" >&2; exit 1; }
say() { echo "[$(date +%T)] $*"; }
state() { cat "$Q/$1/state" 2>/dev/null; }
end() { # end <id> <state> <note>
    echo "$3" > "$Q/$1/note"; echo "$2" > "$Q/$1/state"
    say "task $1: $2. $3"; printf '\a'
    [ -z "${DEV_NOTIFY_URL:-}" ] || curl -fsS -m 10 --data-raw "task $1 $2: ${3:0:300}" "$DEV_NOTIFY_URL" >/dev/null 2>&1 || true
}

num() { [[ "${1:-}" =~ ^[0-9]+$ ]] && printf %03d "$((10#$1))"; }
title() { awk 'NR > 1 && NF { print; exit }' "$Q/$1/request.md" 2>/dev/null | cut -c1-"${2:-90}"; }
waits() { # what task $1 still waits for: "003 (blocked) 004 (queued)"
    local a s out=""
    for a in $(cat "$Q/$1/after" 2>/dev/null); do s="$(state "$a")"; [ "$s" = "done" ] || out+="$a (${s:-gone}) "; done
    echo "${out% }"
}
needs() { # needs <a> <b>: does a wait for b, directly or not?
    local x
    for x in $(cat "$Q/$1/after" 2>/dev/null); do [ "$x" = "$2" ] || needs "$x" "$2" && return 0; done
    return 1
}
ids() { # check and normalise ids: "3,4" -> "003 004"
    local a n out="" list="$*"
    for a in ${list//,/ }; do n="$(num "$a")" && [ -f "$Q/$n/state" ] || die "no such task: $a"; out+="$n "; done
    echo "${out% }"
}
add() {
    local text id=0 d after=""
    if [ "${1:-}" = --after ]; then after="$(ids "${2:-}")" || exit 1; [ -n "$after" ] || die "--after needs a task id"; shift 2; fi
    text="$*"
    [ "$text" = - ] && text="$(cat)"
    [ -n "${text//[[:space:]]/}" ] || die 'give the request: dev-queue add "<what you want>"'
    mkdir -p "$Q" && echo '*' > "$Q/.gitignore" || die "cannot write $Q"
    for d in "$Q"/[0-9]*/; do [ -d "$d" ] && d="$(basename "$d")" && [ $((10#$d)) -gt "$id" ] && id=$((10#$d)); done
    while :; do id=$((id + 1)); d="$Q/$(printf %03d "$id")"; mkdir "$d" 2>/dev/null && break; [ -d "$d" ] || die "cannot write $d"; done
    case "$text" in
        "## Request"*) printf '%s\n' "$text" ;;
        *) printf "## Request (the user's exact words)\n\n%s\n" "$text" ;;
    esac > "$d/request.md"
    [ -z "$after" ] || echo "$after" > "$d/after"
    git rev-parse --show-toplevel > "$d/from" 2>/dev/null || pwd -P > "$d/from"
    echo queued > "$d/state"
    id="$(basename "$d")"; echo "queued as $id${after:+, after $after}"
    running || echo "The worker is NOT running. The user starts it with 'dev-queue run' in the WORKER pane, or with dev-agents."
}
running() { [ -d "$Q" ] && ! flock -ns "$Q/.lock" true 2>/dev/null; }
after() {
    local id new x; id="$(ids "${1:-}")" || exit 1; [ -n "$id" ] || die "usage: dev-queue after <id> [<id>...]"; shift
    case "$(state "$id")" in queued|blocked|failed) ;; *) die "task $id is $(state "$id")" ;; esac
    new="$(ids "$*")" || exit 1
    for x in $new; do [ "$x" != "$id" ] && ! needs "$x" "$id" || die "task $x waits for $id itself"; done
    if [ -n "$new" ]; then echo "$new" > "$Q/$id/after"; else rm -f "$Q/$id/after"; fi
    echo "$id waits for: ${new:-nothing}"
}
cancel() {
    local id d w=""; id="$(ids "${1:-}")" || exit 1; [ -n "$id" ] || die "usage: dev-queue cancel <id>"
    case "$(state "$id")" in queued|blocked|failed) ;; *) die "task $id is $(state "$id")" ;; esac
    echo cancelled > "$Q/$id/state"; echo "cancelled $id"
    for d in "$Q"/[0-9]*/; do d="$(basename "$d")"; [ "$(state "$d")" = queued ] && grep -qw "$id" "$Q/$d/after" 2>/dev/null && w+="$d "; done
    [ -z "$w" ] || echo "These wait for it and will not start: ${w% }. Cancel them too, or 'dev-queue after <id>' to free them."
}
show() {
    local id; id="$(ids "${1:-}")" || exit 1; [ -n "$id" ] || die "usage: dev-queue show <id>"
    echo "task $id: $(state "$id"). $(cat "$Q/$id/note" 2>/dev/null)"
    [ ! -s "$Q/$id/after" ] || echo "after: $(cat "$Q/$id/after")"
    [ ! -s "$Q/$id/result" ] || sed 's/^/result: /' "$Q/$id/result"
    echo "file: $Q/$id/request.md"; echo; cat "$Q/$id/request.md"
}
status() { # read by the chat after every /clear, so keep it short
    local d id s w open="" ended="" run="" mine
    for d in "$Q"/[0-9]*/; do
        [ -f "$d/state" ] || continue
        id="$(basename "$d")"; s="$(state "$id")"
        case "$s" in
            done|cancelled) [ "$s" = cancelled ] || ended+="$id  $(title "$id" 70) -> $(cut -c1-160 "$d/note" 2>/dev/null)"$'\n'; continue ;;
            running) run="$id" ;;
        esac
        w=""; [ "$s" != queued ] || w="$(waits "$id")"
        open+="$id  $s${w:+, waits for $w}: $(title "$id")"$'\n'
        [ "$s" = queued ] || [ "$s" = running ] || open+="       $(tr '\n' ' ' < "$d/note" 2>/dev/null | cut -c1-1200)"$'\n'
    done
    if ! running; then echo "Worker: NOT RUNNING. The user starts it with 'dev-queue run' in the WORKER pane."
    elif [ -s "$Q/hold" ]; then echo "Worker: ON HOLD. $(cat "$Q/hold")"
    elif [ -n "$run" ]; then
        echo "Worker: running task $run in $ROOT. Files and branches there are in the middle of its work."
        mine="$(awk -F'\t' -v none="$(cksum < /dev/null | tr -d ' ')" '$3 != none { print $4 }' "$Q/$run/before" 2>/dev/null | paste -sd' ')"
        [ -z "$mine" ] || echo "Uncommitted changes that were there before task $run (the user's): $mine"
    else echo "Worker: idle."; fi
    echo "Open tasks:"; printf '%s' "${open:-  none
}"
    [ -z "$ended" ] || { echo "Last finished:"; tail -n 3 <<< "${ended%$'\n'}"; }
}
bar() {
    local d q=0 r=0 b=0 out=""
    for d in "$Q"/[0-9]*/; do case "$(cat "$d/state" 2>/dev/null)" in queued) q=$((q + 1)) ;; running) r=$((r + 1)) ;; blocked|failed) b=$((b + 1)) ;; esac; done
    [ "$r" = 0 ] || out+="$r running, "; [ "$q" = 0 ] || out+="$q waiting, "; [ "$b" = 0 ] || out+="$b NEED YOU, "
    if ! running; then out+="worker off, "; elif [ -s "$Q/hold" ]; then out+="ON HOLD, "; fi
    echo "tasks: ${out:-none, }" | sed 's/, $//'
}
chat_hook() { # SessionStart: role and summary. PreToolUse: the chat leaves the project alone
    [ "${DEV_ROLE:-}" = chat ] || exit 0
    local in tool cmd
    in="$(cat)"
    if [ "$(jq -r '.hook_event_name // empty' <<< "$in" 2>/dev/null)" = PreToolUse ]; then
        tool="$(jq -r '.tool_name // empty' <<< "$in")"; cmd="$(jq -r '.tool_input.command // empty' <<< "$in")"
        # A request may quote any command, so commands that talk to the queue are not looked at.
        if [ "$tool" = Bash ]; then
            [[ "$cmd" != *dev-queue* ]] || exit 0
            grep -qE '(^|[;&|(]|&&)[[:space:]]*((git([[:space:]]+-C[[:space:]]+[^[:space:]]+)?[[:space:]]+(add|am|apply|checkout|cherry-pick|clean|commit|merge|mv|pull|push|rebase|reset|restore|revert|rm|stash|switch))|land|mcu[[:space:]]+(build|flash|test|hostTest))([[:space:]]|$)' <<< "$cmd" || exit 0
        fi
        jq -n '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:"This is the chat: the background worker owns the project folder and may be in the middle of a task. Queue the change instead (skill intake, section \"In the chat\"): dev-queue add."}}'
        exit 0
    fi
    cat <<TXT
You are the CHAT of a dev-agents window. You take tasks and queue them; a background worker does them
one by one in this same folder. You do not edit files, build, flash, or change branches here, not even
for a small change. The user may clear this conversation after every message, so everything a task
needs goes into its request. Keep your own reading and answers short.
- New task: skill intake, section "In the chat". Several unrelated tasks: queue each one by itself.
- Answer to a task's question: dev-queue answer <id> "<their words>".
- Details: dev-queue show <id>. Also: dev-queue cancel <id>, dev-queue after <id> [<id>...].
- If a task below needs the user, tell them in your first reply.

$(status)
TXT
}
list() {
    local d id
    for d in "$Q"/[0-9]*/; do
        [ -f "$d/state" ] || continue
        id="$(basename "$d")"
        printf '%s  %-8s %s\n' "$id" "$(state "$id")" "$(title "$id")"
        [ ! -s "$d/note" ] || sed 's/^/              /' "$d/note"
    done
}
answer() {
    local id; id="$(printf %03d "$((10#${1:-0}))" 2>/dev/null)"
    [ -n "${2:-}" ] || die 'usage: dev-queue answer <id> "<text>"'
    case "$(state "$id")" in blocked|failed) ;; *) die "task $id is not blocked or failed" ;; esac
    printf '\n## Answer from the user\n\n%s\n' "$2" >> "$Q/$id/request.md"
    echo "$2" > "$Q/$id/answer"; rm -f "$Q/$id/note"; echo queued > "$Q/$id/state"
    echo "queued again as $id"
}

# ------------------------------------------------------------------------- repos
repos() { find "$ROOT" -maxdepth 4 -name node_modules -prune -o -name .git -type d -printf '%h\n' 2>/dev/null | sort; }
# Written by tools around the work, never part of a change. Same list as in land.sh.
IGNORE=(':(exclude).trail' ':(exclude).claude' ':(exclude).claude-notes' ':(exclude).superpowers' ':(exclude).mcp.json' ':(exclude).ignore')
dirty() { git -C "$1" status --porcelain -- . "${IGNORE[@]}" 2>/dev/null; }
snapshot() { # sha, branch, checksum of uncommitted changes, path
    local r
    while IFS= read -r r; do
        printf '%s\t%s\t%s\t%s\n' "$(git -C "$r" rev-parse -q --verify HEAD || echo none)" "$(git -C "$r" branch --show-current)" "$(dirty "$r" | cksum | tr -d ' ')" "$r"
    done < <(repos)
}
heads() { # sha, branch, "moved", path: every local branch
    local r
    while IFS= read -r r; do
        git -C "$r" for-each-ref --sort=-committerdate --format="%(objectname)%09%(refname:short)%09moved%09$r" refs/heads
    done < <(repos)
}
results() { # repos the task changed; also one it left on the old branch after committing to another
    local c; c="$(changed "$1")"
    [ -z "$c" ] || printf '%s\n' "$c"
    [ -f "$Q/$1/heads" ] || return 0
    heads | grep -vxFf "$Q/$1/heads" | awk -F'\t' -v c="$c" 'BEGIN { n = split(c, l, "\n"); for (i = 1; i <= n; i++) { split(l[i], f, "\t"); seen[f[4]] = 1 } } !seen[$4]++'
}
changed() { snapshot | grep -vxFf "$Q/$1/before"; }
base_of() {
    jq -er '.base // empty' "$1/.land.json" 2>/dev/null || git -C "$1" symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##'
}
settle() { # after a task: put the repos back on the branch they were on. 1 = a repo is left dirty
    local sha branch r was rc=0
    while IFS=$'\t' read -r sha branch _ r; do
        if [ -n "$(dirty "$r")" ]; then say "$r has uncommitted changes"; rc=1; continue; fi
        was="$(awk -F'\t' -v r="$r" '$4 == r { print $2 }' "$Q/$1/before")"
        [ -z "$was" ] || [ "$was" = "$branch" ] || git -C "$r" switch -q "$was"
    done < <(changed "$1")
    return "$rc"
}
pushed() { # is commit $2 of repo $1 on origin? (a branch that lives only here is lost with the disk)
    [ -n "$(git -C "$1" branch -r --contains "$2" --list 'origin/*' 2>/dev/null)" ] && echo pushed || echo "NOT PUSHED"
}
judge() { # the session says DONE: is it?
    local sha branch what r base how note="" bad=""
    : > "$Q/$1/result"
    while IFS=$'\t' read -r sha branch what r; do
        base="$(base_of "$r")"; how=branch
        [ "$sha" != "$(git -C "$r" rev-parse -q --verify "origin/$base")" ] || how=landed
        printf '%s\t%s\t%s\t%s\n' "$r" "$branch" "$sha" "$how" >> "$Q/$1/result"
        if [ "$what" != moved ] && [ -n "$(dirty "$r")" ]; then bad+="uncommitted changes in $r; "
        elif ! git -C "$r" remote get-url origin >/dev/null 2>&1; then note+="${r#"$ROOT"/}: on branch $branch, not landed (repo has no remote); "
        elif [ ! -f "$r/.land.json" ]; then note+="${r#"$ROOT"/}: on branch $branch, $(pushed "$r" "$sha"), not landed (repo has no .land.json); "
        elif [ "$how" = landed ]; then note+="${r#"$ROOT"/}: landed ${sha:0:10}; "
        else bad+="${r#"$ROOT"/}: ${sha:0:10} on $branch is not on origin/$base; "; fi
    done < <(results "$1")
    [ -n "$note$bad" ] || bad="it reported done, but no repo has a new commit"
    if [ -n "$bad" ]; then end "$1" failed "${bad%; } ${note%; }"; else end "$1" "done" "${note%; }"; fi
}

# ------------------------------------------------------------------------- one task
wait_pace() { # 0 if it had to wait
    local waited=1
    command -v claude-usage >/dev/null || return 1
    while timeout "${DEV_QUEUE_PACE_TIMEOUT:-60}" claude-usage pace 2>/dev/null | grep -q '^VERDICT=CRITICAL'; do
        [ "$waited" = 0 ] || say "usage pace is CRITICAL; waiting for the window to reset (90 % is used; the rest is yours)"
        waited=0; sleep "${DEV_QUEUE_PACE_POLL:-600}"
    done
    return "$waited"
}
session() { # session <id> <prompt> : prints the final message; 1 = the session itself failed
    local d="$Q/$1" how
    command -v heal-claude-json >/dev/null && heal-claude-json
    if [ -s "$d/session" ]; then how=--resume; else cat /proc/sys/kernel/random/uuid > "$d/session"; how=--session-id; fi
    # An API key in the environment would be billed instead of the subscription.
    ( cd "$ROOT" && env -u DEV_ROLE -u ANTHROPIC_API_KEY -u ANTHROPIC_AUTH_TOKEN DEV_NOTES_FILE="$d/progress.md" CLAUDE_CODE_RETRY_WATCHDOG=1 \
        CLAUDE_CODE_RETRY_WATCHDOG_MAX_USAGE_LIMIT_WAIT_MS="$MAX_WAIT_MS" CLAUDE_CODE_PRINT_BG_WAIT_CEILING_MS=3600000 \
        claude -p "$2" "$how" "$(cat "$d/session")" --permission-mode auto --permission-prompts none \
        --output-format stream-json --verbose < /dev/null 2> "$d/stderr" ) | tee "$d/last.jsonl" | agent-feed stream >&2
    jq -ers 'map(select(.type == "result")) | last | if . == null or .is_error then error("failed") else .result // "" end' "$d/last.jsonl" 2>/dev/null
}
builds_on() { # for the prompt: the tasks before this one and what they left
    local a
    [ -s "$Q/$1/after" ] || return 0
    printf '\nIt builds on these finished tasks (section "Builds on another task"):\n'
    for a in $(cat "$Q/$1/after"); do
        echo "- task $a: $Q/$a/request.md"
        while IFS=$'\t' read -r r b s how; do
            if [ "$how" = landed ]; then echo "  $r: landed on the base branch as ${s:0:10}"
            else echo "  $r: NOT on the base branch. Branch $b, commit ${s:0:10}: start there"; fi
        done < "$Q/$a/result"
    done 2>/dev/null
}
task() { # 1 = Claude does not run, 2 = leftovers: the next task must not start
    local id="$1" d="$Q/$1" prompt out last tries=0
    say "task $id: $(title "$id" 100)"
    [ -f "$d/before" ] && [ ! -s "$d/answer" ] || { snapshot > "$d/before"; heads > "$d/heads"; }
    if [ -s "$d/answer" ]; then prompt="The user answered (also in the request file): $(cat "$d/answer")
Go on with queued task $id, on the branch you left. End with a TASK line."
    elif [ -s "$d/session" ]; then prompt="You were interrupted. Check the state of the repos, then go on with queued task $id. End with a TASK line."
    else prompt="Queued task $id. Use the intake skill, section \"Queued tasks\". Nobody is here to answer.
Request file: $d/request.md
Queued from: $(cat "$d/from")$(builds_on "$id")"; fi
    rm -f "$d/answer"; echo running > "$d/state"
    while :; do
        wait_pace
        if ! out="$(session "$id" "$prompt")"; then
            tries=$((tries + 1))
            if [ "$tries" -ge 2 ]; then
                echo queued > "$d/state"
                say "Claude does not run: $(tail -c 300 "$d/stderr") $(tail -n 1 "$d/last.jsonl" | jq -r '.result // empty' 2>/dev/null | cut -c1-300)"
                return 1
            fi
            grep -q 'No conversation found' "$d/stderr" "$d/last.jsonl" && rm -f "$d/session" && prompt="Queued task $id was interrupted and its session is lost. Use the intake skill, section \"Queued tasks\". Look for its branch in the repos first.
Request file: $d/request.md$(builds_on "$id")"
            continue
        fi
        last="$(grep -v '^[[:space:]]*$' <<< "$out" | tail -1 | tr -d '*`\r')"
        case "$last" in
            "TASK: DONE"*) judge "$id"; break ;;
            "TASK: BLOCKED"*) end "$id" blocked "${last#TASK: BLOCKED}"; break ;;
            "TASK: PAUSED"*) prompt="Go on with queued task $id. End with a TASK line."; wait_pace && continue ;;
            *) prompt="Your last message had no TASK line. Finish queued task $id, or say why you cannot. End with a TASK line." ;;
        esac
        tries=$((tries + 1))
        [ "$tries" -lt 3 ] || { end "$id" failed "the session kept stopping without a result: ${last:0:200}"; break; }
    done
    settle "$id" || return 2
}
hold() { # hold <why> <id> [--once] : in the background nobody restarts this, so wait and go on
    local msg="Claude does not start (see the WORKER pane; often the login). Trying again every $((RETRY / 60)) min."
    [ "$1" = 1 ] || msg="Task $2 ended with uncommitted changes, which the next task would mix with: commit or remove them. It goes on by itself then."
    say "$msg"; printf '\a'
    [ "${3:-}" != --once ] || exit 1
    echo "$msg" > "$Q/hold"
    if [ "$1" = 1 ]; then sleep "$RETRY" 9>&-; else until settle "$2" >/dev/null 9>&-; do sleep "$POLL" 9>&-; done; fi
    rm -f "$Q/hold"
}
run() {
    local d id idle=0 rc
    command -v claude >/dev/null || die "claude is not on PATH"
    mkdir -p "$Q"; exec 9> "$Q/.lock"; flock -w 2 9 || die "already running for $ROOT"
    rm -f "$Q/hold"
    while :; do
        id=""
        for d in "$Q"/[0-9]*/; do
            [ -f "$d/state" ] || continue
            case "$(cat "$d/state")" in
                running) id="$(basename "$d")"; break ;;
                queued) [ -n "$(waits "$(basename "$d")")" ] || { id="$(basename "$d")"; break; } ;;
            esac
        done
        if [ -n "$id" ]; then
            idle=0; rc=0; task "$id" 9>&- || rc=$?
            [ "$rc" = 0 ] || hold "$rc" "$id" "${1:-}"
            continue
        fi
        [ "${1:-}" != --once ] || return 0
        [ "$idle" = 1 ] || say "waiting for tasks: dev-queue add \"...\""
        idle=1; sleep "$POLL"
    done
}

case "${1:-}" in
    add) shift; add "$@" ;; list) list ;; status) status ;; show|cancel) "$1" "${2:-}" ;;
    after) shift; after "$@" ;; bar) bar ;; chat-hook) chat_hook ;; answer) shift; id="${1:-}"; shift; answer "$id" "$*" ;;
    run) shift; run "$@" ;; watch) exec dev-agents "$ROOT" ;;
    -h|--help|help|"") sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//' ;;
    *) die "unknown command '$1' (add|status|list|show|answer|after|cancel|run|watch)" ;;
esac
