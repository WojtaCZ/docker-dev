#!/usr/bin/env bash
# Headless build + run for the unified dev container on Linux.
#
# One image holds every toolchain (ARM Cortex-M, WCH RISC-V, Telink runtime, web),
# the debug probes' userland and Trail-Code. Devices are passed through LIVE: probes,
# boards, serial ports, HID, input and ALSA nodes can be attached after start.
#
# Usage:
#   ./scripts/dev-up.sh                   # workspace = $(pwd)
#   ./scripts/dev-up.sh /path/to/project
#
# The project is mounted at /workspaces/<name>-<hash> (the hash keeps two folders
# with the same name apart, so Claude's per-project memory never mixes them); the
# container's /workspace is a symlink to it, set up by entrypoint.sh.
#
# Env vars:
#   DEV_IMAGE=<name>       image tag              (default: dev-template)
#   DEV_CONTAINER=<name>   running container name (default: dev-<project>-<hash>, so two
#                          projects can run side by side)
#   DEV_NO_BUILD=1         skip docker build
#   DEV_NO_PULL=1          don't --pull the base image (offline / pin)
#   DEV_REBUILD=1          docker build --no-cache
#   DEV_NO_CACHE_VOLUMES=1 don't mount the persistent package caches
#   DEV_SKIP_UPDATE=1      skip `claude update` on container start
#   DEV_DOCTOR=1           run dev-doctor and exit
#   DEV_TRAIL=0            do not auto-set-up Trail-Code in projects (also: a `.no-trail` file)
#   DEV_PROBE=/dev/ttyXX   additional single device to pass through (static: must
#                          exist at container start, unlike /dev/bus/usb below)
#   DEV_PORT_RANGE=a-b     port range published on 127.0.0.1 (same numbers inside and
#                          out) and exported into the container so Claude uses it.
#                          Default: a per-project block of 20 in 20000-29999 derived
#                          from the workspace hash, so side-by-side projects don't
#                          clash. DEV_PORT_RANGE=none publishes no range.
#   DEV_PORTS="3000 8080"  extra ports to publish on 127.0.0.1
#   DEV_NO_SERVICES=1      don't join the docker-compose service network
#   DEV_ASSETS=<path>      read-only mount at /opt/assets for licence-encumbered
#                          material (commercial fonts, private registry creds, ...)
#   DEV_STATE_DIR=<path>   container-private Claude state (default ~/.claude-dev):
#                          prompt history, file-history, backups, sessions, ...
#                          kept apart from the host's ~/.claude so pids and
#                          sessions of the two never collide. Also holds tmp/, the
#                          persisted Claude scratchpads
#   DEV_CLAUDE_CREDS=<f>   Claude login file to share (default: ~/.claude/.credentials.json; in
#                          WSL the Windows one when that has no valid login)
#   DEV_NOTIFY_URL=<url>   dev-queue POSTs a short message here when a task ends (ntfy topic)
#   DEV_SCRATCH_DAYS=<n>   prune persisted scratchpads idle for n days (default 14)
#   DEV_CLIPBOARD=0        don't forward the host display socket (Wayland, else X11);
#                          without it, images can't be pasted into Claude
#   DEV_DOCKER=0           don't hand the container the host Docker socket (default: on
#                          when present; host-root equivalent). DEV_DOCKER_SOCK=<path>
#                          overrides the socket (else unix:// DOCKER_HOST, else
#                          /var/run/docker.sock). The project is also mounted at its host
#                          path, exported as DEV_HOST_WORKSPACE, for bind mounts
#   DEV_PRINT=1            print the final `docker run` argv, one per line, and exit
#                          (no build, no docker call; used by the unit tests)
#
# Optional host-mounted vendor tooling (none is redistributable, so none is baked
# into the image). Each is auto-detected at its default path:
#   DEV_TELINK_SDK=<path>  Telink SDK     -> /opt/telink/sdk   (default ~/telink/Telink_825X_SDK)
#                          carries the tc32 compiler blob under tools/tc32/bin
#   DEV_CUBECLT=<path>     STM32CubeCLT   -> /opt/st/clt       (default ~/st/STM32CubeCLT)
#                          STM32_Programmer_CLI + ST-LINK GDB server; day-one silicon support
#   DEV_CUBEWBA=<path>     STM32CubeWBA   -> /opt/st/cubewba   (default ~/st/cubewba)
#                          REQUIRED for BLE on STM32WBA (ST binary libraries, SLA0044)
#
# Test hooks (default to the real system): DEV_ROOT=/dev, DEV_PROC_DEVICES=/proc/devices,
# DEV_DBUS_SOCKET=/run/dbus/system_bus_socket, DEV_X11_DIR=/tmp/.X11-unix,
# DEV_DOCKER_SOCK=/var/run/docker.sock.

set -euo pipefail

IMAGE_NAME="${DEV_IMAGE:-dev-template}"
WORKSPACE_ARG="${1:-$(pwd)}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

DEV_ROOT="${DEV_ROOT:-/dev}"
PROC_DEVICES="${DEV_PROC_DEVICES:-/proc/devices}"
BT_SOCK="${DEV_DBUS_SOCKET:-/run/dbus/system_bus_socket}"
PRINT="${DEV_PRINT:-0}"

# Host-side files and directories that must exist before they can be bind-mounted.
# In DEV_PRINT mode nothing on the host is created.
ensure_dir()  { [ "$PRINT" = "1" ] || mkdir -p "$1"; }
ensure_file() { [ "$PRINT" = "1" ] || { mkdir -p "$(dirname "$1")"; touch "$1"; }; }

# Major number of a /proc/devices entry, read rather than hardcoded: hidraw's is
# assigned dynamically at module load (it differs between boots).
major_of() { awk -v n="$1" '$2 == n { print $1 }' "$PROC_DEVICES" 2>/dev/null || true; }

# Mount name for a workspace: <sanitised basename>-<first 8 hex of sha256(abs path)>.
workspace_mount_name() {
    local abs="$1" base
    base="$(printf '%s' "$(basename "$abs")" | LC_ALL=C tr -c 'A-Za-z0-9._-' '_')"
    [ -n "$base" ] && [ "$base" != "/" ] || base="root"
    printf '%s-%s' "$base" "$(printf '%s' "$abs" | sha256sum | cut -c1-8)"
}

WORKSPACE="$(cd "$WORKSPACE_ARG" && pwd -P)"
WS_MOUNT="/workspaces/$(workspace_mount_name "$WORKSPACE")"
# Per-project default: a fixed name would make a second project fail with a docker
# name conflict. The "dev-" prefix also guarantees a valid leading character.
CONTAINER_NAME="${DEV_CONTAINER:-dev-${WS_MOUNT#/workspaces/}}"

if [ "$PRINT" != "1" ] && [ "${DEV_NO_BUILD:-0}" != "1" ]; then
    BUILD_FLAGS=()
    [ "${DEV_NO_PULL:-0}" != "1" ] && BUILD_FLAGS+=("--pull")
    [ "${DEV_REBUILD:-0}" = "1" ]  && BUILD_FLAGS+=("--no-cache")
    docker build "${BUILD_FLAGS[@]}" -t "$IMAGE_NAME" "$REPO_ROOT"
fi

CLAUDE_JSON="$HOME/.claude.json"
CLAUDE_DIR="$HOME/.claude"
CLAUDE_CREDS="${DEV_CLAUDE_CREDS:-$CLAUDE_DIR/.credentials.json}"
# WSL has a home of its own, and its login expires unnoticed while Windows stays logged in.
# Without a renewable login here, use the Windows one: the same file, never a copy, because
# renewing one copy invalidates the other.
win_home() { # the Windows home as a WSL path; nothing outside WSL
    command -v cmd.exe >/dev/null && command -v wslpath >/dev/null || return 0
    ( cd /mnt/c 2>/dev/null; wslpath "$(cmd.exe /c 'echo %USERPROFILE%' 2>/dev/null | tr -d '\r')" 2>/dev/null ) || true
}
if [ -z "${DEV_CLAUDE_CREDS:-}" ] && ! grep -qs '"refreshToken" *: *"[^"]' "$CLAUDE_CREDS"; then
    win_home="$(win_home)"
    if [ -n "$win_home" ] && grep -qs '"refreshToken" *: *"[^"]' "$win_home/.claude/.credentials.json"; then
        CLAUDE_CREDS="$win_home/.claude/.credentials.json"
        echo "info: no valid Claude login in WSL; using the Windows one" >&2
    fi
fi
STATE_DIR="${DEV_STATE_DIR:-$HOME/.claude-dev}"
if [ ! -f "$CLAUDE_JSON" ]; then
    echo "WARN: $CLAUDE_JSON not found. Run 'claude' on the host at least once." >&2
fi
ensure_dir "$CLAUDE_DIR"
ensure_file "$CLAUDE_JSON"
if [ "$PRINT" != "1" ]; then
    [ -f "$CLAUDE_CREDS" ] || { touch "$CLAUDE_CREDS"; chmod 600 "$CLAUDE_CREDS"; }
fi

# .claude.json and .credentials.json are bind-mounted straight onto their final
# in-container paths, NOT through an entrypoint-time symlink. `claude login`
# persists credentials with a write-temp-then-rename(2), and rename(2) onto a plain
# symlink just replaces the symlink with a new inode, silently orphaning the host
# file, so a login done inside a --rm container never survived a restart. A real
# bind mount IS a mount point: rename(2) onto it fails EBUSY, which Claude Code's
# credential writer catches and falls back to copyFile(), which writes through to
# the real host file.
MOUNTS=(
    -v "$WORKSPACE:$WS_MOUNT"
    -v "$CLAUDE_JSON:/home/dev/.claude.json"
    -v "$CLAUDE_CREDS:/home/dev/.claude/.credentials.json"
)
# Transcripts and per-project memory are shared with the host's Claude on purpose.
for shared in projects memory; do
    if [ -e "$CLAUDE_DIR/$shared" ]; then
        MOUNTS+=(-v "$CLAUDE_DIR/$shared:/home/dev/.claude/$shared")
    fi
done

# Everything else the container's Claude keeps that would die with a --rm container
# (prompt history, undo snapshots, backups, session registry) lives in a
# container-private host directory, so a re-run picks up where the last one left off.
STATE_FILES=(history.jsonl)
STATE_DIRS=(file-history backups sessions session-env shell-snapshots)
for f in "${STATE_FILES[@]}"; do
    ensure_file "$STATE_DIR/$f"
    MOUNTS+=(-v "$STATE_DIR/$f:/home/dev/.claude/$f")
done
for d in "${STATE_DIRS[@]}"; do
    ensure_dir "$STATE_DIR/$d"
    MOUNTS+=(-v "$STATE_DIR/$d:/home/dev/.claude/$d")
done
# Claude Code's per-session scratchpads live under /tmp/claude-<uid>/<project>/<session>/.
# Persisting them means `claude --resume` finds its build trees and intermediate files
# again; a new session still starts with an empty one. The container user has the host
# UID (entrypoint.sh remaps it), and entrypoint.sh prunes sessions idle for
# DEV_SCRATCH_DAYS (default 14).
ensure_dir "$STATE_DIR/tmp"
[ "$PRINT" = "1" ] || chmod 700 "$STATE_DIR/tmp"
MOUNTS+=(-v "$STATE_DIR/tmp:/tmp/claude-$(id -u)")

# `land` state (verdicts, failure counts, probe locks): must outlive the container and be
# shared by containers running side by side.
ensure_dir "$STATE_DIR/land"
MOUNTS+=(-v "$STATE_DIR/land:/home/dev/.cache/land")

# Trail-Code personal learnings: shared with the host so they follow the user.
ensure_dir "$HOME/.trail"
MOUNTS+=(-v "$HOME/.trail:/home/dev/.trail")

# The host's SSH known_hosts, read-only, so private git servers the host already
# trusts work too. The image's pinned /etc/ssh/ssh_known_hosts covers the big forges.
if [ -f "$HOME/.ssh/known_hosts" ]; then
    MOUNTS+=(-v "$HOME/.ssh/known_hosts:/etc/ssh/ssh_known_hosts2:ro")
fi

# Persistent package caches. Without these every `--rm` run re-downloads npm, uv,
# cargo, composer, bun and deno content from scratch.
if [ "${DEV_NO_CACHE_VOLUMES:-0}" != "1" ]; then
    MOUNTS+=(
        -v "dev-cache-npm:/home/dev/.npm"
        -v "dev-cache-uv:/home/dev/.cache/uv"
        -v "dev-cache-cargo:/home/dev/.cargo"
        -v "dev-cache-pkg:/home/dev/.cache/pkg"
        -v "dev-cache-pyocd:/opt/pyocd"
        -v "dev-cache-ccache:/home/dev/.cache/ccache"
        -v "dev-cache-bun:/home/dev/.bun/install/cache"
        -v "dev-cache-deno:/home/dev/.cache/deno"
        -v "dev-cache-composer:/home/dev/.cache/composer"
    )
fi

# Optional vendor tooling, mounted read-only if present on the host.
TELINK_SDK="${DEV_TELINK_SDK:-$HOME/telink/Telink_825X_SDK}"
CUBECLT="${DEV_CUBECLT:-$HOME/st/STM32CubeCLT}"
CUBEWBA="${DEV_CUBEWBA:-$HOME/st/cubewba}"
if [ -d "$TELINK_SDK" ]; then
    MOUNTS+=(-v "$TELINK_SDK:/opt/telink/sdk:ro")
    echo "info: mounting Telink SDK from $TELINK_SDK" >&2
fi
if [ -d "$CUBECLT" ]; then
    MOUNTS+=(-v "$CUBECLT:/opt/st/clt:ro")
    echo "info: mounting STM32CubeCLT from $CUBECLT" >&2
fi
if [ -d "$CUBEWBA" ]; then
    MOUNTS+=(-v "$CUBEWBA:/opt/st/cubewba:ro")
    echo "info: mounting STM32CubeWBA from $CUBEWBA (BLE stack available)" >&2
fi
if [ -n "${DEV_ASSETS:-}" ] && [ -d "$DEV_ASSETS" ]; then
    MOUNTS+=(-v "$DEV_ASSETS:/opt/assets:ro")
    echo "info: mounting assets from $DEV_ASSETS at /opt/assets" >&2
fi

# USB / probe passthrough: hotplug-capable, no container restart needed to pick up
# a probe attached after this script has started the container.
#
# `--device=/dev/bus/usb` makes Docker walk the directory ONCE at creation, mknod
# only the nodes it finds then, and cgroup-allow only those major:minor pairs;
# anything plugged in afterwards is invisible because the device cgroup never
# allowed it. Fix: bind-mount the directory itself (a live view) and grant a
# wildcard on USB's kernel-assigned major (189) with --device-cgroup-rule, so every
# future minor is already permitted. This also means probes the container has never
# seen work with no vendor/product allow-list.
USB_ARGS=()
if [ -d "$DEV_ROOT/bus/usb" ]; then
    USB_ARGS+=(-v "$DEV_ROOT/bus/usb:/dev/bus/usb" --device-cgroup-rule='c 189:* rmw')
else
    echo "WARN: $DEV_ROOT/bus/usb not present on this host; no probe passthrough." >&2
fi
[ -d "$DEV_ROOT/serial/by-id" ] && USB_ARGS+=(-v "$DEV_ROOT/serial/by-id:/dev/serial/by-id:ro")
# /sys/bus/usb is deliberately NOT bind-mounted: Docker Desktop's WSL integration
# replays every bind source when its distro proxy starts and fails the whole
# integration if one no longer exists. The container's own /sys has it anyway.
# DEV_PROBE stays a static, one-shot --device.
[ -n "${DEV_PROBE:-}" ] && [ -e "$DEV_PROBE" ] && USB_ARGS+=(--device="$DEV_PROBE")

# Flat /dev nodes (hidraw, ttyACM, ttyUSB) have no per-subsystem directory to
# bind-mount live and a bind-mounted node is pinned to one host inode, so they are
# NOT bind-mounted: scripts/dev-attach.sh mknods them into the running container,
# once at start (watcher below) and on every hotplug via its udev rule. The cgroup
# grant is still a wildcard on each major (read from /proc/devices), so a node that
# appears later only needs a mknod, never a new container.
#   hidraw : a USB device under test that enumerates as HID
#   ttyACM : CDC-ACM debug probes' virtual COM port (ST-Link VCP, ...)
#   ttyUSB : USB-serial adapters (FTDI/CP210x/CH340, the Telink programmer path)
# A subsystem is only listed in /proc/devices once its module is loaded, i.e. after
# the first such device was plugged in since boot. ttyACM (166) and ttyUSB (188) have
# kernel-fixed majors, so they fall back to those; hidraw's is dynamic and cannot.
for subsys in hidraw ttyACM:166 ttyUSB:188; do
    major="$(major_of "${subsys%%:*}")"
    [ -z "$major" ] && [ "$subsys" != "${subsys#*:}" ] && major="${subsys#*:}"
    [ -n "$major" ] && USB_ARGS+=(--device-cgroup-rule="c $major:* rmw")
done

# /dev/input (touch panels, styluses, anything with a Linux input handler) and
# /dev/snd (USB-MIDI interfaces) ARE per-subsystem directories: bind mounts are live.
INPUT_MAJOR="$(major_of input)"
if [ -d "$DEV_ROOT/input" ]; then
    USB_ARGS+=(-v "$DEV_ROOT/input:/dev/input")
    [ -n "$INPUT_MAJOR" ] && USB_ARGS+=(--device-cgroup-rule="c $INPUT_MAJOR:* rmw")
else
    echo "WARN: $DEV_ROOT/input not present on this host; no touch/HID input passthrough." >&2
fi
ALSA_MAJOR="$(major_of alsa)"
if [ -d "$DEV_ROOT/snd" ] && [ -n "$ALSA_MAJOR" ]; then
    USB_ARGS+=(-v "$DEV_ROOT/snd:/dev/snd" --device-cgroup-rule="c $ALSA_MAJOR:* rmw")
else
    echo "WARN: $DEV_ROOT/snd not present on this host; no ALSA MIDI passthrough." >&2
fi

# Bluetooth: the host's bluetoothd owns the adapter; the container only needs the
# system D-Bus socket to reach it (bluetoothctl, bleak, BlueZ D-Bus API). No
# --net=host or raw HCI access. A single-file live bind mount, so it must exist at
# container start.
if [ -S "$BT_SOCK" ] || { [ "$PRINT" = "1" ] && [ -e "$BT_SOCK" ]; }; then
    USB_ARGS+=(-v "$BT_SOCK:$BT_SOCK")
else
    echo "WARN: $BT_SOCK not present on this host; no Bluetooth passthrough." >&2
fi

# The numeric dialout/plugdev/input GIDs differ between the Arch container and the
# host distro, so pass the host's through explicitly. A device-cgroup-rule only
# grants the cgroup permission to open the node; the node itself is root:<group>
# 0660, so `dev` must be in that GID to read() it. Arch-family hosts have no
# dialout (serial nodes are root:uucp, ALSA nodes root:audio).
GROUP_ARGS=()
for g in dialout plugdev input uucp audio; do
    gid="$(getent group "$g" 2>/dev/null | cut -d: -f3 || true)"
    [ -n "$gid" ] && GROUP_ARGS+=(--group-add "$gid")
done

# Docker outside of Docker: the image carries the docker CLI/compose/buildx but no
# usable daemon (dockerd needs privileges a dev container must not have). Hand it the
# HOST engine's socket instead, so `docker build` / `docker run` / `docker compose up`
# inside run sibling containers on the host. This is root-equivalent on the host, hence
# DEV_DOCKER=0 to opt out.
#
# Bind-mount sources in those commands are resolved by the HOST daemon, so a path like
# /workspaces/<name>-<hash>/data means nothing to it. The project is therefore ALSO
# mounted at its real host path and exported as DEV_HOST_WORKSPACE: `cd "$DEV_HOST_WORKSPACE"`
# before `docker run -v "$PWD/x:/x"` or `docker compose up` with relative volumes.
DOCKER_ARGS=()
if [ "${DEV_DOCKER:-1}" != "0" ]; then
    DOCKER_SOCK="${DEV_DOCKER_SOCK:-}"
    if [ -z "$DOCKER_SOCK" ]; then
        case "${DOCKER_HOST:-}" in
            unix://*) DOCKER_SOCK="${DOCKER_HOST#unix://}" ;;
            "")       DOCKER_SOCK="/var/run/docker.sock" ;;
        esac
    fi
    if [ -n "$DOCKER_SOCK" ] && { [ -S "$DOCKER_SOCK" ] || { [ "$PRINT" = "1" ] && [ -e "$DOCKER_SOCK" ]; }; }; then
        DOCKER_ARGS+=(-v "$DOCKER_SOCK:/var/run/docker.sock" -e DOCKER_HOST=unix:///var/run/docker.sock)
        # The socket is root:docker 0660; the docker group's GID differs per host, so
        # take it from the socket itself rather than from a group name.
        sock_gid="$(stat -c %g "$DOCKER_SOCK" 2>/dev/null || true)"
        [ -n "$sock_gid" ] && [ "$sock_gid" != "0" ] && DOCKER_ARGS+=(--group-add "$sock_gid")
        [ "$WORKSPACE" != "$WS_MOUNT" ] && DOCKER_ARGS+=(-v "$WORKSPACE:$WORKSPACE")
        DOCKER_ARGS+=(-e "DEV_HOST_WORKSPACE=$WORKSPACE")
        echo "info: host Docker engine available inside (host-root equivalent; DEV_DOCKER=0 disables)" >&2
    else
        echo "WARN: no host Docker socket (${DOCKER_SOCK:-DOCKER_HOST=$DOCKER_HOST}); docker inside the container won't work." >&2
    fi
fi

# UID alignment for the bind-mounted workspace.
USER_ARGS=()
HOST_UID="$(id -u)"
HOST_GID="$(id -g)"
if [ "$HOST_UID" != "1000" ] || [ "$HOST_GID" != "1000" ]; then
    USER_ARGS=(--user 0:0 -e "HOST_UID=$HOST_UID" -e "HOST_GID=$HOST_GID")
fi

ENV_ARGS=(-e "DEV_WORKSPACE=$WS_MOUNT")
[ "${DEV_SKIP_UPDATE:-0}" = "1" ] && ENV_ARGS+=(-e DEV_SKIP_UPDATE=1)
[ "${DEV_TRAIL:-1}" = "0" ] && ENV_ARGS+=(-e DEV_TRAIL=0)
[ -n "${DEV_SCRATCH_DAYS:-}" ] && ENV_ARGS+=(-e "DEV_SCRATCH_DAYS=$DEV_SCRATCH_DAYS")
[ -n "${DEV_NOTIFY_URL:-}" ] && ENV_ARGS+=(-e "DEV_NOTIFY_URL=$DEV_NOTIFY_URL")
# GitHub CLI auth: forward the host's token so `gh` works in a fresh container without
# `gh auth login` after every rebuild. An explicit GH_TOKEN/GITHUB_TOKEN wins; otherwise
# ask the host's gh. (Mounting ~/.config/gh would not work: gh usually keeps the token
# in the host keyring, not in hosts.yml.) DEV_NO_GH_TOKEN=1 opts out.
# Passed by name only (-e VAR, value inherited by `exec docker`), so the token never
# appears in the docker argv, `ps`, or DEV_PRINT output.
if [ -z "${GH_TOKEN:-}" ] && [ -z "${GITHUB_TOKEN:-}" ] && [ "${DEV_NO_GH_TOKEN:-0}" != "1" ] \
   && command -v gh >/dev/null 2>&1; then
    GH_TOKEN="$(gh auth token --hostname github.com 2>/dev/null || true)"
fi
[ -n "${GH_TOKEN:-}" ] && { export GH_TOKEN; ENV_ARGS+=(-e GH_TOKEN); }
[ -n "${GITHUB_TOKEN:-}" ] && { export GITHUB_TOKEN; ENV_ARGS+=(-e GITHUB_TOKEN); }

# Git identity: reuse the host's, passed as env rather than copying ~/.gitconfig
# (which would drag host-specific credential helpers and paths into the container).
GIT_NAME="$(git config --global user.name 2>/dev/null || true)"
GIT_EMAIL="$(git config --global user.email 2>/dev/null || true)"
# WSL often has none while Windows does. Without one, unattended sessions make one up.
if [ -z "$GIT_NAME$GIT_EMAIL" ]; then
    win_gitconfig="$(win_home)/.gitconfig"
    if [ -f "$win_gitconfig" ]; then
        GIT_NAME="$(git config -f "$win_gitconfig" user.name 2>/dev/null || true)"
        GIT_EMAIL="$(git config -f "$win_gitconfig" user.email 2>/dev/null || true)"
    fi
    [ -n "$GIT_EMAIL" ] || echo "WARN: no git identity on this host (git config --global user.name / user.email); commits made inside will lack yours." >&2
fi
if [ -n "$GIT_NAME" ]; then
    ENV_ARGS+=(-e "GIT_AUTHOR_NAME=$GIT_NAME" -e "GIT_COMMITTER_NAME=$GIT_NAME")
fi
if [ -n "$GIT_EMAIL" ]; then
    ENV_ARGS+=(-e "GIT_AUTHOR_EMAIL=$GIT_EMAIL" -e "GIT_COMMITTER_EMAIL=$GIT_EMAIL")
fi

SSH_ARGS=()
if [ -n "${SSH_AUTH_SOCK:-}" ] && [ -S "$SSH_AUTH_SOCK" ]; then
    SSH_ARGS=(-v "$SSH_AUTH_SOCK:/ssh-agent" -e SSH_AUTH_SOCK=/ssh-agent)
elif [ "$(uname -s)" = "Darwin" ]; then
    # Docker Desktop for Mac exposes the host ssh-agent at this magic socket
    SSH_ARGS=(-v /run/host-services/ssh-auth.sock:/ssh-agent -e SSH_AUTH_SOCK=/ssh-agent)
else
    echo "WARN: SSH_AUTH_SOCK not set; git over SSH won't work inside the container." >&2
fi

# Clipboard, so images pasted into Claude (Ctrl+V) reach it: Claude Code reads them
# by running xclip, then wl-paste, against the host display. The Wayland socket is
# preferred (WSLg provides one too); an X-only session gets the X11 socket instead.
# Any client on either socket can read the clipboard, and X11 also lets it watch
# input, hence the opt-out. Absolute WAYLAND_DISPLAY needs no XDG_RUNTIME_DIR inside.
CLIP_ARGS=()
X11_DIR="${DEV_X11_DIR:-/tmp/.X11-unix}"
if [ "${DEV_CLIPBOARD:-1}" != "0" ]; then
    WL_SOCK=""
    case "${WAYLAND_DISPLAY:-}" in
        "") ;;
        /*) WL_SOCK="$WAYLAND_DISPLAY" ;;
        *)  WL_SOCK="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}/$WAYLAND_DISPLAY" ;;
    esac
    if [ -n "$WL_SOCK" ] && { [ -S "$WL_SOCK" ] || { [ "$PRINT" = "1" ] && [ -e "$WL_SOCK" ]; }; }; then
        CLIP_ARGS=(-v "$WL_SOCK:/run/host-wayland/wayland-0"
                   -e WAYLAND_DISPLAY=/run/host-wayland/wayland-0)
    elif [ -n "${DISPLAY:-}" ] && [ -d "$X11_DIR" ]; then
        CLIP_ARGS=(-v "$X11_DIR:/tmp/.X11-unix:ro" -e "DISPLAY=$DISPLAY")
        if [ -n "${XAUTHORITY:-}" ] && [ -f "$XAUTHORITY" ]; then
            CLIP_ARGS+=(-v "$XAUTHORITY:/tmp/.host-Xauthority:ro" -e XAUTHORITY=/tmp/.host-Xauthority)
        fi
    else
        echo "WARN: no Wayland or X11 display found; pasting images into Claude won't work." >&2
    fi
fi

# Publish dev-server ports on loopback only (the web interface of whatever you build).
# The range keeps the same numbers on both sides, so a URL printed inside the
# container works unchanged in the host browser. The per-project default comes from
# the hash already in WS_MOUNT: 500 blocks of 20 ports in 20000-29999.
PORT_RANGE="${DEV_PORT_RANGE:-}"
if [ -z "$PORT_RANGE" ]; then
    block=$(( 16#${WS_MOUNT: -8} % 500 ))
    PORT_RANGE="$(( 20000 + block * 20 ))-$(( 20019 + block * 20 ))"
fi
PORT_ARGS=()
case "$PORT_RANGE" in
    none|0) PORT_RANGE="" ;;
    *)
        if ! [[ "$PORT_RANGE" =~ ^([0-9]+)-([0-9]+)$ ]] || \
           [ "${BASH_REMATCH[1]}" -lt 1 ] || [ "${BASH_REMATCH[2]}" -gt 65535 ] || \
           [ "${BASH_REMATCH[1]}" -gt "${BASH_REMATCH[2]}" ]; then
            echo "ERROR: DEV_PORT_RANGE='$PORT_RANGE' is not <first>-<last> within 1-65535" >&2
            exit 1
        fi
        PORT_ARGS+=(-p "127.0.0.1:${PORT_RANGE}:${PORT_RANGE}")
        ENV_ARGS+=(-e "DEV_PORT_RANGE=$PORT_RANGE")
        echo "info: publishing ports $PORT_RANGE on 127.0.0.1" >&2
        ;;
esac
for p in ${DEV_PORTS:-}; do
    PORT_ARGS+=(-p "127.0.0.1:${p}:${p}")
done
[ -n "${DEV_PORTS:-}" ] && ENV_ARGS+=(-e "DEV_PORTS=$DEV_PORTS")

# Join the backing-services network if `docker compose -f compose/docker-compose.yml up -d`
# has been run (mariadb, postgres, redis, mailpit).
NET_ARGS=()
if [ "${DEV_NO_SERVICES:-0}" != "1" ] && [ "$PRINT" != "1" ] && \
   docker network inspect docker-dev-web >/dev/null 2>&1; then
    NET_ARGS=(--network docker-dev-web)
    echo "info: joining the docker-dev-web service network (mariadb, postgres, redis, mailpit)" >&2
fi

CMD_ARGS=()
[ "${DEV_DOCTOR:-0}" = "1" ] && CMD_ARGS=(dev-doctor)

DOCKER_ARGV=(
    run --rm -it
    --name "$CONTAINER_NAME"
    --label dev.attach=1
    --init
    -w "$WS_MOUNT"
    "${MOUNTS[@]}"
    "${USB_ARGS[@]}"
    "${GROUP_ARGS[@]}"
    "${DOCKER_ARGS[@]}"
    "${USER_ARGS[@]}"
    "${ENV_ARGS[@]}"
    "${SSH_ARGS[@]}"
    "${CLIP_ARGS[@]}"
    "${PORT_ARGS[@]}"
    "${NET_ARGS[@]}"
    "$IMAGE_NAME" "${CMD_ARGS[@]}"
)

if [ "$PRINT" = "1" ]; then
    printf '%s\n' "${DOCKER_ARGV[@]}"
    exit 0
fi

# One container per project. Already running: open another shell in it. Closing its terminal
# sends it a signal, and it can take 10 s or more to go: wait for that, then start a new one.
state() { docker inspect -f '{{.State.Status}}' "$CONTAINER_NAME" 2>/dev/null || true; }
closing() { [ -n "$(docker events --since 60s --until 0s --filter "container=$CONTAINER_NAME" --filter event=kill --format '{{.Action}}' 2>/dev/null)" ]; }
for i in $(seq 1 60); do
    s="$(state)"
    [ -n "$s" ] || break
    if [ "$s" = running ] && ! closing; then break; fi
    [ "$i" != 1 ] || echo "info: the previous container '$CONTAINER_NAME' is still closing; waiting for it" >&2
    sleep 0.5
done
if [ "$(state)" = running ]; then
    echo "info: '$CONTAINER_NAME' is already running; opening another shell in it (it keeps its image and settings until you exit its first terminal)" >&2
    [ "${#CMD_ARGS[@]}" -gt 0 ] || CMD_ARGS=(bash -l)
    exec docker exec -it -u dev -w "$WS_MOUNT" "$CONTAINER_NAME" "${CMD_ARGS[@]}"
fi

# Mirror the flat nodes that already exist into the container once it is up.
# `exec docker run` below replaces this shell, so this runs as a background watcher
# that polls for the container and then hands off to dev-attach.sh.
(
    nodes=()
    for node in "$DEV_ROOT"/ttyACM* "$DEV_ROOT"/ttyUSB* "$DEV_ROOT"/hidraw*; do
        [ -c "$node" ] && nodes+=("$node")
    done
    [ "${#nodes[@]}" -gt 0 ] || exit 0
    for _ in $(seq 1 100); do
        if [ "$(docker inspect -f '{{.State.Running}}' "$CONTAINER_NAME" 2>/dev/null)" = "true" ]; then
            DEV_CONTAINER="$CONTAINER_NAME" "$(dirname "${BASH_SOURCE[0]}")/dev-attach.sh" attach "${nodes[@]}" >&2
            exit 0
        fi
        sleep 0.2
    done
    echo "WARN: container '$CONTAINER_NAME' did not come up in 20s; flat nodes not attached." >&2
) &

exec docker "${DOCKER_ARGV[@]}"
