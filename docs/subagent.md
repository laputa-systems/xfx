# Native child turns: the `subagent` tool

`subagent` lets a turn start and continue child agent turns in retained child sessions. It is a built-in tool, enabled by adding `"subagent"` to the profile's `tools` list and allowing (or asking for) the `subagent` permission key.

## Settings

The child's model and effort are pinned in `settings.json` (same profile home), never chosen by the model:

```json
{
  "tools": ["read_file", "edit_file", "shell", "subagent"],
  "permission": {"*": "deny", "read": "allow", "edit": "allow", "shell": "ask", "subagent": "allow"},
  "subagent": {"model": "deepseek/deepseek-v4.1-flash-1214", "effort": "high", "max_steps": 6, "timeout_seconds": 600}
}
```

- `model` and `effort` default to the parent's model and effort; `effort` is one of `low`, `medium`, `high`, `xhigh`, `max`.
- `max_steps` (1–200, default 8) bounds the child's provider requests; `timeout_seconds` (1–3600, default 600) bounds one child call and is clamped to the parent's remaining deadline.
- Child settings pass the same route approval as the parent: on the `openrouter` and credential-file `gateway` routes the child model must be `deepseek/deepseek-v4.1-flash-1214` and the effort `low`, `high` or `max`.
- Unknown keys, wrong types and unapproved child model/effort make the profile invalid (`xfx ask`, `acp`, `tui` exit 2 with `invalid subagent …`).

## Tool calls

The model calls `subagent` with exactly one of:

- `{"action": "spawn", "prompt": "…"}` — start a new child session, run one child turn, return its reply.
- `{"action": "resume", "session": "<32 hex>", "prompt": "…"}` — continue a child session this parent started; the child keeps its conversation history.
- `{"action": "list"}` — list the children this parent session started.

Result JSON (the tool result `content`):

```json
{"session": "<child id>", "status": "completed", "text": "<child final text>", "steps": 2, "usage": {"input_tokens": 9, "output_tokens": 3}}
```

`status` is `completed`, `cancelled`, `refused`, `step_limit`, `token_limit`, or `failed` (with `error`). `text` is bounded to 24 KiB with a truncation marker. Argument and permission failures use the usual tool error JSON (`tool_argument_error`, `tool_permission_denied`).

## Child scope ceiling

- The child sees the parent's system prompt (composed instructions and skill list) and the parent's provider route, URL and credential path.
- The child's tools are the parent's minus `subagent` and `toolbox`: a child cannot start another child (one level of nesting) and cannot reach tools through the toolbox. MCP child servers are not started for a child.
- The child inherits the parent's permission mode and policy, with `subagent` and `toolbox` forced to `deny` and removed from its tool list. Under an `ask` or `auto` parent any remaining `ask` rule is denied inside the child (there is no interactive permission prompt in a child turn); under a `full-access` parent (the interactive TUI default) the child's leaf tools run allowed.
- A denied `subagent` call never starts a child or contacts the provider.
- PreToolUse/PostToolUse hooks and the provider deadline still apply to the child's requests. Cancelling the parent turn (ACP `session/cancel`, the control `signal` file) stops a running child through its own cancel file.

## Retained child sessions

A spawned child is a normal session under `<FX_HOME>/sessions/v2/<child id>/` (`log.jsonl` plus sealed `segments/NNNNNN.jsonl` when the journal rolls; provider and model are the pinned child ones), so `xfx observe --json` reports it and its usage like any other session. Alongside the log, `child.json` records `{"parent": "<parent session id>", "prompt": "…", "created_at": …}`; `resume` only accepts a child whose `parent` matches the calling session, and `list` reads those sidecars.

## Limits

- A child turn is synchronous inside the parent's tool call; there is no background or parallel child.
- The child's transcript is not merged into the parent's messages; only the returned JSON text crosses back.
- Child sessions do not appear in `lineage.parent_id` yet (`observe` reports `lineage` as null for all sessions).
