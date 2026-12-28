---
name: intake
description: "Turn one feature request into a finished, tested change without asking: decide the approach and the pass/fail checks yourself, in one repo or in several that work together (firmware plus website or PC app). Use instead of brainstorming and writing-plans for a feature that is unclear, large, spans repos or needs a choice between PC, browser and board tests; for a queued task (dev-queue); and when the user says intake or wants to queue a request."
---

# Intake

The user gives a feature, you do the rest. **Skip this** for a small clear change whose check
is obvious: just do it.

1. **Look.** Read only what decides the work: the code involved, its tests, `.land.json`,
   the profiles. Web or datasheet only for a fact the repos cannot give. No research agents.
2. **Decide.** Take the most sensible reading of the request and note it as an assumption.
   Ask only when a wrong guess could damage hardware, lose data, cost money or change a
   public promise, or when two readings give really different products. Ask everything at once.
3. **Write the request file** (queued task: the one you were given; else
   `.claude-notes/request.md`), under 60 lines. Leave the user's words exactly as they are and add:

   ```markdown
   ## Assumptions
   ## Repos            (several only) order of landing; which part belongs to which repo
   ## Interface        (several only) exact messages, types, units, errors, version
   ## Acceptance checks
   - [repo] `command` -> expected result
   ```

4. **Test, then code.** Write the test from the user's words, see it fail, then implement in
   this same session. No separate plan, no subagents.
5. **Finish** with the `land` skill, giving `land check` the path of the request file.

## Which tests

Take the cheapest that can prove the behaviour; add the next only for what is left over.

| Repo | Test |
|---|---|
| Any | Logic: unit test in the suite the repo's `verify` already runs |
| Firmware (`.mcu-profile.json`) | `mcu hostTest` for logic, protocol, state machines; `mcu build` for size |
| Firmware, only if timing, peripherals, registers, interrupts or power change | Board self-test, `mcu test` |
| Web (`.web-profile.json`, `package.json`, `composer.json`) | `web test`; Playwright for what the user sees. Never a board |
| Desktop or CLI | Its test suite; run the program once |

- Setting up is your job, never the user's homework. No tests yet: add the smallest suite that
  fits. No `.land.json`, or it does not run your suite: skill `land`, "Setting a repo up".
- Not a git repo, or no remote: do not ask, that is setup too. Same section.
- Board self-test: the firmware runs its cases and, only when all pass, repeats a line such as
  `SELFTEST PASS`. Put that text in the profile as `testPass` if it is missing (`mcu test`
  refuses without it). Changing how the board is flashed still needs the user.
- What only an eye, ear or instrument can judge: test what you can, list the rest as
  "not verified" in the report. Do not claim it works.

## Several repos

Keep it one task in one session: the interface is where a split goes wrong.

1. Settle `## Interface` first. Give both sides the same example messages as test data, so each
   repo proves its half alone, without the other or a board.
2. Same branch name in every repo. The side that provides the interface goes first and must
   still work with the old other side, since the repos land one after the other.
3. If both can run here, try them together once: real page against the real firmware when its
   board is connected, else against a fake device that speaks the example messages.
4. `land verify` and `land check` in **every** repo before the first `land`. Then land in order.

Split into separate requests only when the parts are useful alone.

## Queued tasks

Nobody answers. The last line of your final message must be one of these:

- `TASK: DONE`: every repo landed, or is on its branch where setup says not to land. The queue checks.
- `TASK: BLOCKED <the question, with your proposed answer>`: step 2 says ask, `land` says only the
  user can go on, a probe is missing, or a repo has uncommitted changes that are not yours.
  Commit your work on its branch and push it first.
- `TASK: PAUSED`: the usage pace is CRITICAL. The queue continues this session later.

Before it: what changed, how it was tested, assumptions, what is not verified. Start each repo
from an up-to-date base branch. To queue a request for the user: `dev-queue add "<their exact words>"`.
