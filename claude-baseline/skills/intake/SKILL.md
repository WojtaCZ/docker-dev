---
name: intake
description: "Take a task from the user in the chat: look at the project, ask everything that is missing at once and up front, then work alone until it is finished, tested and pushed. Use instead of brainstorming and writing-plans when the user gives, assigns or describes a feature, a change or several tasks, in one repo or in several that work together (firmware plus website or PC app); and for a queued task (dev-queue)."
---

# Intake

The user gives the task in the chat and may leave right after answering. So there is **one**
moment for questions: before you start. After it you work alone to the end. A question that comes
up halfway and could have been asked at the start is a failure of this step.
**Skip this** for a small clear change whose check is obvious and that you can finish alone, to the
merge: just do it. If the last step would be the user's (a push to main that deploys), ask first.

1. **Look.** Read what decides the work: the code involved, its tests, `.land.json`, the
   profiles. Web or datasheet only for a fact the repos cannot give. No research agents. Then walk
   through the whole job in your head, to the push, and note everything that would stop you:
   - a value, limit, protocol or part only the user knows; two readings that give different results
   - uncommitted changes that are not yours in files you need (`git status`): always ask. Commit them
     first, as a commit of their own, or leave them out? Left out, that folder cannot be updated at the end
   - board work: is the probe connected, is it this board, may it be flashed, what may be moving or
     hot; what must the user measure or look at
   - a login, key, remote or service that does not work now (try it: `git ls-remote`, `gh auth status`)
   - where the job would end short of what the user expects. If a push to the base branch deploys or
     publishes (read the CI files): may finished, checked changes go live there by themselves, now and
     later? Yes is the opt-in for a `.land.json`; no, the answer to recommend, means a pushed branch
   - other steps that need the user's word: deleting data, spending money, changing a public interface
2. **Ask, once.** Everything from that list, for all the tasks given, together: with the
   AskUserQuestion tool (four per call; call it again at once for more), your recommended answer
   first. If an answer opens a new question, ask it now. Never ask what the repos can tell, nor
   about approach, tests, git or repo setup: those are yours. Nothing missing: ask nothing.
   Then say in a few lines what you will do and what you assume, and start without waiting for an OK.
   From here on do not ask again. For something nobody could foresee, take the safest reading, note it
   and go on; leave out only the part that could damage hardware, lose data or cost money, finish the
   rest and put the open part in the report.
3. **Write the request file** (queued task: the one you were given; else
   `.claude-notes/request.md`), under 60 lines. Leave the user's words exactly as they are and add:

   ```markdown
   ## Answers          what the user answered, in their words
   ## Assumptions
   ## Repos            (several only) order of landing; which part belongs to which repo
   ## Interface        (several only) exact messages, types, units, errors, version
   ## Acceptance checks
   - [repo] `command` -> expected result
   ```

4. **Test, then code.** Write the test from the user's words, see it fail, then implement in
   this same session. No separate plan, no subagents.
5. **Finish** with the `land` skill, giving `land check` the path of the request file.

Several tasks at once: ask for all of them in step 2, then do them one after the other, each with
its own request file (`request-<topic>.md`), branch and landing. If one gets stuck, go on with the next.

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

Only when the prompt says "Queued task". Nobody answers. The last line of your final message must be one of these:

- `TASK: DONE`: every repo landed, or is on its branch where setup says not to land. The queue checks.
- `TASK: BLOCKED <the question, with your proposed answer>`: step 2 has a question, `land` says only the
  user can go on, a probe is missing, or a repo has uncommitted changes that are not yours.
  Commit your work on its branch and push it first.
- `TASK: PAUSED`: the usage pace is CRITICAL. The queue continues this session later.

Before it: what changed, how it was tested, assumptions, what is not verified. Start each repo
from an up-to-date base branch.
