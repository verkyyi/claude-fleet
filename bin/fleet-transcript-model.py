#!/usr/bin/env python3
"""fleet-transcript-model.py — the model a Claude conversation was last on.

A person's `/model fable` inside a session lives only in that session's
transcript; the launcher's `--model $FLEET_MODEL` on a resume (a park's wake,
the recovery page's ↵, a restore) would otherwise put it back on the fleet's
default. The Claude launcher asks this for the model to resume on.

    fleet-transcript-model.py <transcript.jsonl>   → prints a model id, rc 0
                                                    nothing found → rc 1

Read from the END, the first of these on the main thread wins:
  * a `/model` answer — `Set model to \\`Fable 5.2\\`` / `Kept model as \\`…\\``
    (a display name, turned back into its id; one outside the grammar —
    "Default (…)" — means "no fixed model": rc 1, the caller's default stands);
  * an assistant message's `message.model` (never `<synthetic>`).
Sidechain rows (a subagent's) never count. Only the last FLEET_TRANSCRIPT_MODEL_BYTES
(8 MiB) are read, so a long transcript costs the same as a short one.
"""
import json
import os
import re
import sys

DISPLAY = re.compile(r"^([A-Za-z]+) (\d+)\.(\d+)( \(1M context\))?$")
ANSWER = re.compile(r"<local-command-stdout>(?:Set model to|Kept model as) (?:`([^`]*)`|([^<`\n]*))")
UNKNOWN = object()


def display_to_id(name):
    m = DISPLAY.match(name.strip())
    if not m:
        return None
    return "claude-%s-%s-%s%s" % (m.group(1).lower(), m.group(2), m.group(3), "[1m]" if m.group(4) else "")


def text_of(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "".join(c.get("text", "") for c in content if isinstance(c, dict) and c.get("type") == "text")
    return ""


def row_model(line):
    """A model id, UNKNOWN (a /model answer outside the grammar), or None (no word here)."""
    if '"model"' not in line and "local-command-stdout" not in line:
        return None
    try:
        row = json.loads(line)
    except ValueError:
        return None
    if not isinstance(row, dict) or row.get("isSidechain"):
        return None
    msg = row.get("message")
    if not isinstance(msg, dict):
        return None
    if row.get("type") == "assistant":
        model = msg.get("model")
        if isinstance(model, str) and model and not model.startswith("<"):
            return model
        return None
    if row.get("type") in ("user", "system") and msg.get("role", "user") == "user":
        m = ANSWER.search(text_of(msg.get("content")))
        if m:
            name = m.group(1) if m.group(1) is not None else m.group(2)
            return display_to_id(name.split(" and saved")[0]) or UNKNOWN
    return None


def last_model(path, budget):
    with open(path, "rb") as f:
        f.seek(0, os.SEEK_END)
        end = f.tell()
        start = max(0, end - budget)
        f.seek(start)
        data = f.read(end - start)
    lines = data.split(b"\n")
    if start > 0:
        lines = lines[1:]   # the first is cut mid-row
    for raw in reversed(lines):
        hit = row_model(raw.decode("utf-8", "replace"))
        if hit is UNKNOWN:
            return None
        if hit:
            return hit
    return None


def main(argv):
    if len(argv) != 2:
        print("usage: fleet-transcript-model.py <transcript.jsonl>", file=sys.stderr)
        return 2
    try:
        budget = int(os.environ.get("FLEET_TRANSCRIPT_MODEL_BYTES", "") or 8 << 20)
    except ValueError:
        budget = 8 << 20
    try:
        model = last_model(argv[1], max(budget, 4096))
    except OSError:
        return 1
    if not model:
        return 1
    print(model)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
