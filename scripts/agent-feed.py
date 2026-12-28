#!/usr/bin/env python3
"""agent-feed: follow agents or checks live, for the side panes of `dev-agents`.

  agent-feed agents <dir>   what the subagents of Claude sessions started in <dir> do
  agent-feed stream         `claude -p --output-format stream-json` on stdin, readable
  agent-feed checks <dir>   output of `land` for the repo <dir>, or for the repos inside it

Only reads files Claude Code and `land` already write, so it costs no tokens.
`--once` prints what is there and exits (used by the tests).
"""
import glob, json, os, re, sys, time

HOME = os.path.expanduser("~")
RECENT = 600  # at start, show agents active in the last 10 minutes


def color(code, text):
    return f"\033[{code}m{text}\033[0m"


def clean(text):  # agent output must not drive the terminal
    return re.sub(r"[\x00-\x08\x0b-\x1f\x7f-\x9f]", "", str(text))


def describe(line):
    """Readable lines for one transcript record."""
    try:
        rec = json.loads(line)
        content = (rec.get("message") or {}).get("content")
    except (ValueError, AttributeError):
        return
    if rec.get("type") != "assistant" or not isinstance(content, list):
        return
    for item in content:
        text = item.get("text") if item.get("type") == "text" else None
        if item.get("name") == "SubagentHandback":  # auto mode: the final report is a tool call
            text = (item.get("input") or {}).get("message")
        if isinstance(text, str) and text.strip():
            for row in text.strip().splitlines():
                code = "1;32" if row.startswith("VERDICT: PASS") else "1;31" if row.startswith("VERDICT: FAIL") else "0"
                yield color(code, clean(row))
        elif item.get("type") == "tool_use":
            args = item.get("input") or {}
            what = next((args[k] for k in ("command", "file_path", "pattern", "description", "skill") if args.get(k)), "")
            yield color("36", f"> {clean(item.get('name'))}: {clean(what).splitlines()[0][:200] if what else ''}")


def agent_name(path):
    try:
        with open(path[: -len(".jsonl")] + ".meta.json") as f:
            return clean(json.load(f).get("agentType") or "agent")
    except (OSError, ValueError, AttributeError):
        return "agent"


def main():
    args = [a for a in sys.argv[1:] if a != "--once"]
    once = "--once" in sys.argv
    if args == ["stream"]:
        for line in sys.stdin:
            for row in describe(line):
                print(row, flush=True)
        return
    if len(args) != 2 or args[0] not in ("agents", "checks"):
        sys.exit(__doc__)
    mode, where = args[0], os.path.realpath(args[1])
    if mode == "agents":
        key = re.sub(r"[^A-Za-z0-9]", "-", where)
        pattern = f"{HOME}/.claude/projects/{glob.escape(key)}/*/subagents/**/agent-*.jsonl"
        print(color("1", "Agents") + "  (the checker starts here; until then, other subagents are shown)")
    else:
        state = os.environ.get("LAND_STATE") or os.path.join(os.environ.get("XDG_CACHE_HOME") or f"{HOME}/.cache", "land")
        single = os.path.exists(os.path.join(where, ".git"))
        pattern = f"{glob.escape(state)}/live/{glob.escape(os.path.basename(where)) if single else '*'}.log"
        print(color("1", "Checks") + "  (builds, tests and flashing by `land`)")
    sys.stdout.flush()

    pos, last, start = {}, None, time.time()
    while True:
        for path in sorted(glob.glob(pattern, recursive=True)):
            if mode == "checks" and not single and not os.path.isdir(os.path.join(where, os.path.basename(path)[:-4])):
                continue
            try:
                st = os.stat(path)
                if path not in pos:
                    old = st.st_mtime < start - RECENT
                    pos[path] = st.st_size if old or (mode == "checks" and not once) else 0
                if st.st_size < pos[path]:
                    pos[path] = 0
                if st.st_size == pos[path]:
                    continue
                with open(path, "rb") as f:
                    f.seek(pos[path])
                    data = f.read()
            except OSError:
                continue
            data = data[: data.rfind(b"\n") + 1]  # only complete lines
            pos[path] += len(data)
            rows = data.decode("utf-8", "replace").splitlines()
            out = [t for r in rows for t in describe(r)] if mode == "agents" else [clean(r) for r in rows]
            if out and last != path:
                last = path
                name = f"{agent_name(path)} {os.path.basename(path)[6:14]}" if mode == "agents" else os.path.basename(path)[:-4]
                print(color("1;33", f"\n== {name} =="))
            for row in out:
                print(row)
        sys.stdout.flush()
        if once:
            return
        time.sleep(1)


if __name__ == "__main__":
    try:
        main()
    except (KeyboardInterrupt, BrokenPipeError):
        pass
