#!/usr/bin/env bash
# land: the only way a change made by Claude reaches origin/<base> in an opted-in repo.
#
#   land verify       run the repo's own checks (and the board, if configured) on HEAD
#   land check "<request>"  start the checker on HEAD in its dev-agents pane, wait, print its report
#                     (<request>: the user's words, or a file whose text the checker gets)
#   land              push HEAD to origin/<base>, if it was verified and the checker passed it
#   land status       what this repo and commit still need
#   land init         install the pre-push hook; print a .land.json to start from
#   land reset        USER ONLY: forget the checker's verdicts on this branch
#   land allow-bench  USER ONLY: allow HEAD to be flashed although it touches flash settings
#   land hook         Claude Code hook (SubagentStop, Stop: record verdict; PreToolUse: guard)
#
# .land.json (read from origin/<base>, so a change cannot loosen its own gate; it may bring
# the first one, or add checks to it):
#   { "base": "main", "verify": ["cmd", ...],
#     "bench": { "probe": "<USB serial>", "commands": ["cmd using $LAND_PROBE", ...],
#                "paths": ["fw/"] } }     (paths: optional, only changes below them need the board)
#
# State is keyed by commit, so any new commit needs a new check. This guards against
# mistakes; it is not a security boundary. Tests: tests/unit/land.sh.
# Exit codes: 0 fine, 1 refused or FAIL, 3 repo not opted in, 4 checker still working.
set -uo pipefail

STATE="${LAND_STATE:-${XDG_CACHE_HOME:-$HOME/.cache}/land}"
SYSFS="${LAND_SYSFS:-/sys/bus/usb/devices}"
MAX_FAILS=3
# Written by tools around the work, never part of a change.
IGNORE=(':(exclude).trail' ':(exclude).claude' ':(exclude).claude-notes' ':(exclude).superpowers' ':(exclude).mcp.json' ':(exclude).ignore')

say() { echo "land: $*"; printf '%s [%s] %s\n' "$(date +%T)" "$REPO_NAME" "$*" >> "$LIVE" 2>/dev/null; }
refuse() { say "REFUSED: $*" >&2; exit 1; }

# ------------------------------------------------------------------------- hooks
candidates() { # opted-in repos a command run in $1 could touch: its own, or direct children
    local top d
    top="$(git -C "$1" rev-parse --show-toplevel 2>/dev/null)"
    if [ -n "$top" ]; then [ -f "$top/.land.json" ] && echo "$top"; return; fi
    for d in "$1"/*/; do [ -f "$d/.land.json" ] && echo "${d%/}"; done
}
deny() {
    jq -n --arg r "$1" '{hookSpecificOutput:{hookEventName:"PreToolUse",permissionDecision:"deny",permissionDecisionReason:$r}}'
    exit 0
}
last_line() { grep -v '^[[:space:]]*$' | tail -1 | tr -d '*`\r'; }
code_only() { # drop heredoc bodies and quoted text, which are data and not commands
    python3 -c '
import re, sys
s = sys.stdin.read()
s = re.sub(r"<<-?\s*([\x27\"]?)(\w+)\1(.*?)\n.*?^\s*\2\s*$", r"\3", s, flags=re.S | re.M)
print(re.sub(r"\x27[^\x27]*\x27|\"(?:\\.|[^\"\\])*\"", "Q", s, flags=re.S))'
}
hook() { # always exits 0
    local in event line cwd tool cmd repo r found transcript
    in="$(cat)"; event="$(jq -r '.hook_event_name // empty' <<< "$in" 2>/dev/null)" || exit 0
    case "$event" in
    SubagentStop|Stop) # Stop: the checker as a session of its own (land check)
        [ "$(jq -r '.agent_type // empty' <<< "$in")" = checker ] || exit 0
        # The report is the last message or, in auto mode, the argument of a final
        # SubagentHandback call, which only the transcript has. FAIL wins over PASS.
        mkdir -p "$STATE/verdict" "$STATE/report"
        found=0
        while IFS= read -r line; do
            [[ "$line" =~ ^VERDICT:\ (PASS|FAIL)\ ([0-9a-f]{40})[[:space:]]*$ ]] || continue
            r="$STATE/verdict/${BASH_REMATCH[2]}"
            jq -r '.last_assistant_message // empty' <<< "$in" > "$STATE/report/${BASH_REMATCH[2]}"
            [ "$(cat "$r" 2>/dev/null)" = FAIL ] || echo "${BASH_REMATCH[1]}" > "$r"
            found=1
        done < <(
            jq -r '.last_assistant_message // empty' <<< "$in" | last_line
            transcript="$(jq -r '.agent_transcript_path // empty' <<< "$in")"
            [ -f "$transcript" ] && jq -rRn '[inputs | fromjson? | select(.type == "assistant") | .message.content
                | arrays[] | select(.type == "tool_use" and .name == "SubagentHandback") | .input.message | strings] | last // empty' \
                "$transcript" 2>/dev/null | last_line
        )
        # tell a waiting `land check` that the session stopped for good without a verdict
        if [ "$found" = 0 ] && [ -n "${LAND_CHECK_SHA:-}" ] && [ "$(jq '.background_tasks // [] | length' <<< "$in")" = 0 ]; then
            touch "$STATE/report/$LAND_CHECK_SHA.none"
        fi ;;
    PreToolUse)
        cwd="$(jq -r '.cwd // empty' <<< "$in")"; tool="$(jq -r '.tool_name // empty' <<< "$in")"
        if [ "$tool" = Bash ]; then
            cmd="$(jq -r '.tool_input.command // empty' <<< "$in")"
            grep -qE '(^|[;&|(]|[[:space:]]/?[^[:space:]]*/)[[:space:]]*land[[:space:]]+(reset|allow-bench|hook)' <<< "$(code_only <<< "$cmd")" \
                && deny "Only the user may run this. Report to them and ask them to type it with a leading '!'."
            grep -qE 'push.*--no-verify|--no-verify.*push|gh[[:space:]]+pr[[:space:]]+merge|gh[[:space:]]+api.*(/merge|git/refs)|LAND_(SHA|STATE|SYSFS)=|core\.hooksPath' <<< "$cmd" || exit 0
            [ -n "$(candidates "$cwd")" ] && deny "This repo lands changes only through 'land' (skill: land)."
        else
            repo="$(jq -r '"\(.tool_input.owner // "")/\(.tool_input.repo // "")"' <<< "$in")"
            while IFS= read -r r; do
                [ -n "$r" ] || continue
                case "$(git -C "$r" remote get-url origin 2>/dev/null)" in
                    *[:/]"$repo"|*[:/]"$repo".git) deny "This repo lands changes only through 'land' (skill: land)." ;;
                esac
            done <<< "$(candidates "$cwd")"
        fi ;;
    esac
    exit 0
}
[ "${1:-}" = hook ] && hook

# ------------------------------------------------------------------------- repo
TOP="$(git rev-parse --show-toplevel 2>/dev/null)" || { echo "land: not in a git repo" >&2; exit 3; }
CALLER="$PWD"
cd "$TOP" || exit 3
REPO_NAME="$(basename "$TOP")"
mkdir -p "$STATE/live" || exit 1
LIVE="$STATE/live/$REPO_NAME.log"      # shown by `dev-agents`

install_hook() {
    local f path
    path="$(git config core.hooksPath)" && [ -n "$path" ] && { echo "land: core.hooksPath is set ($path); add the pre-push check there yourself" >&2; return 1; }
    f="$(git rev-parse --git-path hooks)/pre-push"
    if [ -e "$f" ] && ! grep -q 'installed by land' "$f"; then
        echo "land: $f already exists and is left alone; merge the land check into it yourself" >&2; return 1
    fi
    mkdir -p "$(dirname "$f")"
    cat > "$f" <<HOOK
#!/bin/sh
# installed by land: Claude may push the base branch and tags only through \`land\`.
# Pushes you make yourself (no CLAUDECODE in the environment) are not checked.
[ "\${CLAUDECODE:-}" = 1 ] || exit 0
while read -r _ sha ref _; do
    case "\$ref" in
        refs/heads/$1) [ -n "\${LAND_SHA:-}" ] && [ "\$LAND_SHA" = "\$sha" ] && continue ;;
        refs/tags/*) ;;
        *) continue ;;
    esac
    echo "pre-push: \$ref is pushed only through 'land' (or by the user, from their own terminal)" >&2
    exit 1
done
HOOK
    chmod +x "$f"
}

stricter() { # does config $2 keep everything config $1 demands? (it may add checks)
    jq -en --argjson a "$1" --argjson b "${2:-null}" '
        ($b | type == "object") and $a.base == $b.base and (($a.verify - $b.verify) == [])
        and ($a.bench == null or ($b.bench != null and $a.bench.probe == $b.bench.probe
             and $a.bench.paths == $b.bench.paths and (($a.bench.commands - $b.bench.commands) == [])))' >/dev/null 2>&1
}
load() { # fetch, then read the config from origin/<base>
    local guess new
    guess="$(jq -r '.base // empty' .land.json 2>/dev/null)"
    [ -n "$guess" ] || guess="$(git symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##')"
    if [ -z "$guess" ] || ! git fetch -q origin "+refs/heads/$guess:refs/remotes/origin/$guess" 2>/dev/null \
       || ! { CFG="$(git show "origin/$guess:.land.json" 2>/dev/null)" || CFG="$(git show HEAD:.land.json 2>/dev/null)"; }; then
        echo "land: $REPO_NAME is not opted in (no .land.json on origin/${guess:-?}, or origin is unreachable). Stop at the branch and report." >&2
        exit 3
    fi
    BASE="$(jq -r '.base // empty' <<< "$CFG" 2>/dev/null)"
    [ "$BASE" = "$guess" ] || refuse ".land.json on origin/$guess names base '$BASE'"
    new="$(git show HEAD:.land.json 2>/dev/null)"
    if [ "$new" != "$CFG" ] && stricter "$CFG" "$new"; then CFG="$new"; fi
    jq -e '(.verify | type == "array" and length > 0) and (all(.verify[]; type == "string" and length > 0))' <<< "$CFG" >/dev/null 2>&1 \
        || refuse ".land.json needs a non-empty \"verify\" list"
    SHA="$(git rev-parse HEAD)"
    BRANCH="$(git branch --show-current)"
    TRIED="$STATE/tried/$(printf '%s\n%s' "$TOP" "$BRANCH" | sha1sum | cut -c1-40)"
}
tried() { # every commit verified on this branch, including amended and rebased ones
    { cat "$TRIED" 2>/dev/null; git rev-list "origin/$BASE..HEAD"; } | sort -u
}
fail_count() {
    local s n=0
    for s in $(tried); do [ "$(cat "$STATE/verdict/$s" 2>/dev/null)" = FAIL ] && n=$((n + 1)); done
    echo "$n"
}
dirty() { git status --porcelain -- . "${IGNORE[@]}"; }
preconditions() {
    local d
    [ -n "$BRANCH" ] && [ "$BRANCH" != "$BASE" ] || refuse "work on a feature branch, not on '${BRANCH:-a detached HEAD}'"
    d="$(dirty)"; [ -z "$d" ] || refuse "uncommitted or untracked files:"$'\n'"$d"
    git merge-base --is-ancestor "origin/$BASE" HEAD || refuse "origin/$BASE moved. Merge it into $BRANCH, then verify and check again"
    [ "$(git rev-parse "origin/$BASE")" != "$SHA" ] || refuse "nothing to land: HEAD is origin/$BASE"
    [ "$(fail_count)" -lt "$MAX_FAILS" ] || refuse "the checker failed this branch $MAX_FAILS times. Stop and report to the user; they can type '! land reset'"
}
changed() { git diff --no-renames --name-only "origin/$BASE" HEAD; }
docs_only() {
    local f
    while IFS= read -r f; do
        case "$f" in
            CLAUDE.md|*/CLAUDE.md|AGENTS.md|*/AGENTS.md|.claude/*|*/.claude/*|*/SKILL.md) return 1 ;;
            *.md|docs/*) ;;
            *) return 1 ;;
        esac
    done <<< "$(changed)"
}

run() { # run <label> <command>
    local log="$STATE/log/$SHA.log" rc
    say "$1: $2"
    printf '\n$ %s\n' "$2" >> "$log"
    bash -o pipefail -c "$2" < /dev/null 2>&1 | tee -a "$log" >> "$LIVE"; rc=${PIPESTATUS[0]}
    [ "$rc" = 0 ] && return 0
    tail -n 40 "$log" >&2
    refuse "$1 FAILED (exit $rc): $2 (full log: $log)"
}

# ------------------------------------------------------------------------- bench
probes() { # "<serial>" of every connected debug probe
    local d id
    for d in "$SYSFS"/*/; do
        [ -f "$d/idVendor" ] || continue
        id="$(cat "$d/idVendor"):$(cat "$d/idProduct" 2>/dev/null)"
        case "$id" in
            0483:3744|0483:3748|0483:374[a-f]|0483:375[0-9a-f]|1366:*|1a86:8010|1a86:8012|0451:bef3|1d50:6018|2e8a:000c) ;;
            *) grep -qi 'CMSIS-DAP' "$d/product" 2>/dev/null || continue ;;
        esac
        # Old ST-LINK/V2 have binary or empty serials: still print one line per probe
        id="$(tr -cd '[:alnum:]_.-' < "$d/serial" 2>/dev/null)"
        printf '%s\n' "${id:-(no-serial)}"
    done
}
same_flashing() { # a profile that differs only in what the test expects does not change flashing
    local keep='del(.testPass, .testFail, .testTimeout, .hostTest, .sizeBudget)' a b
    case "$1" in *.mcu-profile.json) ;; *) return 1 ;; esac
    a="$(git show "origin/$BASE:$1" 2>/dev/null | jq -eS "$keep" 2>/dev/null)" && b="$(git show "HEAD:$1" 2>/dev/null | jq -eS "$keep" 2>/dev/null)" && [ "$a" = "$b" ]
}
bench() {
    local probe all cmd risky diff
    probe="$(jq -r '.bench.probe // empty' <<< "$CFG")"
    [ -n "$probe" ] || refuse "\"bench\" needs \"probe\": the USB serial of the board's debug probe"
    if [ ! -e "$STATE/bench-ok/$SHA" ]; then
        risky="$(changed | grep -E '(^|/)(\.mcu-profile\.json|[^/]*openocd[^/]*|[^/]*\.cfg)$' | while IFS= read -r f; do same_flashing "$f" || echo "$f"; done)"
        diff="$(git diff --submodule=diff "origin/$BASE" HEAD)" || refuse "cannot read the diff"
        ! grep -qE '^Submodule .*(commits not present|not checked out|not initialized)' <<< "$diff" \
            || risky="$risky a submodule change that cannot be read here (git submodule update --init)"
        [ -n "$risky" ] || risky="$(grep -E '^\+' <<< "$diff" | grep -iE 'OPTR|OPTKEY|OPTCR|OBProgram|OPTSTRT|option_write|mass_erase|readout.?prot|\bRDP\b' | head -5)"
        [ -z "$risky" ] || refuse "this change touches flash settings, option bytes or read protection, which can lock a chip for good. Nothing was flashed. Show the user; they can type '! land allow-bench'"$'\n'"$risky"
    fi
    all="$(probes)"
    [ "$(grep -cxF -- "$probe" <<< "$all")" = 1 ] || refuse "probe $probe is not connected, so the board test cannot run"
    if [ "$(wc -l <<< "$all")" -gt 1 ]; then
        while IFS= read -r cmd; do
            case "$cmd" in *LAND_PROBE*) ;; *) refuse "several debug probes are connected and this command does not say which one to use; put \$LAND_PROBE in it (openocd: -c \"adapter serial \$LAND_PROBE\"): $cmd" ;; esac
        done < <(jq -r '.bench.commands[]' <<< "$CFG")
    fi
    exec 8> "$STATE/probe-$probe.lock"
    flock -w 600 8 || refuse "probe $probe is in use by another session"
    export LAND_PROBE="$probe"
    while IFS= read -r cmd <&7; do run bench "$cmd"; done 7< <(jq -r '.bench.commands[]' <<< "$CFG")
    exec 8>&-
}

bench_wanted() { # is there a bench, and does this change concern it?
    local p f
    jq -e '.bench.commands | length > 0' <<< "$CFG" >/dev/null 2>&1 || return 1
    jq -e '.bench.paths // [] | length > 0' <<< "$CFG" >/dev/null 2>&1 || return 0
    while IFS= read -r f; do
        while IFS= read -r p; do case "$f" in "$p"*) return 0 ;; esac; done < <(jq -r '.bench.paths[]' <<< "$CFG")
    done <<< "$(changed)"
    say "no change below bench.paths: board not needed"
    return 1
}

# ------------------------------------------------------------------------- commands
verify() {
    local cmd docs=0
    load; preconditions; install_hook "$BASE" || true
    mkdir -p "$STATE/log" "$STATE/verified" "$STATE/tried"
    find "$STATE" -type f -mtime +30 -delete 2>/dev/null
    grep -qxF "$SHA" "$TRIED" 2>/dev/null || echo "$SHA" >> "$TRIED"
    rm -f "$STATE/verified/$SHA"; : > "$STATE/log/$SHA.log"
    docs_only && docs=1
    while IFS= read -r cmd <&7; do run verify "$cmd"; done 7< <(jq -r '.verify[]' <<< "$CFG")
    if [ "$docs" = 0 ] && bench_wanted; then bench; fi
    [ "$(git rev-parse HEAD)" = "$SHA" ] && [ -z "$(dirty)" ] || refuse "the checks changed the working tree; commit or ignore what they write"
    touch "$STATE/verified/$SHA"
    say "verified $SHA"
    if [ "$docs" = 1 ]; then echo "Documentation only: no checker needed. Run: land"; return; fi
    echo "Next: land check \"<the user's request in their words, or its request file; do not explain your solution>\""
}
brief() {
    printf 'Request: %s\nRepo: %s\nRange: %s..%s\nBuild and test log (passed): %s\n' \
        "$1" "$TOP" "$(git rev-parse "origin/$BASE")" "$SHA" "$STATE/log/$SHA.log"
}
checker_pane() { # the checker pane of the dev-agents window of this repo, or of a folder above it
    env -u TMUX tmux list-panes -a -F '#{@kind} #{pane_id} #{@dir}' 2>/dev/null | while read -r kind id dir; do
        [ "$kind" = checker ] || continue
        case "$TOP/" in "$dir"/*) echo "${#dir} $id" ;; esac
    done | sort -rn | awk 'NR == 1 { print $2 }'
}
check() {
    local pane file end cmd verdict="" none request="${1:-}" path key
    path="$request"; case "$path" in /*) ;; *) path="$CALLER/$path" ;; esac
    if [ -f "$path" ]; then request="$(cat "$path")"
    elif [[ "$request" =~ ^[^[:space:]]+\.md$ ]]; then refuse "no such request file: $path"; fi
    [ -n "${request//[[:space:]]/}" ] || refuse "give the request: land check \"<the user's words, or a request file>\""
    load; preconditions
    [ -e "$STATE/verified/$SHA" ] || refuse "$SHA has not passed 'land verify'"
    if docs_only; then echo "Documentation only: no checker needed. Run: land"; return; fi
    none="$STATE/report/$SHA.none"; file="$STATE/brief/$SHA"
    # A PASS answers one request: another request needs a new check. A FAIL stays, or
    # rewording the request would be a way around it.
    key="$(sha1sum <<< "$request" | cut -c1-40)"; mkdir -p "$STATE/brief" "$STATE/report"
    if [ -e "$file.request" ] && [ "$(cat "$file.request")" != "$key" ]; then
        if [ "$(cat "$STATE/verdict/$SHA" 2>/dev/null)" = FAIL ]; then
            say "the request changed, but this commit already failed; fix it in a new commit"
        else rm -f "$STATE/verdict/$SHA"; fi
    fi
    echo "$key" > "$file.request"
    if [ ! -e "$STATE/verdict/$SHA" ]; then
        pane="$(checker_pane)"
        if [ -z "$pane" ]; then
            echo "No dev-agents checker pane here. Spawn the checker subagent, with model: sonnet given in the call, and this prompt:"
            brief "$request"; echo "Then run: land"; return
        fi
        if [ "$(env -u TMUX tmux display -p -t "$pane" '#{@check}')" != "$SHA $key" ] || [ -e "$none" ]; then
            if command -v claude-usage >/dev/null && claude-usage pace 2>/dev/null | grep -q '^VERDICT=CRITICAL'; then
                refuse "the usage pace is CRITICAL; report to the user"
            fi
            rm -f "$none"; brief "$request" > "$file"
            env -u TMUX tmux set-option -p -t "$pane" @check "$SHA $key"
            # A session of its own, without the writer's work notes. In the window's folder, like the writer:
            # another folder would stop it at Claude's "Trust this folder?" question. The shell keeps the pane open afterwards.
            # In a queue nobody can answer that question or type into the pane, so there it runs with -p.
            cmd="${LAND_CHECKER_CMD:-claude --agent checker --model sonnet --permission-mode auto} \"\$(cat $(printf %q "$file"))\""
            if [ "${DEV_QUEUE:-}" = 1 ] && [ -z "${LAND_CHECKER_CMD:-}" ]; then
                cmd="env -u ANTHROPIC_API_KEY -u ANTHROPIC_AUTH_TOKEN claude -p --agent checker --model sonnet --permission-mode auto --permission-prompts none --output-format stream-json --verbose \"\$(cat $(printf %q "$file"))\" < /dev/null | agent-feed stream"
            fi
            env -u TMUX tmux respawn-pane -k -t "$pane" -c "$(env -u TMUX tmux display -p -t "$pane" '#{@dir}')" -e LAND_CHECK_SHA="$SHA" -e DEV_NOTES=0 -e DEV_TRAIL=0 -e DEV_QUEUE="${DEV_QUEUE:-}" \
                -e CLAUDE_CODE_RETRY_WATCHDOG="${CLAUDE_CODE_RETRY_WATCHDOG:-}" -e CLAUDE_CODE_RETRY_WATCHDOG_MAX_USAGE_LIMIT_WAIT_MS="${CLAUDE_CODE_RETRY_WATCHDOG_MAX_USAGE_LIMIT_WAIT_MS:-}" \
                "$cmd; touch $(printf %q "$none"); exec bash" \
                || refuse "could not start the checker in its pane"
            say "checker started on $SHA"
        fi
        end=$((SECONDS + ${LAND_CHECK_TIMEOUT:-570}))
        while [ ! -e "$STATE/verdict/$SHA" ] && [ ! -e "$none" ]; do
            [ "$SECONDS" -lt "$end" ] || {
                echo "Its pane shows:"; env -u TMUX tmux capture-pane -p -t "$pane" | grep -v '^ *$' | tail -n 8
                echo "land: no verdict yet. If the pane asks a question, tell the user; otherwise run the same 'land check' again"; exit 4; }
            sleep 1
        done
        [ -e "$STATE/verdict/$SHA" ] || refuse "the checker stopped without a verdict. Run 'land check' once more; if that fails too, report to the user"
    fi
    verdict="$(cat "$STATE/verdict/$SHA")"
    tail -n 60 "$STATE/report/$SHA" 2>/dev/null
    say "checker: $verdict $SHA"
    [ "$verdict" = PASS ] || exit 1
    echo "Next: land"
}
land() {
    local old
    load; preconditions
    [ -e "$STATE/verified/$SHA" ] || refuse "$SHA has not passed 'land verify'"
    if ! docs_only; then
        case "$(cat "$STATE/verdict/$SHA" 2>/dev/null)" in
            PASS) ;;
            FAIL) refuse "the checker's verdict on $SHA is FAIL. Fix it in a new commit" ;;
            *) refuse "the checker has not passed $SHA" ;;
        esac
    fi
    if changed | grep -qxF .land.json && [ "$CFG" != "$(git show HEAD:.land.json 2>/dev/null)" ]; then
        refuse "this change removes or alters a check in .land.json; only the user pushes that. Adding checks is fine"
    fi
    install_hook "$BASE" || refuse "no pre-push hook"
    old="$(git rev-parse "origin/$BASE")"
    LAND_SHA="$SHA" git push -q --recurse-submodules=check origin "$SHA:refs/heads/$BASE" || refuse "push failed; nothing landed"
    rm -f "$TRIED"
    say "landed $SHA on origin/$BASE"
    # The branch may have been pushed while the work was blocked. Merged branches go, unless it holds more.
    if git fetch -q origin "+refs/heads/$BRANCH:refs/remotes/origin/$BRANCH" 2>/dev/null && git merge-base --is-ancestor "origin/$BRANCH" "$SHA"; then
        git push -q --force-with-lease="$BRANCH:$(git rev-parse "origin/$BRANCH")" origin ":refs/heads/$BRANCH" || echo "land: could not delete the merged branch $BRANCH on origin" >&2
    fi
    if git switch -q "$BASE" && git merge -q --ff-only "$SHA"; then git branch -q -d "$BRANCH"
    else echo "land: could not update your local $BASE; it is behind origin/$BASE" >&2; fi
    if [ -z "$(git rev-list --merges "$old..$SHA")" ]; then
        echo "Undo with: git revert --no-edit $old..$SHA"
    else # git revert refuses merge commits
        echo "Undo with: git diff --binary $SHA $old | git apply --index && git commit -m 'Revert ${SHA:0:10}'"
    fi
}
status() {
    load
    echo "repo $REPO_NAME, base $BASE, branch ${BRANCH:-detached}, commit $SHA"
    echo "verified: $([ -e "$STATE/verified/$SHA" ] && echo yes || echo no)"
    echo "checker: $(cat "$STATE/verdict/$SHA" 2>/dev/null || echo none) ($(fail_count) of $MAX_FAILS FAILs used)"
    echo "debug probes: $(probes | paste -sd' ')"
}
init() {
    local base
    base="$(jq -r '.base // empty' .land.json 2>/dev/null)"
    [ -n "$base" ] || base="$(git symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##')"
    [ -n "$base" ] || base="$(git branch --show-current)"
    install_hook "$base" || exit 1
    echo "land: pre-push hook installed for base '$base'"
    [ -f .land.json ] || printf 'Create .land.json, then commit and push it yourself:\n{ "base": "%s", "verify": ["<build command>", "<test command>"] }\n' "$base"
    echo "Connected debug probes: $(probes | paste -sd' ')"
    echo "(only a probe with a readable serial can be pinned; an ST-LINK/V2 often has a binary one)"
}
reset() {
    local s; load
    for s in $(tried); do rm -f "$STATE/verdict/$s"; done
    rm -f "$TRIED"
    say "verdicts on $BRANCH cleared"
}
allow_bench() { load; mkdir -p "$STATE/bench-ok"; touch "$STATE/bench-ok/$SHA"; say "bench allowed for $SHA"; }

case "${1:-land}" in
    verify) verify ;; check) shift; check "$*" ;; land) land ;; status) status ;; init) init ;; reset) reset ;; allow-bench) allow_bench ;;
    -h|--help|help) sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//' ;;
    *) echo "land: unknown command '$1'" >&2; exit 1 ;;
esac
