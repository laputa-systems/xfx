// One unattended command that qualifies an XFX release archive from a fresh
// scratch install: extract the archive into a disposable directory under the
// repo's .work/tmp, verify the install layout, digests and the xfx CLI, start
// bare `xfx tui` in a scratch HOME, run the full differential compare against
// the frozen FX reference with the packaged launcher (`--xfx`), run the
// accepted-differences negative control and print one summary JSON document.
//
//   bun dev/parity/qualify.ts --archive out/xfx-darwin-arm64.tar.xz \
//     --reference tests/fx-parity --fx ~/.local/bin/fx
//
// See docs/xfx2-packaged-qualification.md. Exit codes: 0 when the install
// checks, fresh-start checks, every compare case (PASS or ACCEPTED), both
// compare negative controls, the input-chunking splits and the accepted-
// differences negative control pass; 1 on any failure; 2 on a usage error.
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { chmodSync, cpSync, existsSync, lstatSync, mkdirSync, readdirSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { dirname, join, relative, resolve } from "node:path";

const REPO_ROOT = resolve(import.meta.dirname, "..", "..");
const WORK_REL = join(".work", "tmp", "xfx-qual");
const FX_BIN_DEFAULT = join(process.env.HOME ?? "", ".local", "bin", "fx");
const FX_SOURCE_DEFAULT = join(process.env.HOME ?? "", "repos", "laputa-systems", "fx");
const BUN = process.env.BUN ?? process.execPath;

const USAGE = `usage: bun dev/parity/qualify.ts --archive PATH --reference DIR [options]

Qualify one packaged XFX release archive from a fresh scratch install: extract
it under the repo's .work/tmp, check the install and the xfx CLI, start bare
xfx tui in a scratch HOME, run dev/parity/compare.ts with --xfx against the
frozen FX reference, run the accepted-differences negative control, and print
one summary JSON document on stdout (progress and the compare log on stderr).

Required:
  --archive PATH          release archive to install (xfx-<target>.tar.xz)
  --reference DIR         frozen FX reference directory, e.g. tests/fx-parity,
                          tests/fx-parity-linux-x86_64 or tests/fx-parity-linux-aarch64

Options:
  --fx PATH               FX binary for the reference (default ~/.local/bin/fx, or FX_BIN)
  --fx-source DIR         FX source checkout with tests/fixtures/v1-sessions for the
                          v1 session fixture cases (default $FX_SOURCE or ~/repos/laputa-systems/fx)
  --accepted PATH         accepted-differences manifest (default dev/parity/accepted.json)
  --no-accepted           run with no accepted differences; every diff must be zero
  --arch TARGET           expected host target: auto (default), darwin-arm64, linux-arm64, linux-x64
  --work DIR              disposable work directory under a .work/tmp path
                          (default <repo>/.work/tmp/xfx-qual; removed and recreated)
  --scratch DIR           compare run/tape scratch directory under a .work/tmp path
                          (default <work>/scratch; removed and recreated). Keep its
                          length around 34-58 characters so the /status Workspace
                          row wraps like the reference (see docs)
  --report PATH           summary JSON path (default <work>/qualify.json)
  --no-splits             skip the compare's input-chunking split check
  --no-negative-control   skip the accepted-differences negative control
  -h, --help              print this help

The qualify work directory must stay under the repo's .work/tmp. On macOS run
it from the checkout; on Linux from the repo checkout (threadripper, the ctrs
container). FX_SOURCE and PATH must reach bun, tmux and tar.
`;

const VALUE_FLAGS = new Set(["--archive", "--reference", "--fx", "--fx-source", "--accepted", "--arch", "--work", "--scratch", "--report"]);
const BOOLEAN_FLAGS = new Set(["--no-accepted", "--no-splits", "--no-negative-control", "-h", "--help"]);

function argValue(argv: readonly string[], name: string): string | undefined {
  const index = argv.indexOf(name);
  return index >= 0 ? argv[index + 1] : undefined;
}

function validateArgs(argv: readonly string[]): string | undefined {
  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index]!;
    if (VALUE_FLAGS.has(arg)) {
      if (index + 1 >= argv.length) return `${arg} needs a value`;
      index += 1;
      continue;
    }
    if (BOOLEAN_FLAGS.has(arg)) continue;
    return `unknown option ${arg}`;
  }
  return undefined;
}

function sha256(data: Buffer | string): string {
  return createHash("sha256").update(data).digest("hex");
}

function sha256File(path: string): string {
  return sha256(readFileSync(path));
}

function hostTarget(): string {
  if (process.platform === "darwin" && process.arch === "arm64") return "darwin-arm64";
  if (process.platform === "linux" && process.arch === "arm64") return "linux-arm64";
  if (process.platform === "linux" && process.arch === "x64") return "linux-x64";
  return `${process.platform}-${process.arch}`;
}

function lockTarget(target: string): string {
  if (target === "darwin-arm64") return "aarch64-apple-darwin";
  if (target === "linux-arm64") return "aarch64-unknown-linux-musl";
  if (target === "linux-x64") return "x86_64-unknown-linux-musl";
  return target;
}

function walkFiles(root: string, base = root): string[] {
  const out: string[] = [];
  if (!existsSync(root)) return out;
  for (const name of readdirSync(root).sort()) {
    const full = join(root, name);
    const info = lstatSync(full);
    if (info.isSymbolicLink()) throw new Error(`unexpected symlink: ${relative(base, full)}`);
    if (info.isDirectory()) out.push(...walkFiles(full, base));
    else if (info.isFile()) out.push(relative(base, full).split("\\").join("/"));
  }
  return out.sort();
}

/// One digest over a directory's relative paths and file SHA-256s.
function treeDigest(root: string): { files: number; sha256: string } {
  const hash = createHash("sha256");
  const files = walkFiles(root);
  for (const rel of files) hash.update(`${rel} ${sha256File(join(root, rel))}\n`);
  return { files: files.length, sha256: hash.digest("hex") };
}

type LockInfo = {
  runtime_by_target: Record<string, string>;
  modules: Record<string, string>;
  modules_archive_sha256: string | null;
};

function parseLock(path: string): LockInfo {
  const info: LockInfo = { runtime_by_target: {}, modules: {}, modules_archive_sha256: null };
  for (const line of readFileSync(path, "utf8").split("\n")) {
    const parts = line.split(" ");
    if (parts.length === 5 && ["aarch64-apple-darwin", "aarch64-unknown-linux-musl", "x86_64-unknown-linux-musl"].includes(parts[0]!)) {
      info.runtime_by_target[parts[0]!] = parts[3]!;
    } else if (parts.length === 3 && parts[0] === "archive") {
      info.modules_archive_sha256 = parts[2]!;
    } else if (parts.length === 3 && parts[0] === "module") {
      info.modules[parts[1]!] = parts[2]!;
    }
  }
  return info;
}

type CmdResult = { status: number | null; stdout: string; stderr: string; error: string | null };

function run(cmd: string, args: readonly string[], opts: { cwd?: string; env?: Record<string, string>; timeoutMs?: number } = {}): CmdResult {
  const result = spawnSync(cmd, args, {
    cwd: opts.cwd,
    env: opts.env,
    encoding: "utf8",
    timeout: opts.timeoutMs ?? 60_000,
    maxBuffer: 64 * 1024 * 1024,
  });
  return {
    status: result.status,
    stdout: result.stdout ?? "",
    stderr: result.stderr ?? "",
    error: result.error ? String(result.error.message ?? result.error) : null,
  };
}

/// The scrubbed fresh-install environment: no repo paths, no XSH_* variables.
function freshEnv(home: string, tmp: string, fxHome: string): Record<string, string> {
  return { PATH: "/usr/bin:/bin", HOME: home, TMPDIR: tmp, FX_HOME: fxHome, LANG: "en_US.UTF-8", TERM: "xterm-256color" };
}

function minimalSettings(): string {
  // The same keyless loopback provider shape the compare driver writes
  // (dev/parity/xfx_driver.ts xfxSettings); no turn is submitted in the bare
  // startup check, so the endpoint is never contacted.
  return `${JSON.stringify({
    provider: "omlx",
    auto_upgrade: false,
    providers: {
      omlx: {
        protocol: "openai-chat-completions",
        base_url: "http://127.0.0.1:9/v1",
        auth: { type: "none" },
        model_metadata: { "local-model": { context_window: 256000, max_output_tokens: 8192 } },
      },
    },
    models: { omlx: "local-model" },
    tools: ["read_file", "write_file", "edit_file", "shell", "toolbox", "subagent"],
    permission: {},
  })}\n`;
}

type FreshChecks = Record<string, { ok: boolean; detail: string; [key: string]: unknown }>;

/// Bare `xfx tui` startup in a tmux pane with a scratch HOME/FX_HOME/settings,
/// waiting for the welcome header the compare driver also uses.
function bareTuiCheck(xfx: string, dirs: { home: string; tmp: string; fxHome: string; ws: string; tmuxDir: string }): { ok: boolean; detail: string; screen_excerpt: string } {
  const tmux = process.env.TMUX_BIN ?? "tmux";
  mkdirSync(dirs.fxHome, { recursive: true, mode: 0o700 });
  chmodSync(dirs.fxHome, 0o700);
  writeFileSync(join(dirs.fxHome, "settings.json"), minimalSettings());
  mkdirSync(dirs.tmuxDir, { recursive: true, mode: 0o700 });
  const server = "xfx-qual";
  const tmuxEnv = { PATH: process.env.PATH ?? "/usr/bin:/bin", HOME: dirs.home, TMPDIR: dirs.tmp, TMUX_TMPDIR: dirs.tmuxDir, LANG: "en_US.UTF-8" };
  run(tmux, ["-L", server, "kill-server"], { env: tmuxEnv });
  const env = freshEnv(dirs.home, dirs.tmp, dirs.fxHome);
  const paneCommand = ["/usr/bin/env", "-i", ...Object.entries(env).map(([key, value]) => `${key}=${value}`), xfx, "tui"];
  const created = run(
    tmux,
    ["-L", server, "-f", "/dev/null", "new-session", "-d", "-s", "xfx-qual", "-x", "100", "-y", "30", "-c", dirs.ws, ...paneCommand],
    { env: tmuxEnv },
  );
  if (created.status !== 0) {
    run(tmux, ["-L", server, "kill-server"], { env: tmuxEnv });
    return { ok: false, detail: `tmux new-session failed (${created.status}): ${created.stderr.trim()}`, screen_excerpt: "" };
  }
  let pane = "";
  const deadline = Date.now() + 15_000;
  let ready = false;
  try {
    while (Date.now() < deadline) {
      const capture = run(tmux, ["-L", server, "capture-pane", "-p", "-t", "xfx-qual"], { env: tmuxEnv });
      pane = capture.stdout;
      if (pane.includes("Run /help for commands")) {
        ready = true;
        break;
      }
      const alive = run(tmux, ["-L", server, "has-session", "-t", "xfx-qual"], { env: tmuxEnv });
      if (alive.status !== 0) break;
      Atomics.wait(new Int32Array(new SharedArrayBuffer(4)), 0, 0, 50);
    }
  } finally {
    run(tmux, ["-L", server, "kill-server"], { env: tmuxEnv });
  }
  const excerpt = pane
    .split("\n")
    .map((line) => line.replace(/\s+$/, ""))
    .filter((line) => line.length > 0)
    .slice(0, 4)
    .join(" | ");
  return {
    ok: ready,
    detail: ready ? "bare `xfx tui` painted the welcome header in a scratch HOME with a settings.json" : `welcome header never appeared within 15s; screen: ${excerpt}`,
    screen_excerpt: excerpt,
  };
}

/// Mutate one non-accepted line of a checkpoint's expected cells (a digit in an
/// ASCII row), updating the style run that covers it so the diff stays a pure
/// text difference. Returns the mutation's description.
type MutatedLine = { line: number; col: number; before: string; after: string; want_line_before: string; want_line_after: string; got_line: string };

function mutateNonAcceptedLine(
  lines: Array<{ text: string; runs: Array<{ col: number; width: number; text: string }> }>,
  acceptedWantLines: Set<string>,
): MutatedLine | null {
  for (let row = 0; row < lines.length; row += 1) {
    const line = lines[row]!;
    if (acceptedWantLines.has(line.text)) continue;
    if (!/^[\x20-\x7e]+$/.test(line.text)) continue;
    const chars = Array.from(line.text);
    for (let col = 0; col < chars.length; col += 1) {
      const char = chars[col]!;
      if (char < "0" || char > "9") continue;
      const next = String((Number(char) + 1) % 10);
      const original = line.text;
      for (const run of line.runs) {
        if (run.col <= col && col < run.col + run.width) {
          const runChars = Array.from(run.text);
          const offset = col - run.col;
          if (offset >= 0 && offset < runChars.length) {
            runChars[offset] = next;
            run.text = runChars.join("");
            break;
          }
        }
      }
      line.text = [...chars.slice(0, col), next, ...chars.slice(col + 1)].join("");
      return { line: row, col, before: char, after: next, want_line_before: original, want_line_after: line.text, got_line: original };
    }
  }
  return null;
}

type CompareCase = {
  id: string;
  status: string;
  accepted?: Array<{ checkpoint: string; line: number; col: number; want_line: string; got_line: string; field: string | null; reason: string }> | null;
  unaccepted?: Array<{ checkpoint: string; line: number; col: number; kind: string; want_line: string; got_line: string }> | null;
  first_diff?: Record<string, unknown> | null;
  missing?: Record<string, unknown> | null;
  error?: string | null;
  replay?: Record<string, unknown> | null;
};

type CompareReport = {
  schema: string;
  fx: Record<string, unknown>;
  xfx: Record<string, unknown>;
  reference: Record<string, unknown>;
  accepted: Record<string, unknown> | null;
  summary: Record<string, unknown>;
  negative_controls: Record<string, unknown>;
  splits: Array<Record<string, unknown>>;
  cases: CompareCase[];
};

function runAcceptedNegativeControl(opts: {
  reference: string;
  fxBin: string;
  fxSource: string;
  installXfx: string;
  acceptedPath: string;
  work: string;
  compareReport: CompareReport;
}): Record<string, unknown> {
  const acceptedCase = opts.compareReport.cases.find((entry) => entry.status === "ACCEPTED" && (entry.accepted?.length ?? 0) > 0);
  if (acceptedCase === undefined) return { ran: false, reason: "no ACCEPTED case in the compare report to mutate around" };
  const checkpointAccepted = (acceptedCase.accepted ?? []).filter((entry) => entry.checkpoint !== "final");
  if (checkpointAccepted.length === 0) return { ran: false, reason: "the accepted case has no checkpoint-level accepted diff to mutate around" };
  const checkpointName = checkpointAccepted[0]!.checkpoint;
  const acceptedWantLines = new Set(checkpointAccepted.map((entry) => entry.want_line));
  const negRef = join(opts.work, "neg-reference");
  rmSync(negRef, { recursive: true, force: true });
  cpSync(opts.reference, negRef, { recursive: true });
  const manifest = JSON.parse(readFileSync(join(negRef, "manifest.json"), "utf8")) as { cases: Array<{ id: string; expected: string }> };
  const manifestCase = manifest.cases.find((entry) => entry.id === acceptedCase.id);
  if (manifestCase === undefined) return { ran: false, reason: `case ${acceptedCase.id} missing from the copied manifest` };
  const expectedPath = join(negRef, manifestCase.expected);
  const expected = JSON.parse(readFileSync(expectedPath, "utf8")) as {
    checkpoints: Array<{ name: string; cells: { lines: Array<{ text: string; runs: Array<{ col: number; width: number; text: string }> }> } }>;
  };
  const checkpoint = expected.checkpoints.find((entry) => entry.name === checkpointName);
  if (checkpoint === undefined) return { ran: false, reason: `checkpoint ${checkpointName} missing from ${expectedPath}` };
  const mutation = mutateNonAcceptedLine(checkpoint.cells.lines, acceptedWantLines);
  if (mutation === null) return { ran: false, reason: `no mutable non-accepted ASCII digit line in checkpoint ${checkpointName}` };
  writeFileSync(expectedPath, `${JSON.stringify(expected, null, 2)}\n`);
  const scratch = join(opts.work, "neg-scratch");
  const reportPath = join(opts.work, "neg-report.json");
  const args = [
    join(REPO_ROOT, "dev", "parity", "compare.ts"),
    "--check",
    "--only",
    acceptedCase.id,
    "--reference",
    negRef,
    "--fx",
    opts.fxBin,
    "--xfx",
    opts.installXfx,
    "--accepted",
    opts.acceptedPath,
    "--scratch",
    scratch,
    "--report",
    reportPath,
    "--no-splits",
  ];
  const result = run(BUN, args, {
    cwd: REPO_ROOT,
    env: { ...process.env, FX_SOURCE: opts.fxSource },
    timeoutMs: 10 * 60 * 1000,
  });
  if (!existsSync(reportPath)) {
    return { ran: true, detected: false, exit_code: result.status, error: (result.stderr || result.error || "").slice(-1200) };
  }
  const negReport = JSON.parse(readFileSync(reportPath, "utf8")) as CompareReport;
  const negCase = negReport.cases.find((entry) => entry.id === acceptedCase.id);
  const unaccepted = negCase?.unaccepted ?? [];
  const flagged = unaccepted.find(
    (entry) => entry.checkpoint === checkpointName && entry.want_line === mutation.want_line_after && entry.got_line === mutation.got_line,
  );
  const acceptedMatched = negCase?.accepted?.length ?? 0;
  const acceptedExpected = checkpointAccepted.length;
  const detected =
    result.status !== 0 && negCase?.status === "DIFF" && flagged !== undefined && unaccepted.length === 1 && acceptedMatched === acceptedExpected;
  return {
    ran: true,
    detected,
    exit_code: result.status,
    case: acceptedCase.id,
    checkpoint: checkpointName,
    mutation,
    accepted_matched: acceptedMatched,
    accepted_expected: acceptedExpected,
    unaccepted,
    detail: detected
      ? `mutated non-accepted line ${mutation.line} col ${mutation.col} (${mutation.before}->${mutation.after}, ${JSON.stringify(mutation.want_line_after)}): compare exited ${result.status}, ${acceptedMatched} accepted diffs still matched and the mutation was the only unaccepted diff`
      : `negative control not detected: exit ${result.status}, status ${negCase?.status}, unaccepted ${JSON.stringify(unaccepted)}, accepted matched ${acceptedMatched}/${acceptedExpected}`,
  };
}

type InstallCheck = {
  ok: boolean;
  install_dir: string;
  top_level: string[];
  files: number;
  xfx: { bytes: number; sha256: string };
  xsh: { bytes: number; sha256: string };
  runtime_lock_target: string;
  runtime_lock_sha256: string | null;
  runtime_matches_lock: boolean;
  xsht_config: string;
  xsht_config_ok: boolean;
  modules: { files: number; lock_files: number; matches_lock: boolean; mismatched: string[]; missing: string[]; unexpected: string[] };
  xd: { files: number; lock_files: number; revision: string | null; head: string | null; error: string | null; matches_lock: boolean; mismatched: string[]; missing: string[]; unexpected: string[] };
  adapter: { files: number; matches_repo: boolean; mismatched: string[]; unexpected: string[] };
  src: { files: number; sha256: string; matches_repo: boolean; repo_sha256: string; repo_files: number };
};

type XdLock = { revision: string | null; head: string | null; error: string | null; files: Record<string, string> };

const HEX40 = /^[0-9a-f]{40}$/;
const HEX64 = /^[0-9a-f]{64}$/;

/// Decode the frozen xd module lock; any read, parse or validation failure is kept in `error`
/// and leaves `files` empty so the install check fails closed.
function parseXdLock(path: string): XdLock {
  const info: XdLock = { revision: null, head: null, error: null, files: {} };
  if (!existsSync(path)) {
    info.error = `missing ${path}`;
    return info;
  }
  let doc: unknown;
  try {
    doc = JSON.parse(readFileSync(path, "utf8"));
  } catch (cause) {
    info.error = `unreadable ${path}: ${String(cause)}`;
    return info;
  }
  if (doc === null || typeof doc !== "object" || Array.isArray(doc)) {
    info.error = `${path} is not a JSON object`;
    return info;
  }
  const fields = doc as Record<string, unknown>;
  for (const key of Object.keys(fields)) {
    if (!["schema_version", "repository", "revision", "head", "files"].includes(key)) {
      info.error = `${path} has unknown field ${key}`;
      return info;
    }
  }
  if (fields.schema_version !== 1) {
    info.error = `${path} schema_version ${JSON.stringify(fields.schema_version)} is not supported`;
    return info;
  }
  if (typeof fields.revision !== "string" || !HEX40.test(fields.revision) || typeof fields.head !== "string" || !HEX40.test(fields.head)) {
    info.error = `${path} revision/head must be 40-hex commit ids`;
    return info;
  }
  info.revision = fields.revision;
  info.head = fields.head;
  const rawFiles = fields.files;
  if (rawFiles === null || typeof rawFiles !== "object" || Array.isArray(rawFiles) || Object.keys(rawFiles).length === 0) {
    info.error = `${path} has no files map`;
    info.revision = null;
    info.head = null;
    return info;
  }
  for (const [name, value] of Object.entries(rawFiles as Record<string, unknown>)) {
    if (typeof value !== "string" || !HEX64.test(value)) {
      info.error = `${path} digest for ${name} is not a sha256`;
      info.revision = null;
      info.head = null;
      info.files = {};
      return info;
    }
    info.files[name] = value;
  }
  return info;
}

function main(): number {
  const argv = process.argv.slice(2);
  if (argv.length === 0 || argv.includes("-h") || argv.includes("--help")) {
    process.stdout.write(USAGE);
    return 0;
  }
  const problem = validateArgs(argv);
  if (problem !== undefined) {
    process.stderr.write(`qualify: ${problem}\n${USAGE}`);
    return 2;
  }
  const archiveArg = argValue(argv, "--archive");
  const referenceArg = argValue(argv, "--reference");
  if (archiveArg === undefined || referenceArg === undefined) {
    process.stderr.write(`qualify: --archive and --reference are required\n${USAGE}`);
    return 2;
  }
  const archive = resolve(archiveArg);
  const reference = resolve(referenceArg);
  const fxBin = resolve(argValue(argv, "--fx") ?? process.env.FX_BIN ?? FX_BIN_DEFAULT);
  const fxSource = resolve(argValue(argv, "--fx-source") ?? process.env.FX_SOURCE ?? FX_SOURCE_DEFAULT);
  const archArg = argValue(argv, "--arch") ?? "auto";
  const target = hostTarget();
  if (archArg !== "auto" && archArg !== target) {
    process.stderr.write(`qualify: --arch ${archArg} does not match this host (${target}); the archive must run natively here\n`);
    return 2;
  }
  const work = resolve(argValue(argv, "--work") ?? join(REPO_ROOT, WORK_REL));
  const scratchArg = resolve(argValue(argv, "--scratch") ?? join(work, "scratch"));
  const dotWorkTmp = /(^|\/)\.work\/tmp\/[^/]/;
  if (!dotWorkTmp.test(work)) {
    process.stderr.write(`qualify: --work must be under a .work/tmp directory (got ${work})\n`);
    return 2;
  }
  if (!dotWorkTmp.test(scratchArg) || scratchArg === work) {
    process.stderr.write(`qualify: --scratch must be a .work/tmp directory different from --work (got ${scratchArg})\n`);
    return 2;
  }
  const reportPath = resolve(argValue(argv, "--report") ?? join(work, "qualify.json"));
  const noSplits = argv.includes("--no-splits");
  const noAccepted = argv.includes("--no-accepted");
  const noNegativeControl = argv.includes("--no-negative-control");
  let acceptedPath: string | null = null;
  if (!noAccepted) {
    const candidate = resolve(argValue(argv, "--accepted") ?? join(REPO_ROOT, "dev", "parity", "accepted.json"));
    if (!existsSync(candidate)) {
      process.stderr.write(`qualify: accepted manifest not found: ${candidate}\n`);
      return 2;
    }
    acceptedPath = candidate;
  }
  for (const [what, path] of [
    ["archive", archive],
    ["reference manifest", join(reference, "manifest.json")],
    ["FX binary", fxBin],
    ["FX source fixtures", join(fxSource, "tests", "fixtures", "v1-sessions", "manifest.json")],
  ] as const) {
    if (!existsSync(path)) {
      process.stderr.write(`qualify: missing ${what}: ${path}\n`);
      return 2;
    }
  }

  const log = (line: string): void => {
    process.stderr.write(`${line}\n`);
  };
  const installDir = join(work, "install");
  const home = join(work, "home");
  const fxHome = join(work, "fxhome");
  const tmp = join(work, "tmp");
  const ws = join(work, "workspace");
  const tmuxDir = join(work, "tmux");
  const scratch = scratchArg;
  rmSync(work, { recursive: true, force: true });
  rmSync(scratch, { recursive: true, force: true });
  for (const dir of [installDir, home, tmp, ws, tmuxDir, scratch]) mkdirSync(dir, { recursive: true, mode: 0o700 });
  const scratchReal = realpathSync(scratch);

  const archiveBytes = readFileSync(archive);
  const archiveInfo = { path: archive, bytes: archiveBytes.length, sha256: sha256(archiveBytes) };
  const manifestBytes = readFileSync(join(reference, "manifest.json"));
  const manifest = JSON.parse(manifestBytes.toString("utf8")) as {
    schema: string;
    host?: Record<string, unknown>;
    fx: { sha256: string; version: string; build_revision?: string | null };
    cases: Array<{ id: string; checkpoints: unknown[] }>;
  };
  const referenceInfo = {
    dir: reference,
    manifest_sha256: sha256(manifestBytes),
    schema: manifest.schema,
    host: manifest.host ?? null,
    fx_sha256: manifest.fx.sha256,
    fx_version: manifest.fx.version,
    fx_build_revision: manifest.fx.build_revision ?? null,
    cases: manifest.cases.length,
    checkpoints: manifest.cases.reduce((sum, entry) => sum + entry.checkpoints.length, 0),
  };
  const fxVersionRun = run(fxBin, ["--version"], { env: freshEnv(home, tmp, fxHome) });
  const fxInfo = {
    bin: fxBin,
    sha256: sha256File(fxBin),
    version: fxVersionRun.stdout.trim(),
    matches_manifest: sha256File(fxBin) === manifest.fx.sha256,
  };
  if (!fxInfo.matches_manifest) {
    process.stderr.write(`qualify: FX binary ${fxBin} sha256 ${fxInfo.sha256} does not match ${join(reference, "manifest.json")} ${manifest.fx.sha256}\n`);
    return 2;
  }

  // 1. Extract the archive into the fresh install directory. GNU tar needs an
  // xz binary beside it; a minimal container without one extracts through
  // python3's lzma/tarfile instead.
  log(`qualify: extracting ${archive} -> ${installDir}`);
  let extractMethod = "tar -xf";
  const extracted = run("tar", ["-xf", archive, "-C", installDir], { timeoutMs: 120_000 });
  if (extracted.status !== 0) {
    const pyScript = [
      "import sys, tarfile",
      "kw = {'filter': 'data'} if sys.version_info >= (3, 12) else {}",
      "tarfile.open(sys.argv[1], 'r:xz').extractall(sys.argv[2], **kw)",
    ].join("\n");
    const fallback = run("python3", ["-c", pyScript, archive, installDir], { timeoutMs: 120_000 });
    if (fallback.status !== 0) {
      process.stderr.write(
        `qualify: extracting ${archive} failed: tar -xf (${extracted.status}): ${(extracted.stderr || extracted.error || "").trim()}; python3 tarfile (${fallback.status}): ${(fallback.stderr || fallback.error || "").trim()}\n`,
      );
      return 1;
    }
    extractMethod = "python3 tarfile+lzma";
  }
  if (!existsSync(join(installDir, "xfx"))) {
    process.stderr.write(`qualify: extracted archive has no xfx launcher at ${join(installDir, "xfx")}\n`);
    return 1;
  }

  // 2. Install layout, digests and lock verification.
  const lock = parseLock(join(REPO_ROOT, "bootstrap", "buildlib-tasks.lock"));
  const top = readdirSync(installDir).sort();
  const expectedTop = ["bin", "integrations", "modules", "src", "xd", "xfx", "xsht-config.ini"];
  const modulesRoot = join(installDir, "modules");
  const installHashes = walkFiles(installDir);
  const installedModules = existsSync(modulesRoot) ? walkFiles(modulesRoot) : [];
  const moduleMismatched = installedModules.filter((rel) => lock.modules[rel] !== undefined && lock.modules[rel] !== sha256File(join(modulesRoot, rel)));
  const moduleMissing = Object.keys(lock.modules).filter((rel) => !installedModules.includes(rel));
  const moduleUnexpected = installedModules.filter((rel) => lock.modules[rel] === undefined);
  const xdLock = parseXdLock(join(REPO_ROOT, "conformance", "x3", "xd-modules.lock"));
  const xdRoot = join(installDir, "xd");
  const installedXd = existsSync(xdRoot) ? walkFiles(xdRoot) : [];
  const xdMismatched = installedXd.filter((rel) => xdLock.files[rel] !== undefined && xdLock.files[rel] !== sha256File(join(xdRoot, rel)));
  const xdMissing = Object.keys(xdLock.files).filter((rel) => !installedXd.includes(rel));
  const xdUnexpected = installedXd.filter((rel) => xdLock.files[rel] === undefined);
  const adapterRoot = join(installDir, "integrations", "xd", "src");
  const adapterNames = ["xd_delegate.xsh", "xd_delegate_cmd.xsh"];
  const installedAdapter = existsSync(adapterRoot) ? walkFiles(adapterRoot) : [];
  const adapterMismatched = adapterNames.filter((name) => {
    const installed = join(adapterRoot, name);
    const repo = join(REPO_ROOT, "integrations", "xd", "src", name);
    return !existsSync(installed) || !existsSync(repo) || sha256File(installed) !== sha256File(repo);
  });
  const adapterUnexpected = installedAdapter.filter((rel) => !adapterNames.includes(rel));
  const runtimeLockTarget = lockTarget(target);
  const runtimeLockSha = lock.runtime_by_target[runtimeLockTarget] ?? null;
  const xshStats = existsSync(join(installDir, "bin", "xsh")) ? readFileSync(join(installDir, "bin", "xsh")) : Buffer.alloc(0);
  const xfxStats = readFileSync(join(installDir, "xfx"));
  const xshtConfig = existsSync(join(installDir, "xsht-config.ini")) ? readFileSync(join(installDir, "xsht-config.ini"), "utf8") : "";
  const xshtConfigOk = xshtConfig.includes("module_path = src") && xshtConfig.split(/\s+/).includes("modules") && xshtConfig.split(/\s+/).includes("xd");
  const installedSrc = existsSync(join(installDir, "src")) ? treeDigest(join(installDir, "src")) : { files: 0, sha256: "" };
  const repoSrc = treeDigest(join(REPO_ROOT, "src"));
  const install: InstallCheck = {
    ok:
      JSON.stringify(top) === JSON.stringify(expectedTop) &&
      xshtConfigOk &&
      sha256(xshStats) === runtimeLockSha &&
      moduleMismatched.length === 0 &&
      moduleMissing.length === 0 &&
      moduleUnexpected.length === 0 &&
      xdLock.error === null &&
      xdMismatched.length === 0 &&
      xdMissing.length === 0 &&
      xdUnexpected.length === 0 &&
      adapterMismatched.length === 0 &&
      adapterUnexpected.length === 0 &&
      installedSrc.sha256 === repoSrc.sha256,
    install_dir: installDir,
    extracted_with: extractMethod,
    top_level: top,
    files: installHashes.length,
    xfx: { bytes: xfxStats.length, sha256: sha256(xfxStats) },
    xsh: { bytes: xshStats.length, sha256: sha256(xshStats) },
    runtime_lock_target: runtimeLockTarget,
    runtime_lock_sha256: runtimeLockSha,
    runtime_matches_lock: sha256(xshStats) === runtimeLockSha,
    xsht_config: xshtConfig,
    xsht_config_ok: xshtConfigOk,
    modules: {
      files: installedModules.length,
      lock_files: Object.keys(lock.modules).length,
      matches_lock: moduleMismatched.length === 0 && moduleMissing.length === 0 && moduleUnexpected.length === 0,
      mismatched: moduleMismatched,
      missing: moduleMissing,
      unexpected: moduleUnexpected,
    },
    xd: {
      files: installedXd.length,
      lock_files: Object.keys(xdLock.files).length,
      revision: xdLock.revision,
      head: xdLock.head,
      error: xdLock.error,
      matches_lock: xdLock.error === null && xdMismatched.length === 0 && xdMissing.length === 0 && xdUnexpected.length === 0,
      mismatched: xdMismatched,
      missing: xdMissing,
      unexpected: xdUnexpected,
    },
    adapter: {
      files: installedAdapter.length,
      matches_repo: adapterMismatched.length === 0 && adapterUnexpected.length === 0,
      mismatched: adapterMismatched,
      unexpected: adapterUnexpected,
    },
    src: {
      files: installedSrc.files,
      sha256: installedSrc.sha256,
      matches_repo: installedSrc.sha256 === repoSrc.sha256,
      repo_sha256: repoSrc.sha256,
      repo_files: repoSrc.files,
    },
  };

  // 3. Fresh-install CLI checks with a scrubbed environment.
  const env = freshEnv(home, tmp, fxHome);
  const installXfx = join(installDir, "xfx");
  const fresh: FreshChecks = {};
  const versionRun = run(installXfx, ["--version"], { cwd: ws, env });
  fresh.version = {
    ok: versionRun.status === 0 && /^\d+\.\d+\.\d+$/.test(versionRun.stdout.trim()),
    detail: `exit ${versionRun.status}, stdout ${JSON.stringify(versionRun.stdout.trim())}`,
    exit_code: versionRun.status,
    stdout: versionRun.stdout.trim(),
    stderr: versionRun.stderr.trim().slice(-400),
  };
  const helpRun = run(installXfx, ["--help"], { cwd: ws, env });
  fresh.help = {
    ok: helpRun.status === 0 && helpRun.stdout.includes("Usage: xfx") && helpRun.stdout.includes("tui [options]"),
    detail: `exit ${helpRun.status}, ${helpRun.stdout.split("\n").length} lines, lists tui [options]: ${helpRun.stdout.includes("tui [options]")}`,
    exit_code: helpRun.status,
    stdout_head: helpRun.stdout.split("\n").slice(0, 3).join(" | "),
    stderr: helpRun.stderr.trim().slice(-400),
  };
  const tuiHelpRun = run(installXfx, ["tui", "--help"], { cwd: ws, env });
  fresh.tui_help = {
    ok: tuiHelpRun.status === 0 && tuiHelpRun.stdout.includes("Usage: xfx") && tuiHelpRun.stdout.includes("tui [options]"),
    detail: `exit ${tuiHelpRun.status}, lists tui [options]: ${tuiHelpRun.stdout.includes("tui [options]")}`,
    exit_code: tuiHelpRun.status,
    stderr: tuiHelpRun.stderr.trim().slice(-400),
  };
  const statusRun = run(installXfx, ["status", "--json"], { cwd: ws, env });
  let statusDoc: Record<string, unknown> | null = null;
  try {
    statusDoc = JSON.parse(statusRun.stdout) as Record<string, unknown>;
  } catch {
    statusDoc = null;
  }
  fresh.status_json = {
    ok: statusRun.status === 0 && statusDoc !== null && statusDoc.version === versionRun.stdout.trim() && statusDoc.present === false,
    detail: `exit ${statusRun.status}, version ${JSON.stringify(statusDoc?.version ?? null)}, present ${JSON.stringify(statusDoc?.present ?? null)}, valid ${JSON.stringify(statusDoc?.valid ?? null)}`,
    exit_code: statusRun.status,
    version: statusDoc?.version ?? null,
    present: statusDoc?.present ?? null,
    stderr: statusRun.stderr.trim().slice(-400),
  };
  const bareTui = bareTuiCheck(installXfx, { home, tmp, fxHome, ws, tmuxDir });
  fresh.bare_tui = { ...bareTui };

  // 4. Full compare against the packaged launcher.
  const compareReportPath = join(work, "compare-report.json");
  const compareArgs = [
    join(REPO_ROOT, "dev", "parity", "compare.ts"),
    "--check",
    "--reference",
    reference,
    "--fx",
    fxBin,
    "--xfx",
    installXfx,
    "--scratch",
    scratch,
    "--report",
    compareReportPath,
  ];
  if (acceptedPath !== null) compareArgs.push("--accepted", acceptedPath);
  if (noSplits) compareArgs.push("--no-splits");
  log(`qualify: running compare (${target}, reference ${relative(REPO_ROOT, reference)})`);
  const compareRun = run(BUN, compareArgs, {
    cwd: REPO_ROOT,
    env: { ...process.env, FX_SOURCE: fxSource },
    timeoutMs: 60 * 60 * 1000,
  });
  const compareOutput = `${compareRun.stdout}${compareRun.stderr}`;
  writeFileSync(join(work, "compare.log"), compareOutput);
  process.stderr.write(compareRun.stdout);
  process.stderr.write(compareRun.stderr);
  let compareReport: CompareReport | null = null;
  if (existsSync(compareReportPath)) {
    try {
      compareReport = JSON.parse(readFileSync(compareReportPath, "utf8")) as CompareReport;
    } catch {
      compareReport = null;
    }
  }
  const compareOk = compareRun.status === 0 && compareReport !== null;
  const failures =
    compareReport === null
      ? []
      : compareReport.cases
          .filter((entry) => entry.status !== "PASS" && entry.status !== "ACCEPTED")
          .map((entry) => ({
            id: entry.id,
            status: entry.status,
            accepted: entry.accepted ?? null,
            unaccepted: entry.unaccepted ?? null,
            first_diff: entry.first_diff ?? null,
            missing: entry.missing ?? null,
            error: entry.error ?? null,
            replay: entry.replay ?? null,
          }));
  const controls = (compareReport?.negative_controls ?? {}) as {
    negate_cell?: { detected?: boolean; detail?: string };
    negate_permission?: { detected?: boolean; detail?: string };
  };
  const splits = (compareReport?.splits ?? []).map((split) => ({
    case: split.case,
    equal: split.equal,
    detail: split.detail,
    chunkings: split.chunkings,
  }));

  // 5. Accepted-differences negative control: mutate one non-accepted line of
  // the accepted case and require the compare to fail and name it.
  let acceptedControl: Record<string, unknown> | null = null;
  if (acceptedPath !== null && !noNegativeControl && compareReport !== null) {
    log("qualify: running the accepted-differences negative control");
    acceptedControl = runAcceptedNegativeControl({
      reference,
      fxBin,
      fxSource,
      installXfx,
      acceptedPath,
      work,
      compareReport,
    });
  }

  const freshOk = Object.values(fresh).every((entry) => entry.ok);
  const negativeControlOk = acceptedControl === null || acceptedControl.ran !== true || acceptedControl.detected === true;
  const ok = install.ok && freshOk && compareOk && negativeControlOk;

  // The F07 /status Workspace row can only normalize to <RUNS>/ when the run
  // root's parent prefix fits the 80-column value width and the run leaf wraps
  // onto the next line; record whether this scratch path lands in that window.
  const f07Prefix = `${scratchReal}/runs/F07-status-panel/`.length;
  const f07Wrap = { prefix_len: f07Prefix, scratch_len: scratchReal.length, window: "34..58 scratch characters", canonical_wrap: f07Prefix <= 80 && f07Prefix + 25 > 80 };

  const summary = {
    schema: "xfx2.packaged-qualification/v1",
    ok,
    exit_code: ok ? 0 : 1,
    target,
    host: { platform: process.platform, arch: process.arch, bun: BUN, scratch_real: scratchReal, f07_workspace_wrap: f07Wrap },
    archive: archiveInfo,
    install,
    reference: referenceInfo,
    fx: fxInfo,
    fx_source: fxSource,
    accepted:
      acceptedPath === null
        ? null
        : {
            path: acceptedPath,
            sha256: sha256File(acceptedPath),
            entries: JSON.parse(readFileSync(acceptedPath, "utf8")).entries?.length ?? null,
          },
    fresh_checks: fresh,
    compare: {
      exit_code: compareRun.status,
      ok: compareOk,
      report: compareReportPath,
      log: join(work, "compare.log"),
      error: compareRun.error,
      accepted: compareReport?.accepted ?? null,
      summary: compareReport?.summary ?? null,
      negative_controls: {
        negate_cell: { detected: controls.negate_cell?.detected === true, detail: controls.negate_cell?.detail ?? null },
        negate_permission: { detected: controls.negate_permission?.detected === true, detail: controls.negate_permission?.detail ?? null },
      },
      splits,
      failures,
    },
    accepted_negative_control: acceptedControl,
  };
  mkdirSync(dirname(reportPath), { recursive: true });
  const json = `${JSON.stringify(summary, null, 2)}\n`;
  writeFileSync(reportPath, json);
  const summaryForLog = compareReport?.summary as Record<string, unknown> | null | undefined;
  log(
    `qualify: ${ok ? "PASS" : "FAIL"} — archive ${archiveInfo.sha256.slice(0, 12)} (${archiveInfo.bytes} B), install ${install.ok ? "ok" : "FAIL"}, fresh checks ${freshOk ? "ok" : "FAIL"}, compare exit ${compareRun.status}` +
      (summaryForLog === null || summaryForLog === undefined
        ? ""
        : ` (pass ${summaryForLog.pass}, accepted ${summaryForLog.accepted}, diff ${summaryForLog.diff}, missing ${summaryForLog.missing}, timeout ${summaryForLog.timeout}, error ${summaryForLog.error})`),
  );
  process.stdout.write(json);
  return ok ? 0 : 1;
}

const status = main();
process.exit(status);
