# Chat and background worker

**Why:** the user wants to hand over a series of tasks for one project without waiting for each
to finish. Give a task, answer its questions, give the next one. The tasks run one by one.

## Decided by the user

- The chat only takes tasks: looks at the project, asks, queues. It does not edit code.
- The worker works in the project folder itself, and the chat knows that.
- A task may depend on an earlier one that is not finished yet.
- The chat is probably cleared after each message, so contexts stay small.
- Bottom bar: 5-hour and weekly usage in percent, next to the title, time and date.

## Approaches

- **A. Chat + the existing `dev-queue` as worker (chosen).** One fresh session per task, nothing
  kept in a conversation; blocking, resuming and checking exist already.
- B. Background subagents of the chat session. Dies with `/clear`, fills the chat's context.
- C. Worker in its own copy of each repo. The chat never sees half-done files, but dependencies
  and submodules are set up twice. The user chose the project folder.

## Design

- **The queue is the only memory.** `queue/<id>/` holds the request with answers, `after` (ids it
  depends on), `progress.md` (the worker's notes) and `result` (repo, branch, commit, landed or not).
- **Dependencies:** `dev-queue add --after <id>`. The task waits until those are `done`;
  independent tasks overtake it. Its worker gets their request files and results, starts from an
  unlanded branch where there is one, and compares what was built with what the request expects.
- **Chat role** (`DEV_ROLE=chat`, set by `dev-agents`): a SessionStart hook, also after `/clear`,
  prints the role and a short queue summary. A PreToolUse hook refuses edits and git changes.
  While a task runs the chat reads `origin/<base>`, not the files on disk.
- **The worker does not die silently:** on leftovers or when Claude does not start, it holds, says
  why in the summary, and goes on by itself once that is solved.
- **Bar:** `claude-usage bar` prints the last sample and refreshes it in the background at most
  every 5 minutes. `dev-queue bar` adds the queue's counts, so an open question is seen.

## Not included

Two workers at once; editing the project by hand while a task runs in the same repo.
