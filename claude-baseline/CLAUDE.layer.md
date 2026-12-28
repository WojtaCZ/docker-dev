# Container environment

You are in the **unified docker-dev container**: one image with every toolchain
baked in at build time. Nothing is installed or built at runtime. This file is the
inventory plus a routing table; platform detail lives in skills (they trigger on
what you are doing, in any directory). Trust this list instead of searching the
filesystem.

## What is here

| Area | Tools |
|---|---|
| Base | Arch Linux (rolling; `sudo pacman -S --needed <pkg>` works but is NOT how toolchains get here), user `dev` with passwordless sudo, `git`, `gh`, `jq`, `curl`, `ssh`, `node`/`npm`, `python`/`uv`, `base-devel`, `cmake`, `ninja`, `clang` (+`clangd`, `clang-tidy`), `gdb` (multiarch) |
| ARM Cortex-M | `arm-none-eabi-*` (newlib, v8-m.main), CMSIS_6, CMSIS-DSP per core, ST device headers, STM32 SVDs |
| WCH RISC-V | `riscv-none-elf-*` (xPack), `wlink`, `wchisp`, ch32fun at `$CH32FUN_ROOT` (never export `CH32FUN`) |
| Telink TLSR8258 | runtime pieces only; the compiler is a **host mount** at `/opt/telink/sdk` (skill `telink-sdk-mount`) |
| Debug / probes | `openocd`, `probe-rs`, `pyocd`, `st-flash`, `dfu-util`, `sigrok-cli`, `picocom`/`minicom`/`socat`, `bluetoothctl`, `ppk2` (Nordic PPK2 power profiler, skill `ppk2-power-profiling`) |
| Web | `php`, `composer`, `deno`, `bun`, `nginx`, `chromium` (Playwright), `sqlite`, DB clients |
| Docs | `docs-init` / `docs-build` over `doxygen` + `dot`, `mkdocs` (material), `pandoc`, `typst`; `pdftoppm`; no LaTeX |
| Trail-Code | `trail` (code map + learnings) |

MCP servers: `github`, `git`, `context7`, `sequential-thinking`, `fetch`, `playwright`, `sqlite`.
**Run `dev-doctor` first** when something environmental looks wrong.

## Pick the toolchain from where you are working

| You see | It is | Use |
|---|---|---|
| `.mcu-profile.json` (`core: cortex-*`) | ARM firmware | `mcu build/flash/debugServer/size/test`; prefix `arm-none-eabi-` |
| `.mcu-profile.json` (`core: rv32*`) | WCH RISC-V firmware | `mcu ...`; prefix `riscv-none-elf-` |
| `.mcu-profile.json` (`core: tc32`) | Telink firmware | `mcu ...`; prefix `tc32-elf-`; SDK must be mounted |
| `.web-profile.json`, `package.json`, `composer.json` | web | `web dev/build/test` (`web --init` detects the stack) |
| `CMakeLists.txt`/`Makefile` and none of the above | host C/C++ | `cmake`, `ninja`, `g++`/`clang++` |
| `docs/manual/mkdocs.yml`, or asked for API docs / a user manual | docs | `docs-build`; `/write-manual`; skills `user-manual-writing`, `firmware-docs` |

- **There is no container-wide `CROSS_PREFIX`.** It belongs to the project: `mcu`
  exports it from the profile (`crossPrefix`), and `mcu --cross-prefix` prints it.
  `mcu` finds the nearest `.mcu-profile.json` upward and runs from that directory.
- **Use `mcu <key>` / `web <key>` instead of hand-built cmake/openocd/npm commands.**
  `mcu --list`, `mcu --print <key>`, `web --list` show what a project defines.
  Profile commands run through `bash -c`: do not point them at an untrusted repo.
- New firmware project: `/scaffold-mcu-project <arm|wch|telink> <part>`,
  `/stm32-new-project <part>`, `/ch32-new-project <part>`.

### Repos with several components (firmware + software + web)

Each component directory carries its own profile; run `mcu`/`web` from inside it.
Keep the layout in an optional `.dev-components.json` at the repo root: `[{"path":"fw","kind":"fw-arm"},{"path":"cli","kind":"desktop"},{"path":"ui","kind":"web"}]`
(kinds: `fw-arm fw-wch fw-telink web desktop other`). Write it when you scaffold a
component or first work in a multi-component repo; the profiles stay the source of truth.

## Trail-Code

`trail-ensure` runs automatically at session start (hook) and sets up or refreshes
Trail in the project, without committing; `/trail-setup` does it on demand. A `.no-trail`
file or `DEV_TRAIL=0` turns it off. Read `.trail/learnings/` before exploring unfamiliar code.

## Work notes (every session, every subagent)

A usage limit or a container crash can end a session at any moment. Keep notes in the
project so the next session continues instead of rediscovering: `<project>/.claude-notes/`
(on the host mount, untracked via `.git/info/exclude`; opt out with `.no-notes`).

- **Main session**: `.claude-notes/progress.md`, kept current, not just at the end:
  goal, done, in progress (the exact step, files, commands), next, decisions and why,
  open problems. A queued task has its own file (the hook names it). Update it after each meaningful step and before anything long-running
  (builds, flashing, installs). Rewrite stale parts; keep it short, no secrets.
- **Subagents**: each keeps `.claude-notes/agents/<name>.md` (a SubagentStart hook gives
  the name); the main session owns progress.md. When you spawn one, say what to note.
- **Start of a session**: the hook prints progress.md. If it describes unfinished work,
  say so and continue from it; check the repo (`git status`, files) before trusting it.

## Before starting

In the chat of a `dev-agents` window (the session start says so) you only queue tasks: skill `intake`, "In the chat". Otherwise:
Small clear change that you can finish alone, to the merge: just do it. Any other task, also a small one
where a push to main deploys: skill `intake`. Ask everything at once, before you start. You choose approach, tests and pass/fail checks yourself.
It replaces superpowers' brainstorming and writing-plans unless the user names those.

## Git and landing changes

A request to change code includes branch, commits and push; do not ask. `CONTRIBUTING`, `git log`
and existing branch names win over these defaults.
- `git fetch`, then branch from `origin/<base>`, never commit on the base branch. Name: `feat/`, `fix/`, `chore/` + short topic.
- One logical change per commit, with its tests, and each one works. Subject: Conventional Commits,
  imperative, under 72 characters; the body says why.
- The user's uncommitted work stays as it is: stage your files by name, read `git diff --staged`. No secrets or build output.
- Finished or stopping: `git push -u origin <branch>`, and give the PR link. Not to a repo that is not the user's.
  Never push the base branch (only `land` does), force-push, skip hooks or rewrite pushed commits.
- Repo with a `.land.json`: the request also authorises merging. Use the `land` skill (`land verify`,
  `land check`, `land`) instead of superpowers' finishing menu and final reviewer; execute plans inline,
  without implementer or reviewer subagents, unless the user asks for them. Without one, `intake`
  sets the repo up; outside `intake`, stop at the pushed branch.

## Paths and persistence

- The project is mounted at `/workspaces/<name>-<hash>` (your cwd); `/workspace` is a
  symlink to it. Your per-project memory is keyed by that path.
- Persisted across container re-runs: login, `projects/` + memory, prompt history,
  file-history, sessions, `~/.trail`, and your scratchpad (`/tmp/claude-<uid>`, found
  again on `--resume`, pruned after 14 idle days). Anything the user keeps goes in the project. Skills, commands and plugins are baked in.
- Vendor tooling is a read-only host mount: Telink SDK `/opt/telink/sdk`, STM32CubeCLT
  `/opt/st/clt`, STM32CubeWBA `/opt/st/cubewba`. Absent mounts are normal, not a fault.
- **Ports reachable from the host browser: `$DEV_PORT_RANGE`** (e.g. `20140-20159`)
  plus any in `$DEV_PORTS`, published 1:1 on the host's `127.0.0.1`. Run dev servers on a port from that range, bound to `0.0.0.0` (a server on
  `127.0.0.1` inside is unreachable), and give the user `http://localhost:<port>`.
- Devices attach while the container runs (`/dev/bus/usb`, input, ALSA live;
  `ttyACM`/`ttyUSB`/`hidraw` via `dev-attach`). udev rules are a HOST concern.

## MAINTENANCE RULE: read this before adding a skill, command or tool

This image is built from the `docker-dev` repo. Do all of this in the same change:

1. **Skills are directories**: `claude-baseline/skills/<name>/SKILL.md` with `name` and
   `description` frontmatter (a bare `<name>.md` is never indexed). Make the
   description name concrete cues: chips, file names, tools, error strings.
2. Add one line to the table above only if it is a new tool or toolchain; put detail in the skill.
3. Add a `dev-doctor` check in `dev-doctor-checks/` for anything that can be missing.
4. Add it to `tests/parity/manifest.txt` (`tools/gen-parity-manifest.sh`) and assert it in `tests/smoke.d/`.
5. Keep this file under 120 lines; the smoke test enforces it.
