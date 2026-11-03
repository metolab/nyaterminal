#!/usr/bin/env python3
"""Turns spike-control recordings into Tests/Fixtures/herdr. Usage: sanitize-fixtures.py REC_DIR OUT_DIR.

Replacements keep byte length, so absolute cursor positions in terminal frames stay correct.
"""
import base64
import json
import re
import sys

rec, out = sys.argv[1], sys.argv[2]
SUBS = [
    (r"cursor-fx-\d+", "cursor-fx"),
    (r"cursor-\d+", "cursor"),
    (r"/tmp/nyatest", "/tmp/fixture"),
    (r"root@lyn", "user@box"),
    (r"/root\b", "/home"),
    (r"\blyn\b", "box"),
    (r"\bnyatest\b", "fixture"),
]


def clean(text):
    for pattern, repl in SUBS:
        text = re.sub(pattern, repl, text)
    return text


def clean_frame_line(line):
    obj = json.loads(line)
    if obj.get("type") == "terminal.frame":
        raw = base64.b64decode(obj["bytes"]).decode("utf-8", "surrogateescape")
        obj["bytes"] = base64.b64encode(clean(raw).encode("utf-8", "surrogateescape")).decode()
        return json.dumps(obj, separators=(",", ":"))
    return clean(line)


samples = json.load(open(f"{rec}/api-samples.json"))
names = {
    "ping": "ping.json",
    "session.snapshot.agent_working": "session.snapshot.json",
    "layout.export": "layout.export.json",
    "workspace.create": "workspace.create.json",
    "tab.create": "tab.create.json",
    "pane.split": "pane.split.json",
    "pane.get": "pane.get.json",
    "pane.read": "pane.read.json",
    "agent.list": "agent.list.json",
    "events.subscribe.ack": "events.subscribe.ack.json",
    "error.not_found": "error.pane_not_found.json",
    "error.unknown_method": "error.invalid_request.json",
}
for key, name in names.items():
    with open(f"{out}/{name}", "w") as f:
        f.write(json.dumps(json.loads(clean(samples[key])), indent=2, sort_keys=True) + "\n")

with open(f"{out}/events.ndjson", "w") as f:
    for line in open(f"{rec}/events.ndjson"):
        if line.strip():
            f.write(clean(line))

for src, name in [("first", "terminal-control-shell"), ("vim", "terminal-control-vim")]:
    with open(f"{out}/{name}.ndjson", "w") as f:
        for line in open(f"{rec}/{src}.ndjson"):
            if line.strip():
                f.write(clean_frame_line(line.strip()) + "\n")

# Every terminal.closed reason observed on herdr 0.9.0, ids normalised.
reasons = [
    "detached",
    "server is shutting down",
    "terminal attach taken over",
    "terminal attach failed: terminal term_1 already has an attached client; retry with --takeover",
    "terminal session control failed: terminal target w99:p99 not found",
    "terminal attach ended: terminal term_1 not found",
    "terminal term_1 exited",
]
with open(f"{out}/terminal-closed.ndjson", "w") as f:
    for reason in reasons:
        f.write(json.dumps({"reason": reason, "type": "terminal.closed"}) + "\n")
