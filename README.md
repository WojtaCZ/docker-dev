# docker-dev

One dev container for everything: ARM Cortex-M, WCH RISC-V and Telink firmware, a PC
app, and its web interface. Every toolchain, debug tool and hardware-interface tool is
baked in at build time (nothing is installed in a running container), and Claude Code
inside it picks the right tool from the project you are in.

The former `docker-dev-embedded-{base,arm,wch,telink}` and `docker-dev-web` images were
merged into this one. Design: `docs/superpowers/specs/2026-10-24-unified-dev-container-design.md`.

## Quick start

```bash
./scripts/dev-up.sh                  # builds the image, mounts $(pwd), opens a shell
./scripts/dev-up.sh ~/code/project   # a specific project
DEV_DOCTOR=1 ./scripts/dev-up.sh     # run dev-doctor and exit
```

Start it on the dev-workspace folder (from anywhere; drop `DEV_NO_BUILD=1` to rebuild first):

```bash
DEV_NO_BUILD=1 ~/Documents/docker-dev/docker-dev/scripts/dev-up.sh ~/Documents/dev-workspace
```

Windows: `.\scripts\dev-up.ps1` is a WSL2 shim (probe passthrough needs Linux device
nodes); attach probes with `usbipd attach --wsl` first. VS Code: "Reopen in Container".

The project appears at `/workspaces/<name>-<hash>` (your cwd); `/workspace` is a symlink
to it. The hash keeps two folders with the same name apart, which matters because Claude's
per-project memory is keyed by that path.

## What is inside

| Area | Tools |
|---|---|
| Base | Arch Linux, `dev` user (passwordless sudo), git, gh, jq, node, python/uv, cmake, ninja, clang, multiarch gdb |
| ARM Cortex-M | `arm-none-eabi-*`, CMSIS_6, CMSIS-DSP (m0+, m3, m4f, m7f, m33f), ST device headers (16 families), STM32 SVDs |
| WCH RISC-V | xPack `riscv-none-elf-*`, `wlink`, `wchisp`, ch32fun |
| Telink TLSR8258 | runtime pieces; the compiler is a **host mount** (EULA) |
| Debug / bench | openocd, probe-rs, pyocd, st-flash, dfu-util, sigrok-cli, `ppk2` (Nordic PPK2 power profiler), picocom, bluetoothctl, ALSA tools |
| Web | php, composer, deno, bun, nginx, chromium for Playwright, lighthouse, sqlite, DB clients; Claude plugins frontend-design, impeccable, modern-web-guidance, chrome-devtools-mcp |
| Docs | `docs-init` / `docs-build`: doxygen + graphviz (firmware API docs), one Markdown manual built as a mkdocs-material website and a typst PDF (via pandoc); no TeX Live. `/write-manual` in Claude |
| Trail-Code | `trail`, set up per project automatically (below) |

`dev-doctor` reports on all of it.

## How a toolchain is chosen

By project, never by container. Each component directory carries a profile:

| Marker | Runner | Cross prefix |
|---|---|---|
| `.mcu-profile.json`, `core: cortex-*` | `mcu build/flash/debugServer/size/test` | `arm-none-eabi-` |
| `.mcu-profile.json`, `core: rv32*` | `mcu ...` | `riscv-none-elf-` |
| `.mcu-profile.json`, `core: tc32` | `mcu ...` (needs the Telink SDK mounted) | `tc32-elf-` |
| `.web-profile.json` / `package.json` / `composer.json` | `web dev/build/test` (`web --init` detects the stack) | n/a |

`mcu` finds the nearest `.mcu-profile.json` upward, runs from that directory and exports
`CROSS_PREFIX` from the profile's `crossPrefix` (derived from `core`/`march` for older
profiles); `mcu --cross-prefix` prints it. There is no container-wide `CROSS_PREFIX`.

Scaffold with `/scaffold-mcu-project <arm|wch|telink> <part>`, `/stm32-new-project <part>`,
`/ch32-new-project <part>`. Skills live at user level and trigger on what you are doing,
not on the directory, so a repo with firmware and a web UI has both sets available.

**Multi-component repos** (firmware + app + web): keep each component's profile in its
own directory; Claude keeps an optional `.dev-components.json` at the root
(`[{"path":"fw","kind":"fw-arm"},{"path":"ui","kind":"web"}]`) so it need not rediscover the layout.

## Devices

`dev-up.sh` passes devices through **live**; nothing needs a restart:

- `/dev/bus/usb`, `/dev/input`, `/dev/snd` are bind-mounted live, with wildcard
  device-cgroup rules, so any probe works (libusb) regardless of vendor/product ID.
- `ttyACM*`, `ttyUSB*`, `hidraw*` are flat in `/dev`: `scripts/dev-attach.sh attach /dev/ttyUSB0`
  (or `detach`) mknods them into every running container labelled `dev.attach=1` (which
  `dev-up.sh` sets; `DEV_CONTAINER=<name>` targets just one); the udev rule from
  `sudo scripts/install-host-udev-rules.sh` does it on every hotplug.
- Bluetooth uses the host's bluetoothd through the system D-Bus socket.
- Probe permissions are a HOST concern: run the udev installer once.

## Vendor tooling (host mounts, auto-detected)

`DEV_TELINK_SDK` (`~/telink/Telink_825X_SDK` → `/opt/telink/sdk`), `DEV_CUBECLT`
(`~/st/STM32CubeCLT`), `DEV_CUBEWBA` (`~/st/cubewba`, required for STM32WBA BLE),
`DEV_ASSETS` (`/opt/assets`). Missing mounts are normal, not a fault.

## Trail-Code

`trail-ensure` runs from a SessionStart hook and sets Trail up (or refreshes it) in the
project: `trail init --agents claude --yes`, then `trail build` on later runs, with
`--follow-submodules`/`--follow-nested-repos` where the layout needs them, and one map
at the parent for a folder of separate repos. It **never commits**; it tells you which
files appeared and which already-tracked files changed. `/trail-setup` does it on demand.

Repos cloned mid-session are picked up too: the entrypoint starts `trail-ensure --watch`
on the workspace, which polls every 20 s (`DEV_TRAIL_WATCH_INTERVAL`) and runs the same
setup once a new repo has settled (HEAD resolves, no `index.lock`), whether it was cloned
in the container or on the host. Clone directly into the workspace (`<workspace>/<repo>`);
a folder of repos is scanned one level deep. Log: `/tmp/trail-watch.log` in the container;
`DEV_TRAIL_WATCH=0` turns only the watcher off. Runs share a lock, so the hook and the
watcher never run Trail at the same time.

A folder with many unrelated repos can limit Trail to the ones that belong together: put
their names, one per line, in `.trail-repos` in that folder (`#` starts a comment). Only
those are set up, and a session started in the folder searches only their maps. A repo
cloned later is ignored until you add it to the list.

Turn it off with an empty `.no-trail` file in a repo, or `DEV_TRAIL=0`. Telemetry is off
(`trail telemetry disable` at build time).

One thing to know: `trail init` reads your past Claude sessions for the repo (using Claude
under your login, so it counts toward your usage) and the review comments on the last 50
merged PRs through `gh`. None of it goes to Trail.

## Autonomous landing

Run `dev-agents` in the workspace folder and give tasks in the **chat** on the left, one after the
other. For each it looks at the project, asks everything it needs **once**, queues the task and is
ready for the next. The **worker** does the queued tasks one by one in the background, in the same folder,
until each is checked and pushed. Designs: `docs/superpowers/specs/2026-12-28-chat-and-worker-design.md`,
`docs/superpowers/plans/2026-12-27-land-gate.md`.

- You can clear the chat after every message: the queue holds everything, and a new or cleared chat starts
  with a short summary of it.
- A task may need one that is not finished: the chat notices or you say so, and it waits for that one.
- A task that gets stuck is set aside with its question, and the next one runs. The bar at the bottom shows
  `NEED YOU`; answer in the chat.
- Do not edit a repo by hand while a task runs in it. Uncommitted leftovers put the worker on hold until they are gone.
- Plain `claude`, without `dev-agents`, does the task itself in that session.

What happens to a task:

1. For anything but a small change, the `intake` skill writes a request file: your words, your
   answers, its assumptions and the pass/fail checks it chose.
2. The worker starts a fresh session for the task, which writes the change on a branch. It is the only agent that edits code.
3. `land verify` runs the repo's own checks and, if configured, flashes and tests the board.
4. `land check` starts a fresh `checker` agent (Sonnet), which gets the request and the diff and tries to break it.
   A PASS counts only for the request it was given; a FAIL stays with its commit.
5. `land` pushes exactly that commit to the base branch, never forced, and prints the undo
   command. Three failed checks on a branch stop the work until you type `! land reset`.

Everywhere else agents work on a branch from the current `origin/<base>`, commit one change at a
time in the repo's own style, and push the branch; they leave your uncommitted files alone.

Agents set a repo up themselves the first time a feature or queued task needs it: test suite,
`testPass`, `.land.json`. They stop at a branch in repos that are not yours, or where a push to
the base branch deploys or publishes. They may add checks later, never remove one. By hand:

```json
{ "base": "main",
  "verify": ["cmake -S tests -B build-host", "cmake --build build-host", "ctest --test-dir build-host --output-on-failure"],
  "bench": { "probe": "<probe USB serial>", "commands": ["<flash command using $LAND_PROBE>", "<test command>"] } }
```

`bench` is optional. It flashes only through the named probe, and refuses when that probe is
missing or when several probes are connected and a command does not use `$LAND_PROBE`.
Changes to flash settings, option bytes or read protection are not flashed until you type
`! land allow-bench`.

The pre-push hook stops Claude (also on the host) from pushing the base branch or tags any
other way. Your own pushes from a terminal are not affected. This guards against mistakes; it
is not a security boundary. `DEV_DOCKER=0` keeps the host's Docker socket out of the container.

Claude must not stop at permission prompts: start it with `claude --permission-mode auto`
(`dev-agents` does). A probe is pinned by its USB serial, so it needs a readable one; `land
init` lists what is connected.

In a repo that holds firmware and other code, `"paths": ["fw/"]` in `bench` limits the board
test to changes below those folders.

### Watching the agents

Run `dev-agents` in the container (`dev-up.sh` again from another terminal opens a second shell
in it). It works in the current folder, also a flat workspace with many repos. The first time in a repo Claude asks
whether you trust the folder.

It opens a tmux window (`dev-agents repo1 repo2`: one each, for unrelated projects side by side): the chat on the
left; on the right the worker, the checker (other subagents until it starts) and the build/test/flash output.
Those three only show what happens. The bar at the bottom shows the tasks and how much of the 5-hour and weekly
limits is used, at most a few minutes old. Several projects can run at once, but they share the
usage limit. Keep one window per project.
Ctrl-b n / p switches projects, Ctrl-b z zooms a pane, Ctrl-b d leaves the agents running.

### Without a chat (`dev-queue`)

The chat uses `dev-queue` for you. For scripts and scheduled jobs, where nobody can be asked: `dev-queue add "<request>"`, then
`dev-queue run --once` works the list off, one fresh session per request. A request that lacks
something is set aside with its question (`dev-queue status`, `dev-queue answer <id> "<text>"`).
`DEV_NOTIFY_URL` gets a short message when a task ends. Do not edit repos in that folder meanwhile.

## Work notes

Claude keeps notes of what it is doing in `<project>/.claude-notes/` (`progress.md` for the
main session, `agents/<name>.md` per subagent), so a usage limit or a container crash does
not lose the thread: a SessionStart hook replays `progress.md` on start, resume and compact,
and a SubagentStart hook tells each subagent where to write. The folder is inside the
bind-mounted project (survives anything), added to `.git/info/exclude` (never committed,
never shows as a change). Opt out with an empty `.no-notes` file or `DEV_NOTES=0`.

## Migrating from the old images

- **Re-run `sudo scripts/install-host-udev-rules.sh`.** A host that still has the old arm
  rule installed points at the old checkout's helper (container `dev-emb-arm`); hotplug
  stops reaching the new containers until the rule is replaced.
- Containers are now named `dev-<project>-<hash>`; scripts that used `dev-emb-arm`,
  `dev-web` etc. need `DEV_CONTAINER=` or the new name.
- Old container-only Claude state (prompt history, sessions) is not migrated: copy it into
  `~/.claude-dev` (`DEV_STATE_DIR`) if you want it.
- The devcontainer now mounts the Telink SDK, CubeCLT and CubeWBA from `~/telink` and `~/st`
  (the folders are created empty if missing; `dev-doctor` then reports "not mounted").

## Persistence

Across `--rm` runs: login, `projects/` and memory (shared with the host's `~/.claude`),
and the container-private state in `DEV_STATE_DIR` (default `~/.claude-dev`: prompt
history, file-history, backups, sessions, and `tmp/` holding Claude's per-session
scratchpads, pruned after `DEV_SCRATCH_DAYS` idle days, default 14) plus `~/.trail`. Skills, commands and plugins
are baked into the image. Package caches are named volumes (`dev-cache-*`).

## Switches

| Variable | Effect |
|---|---|
| `DEV_IMAGE`, `DEV_CONTAINER` | local tag (`dev-template`) and container name (default `dev-<project>-<hash>`, so two projects can run side by side) |
| `DEV_NO_BUILD`, `DEV_NO_PULL`, `DEV_REBUILD` | skip the build / skip `--pull` / `--no-cache` |
| `DEV_NO_CACHE_VOLUMES`, `DEV_SKIP_UPDATE` | no cache volumes / skip `claude update` at start |
| `DEV_DOCTOR` | run `dev-doctor` and exit |
| `DEV_TRAIL=0` | no automatic Trail setup |
| `DEV_PORT_RANGE=20000-20019` | port range published 1:1 on 127.0.0.1 and exported into the container, so Claude runs dev servers there. Default: a per-project block of 20 in 20000-29999 from the workspace hash (printed at start); `none` disables |
| `DEV_PORTS="3000 8080"` | publish extra dev-server ports on 127.0.0.1 |
| `DEV_NO_SERVICES` | do not join the `docker-dev-web` service network |
| `DEV_PROBE=/dev/ttyXX` | one extra static device |
| `DEV_STATE_DIR` | where the container-private Claude state lives |
| `DEV_TELINK_SDK`, `DEV_CUBECLT`, `DEV_CUBEWBA`, `DEV_ASSETS` | vendor mounts |
| `DEV_PRINT=1` | print the `docker run` argv and exit |

Backing services for web work (MariaDB, Postgres, Redis, Mailpit):
`docker compose -f compose/docker-compose.yml up -d`; `dev-up.sh` then joins their network.

## Tests

```bash
bash tests/run-unit.sh                  # unit tests, in a throwaway container (the host needs no jq)
bash tests/unit/static.sh               # devcontainer/CI/doc checks
bash tests/merge-parity.sh repo         # nothing from the old images is missing (repo side)
docker run --rm -e DEV_SKIP_UPDATE=1 -v "$PWD/tests:/tests:ro" dev-template bash /tests/smoke.sh
```

`tests/parity/manifest.txt` is generated from the real old repos by
`tools/gen-parity-manifest.sh <dir-with-the-old-repos>`; `merge-parity.sh image` checks the built image.

## Adding things

Read the MAINTENANCE RULE at the end of `claude-baseline/CLAUDE.layer.md`: skills are
directories, tools get a doctor check, everything is asserted in `tests/smoke.d/`, and
the baseline memory stays under 120 lines.

## CI

`publish.yml` builds, lints, runs the parity check, unit tests and smoke test, then pushes
`ghcr.io/<owner>/docker-dev` (`latest`, branch, semver, sha). The repo was renamed from
`docker-dev-template`; the old `ghcr.io/<owner>/docker-dev-template` package is no longer updated. It also rebuilds
weekly to pick up Arch updates. `promote-stable.yml` moves `:stable` only after the
latest main build is green.
