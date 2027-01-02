#!/usr/bin/env python3
"""XFX-1 interleaved performance harness: XFX against FX on scripted loopback fixtures.

Every workload runs the same deterministic corpus against both programs on one
host, alternating the order inside each pair (FX, XFX then XFX, FX). Each
headless process is reaped with os.wait4 for its own wall time, user+system CPU
time and peak RSS; the loopback provider records the exact model request count
and bytes. No inference latency, network or credentials are involved: the
provider is an in-process HTTP server serving fixed SSE replies in the wire
format each program speaks (FX's Gateway protocol, XFX's Chat Completions).

Workloads (--workloads, comma separated; `all` runs every one):
  H1-cold  single-turn headless ask in a fresh HOME (no prepared cache)
  H1-warm  single-turn headless ask in a warmed HOME
  H2       multi-step headless ask: read_file, edit_file, shell, final reply
  H3-50    resume a 50-committed-turn session for one more turn
  H3-200   resume a 200-committed-turn session for one more turn
  H4       resume a large-transcript session (120 KB assistant reply) for one more turn
  H5-paint-cold   TUI first paint in a fresh HOME (tmux control mode)
  H5-paint-warm   TUI first paint in a warmed HOME
  H5-cancel-tui   TUI cancellation latency (held stream, Ctrl+C -> cancelled frame)
  H5-cancel-headless  headless SIGINT cancellation latency on a held stream
  H6       release footprint (FX binary vs XFX incremental bytes and full runtime+modules)
  ST       stretch targets: developer verification time and product source size

usage: dev/bench/xfx1.py --fx ~/.local/bin/fx --xfx PATH [--xfx-archive PATH]
       [--scratch DIR] [--pairs N] [--workloads ...] [--json OUT] [--label NAME]
       [--reseed] [--fx-source DIR] [--xsht PATH] [--modules PATH]
"""

import argparse
import hashlib
import json
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import math
import os
import shlex
import shutil
import signal
import statistics
import subprocess
import sys
import tarfile
import threading
import time

MODEL = "openai/gpt-5"
# Fixture usage reported by every scripted reply: (prompt_tokens, completion_tokens).
USAGE = (3, 5)
TUI_MARKERS = ("\U0001d487x v0.0.21 \u00b7 Run /help for commands", "full access \u00b7 gpt-5", "auto80%")
CANCEL_MARKER = "Cancelled \u00b7 What can fx do differently?"


# ---------------------------------------------------------------------------
# Scripted loopback provider (one server serves both wire protocols)

def _sse(rows):
    return "".join("data: %s\n\n" % json.dumps(r) for r in rows) + "data: [DONE]\n\n"


def _fx_tool_input(name, value):
    if name == "shell":
        return {"request": {"yield_time_ms": 30000, **value}}
    return value


def _chat_reply(parts, usage):
    rid = "chat-tool" if any("tool" in p for p in parts) else "chat-local"
    rows = []
    first = True
    tool_index = 0
    for part in parts:
        if "text" in part:
            delta = {"content": part["text"]}
            if first:
                delta["role"] = "assistant"
                first = False
            rows.append({"id": rid, "model": MODEL, "choices": [{"index": 0, "delta": delta, "finish_reason": None}]})
        elif "tool" in part:
            tool = part["tool"]
            rows.append({
                "id": rid, "model": MODEL,
                "choices": [{"index": 0, "delta": {"tool_calls": [{"index": tool_index, "id": tool["id"], "type": "function",
                                                                   "function": {"name": tool["name"], "arguments": json.dumps(tool["input"])}}]},
                             "finish_reason": None}],
            })
            tool_index += 1
    has_tool = tool_index > 0
    rows.append({"id": rid, "model": MODEL, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls" if has_tool else "stop"}]})
    rows.append({"id": rid, "model": MODEL, "choices": [], "usage": {"prompt_tokens": usage[0], "completion_tokens": usage[1], "total_tokens": usage[0] + usage[1]}})
    return _sse(rows)


def _fx_reply(parts, usage):
    rows = []
    for part in parts:
        if "text" in part:
            rows.append({"type": "text-delta", "id": "answer_1", "delta": part["text"]})
        elif "tool" in part:
            tool = part["tool"]
            rows.append({"type": "tool-call", "toolCallId": tool["id"], "toolName": tool["name"], "input": _fx_tool_input(tool["name"], tool["input"])})
    has_tool = any("tool" in p for p in parts)
    unified = "tool-calls" if has_tool else "stop"
    rows.append({"type": "finish", "finishReason": {"unified": unified, "raw": unified}, "usage": {"inputTokens": {"total": usage[0]}, "outputTokens": {"total": usage[1]}}})
    return _sse(rows)


class Fixture(object):
    def __init__(self):
        self.lock = threading.Lock()
        self.replies = []
        self.default = None
        self.index = 0
        self.bodies = []
        self.paths = []
        self.hold_started = threading.Event()
        self.release_hold = threading.Event()
        self.aux_requests = 0
        self.compaction_requests = 0
        fixture = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *args):
                pass

            def _json(self, code, value):
                payload = json.dumps(value).encode()
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(payload)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(payload)
                self.close_connection = True

            def do_GET(self):
                if self.path.endswith("/models"):
                    self._json(200, {"data": [{"id": MODEL, "type": "language", "tags": ["tool-use"]}]})
                else:
                    self._json(404, {"error": "not found"})

            def do_POST(self):
                length = int(self.headers.get("Content-Length") or 0)
                body = self.rfile.read(length) if length else b""
                chat = "chat/completions" in self.path
                # Auxiliary requests (TUI title generation, auto-mode safety
                # review) are answered deterministically without consuming a
                # scripted turn reply, like the parity fake gateway.
                if b"Generate a short title" in body:
                    with fixture.lock:
                        fixture.aux_requests += 1
                    if chat:
                        payload = _sse([
                            {"id": "chat-title", "model": MODEL, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
                            {"id": "chat-title", "model": MODEL, "choices": [], "usage": {"prompt_tokens": 2, "completion_tokens": 0, "total_tokens": 2}},
                        ]).encode()
                    else:
                        payload = _sse([
                            {"type": "finish", "finishReason": {"unified": "stop", "raw": "stop"}, "usage": {"inputTokens": {"total": 2}, "outputTokens": {"total": 0}}},
                        ]).encode()
                    self.send_response(200)
                    self.send_header("Content-Type", "text/event-stream")
                    self.send_header("Content-Length", str(len(payload)))
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.wfile.write(payload)
                    self.close_connection = True
                    return
                if b"Summarize the conversation so far" in body:
                    with fixture.lock:
                        fixture.compaction_requests += 1
                    parts = [{"text": "SEED SUMMARY compacted context"}]
                    payload = (_chat_reply(parts, USAGE) if chat else _fx_reply(parts, USAGE)).encode()
                    self.send_response(200)
                    self.send_header("Content-Type", "text/event-stream")
                    self.send_header("Content-Length", str(len(payload)))
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.wfile.write(payload)
                    self.close_connection = True
                    return
                if b"permission_decision" in body:
                    with fixture.lock:
                        fixture.aux_requests += 1
                    if chat:
                        payload = _sse([
                            {"id": "chat-classifier", "model": MODEL, "choices": [{"index": 0, "delta": {"role": "assistant", "tool_calls": [{"index": 0, "id": "permission_decision_1", "type": "function", "function": {"name": "permission_decision", "arguments": json.dumps({"risk": "low", "decision": "clear", "rationale": "test fixture"})}}]}, "finish_reason": None}]},
                            {"id": "chat-classifier", "model": MODEL, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
                        ]).encode()
                    else:
                        payload = _sse([
                            {"type": "tool-call", "toolCallId": "permission_decision_1", "toolName": "permission_decision", "input": {"risk": "low", "decision": "clear", "rationale": "test fixture"}},
                            {"type": "finish", "finishReason": {"unified": "tool-calls", "raw": "tool-calls"}},
                        ]).encode()
                    self.send_response(200)
                    self.send_header("Content-Type", "text/event-stream")
                    self.send_header("Content-Length", str(len(payload)))
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.wfile.write(payload)
                    self.close_connection = True
                    return
                with fixture.lock:
                    idx = fixture.index
                    fixture.index += 1
                    fixture.bodies.append(body)
                    fixture.paths.append(self.path)
                    reply = fixture.replies[idx] if idx < len(fixture.replies) else fixture.default
                if reply is None:
                    self._json(500, {"error": {"message": "unexpected request %d" % idx}})
                    return
                if reply.get("hold"):
                    self.send_response(200)
                    self.send_header("Content-Type", "text/event-stream")
                    self.send_header("Transfer-Encoding", "chunked")
                    self.send_header("Connection", "close")
                    self.end_headers()
                    self.close_connection = True
                    text = reply.get("text", "PARTIAL_CANCEL")

                    def chunk(data):
                        raw = data.encode()
                        self.wfile.write(b"%x\r\n" % len(raw) + raw + b"\r\n")
                        self.wfile.flush()

                    try:
                        if chat:
                            chunk("data: %s\n\n" % json.dumps({"id": "chat-local", "model": MODEL, "choices": [{"index": 0, "delta": {"role": "assistant", "content": text}, "finish_reason": None}]}))
                        else:
                            chunk("data: %s\n\n" % json.dumps({"type": "text-delta", "id": "answer_1", "delta": text}))
                        fixture.hold_started.set()
                        deadline = time.monotonic() + 60.0
                        while not fixture.release_hold.is_set() and time.monotonic() < deadline:
                            time.sleep(0.05)
                            chunk(": held\n\n")
                    except Exception:
                        pass
                    return
                parts = reply.get("parts", [{"text": reply.get("text", "ok")}])
                usage = reply.get("usage", USAGE)
                payload = (_chat_reply(parts, usage) if chat else _fx_reply(parts, usage)).encode()
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Content-Length", str(len(payload)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(payload)
                self.close_connection = True

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.server.daemon_threads = True
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def arm(self, replies, default=None):
        self.hold_started.clear()
        self.release_hold.clear()
        with self.lock:
            self.replies = list(replies)
            self.default = default
            self.index = 0
            self.bodies = []
            self.paths = []

    def stats(self):
        with self.lock:
            return {
                "requests": self.index,
                "aux_requests": self.aux_requests,
                "compaction_requests": self.compaction_requests,
                "request_bytes": [len(b) for b in self.bodies],
                "paths": list(self.paths),
            }

    def close(self):
        self.server.shutdown()
        self.server.server_close()


# ---------------------------------------------------------------------------
# Process measurement

def _percentile(values, fraction):
    ordered = sorted(values)
    if not ordered:
        return 0.0
    idx = int(math.ceil(fraction * len(ordered))) - 1
    idx = max(0, min(len(ordered) - 1, idx))
    return ordered[idx]


def summarize(runs):
    out = {"n": len(runs)}
    for key in ("wall_ms", "cpu_ms", "rss_kib"):
        vals = [r[key] for r in runs]
        out[key] = {
            "median": round(statistics.median(vals), 1),
            "p95": round(_percentile(vals, 0.95), 1),
            "max": round(max(vals), 1),
            "min": round(min(vals), 1),
        }
    out["exit_codes"] = sorted(set(r["exit"] for r in runs))
    out["requests"] = sorted(set(r.get("requests", 0) for r in runs))
    out["request_bytes_median"] = int(statistics.median(r.get("request_bytes_total", 0) for r in runs)) if runs else 0
    return out


def sha256_file(path):
    digest = hashlib.sha256()
    with open(path, "rb") as handle:
        for chunk in iter(lambda: handle.read(1 << 20), b""):
            digest.update(chunk)
    return digest.hexdigest()


# ---------------------------------------------------------------------------
# Environment and settings

def write_settings(home, subject, port, no_compaction=False):
    fxhome = os.path.join(home, ".fx")
    os.makedirs(fxhome, mode=0o700, exist_ok=True)
    os.chmod(fxhome, 0o700)
    if subject == "fx":
        settings = {"provider": "gateway"}
    else:
        settings = {
            "provider": "omlx",
            "auto_upgrade": False,
            "providers": {
                "omlx": {
                    "protocol": "openai-chat-completions",
                    "base_url": "http://127.0.0.1:%d/v1" % port,
                    "auth": {"type": "none"},
                    "model_metadata": {MODEL: {"context_window": 256000, "max_output_tokens": 8192}},
                }
            },
            "models": {"omlx": MODEL},
            "tools": ["read_file", "write_file", "edit_file", "shell", "toolbox", "subagent"],
            "permission": {"read": "allow", "edit": "allow", "shell": "allow", "write": "allow", "toolbox": "allow", "*": "allow"},
        }
        if no_compaction:
            # The seeded long-session fixtures measure replay; XFX's journal-size
            # automatic compaction is a product behaviour reported separately, and
            # is disabled here so both programs replay the same committed history.
            settings["compaction"] = {"auto": False}
    with open(os.path.join(fxhome, "settings.json"), "w") as handle:
        json.dump(settings, handle)
        handle.write("\n")
    return fxhome


def child_env(subject, home, fxhome, tmp, port, tui=False):
    env = {
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "LANG": "en_US.UTF-8",
        "HOME": home,
        "TMPDIR": tmp,
        "FX_HOME": fxhome,
        "FX_AUTO_UPGRADE": "0",
        "FX_SOUND": "0",
        "FX_DISABLE_KEYCHAIN": "1",
    }
    if subject == "fx":
        base = "http://127.0.0.1:%d" % port
        env.update({
            "AI_GATEWAY_API_KEY": "fake-key",
            "FX_MODEL": MODEL,
            "FX_GATEWAY_BASE_URL": base,
            "FX_GATEWAY_CHAT_URL": base + "/v4/ai/language-model",
            "FX_TEST_GATEWAY_CHAT_URL": base + "/v4/ai/language-model",
        })
    if tui:
        env.update({"TERM": "xterm-256color", "COLORTERM": "truecolor", "COLORFGBG": "15;0"})
    return env


def make_home(scratch, name, subject, port, workspace_note=None, no_compaction=False):
    home = os.path.join(scratch, "homes", name)
    if os.path.exists(home):
        shutil.rmtree(home)
    os.makedirs(os.path.join(home, "work"), exist_ok=True)
    os.makedirs(os.path.join(home, "tmp"), exist_ok=True)
    fxhome = write_settings(home, subject, port, no_compaction=no_compaction)
    cwd = os.path.join(home, "work")
    if workspace_note is not None:
        with open(os.path.join(cwd, "note.txt"), "w") as handle:
            handle.write(workspace_note)
    return home, fxhome, os.path.join(home, "tmp"), cwd


def ask_argv(subject, bins, prompt, save=False, resume=None):
    base = [bins[subject], "ask", "--json"]
    if subject == "fx":
        # FX's ask mode enables a safety-review classifier on tool calls unless
        # permission checks are disabled. XFX's fixture settings allow every
        # tool key explicitly; --full-access pairs FX with the same behaviour
        # and keeps the model request counts comparable.
        base.append("--full-access")
    if not save:
        base.append("--no-save")
    if resume is not None:
        base += ["--resume", resume]
    return base + ["--", prompt]


def parse_ask(result, stdout_text):
    try:
        receipt = json.loads(stdout_text)
    except Exception:
        return None, "unparseable JSON output: %r" % stdout_text[:200]
    usage = receipt.get("usage") or {}
    result["session_id"] = receipt.get("session_id", "")
    result["final_output"] = receipt.get("final_output", "")
    result["usage"] = [usage.get("input_tokens"), usage.get("output_tokens")]
    result["receipt_exit"] = receipt.get("exit_code")
    return receipt, None


# ---------------------------------------------------------------------------
# Headless workloads

def prepare_load():
    try:
        return round(os.getloadavg()[0], 2)
    except OSError:
        return None


class Bench(object):
    def __init__(self, args):
        self.args = args
        self.scratch = os.path.abspath(args.scratch)
        os.makedirs(self.scratch, exist_ok=True)
        self.fixture = Fixture()
        self.bins = {"fx": os.path.abspath(args.fx), "xfx": os.path.abspath(args.xfx)}
        self.report = {
            "schema": "xfx1-bench/1",
            "label": args.label,
            "host": {
                "platform": sys.platform,
                "machine": os.uname().machine,
                "ncpu": os.cpu_count(),
                "node": os.uname().nodename,
            },
            "pairs": args.pairs,
            "fx": {"path": self.bins["fx"], "sha256": sha256_file(self.bins["fx"]), "bytes": os.path.getsize(self.bins["fx"])},
            "xfx": {"path": self.bins["xfx"], "sha256": sha256_file(self.bins["xfx"]), "bytes": os.path.getsize(self.bins["xfx"])},
            "workloads": {},
            "started": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        }
        self.xfx_key = self._xfx_tree_key()

    def _xfx_tree_key(self):
        """A short identity of the XFX program under test (its src tree digest when packaged)."""
        root = os.path.dirname(os.path.realpath(self.bins["xfx"]))
        src = os.path.join(root, "src")
        digest = hashlib.sha256()
        if os.path.isdir(src):
            for dirpath, dirnames, filenames in os.walk(src):
                dirnames.sort()
                for filename in sorted(filenames):
                    path = os.path.join(dirpath, filename)
                    digest.update(os.path.relpath(path, src).encode())
                    digest.update(sha256_file(path).encode())
        else:
            digest.update(sha256_file(self.bins["xfx"]).encode())
        return digest.hexdigest()[:12]

    def close(self):
        self.fixture.close()

    def run_ask_capture(self, subject, home, fxhome, tmp, cwd, prompt, replies, save=False, resume=None, timeout=120, default=None, signal_after=None):
        self.fixture.arm(replies, default=default)
        env = child_env(subject, home, fxhome, tmp, self.fixture.port)
        argv = ask_argv(subject, self.bins, prompt, save=save, resume=resume)
        out_path = os.path.join(tmp, "stdout")
        err_path = os.path.join(tmp, "stderr")
        sent = {}
        with open(out_path, "wb") as out_f, open(err_path, "wb") as err_f:
            t_start = time.monotonic()
            proc = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=out_f, stderr=err_f)
            killed = [False]

            def watchdog():
                killed[0] = True
                try:
                    os.kill(proc.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass

            timer = threading.Timer(timeout, watchdog)
            timer.start()
            hook_thread = None
            if signal_after is not None:
                def hook():
                    try:
                        signal_after(proc.pid, sent)
                    except Exception as exc:
                        sent["error"] = repr(exc)
                hook_thread = threading.Thread(target=hook, daemon=True)
                hook_thread.start()
            _, status, usage = os.wait4(proc.pid, 0)
            t_end = time.monotonic()
            timer.cancel()
            if hook_thread is not None:
                hook_thread.join(5)
        proc.returncode = os.waitstatus_to_exitcode(status)
        with open(out_path, "rb") as handle:
            stdout_text = handle.read().decode("utf-8", "replace")
        with open(err_path, "rb") as handle:
            stderr_text = handle.read().decode("utf-8", "replace")
        stats = self.fixture.stats()
        result = {
            "exit": proc.returncode,
            "killed": killed[0],
            "wall_ms": (t_end - t_start) * 1000.0,
            "cpu_ms": (usage.ru_utime + usage.ru_stime) * 1000.0,
            "rss_kib": (usage.ru_maxrss / 1024.0) if sys.platform == "darwin" else float(usage.ru_maxrss),
            "cancel_ms": (t_end - sent["t_sig"]) * 1000.0 if sent.get("t_sig") is not None else None,
            "signal_error": sent.get("error"),
            "requests": stats["requests"] + stats["compaction_requests"],
            "turn_requests": stats["requests"],
            "compaction_requests": stats["compaction_requests"],
            "aux_requests": stats["aux_requests"],
            "request_bytes": stats["request_bytes"],
            "request_bytes_total": sum(stats["request_bytes"]),
            "paths": stats["paths"],
            "stdout": stdout_text,
            "stderr": stderr_text,
        }
        return result

    def _summaries(self, runs_fx, runs_xfx, keys=("wall_ms", "cpu_ms", "rss_kib")):
        summary = {"fx": summarize(runs_fx), "xfx": summarize(runs_xfx), "ratio": {}}
        for key in keys:
            ratios = [x[key] / f[key] if f[key] > 0 else None for f, x in zip(runs_fx, runs_xfx)]
            summary["ratio"][key] = {
                "median": round(statistics.median(ratios), 3),
                "min": round(min(ratios), 3),
                "max": round(max(ratios), 3),
                "pairs": [round(r, 3) for r in ratios],
            }
            summary["ratio"][key]["p95"] = round(summary["xfx"][key]["p95"] / summary["fx"][key]["p95"], 3) if summary["fx"][key]["p95"] else None
        return summary

    def _pair_rows(self, pair_results, keys=("wall_ms", "cpu_ms", "rss_kib", "requests")):
        rows = []
        for idx, pair in enumerate(pair_results):
            row = {"pair": idx + 1, "order": "fx,xfx" if idx % 2 == 0 else "xfx,fx", "load": [round(x, 2) for x in pair["load"]]}
            for subject in ("fx", "xfx"):
                run = pair[subject]
                row[subject] = {k: (round(run[k], 1) if isinstance(run.get(k), float) else run.get(k)) for k in keys}
                row[subject]["exit"] = run.get("exit")
                row[subject]["usage"] = run.get("usage")
            rows.append(row)
        return rows

    def _run_pairs(self, run_one, keys=("wall_ms", "cpu_ms", "rss_kib", "requests")):
        pairs = self.args.pairs
        results = []
        for idx in range(pairs):
            order = ("fx", "xfx") if idx % 2 == 0 else ("xfx", "fx")
            entry = {"load": [prepare_load()]}
            for subject in order:
                entry[subject] = run_one(subject, idx)
            entry["load"].append(prepare_load())
            results.append(entry)
        return results

    # -- workloads ----------------------------------------------------------

    def workload_h1(self, cold):
        name = "H1-cold" if cold else "H1-warm"
        reply = {"text": "hello"}
        if not cold:
            warm = {}
            for subject in ("fx", "xfx"):
                home, fxhome, tmp, cwd = make_home(self.scratch, "H1-warm-" + subject, subject, self.fixture.port)
                warm[subject] = (home, fxhome, tmp, cwd)
                # First run stores the prepared entry image, the next promotes its
                # proof to trusted; steady-state warm runs hit the trusted proof.
                for _ in range(2 if subject == "xfx" else 1):
                    self.run_ask_capture(subject, home, fxhome, tmp, cwd, "say hello", [reply])

        def one(subject, idx):
            if cold:
                home, fxhome, tmp, cwd = make_home(self.scratch, "H1-cold-%s-%d" % (subject, idx), subject, self.fixture.port)
            else:
                home, fxhome, tmp, cwd = warm[subject]
            result = self.run_ask_capture(subject, home, fxhome, tmp, cwd, "say hello", [reply])
            receipt, error = parse_ask(result, result["stdout"])
            if error is None:
                result["final_output"] = receipt.get("final_output", "")
            else:
                result["parse_error"] = error
            if cold:
                shutil.rmtree(home, ignore_errors=True)
            return result

        pairs = self._run_pairs(one)
        self._finish_headless(name, pairs, expected_requests=1, expected_output="hello", expected_usage=USAGE)

    def workload_h2(self):
        note = "hello world\n"
        replies = [
            {"parts": [{"tool": {"id": "call-read", "name": "read_file", "input": {"path": "note.txt"}}}]},
            {"parts": [{"tool": {"id": "call-edit", "name": "edit_file", "input": {"path": "note.txt", "old_string": "world", "new_string": "fx world"}}}]},
            {"parts": [{"tool": {"id": "call-shell", "name": "shell", "input": {"action": "run", "command": "printf shell-ok > shell.txt"}}}]},
            {"text": "all done"},
        ]

        def one(subject, idx):
            home = os.path.join(self.scratch, "homes", "H2-" + subject)
            if not os.path.exists(os.path.join(home, ".fx", "settings.json")):
                home, fxhome, tmp, cwd = make_home(self.scratch, "H2-" + subject, subject, self.fixture.port)
                for _ in range(2 if subject == "xfx" else 1):
                    self.run_ask_capture(subject, home, fxhome, tmp, cwd, "warmup", [{"text": "warm"}])
            # Keep settings pointing at the current provider port.
            fxhome = write_settings(home, subject, self.fixture.port)
            tmp = os.path.join(home, "tmp")
            cwd = os.path.join(home, "work")
            with open(os.path.join(cwd, "note.txt"), "w") as handle:
                handle.write(note)
            shell_path = os.path.join(cwd, "shell.txt")
            if os.path.exists(shell_path):
                os.remove(shell_path)
            result = self.run_ask_capture(subject, home, fxhome, tmp, cwd, "edit the note and run a command", replies)
            receipt, error = parse_ask(result, result["stdout"])
            if error:
                result["parse_error"] = error
            with open(os.path.join(cwd, "note.txt")) as handle:
                result["note_after"] = handle.read()
            result["shell_after"] = open(shell_path).read() if os.path.exists(shell_path) else None
            return result

        pairs = self._run_pairs(one)
        self._finish_headless("H2", pairs, expected_requests=4, expected_output="all done", expected_usage=USAGE,
                              extra_check=lambda r: r.get("note_after") == "hello fx world\n" and r.get("shell_after") == "shell-ok")

    def _ensure_seed(self, subject, name, sid_file, seeder):
        # XFX's prepared cache is keyed to the program image, so each archive keeps its own
        # warmed fixture template; FX has no such cache.
        tag = subject if subject == "fx" else subject + "-" + self.xfx_key
        marker = os.path.join(self.scratch, "fixtures", tag, name + ".json")
        if os.path.exists(marker) and not self.args.reseed:
            with open(marker) as handle:
                return json.load(handle)
        info = seeder()
        os.makedirs(os.path.dirname(marker), exist_ok=True)
        with open(marker, "w") as handle:
            json.dump(info, handle)
        return info

    def _seed_session(self, subject, name, turns=None, large_reply=None, no_compaction=False):
        tag = subject if subject == "fx" else subject + "-" + self.xfx_key

        def seeder():
            base = os.path.join(self.scratch, "fixtures", tag, name, "home")
            if os.path.exists(base):
                shutil.rmtree(base)
            home, fxhome, tmp, cwd = make_home(self.scratch, "fixtures/%s/%s/home" % (tag, name), subject, self.fixture.port, no_compaction=no_compaction)
            sid = None
            n = turns if turns is not None else 1
            for i in range(n):
                if large_reply is not None:
                    prompt = "seed prompt 1"
                    reply = {"text": large_reply}
                else:
                    prompt = "seed prompt %d" % (i + 1)
                    reply = {"text": "seed reply %d" % (i + 1)}
                result = self.run_ask_capture(subject, home, fxhome, tmp, cwd, prompt, [reply], save=True,
                                              resume=sid, default={"text": "seed reply"})
                receipt, error = parse_ask(result, result["stdout"])
                if result["exit"] != 0 or error:
                    raise SystemExit("seed failed for %s %s turn %d: exit=%s err=%s stderr=%s" % (
                        subject, name, i, result["exit"], error, result["stderr"][:300]))
                if sid is None:
                    sid = receipt.get("session_id", "")
                    if not sid:
                        raise SystemExit("seed produced no session id for %s %s: %s" % (subject, name, result["stdout"][:300]))
            if subject == "xfx" and n < 3:
                for _ in range(3 - n):
                    self.run_ask_capture(subject, home, fxhome, tmp, cwd, "warmup", [{"text": "warm"}], save=False)
            return {"session_id": sid, "turns": n, "home": home, "work": cwd}
        return self._ensure_seed(subject, name, None, seeder)

    def _fixture_run_home(self, info, subject, tag, no_compaction=False):
        """Copy the seeded session store into a private HOME for one measured run.

        The workspace path recorded in the session identity stays the template's
        workspace directory, which is the working directory of the measured run,
        so both programs resolve the same session without rewriting any record.
        """
        home = os.path.join(self.scratch, "runs", tag)
        if os.path.exists(home):
            shutil.rmtree(home)
        os.makedirs(os.path.join(home, ".fx"), mode=0o700)
        os.chmod(os.path.join(home, ".fx"), 0o700)
        os.makedirs(os.path.join(home, "tmp"), exist_ok=True)
        src = os.path.join(info["home"], ".fx", "sessions")
        dst = os.path.join(home, ".fx", "sessions")
        if os.path.exists(src):
            shutil.copytree(src, dst)

        # XSH rejects hard-linked prepared images, so the cache is copied as
        # real files (a few MiB, outside the timed region).
        for cache_rel in ("Library", ".cache"):
            cache_src = os.path.join(info["home"], cache_rel)
            if os.path.exists(cache_src):
                shutil.copytree(cache_src, os.path.join(home, cache_rel))
        fxhome = write_settings(home, subject, self.fixture.port, no_compaction=no_compaction)
        return home, fxhome, os.path.join(home, "tmp"), info["work"]

    def workload_h3(self, turns):
        name = "H3-%d" % turns
        fixtures = {}
        # XFX's default journal-size compaction diverges from FX on a 200-turn
        # fixture (extra summarizer requests and a near-limit write failure, both
        # reported in docs/xfx1-performance.md); the replay workload runs with
        # automatic compaction disabled for XFX so both replay the same history.
        no_compaction = turns >= 200
        for subject in ("fx", "xfx"):
            fixtures[subject] = self._seed_session(subject, name, turns=turns, no_compaction=no_compaction)

        def one(subject, idx):
            info = fixtures[subject]
            home, fxhome, tmp, cwd = self._fixture_run_home(info, subject, "%s-%s-%d" % (name, subject, idx), no_compaction=no_compaction)
            result = self.run_ask_capture(subject, home, fxhome, tmp, cwd, "measure probe", [{"text": "measure reply"}],
                                          save=True, resume=info["session_id"])
            receipt, error = parse_ask(result, result["stdout"])
            if error:
                result["parse_error"] = error
            shutil.rmtree(home, ignore_errors=True)
            return result

        pairs = self._run_pairs(one)
        self._finish_headless(name, pairs, expected_requests=1, expected_output="measure reply", expected_usage=USAGE, allow_compaction=True)

    def workload_h4(self):
        large = ("The quick brown fox jumps over the lazy dog. " * 2800).strip()  # ~123 KB
        fixtures = {}
        for subject in ("fx", "xfx"):
            fixtures[subject] = self._seed_session(subject, "H4", large_reply=large, no_compaction=True)

        def one(subject, idx):
            info = fixtures[subject]
            home, fxhome, tmp, cwd = self._fixture_run_home(info, subject, "H4-%s-%d" % (subject, idx), no_compaction=True)
            result = self.run_ask_capture(subject, home, fxhome, tmp, cwd, "follow up", [{"text": "follow-up reply"}],
                                          save=True, resume=info["session_id"])
            receipt, error = parse_ask(result, result["stdout"])
            if error:
                result["parse_error"] = error
            shutil.rmtree(home, ignore_errors=True)
            return result

        pairs = self._run_pairs(one)
        self._finish_headless("H4", pairs, expected_requests=1, expected_output="follow-up reply", expected_usage=USAGE, allow_compaction=True)

    def workload_h5_cancel_headless(self):
        warm = {}
        for subject in ("fx", "xfx"):
            home, fxhome, tmp, cwd = make_home(self.scratch, "H5-hcancel-" + subject, subject, self.fixture.port)
            warm[subject] = (home, fxhome, tmp, cwd)
            for _ in range(2 if subject == "xfx" else 1):
                self.run_ask_capture(subject, home, fxhome, tmp, cwd, "warm", [{"text": "warm"}], save=False)

        def one(subject, idx):
            home, fxhome, tmp, cwd = warm[subject]
            self.fixture.hold_started.clear()
            self.fixture.release_hold.clear()

            def on_spawn(pid, sent):
                if not self.fixture.hold_started.wait(15.0):
                    sent["error"] = "provider never started holding"
                    return
                time.sleep(0.05)
                sent["t_sig"] = time.monotonic()
                try:
                    os.kill(pid, signal.SIGINT)
                except ProcessLookupError:
                    pass

            result = self.run_ask_capture(subject, home, fxhome, tmp, cwd, "cancel me", [{"hold": True, "text": "PARTIAL_CANCEL"}],
                                          timeout=30, signal_after=on_spawn)
            self.fixture.release_hold.set()
            time.sleep(0.06)
            result["wall_ms"] = result["cancel_ms"] if result["cancel_ms"] is not None else result["wall_ms"]
            return result

        pairs = self._run_pairs(one, keys=("wall_ms", "requests"))
        for pair in pairs:
            for subject in ("fx", "xfx"):
                pair[subject]["wall_ms"] = pair[subject]["cancel_ms"] if pair[subject]["cancel_ms"] is not None else pair[subject]["wall_ms"]
                pair[subject]["wall_ms"] = round(pair[subject]["wall_ms"], 1)
        runs_fx = [p["fx"] for p in pairs]
        runs_xfx = [p["xfx"] for p in pairs]
        summary = self._summaries(runs_fx, runs_xfx, keys=("wall_ms", "cpu_ms", "rss_kib"))
        problems = []
        for subject, runs in (("fx", runs_fx), ("xfx", runs_xfx)):
            for i, run in enumerate(runs):
                if run.get("cancel_ms") is None:
                    problems.append("%s headless cancel run %d has no cancel_ms (%s)" % (subject, i, run.get("signal_error")))
        result = {"summary": summary, "pairs": self._pair_rows(pairs, keys=("wall_ms", "cpu_ms", "rss_kib", "requests")),
                  "problems": problems, "note": "wall_ms is interrupt-to-exit latency; exit is the process exit status"}
        self.report["workloads"]["H5-cancel-headless"] = result
        self._print_summary("H5-cancel-headless", summary, problems)

    def _finish_headless(self, name, pairs, expected_requests, expected_output, expected_usage, extra_check=None, allow_compaction=False):
        runs_fx = [p["fx"] for p in pairs]
        runs_xfx = [p["xfx"] for p in pairs]
        summary = self._summaries(runs_fx, runs_xfx)
        problems = []
        for subject, runs in (("fx", runs_fx), ("xfx", runs_xfx)):
            for i, run in enumerate(runs):
                if run["exit"] != 0:
                    problems.append("%s run %d exit %s stderr=%r" % (subject, i, run["exit"], run.get("stderr", "")[:200]))
                if run.get("parse_error"):
                    problems.append("%s run %d parse error %s" % (subject, i, run["parse_error"]))
                turn_requests = run.get("turn_requests", run.get("requests"))
                compactions = run.get("compaction_requests", 0)
                total_requests = run.get("requests")
                expected_usage_total = [expected_usage[0] * total_requests, expected_usage[1] * total_requests]
                if turn_requests != expected_requests:
                    problems.append("%s run %d turn requests %s != %d" % (subject, i, turn_requests, expected_requests))
                if run.get("usage") != expected_usage_total and run.get("usage") is not None:
                    problems.append("%s run %d usage %s != %s (requests=%s)" % (subject, i, run["usage"], expected_usage_total, total_requests))
                if run.get("final_output") != expected_output:
                    problems.append("%s run %d final_output %r != %r" % (subject, i, run.get("final_output"), expected_output))
                if extra_check is not None and not extra_check(run):
                    problems.append("%s run %d extra check failed (note=%r shell=%r)" % (subject, i, run.get("note_after"), run.get("shell_after")))
        fx_requests = [r.get("requests") for r in runs_fx]
        xfx_requests = [r.get("requests") for r in runs_xfx]
        fx_usage = [r.get("usage") for r in runs_fx]
        xfx_usage = [r.get("usage") for r in runs_xfx]
        requests_equal = fx_requests == xfx_requests and fx_usage == xfx_usage
        if not allow_compaction and not requests_equal:
            problems.append("model requests/tokens differ: fx=%s/%s xfx=%s/%s" % (fx_requests, fx_usage, xfx_requests, xfx_usage))
        result = {
            "summary": summary,
            "pairs": self._pair_rows(pairs),
            "determinism": {
                "expected_requests": expected_requests,
                "fx_requests": fx_requests,
                "xfx_requests": xfx_requests,
                "fx_usage": fx_usage,
                "xfx_usage": xfx_usage,
                "xfx_turn_requests": [r.get("turn_requests", r.get("requests")) for r in runs_xfx],
                "xfx_compaction_requests": [r.get("compaction_requests", 0) for r in runs_xfx],
                "requests_equal": requests_equal,
                "allow_compaction": allow_compaction,
                "equal": (not problems),
                "problems": problems,
            },
        }
        self.report["workloads"][name] = result
        extra = ""
        if allow_compaction and not requests_equal:
            extra = "  REQUESTS: fx=%s xfx=%s (compaction=%s)" % (fx_requests, xfx_requests, result["determinism"]["xfx_compaction_requests"])
        self._print_summary(name, summary, problems, extra=extra)
        return result

    def _print_summary(self, name, summary, problems, extra=""):
        f, x, r = summary["fx"], summary["xfx"], summary["ratio"]
        cells = []
        if "wall_ms" in r:
            cells.append("wall FX %.1f/%.1f XFX %.1f/%.1f %.2fx" % (
                f["wall_ms"]["median"], f["wall_ms"]["p95"], x["wall_ms"]["median"], x["wall_ms"]["p95"], r["wall_ms"]["median"]))
        if "cpu_ms" in r:
            cells.append("cpu FX %.1f XFX %.1f %.2fx" % (f["cpu_ms"]["median"], x["cpu_ms"]["median"], r["cpu_ms"]["median"]))
        if "rss_kib" in r:
            cells.append("rss FX %.0f XFX %.0f %.2fx" % (f["rss_kib"]["median"], x["rss_kib"]["median"], r["rss_kib"]["median"]))
        print("%-20s %s%s%s" % (name, " | ".join(cells), extra, "" if not problems else "  PROBLEMS: %d" % len(problems)), flush=True)
        for problem in problems[:4]:
            print("    ! " + problem, flush=True)

    # -- TUI workloads ------------------------------------------------------

    def _tmux_bin(self):
        found = shutil.which("tmux")
        if not found:
            raise SystemExit("tmux is required for the TUI workloads")
        return found


class TmuxControl(object):
    def __init__(self, tmux_bin, server, env):
        self.tmux_bin = tmux_bin
        self.server = server
        self.env = env
        self.lock = threading.Lock()
        self.cv = threading.Condition(self.lock)
        self.blocks = []
        self.ready = False
        self.output_serial = 0
        self.proc = subprocess.Popen(
            [tmux_bin, "-L", server, "-C", "attach-session", "-t", "keep"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
            env=env, encoding="utf-8", errors="replace", bufsize=1,
        )
        self.reader = threading.Thread(target=self._read, daemon=True)
        self.reader.start()
        deadline = time.monotonic() + 5.0
        with self.cv:
            while not self.ready and time.monotonic() < deadline:
                self.cv.wait(0.1)
        with self.cv:
            self.blocks = []
        if not self.ready:
            raise RuntimeError("tmux control client did not become ready")

    def _read(self):
        in_block = False
        lines = []
        for raw in self.proc.stdout:
            line = raw.rstrip("\n")
            with self.cv:
                if line.startswith("%begin "):
                    in_block = True
                    lines = []
                elif line.startswith("%end ") or line.startswith("%error "):
                    if in_block:
                        self.blocks.append(lines)
                        in_block = False
                        self.ready = True
                        self.cv.notify_all()
                elif line.startswith("%output "):
                    self.output_serial += 1
                    self.cv.notify_all()
                elif line.startswith("%session-changed ") or line.startswith("%window-add ") or line.startswith("%layout-change ") or line.startswith("%pane-focus-in ") or line.startswith("%pane-focus-out "):
                    pass
                elif in_block:
                    lines.append(line)
                else:
                    pass

    def command(self, text, timeout=30.0):
        with self.cv:
            start_index = len(self.blocks)
            self.proc.stdin.write(text + "\n")
            self.proc.stdin.flush()
            deadline = time.monotonic() + timeout
            while len(self.blocks) <= start_index:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    raise RuntimeError("tmux command timed out: " + text)
                self.cv.wait(remaining)
            return "\n".join(self.blocks[start_index])

    def wait_output(self, serial, timeout=5.0):
        with self.cv:
            deadline = time.monotonic() + timeout
            while self.output_serial <= serial:
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    return False
                self.cv.wait(remaining)
            return True

    def serial(self):
        with self.cv:
            return self.output_serial

    def close(self):
        try:
            self.proc.stdin.write("kill-server\n")
            self.proc.stdin.flush()
        except Exception:
            pass
        try:
            self.proc.wait(timeout=2)
        except Exception:
            self.proc.kill()


class TuiRunner(object):
    def __init__(self, bench):
        self.bench = bench
        self.tmux_bin = bench._tmux_bin()
        self.tmux_root = os.path.join(os.path.expanduser("~"), ".s", "xfx1-perf")
        os.makedirs(self.tmux_root, mode=0o700, exist_ok=True)
        self.server = "xfx1-%d" % os.getpid()
        self.server_env = {
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
            "HOME": os.path.expanduser("~"),
            "TMPDIR": bench.scratch,
            "TMUX_TMPDIR": self.tmux_root,
            "LANG": "en_US.UTF-8",
        }
        subprocess.run([self.tmux_bin, "-L", self.server, "-f", "/dev/null", "new-session", "-d", "-s", "keep",
                        "-x", "100", "-y", "30", "sleep", "3600"], env=self.server_env, check=True,
                       stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        self.control = TmuxControl(self.tmux_bin, self.server, self.server_env)
        self.counter = 0

    def close(self):
        self.control.close()
        subprocess.run([self.tmux_bin, "-L", self.server, "kill-server"], env=self.server_env,
                       stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)

    def program_argv(self, subject):
        if subject == "fx":
            return [self.bench.bins["fx"], "--full-access"]
        return [self.bench.bins["xfx"], "tui"]

    def launch(self, subject, home, fxhome, tmp, cwd, gated=True):
        self.counter += 1
        tag = "%s-%d" % (subject, self.counter)
        env = child_env(subject, home, fxhome, tmp, self.bench.fixture.port, tui=True)
        env_args = ["%s=%s" % (k, v) for k, v in sorted(env.items())]
        script_path = os.path.join(tmp, "pane-%s.sh" % tag)
        fifo = os.path.join(tmp, "go-%s.fifo" % tag)
        out_log = os.path.join(tmp, "pane-%s.out" % tag)
        err_log = os.path.join(tmp, "pane-%s.err" % tag)
        if os.path.exists(fifo):
            os.remove(fifo)
        os.mkfifo(fifo)
        cmd = ["/usr/bin/env", "-i"] + env_args + self.program_argv(subject)
        lines = ["#!/bin/sh"]
        if gated:
            lines.append("read x < %s" % shlex.quote(fifo))
        lines.append("exec " + " ".join(shlex.quote(a) for a in cmd) + " 2>>%s" % shlex.quote(err_log))
        with open(script_path, "w") as handle:
            handle.write("\n".join(lines) + "\n")
        os.chmod(script_path, 0o755)
        pane = self.control.command("new-window -d -P -F '#{pane_id}' -t keep -n %s -c %s /bin/sh %s" % (
            tag, shlex.quote(cwd), shlex.quote(script_path))).strip()
        if not pane.startswith("%"):
            raise RuntimeError("tmux new-window failed: %r" % pane)
        return {"pane": pane, "fifo": fifo, "script": script_path, "err": err_log, "tag": tag}

    def go(self, handle):
        fd = None
        deadline = time.monotonic() + 5.0
        while fd is None:
            try:
                fd = os.open(handle["fifo"], os.O_WRONLY | os.O_NONBLOCK)
            except OSError:
                if time.monotonic() > deadline:
                    raise RuntimeError("pane did not open the go fifo")
                time.sleep(0.001)
        t0 = time.monotonic()
        os.write(fd, b"\n")
        os.close(fd)
        return t0

    def capture(self, pane):
        return self.control.command("capture-pane -p -t %s" % pane)

    def wait_text(self, pane, markers, timeout=30.0, start=0.0):
        deadline = time.monotonic() + timeout
        last = ""
        while time.monotonic() < deadline:
            serial = self.control.serial()
            last = self.capture(pane)
            if all(m in last for m in markers):
                return time.monotonic(), last
            self.control.wait_output(serial, timeout=min(0.02, max(0.0, deadline - time.monotonic())))
        return None, last

    def kill(self, pane):
        try:
            self.control.command("kill-pane -t %s" % pane)
        except Exception:
            pass
        time.sleep(0.05)


def tui_workloads(bench, runner, which):
    fixture = bench.fixture
    if any(w in which for w in ("H5-paint-cold", "H5-paint-warm", "H5-cancel-tui")):
        pass

    if "H5-paint-cold" in which or "H5-paint-warm" in which:
        for mode in ("cold", "warm"):
            name = "H5-paint-" + mode
            if name not in which:
                continue
            warm = {}
            if mode == "warm":
                for subject in ("fx", "xfx"):
                    home, fxhome, tmp, cwd = make_home(bench.scratch, "H5-warm-" + subject, subject, fixture.port)
                    warm[subject] = (home, fxhome, tmp, cwd)
                    # Warm the prepared cache for the TUI entry program.
                    for _ in range(2 if subject == "xfx" else 1):
                        fixture.arm([{"text": "hello"}])
                        h = runner.launch(subject, home, fxhome, tmp, cwd)
                        runner.go(h)
                        hit, _ = runner.wait_text(h["pane"], TUI_MARKERS, timeout=20.0)
                        runner.kill(h["pane"])

            def one(subject, idx, mode=mode, warm=warm):
                if mode == "cold":
                    home, fxhome, tmp, cwd = make_home(bench.scratch, "H5-cold-%s-%d" % (subject, idx), subject, fixture.port)
                else:
                    home, fxhome, tmp, cwd = warm[subject]
                fixture.arm([{"text": "hello"}])
                h = runner.launch(subject, home, fxhome, tmp, cwd)
                t0 = runner.go(h)
                hit, pane_text = runner.wait_text(h["pane"], TUI_MARKERS, timeout=30.0, start=t0)
                t_hit = hit if hit is not None else time.monotonic()
                err_text = ""
                try:
                    with open(h["err"]) as handle:
                        err_text = handle.read()[-400:]
                except OSError:
                    pass
                runner.kill(h["pane"])
                if mode == "cold":
                    shutil.rmtree(home, ignore_errors=True)
                return {
                    "exit": 0 if hit is not None else 1,
                    "wall_ms": (t_hit - t0) * 1000.0,
                    "cpu_ms": 0.0,
                    "rss_kib": 0.0,
                    "requests": fixture.index,
                    "painted": hit is not None,
                    "stderr": err_text,
                    "pane_excerpt": pane_text[:200],
                }

            pairs = bench._run_pairs(one, keys=("wall_ms", "requests"))
            runs_fx = [p["fx"] for p in pairs]
            runs_xfx = [p["xfx"] for p in pairs]
            summary = bench._summaries(runs_fx, runs_xfx, keys=("wall_ms",))
            problems = []
            for subject, runs in (("fx", runs_fx), ("xfx", runs_xfx)):
                for i, run in enumerate(runs):
                    if not run["painted"]:
                        problems.append("%s %s run %d did not paint: %r" % (subject, name, i, run.get("pane_excerpt", "")[:120]))
            result = {"summary": summary, "pairs": bench._pair_rows(pairs), "problems": problems}
            bench.report["workloads"][name] = result
            bench._print_summary(name, summary, problems)

    if "H5-cancel-tui" in which:
        warm = {}
        for subject in ("fx", "xfx"):
            home, fxhome, tmp, cwd = make_home(bench.scratch, "H5-cancel-" + subject, subject, fixture.port)
            warm[subject] = (home, fxhome, tmp, cwd)
            for _ in range(2 if subject == "xfx" else 1):
                fixture.arm([{"text": "hello"}])
                h = runner.launch(subject, home, fxhome, tmp, cwd)
                runner.go(h)
                runner.wait_text(h["pane"], TUI_MARKERS, timeout=20.0)
                runner.kill(h["pane"])

        def one(subject, idx):
            home, fxhome, tmp, cwd = warm[subject]
            fixture.arm([{"hold": True, "text": "PARTIAL_CANCEL"}])
            h = runner.launch(subject, home, fxhome, tmp, cwd)
            runner.go(h)
            hit, _ = runner.wait_text(h["pane"], TUI_MARKERS, timeout=20.0)
            if hit is None:
                runner.kill(h["pane"])
                return {"exit": 1, "wall_ms": 0.0, "cpu_ms": 0.0, "rss_kib": 0.0, "requests": fixture.index, "error": "no welcome"}
            hex_prompt = "cancel me".encode().hex()
            runner.control.command("send-keys -t %s -H %s" % (h["pane"], " ".join("%02x" % b for b in b"cancel me")))
            runner.control.command("send-keys -t %s -H 0d" % h["pane"])
            got, pane = runner.wait_text(h["pane"], ("PARTIAL_CANCEL",), timeout=20.0)
            if got is None:
                runner.kill(h["pane"])
                return {"exit": 1, "wall_ms": 0.0, "cpu_ms": 0.0, "rss_kib": 0.0, "requests": fixture.index, "error": "no partial", "pane_excerpt": pane[:200]}
            fixture.hold_started.wait(5)
            t0 = time.monotonic()
            runner.control.command("send-keys -t %s -H 03" % h["pane"])
            deadline = time.monotonic() + 15.0
            cancelled = False
            pane = ""
            while time.monotonic() < deadline:
                pane = runner.capture(h["pane"])
                if CANCEL_MARKER in pane:
                    cancelled = True
                    break
                time.sleep(0.001)
            t1 = time.monotonic()
            fixture.release_hold.set()
            runner.kill(h["pane"])
            fixture.release_hold.set()
            return {
                "exit": 0 if cancelled else 1,
                "wall_ms": (t1 - t0) * 1000.0,
                "cpu_ms": 0.0,
                "rss_kib": 0.0,
                "requests": fixture.index,
                "cancelled": cancelled,
                "pane_excerpt": pane[:200],
            }

        pairs = bench._run_pairs(one, keys=("wall_ms", "requests"))
        runs_fx = [p["fx"] for p in pairs]
        runs_xfx = [p["xfx"] for p in pairs]
        summary = bench._summaries(runs_fx, runs_xfx, keys=("wall_ms",))
        problems = []
        for subject, runs in (("fx", runs_fx), ("xfx", runs_xfx)):
            for i, run in enumerate(runs):
                if run.get("exit") != 0:
                    problems.append("%s cancel run %d failed: %s %r" % (subject, i, run.get("error"), run.get("pane_excerpt", "")[:120]))
        result = {"summary": summary, "pairs": bench._pair_rows(pairs), "problems": problems}
        bench.report["workloads"]["H5-cancel-tui"] = result
        bench._print_summary("H5-cancel-tui", summary, problems)



# ---------------------------------------------------------------------------
# Footprint and stretch

def footprint(args, bench_report):
    fx = os.path.realpath(os.path.expanduser(args.fx))
    xfx = os.path.abspath(args.xfx)
    root = os.path.dirname(os.path.realpath(xfx))

    def tree_sizes(base):
        out = {}
        for dirpath, _dirnames, filenames in os.walk(base):
            for filename in filenames:
                path = os.path.join(dirpath, filename)
                if os.path.islink(path):
                    continue
                rel = os.path.relpath(path, base)
                top = rel.split(os.sep)[0]
                out[top] = out.get(top, 0) + os.path.getsize(path)
        return out

    sizes = tree_sizes(root)
    src_bytes = sizes.get("src", 0)
    modules_bytes = sizes.get("modules", 0)
    runtime_bytes = sizes.get("bin", 0)
    launcher_bytes = sizes.get("xfx", 0)
    config_bytes = sizes.get("xsht-config.ini", 0)
    total = sum(sizes.values())
    result = {
        "fx": {"path": fx, "bytes": os.path.getsize(fx), "sha256": sha256_file(fx)},
        "xfx": {
            "path": xfx, "root": root,
            "components_bytes": sizes,
            "incremental_bytes": launcher_bytes + src_bytes,
            "full_runtime_modules_bytes": total,
            "full_bytes": total,
        },
    }
    if args.xfx_archive:
        archive = os.path.abspath(args.xfx_archive)
        result["xfx"]["archive"] = {"path": archive, "compressed_bytes": os.path.getsize(archive), "sha256": sha256_file(archive)}
        with tarfile.open(archive, "r:xz") as handle:
            members = [m for m in handle.getmembers() if m.isfile()]
            result["xfx"]["archive"]["uncompressed_bytes"] = sum(m.size for m in members)
            result["xfx"]["archive"]["members"] = len(members)
            tops = {}
            for m in members:
                top = m.name.lstrip("./").split("/")[0]
                tops[top] = tops.get(top, 0) + m.size
            result["xfx"]["archive"]["components_bytes"] = tops
    result["ratios"] = {
        "incremental_vs_fx": round(result["xfx"]["incremental_bytes"] / result["fx"]["bytes"], 4),
        "full_vs_fx": round(result["xfx"]["full_bytes"] / result["fx"]["bytes"], 4),
    }
    if "archive" in result["xfx"]:
        result["ratios"]["compressed_vs_fx"] = round(result["xfx"]["archive"]["compressed_bytes"] / result["fx"]["bytes"], 4)
    return result


def stretch(args, tree):
    result = {}
    src = os.path.join(tree, "src")
    xfx_files = []
    for dirpath, _dirnames, filenames in os.walk(src):
        for filename in filenames:
            if filename.endswith(".xsh"):
                xfx_files.append(os.path.join(dirpath, filename))
    xfx_lines = 0
    for path in xfx_files:
        with open(path, "rb") as handle:
            xfx_lines += sum(1 for _ in handle)
    result["xfx_source"] = {"files": len(xfx_files), "lines": xfx_lines, "bytes": sum(os.path.getsize(p) for p in xfx_files)}
    if args.fx_source:
        fx_files = []
        for dirpath, _dirnames, filenames in os.walk(args.fx_source):
            for filename in filenames:
                if filename.endswith(".zig"):
                    fx_files.append(os.path.join(dirpath, filename))
        fx_lines = 0
        for path in fx_files:
            with open(path, "rb") as handle:
                fx_lines += sum(1 for _ in handle)
        result["fx_source"] = {"files": len(fx_files), "lines": fx_lines, "bytes": sum(os.path.getsize(p) for p in fx_files)}
        result["source_line_ratio"] = round(xfx_lines / fx_lines, 4) if fx_lines else None
    if args.xsht and args.modules:
        env = dict(os.environ)
        env["TMPDIR"] = os.path.abspath(args.scratch)
        env["XSH_PREPARED_CACHE"] = "off"
        env["XSH_MODULE_PATH"] = "%s:%s" % (src, os.path.abspath(args.modules))
        t0 = time.monotonic()
        proc = subprocess.run([os.path.abspath(args.xsht), "check", "src", "tests", "dev"], cwd=tree, env=env,
                              stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
        result["xsht_check"] = {"seconds": round(time.monotonic() - t0, 2), "exit": proc.returncode}
    return result


# ---------------------------------------------------------------------------

def main(argv):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--fx", default=os.path.expanduser("~/.local/bin/fx"))
    parser.add_argument("--xfx", required=False)
    parser.add_argument("--xfx-archive", default=None)
    parser.add_argument("--scratch", default=None)
    parser.add_argument("--pairs", type=int, default=5)
    parser.add_argument("--workloads", default="all")
    parser.add_argument("--json", default=None)
    parser.add_argument("--label", default="run")
    parser.add_argument("--reseed", action="store_true")
    parser.add_argument("--fx-source", default=None)
    parser.add_argument("--xsht", default=None)
    parser.add_argument("--modules", default=None)
    args = parser.parse_args(argv[1:])
    tree = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
    if args.scratch is None:
        args.scratch = os.path.join(tree, ".work", "tmp", "xfx1-perf", args.label)
    args.scratch = os.path.abspath(args.scratch)
    all_workloads = ["H1-cold", "H1-warm", "H2", "H3-50", "H3-200", "H4", "H5-paint-cold", "H5-paint-warm",
                     "H5-cancel-tui", "H5-cancel-headless", "H6", "ST"]
    wanted = all_workloads if args.workloads == "all" else [w.strip() for w in args.workloads.split(",") if w.strip()]
    if not os.path.exists(args.fx):
        raise SystemExit("missing FX binary: " + args.fx)
    needs_bin = any(not w in ("H6", "ST") for w in wanted)
    if needs_bin and (not args.xfx or not os.path.exists(args.xfx)):
        raise SystemExit("--xfx is required for the measured workloads")
    os.makedirs(args.scratch, exist_ok=True)
    bench = Bench(args)
    try:
        if any(w in wanted for w in ("H1-cold", "H1-warm", "H2", "H3-50", "H3-200", "H4")):
            if "H1-cold" in wanted:
                bench.workload_h1(cold=True)
            if "H1-warm" in wanted:
                bench.workload_h1(cold=False)
            if "H2" in wanted:
                bench.workload_h2()
            if "H3-50" in wanted:
                bench.workload_h3(50)
            if "H3-200" in wanted:
                bench.workload_h3(200)
            if "H4" in wanted:
                bench.workload_h4()
        if "H5-cancel-headless" in wanted:
            bench.workload_h5_cancel_headless()
        tui_needed = [w for w in wanted if w in ("H5-paint-cold", "H5-paint-warm", "H5-cancel-tui")]
        if tui_needed:
            runner = TuiRunner(bench)
            try:
                tui_workloads(bench, runner, tui_needed)
            finally:
                runner.close()
        if "H6" in wanted:
            bench.report["workloads"]["H6"] = footprint(args, bench.report)
            h6 = bench.report["workloads"]["H6"]
            print("H6 footprint FX %d B | XFX incremental %d B (%.4fx), full runtime+modules %d B (%.4fx)%s" % (
                h6["fx"]["bytes"], h6["xfx"]["incremental_bytes"], h6["ratios"]["incremental_vs_fx"],
                h6["xfx"]["full_bytes"], h6["ratios"]["full_vs_fx"],
                (" archive %d B" % h6["xfx"]["archive"]["compressed_bytes"]) if "archive" in h6["xfx"] else ""), flush=True)
        if "ST" in wanted:
            bench.report["workloads"]["ST"] = stretch(args, tree)
            print("ST stretch: %s" % json.dumps(bench.report["workloads"]["ST"]), flush=True)
    finally:
        bench.close()
    bench.report["finished"] = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
    try:
        bench.report["load_end"] = [round(x, 2) for x in os.getloadavg()]
    except OSError:
        pass
    text = json.dumps(bench.report, indent=2, sort_keys=True)
    if args.json:
        with open(args.json, "w") as handle:
            handle.write(text + "\n")
        print("wrote " + args.json, flush=True)
    else:
        print(text)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
