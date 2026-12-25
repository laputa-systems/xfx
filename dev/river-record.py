#!/usr/bin/env python3
"""Export one River Pilot thread as a deterministic review record."""

import json
import sqlite3
import sys
from pathlib import Path

if len(sys.argv) != 4:
    raise SystemExit("usage: river-record.py DATABASE THREAD_ID OUTPUT")

database, thread_id, output = Path(sys.argv[1]), sys.argv[2], Path(sys.argv[3])
connection = sqlite3.connect(f"file:{database}?mode=ro", uri=True)
connection.execute("PRAGMA query_only = ON")

thread_row = connection.execute("SELECT body FROM threads WHERE id = ?", (thread_id,)).fetchone()
if thread_row is None:
    raise SystemExit(f"thread not found: {thread_id}")
thread = json.loads(thread_row[0])
workspace_row = connection.execute(
    "SELECT body FROM workspaces WHERE thread_id = ? ORDER BY id DESC LIMIT 1", (thread_id,)
).fetchone()
if workspace_row is None:
    raise SystemExit(f"workspace observation missing: {thread_id}")
workspace = json.loads(workspace_row[0])

items = []
final = ""
for (body,) in connection.execute("SELECT body FROM items WHERE thread_id = ? ORDER BY seq", (thread_id,)):
    item = json.loads(body)
    items.append(item)
    if item.get("kind") == "assistant":
        final = item.get("text", "")

tool_calls = []
for item in items:
    if item.get("kind") != "tool":
        continue
    tool = item.get("tool") or {}
    name = tool.get("name") if isinstance(tool, dict) else None
    tool_calls.append({"id": item.get("id", ""), "name": name or "", "state": item.get("state", "unknown")})

cancelled = sum(1 for call in tool_calls if call["state"] == "cancelled")
failed = sum(1 for call in tool_calls if call["state"] != "complete" and call["state"] != "cancelled")
record = {
    "version": 1,
    "thread_id": thread_id,
    "model": thread.get("model", ""),
    "status": thread.get("status", "unknown"),
    "active_turn": bool(thread.get("activeTurn", False)),
    "workspace": {
        "cwd": workspace.get("cwd", ""),
        "repository": workspace.get("repository", ""),
        "branch": workspace.get("branch") or "detached",
        "head": workspace.get("head", ""),
        "dirty": bool(workspace.get("dirty", True)),
        "observedAt": workspace.get("observedAt", ""),
    },
    "tool_calls": tool_calls,
    "usage": {
        "calls": len(tool_calls),
        "completed_calls": sum(1 for call in tool_calls if call["state"] == "complete"),
        "failed_calls": failed,
        "cancelled_calls": cancelled,
    },
    "final": final,
}
output.parent.mkdir(parents=True, exist_ok=True)
output.write_text(json.dumps(record, indent=2, sort_keys=True) + "\n")
print(output)
