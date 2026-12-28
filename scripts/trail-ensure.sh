#!/usr/bin/env bash
# Set up (or refresh) Trail-Code for the project in $1 (default: the current directory).
# Runs from the Claude SessionStart hook and from /trail-setup.
#
#   trail-ensure [dir]
#
# Contract (tests/unit/trail-ensure.sh):
#   * ALWAYS exits 0 and prints exactly one summary line; it must never break a session.
#   * Does nothing when the repo has a `.no-trail` file or DEV_TRAIL=0, when the
#     directory is / or $HOME, or when there is no git repo (and no child repos).
#   * One repo:            no .trail/  -> trail init --agents claude --yes
#                          .trail/     -> trail build
#                          (--agents/--yes are required: init writes nothing without a TTY)
#     with initialized submodules       -> trail build --follow-submodules
#     with nested non-submodule clones  -> trail build --follow-nested-repos
#   * Folder of repos (no top-level .git): trail build at the parent (Trail auto-splits)
#     plus `trail init` in each child that has no .trail/.
#     A `.trail-repos` file in the parent (one child name per line, # comments) limits
#     this to the listed repos: the others are never touched, and root queries search only
#     the listed ones. The same happens around a child with .no-trail. Trail itself always
#     takes every child at the parent, so here each child is built on its own and the
#     parent index ({"version":1,"children":[...]}) is written by this script.
#   * Never runs git add/commit/push. After trail runs, names any file that was
#     already tracked and now differs, so the user sees what was touched.
#   * Runs are serialised by a lock (TRAIL_ENSURE_LOCK, default /tmp/trail-ensure.lock):
#     when another run holds it, a one-shot run says so and exits 0 at once (so the
#     SessionStart hook never waits on a long `trail init`).
#
#   trail-ensure --watch [dir]
#     Started in the background by entrypoint.sh. Polls dir every
#     DEV_TRAIL_WATCH_INTERVAL seconds (default 20) and runs the one-shot mode above
#     when a repo appears (or gains/loses .trail/) mid-session: a clone into a
#     folder of repos, or a nested clone inside a repo. It waits until the clone has
#     settled (HEAD resolves, no index.lock, same set on two polls in a row) so Trail
#     never maps a half-checked-out tree. Exits at once when DEV_TRAIL=0.

set -uo pipefail

say() { echo "trail-ensure: $*"; }

if [ "${1:-}" = "--watch" ]; then
    shift
    [ "${DEV_TRAIL:-1}" = "0" ] && { say "watch disabled (DEV_TRAIL=0)"; exit 0; }
    wdir="$(cd "${1:-$PWD}" 2>/dev/null && pwd -P)" || { say "watch: ${1:-} is not a directory"; exit 0; }
    interval="${DEV_TRAIL_WATCH_INTERVAL:-20}"
    self="$(command -v "$0" 2>/dev/null || echo "$0")"
    # One line per settled repo: "<path> <has .trail?>". Empty while any repo is
    # mid-clone (no HEAD yet, or an index.lock), so an unsettled tree never triggers.
    state() {
        local depth=2 g r out=""
        git -C "$wdir" rev-parse --git-dir >/dev/null 2>&1 && depth=4
        while IFS= read -r g; do
            r="$(dirname "$g")"
            [ -e "$r/.git/index.lock" ] && { echo BUSY; return; }
            git -C "$r" rev-parse -q --verify HEAD >/dev/null 2>&1 || { echo BUSY; return; }
            out+="$r $([ -d "$r/.trail" ] && echo 1 || echo 0)"$'\n'
        done < <(find "$wdir" -mindepth 2 -maxdepth "$depth" \( -name .git -type d -o -name .git -type f \) \
                      -not -path '*/node_modules/*' 2>/dev/null | sort)
        printf '%s' "$out"
    }
    say "watching $wdir every ${interval}s"
    handled="$(state)"; prev="$handled"
    # Repos that were already there are the SessionStart hook's job, except ones
    # that still have no .trail/ and no session ever starts: give them one pass.
    if printf '%s' "$handled" | grep -q ' 0$'; then handled="__initial__"; fi
    while :; do
        sleep "$interval"
        [ "${DEV_TRAIL:-1}" = "0" ] && exit 0
        cur="$(state)"
        if [ "$cur" != BUSY ] && [ "$cur" = "$prev" ] && [ "$cur" != "$handled" ]; then
            echo "$(date '+%F %T') $(TRAIL_ENSURE_WAIT=1 "$self" "$wdir")"
            handled="$(state)"; [ "$handled" = BUSY ] && handled="$cur"
            cur="$handled"
        fi
        prev="$cur"
    done
fi

# One run at a time per container. Hook runs give up at once if busy; the watcher
# (TRAIL_ENSURE_WAIT=1) waits its turn.
lock="${TRAIL_ENSURE_LOCK:-/tmp/trail-ensure.lock}"
if command -v flock >/dev/null 2>&1 && exec 9>>"$lock" 2>/dev/null; then
    if [ "${TRAIL_ENSURE_WAIT:-0}" = "1" ]; then
        flock 9
    elif ! flock -n 9; then
        say "skipped (another trail-ensure is running; it will cover this project)"
        exit 0
    fi
fi

dir="${1:-$PWD}"
dir="$(cd "$dir" 2>/dev/null && pwd -P)" || { say "skipped ($1 is not a directory)"; exit 0; }

if [ "${DEV_TRAIL:-1}" = "0" ] || [ -e "$dir/.no-trail" ]; then
    say "disabled (.no-trail or DEV_TRAIL=0)"
    exit 0
fi
if [ "$dir" = "/" ] || [ "$dir" = "$(cd "${HOME:-/nonexistent}" 2>/dev/null && pwd -P)" ]; then
    say "skipped ($dir is not a project)"
    exit 0
fi
command -v trail >/dev/null 2>&1 || { say "skipped (trail is not installed)"; exit 0; }

# Tracked files that differ from the index right now (to report only NEW changes).
dirty() { git -C "$1" diff --name-only 2>/dev/null | sort; }

# Trail's graph builder adds "/graft/" and "/.graft/" to .gitignore of every repo it maps.
# That leaves each repo dirty, and `land` and `dev-queue` stop at a dirty repo. Keep the
# entries in .git/info/exclude instead. A block the user has committed stays as it is.
ungraft() { # <repo>
    local g="$1/.gitignore" x e rest was
    grep -qs "^# graft's local " "$g" || return 0
    was="$(git -C "$1" show :.gitignore 2>/dev/null)"
    grep "^# graft's local " "$g" | grep -qvxF -- "$was" || return 0
    x="$(cd "$1" && realpath -m "$(git rev-parse --git-path info/exclude)")" && mkdir -p "${x%/*}" || return 0
    for e in /graft/ /.graft/; do grep -qsxF "$e" "$x" || echo "$e" >> "$x" || return 0; done
    # a block is an empty line, the comment and the entry
    rest="$(WAS="$was" awk 'index($0, "# graft\047s local ") == 1 && !index(ENVIRON["WAS"], $0) { skip = 1; held = 0; next }
        skip && ($0 == "/graft/" || $0 == "/.graft/") { skip = 0; next }
        held { print ""; held = 0 } $0 == "" { held = 1; next } { skip = 0; print }' "$g")"
    if [ -n "$was" ] && [ "$rest" = "$was" ]; then git -C "$1" show :.gitignore > "$g"   # byte for byte
    elif [ -n "$rest" ]; then printf '%s\n' "$rest" > "$g"
    else rm -f "$g"; fi
}

run_trail() { # root args...   -> sets TRAIL_RC; runs in root
    local root="$1"; shift
    ( cd "$root" && trail "$@" >/dev/null 2>&1 </dev/null )
    TRAIL_RC=$?
}

top="$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null || true)"

if [ -n "$top" ] && [ -e "$top/.no-trail" ]; then
    say "disabled (.no-trail in $top)"
    exit 0
fi

if [ -n "$top" ]; then
    before="$(dirty "$top")"
    flags=()
    # Initialized submodules show as "<sha> path"; uninitialized ones start with "-".
    if git -C "$top" submodule status 2>/dev/null | grep -q '^[ +U]'; then
        flags+=(--follow-submodules)
    fi
    # Plain clones inside the tree (no gitlink): .git DIRECTORIES below the top.
    if [ -n "$(find "$top" -mindepth 2 -maxdepth 4 -name .git -type d \
                   -not -path '*/node_modules/*' -not -path '*/.git/*' -print -quit 2>/dev/null)" ]; then
        flags+=(--follow-nested-repos)
    fi

    action=""
    rc=0
    if [ ! -d "$top/.trail" ]; then
        run_trail "$top" init --agents claude --yes; rc=$TRAIL_RC
        action="init"
        if [ "$rc" -eq 0 ] && [ "${#flags[@]}" -gt 0 ]; then
            run_trail "$top" build "${flags[@]}"; rc=$TRAIL_RC
            action="init+build ${flags[*]}"
        fi
    else
        run_trail "$top" build "${flags[@]}"; rc=$TRAIL_RC
        action="build${flags:+ ${flags[*]}}"
    fi

    if [ "$rc" -ne 0 ]; then
        say "trail $action failed in $top (exit $rc); continuing without it"
        exit 0
    fi
    ungraft "$top"
    while IFS= read -r g; do ungraft "$(dirname "$g")"; done < <(
        find "$top" -mindepth 2 -maxdepth 4 -name .git -not -path '*/node_modules/*' -not -path '*/.git/*' 2>/dev/null)
    after="$(dirty "$top")"
    changed="$(comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after") | grep . | tr '\n' ' ')"
    if [ -n "$changed" ]; then
        say "$action done in $top (nothing committed). Already-tracked files modified: ${changed% }"
    else
        say "$action done in $top (nothing committed)"
    fi
    exit 0
fi

# No repo at $dir: a folder of separate repos?
children=()
while IFS= read -r g; do children+=("$(dirname "$g")"); done < <(
    find "$dir" -mindepth 2 -maxdepth 2 \( -name .git -type d -o -name .git -type f \) 2>/dev/null | sort)
if [ "${#children[@]}" -eq 0 ]; then
    say "skipped (no git repository in $dir)"
    exit 0
fi

# Which children take part: those in .trail-repos (all, without that file) that have no
# .no-trail. Anything left out must be left completely alone.
listed=""; missing=""; unlisted=0; optedout=0; active=()
if [ -f "$dir/.trail-repos" ]; then
    listed="$(sed -e 's/#.*//' -e 's/[[:space:]]*$//' -e 's/^[[:space:]]*//' -e 's:/*$::' "$dir/.trail-repos" | grep .)"
    while IFS= read -r n; do
        [ -z "$n" ] || [ -e "$dir/$n/.git" ] || missing="$missing $n"
    done <<< "$listed"
fi
for c in "${children[@]}"; do
    if [ -f "$dir/.trail-repos" ] && ! grep -qxF -- "${c##*/}" <<< "$listed"; then
        unlisted=$((unlisted + 1))
    elif [ -e "$c/.no-trail" ]; then
        optedout=$((optedout + 1))
    else
        active+=("$c")
    fi
done
if [ "${#active[@]}" -eq 0 ]; then
    say "disabled (every child repo of $dir has .no-trail or is not in .trail-repos)"
    exit 0
fi

# A parent-level build maps every child, so it is only used when none is left out.
parent_built=0
if [ "$((optedout + unlisted))" -eq 0 ]; then
    run_trail "$dir" build
    if [ "$TRAIL_RC" -ne 0 ]; then
        say "trail build failed at $dir (exit $TRAIL_RC); continuing without it"
        exit 0
    fi
    parent_built=1
fi

done_n=0; changed_all=""
for c in "${active[@]}"; do
    before="$(dirty "$c")"
    if [ -d "$c/.trail" ]; then
        # With a parent build the child map is already covered; alone it needs its own.
        [ "$parent_built" -eq 1 ] && continue
        run_trail "$c" build
    else
        run_trail "$c" init --agents claude --yes
    fi
    if [ "$TRAIL_RC" -eq 0 ]; then
        done_n=$((done_n + 1))
        after="$(dirty "$c")"
        new="$(comm -13 <(printf '%s\n' "$before") <(printf '%s\n' "$after") | grep . || true)"
        for f in $new; do changed_all="$changed_all ${c#"$dir"/}/$f"; done
    fi
done

# Subset: write the parent index Trail would have written, with only these repos in it.
# Trail keeps it in .trail/cache/ when the parent has a .trail/, else in graft/.
index_note=""
if [ "$parent_built" -eq 0 ]; then
    if [ -d "$dir/.trail" ]; then idx="$dir/.trail/cache"; else idx="$dir/graft"; fi
    if mkdir -p "$idx" 2>/dev/null &&
       printf '%s\n' "${active[@]##*/}" | jq -R . | jq -s '{version: 1, children: sort}' > "$idx/workspace.json.tmp" 2>/dev/null &&
       mv -f "$idx/workspace.json.tmp" "$idx/workspace.json" 2>/dev/null; then
        index_note="; root map covers these ${#active[@]}"
    else
        rm -f "$idx/workspace.json.tmp" 2>/dev/null
        index_note="; could not write the root map index"
    fi
fi

# Also repos further down (<dir>/group/repo): a manual `trail build` may have mapped them.
for c in "$dir"/*/; do
    c="${c%/}"
    if [ -e "$c/.git" ] && ! printf '%s\n' "${active[@]}" | grep -qxF -- "$c"; then continue; fi
    while IFS= read -r g; do ungraft "$(dirname "$g")"; done < <(
        find "$c" -maxdepth 4 -name .git -prune -not -path '*/node_modules/*' 2>/dev/null)
done

msg="set up ${done_n} of ${#active[@]} child repo(s) in $dir"
[ "$parent_built" -eq 1 ] && msg="parent build done; $msg"
msg="$msg$index_note"
[ "$optedout" -gt 0 ] && msg="$msg, skipped $optedout with .no-trail"
[ "$unlisted" -gt 0 ] && msg="$msg, $unlisted not in .trail-repos"
[ -n "$missing" ] && msg="$msg, listed but not found:$missing"
msg="$msg (nothing committed)"
[ -n "$changed_all" ] && msg="$msg. Already-tracked files modified:${changed_all}"
say "$msg"
exit 0
