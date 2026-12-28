---
name: intake
description: "Settle an unclear, large or costly request before any code is written: check the repo, ask the user everything at once, write one short request file with acceptance checks. Use instead of brainstorming and writing-plans when a request can be read in more than one way, has no obvious check, changes how hardware behaves, or the user will be away while it runs; and when the user says intake, or asks to be asked first."
---

# Intake

One misread request passes the writer and the checker alike. Catch it while the user is here,
cheaply.

**Skip it** when the request is clear and you can name the command that proves it done. Just
do the work.

1. **Look first.** Read only what decides the questions: the code involved, its tests,
   `.land.json`, `.mcu-profile.json`. Search the web or a datasheet only for a fact the
   repo cannot give. Do not start research agents.
2. **Ask once.** Put every question whose answer changes the result in one message, each
   with your proposed answer. Never ask what the repo answers. State smaller choices as
   assumptions.
3. **Write `.claude-notes/request.md`** in the repo you will change, under 60 lines. It is
   not committed. Replace an old one.

   ```markdown
   ## Request (the user's exact words)
   ## Questions and answers
   ## Acceptance checks
   - `command` -> expected result
   ## Assumptions
   ## Out of scope
   ```

   Quote the user, never paraphrase. At least one check must fail before the change. For
   firmware, prefer a host test for logic, and add a board check for what only hardware can
   show. If something can only be judged by eye or instrument, say who checks it.
4. **Get a yes** on the checks and assumptions, then implement in this same session: you have
   already read the code. No separate plan and no subagents.
5. Pass the file to the checker: `land check .claude-notes/request.md`.

**Splitting.** Keep a request whole by default: every new session reloads the baseline and
rereads the code, and every landing costs a checker run. Split only into changes that make
sense landed alone, when one diff would be too big to review (roughly 400 lines).

**Blocked later, with the user away:** do not guess. Add the question to `request.md`,
commit the work on its branch, and stop with the question as your last message.
