#!/usr/bin/env bash
# dev-agents: give tasks in a chat, watch them being done. One tmux window per project:
#
#   +--------------------+----------------------+
#   |                    | worker (dev-queue)   |
#   |                    +----------------------+
#   | claude (chat)      | claude (checker)     |
#   |                    +----------------------+
#   |                    | checks: build, flash |
#   +--------------------+----------------------+
#
#   dev-agents                 the current directory
#   dev-agents repo1 repo2     one window each, working at the same time
#   dev-agents repo3           again later: adds a window to the running session
#
# The chat asks what it needs and queues the task; it can take the next one at once, and be
# cleared at any time. The worker does the tasks one by one, in the same folder. The bar at the
# bottom shows the tasks and how much of the 5-hour and weekly limits is used.
# Keys: Ctrl-b n / p next / previous window, Ctrl-b z zoom a pane, Ctrl-b d detach
# (agents keep running; `dev-agents` comes back). The mouse selects panes too.
# The checker pane shows other subagents until `land check` starts the checker in it.
# One window per project on purpose: two workers in one checkout overwrite each other.
# DEV_AGENTS_CMD (default "claude --permission-mode auto") is the chat, DEV_AGENTS_WORKER
# (default "dev-queue run") the worker.
set -euo pipefail

case "${1:-}" in -h|--help) sed -n '2,28p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;; esac
command -v tmux >/dev/null || { echo "dev-agents: tmux not found" >&2; exit 1; }

S="${DEV_AGENTS_SESSION:-agents}"
CMD="${DEV_AGENTS_CMD:-claude --permission-mode auto}"
WORKER="${DEV_AGENTS_WORKER:-dev-queue run}"
unset DEV_QUEUE DEV_ROLE   # a new tmux server would hand them to every pane
[ $# -gt 0 ] || { tmux has-session -t "=$S" 2>/dev/null || set -- .; }

for arg in "$@"; do
    dir="$(cd "$arg" 2>/dev/null && pwd -P)" || { echo "dev-agents: no such directory: $arg" >&2; exit 1; }
    dir="$(git -C "$dir" rev-parse --show-toplevel 2>/dev/null || echo "$dir")"
    open="$(tmux list-windows -t "=$S" -F '#{window_id} #{@dir}' 2>/dev/null | awk -v d="$dir" '{ id = $1; sub(/^[^ ]+ /, "") } $0 == d { print id; exit }' || true)"
    if [ -n "$open" ]; then tmux select-window -t "$open"; continue; fi

    name="$(basename "$dir" | tr -c 'A-Za-z0-9_\n-' '_')"
    q="$(printf %q "$dir")"
    # The pane keeps a shell after claude exits, so its last output stays readable;
    # the trap keeps it also after Ctrl-C, which would close the pane.
    # Exported here and not with `tmux new-session -e`, which would reach the other panes too.
    run="trap : INT; export DEV_ROLE=chat DEV_QUEUE_ROOT=$q; $CMD; exec ${SHELL:-bash}"
    if tmux has-session -t "=$S" 2>/dev/null; then
        left="$(tmux new-window -P -F '#{pane_id}' -t "=$S:" -n "$name" -c "$dir" "$run")"
    else
        left="$(tmux new-session -d -P -F '#{pane_id}' -s "$S" -x 200 -y 50 -n "$name" -c "$dir" "$run")"
        tmux set-option -t "=$S:" mouse on
        tmux set-option -t "=$S:" status-right-length 120
        # shellcheck disable=SC2016
        tmux set-option -t "=$S:" status-right '#(DEV_QUEUE_ROOT=#{q:@dir} dev-queue bar) | #(claude-usage bar) | "#{=21:pane_title}" %H:%M %d-%b-%y'
    fi
    tmux set-option -w -t "$left" @dir "$dir"
    worker="$(tmux split-window -d -h -l 45% -P -F '#{pane_id}' -t "$left" -c "$dir" "trap : INT; export DEV_QUEUE_ROOT=$q; $WORKER; exec ${SHELL:-bash}")"
    right="$(tmux split-window -d -v -l 65% -P -F '#{pane_id}' -t "$worker" -c "$dir" "agent-feed agents $q")"
    low="$(tmux split-window -d -v -l 45% -P -F '#{pane_id}' -t "$right" -c "$dir" "agent-feed checks $q")"
    # Label the panes. Not with the pane title: programs in the pane overwrite that.
    tmux set-option -p -t "$left" @role "CHAT: give tasks here"
    tmux set-option -p -t "$worker" @role "WORKER: does the tasks one by one"
    tmux set-option -p -t "$right" @role "CHECKER: judges each finished change"
    tmux set-option -p -t "$right" @kind checker
    tmux set-option -p -t "$low" @role "CHECKS: build, tests, flashing"
    tmux set-option -w -t "$left" pane-border-format ' #{@role} '
    tmux set-option -w -t "$left" pane-border-status top
done

[ "${DEV_AGENTS_DETACHED:-0}" = 1 ] && exit 0
if [ -n "${TMUX:-}" ]; then tmux switch-client -t "=$S"; else exec tmux attach-session -t "=$S"; fi
