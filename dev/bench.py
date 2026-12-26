#!/usr/bin/env python3
"""Interleaved FX vs XFX worker overhead benchmark on a scripted loopback provider.

Every scenario runs the same deterministic Chat Completions fixture for both
workers and reports per-process CPU (user + sys) and peak RSS (wait4 rusage)
plus wall time, with alternating pair order and tail percentiles.

usage: dev/bench.py TREE [--pairs N] [--json OUT] [--fx PATH] [--runtime PATH]
                         [--modules PATH] [--xsh PATH] [--scenarios a,b,...]
                         [--attribution]
"""

import json
import os
import shutil
import statistics
import subprocess
import sys
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
XSH = os.path.join(ROOT, ".work/tmp/xsh-release-52c07face589edfd1638557c3671e714f11185bc-aarch64-apple-darwin")
FX = os.path.expanduser("~/.local/bin/fx")
MODULES = os.path.join(ROOT, ".work/tmp/x3-modules-cache/buildlib-xsh/buildlib-5a3a2660d4c753d26903ddb1c12cc4170b0d530cb4f9765d1a3038bac010daeb")

PROVIDER = "omlx"
MODEL = "local-model"

SCENARIOS = {
    # name: list of scripted provider replies, and CLI args after `ask`
    "version": {"args": ["--version"], "replies": []},
    "ask1": {"args": ["ask", "--no-save", "--json", "--", "say hello"], "replies": ["text"]},
    "ask-tool1": {"args": ["ask", "--no-save", "--json", "--", "read note.txt"], "replies": ["read", "text"]},
    "ask-shell1": {"args": ["ask", "--no-save", "--json", "--", "run one command"], "replies": ["shell", "text"]},
    "ask-shell3": {"args": ["ask", "--no-save", "--json", "--", "run three commands"], "replies": ["shell", "shell", "shell", "text"]},
}


def sse_text(text):
    rows = [
        {"id": "chat-local", "model": MODEL, "choices": [{"index": 0, "delta": {"role": "assistant", "content": text}, "finish_reason": None}]},
        {"id": "chat-local", "model": MODEL, "choices": [{"index": 0, "delta": {}, "finish_reason": "stop"}]},
        {"id": "chat-local", "model": MODEL, "choices": [], "usage": {"prompt_tokens": 12, "completion_tokens": 3, "total_tokens": 15}},
    ]
    return "".join("data: %s\n\n" % json.dumps(row) for row in rows) + "data: [DONE]\n\n"


def sse_tool(name, arguments, call_id="call-local"):
    rows = [
        {"id": "chat-tool", "model": MODEL, "choices": [{"index": 0, "delta": {"tool_calls": [{"index": 0, "id": call_id, "type": "function", "function": {"name": name, "arguments": arguments}}]}, "finish_reason": None}]},
        {"id": "chat-tool", "model": MODEL, "choices": [{"index": 0, "delta": {}, "finish_reason": "tool_calls"}]},
    ]
    return "".join("data: %s\n\n" % json.dumps(row) for row in rows) + "data: [DONE]\n\n"


def reply_body(kind, index=0):
    if kind == "read":
        return sse_tool("read_file", json.dumps({"path": "note.txt"}), "call-read-%d" % index)
    if kind == "shell":
        return sse_tool("shell", json.dumps({"action": "run", "command": "printf ok"}), "call-shell-%d" % index)
    return sse_text("local reply")


class Fixture:
    def __init__(self):
        self.lock = threading.Lock()
        self.replies = []
        self.index = 0
        self.requests = []
        fixture = self

        class Handler(BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"

            def log_message(self, *args):
                pass

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                body = self.rfile.read(length)
                with fixture.lock:
                    index = fixture.index
                    fixture.index += 1
                    fixture.requests.append(body)
                    kind = fixture.replies[index] if index < len(fixture.replies) else "text"
                payload = reply_body(kind, index).encode()
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.send_header("Content-Length", str(len(payload)))
                self.send_header("Connection", "close")
                self.end_headers()
                self.wfile.write(payload)

        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)
        self.thread.start()

    def arm(self, replies):
        with self.lock:
            self.replies = list(replies)
            self.index = 0
            self.requests = []

    def close(self):
        self.server.shutdown()
        self.server.server_close()


def settings_for(port):
    metadata = {"context_window": 131072, "max_output_tokens": 8192, "reasoning_efforts": {"low": {"reasoning_effort": "low"}}}
    provider = {
        "protocol": "openai-chat-completions",
        "base_url": "http://127.0.0.1:%d/v1" % port,
        "auth": {"type": "none"},
        "model_metadata": {MODEL: metadata},
    }
    return {
        "provider": PROVIDER,
        "models": {PROVIDER: MODEL},
        "auto_upgrade": False,
        "tools": ["read_file", "shell"],
        "permission": {"read": {"note.txt": "allow"}, "edit": "allow", "bash": "allow", "shell": "allow", "terminal": "allow", "toolbox": "deny", "*": "deny"},
        "providers": {PROVIDER: provider},
    }


def run_worker(argv, env, cwd, timeout=120):
    """Run one worker to completion and return CPU, peak RSS and outputs.

    Outputs go to files so the pipe can never block, and the child is reaped
    with os.wait4 so its rusage (user+sys CPU, peak RSS) belongs to exactly
    this process.
    """
    import resource
    out_path = tempfile.mktemp(prefix="bench-out-")
    err_path = tempfile.mktemp(prefix="bench-err-")
    start = time.monotonic()
    with open(out_path, "wb") as out_file, open(err_path, "wb") as err_file:
        proc = subprocess.Popen(argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL, stdout=out_file, stderr=err_file)
    deadline = start + timeout
    status = None
    usage = None
    timed_out = False
    while True:
        pid, status, usage = os.wait4(proc.pid, os.WNOHANG)
        if pid == proc.pid:
            break
        if time.monotonic() > deadline:
            timed_out = True
            try:
                os.kill(proc.pid, 9)
            except ProcessLookupError:
                pass
            pid, status, usage = os.wait4(proc.pid, 0)
            break
        time.sleep(0.002)
    proc.returncode = os.waitstatus_to_exitcode(status)
    wall_ms = (time.monotonic() - start) * 1000.0
    with open(out_path, "rb") as handle:
        stdout = handle.read()
    with open(err_path, "rb") as handle:
        stderr = handle.read()
    os.remove(out_path)
    os.remove(err_path)
    cpu_ms = (usage.ru_utime + usage.ru_stime) * 1000.0
    return {
        "exit": proc.returncode,
        "timeout": timed_out,
        "wall_ms": wall_ms,
        "cpu_ms": cpu_ms,
        "rss_kb": rss_bytes(usage.ru_maxrss) / 1024.0,
        "stdout": stdout.decode(errors="replace"),
        "stderr": stderr.decode(errors="replace"),
    }


def ru_children():
    import resource
    r = resource.getrusage(resource.RUSAGE_CHILDREN)
    return r.ru_utime, r.ru_stime, r.ru_maxrss


def is_darwin():
    return sys.platform == "darwin"


def rss_bytes(rss):
    # ru_maxrss: bytes on macOS, kilobytes on Linux
    return rss if is_darwin() else rss * 1024


def worker_env(kind, home, fx_home, tmp, modules, cache_mode):
    env = {
        "HOME": home,
        "FX_HOME": fx_home,
        "TMPDIR": tmp,
        "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
    }
    if kind == "xfx":
        env["XSH_MODULE_PATH"] = "%s:%s" % (modules, os.path.join(ROOT, "src"))
        if cache_mode == "off":
            env["XSH_PREPARED_CACHE"] = "off"
        elif cache_mode == "dir":
            env["XSH_PREPARED_CACHE"] = os.path.join(home, "prepared")
    return env


def xfx_argv(runtime, tree, cli_args, launcher=None):
    if launcher:
        return [launcher] + list(cli_args)
    return [runtime, os.path.join(tree, "src/main.xsh"), "--"] + list(cli_args)


def fx_argv(fx, cli_args):
    return [fx] + list(cli_args)


def measure_one(kind, tree, fx, runtime, modules, fixture, name, work_root, cache_mode="default", launcher=None):
    scenario = SCENARIOS[name]
    home = os.path.join(work_root, "%s-%s" % (kind, name))
    fx_home = os.path.join(home, ".fx")
    tmp = os.path.join(work_root, "tmp-%s-%s" % (kind, name))
    cwd = os.path.join(work_root, "work")
    os.makedirs(fx_home, exist_ok=True)
    os.makedirs(tmp, exist_ok=True)
    os.makedirs(cwd, exist_ok=True)
    with open(os.path.join(cwd, "note.txt"), "w") as handle:
        handle.write("benchmark note\n")
    with open(os.path.join(fx_home, "settings.json"), "w") as handle:
        json.dump(settings_for(fixture.port), handle)
    env = worker_env(kind, home, fx_home, tmp, modules, cache_mode)
    argv = (xfx_argv(runtime, tree, scenario["args"], launcher) if kind == "xfx" else fx_argv(fx, scenario["args"]))
    fixture.arm(scenario["replies"])
    result = run_worker(argv, env, cwd)
    result["kind"] = kind
    result["scenario"] = name
    result["requests"] = fixture.index
    return result


def percentile(values, fraction):
    ordered = sorted(values)
    if not ordered:
        return 0.0
    k = min(len(ordered) - 1, max(0, int(round((len(ordered) - 1) * fraction))))
    return ordered[k]


def summarize(runs):
    cpu = [r["cpu_ms"] for r in runs]
    rss = [r["rss_kb"] for r in runs]
    wall = [r["wall_ms"] for r in runs]
    return {
        "n": len(runs),
        "cpu_ms_median": statistics.median(cpu),
        "cpu_ms_p95": percentile(cpu, 0.95),
        "rss_kb_median": statistics.median(rss),
        "rss_kb_p95": percentile(rss, 0.95),
        "wall_ms_median": statistics.median(wall),
        "wall_ms_p95": percentile(wall, 0.95),
        "exit_codes": sorted(set(r["exit"] for r in runs)),
        "requests": sorted(set(r.get("requests", 0) for r in runs)),
    }


def bench(tree, fx, runtime, modules, pairs, names, launcher=None):
    fixture = Fixture()
    work_root = tempfile.mkdtemp(prefix="xfx-bench-")
    report = {"schema": "xfx-bench/1", "tree": tree, "subject": git_head(tree), "pairs": pairs, "launcher": launcher, "scenarios": {}}
    try:
        for name in names:
            if name not in SCENARIOS:
                raise SystemExit("unknown scenario: " + name)
            # Warm up both workers (first-run prepared-cache store, file caches).
            for kind in ("fx", "xfx"):
                warm = measure_one(kind, tree, fx, runtime, modules, fixture, name, work_root, launcher=launcher)
                if warm["exit"] != 0:
                    raise SystemExit("%s %s warmup failed: %s %s" % (kind, name, warm["stderr"][:400], warm["stdout"][:200]))
            runs = {"fx": [], "xfx": []}
            pair_ratios_cpu = []
            pair_ratios_rss = []
            for pair in range(pairs):
                order = ("fx", "xfx") if pair % 2 == 0 else ("xfx", "fx")
                pair_result = {}
                for kind in order:
                    result = measure_one(kind, tree, fx, runtime, modules, fixture, name, work_root, launcher=launcher)
                    if result["exit"] != 0:
                        raise SystemExit("%s %s failed exit %s: %s" % (kind, name, result["exit"], result["stderr"][:400]))
                    runs[kind].append(result)
                    pair_result[kind] = result
                pair_ratios_cpu.append(pair_result["xfx"]["cpu_ms"] / max(pair_result["fx"]["cpu_ms"], 0.001))
                pair_ratios_rss.append(pair_result["xfx"]["rss_kb"] / max(pair_result["fx"]["rss_kb"], 0.001))
            summary = {
                "fx": summarize(runs["fx"]),
                "xfx": summarize(runs["xfx"]),
                "ratio_cpu_median": statistics.median(pair_ratios_cpu),
                "ratio_rss_median": statistics.median(pair_ratios_rss),
                "ratio_cpu_pairs": pair_ratios_cpu,
                "ratio_rss_pairs": pair_ratios_rss,
            }
            if name.startswith("ask"):
                summary["requests"] = runs["xfx"][0].get("requests")
            report["scenarios"][name] = summary
            print("%-12s fx cpu %.0f ms rss %.0f KiB | xfx cpu %.0f ms rss %.0f KiB | ratio cpu %.2fx rss %.2fx" % (
                name,
                summary["fx"]["cpu_ms_median"], summary["fx"]["rss_kb_median"],
                summary["xfx"]["cpu_ms_median"], summary["xfx"]["rss_kb_median"],
                summary["ratio_cpu_median"], summary["ratio_rss_median"]), flush=True)
    finally:
        fixture.close()
        shutil.rmtree(work_root, ignore_errors=True)
    return report


def attribution(tree, fx, runtime, modules, fixture, work_root, tree_root, launcher=None):
    """Decompose the XFX startup and process cost into fixed parts."""
    out = {}
    env_base = {"HOME": os.path.join(work_root, "attr-home"), "TMPDIR": os.path.join(work_root, "attr-tmp"), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"}
    for key in ("HOME", "TMPDIR"):
        os.makedirs(env_base[key], exist_ok=True)
    env_base["FX_HOME"] = os.path.join(env_base["HOME"], ".fx")
    os.makedirs(env_base["FX_HOME"], exist_ok=True)
    with open(os.path.join(env_base["FX_HOME"], "settings.json"), "w") as handle:
        json.dump(settings_for(fixture.port), handle)
    env_base["XSH_MODULE_PATH"] = "%s:%s" % (modules, os.path.join(ROOT, "src"))

    def time_it(argv, env, cwd, repeats=5):
        cpus = []
        walls = []
        for _ in range(repeats):
            result = run_worker(argv, env, cwd)
            if result["exit"] != 0:
                return {"exit": result["exit"], "stderr": result["stderr"][:300]}
            cpus.append(result["cpu_ms"])
            walls.append(result["wall_ms"])
        return {"cpu_ms_median": statistics.median(cpus), "wall_ms_median": statistics.median(walls), "repeats": repeats}

    out["xsh_startup"] = time_it([runtime, "--startup"], env_base, work_root, 5)
    with_off = dict(env_base.copy())
    with_off["XSH_PREPARED_CACHE"] = "off"
    out["xfx_version_cache_off"] = time_it(xfx_argv(runtime, tree, ["--version"], launcher), with_off, work_root, 3)
    out["xfx_version_cache_default"] = time_it(xfx_argv(runtime, tree, ["--version"], launcher), env_base, work_root, 5)
    with_dir = dict(env_base.copy())
    with_dir["XSH_PREPARED_CACHE"] = os.path.join(env_base["HOME"], "prepared")
    out["xfx_version_cache_dir"] = time_it(xfx_argv(runtime, tree, ["--version"], launcher), with_dir, work_root, 5)
    out["fx_version"] = time_it([FX, "--version"], env_base, work_root, 5)

    # Prepared cache receipt phases for a normal xfx --version run.
    receipt = os.path.join(env_base["HOME"], "receipt.jsonl")
    if os.path.exists(receipt):
        os.remove(receipt)
    env_rcpt = dict(env_base.copy())
    env_rcpt["XSH_PREPARED_CACHE_RECEIPT"] = receipt
    run_worker(xfx_argv(runtime, tree, ["--version"], launcher), env_rcpt, work_root)
    try:
        with open(receipt) as handle:
            out["receipt"] = json.loads(handle.readline())
    except OSError:
        out["receipt"] = None
    return out


def git_head(tree):
    try:
        return subprocess.check_output(["git", "-C", tree, "rev-parse", "HEAD"], text=True).strip()
    except Exception:
        return ""


def main(argv):
    args = list(argv[1:])
    tree = ROOT
    fx = FX
    runtime = XSH
    modules = MODULES
    pairs = 5
    json_out = None
    launcher = None
    names = ["version", "ask1", "ask-tool1", "ask-shell1", "ask-shell3"]
    do_attr = False
    i = 0
    while i < len(args):
        key = args[i]
        if key == "--pairs":
            pairs = int(args[i + 1]); i += 2
        elif key == "--fx":
            fx = args[i + 1]; i += 2
        elif key == "--runtime":
            runtime = args[i + 1]; i += 2
        elif key == "--modules":
            modules = args[i + 1]; i += 2
        elif key == "--json":
            json_out = args[i + 1]; i += 2
        elif key == "--scenarios":
            names = args[i + 1].split(","); i += 2
        elif key == "--attribution":
            do_attr = True; i += 1
        elif key == "--xfx-launcher":
            launcher = args[i + 1]; i += 2
        elif key.startswith("--"):
            raise SystemExit("unknown option: " + key)
        else:
            tree = key; i += 1
    for path in (fx, runtime, modules):
        if not os.path.exists(path):
            raise SystemExit("missing path: " + path)
    tree = os.path.abspath(tree)
    report = bench(tree, fx, runtime, modules, pairs, names, launcher)
    if do_attr:
        fixture = Fixture()
        work_root = tempfile.mkdtemp(prefix="xfx-attr-")
        try:
            report["attribution"] = attribution(tree, fx, runtime, modules, fixture, work_root, tree, launcher)
        finally:
            fixture.close()
            shutil.rmtree(work_root, ignore_errors=True)
    report["load_average"] = os.getloadavg()
    text = json.dumps(report, indent=2)
    if json_out:
        with open(json_out, "w") as handle:
            handle.write(text + "\n")
    else:
        print(text)


if __name__ == "__main__":
    main(sys.argv)
