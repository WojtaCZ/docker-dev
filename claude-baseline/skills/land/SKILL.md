---
name: land
description: "How a finished change gets merged and pushed without the user, in a repo with a `.land.json`: `land verify`, `land check`, `land`. Use when work in such a repo is done and committed, instead of the finishing-a-development-branch menu; when `land` or the pre-push hook refuses; and when asked to opt a repo in, set up `.land.json`, autonomous merge or push, or automatic flashing of a board (bench, LAND_PROBE)."
---

# Landing a change

In a repo with `.land.json`, the user's request already authorises merging and pushing the
result. Do not ask, and do not show the merge/PR menu. You write; a separate checker judges;
`land` pushes. Repos without `.land.json`: push the branch and report.

1. Work on a feature branch in the normal checkout. Write code and tests yourself, and
   execute plans inline: no implementer or reviewer subagents. Commit.
2. `land verify` (Bash timeout 600000, or in the background if it is slower). It runs the
   repo's checks, and flashes and tests the board when one is configured. Fix failures and
   repeat; this costs no checker run.
3. `land check "<request>"` (Bash timeout 600000). Give the request file if `intake` wrote one
   for this request, else the user's request in their words; never explain your solution or say what to ignore. In a `dev-agents` window
   it runs the checker as its own Claude session in the docked pane and waits for the report;
   on exit code 4 run it again to keep waiting. Elsewhere it prints a prompt: spawn the
   `checker` subagent with it and **`model: sonnet` in the call** (the pacing hook refuses
   heavier spawns).
4. PASS: run `land`, then tell the user what landed and the undo command it printed.
   FAIL: fix the findings in a new commit, back to 2. If you are sure a finding is wrong,
   stop and show the user both sides.

Several repos in one request: steps 2 and 3 in every repo first, then `land` in the order the
request file gives, so a late FAIL does not leave half a feature on main.

The verdict belongs to one commit, so commit everything before step 3. If the checker ends
without a verdict, run step 3 once more, then stop.

## Stop and report, with the branch pushed but not merged

- three FAILs on the branch, or `land` says only the user can go on (`! land reset`,
  `! land allow-bench`): never look for another way around it
- the board's probe is not connected
- the usage pace is CRITICAL

If `origin/<base>` moved: merge it into the branch, then verify and check again.

## Setting a repo up

Yours to do, not the user's: when `intake` or a queued task works in a repo without
`.land.json`, or the user asks. Do it as the first commit on the feature branch; it lands with
the feature. **Not** when the repo is not the user's own (upstream, fork, someone else's
project), when its contribution rules want pull or merge requests, or when a push to its base branch deploys, releases or publishes something (look in
the CI files) and the user has not said that checked changes may go live there: then stop at the branch (pushed, if the repo is the user's), say why, and give the `.land.json` you would add.

**Not a git repo:** before you change a file, `git init -b main` in the project's own folder
(never in a folder of projects), write a `.gitignore` for build output and secrets, commit what
is there as "Initial import", then branch. **No remote:** add the tests and commit on the branch,
but no `.land.json`: `land` needs `origin`. Never create a remote yourself, that publishes the
code. Report the branch and that the checker did not run. Both count as `TASK: DONE`.
**No git identity:** `git var GIT_AUTHOR_IDENT` shows it (it comes from the environment, so `git
config` does not). Only if that fails, use the one in the repo's log; never the account's email.

`land init` installs the pre-push hook and lists connected probes. Then write `.land.json`:

```json
{ "base": "main",
  "verify": ["mcu build", "mcu hostTest"],
  "bench": { "probe": "<probe serial>", "commands": [
    "openocd -f openocd.cfg -c \"adapter serial $LAND_PROBE\" -c 'program build/fw.elf verify reset exit'" ] } }
```

- `verify` must be able to fail for a wrong change. A build alone is weak: say so.
- Firmware next to other code in one repo: add `"paths": ["fw/"]` to `bench`, so that only changes
  below them flash the board.
- `bench` is optional. The probe needs a readable serial (an ST-LINK/V2 often has a binary
  one that openocd cannot match; use a V3). With several probes connected, every command must use `$LAND_PROBE`;
  a plain `mcu flash` takes whichever probe it finds and may program the wrong board.
  Before flashing, check the chip ID, since a probe can be moved to another board. Add a
  command that reads the board's output and fails when it is wrong; flashing alone proves
  little.
- Add `bench` only if exactly one probe is connected and the chip ID you read through it is
  this repo's chip. Otherwise leave it out and say so.
- Later you may add checks, also for a new test suite. `land` refuses removed or altered ones.
