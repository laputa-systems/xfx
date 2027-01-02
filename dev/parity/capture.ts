// Record, freeze and verify the FX reference capture for XFX-2.
//
//   bun dev/parity/capture.ts --record [--only ID,ID] [--attempts 2]
//   bun dev/parity/capture.ts --check  [--only ID,ID]
//   bun dev/parity/capture.ts --list
//
// `--record` runs each case in a disposable HOME/FX_HOME/workspace against a
// loopback fake gateway, records FX with FX_RECORD/FX_RECORD_INPUT, freezes
// tape.fxtape + expected.json under <out>/cases/<id>/ and writes
// <out>/manifest.json (default tests/fx-parity, the macOS arm64 capture;
// --reference/--out selects a Linux set such as tests/fx-parity-linux-x86_64).
// `--check` replays the frozen tapes through `fx replay --cells` and compares
// every checkpoint with expected.json.
import { Buffer } from "node:buffer";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, mkdtempSync, readdirSync, readFileSync, realpathSync, renameSync, rmSync, statSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, relative, resolve } from "node:path";
import { cases, preSessionTurns, preSessionWait, type CaseDef, type PreSessionOptions, type SetupContext } from "./cases";
import {
  FIXED_ENV,
  Session,
  joined,
  makeRun,
  readTapeFrames,
  removeRun,
  STDOUT,
  stopAllSessions,
  type Checkpoint,
  type Run,
} from "./driver";
import { normalizeCells, replayCells, runSubstitutions, type Cells, type Substitution } from "./expect";
import { copyV1Fixture, fixturesRoot, FX_SOURCE_DEFAULT } from "./fixtures";
import { Reply, FAKE_MODEL } from "./gateway";

const USAGE = `usage: bun dev/parity/capture.ts <command> [options]

Record, freeze and verify the FX 0.0.21 reference capture for XFX-2.

Commands:
  --record                 run every case (or --only) against FX, write <out>/cases/<id>/{tape.fxtape,expected.json} and <out>/manifest.json
  --check                  replay the frozen tapes through \`fx replay --cells\` and compare every checkpoint with expected.json
  --list                   print every case id, exercise row, size and title

Options:
  --only ID,ID             run only the named case ids
  --attempts N             record each case N times and compare normalized screens and stdout bytes (default 2)
  --out DIR                frozen output directory (default tests/fx-parity, the macOS arm64 capture)
  --reference DIR          alias of --out; name the Linux capture, e.g. tests/fx-parity-linux-x86_64
  --manifest DIR           alias of --out
  --scratch DIR            disposable run directory (default .work/tmp/fx-parity)
  --fx PATH                FX binary to capture and replay with (default ~/.local/bin/fx, or FX_BIN)
  -h, --help               print this help

Environment:
  FX_BIN                   FX binary (overridden by --fx)
  FX_SOURCE                FX source checkout for revision metadata and v1 session fixtures (default ~/repos/laputa-systems/fx)
  TMUX_BIN                 tmux binary (default found on PATH)

Interruption:
  Ctrl-C or SIGTERM kills the active tmux server and gateway, leaves frozen files
  atomic (old or new, never partial), and dies by the signal (shell sees 130/143).
  Re-running resumes from the frozen manifest; a second Ctrl-C forces exit.

Examples:
  bun dev/parity/capture.ts --list
  bun dev/parity/capture.ts --record --attempts 2
  bun dev/parity/capture.ts --record --only G01-boot-idle-80x24,S01-markdown-rendering
  bun dev/parity/capture.ts --check
`;

function stopEverything(): void {
  try {
    stopAllSessions();
  } catch (error) {
    process.stderr.write(`capture: cleanup failed: ${String(error)}\n`);
  }
}

/// Ctrl-C and SIGTERM stop cooperatively: kill every live tmux server and
/// gateway of this run, then die by the signal so the shell sees 130 / 143.
function installSignalHandlers(): void {
  for (const signal of ["SIGINT", "SIGTERM"] as const) {
    const handler = (): void => {
      process.stderr.write(`capture: ${signal}: stopping; frozen outputs are atomic, re-run to resume\n`);
      stopEverything();
      process.removeListener(signal, handler);
      process.kill(process.pid, signal);
    };
    process.on(signal, handler);
  }
}

const REPO_ROOT = resolve(import.meta.dirname, "..", "..");
const DEFAULT_OUT = join(REPO_ROOT, "tests", "fx-parity");
const DEFAULT_SCRATCH = join(REPO_ROOT, ".work", "tmp", "fx-parity");
const FX_BIN_DEFAULT = join(homedir(), ".local", "bin", "fx");

type Expected = {
  schema: "xfx2.fx-parity-case/v1";
  id: string;
  row: string;
  title: string;
  tape_sha256: string;
  checkpoints: Array<{ name: string; frame: number; cells: Cells; sha256: string }>;
  final: { frame_count: number; cells: Cells; sha256: string };
  terminal: { exit_status: number | null; restored_modes: Record<string, string> | null };
  effects: Record<string, { sha256: string; content: string }>;
  sessions: Array<{ id: string; records: number; kinds: Record<string, number> }>;
  substitutions: Substitution[];
};

function sha256(data: Buffer | string): string {
  return createHash("sha256").update(data).digest("hex");
}

/// Write a frozen artifact through a sibling temp file and rename, so an
/// interrupted capture leaves either the old file or the new one.
function writeAtomic(path: string, data: Buffer | string): void {
  const temp = `${path}.tmp-${process.pid}`;
  writeFileSync(temp, data);
  renameSync(temp, path);
}

function stableJson(value: unknown): string {
  return JSON.stringify(value);
}

function argValue(name: string): string | undefined {
  const index = process.argv.indexOf(name);
  return index >= 0 ? process.argv[index + 1] : undefined;
}

function listFiles(root: string, base = root): string[] {
  const out: string[] = [];
  if (!existsSync(root)) return out;
  for (const name of readdirSync(root).sort()) {
    const path = join(root, name);
    const stat = statSync(path);
    if (stat.isDirectory()) out.push(...listFiles(path, base));
    else out.push(relative(base, path));
  }
  return out;
}

function workspaceEffects(run: Run): Record<string, { sha256: string; content: string }> {
  const effects: Record<string, { sha256: string; content: string }> = {};
  for (const rel of listFiles(run.workspace)) {
    const bytes = readFileSync(join(run.workspace, rel));
    effects[rel] = { sha256: sha256(bytes), content: bytes.toString("utf8") };
  }
  return effects;
}

function sessionIds(run: Run): string[] {
  const ids = new Set<string>();
  const sessionsDir = join(run.fxHome, "sessions");
  if (!existsSync(sessionsDir)) return [];
  for (const name of readdirSync(sessionsDir)) {
    if (name === "v2") {
      const v2 = join(sessionsDir, "v2");
      for (const id of readdirSync(v2)) ids.add(id);
    } else if (existsSync(join(sessionsDir, name, "session.json")) || existsSync(join(sessionsDir, name, "events.jsonl"))) {
      ids.add(name);
    }
  }
  return [...ids].sort();
}

function sessionSummary(run: Run): Array<{ id: string; records: number; kinds: Record<string, number> }> {
  const out: Array<{ id: string; records: number; kinds: Record<string, number> }> = [];
  const v2 = join(run.fxHome, "sessions", "v2");
  if (!existsSync(v2)) return out;
  for (const id of readdirSync(v2).sort()) {
    const log = join(v2, id, "log.jsonl");
    if (!existsSync(log)) continue;
    const kinds: Record<string, number> = {};
    let records = 0;
    for (const line of readFileSync(log, "utf8").split("\n")) {
      if (line.trim().length === 0) continue;
      try {
        const record = JSON.parse(line) as { kind?: string };
        records += 1;
        if (record.kind) kinds[record.kind] = (kinds[record.kind] ?? 0) + 1;
      } catch {
        // A torn tail a killed process left behind is not a record.
      }
    }
    out.push({ id, records, kinds });
  }
  return out;
}

function makePreSession(run: Run, bin: string, cols: number, rows: number) {
  let count = 0;
  return async (opts: PreSessionOptions): Promise<void> => {
    const tapePath = join(run.root, `pre-${++count}.fxtape`);
    const session = await Session.start({
      run,
      bin,
      cols: opts.cols ?? cols,
      rows: opts.rows ?? rows,
      args: opts.args ?? [],
      settings: opts.settings ?? { provider: "gateway" },
      env: opts.env ?? {},
      tapePath,
    });
    try {
      for (const turn of preSessionTurns(opts)) {
        for (const parts of turn.replies) session.gateway.queue(new Reply(parts));
        await session.submit(turn.prompt);
        await session.waitForText(preSessionWait(turn));
        await session.settle(400);
      }
      await session.exit();
    } finally {
      await session.close();
    }
  };
}

type Captured = {
  def: CaseDef;
  run: Run;
  tapeBytes: Buffer;
  stdoutBytes: Buffer;
  checkpoints: Checkpoint[];
  exitStatus: number | null;
  restoredModes: Record<string, string> | null;
  effects: Record<string, { sha256: string; content: string }>;
  sessions: Array<{ id: string; records: number; kinds: Record<string, number> }>;
  substitutions: Substitution[];
  launchEnv: Record<string, string>;
  normalized: {
    checkpoints: Array<{ name: string; frame: number; cells: Cells; sha256: string }>;
    final: { frame_count: number; cells: Cells; sha256: string };
  };
};

async function captureCase(def: CaseDef, attempt: number, scratch: string, bin: string): Promise<Captured> {
  const run = makeRun(join(scratch, "runs", def.id), def.id, attempt);
  const writeFile = (rel: string, content: string): void => {
    const target = join(run.workspace, rel);
    mkdirSync(dirname(target), { recursive: true });
    writeFileSync(target, content);
  };
  const setupEnv: Record<string, string> = {};
  const setupCtx: SetupContext = {
    run,
    writeFile,
    env: setupEnv,
    copyFixture: (kind, count) => copyV1Fixture(run, kind, count ?? 1),
    preSession: makePreSession(run, bin, def.cols, def.rows),
  };
  await def.setup?.(setupCtx);
  const session = await Session.start({
    run,
    bin,
    cols: def.cols,
    rows: def.rows,
    args: def.args ?? [],
    settings: def.settings,
    env: { ...setupEnv },
    models: def.models,
    catalog: def.catalog,
  });
  try {
    await def.run({ s: session, run, writeFile });
    const tapeBytes = readFileSync(run.tape);
    const frames = readTapeFrames(run.tape, { ignoreTruncatedTail: true });
    const stdoutBytes = joined(frames, STDOUT);
    const ids = sessionIds(run);
    const subs = runSubstitutions(run, ids);
    const checkpoints = [...session.checkpoints];
    const normalizedCheckpoints = checkpoints.map((checkpoint) => {
      const raw = replayCells(bin, run.tape, checkpoint.frame, join(scratch, "replay"));
      const cells = normalizeCells(raw, subs);
      return { name: checkpoint.name, frame: checkpoint.frame, cells, sha256: sha256(stableJson(cells)) };
    });
    const rawFinal = replayCells(bin, run.tape, undefined, join(scratch, "replay"));
    const finalCells = normalizeCells(rawFinal, subs);
    const captured: Captured = {
      def,
      run,
      tapeBytes,
      stdoutBytes,
      checkpoints,
      exitStatus: session.exitStatus ?? null,
      restoredModes: session.restoredModes ?? null,
      effects: workspaceEffects(run),
      sessions: sessionSummary(run),
      substitutions: subs,
      launchEnv: { ...setupEnv },
      normalized: {
        checkpoints: normalizedCheckpoints,
        final: { frame_count: frames.length, cells: finalCells, sha256: sha256(stableJson(finalCells)) },
      },
    };
    return captured;
  } finally {
    await session.close();
  }
}

function expectedFrom(captured: Captured): Expected {
  const { def } = captured;
  return {
    schema: "xfx2.fx-parity-case/v1",
    id: def.id,
    row: def.row,
    title: def.title,
    tape_sha256: sha256(captured.tapeBytes),
    checkpoints: captured.normalized.checkpoints,
    final: captured.normalized.final,
    terminal: { exit_status: captured.exitStatus, restored_modes: captured.restoredModes },
    effects: captured.effects,
    sessions: captured.sessions,
    substitutions: captured.substitutions,
  };
}

function fxMetadata(bin: string): Record<string, unknown> {
  const versionRun = spawnSync(bin, ["--version"], { encoding: "utf8" });
  const version = versionRun.stdout.trim();
  const meta = mkdtempSync(join(process.env.TMPDIR ?? join(REPO_ROOT, ".work", "tmp"), "fx-meta-"));
  mkdirSync(join(meta, ".fx"), { recursive: true });
  writeFileSync(join(meta, ".fx", "settings.json"), `${JSON.stringify({ provider: "gateway" })}\n`);
  const statusRun = spawnSync(bin, ["status", "--json"], {
    encoding: "utf8",
    env: {
      ...FIXED_ENV,
      HOME: meta,
      FX_HOME: join(meta, ".fx"),
      TMPDIR: meta,
      FX_GATEWAY_BASE_URL: "http://127.0.0.1:9",
    },
  });
  let buildRevision: string | undefined;
  try {
    buildRevision = (JSON.parse(statusRun.stdout) as { build_revision?: string }).build_revision;
  } catch {
    // status failed; leave undefined
  }
  const out = {
    path: bin,
    sha256: sha256(readFileSync(bin)),
    version,
    build_revision: buildRevision ?? null,
  };
  rmSync(meta, { recursive: true, force: true });
  return out;
}

function sourceMetadata(): Record<string, unknown> {
  const src = process.env.FX_SOURCE ?? FX_SOURCE_DEFAULT;
  const rev = spawnSync("git", ["-C", src, "rev-parse", "HEAD"], { encoding: "utf8" });
  return {
    path: src,
    revision: rev.status === 0 ? rev.stdout.trim() : null,
    fixtures: fixturesRoot(),
  };
}

function hostMetadata(): Record<string, unknown> {
  const tmux = spawnSync("tmux", ["-V"], { encoding: "utf8" });
  return {
    platform: process.platform,
    arch: process.arch,
    tmux: tmux.stdout.trim(),
  };
}

const NORMALIZATION_DOC = [
  {
    what: "disposable run paths",
    rule: "In line text, run text and run link, replace the run's workspace, FX_HOME, HOME, TMPDIR and root (longest first) with <WORKSPACE>, <FX_HOME>, <HOME>, <TMP>, <RUN>. Per-case from/to values are in each expected.json substitutions array.",
  },
  {
    what: "FX session ids",
    rule: "In line text and run text, replace every session id the run created (sessions/v2/<id> directories) with <SESSION_ID>.",
  },
  {
    what: "elapsed durations",
    rule: "In a turn summary row (leading two spaces, optionally `Ran N command(s) · ` or a recap ending ` · ` as restored turns show it, or preceded by a file recap `N file(s) changed +A -D · [ran N command(s) · ]` which stays and keeps its width), a streaming activity row (• Generating/Working/Thinking/Running/Compacting (Ns)) and a retry row (retrying in Ns (try N)), replace every digit of the duration and try number with 0 so 0s and 1s compare equal while the width is preserved.",
  },
  {
    what: "approval shell path",
    rule: "In line text and run text, the path inside `# runs in your shell (...)` is replaced with `<SHELL>` (FX picks /bin/zsh when present, else /bin/bash).",
  },
  {
    what: "resume picker age",
    rule: "In a resume picker row the age token `now`/`5m`/`2h`/`1d` is normalized to `now`; the run width is recomputed.",
  },
  {
    what: "full transcript clocks and dates",
    rule: "In line text and run text, a clock time HH:MM:SS becomes 00:00:00 and a full transcript prompt date line Mon D HH:MM:SS becomes Jan 1 00:00:00, the same wall-clock class as the /sessions stamp.",
  },
  {
    what: "full transcript durations",
    rule: "In a full transcript Turn row (Turn · <clock> · <duration>) and model call row (<clock> · <model> · <duration> · in N · out M), the duration becomes 0s / 0.0 s so the elapsed turn and call times compare equal.",
  },
  {
    what: "styled run columns",
    rule: "A styled run whose text changed length by substitution gets width = display width of its new text and every later run on that row shifts by the same delta.",
  },
];

async function record(args: {
  only?: string[];
  attempts: number;
  out: string;
  scratch: string;
  bin: string;
}): Promise<number> {
  const selected = args.only ? cases.filter((entry) => args.only!.includes(entry.id)) : cases;
  if (args.only) {
    const missing = args.only.filter((id) => !cases.some((entry) => entry.id === id));
    if (missing.length > 0) {
      console.error(`unknown case ids: ${missing.join(", ")}`);
      return 2;
    }
  }
  rmSync(args.scratch, { recursive: true, force: true });
  mkdirSync(args.scratch, { recursive: true });
  mkdirSync(join(args.out, "cases"), { recursive: true });

  const manifestCases: Array<Record<string, unknown>> = [];
  let failures = 0;
  for (const def of selected) {
    const started = Date.now();
    const attempts: Captured[] = [];
    try {
      for (let attempt = 1; attempt <= args.attempts; attempt += 1) {
        attempts.push(await captureCase(def, attempt, args.scratch, args.bin));
      }
    } catch (error) {
      failures += 1;
      const message = error instanceof Error ? (error.stack ?? error.message) : String(error);
      console.log(`FAIL ${def.id} ${def.title}\n${message}`);
      for (const captured of attempts) removeRun(captured.run);
      continue;
    }
    const first = attempts[0]!;
    // Repeatability compares what the frozen expectations hold: each
    // checkpoint's normalized cells and the final normalized cells, plus
    // effects, exit status and modes. Intermediate repaint frames and their
    // count are timing-dependent (a transient activity row may repaint once
    // more or less), so the frame index is not part of this comparison and
    // stdout bytes may differ; both are reported separately.
    const screensIdentical = attempts.every(
      (other) =>
        stableJson(other.normalized.checkpoints.map((checkpoint) => ({ name: checkpoint.name, sha256: checkpoint.sha256 }))) ===
          stableJson(first.normalized.checkpoints.map((checkpoint) => ({ name: checkpoint.name, sha256: checkpoint.sha256 }))) &&
        other.normalized.final.sha256 === first.normalized.final.sha256 &&
        stableJson(other.effects) === stableJson(first.effects) &&
        other.exitStatus === first.exitStatus &&
        stableJson(other.restoredModes) === stableJson(first.restoredModes),
    );
    const stdoutIdentical = attempts.every((other) => other.stdoutBytes.equals(first.stdoutBytes));
    const frameCounts = attempts.map((other) => readTapeFrames(other.run.tape, { ignoreTruncatedTail: true }).length);
    const expected = expectedFrom(first);

    const caseDir = join(args.out, "cases", def.id);
    mkdirSync(caseDir, { recursive: true });
    writeAtomic(join(caseDir, "tape.fxtape"), first.tapeBytes);
    writeAtomic(join(caseDir, "expected.json"), `${JSON.stringify(expected, null, 2)}\n`);

    const ms = Date.now() - started;
    const ok = screensIdentical;
    if (!ok) failures += 1;
    console.log(
      `${ok ? "ok  " : "FAIL"} ${def.id} [${def.row}] ${first.normalized.checkpoints.length} checkpoints, ${first.normalized.final.frame_count} frames, ${ms} ms` +
        (args.attempts > 1 ? ` · repeatable screens=${screensIdentical} stdout=${stdoutIdentical} frames=${frameCounts.join("/")}` : ""),
    );
    if (!ok) {
      for (let i = 0; i < attempts.length; i += 1) {
        const other = attempts[i]!;
        for (let c = 0; c < first.normalized.checkpoints.length; c += 1) {
          if (other.normalized.checkpoints[c]!.sha256 !== first.normalized.checkpoints[c]!.sha256) {
            console.log(`  attempt ${i + 1} differs at checkpoint ${first.normalized.checkpoints[c]!.name}`);
            break;
          }
        }
        if (other.normalized.final.sha256 !== first.normalized.final.sha256) {
          console.log(`  attempt ${i + 1} differs at final screen`);
        }
      }
    }
    manifestCases.push({
      id: def.id,
      row: def.row,
      title: def.title,
      cols: def.cols,
      rows: def.rows,
      args: def.args ?? [],
      settings: def.settings ?? { provider: "gateway" },
      env: Object.fromEntries(
        Object.entries(first.launchEnv).map(([key, value]) => [
          key,
          [
            [first.run.workspace, "<WORKSPACE>"],
            [first.run.fxHome, "<FX_HOME>"],
            [first.run.home, "<HOME>"],
            [first.run.tmp, "<TMP>"],
            [first.run.root, "<RUN>"],
          ].reduce((text, [from, to]) => text.split(from!).join(to!), value),
        ]),
      ),
      setup: def.setup ? "see dev/parity/cases.ts" : null,
      tape: `cases/${def.id}/tape.fxtape`,
      tape_sha256: expected.tape_sha256,
      tape_bytes: first.tapeBytes.length,
      frames: first.normalized.final.frame_count,
      checkpoints: expected.checkpoints.map((checkpoint) => ({
        name: checkpoint.name,
        frame: checkpoint.frame,
        sha256: checkpoint.sha256,
      })),
      expected: `cases/${def.id}/expected.json`,
      expected_sha256: sha256(readFileSync(join(caseDir, "expected.json"))),
      final_sha256: expected.final.sha256,
      exit_status: expected.terminal.exit_status,
      restored_modes: expected.terminal.restored_modes,
      effects: Object.fromEntries(Object.entries(expected.effects).map(([path, value]) => [path, value.sha256])),
      sessions: expected.sessions.map((session) => ({ id: "<SESSION_ID>", records: session.records, kinds: session.kinds })),
      repeat: {
        attempts: args.attempts,
        screens_identical: screensIdentical,
        stdout_bytes_identical: stdoutIdentical,
        frame_counts: frameCounts,
      },
    });
    const keepRuns = process.argv.includes("--keep-failed") || !screensIdentical;
    if (!keepRuns) for (const captured of attempts) removeRun(captured.run);
  }

  const manifest = {
    schema: "xfx2.fx-parity/v1",
    description:
      "FX 0.0.21 reference capture for XFX-2: tapes recorded with FX_RECORD/FX_RECORD_INPUT, checkpoints replayed with `fx replay <tape> --cells`. See docs/xfx2-fx-capture.md.",
    captured_at: new Date().toISOString(),
    fx: fxMetadata(args.bin),
    fx_source: sourceMetadata(),
    host: hostMetadata(),
    terminal: {
      TERM: FIXED_ENV.TERM,
      COLORTERM: FIXED_ENV.COLORTERM,
      COLORFGBG: FIXED_ENV.COLORFGBG,
    },
    theme: "default (settings.json has no theme: fx; with COLORFGBG=15;0 FX uses its fx-dark palette)",
    env: FIXED_ENV,
    gateway: {
      model: FAKE_MODEL,
      protocol: "AI Gateway language-model SSE: text-delta, tool-call, finish (+ permission_decision and title-generation side calls)",
      base_url: "loopback http://127.0.0.1:<port> (ephemeral, recorded nowhere in the tape)",
      settings_json: { provider: "gateway" },
    },
    replay: {
      command: "fx replay <tape> --cells",
      checkpoint:
        "a checkpoint is the tape cut after N whole frames (checkpoints[].frame), replayed with `fx replay <cut> --cells`; the final screen replays the whole tape",
    },
    normalization: NORMALIZATION_DOC,
    cases: mergedCases(args.out, args.only, manifestCases, cases.map((entry) => entry.id)),
  };
  writeAtomic(join(args.out, "manifest.json"), `${JSON.stringify(manifest, null, 2)}\n`);
  console.log(`\n${selected.length} cases, ${failures} failed`);
  return failures === 0 ? 0 : 1;
}

/// A partial `--record --only` keeps the other cases already in the manifest,
/// so a single-case rerun never drops the frozen set to a subset.
function mergedCases(
  out: string,
  only: readonly string[] | undefined,
  fresh: Array<Record<string, unknown>>,
  order: readonly string[],
): Array<Record<string, unknown>> {
  const manifestPath = join(out, "manifest.json");
  if (!only || !existsSync(manifestPath)) return fresh;
  try {
    const previous = JSON.parse(readFileSync(manifestPath, "utf8")) as { cases?: Array<Record<string, unknown>> };
    const byId = new Map<string, Record<string, unknown>>();
    for (const entry of previous.cases ?? []) {
      const id = entry.id;
      if (typeof id === "string" && !only.includes(id)) byId.set(id, entry);
    }
    for (const entry of fresh) {
      const id = entry.id;
      if (typeof id === "string") byId.set(id, entry);
    }
    return order.flatMap((id) => {
      const entry = byId.get(id);
      return entry === undefined ? [] : [entry];
    });
  } catch {
    return fresh;
  }
}

function diffSummary(actual: unknown, expected: unknown): string {
  const a = JSON.stringify(actual, null, 1).split("\n");
  const b = JSON.stringify(expected, null, 1).split("\n");
  const lines: string[] = [];
  for (let i = 0; i < Math.max(a.length, b.length) && lines.length < 12; i += 1) {
    if (a[i] !== b[i]) lines.push(`  line ${i + 1}: got ${a[i] ?? "<eof>"} want ${b[i] ?? "<eof>"}`);
  }
  return lines.join("\n");
}

function check(args: { only?: string[]; out: string; scratch: string; bin: string }): number {
  const manifestPath = join(args.out, "manifest.json");
  if (!existsSync(manifestPath)) {
    console.error(`no manifest at ${manifestPath}; run --record first`);
    return 2;
  }
  const manifest = JSON.parse(readFileSync(manifestPath, "utf8")) as {
    fx: { path: string; sha256: string; version: string };
    cases: Array<{ id: string; row: string; tape: string; expected: string; tape_sha256: string; checkpoints: Array<{ name: string }> }>;
  };
  const binSha = existsSync(args.bin) ? sha256(readFileSync(args.bin)) : "";
  if (binSha !== manifest.fx.sha256) {
    console.error(
      `capture: FX binary ${args.bin} sha256 ${binSha} does not match the manifest's reference ${manifest.fx.sha256}; replaying the frozen tapes with another FX build would not use the capture's terminal engine`,
    );
    return 2;
  }
  const selected = args.only ? manifest.cases.filter((entry) => args.only!.includes(entry.id)) : manifest.cases;
  let failures = 0;
  let checkpointCount = 0;
  for (const entry of selected) {
    const tapePath = join(args.out, entry.tape);
    const expectedPath = join(args.out, entry.expected);
    if (!existsSync(tapePath) || !existsSync(expectedPath)) {
      failures += 1;
      console.log(`FAIL ${entry.id} missing ${tapePath} or ${expectedPath}`);
      continue;
    }
    const tape = readFileSync(tapePath);
    if (sha256(tape) !== entry.tape_sha256) {
      failures += 1;
      console.log(`FAIL ${entry.id} tape sha256 differs`);
      continue;
    }
    const expected = JSON.parse(readFileSync(expectedPath, "utf8")) as Expected;
    const problems: string[] = [];
    for (const checkpoint of expected.checkpoints) {
      checkpointCount += 1;
      const cells = normalizeCells(replayCells(args.bin, tapePath, checkpoint.frame, join(args.scratch, "check")), expected.substitutions);
      if (stableJson(cells) !== stableJson(checkpoint.cells)) {
        problems.push(`checkpoint ${checkpoint.name} differs from expected\n${diffSummary(cells, checkpoint.cells)}`);
        break;
      }
    }
    if (problems.length === 0) {
      const finalCells = normalizeCells(replayCells(args.bin, tapePath, undefined, join(args.scratch, "check")), expected.substitutions);
      if (stableJson(finalCells) !== stableJson(expected.final.cells)) {
        problems.push(`final screen differs from expected\n${diffSummary(finalCells, expected.final.cells)}`);
      }
    }
    if (problems.length > 0) {
      failures += 1;
      console.log(`FAIL ${entry.id} [${entry.row}]\n${problems.join("\n")}`);
    } else {
      console.log(`ok   ${entry.id} [${entry.row}] ${expected.checkpoints.length} checkpoints`);
    }
  }
  console.log(`\n${selected.length} cases, ${checkpointCount} checkpoints, ${failures} failed`);
  return failures === 0 ? 0 : 1;
}

const VALUE_FLAGS = new Set(["--only", "--attempts", "--out", "--reference", "--manifest", "--scratch", "--fx"]);
const COMMAND_FLAGS = new Set(["--record", "--check", "--list", "-h", "--help"]);

function usageError(message: string): number {
  console.error(`capture: ${message}`);
  console.error(USAGE);
  return 2;
}

function validateArgs(argv: readonly string[]): string | undefined {
  for (let index = 0; index < argv.length; index += 1) {
    const arg = argv[index]!;
    if (VALUE_FLAGS.has(arg)) {
      if (index + 1 >= argv.length) return `${arg} needs a value`;
      index += 1;
      continue;
    }
    if (COMMAND_FLAGS.has(arg)) continue;
    return `unknown option ${arg}`;
  }
  return undefined;
}

async function main(): Promise<number> {
  const argv = process.argv.slice(2);
  if (argv.length === 0 || argv.includes("-h") || argv.includes("--help")) {
    process.stdout.write(USAGE);
    return 0;
  }
  const problem = validateArgs(argv);
  if (problem !== undefined) return usageError(problem);
  const only = argValue("--only")?.split(",").filter(Boolean);
  const out = resolve(argValue("--out") ?? argValue("--reference") ?? argValue("--manifest") ?? DEFAULT_OUT);
  const scratch = resolve(argValue("--scratch") ?? DEFAULT_SCRATCH);
  const bin = resolve(argValue("--fx") ?? process.env.FX_BIN ?? FX_BIN_DEFAULT);
  if (process.argv.includes("--list")) {
    for (const entry of cases) console.log(`${entry.id.padEnd(42)} ${entry.row}  ${entry.cols}x${entry.rows}  ${entry.title}`);
    return 0;
  }
  if (process.argv.includes("--record")) {
    const attempts = Number(argValue("--attempts") ?? "2");
    return await record({ only, attempts, out, scratch, bin });
  }
  if (process.argv.includes("--check")) return check({ only, out, scratch, bin });
  return usageError("choose --record, --check or --list");
}

installSignalHandlers();
const status = await main();
process.exit(status);
