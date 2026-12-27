#!/usr/bin/env bash
# dev-agents: watch the agents work, in tmux. One window per project:
#
#   +--------------------+----------------------+
#   |                    | claude (checker)     |
#   | claude (writer)    +----------------------+
#   |                    | checks: build, flash |
#   +--------------------+----------------------+
#
#   dev-agents                 the current directory
#   dev-agents repo1 repo2     one window each, working at the same time
#   dev-agents repo3           again later: adds a window to the running session
#
# Keys: Ctrl-b n / p next / previous window, Ctrl-b z zoom a pane, Ctrl-b d detach
# (agents keep running; `dev-agents` comes back). The mouse selects panes too.
# The checker pane shows other subagents until `land check` starts the checker in it, as a
# normal Claude session you can scroll and type into. It stays open until the next check.
# One window per repo on purpose: two writers in one checkout overwrite each other.
# DEV_AGENTS_CMD (default "claude --permission-mode auto", so it does not stop to ask) is the command started in the left pane.
set -euo pipefail

case "${1:-}" in -h|--help) sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;; esac
command -v tmux >/dev/null || { echo "dev-agents: tmux not found" >&2; exit 1; }

S="${DEV_AGENTS_SESSION:-agents}"
CMD="${DEV_AGENTS_CMD:-claude --permission-mode auto}"
[ $# -gt 0 ] || { tmux has-session -t "=$S" 2>/dev/null || set -- .; }

for arg in "$@"; do
    dir="$(cd "$arg" 2>/dev/null && pwd -P)" || { echo "dev-agents: no such directory: $arg" >&2; exit 1; }
    dir="$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null || echo "$dir")"
    open="$(tmux list-windows -t "=$S" -F '#{window_id} #{@dir}' 2>/dev/null | awk -v d="$dir" '{ id = $1; sub(/^[^ ]+ /, "") } $0 == d { print id; exit }' || true)"
    if [ -n "$open" ]; then tmux select-window -t "$open"; continue; fi

    name="$(basename "$dir" | tr -c 'A-Za-z0-9_\n-' '_')"
    # The pane keeps a shell after claude exits, so its last output stays readable.
    run="$CMD; exec ${SHELL:-bash}"
    if tmux has-session -t "=$S" 2>/dev/null; then
        left="$(tmux new-window -P -F '#{pane_id}' -t "=$S:" -n "$name" -c "$dir" "$run")"
    else
        left="$(tmux new-session -d -P -F '#{pane_id}' -s "$S" -x 200 -y 50 -n "$name" -c "$dir" "$run")"
        tmux set-option -t "=$S:" mouse on
    fi
    tmux set-option -w -t "$left" @dir "$dir"
    q="$(printf %q "$dir")"
    right="$(tmux split-window -d -h -l 40% -P -F '#{pane_id}' -t "$left" -c "$dir" "agent-feed agents $q")"
    low="$(tmux split-window -d -v -l 40% -P -F '#{pane_id}' -t "$right" -c "$dir" "agent-feed checks $q")"
    # Label the panes. Not with the pane title: programs in the pane overwrite that.
    tmux set-option -p -t "$left" @role "WRITER: Claude, type here"
    tmux set-option -p -t "$right" @role "CHECKER: a Claude session of its own"
    tmux set-option -p -t "$right" @kind checker
    tmux set-option -p -t "$low" @role "CHECKS: build, tests, flashing"
    tmux set-option -w -t "$left" pane-border-format ' #{@role} '
    tmux set-option -w -t "$left" pane-border-status top
done

[ "${DEV_AGENTS_DETACHED:-0}" = 1 ] && exit 0
if [ -n "${TMUX:-}" ]; then tmux switch-client -t "=$S"; else exec tmux attach-session -t "=$S"; fi
