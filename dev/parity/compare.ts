// Unattended differential comparison of XFX's interactive TUI against the
// frozen FX 0.0.21 reference capture (XFX-2 roadmap item 3, and item 4's
// command shape).
//
//   bun dev/parity/compare.ts --check [--only ID,ID]
//   bun dev/parity/compare.ts --list
//   bun dev/parity/compare.ts --self-test
//   bun dev/parity/compare.ts --negate-cell
//   bun dev/parity/compare.ts --negate-permission
//   bun dev/parity/compare.ts --check --xfx /path/to/installed/xfx --accepted dev/parity/accepted.json
//
// `--check` replays every case in dev/parity/cases.ts against the real XFX TUI
// (the pinned debug runtime pair + src/main.xsh) with the same scripted model
// streams and keystrokes the FX capture used, records XFX's terminal output as
// an FXTP tape, decodes every checkpoint with `fx replay --cells` (the same
// terminal engine as the frozen expectations), normalizes both sides with the
// capture's documented normalizations, and compares the full cell grids
// (text, styled runs, cursor, terminal modes) plus workspace effects, session
// history and restored terminal state. It exits non-zero on any difference,
// missing case or timeout and names the fixture, first differing checkpoint,
// first differing cell and the replay commands for both tapes.
//
// The negative controls (`--negate-cell`, `--negate-permission`, also run by
// `--check`) mutate one expected cell and one expected permission outcome on
// the passing frozen-reference baseline (frozen FX tape replayed through the
// same comparator) and fail unless the mutation is detected.
import { Buffer } from "node:buffer";
import { spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readdirSync, readFileSync, realpathSync, rmSync, statSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { dirname, join, relative, resolve } from "node:path";
import { cases, preSessionTurns, preSessionWait, type CaseDef, type PreSessionOptions, type SetupContext } from "./cases";
import { makeRun, type Run } from "./driver";
import type { CellRun, Cells, CellsLine, Substitution } from "./expect";
import { normalizeCells, replayCells } from "./expect";
import { copyV1Fixture } from "./fixtures";
import { Reply } from "./gateway";
import {
  XfxLaunchError,
  XfxSession,
  XfxTimeoutError,
  XfxWaitError,
  defaultXfxRuntime,
  stopAllXfxSessions,
  normalizeXfxCells,
  observeXfx,
  xfxIds,
  xfxSessionSummaries,
  xfxSubstitutions,
  type XfxRuntime,
} from "./xfx_driver";

const REPO_ROOT = resolve(import.meta.dirname, "..", "..");
const OUT_DEFAULT = join(REPO_ROOT, "tests", "fx-parity");
const SCRATCH_DEFAULT = join(REPO_ROOT, ".work", "tmp", "xfx-compare");
const FX_BIN_DEFAULT = join(homedir(), ".local", "bin", "fx");

const USAGE = `usage: bun dev/parity/compare.ts <command> [options]

Compare the real XFX interactive TUI against the frozen FX 0.0.21 reference
capture for XFX-2 (see docs/xfx2-parity-compare.md).

Commands:
  --check                 run every case (or --only), compare all checkpoints,
                          effects, sessions and terminal state, run the
                          negative controls, write the JSON report and print
                          the human summary; exits non-zero on any difference,
                          missing case, timeout or undetected control
  --list                  print every case id, row, size, FX args and XFX args
  --self-test             run the negative controls (cell and permission) and
                          exit 0 only when both are detected
  --negate-cell           mutate one expected cell on the passing reference
                          baseline; exit 0 only when the comparator detects it
  --negate-permission     mutate one expected permission outcome (expect a
                          denial where an approval ran); exit 0 only when
                          detected

Options:
  --only ID,ID            run only the named case ids
  --wait-ms N             wait timeout for XFX text/state waits (default 4000)
  --out DIR               frozen reference directory (default tests/fx-parity, the macOS arm64 capture)
  --reference DIR         alias of --out; name the Linux capture, e.g. tests/fx-parity-linux-x86_64
  --manifest DIR          alias of --out
  --scratch DIR           disposable run/scratch directory (default .work/tmp/xfx-compare)
  --report PATH           JSON report path (default <scratch>/report.json)
  --fx PATH               FX binary for \`fx replay --cells\` (default ~/.local/bin/fx, or FX_BIN)
  --xfx PATH              launch the packaged launcher (extracted release archive's \`xfx\`)
                          instead of the source tree; the archive's own bin/xsh, src/ and
                          modules/ are used (default: source tree, or XFX_BIN)
  --accepted PATH         accepted-differences manifest; a diff whose checkpoint and
                          expected/actual line match an entry verbatim is reported
                          ACCEPTED, any other diff fails, and an unused applicable
                          entry fails
  --splits-only           run only the input-chunking split subset and exit
  --no-splits             skip the input-chunking split check
  -h, --help              print this help

Interruption:
  Ctrl-C or SIGTERM closes every live XFX tmux server and gateway, leaves the
  last flushed tapes in the disposable run directories, and dies by the signal
  (the shell sees 130/143). Re-running --check starts clean.

Environment:
  FX_BIN                  FX binary (overridden by --fx)
  FX_SOURCE               FX source checkout for the v1 session fixtures (default ~/repos/laputa-systems/fx)
  XFX_BIN                 packaged launcher path (overridden by --xfx); when set, the
                          source-tree runtime variables are unused
  XFX_XSH_BIN             XSH runtime binary (default .work/tmp/xsh/target/debug/xsh)
  XFX_MAIN                XFX entry script (default src/main.xsh)
  XFX_MODULES             XSH module cache (default .work/tmp/x3-modules-cache/buildlib-xsh/buildlib-96b70297...)
  TMUX_BIN                tmux binary (default found on PATH)
`;

// --- documented XFX wait/key adaptations -------------------------------------
//
// FX expectations whose behaviour XFX documents under different words. Every
// entry is a text XFX produces today and docs/xfx2-full-access.md or the TUI
// help names; anything not listed here has no documented XFX equivalent and
// stays a recorded MISSING feature when its wait times out.
// --- documented XFX wait/key adaptations -------------------------------------
//
// FX expectations whose behaviour XFX documents under different words. Every
// entry is a text XFX produces today and docs/xfx2-full-access.md or the TUI
// help names; anything not listed here has no documented XFX equivalent and
// stays a recorded MISSING feature when its wait times out.
//
// No wait or key overrides remain: XFX renders FX's own words and takes FX's
// own keys for every case (the statusline mode switches, the cancelled row, the
// approval panel answered by 1-3).
const WAIT_OVERRIDES: Record<string, Record<string, string>> = {};

// FX keystrokes whose documented XFX equivalent is a different key: none.
const KEY_OVERRIDES: Record<string, Record<string, string>> = {};

/// Cases whose input steps are replayed under different chunk boundaries to
/// prove XFX's decoded screens do not depend on how input is split.
const SPLIT_CASES = ["C01-compose-wrap-edit-multiline", "C02-bracketed-paste", "M06-shift-tab-mode-cycle"];

type Area =
  | "startup/idle"
  | "slash picker"
  | "help"
  | "overlays"
  | "statusline/modes"
  | "mode switching"
  | "auto classifier"
  | "composer"
  | "history"
  | "editor"
  | "markdown"
  | "tool calls"
  | "tool errors"
  | "approvals"
  | "questions"
  | "streaming"
  | "provider error"
  | "retry"
  | "steer"
  | "cancel"
  | "resize/reflow"
  | "resume/compact/fork/new"
  | "quit/terminal restore"
  | "session fixtures";

function areaOf(id: string): Area {
  if (id.startsWith("G01") || id.startsWith("G02")) return "startup/idle";
  if (id.startsWith("G03")) return "slash picker";
  if (id.startsWith("G04")) return "help";
  if (id.startsWith("G05") || id.startsWith("G06") || id.startsWith("G07") || id.startsWith("G08") || id.startsWith("G09") || id.startsWith("G10") || id.startsWith("G11") || id.startsWith("G12") || id.startsWith("F07"))
    return "overlays";
  if (id.startsWith("M01") || id.startsWith("M02") || id.startsWith("M03") || id.startsWith("M04")) return "statusline/modes";
  if (id.startsWith("M05") || id.startsWith("M06")) return "mode switching";
  if (id.startsWith("M07")) return "auto classifier";
  if (id.startsWith("C01") || id.startsWith("C02")) return "composer";
  if (id.startsWith("C03")) return "history";
  if (id.startsWith("C04")) return "editor";
  if (id.startsWith("S01")) return "markdown";
  if (id.startsWith("S02")) return "tool calls";
  if (id.startsWith("S03")) return "tool errors";
  if (id.startsWith("S04") || id.startsWith("S12")) return "approvals";
  if (id.startsWith("S05") || id.startsWith("S10") || id.startsWith("S11")) return "questions";
  if (id.startsWith("S06")) return "streaming";
  if (id.startsWith("S07")) return "provider error";
  if (id.startsWith("S08")) return "retry";
  if (id.startsWith("T01")) return "steer";
  if (id.startsWith("T02") || id.startsWith("T03")) return "cancel";
  if (id.startsWith("T04") || id.startsWith("T10")) return "resize/reflow";
  if (id.startsWith("T05") || id.startsWith("T06") || id.startsWith("T07") || id.startsWith("T08") || id.startsWith("T09") || id.startsWith("T12") || id.startsWith("T13"))
    return "resume/compact/fork/new";
  if (id.startsWith("T11")) return "quit/terminal restore";
  if (id.startsWith("F0")) return "session fixtures";
  return "overlays";
}

// --- launch-mode pairing (docs/roadmap.md) -----------------------------------
//
// "Compare default XFX with FX in full-access mode to account for the requested
// default." XFX's bare launch defaults to full access; FX's bare launch defaults
// to auto. FX-only launch flags with no XFX equivalent (`-c` continue, `-r <FX
// session id>`) make the case a recorded MISSING feature.
type Pairing = {
  fx_args: string[];
  xfx_args: string[];
  mode: "ask" | "auto" | "full-access";
  rule: string;
  unsupported?: { flag: string; reason: string };
};

function pairingOf(def: CaseDef): Pairing {
  const fxArgs = def.args ?? [];
  for (let index = 0; index < fxArgs.length; index += 1) {
    const arg = fxArgs[index]!;
    if (arg === "-c" || arg === "--continue") {
      return {
        fx_args: fxArgs,
        xfx_args: ["--continue", "--auto"],
        mode: "auto",
        rule: "XFX --continue <-> FX -c (continue the workspace's remembered or latest committed session)",
      };
    }
    if (arg === "-r" || arg === "--resume") {
      const value = fxArgs[index + 1] ?? "";
      return {
        fx_args: fxArgs,
        xfx_args: ["--resume", value, "--auto"],
        mode: "auto",
        rule: "XFX --resume <id> <-> FX -r <id> (XFX reads FX v1 fixtures and imports them into its own journal)",
      };
    }
  }
  const xfxArgs: string[] = [];
  let mode: "ask" | "auto" | "full-access" = "auto";
  let rule = "FX default (auto) <-> XFX --auto";
  for (let index = 0; index < fxArgs.length; index += 1) {
    const arg = fxArgs[index]!;
    if (arg === "--full-access") {
      // XFX's bare launch is the full-access default: the requested default is
      // compared against FX's --full-access.
      rule = "XFX bare default (full access) <-> FX --full-access";
      mode = "full-access";
      continue;
    }
    if (arg === "--yolo") {
      xfxArgs.push("--yolo");
      mode = "full-access";
      rule = "XFX --yolo <-> FX --yolo";
      continue;
    }
    if (arg === "--ask") {
      xfxArgs.push("--ask");
      mode = "ask";
      rule = "XFX --ask <-> FX --ask";
      continue;
    }
    if (arg === "--auto") {
      xfxArgs.push("--auto");
      mode = "auto";
      rule = "XFX --auto <-> FX --auto";
      continue;
    }
    if (arg === "--permission-mode") {
      const value = fxArgs[index + 1] ?? "";
      index += 1;
      if (value === "full-access") {
        rule = "XFX bare default (full access) <-> FX --permission-mode full-access";
        mode = "full-access";
      } else if (value === "ask") {
        xfxArgs.push("--ask");
        mode = "ask";
        rule = "XFX --ask <-> FX --permission-mode ask";
      } else {
        xfxArgs.push("--auto");
        mode = "auto";
        rule = "XFX --auto <-> FX --permission-mode auto";
      }
      continue;
    }
    // Any other FX flag has no mapping; pass it through so XFX's own option
    // parser reports it (the launch error becomes a MISSING report).
    xfxArgs.push(arg);
  }
  if (!fxArgs.some((arg) => arg === "--ask" || arg === "--auto" || arg === "--full-access" || arg === "--yolo" || arg === "--permission-mode")) {
    xfxArgs.push("--auto");
    mode = "auto";
    rule = "FX default (auto) <-> XFX --auto";
  }
  return { fx_args: fxArgs, xfx_args: xfxArgs, mode, rule };
}

// --- reference expectations --------------------------------------------------

type ExpectedCheckpoint = { name: string; frame: number; cells: Cells };
type Expected = {
  schema: string;
  id: string;
  row: string;
  title: string;
  tape_sha256: string;
  checkpoints: ExpectedCheckpoint[];
  final: { frame_count: number; cells: Cells };
  terminal: { exit_status: number | null; restored_modes: Record<string, string> | null };
  effects: Record<string, { sha256: string; content: string }>;
  sessions: Array<{ id: string; records: number; kinds: Record<string, number> }>;
  substitutions: Substitution[];
};

type ManifestCase = {
  id: string;
  row: string;
  title: string;
  cols: number;
  rows: number;
  args: string[];
  tape: string;
  expected: string;
  tape_sha256: string;
  expected_sha256: string;
};
type Manifest = {
  schema: string;
  fx: { path: string; sha256: string; version: string; build_revision?: string | null };
  host?: { platform: string; arch: string; tmux: string };
  cases: ManifestCase[];
};

function sha256(data: Buffer | string): string {
  return createHash("sha256").update(data).digest("hex");
}

// --- cell comparison ---------------------------------------------------------

type CellDiff = {
  kind: "size" | "cells" | "cursor" | "modes";
  line?: number;
  col?: number;
  got?: string;
  want?: string;
  got_line?: string;
  want_line?: string;
  got_style?: string;
  want_style?: string;
};
type LineDiff = {
  kind: "text" | "style";
  line: number;
  col: number;
  want: string;
  got: string;
  want_line: string;
  got_line: string;
};
type CellModesDiff = { got: Record<string, boolean>; want: Record<string, boolean>; differing: string[] };
type CellCompare = {
  equal: boolean;
  first: CellDiff | null;
  /// Every differing line on the screen (first differing cell per line), for
  /// classifying accepted differences against their exact line text.
  line_diffs: LineDiff[];
  diffs: {
    size?: { got: { cols: number; rows: number }; want: { cols: number; rows: number } };
    modes?: CellModesDiff;
    cursor?: { got: Cells["cursor"]; want: Cells["cursor"] };
    cells?: { line: number; col: number; changed_lines: number };
  };
};

function styleKey(run: CellRun | undefined): string {
  if (run === undefined) return "";
  const parts: string[] = [];
  if (run.fg !== undefined) parts.push(`fg=${run.fg}`);
  if (run.bg !== undefined) parts.push(`bg=${run.bg}`);
  for (const flag of ["bold", "faint", "italic", "underline", "inverse", "strikethrough"] as const) {
    if (run[flag] === true) parts.push(flag);
  }
  if (run.link !== undefined) parts.push(`link=${run.link}`);
  return parts.join(",");
}

/// Style key for every cell column of one line.
function cellStyles(line: CellsLine, cols: number): string[] {
  const out: string[] = new Array(cols).fill("");
  for (const run of line.runs) {
    const key = styleKey(run);
    if (key === "") continue;
    for (let col = Math.max(0, run.col); col < run.col + run.width && col < cols; col += 1) out[col] = key;
  }
  return out;
}

function cellWidth(char: string): number {
  const code = char.codePointAt(0) ?? 0;
  return (code >= 0x1100 && code <= 0x115f) ||
    (code >= 0x2e80 && code <= 0xa4cf) ||
    (code >= 0xac00 && code <= 0xd7a3) ||
    (code >= 0xf900 && code <= 0xfaff) ||
    (code >= 0xfe30 && code <= 0xfe4f) ||
    (code >= 0xff00 && code <= 0xff60) ||
    (code >= 0xffe0 && code <= 0xffe6) ||
    (code >= 0x1f300 && code <= 0x1faff) ||
    (code >= 0x20000 && code <= 0x3fffd)
    ? 2
    : 1;
}

/// The first column at which two line texts differ, counting display cells.
function firstTextDiff(want: string, got: string): { col: number; want: string; got: string } | null {
  if (want === got) return null;
  const a = Array.from(want);
  const b = Array.from(got);
  let col = 0;
  const length = Math.max(a.length, b.length);
  for (let i = 0; i < length; i += 1) {
    const ca = a[i];
    const cb = b[i];
    if (ca !== cb) return { col, want: ca ?? "<eol>", got: cb ?? "<eol>" };
    col += cellWidth(ca!);
  }
  return null;
}

function firstStyleDiff(want: string[], got: string[]): number | null {
  const length = Math.max(want.length, got.length);
  for (let col = 0; col < length; col += 1) {
    if ((want[col] ?? "") !== (got[col] ?? "")) return col;
  }
  return null;
}

function compareCells(want: Cells, got: Cells): CellCompare {
  const diffs: CellCompare["diffs"] = {};
  if (want.cols !== got.cols || want.rows !== got.rows) {
    diffs.size = { got: { cols: got.cols, rows: got.rows }, want: { cols: want.cols, rows: want.rows } };
  }
  const modeKeys = [...new Set([...Object.keys(want.modes), ...Object.keys(got.modes)])].sort();
  const differingModes = modeKeys.filter(
    (key) => (want.modes as Record<string, boolean>)[key] !== (got.modes as Record<string, boolean>)[key],
  );
  if (differingModes.length > 0) diffs.modes = { got: got.modes, want: want.modes, differing: differingModes };
  if (want.cursor.row !== got.cursor.row || want.cursor.col !== got.cursor.col || want.cursor.visible !== got.cursor.visible) {
    diffs.cursor = { got: got.cursor, want: want.cursor };
  }
  const rows = Math.max(want.rows, got.rows, want.lines.length, got.lines.length);
  const cols = Math.max(want.cols, got.cols);
  let changedLines = 0;
  let firstCell: CellDiff | null = null;
  const lineDiffs: LineDiff[] = [];
  for (let row = 0; row < rows; row += 1) {
    const wantLine = want.lines[row] ?? { text: "", runs: [] };
    const gotLine = got.lines[row] ?? { text: "", runs: [] };
    const wantStyles = cellStyles(wantLine, cols);
    const gotStyles = cellStyles(gotLine, cols);
    const textDiff = firstTextDiff(wantLine.text, gotLine.text);
    const styleDiff = firstStyleDiff(wantStyles, gotStyles);
    if (textDiff === null && styleDiff === null) continue;
    changedLines += 1;
    const col = textDiff !== null && (styleDiff === null || textDiff.col <= styleDiff) ? textDiff.col : styleDiff!;
    const wantChar = textDiff !== null && textDiff.col === col ? textDiff.want : "<same>";
    const gotChar = textDiff !== null && textDiff.col === col ? textDiff.got : "<same>";
    lineDiffs.push({
      kind: textDiff !== null ? "text" : "style",
      line: row,
      col,
      want: wantChar,
      got: gotChar,
      want_line: wantLine.text,
      got_line: gotLine.text,
    });
    if (firstCell === null) {
      firstCell = {
        kind: "cells",
        line: row,
        col,
        want: wantChar,
        got: gotChar,
        want_line: wantLine.text.length > 160 ? `${wantLine.text.slice(0, 157)}...` : wantLine.text,
        got_line: gotLine.text.length > 160 ? `${gotLine.text.slice(0, 157)}...` : gotLine.text,
        want_style: wantStyles[col] ?? "",
        got_style: gotStyles[col] ?? "",
      };
    }
  }
  if (changedLines > 0) diffs.cells = { line: firstCell!.line!, col: firstCell!.col!, changed_lines: changedLines };
  const equal =
    diffs.size === undefined && diffs.modes === undefined && diffs.cursor === undefined && changedLines === 0;
  const first: CellDiff | null = !equal
    ? diffs.size !== undefined
      ? { kind: "size", got: `${got.cols}x${got.rows}`, want: `${want.cols}x${want.rows}` }
      : firstCell ?? (diffs.cursor !== undefined ? { kind: "cursor", ...diffs.cursor } : { kind: "modes" })
    : null;
  return { equal, first, line_diffs: lineDiffs, diffs };
}

// --- side effects ------------------------------------------------------------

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

type EffectsCompare = {
  equal: boolean;
  diffs: Array<{ kind: "missing" | "unexpected" | "content"; path: string; detail: string }>;
  want: Array<{ path: string; sha256: string; bytes: number }>;
  got: Array<{ path: string; sha256: string; bytes: number }>;
};

function compareEffects(
  want: Record<string, { sha256: string; content: string }>,
  got: Record<string, { sha256: string; content: string }>,
): EffectsCompare {
  const diffs: EffectsCompare["diffs"] = [];
  for (const path of Object.keys(want).sort()) {
    const expected = want[path]!;
    const actual = got[path];
    if (actual === undefined) {
      diffs.push({ kind: "missing", path, detail: `expected file present (${expected.sha256.slice(0, 12)}…) but the workspace does not contain it` });
      continue;
    }
    if (actual.sha256 !== expected.sha256) {
      const a = expected.content.split("\n");
      const b = actual.content.split("\n");
      let line = 0;
      while (line < Math.max(a.length, b.length) && a[line] === b[line]) line += 1;
      diffs.push({
        kind: "content",
        path,
        detail: `content differs at line ${line + 1}: ${JSON.stringify(a[line] ?? "<eof>")} vs ${JSON.stringify(b[line] ?? "<eof>")}`,
      });
    }
  }
  for (const path of Object.keys(got).sort()) {
    if (want[path] === undefined) {
      diffs.push({ kind: "unexpected", path, detail: `file created (${got[path]!.sha256.slice(0, 12)}…) but the FX reference did not create it` });
    }
  }
  const summarize = (map: Record<string, { sha256: string; content: string }>) =>
    Object.keys(map)
      .sort()
      .map((path) => ({ path, sha256: map[path]!.sha256, bytes: Buffer.byteLength(map[path]!.content) }));
  return { equal: diffs.length === 0, diffs, want: summarize(want), got: summarize(got) };
}

// --- sessions and terminal ---------------------------------------------------

type SessionCompare = {
  equal: boolean;
  fx: Array<{ records: number; kinds: Record<string, number> }>;
  xfx: Array<{ id: string; records: number; kinds: Record<string, number>; committed: boolean }>;
  detail: string;
};

function compareSessions(expected: Expected["sessions"], actual: ReturnType<typeof xfxSessionSummaries>): SessionCompare {
  const committedExpected = expected.filter((entry) => (entry.kinds.turn_committed ?? 0) > 0).length;
  const committedActual = actual.filter((entry) => entry.committed).length;
  const equal = expected.length === actual.length && committedExpected === committedActual;
  const detail = equal
    ? `${actual.length} session(s), ${committedActual} with a committed turn; record formats differ by design (FX item log vs XFX journal v1) and are not compared record-for-record`
    : `session count/turn mismatch: FX expected ${expected.length} session(s) (${committedExpected} committed), XFX created ${actual.length} (${committedActual} committed)`;
  return {
    equal,
    fx: expected.map((entry) => ({ records: entry.records, kinds: entry.kinds })),
    xfx: actual,
    detail,
  };
}

type TerminalCompare = {
  equal: boolean;
  exit_status: { want: number | null; got: number | null };
  restored_modes: { want: Record<string, string> | null; got: Record<string, string> | null };
  detail: string;
};

function compareTerminal(want: Expected["terminal"], got: { exitStatus?: number; restoredModes?: Record<string, string> }): TerminalCompare {
  const gotExit = got.exitStatus ?? null;
  const gotModes = got.restoredModes ?? null;
  const exitEqual = want.exit_status === gotExit;
  let modesEqual = true;
  if (want.restored_modes !== null || gotModes !== null) {
    modesEqual = JSON.stringify(want.restored_modes) === JSON.stringify(gotModes);
  }
  const equal = exitEqual && modesEqual;
  const bits: string[] = [];
  if (!exitEqual) bits.push(`exit status want ${want.exit_status} got ${gotExit}`);
  if (!modesEqual) bits.push(`restored modes differ`);
  return {
    equal,
    exit_status: { want: want.exit_status, got: gotExit },
    restored_modes: { want: want.restored_modes, got: gotModes },
    detail: equal ? "exit status and restored terminal modes match" : bits.join("; "),
  };
}

// --- case execution ----------------------------------------------------------

type CheckpointResult = {
  name: string;
  frame: number | null;
  status: "PASS" | "ACCEPTED" | "DIFF" | "SKIPPED";
  first_diff: CellDiff | null;
  diffs: CellCompare["diffs"] | null;
  line_diffs: LineDiff[] | null;
  xfx_sha256: string | null;
};

type MissingInfo = { kind: "launch" | "wait" | "tool" | "classifier" | "launch-flag"; expected?: string; mapped?: string; detail: string; screen_excerpt?: string };

type CaseResult = {
  id: string;
  row: string;
  title: string;
  area: Area;
  status: "PASS" | "ACCEPTED" | "DIFF" | "MISSING" | "TIMEOUT" | "ERROR";
  pairing: Pairing;
  checkpoints: CheckpointResult[];
  first_diff: {
    checkpoint: string;
    kind: string;
    line?: number;
    col?: number;
    got?: string;
    want?: string;
    got_line?: string;
    want_line?: string;
    region: string;
  } | null;
  final_screen: {
    status: "PASS" | "ACCEPTED" | "DIFF" | "SKIPPED";
    first_diff: CellDiff | null;
    diffs: CellCompare["diffs"] | null;
    line_diffs: LineDiff[] | null;
  } | null;
  /// Differences classified against the accepted-differences manifest: matched
  /// entries are the reported, justified differences; anything else is a diff.
  accepted: Array<{ checkpoint: string; line: number; col: number; want_line: string; got_line: string; field: string | null; reason: string }> | null;
  unaccepted: Array<{ checkpoint: string; line: number; col: number; kind: string; want_line: string; got_line: string }> | null;
  effects: EffectsCompare | null;
  sessions: SessionCompare | null;
  tool_calls: Array<{ tool: string | null; committed: boolean; arguments_text: string | null; result_status: string | null; result_text: string | null }>;
  observe_used: boolean;
  terminal: TerminalCompare | null;
  missing: MissingInfo | null;
  error: string | null;
  replay: {
    xfx_tape: string | null;
    fx_tape: string;
    checkpoint_frame: number | null;
    xfx_checkpoint_frame: number | null;
    xfx_replay: string | null;
    fx_replay: string;
    xfx_full_replay: string | null;
  };
  screen_text: string | null;
  duration_ms: number;
};

function screenRegion(diff: CellDiff, rows: number): string {
  if (diff.kind === "modes") return "terminal modes";
  if (diff.kind === "cursor") return "cursor";
  if (diff.kind === "size") return "terminal size";
  if (diff.line !== undefined) {
    if (diff.line >= rows - 1) return "footer/statusline";
    if (diff.line >= rows - 3) return "composer/footer area";
    return "screen body";
  }
  return "screen";
}

function replayCommands(id: string, fxBin: string, scratch: string, fxTape: string, xfxTape: string | null, fxFrame: number | null, xfxFrame: number | null) {
  const python = `python3 dev/parity/fxtape.py slice`;
  const fxCut = join(scratch, "cuts", `${id}-fx-${fxFrame ?? "final"}.fxtape`);
  const fxReplay =
    fxFrame === null
      ? `${fxBin} replay ${fxTape} --cells`
      : `${python} ${fxTape} ${fxFrame} -o ${fxCut} && ${fxBin} replay ${fxCut} --cells`;
  const xfxReplay =
    xfxTape === null
      ? null
      : xfxFrame === null
        ? `${fxBin} replay ${xfxTape} --cells`
        : `${python} ${xfxTape} ${xfxFrame} -o ${join(scratch, "cuts", `${id}-xfx-${xfxFrame}.fxtape`)} && ${fxBin} replay ${join(scratch, "cuts", `${id}-xfx-${xfxFrame}.fxtape`)} --cells`;
  return { fx_replay: fxReplay, xfx_replay: xfxReplay, xfx_full_replay: xfxTape === null ? null : `${fxBin} replay ${xfxTape} --cells` };
}

function makePreSession(
  run: Run,
  runtime: XfxRuntime,
  cols: number,
  rows: number,
  waitMs: number,
  scratch: string,
) {
  let count = 0;
  return async (opts: PreSessionOptions): Promise<void> => {
    const tapePath = join(run.root, `pre-${++count}.fxtape`);
    // A seed that runs tools passes `--full-access` to FX; XFX's bare launch is
    // its full-access default, otherwise the seed runs in auto like FX's default.
    const full = (opts.args ?? []).includes("--full-access");
    const session = await XfxSession.start({
      run,
      runtime,
      cols: opts.cols ?? cols,
      rows: opts.rows ?? rows,
      xfxArgs: full ? [] : ["--auto"],
      mode: full ? "full-access" : "auto",
      env: opts.env ?? {},
      tapePath,
      waitTimeoutMs: waitMs,
      // Like runCase, `--wait-ms` raises the launch readiness wait for a loaded host.
      readyTimeoutMs: Math.max(15_000, waitMs),
    });
    try {
      for (const turn of preSessionTurns(opts)) {
        for (const parts of turn.replies) session.gateway.queue(new Reply(parts));
        await session.submit(turn.prompt);
        await session.waitForText(preSessionWait(turn), Math.max(waitMs, 8000));
        await session.settle(300);
      }
      await session.exit();
    } finally {
      session.close();
    }
  };
}

type RunOptions = {
  runtime: XfxRuntime;
  fxBin: string;
  out: string;
  scratch: string;
  only?: string[];
  waitMs: number;
  /// Normalized checkpoint screens of the main whole-chunking run, filled for
  /// the split-check cases.
  collect?: Map<string, Cells>;
};

async function runCase(def: CaseDef, expected: Expected, manifestCase: ManifestCase, opts: RunOptions): Promise<CaseResult> {
  const started = Date.now();
  const pairing = pairingOf(def);
  const fxTape = resolve(opts.out, manifestCase.tape);
  const area = areaOf(def.id);
  const base: CaseResult = {
    id: def.id,
    row: def.row,
    title: def.title,
    area,
    status: "PASS",
    pairing,
    checkpoints: expected.checkpoints.map((checkpoint) => ({ name: checkpoint.name, frame: null, status: "SKIPPED", first_diff: null, diffs: null, line_diffs: null, xfx_sha256: null })),
    first_diff: null,
    final_screen: null,
    accepted: null,
    unaccepted: null,
    effects: null,
    sessions: null,
    tool_calls: [],
    observe_used: false,
    terminal: null,
    missing: null,
    error: null,
    replay: {
      xfx_tape: null,
      fx_tape: fxTape,
      checkpoint_frame: expected.checkpoints[0]?.frame ?? null,
      xfx_checkpoint_frame: null,
      xfx_replay: null,
      fx_replay: replayCommands(def.id, opts.fxBin, opts.scratch, fxTape, null, expected.checkpoints[0]?.frame ?? null, null).fx_replay,
      xfx_full_replay: null,
    },
    screen_text: null,
    duration_ms: 0,
  };
  if (pairing.unsupported !== undefined) {
    base.status = "MISSING";
    base.missing = { kind: "launch-flag", detail: pairing.unsupported.reason };
    base.duration_ms = Date.now() - started;
    return base;
  }

  const runBase = join(opts.scratch, "runs", def.id);
  rmSync(runBase, { recursive: true, force: true });
  mkdirSync(runBase, { recursive: true });
  const run = makeRun(runBase, def.id, 1);
  const writeFile = (rel: string, content: string): void => {
    const target = join(run.workspace, rel);
    mkdirSync(dirname(target), { recursive: true });
    writeFileSync(target, content);
  };
  const setupEnv: Record<string, string> = {};
  let session: XfxSession | null = null;
  let setupError: string | null = null;
  try {
    const setupCtx: SetupContext = {
      run,
      writeFile,
      env: setupEnv,
      copyFixture: (kind, count) => copyV1Fixture(run, kind, count ?? 1),
      preSession: makePreSession(run, opts.runtime, def.cols, def.rows, opts.waitMs, opts.scratch),
    };
    await def.setup?.(setupCtx);
  } catch (error) {
    setupError = error instanceof Error ? (error.stack ?? error.message) : String(error);
  }

  let failure: { status: "MISSING" | "TIMEOUT" | "ERROR"; info: MissingInfo | null; error: string | null } | null = null;
  let completed = false;
  if (setupError !== null) {
    failure = { status: "ERROR", info: null, error: `setup failed: ${setupError}` };
  } else {
    try {
      session = await XfxSession.start({
        run,
        runtime: opts.runtime,
        cols: def.cols,
        rows: def.rows,
        xfxArgs: pairing.xfx_args,
        mode: pairing.mode,
        env: { ...setupEnv },
        waitOverrides: WAIT_OVERRIDES[def.id] ?? {},
        keyOverrides: KEY_OVERRIDES[def.id] ?? {},
        waitTimeoutMs: opts.waitMs,
        // A loaded host can take longer than the default 15 s to paint the first frame;
        // `--wait-ms` raises the launch readiness wait with the text waits.
        readyTimeoutMs: Math.max(15_000, opts.waitMs),
        models: def.models,
        catalog: def.catalog,
        xfxProvider: def.xfxProvider,
      });
      const adapter = session as unknown as Parameters<CaseDef["run"]>[0]["s"];
      await def.run({ s: adapter, run, writeFile });
      completed = true;
    } catch (error) {
      if (error instanceof XfxLaunchError) {
        failure = {
          status: "MISSING",
          info: {
            kind: "launch",
            detail: error.exitStatus !== null ? `XFX exited ${error.exitStatus} at launch: ${error.stderrText.split("\n").slice(-1)[0] ?? ""}` : `XFX launch failed: ${error.message}`,
            screen_excerpt: error.pane.slice(0, 400),
          },
          error: null,
        };
      } else if (error instanceof XfxWaitError) {
        const excerpt = error.pane.split("\n").map((line) => line.replace(/\s+$/, "")).filter((line) => line.length > 0).slice(-8).join("\n");
        failure = {
          status: error.settled ? "MISSING" : "TIMEOUT",
          info: {
            kind: "wait",
            expected: typeof error.expected === "string" ? error.expected : String(error.expected),
            mapped: typeof error.mapped === "string" ? error.mapped : String(error.mapped),
            detail: error.settled
              ? `expected text never appeared on the settled XFX screen: ${JSON.stringify(typeof error.mapped === "string" ? error.mapped : String(error.mapped))}`
              : `XFX kept writing and never showed the expected text: ${JSON.stringify(typeof error.mapped === "string" ? error.mapped : String(error.mapped))}`,
            screen_excerpt: excerpt,
          },
          error: null,
        };
      } else if (error instanceof XfxTimeoutError) {
        failure = { status: "TIMEOUT", info: { kind: "wait", detail: error.message }, error: null };
      } else if (def.id === "M07-auto-classifier-shell" && session !== null && session.gateway.classifierCount() < 1) {
        // The case script's own check: XFX auto never sent the FX safety-review
        // classifier request because XFX has no classifier.
        failure = {
          status: "MISSING",
          info: { kind: "classifier", detail: "XFX auto mode sent no permission_decision safety-review request; XFX has no safety classifier (docs/xfx2-full-access.md Gaps)" },
          error: null,
        };
      } else {
        failure = { status: "ERROR", info: null, error: error instanceof Error ? (error.stack ?? error.message) : String(error) };
      }
    }
  }

  try {
    if (session !== null) {
      try {
        session.flush();
      } catch {
        // A dead pane leaves the last flushed tape.
      }
      const exited = session.exitedStatus();
      if (exited !== undefined && session.exitStatus === undefined) {
        session.exitStatus = exited;
        session.restoredModes = session.terminalModes();
      }
      const xfxTape = session.tapePath;
      base.replay.xfx_tape = xfxTape;
      base.screen_text = session.paneText().split("\n").map((line) => line.replace(/\s+$/, "")).join("\n").trimEnd();
      const ids = xfxIds(run);
      const subs = xfxSubstitutions(run, ids.ids, ids.shorts);
      const checkpointByName = new Map(expected.checkpoints.map((checkpoint) => [checkpoint.name, checkpoint]));
      for (const reached of session.checkpoints) {
        const want = checkpointByName.get(reached.name);
        if (want === undefined) {
          base.error = `checkpoint ${reached.name} has no frozen FX expectation`;
          continue;
        }
        const index = expected.checkpoints.findIndex((checkpoint) => checkpoint.name === reached.name);
        const raw = replayCells(opts.fxBin, xfxTape, reached.frame, join(opts.scratch, "replay"));
        const normalized = normalizeXfxCells(raw, subs);
        const compared = compareCells(want.cells, normalized);
        base.checkpoints[index] = {
          name: reached.name,
          frame: reached.frame,
          status: compared.equal ? "PASS" : "DIFF",
          first_diff: compared.first,
          diffs: compared.diffs,
          line_diffs: compared.line_diffs,
          xfx_sha256: sha256(JSON.stringify(normalized)),
        };
        opts.collect?.set(reached.name, normalized);
        if (!compared.equal && base.first_diff === null) {
          const first = compared.first!;
          base.first_diff = {
            checkpoint: reached.name,
            kind: first.kind,
            line: first.line,
            col: first.col,
            got: first.got,
            want: first.want,
            got_line: first.got_line,
            want_line: first.want_line,
            region: screenRegion(first, want.cells.rows),
          };
          base.replay.checkpoint_frame = want.frame;
          base.replay.xfx_checkpoint_frame = reached.frame;
        }
      }
      // The final whole-tape screen (after any exit).
      if (session.frames.length > 0) {
        const rawFinal = replayCells(opts.fxBin, xfxTape, undefined, join(opts.scratch, "replay"));
        const finalCells = normalizeXfxCells(rawFinal, subs);
        // FX's tape recorder stops before FX writes its shutdown ESC[?7h, so an exit case's
        // frozen final modes record autowrap: false while live FX restores autowrap (the
        // capture's own terminal.restored_modes.wrap_flag is "1"). Normalize that one flag.
        const wantFinal =
          expected.terminal.restored_modes?.wrap_flag === "1" && finalCells.modes.autowrap === true
            ? { ...expected.final.cells, modes: { ...expected.final.cells.modes, autowrap: true } }
            : expected.final.cells;
        const comparedFinal = compareCells(wantFinal, finalCells);
        base.final_screen = {
          status: comparedFinal.equal ? "PASS" : "DIFF",
          first_diff: comparedFinal.first,
          diffs: comparedFinal.diffs,
          line_diffs: comparedFinal.line_diffs,
        };
        if (!comparedFinal.equal && base.first_diff === null) {
          const first = comparedFinal.first!;
          base.first_diff = {
            checkpoint: "final",
            kind: first.kind,
            line: first.line,
            col: first.col,
            got: first.got,
            want: first.want,
            got_line: first.got_line,
            want_line: first.want_line,
            region: screenRegion(first, expected.final.cells.rows),
          };
          base.replay.checkpoint_frame = expected.final.frame_count;
          base.replay.xfx_checkpoint_frame = session.frames.length;
        }
      }
      base.terminal = compareTerminal(expected.terminal, { exitStatus: session.exitStatus, restoredModes: session.restoredModes });
    } else {
      base.terminal = compareTerminal(expected.terminal, {});
    }

    base.effects = compareEffects(expected.effects, workspaceEffects(run));
    const summaries = xfxSessionSummaries(run);
    base.sessions = compareSessions(expected.sessions, summaries);
    if (summaries.length > 0) {
      const doc = observeXfx(run, opts.runtime);
      base.observe_used = doc !== null;
      if (doc !== null) {
        const calls = Array.isArray(doc.tool_calls) ? (doc.tool_calls as Array<Record<string, unknown>>) : [];
        base.tool_calls = calls.map((call) => ({
          tool: typeof call.tool === "string" ? call.tool : null,
          committed: call.committed === true,
          arguments_text: typeof call.arguments_text === "string" ? call.arguments_text : null,
          result_status: typeof call.result_status === "string" ? call.result_status : null,
          result_text: typeof call.result_text === "string" ? call.result_text.slice(0, 200) : null,
        }));
      }
    }
    const commands = replayCommands(
      def.id,
      opts.fxBin,
      opts.scratch,
      fxTape,
      base.replay.xfx_tape,
      base.replay.checkpoint_frame,
      base.replay.xfx_checkpoint_frame,
    );
    base.replay.fx_replay = commands.fx_replay;
    base.replay.xfx_replay = commands.xfx_replay;
    base.replay.xfx_full_replay = commands.xfx_full_replay;

    const screenDiff = base.checkpoints.some((checkpoint) => checkpoint.status === "DIFF") || base.final_screen?.status === "DIFF";
    const sideDiff = base.effects?.equal === false || base.sessions?.equal === false || base.terminal?.equal === false;
    if (failure !== null) {
      base.status = failure.status;
      base.missing = failure.info;
      base.error = failure.error;
    } else if (screenDiff || sideDiff || base.error !== null) {
      base.status = "DIFF";
    } else if (!completed) {
      base.status = "ERROR";
      base.error = base.error ?? "case did not complete";
    } else {
      base.status = "PASS";
    }
  } finally {
    if (session !== null) session.close();
    base.duration_ms = Date.now() - started;
  }
  return base;
}

// --- reference baseline and negative controls --------------------------------

type BaselineOptions = { fxBin: string; scratch: string; out: string };

function loadBaseline(id: string, expected: Expected, manifestCase: ManifestCase, opts: BaselineOptions): { cells: Cells; effects: EffectsCompare; checkpoint: ExpectedCheckpoint } {
  const tape = join(opts.out, manifestCase.tape);
  const checkpoint = expected.checkpoints[0]!;
  const raw = replayCells(opts.fxBin, tape, checkpoint.frame, join(opts.scratch, "replay"));
  const normalized = normalizeCells(raw, expected.substitutions);
  return { cells: normalized, effects: compareEffects(expected.effects, expected.effects), checkpoint };
}

function mutateOneCell(cells: Cells): { mutated: Cells; line: number; col: number; from: string; to: string } {
  for (let row = 0; row < cells.lines.length; row += 1) {
    const line = cells.lines[row]!;
    const scalars = Array.from(line.text);
    let col = 0;
    for (let index = 0; index < scalars.length; index += 1) {
      const scalar = scalars[index]!;
      const code = scalar.codePointAt(0) ?? 0;
      if (code >= 0x21 && code <= 0x7e) {
        const replacement = scalar === "X" ? "Y" : "X";
        const newText = scalars.slice(0, index).join("") + replacement + scalars.slice(index + 1).join("");
        const lines = cells.lines.map((entry, entryIndex) => {
          if (entryIndex !== row) return entry;
          const runs = entry.runs.map((run) => {
            if (run.col <= col && col < run.col + run.width && run.text.includes(scalar)) {
              return { ...run, text: run.text.replace(scalar, replacement) };
            }
            return run;
          });
          return { text: newText, runs };
        });
        return { mutated: { ...cells, lines }, line: row, col, from: scalar, to: replacement };
      }
      col += cellWidth(scalar);
    }
  }
  throw new Error("no printable ASCII cell to mutate");
}

function negateCell(expected: Expected, manifestCase: ManifestCase, opts: BaselineOptions): Record<string, unknown> {
  const baseline = loadBaseline(manifestCase.id, expected, manifestCase, opts);
  const selfCompare = compareCells(expected.checkpoints[0]!.cells, baseline.cells);
  const mutation = mutateOneCell(expected.checkpoints[0]!.cells);
  const mutatedCompare = compareCells(mutation.mutated, baseline.cells);
  const first = mutatedCompare.first;
  const detected =
    !mutatedCompare.equal &&
    first !== null &&
    first.kind === "cells" &&
    first.line === mutation.line &&
    first.col === mutation.col;
  return {
    control: "negate-cell",
    case: manifestCase.id,
    checkpoint: expected.checkpoints[0]!.name,
    baseline_equal: selfCompare.equal,
    mutation: { line: mutation.line, col: mutation.col, from: mutation.from, to: mutation.to },
    detected,
    first_diff: first,
    detail: detected
      ? `mutated cell at line ${mutation.line} col ${mutation.col} (${mutation.from} -> ${mutation.to}) detected as the first differing cell`
      : `mutation not detected as the first differing cell: ${JSON.stringify(first)}`,
  };
}

function negatePermission(expected: Expected, manifestCase: ManifestCase, opts: BaselineOptions): Record<string, unknown> {
  // The approval case S04 has FX's approved.txt in its expected effects: an
  // approval ran. The control expects a denial instead (no file created) and
  // the comparison must flag the approved file as unexpected.
  const baseline = loadBaseline(manifestCase.id, expected, manifestCase, opts);
  const mutatedWant: Record<string, { sha256: string; content: string }> = {};
  for (const [path, value] of Object.entries(expected.effects)) {
    if (path === "approved.txt") continue;
    mutatedWant[path] = value;
  }
  const got = expected.effects;
  const compared = compareEffects(mutatedWant, got);
  const flagged = compared.diffs.find((diff) => diff.kind === "unexpected" && diff.path === "approved.txt");
  const detected = compared.equal === false && flagged !== undefined;
  return {
    control: "negate-permission",
    case: manifestCase.id,
    permission: "shell approval in ask mode: choice 1 / y allows the shell tool call",
    baseline_equal: baseline.effects.equal,
    mutation: "expected permission outcome changed to a denial (approved.txt absent) while the approval ran (approved.txt present)",
    detected,
    diffs: compared.diffs,
    detail: detected
      ? `expected denial vs actual approval detected: ${flagged!.detail}`
      : "expected permission mutation was not detected",
  };
}

function runControls(opts: { out: string; scratch: string; fxBin: string; only?: string[] }): Record<string, unknown> {
  const manifest = JSON.parse(readFileSync(join(opts.out, "manifest.json"), "utf8")) as Manifest;
  const find = (id: string) => {
    const manifestCase = manifest.cases.find((entry) => entry.id === id);
    if (manifestCase === undefined) throw new Error(`control case ${id} missing from manifest`);
    const expected = JSON.parse(readFileSync(join(opts.out, manifestCase.expected), "utf8")) as Expected;
    return { manifestCase, expected };
  };
  const cellCase = find("G01-boot-idle-80x24");
  const permCase = find("S04-approval-shell-ask");
  const base: BaselineOptions = { fxBin: opts.fxBin, scratch: opts.scratch, out: opts.out };
  return {
    baseline: "frozen FX tape replay through fx replay --cells (the passing reference baseline)",
    negate_cell: negateCell(cellCase.expected, cellCase.manifestCase, base),
    negate_permission: negatePermission(permCase.expected, permCase.manifestCase, base),
  };
}

// --- input chunking split check ----------------------------------------------

type SplitResult = {
  case: string;
  chunkings: string[];
  checkpoints: Record<string, { equal: boolean; diff: CellDiff | null }>;
  equal: boolean;
  detail: string;
};

async function runSplitCase(def: CaseDef, opts: RunOptions, whole: Map<string, Cells>): Promise<SplitResult> {
  const pairing = pairingOf(def);
  const runs: Record<string, { run: Run; session: XfxSession }> = {};
  const waitOverrides = WAIT_OVERRIDES[def.id] ?? {};
  const keyOverrides = KEY_OVERRIDES[def.id] ?? {};
  const chunkings = ["half", "chars", "bytes"] as const;
  try {
    for (const chunking of chunkings) {
      const runBase = join(opts.scratch, "splits", def.id, chunking);
      rmSync(runBase, { recursive: true, force: true });
      mkdirSync(runBase, { recursive: true });
      const run = makeRun(runBase, def.id, 1);
      const writeFile = (rel: string, content: string): void => {
        const target = join(run.workspace, rel);
        mkdirSync(dirname(target), { recursive: true });
        writeFileSync(target, content);
      };
      const session = await XfxSession.start({
        run,
        runtime: opts.runtime,
        cols: def.cols,
        rows: def.rows,
        xfxArgs: pairing.xfx_args,
        mode: pairing.mode,
        chunking,
        waitOverrides,
        keyOverrides,
        waitTimeoutMs: opts.waitMs,
      });
      runs[chunking] = { run, session };
      const adapter = session as unknown as Parameters<CaseDef["run"]>[0]["s"];
      try {
        await def.run({ s: adapter, run, writeFile });
      } catch (error) {
        if (!(error instanceof XfxWaitError)) throw error;
      }
      session.flush();
    }
    const variants: Record<string, Map<string, Cells>> = {};
    for (const chunking of chunkings) {
      const { run, session } = runs[chunking]!;
      const ids = xfxIds(run);
      const subs = xfxSubstitutions(run, ids.ids, ids.shorts);
      const map = new Map<string, Cells>();
      for (const checkpoint of session.checkpoints) {
        const raw = replayCells(opts.fxBin, session.tapePath, checkpoint.frame, join(opts.scratch, "replay"));
        map.set(checkpoint.name, normalizeXfxCells(raw, subs));
      }
      variants[chunking] = map;
    }
    const names = [...new Set([...whole.keys(), ...chunkings.flatMap((chunking) => [...variants[chunking]!.keys()])])];
    const checkpoints: SplitResult["checkpoints"] = {};
    let equal = names.length > 0 && whole.size > 0;
    for (const name of names) {
      const baseCells = whole.get(name) ?? variants.half?.get(name) ?? variants.chars?.get(name);
      let firstDiff: CellDiff | null = null;
      let same = whole.has(name) && chunkings.every((chunking) => variants[chunking]!.has(name));
      if (same && baseCells !== undefined) {
        for (const chunking of chunkings) {
          const compared = compareCells(baseCells, variants[chunking]!.get(name)!);
          if (!compared.equal) {
            same = false;
            firstDiff = compared.first;
            break;
          }
        }
      }
      if (!same) equal = false;
      checkpoints[name] = { equal: same && firstDiff === null, diff: firstDiff };
    }
    const chunkingNames = ["whole", ...chunkings];
    return {
      case: def.id,
      chunkings: chunkingNames,
      checkpoints,
      equal,
      detail: equal
        ? `decoded checkpoints identical across chunkings ${chunkingNames.join(", ")} (${names.length} checkpoints)`
        : `decoded screens differ or checkpoints missing across input chunkings ${chunkingNames.join(", ")}`,
    };
  } finally {
    for (const chunking of chunkings) {
      const live = runs[chunking];
      if (live !== undefined) live.session.close();
    }
  }
}

// --- accepted differences ----------------------------------------------------
//
// An accepted difference is a frozen FX expectation that XFX deliberately
// does not reproduce because the value is a property of FX's own binary or
// the environment FX ran in. Each entry names the case, checkpoint, field, the
// exact expected line and the exact line XFX renders, and why. A difference
// only becomes ACCEPTED when both lines match an entry verbatim; any other
// difference stays a failure, and an applicable entry that matches nothing is
// reported as unused and fails the run.

type AcceptedHost = { platform?: string; arch?: string };
type AcceptedEntry = {
  case: string;
  checkpoint: string;
  field?: string;
  want_line: string;
  got_line: string;
  reason: string;
  host?: AcceptedHost;
};
type AcceptedManifest = { schema: "xfx2.parity-accepted/v1"; entries: AcceptedEntry[] };

function loadAccepted(path: string): AcceptedManifest | string {
  let raw: string;
  try {
    raw = readFileSync(path, "utf8");
  } catch (error) {
    return `cannot read accepted manifest ${path}: ${error instanceof Error ? error.message : String(error)}`;
  }
  let doc: unknown;
  try {
    doc = JSON.parse(raw);
  } catch (error) {
    return `invalid JSON in accepted manifest ${path}: ${error instanceof Error ? error.message : String(error)}`;
  }
  if (typeof doc !== "object" || doc === null) return `accepted manifest ${path} must be a JSON object`;
  const record = doc as Record<string, unknown>;
  if (record.schema !== "xfx2.parity-accepted/v1") return `accepted manifest ${path} schema must be xfx2.parity-accepted/v1`;
  if (!Array.isArray(record.entries)) return `accepted manifest ${path} needs an entries array`;
  const entries: AcceptedEntry[] = [];
  for (const [index, item] of record.entries.entries()) {
    if (typeof item !== "object" || item === null) return `accepted manifest ${path} entry ${index} must be an object`;
    const entry = item as Record<string, unknown>;
    for (const key of ["case", "checkpoint", "want_line", "got_line", "reason"]) {
      if (typeof entry[key] !== "string" || (entry[key] as string).length === 0) {
        return `accepted manifest ${path} entry ${index} needs a non-empty string ${key}`;
      }
    }
    if (entry.field !== undefined && typeof entry.field !== "string") return `accepted manifest ${path} entry ${index} field must be a string`;
    let host: AcceptedHost | undefined;
    if (entry.host !== undefined) {
      if (typeof entry.host !== "object" || entry.host === null) return `accepted manifest ${path} entry ${index} host must be an object`;
      const hostRecord = entry.host as Record<string, unknown>;
      for (const key of ["platform", "arch"]) {
        if (hostRecord[key] !== undefined && typeof hostRecord[key] !== "string") {
          return `accepted manifest ${path} entry ${index} host.${key} must be a string`;
        }
      }
      host = { platform: hostRecord.platform as string | undefined, arch: hostRecord.arch as string | undefined };
    }
    entries.push({
      case: entry.case as string,
      checkpoint: entry.checkpoint as string,
      field: entry.field as string | undefined,
      want_line: entry.want_line as string,
      got_line: entry.got_line as string,
      reason: entry.reason as string,
      host,
    });
  }
  return { schema: "xfx2.parity-accepted/v1", entries };
}

function acceptedApplies(entry: AcceptedEntry, host: { platform?: string; arch?: string } | null): boolean {
  if (entry.host === undefined) return true;
  if (host === null) return false;
  if (entry.host.platform !== undefined && entry.host.platform !== host.platform) return false;
  if (entry.host.arch !== undefined && entry.host.arch !== host.arch) return false;
  return true;
}

type AcceptedMatch = NonNullable<CaseResult["accepted"]>[number];
type UnacceptedDiff = NonNullable<CaseResult["unaccepted"]>[number];

/// Classify every differing line of one DIFF case against the accepted
/// manifest: matched entries become ACCEPTED, anything unmatched (or any
/// non-cell difference: size, cursor, modes, effects, sessions, terminal, a
/// missing or errored case) keeps the case DIFF.
function applyAccepted(
  result: CaseResult,
  entries: readonly AcceptedEntry[],
  host: { platform?: string; arch?: string } | null,
  used: Set<AcceptedEntry>,
): void {
  if (result.status !== "DIFF") return;
  const matched: AcceptedMatch[] = [];
  const unaccepted: UnacceptedDiff[] = [];
  const screens: Array<{ checkpoint: string; status: string; line_diffs: LineDiff[] | null; diffs: CellCompare["diffs"] | null }> = [];
  for (const checkpoint of result.checkpoints) {
    if (checkpoint.status === "PASS" || checkpoint.status === "SKIPPED") continue;
    screens.push({ checkpoint: checkpoint.name, status: checkpoint.status, line_diffs: checkpoint.line_diffs, diffs: checkpoint.diffs });
  }
  if (result.final_screen !== null && result.final_screen.status !== "PASS" && result.final_screen.status !== "SKIPPED") {
    screens.push({
      checkpoint: "final",
      status: result.final_screen.status,
      line_diffs: result.final_screen.line_diffs,
      diffs: result.final_screen.diffs,
    });
  }
  const badScreen = new Set<string>();
  const screenDiffCount = new Map<string, number>();
  const screenAcceptedCount = new Map<string, number>();
  for (const screen of screens) {
    const lineDiffs = screen.line_diffs ?? [];
    screenDiffCount.set(screen.checkpoint, lineDiffs.length);
    if (screen.diffs?.size !== undefined || screen.diffs?.modes !== undefined || screen.diffs?.cursor !== undefined) {
      badScreen.add(screen.checkpoint);
    }
    if (screen.diffs?.cells !== undefined && lineDiffs.length === 0) badScreen.add(screen.checkpoint);
    for (const diff of lineDiffs) {
      const entry = entries.find(
        (candidate) =>
          !used.has(candidate) &&
          acceptedApplies(candidate, host) &&
          candidate.case === result.id &&
          candidate.checkpoint === screen.checkpoint &&
          diff.kind === "text" &&
          candidate.want_line === diff.want_line &&
          candidate.got_line === diff.got_line,
      );
      if (entry === undefined) {
        unaccepted.push({ checkpoint: screen.checkpoint, line: diff.line, col: diff.col, kind: diff.kind, want_line: diff.want_line, got_line: diff.got_line });
        continue;
      }
      used.add(entry);
      screenAcceptedCount.set(screen.checkpoint, (screenAcceptedCount.get(screen.checkpoint) ?? 0) + 1);
      matched.push({
        checkpoint: screen.checkpoint,
        line: diff.line,
        col: diff.col,
        want_line: diff.want_line,
        got_line: diff.got_line,
        field: entry.field ?? null,
        reason: entry.reason,
      });
    }
  }
  const screenFullyAccepted = (name: string): boolean =>
    !badScreen.has(name) &&
    (screenDiffCount.get(name) ?? 0) > 0 &&
    screenAcceptedCount.get(name) === screenDiffCount.get(name);
  for (const checkpoint of result.checkpoints) {
    if (checkpoint.status === "DIFF" && screenFullyAccepted(checkpoint.name)) checkpoint.status = "ACCEPTED";
  }
  if (result.final_screen !== null && result.final_screen.status === "DIFF" && screenFullyAccepted("final")) {
    result.final_screen.status = "ACCEPTED";
  }
  result.accepted = matched.length > 0 ? matched : null;
  result.unaccepted = unaccepted.length > 0 ? unaccepted : null;
  const sideDiff =
    result.error !== null ||
    result.missing !== null ||
    result.effects?.equal === false ||
    result.sessions?.equal === false ||
    result.terminal?.equal === false;
  if (matched.length > 0 && unaccepted.length === 0 && badScreen.size === 0 && !sideDiff) {
    result.status = "ACCEPTED";
  }
}

// --- report and summary ------------------------------------------------------

type Report = {
  schema: "xfx2.parity-compare/v1";
  started_at: string;
  finished_at: string;
  fx: { bin: string; sha256: string; version: string; matches_manifest: boolean };
  xfx: { mode: "source" | "packaged"; xfx: string | null; xfx_sha256: string | null; xsh: string; main: string; modules: string };
  reference: { out: string; manifest_sha256: string; host: Record<string, unknown> | null; cases: number; checkpoints: number };
  pairing: { rule: string; cases: Record<string, { fx_args: string[]; xfx_args: string[]; mode: string; rule: string }> };
  normalizations: Array<{ what: string; rule: string; side: "both" | "xfx" }>;
  terminal_engine: { engine: string; fx_bin: string; fx_sha256: string; fx_tapes_replayed: number; xfx_tapes_replayed: number };
  accepted: {
    path: string;
    sha256: string;
    entries: number;
    applicable: number;
    used: number;
    host_skipped: number;
    unused: Array<{ case: string; checkpoint: string; field: string | null; want_line: string; got_line: string; reason: string }>;
  } | null;
  summary: {
    cases: number;
    pass: number;
    accepted: number;
    diff: number;
    missing: number;
    timeout: number;
    error: number;
    accepted_diffs: number;
    checkpoints_compared: number;
    checkpoints_passed: number;
    checkpoints_accepted: number;
    checkpoints_diff: number;
    missing_checkpoints: number;
    by_area: Record<string, { cases: number; pass: number; accepted: number; diff: number; missing: number; timeout: number; error: number }>;
    by_row: Record<string, { cases: number; pass: number; accepted: number; diff: number; missing: number; timeout: number; error: number }>;
  };
  negative_controls: Record<string, unknown>;
  splits: SplitResult[];
  cases: CaseResult[];
};

type StatusBucket = { cases: number; pass: number; accepted: number; diff: number; missing: number; timeout: number; error: number };
type CaseStatusKey = "pass" | "accepted" | "diff" | "missing" | "timeout" | "error";

function summarize(results: CaseResult[]): Report["summary"] {
  const summary = {
    cases: results.length,
    pass: 0,
    accepted: 0,
    diff: 0,
    missing: 0,
    timeout: 0,
    error: 0,
    accepted_diffs: 0,
    checkpoints_compared: 0,
    checkpoints_passed: 0,
    checkpoints_accepted: 0,
    checkpoints_diff: 0,
    missing_checkpoints: 0,
    by_area: {} as Report["summary"]["by_area"],
    by_row: {} as Report["summary"]["by_row"],
  };
  for (const result of results) {
    if (result.status === "PASS") summary.pass += 1;
    else if (result.status === "ACCEPTED") summary.accepted += 1;
    else if (result.status === "DIFF") summary.diff += 1;
    else if (result.status === "MISSING") summary.missing += 1;
    else if (result.status === "TIMEOUT") summary.timeout += 1;
    else summary.error += 1;
    summary.accepted_diffs += result.accepted?.length ?? 0;
    for (const checkpoint of result.checkpoints) {
      if (checkpoint.status === "SKIPPED") {
        summary.missing_checkpoints += 1;
      } else {
        summary.checkpoints_compared += 1;
        if (checkpoint.status === "PASS") summary.checkpoints_passed += 1;
        else if (checkpoint.status === "ACCEPTED") summary.checkpoints_accepted += 1;
        else summary.checkpoints_diff += 1;
      }
    }
    const bucketKey = result.status.toLowerCase() as CaseStatusKey;
    const areaBucket: StatusBucket = summary.by_area[result.area] ?? { cases: 0, pass: 0, accepted: 0, diff: 0, missing: 0, timeout: 0, error: 0 };
    areaBucket.cases += 1;
    areaBucket[bucketKey] += 1;
    summary.by_area[result.area] = areaBucket;
    const rowBucket: StatusBucket = summary.by_row[result.row] ?? { cases: 0, pass: 0, accepted: 0, diff: 0, missing: 0, timeout: 0, error: 0 };
    rowBucket.cases += 1;
    rowBucket[bucketKey] += 1;
    summary.by_row[result.row] = rowBucket;
  }
  return summary;
}

function describeFirstDiff(result: CaseResult): string {
  const diff = result.first_diff;
  const bits: string[] = [];
  if (result.missing !== null) bits.push(`missing: ${result.missing.detail}`);
  if (result.error !== null) bits.push(`error: ${result.error.split("\n")[0]}`);
  if (result.unaccepted !== null && result.unaccepted.length > 0) {
    const first = result.unaccepted[0]!;
    bits.push(`first unaccepted diff at checkpoint ${first.checkpoint} line ${first.line} col ${first.col}: want line ${JSON.stringify(first.want_line)} got line ${JSON.stringify(first.got_line)}`);
  } else if (diff !== null) {
    const where = diff.kind === "cells" ? `line ${diff.line} col ${diff.col}` : diff.kind;
    bits.push(`first diff at checkpoint ${diff.checkpoint} (${diff.region}) ${where}: want ${JSON.stringify(diff.want ?? "")} got ${JSON.stringify(diff.got ?? "")}`);
    if (diff.want_line !== undefined || diff.got_line !== undefined) {
      bits.push(`want line ${JSON.stringify(diff.want_line ?? "")} got line ${JSON.stringify(diff.got_line ?? "")}`);
    }
  }
  if (result.effects?.equal === false) bits.push(`effects: ${result.effects.diffs.map((entry) => `${entry.path} ${entry.kind}`).join("; ")}`);
  if (result.sessions?.equal === false) bits.push(`sessions: ${result.sessions.detail}`);
  if (result.terminal?.equal === false) bits.push(`terminal: ${result.terminal.detail}`);
  if (result.missing?.screen_excerpt !== undefined && result.missing.screen_excerpt.length > 0) {
    bits.push(`xfx screen excerpt: ${JSON.stringify(result.missing.screen_excerpt.split("\n").slice(-3).join(" | "))}`);
  }
  return bits.join(" · ");
}

function printSummary(report: Report): void {
  const order: Area[] = [
    "startup/idle",
    "statusline/modes",
    "mode switching",
    "footer/statusline",
    "composer",
    "history",
    "editor",
    "slash picker",
    "help",
    "overlays",
    "markdown",
    "streaming",
    "tool calls",
    "tool errors",
    "approvals",
    "questions",
    "provider error",
    "retry",
    "auto classifier",
    "steer",
    "cancel",
    "resize/reflow",
    "resume/compact/fork/new",
    "quit/terminal restore",
    "session fixtures",
  ];
  console.log("== XFX vs FX reference capture ==");
  for (const result of report.cases) {
    const line = `${result.status.padEnd(8)} ${result.id.padEnd(42)} [${result.row}] ${result.area}`;
    console.log(line);
    if (result.status === "ACCEPTED") {
      for (const entry of result.accepted ?? []) {
        console.log(
          `        accepted at checkpoint ${entry.checkpoint} line ${entry.line} col ${entry.col}: want line ${JSON.stringify(entry.want_line)} got line ${JSON.stringify(entry.got_line)} — ${entry.field ?? "difference"}: ${entry.reason}`,
        );
      }
    } else if (result.status !== "PASS") {
      const detail = describeFirstDiff(result);
      if (detail.length > 0) console.log(`        ${detail}`);
      if (result.unaccepted !== null) {
        for (const diff of result.unaccepted) {
          console.log(`        unaccepted diff at checkpoint ${diff.checkpoint} line ${diff.line} col ${diff.col}: want line ${JSON.stringify(diff.want_line)} got line ${JSON.stringify(diff.got_line)}`);
        }
      }
      if (result.replay.xfx_tape !== null && result.first_diff !== null) {
        console.log(`        xfx replay: ${result.replay.xfx_replay ?? result.replay.xfx_full_replay}`);
        console.log(`        fx  replay: ${result.replay.fx_replay}`);
      }
    }
  }
  const summary = report.summary;
  console.log(`\n== Summary ==`);
  console.log(
    `cases ${summary.cases}: pass ${summary.pass}, accepted ${summary.accepted}, diff ${summary.diff}, missing ${summary.missing}, timeout ${summary.timeout}, error ${summary.error}`,
  );
  console.log(
    `checkpoints: compared ${summary.checkpoints_compared}, passed ${summary.checkpoints_passed}, accepted ${summary.checkpoints_accepted}, diff ${summary.checkpoints_diff}, not reached ${summary.missing_checkpoints}`,
  );
  if (report.accepted !== null) {
    console.log(
      `accepted manifest: ${report.accepted.path} sha256 ${report.accepted.sha256} entries ${report.accepted.entries} (applicable ${report.accepted.applicable}, used ${report.accepted.used}, host-skipped ${report.accepted.host_skipped}, unused ${report.accepted.unused.length}); accepted diffs ${summary.accepted_diffs}`,
    );
  }
  console.log("\nby area:");
  const areas = [...new Set(report.cases.map((result) => result.area))].sort((a, b) => {
    const ia = order.indexOf(a as Area);
    const ib = order.indexOf(b as Area);
    return (ia < 0 ? 999 : ia) - (ib < 0 ? 999 : ib);
  });
  for (const area of areas) {
    const bucket = summary.by_area[area]!;
    console.log(
      `  ${area.padEnd(26)} cases ${bucket.cases}: pass ${bucket.pass}, accepted ${bucket.accepted}, diff ${bucket.diff}, missing ${bucket.missing}, timeout ${bucket.timeout}, error ${bucket.error}`,
    );
  }
  console.log("\nby exercise row:");
  for (const row of Object.keys(summary.by_row).sort()) {
    const bucket = summary.by_row[row]!;
    console.log(`  ${row} cases ${bucket.cases}: pass ${bucket.pass}, accepted ${bucket.accepted}, diff ${bucket.diff}, missing ${bucket.missing}, timeout ${bucket.timeout}, error ${bucket.error}`);
  }
  const controls = report.negative_controls as {
    negate_cell?: { detected?: boolean; detail?: string };
    negate_permission?: { detected?: boolean; detail?: string };
  };
  console.log("\nnegative controls:");
  console.log(`  negate-cell: ${controls.negate_cell?.detected === true ? "DETECTED" : "MISSED"} — ${controls.negate_cell?.detail ?? ""}`);
  console.log(`  negate-permission: ${controls.negate_permission?.detected === true ? "DETECTED" : "MISSED"} — ${controls.negate_permission?.detail ?? ""}`);
  if (report.splits.length > 0) {
    console.log("\ninput chunking splits:");
    for (const split of report.splits) {
      console.log(`  ${split.equal ? "ok  " : "FAIL"} ${split.case}: ${split.detail}`);
    }
  }
}

// --- CLI ---------------------------------------------------------------------

const NORMALIZATION_DOC: Report["normalizations"] = [
  { side: "both", what: "disposable run paths", rule: "workspace, FX_HOME, HOME, TMPDIR and run root become <WORKSPACE>, <FX_HOME>, <HOME>, <TMP>, <RUN>; run root parent/leaf become <RUNS>/<RUN_LEAF> (the capture's rule, applied to XFX with XFX's own run paths)" },
  { side: "both", what: "elapsed durations", rule: "turn summary, activity and retry duration digits zeroed (capture rule; XFX's footer has no durations)" },
  { side: "both", what: "session age / approval shell path", rule: "the capture's resume-picker age and # runs in your shell rules apply unchanged" },
  { side: "xfx", what: "XFX session ids", rule: "XFX's 32-hex session id and its 8-character display prefix become <SESSION_ID> (FX's 12-char ids use the capture's own per-case substitutions)" },
  { side: "xfx", what: "XFX /sessions wall-clock stamp", rule: "XFX's /sessions listing prints the absolute local update time (%Y-%m-%d %H:%M); the stamp becomes <STAMP>, the same wall-clock class as FX's relative age token" },
  { side: "both", what: "styled run columns", rule: "a run whose text changed length gets its width and later run columns adjusted (capture rule)" },
];

const VALUE_FLAGS = new Set(["--only", "--wait-ms", "--out", "--reference", "--manifest", "--scratch", "--report", "--fx", "--xfx", "--accepted"]);
const COMMAND_FLAGS = new Set(["--check", "--list", "--self-test", "--negate-cell", "--negate-permission", "--no-splits", "--splits-only", "-h", "--help"]);

function argValue(name: string): string | undefined {
  const index = process.argv.indexOf(name);
  return index >= 0 ? process.argv[index + 1] : undefined;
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

function fxVersion(fxBin: string): { version: string; sha256: string } {
  const run = spawnSync(fxBin, ["--version"], { encoding: "utf8" });
  return { version: (run.stdout ?? "").trim(), sha256: existsSync(fxBin) ? sha256(readFileSync(fxBin)) : "" };
}

async function main(): Promise<number> {
  const argv = process.argv.slice(2);
  if (argv.length === 0 || argv.includes("-h") || argv.includes("--help")) {
    process.stdout.write(USAGE);
    return 0;
  }
  const problem = validateArgs(argv);
  if (problem !== undefined) {
    console.error(`compare: ${problem}`);
    console.error(USAGE);
    return 2;
  }
  const out = resolve(argValue("--out") ?? argValue("--reference") ?? argValue("--manifest") ?? OUT_DEFAULT);
  const scratchArg = resolve(argValue("--scratch") ?? SCRATCH_DEFAULT);
  mkdirSync(scratchArg, { recursive: true });
  const scratch = realpathSync(scratchArg);
  const fxBin = resolve(argValue("--fx") ?? process.env.FX_BIN ?? FX_BIN_DEFAULT);
  const only = argValue("--only")?.split(",").filter(Boolean);
  const waitMs = Number(argValue("--wait-ms") ?? "4000");
  const reportPath = resolve(argValue("--report") ?? join(scratch, "report.json"));
  const xfxArg = argValue("--xfx") ?? process.env.XFX_BIN;
  const runtime = defaultXfxRuntime(REPO_ROOT, xfxArg !== undefined && xfxArg.length > 0 ? resolve(xfxArg) : null);
  const manifestPath = join(out, "manifest.json");
  if (!existsSync(manifestPath)) {
    console.error(`compare: no manifest at ${manifestPath}`);
    return 2;
  }
  const manifestBytes = readFileSync(manifestPath);
  const manifest = JSON.parse(manifestBytes.toString("utf8")) as Manifest;
  if (only !== undefined) {
    const unknown = only.filter((id) => !cases.some((entry) => entry.id === id));
    if (unknown.length > 0) {
      console.error(`compare: unknown case ids: ${unknown.join(", ")}`);
      return 2;
    }
  }
  const fxInfo = fxVersion(fxBin);
  const matchesManifest = fxInfo.sha256 === manifest.fx.sha256;
  const runtimeInputs = runtime.xfx === null ? [runtime.xsh, runtime.main, runtime.modules] : [runtime.xfx];
  for (const required of runtimeInputs) {
    if (!existsSync(required)) {
      console.error(`compare: missing XFX runtime input ${required}`);
      return 2;
    }
  }
  if (process.argv.includes("--list")) {
    for (const def of cases) {
      const pairing = pairingOf(def);
      console.log(
        `${def.id.padEnd(42)} ${def.row}  ${def.cols}x${def.rows}  fx[${pairing.fx_args.join(" ")}] -> xfx[${pairing.xfx_args.join(" ")}]  ${def.title}`,
      );
    }
    return 0;
  }
  mkdirSync(join(scratch, "cuts"), { recursive: true });
  if (process.argv.includes("--self-test") || process.argv.includes("--negate-cell") || process.argv.includes("--negate-permission")) {
    const controls = runControls({ out, scratch, fxBin, only });
    const cell = controls.negate_cell as { detected: boolean; detail: string };
    const perm = controls.negate_permission as { detected: boolean; detail: string };
    const wantCell = process.argv.includes("--negate-permission") && !process.argv.includes("--negate-cell") ? false : true;
    const wantPerm = process.argv.includes("--negate-cell") && !process.argv.includes("--negate-permission") ? false : true;
    if (wantCell) console.log(`negate-cell: ${cell.detected ? "DETECTED" : "MISSED"} — ${cell.detail}`);
    if (wantPerm) console.log(`negate-permission: ${perm.detected ? "DETECTED" : "MISSED"} — ${perm.detail}`);
    const ok = (!wantCell || cell.detected) && (!wantPerm || perm.detected);
    return ok ? 0 : 1;
  }
  if (process.argv.includes("--splits-only")) {
    let ok = true;
    for (const id of SPLIT_CASES) {
      const def = cases.find((entry) => entry.id === id);
      const manifestCase = manifest.cases.find((entry) => entry.id === id);
      if (def === undefined || manifestCase === undefined) continue;
      const expected = JSON.parse(readFileSync(join(out, manifestCase.expected), "utf8")) as Expected;
      // Collect the whole-chunking run's screens for comparison.
      const whole = new Map<string, Cells>();
      const scratchRoot = join(scratch, "splits-whole", id);
      rmSync(scratchRoot, { recursive: true, force: true });
      mkdirSync(scratchRoot, { recursive: true });
      const run = makeRun(scratchRoot, id, 1);
      const writeFile = (rel: string, content: string): void => {
        const target = join(run.workspace, rel);
        mkdirSync(dirname(target), { recursive: true });
        writeFileSync(target, content);
      };
      const pairing = pairingOf(def);
      const session = await XfxSession.start({
        run,
        runtime,
        cols: def.cols,
        rows: def.rows,
        xfxArgs: pairing.xfx_args,
        mode: pairing.mode,
        waitOverrides: WAIT_OVERRIDES[def.id] ?? {},
        keyOverrides: KEY_OVERRIDES[def.id] ?? {},
        waitTimeoutMs: waitMs,
      });
      try {
        const adapter = session as unknown as Parameters<CaseDef["run"]>[0]["s"];
        try {
          await def.run({ s: adapter, run, writeFile });
        } catch (error) {
          if (!(error instanceof XfxWaitError)) throw error;
        }
        session.flush();
        const ids = xfxIds(run);
        const subs = xfxSubstitutions(run, ids.ids, ids.shorts);
        for (const checkpoint of session.checkpoints) {
          const raw = replayCells(fxBin, session.tapePath, checkpoint.frame, join(scratch, "replay"));
          whole.set(checkpoint.name, normalizeXfxCells(raw, subs));
        }
      } finally {
        session.close();
      }
      try {
        const split = await runSplitCase(def, { runtime, fxBin, out, scratch, only, waitMs }, whole);
        console.log(`${split.equal ? "ok  " : "FAIL"} ${split.case}: ${split.detail}`);
        for (const [name, entry] of Object.entries(split.checkpoints)) {
          if (!entry.equal) console.log(`  ${name}: ${JSON.stringify(entry.diff)}`);
        }
        if (!split.equal) ok = false;
      } catch (error) {
        console.log(`FAIL ${id}: ${error instanceof Error ? error.message : String(error)}`);
        ok = false;
      }
    }
    return ok ? 0 : 1;
  }
  if (!process.argv.includes("--check")) {
    console.error("compare: choose --check, --list, --self-test, --negate-cell or --negate-permission");
    console.error(USAGE);
    return 2;
  }
  if (!matchesManifest) {
    console.error(
      `compare: FX binary ${fxBin} sha256 ${fxInfo.sha256} does not match the manifest's reference ${manifest.fx.sha256}; replaying XFX tapes with another FX build would not use the capture's terminal engine`,
    );
    return 2;
  }
  const acceptedArg = argValue("--accepted");
  let accepted: AcceptedManifest | null = null;
  let acceptedPath: string | null = null;
  let acceptedSha = "";
  if (acceptedArg !== undefined) {
    acceptedPath = resolve(acceptedArg);
    const loaded = loadAccepted(acceptedPath);
    if (typeof loaded === "string") {
      console.error(`compare: ${loaded}`);
      return 2;
    }
    accepted = loaded;
    acceptedSha = sha256(readFileSync(acceptedPath));
  }
  const manifestHost = manifest.host ?? null;
  const usedEntries = new Set<AcceptedEntry>();
  const startedAt = new Date().toISOString();
  if (only === undefined) rmSync(join(scratch, "runs"), { recursive: true, force: true });
  const selected = only === undefined ? cases : cases.filter((def) => only.includes(def.id));
  const results: CaseResult[] = [];
  const wholeScreens = new Map<string, Map<string, Cells>>();
  for (const def of selected) {
    const manifestCase = manifest.cases.find((entry) => entry.id === def.id);
    if (manifestCase === undefined) {
      console.error(`compare: case ${def.id} missing from manifest`);
      return 2;
    }
    const expected = JSON.parse(readFileSync(join(out, manifestCase.expected), "utf8")) as Expected;
    const collect = SPLIT_CASES.includes(def.id) ? new Map<string, Cells>() : undefined;
    const result = await runCase(def, expected, manifestCase, { runtime, fxBin, out, scratch, only, waitMs, collect });
    if (accepted !== null) applyAccepted(result, accepted.entries, manifestHost, usedEntries);
    if (collect !== undefined) wholeScreens.set(def.id, collect);
    results.push(result);
    console.log(`${result.status.padEnd(8)} ${def.id} (${result.duration_ms} ms)`);
  }
  const applicableEntries =
    accepted === null
      ? []
      : accepted.entries.filter((entry) => acceptedApplies(entry, manifestHost) && (only === undefined || only.includes(entry.case)));
  const unusedEntries = applicableEntries.filter((entry) => !usedEntries.has(entry));
  const splits: SplitResult[] = [];
  if (!process.argv.includes("--no-splits") && only === undefined) {
    for (const id of SPLIT_CASES) {
      const def = cases.find((entry) => entry.id === id);
      const manifestCase = manifest.cases.find((entry) => entry.id === id);
      if (def === undefined || manifestCase === undefined) continue;
      const expected = JSON.parse(readFileSync(join(out, manifestCase.expected), "utf8")) as Expected;
      try {
        splits.push(await runSplitCase(def, { runtime, fxBin, out, scratch, only, waitMs }, wholeScreens.get(id) ?? new Map()));
      } catch (error) {
        splits.push({
          case: id,
          chunkings: ["half", "chars", "bytes"],
          checkpoints: {},
          equal: false,
          detail: `split run failed: ${error instanceof Error ? error.message : String(error)}`,
        });
      }
      const last = splits[splits.length - 1]!;
      console.log(`${last.equal ? "ok  " : "FAIL"} split ${id} (${last.detail})`);
    }
  }
  const controls = runControls({ out, scratch, fxBin, only });
  const finishedAt = new Date().toISOString();

  const summary = summarize(results);
  const report: Report = {
    schema: "xfx2.parity-compare/v1",
    started_at: startedAt,
    finished_at: finishedAt,
    fx: { bin: fxBin, sha256: fxInfo.sha256, version: fxInfo.version, matches_manifest: matchesManifest },
    xfx: {
      mode: runtime.xfx === null ? "source" : "packaged",
      xfx: runtime.xfx,
      xfx_sha256: runtime.xfx === null ? null : sha256(readFileSync(runtime.xfx)),
      xsh: runtime.xsh,
      main: runtime.main,
      modules: runtime.modules,
    },
    reference: {
      out,
      manifest_sha256: sha256(manifestBytes),
      host: manifest.host ?? null,
      cases: manifest.cases.length,
      checkpoints: manifest.cases.reduce((sum, entry) => sum + entry.checkpoints.length, 0),
    },
    pairing: {
      rule: "Compare default XFX with FX in full-access mode: XFX bare default (full access) <-> FX --full-access/--permission-mode full-access; XFX --yolo <-> FX --yolo; XFX --ask <-> FX --ask; XFX --auto <-> FX --auto and FX's bare default (auto) cases; FX -c and -r <id> have no XFX equivalent and are recorded MISSING",
      cases: Object.fromEntries(results.map((result) => [result.id, result.pairing])),
    },
    normalizations: NORMALIZATION_DOC,
    terminal_engine: {
      engine: "fx replay <FXTP tape> --cells",
      fx_bin: fxBin,
      fx_sha256: fxInfo.sha256,
      fx_tapes_replayed: results.filter((result) => result.checkpoints.some((checkpoint) => checkpoint.frame !== null)).length,
      xfx_tapes_replayed: results.filter((result) => result.replay.xfx_tape !== null).length,
    },
    accepted:
      accepted === null
        ? null
        : {
            path: acceptedPath!,
            sha256: acceptedSha,
            entries: accepted.entries.length,
            applicable: applicableEntries.length,
            used: usedEntries.size,
            host_skipped: accepted.entries.length - accepted.entries.filter((entry) => acceptedApplies(entry, manifestHost)).length,
            unused: unusedEntries.map((entry) => ({
              case: entry.case,
              checkpoint: entry.checkpoint,
              field: entry.field ?? null,
              want_line: entry.want_line,
              got_line: entry.got_line,
              reason: entry.reason,
            })),
          },
    summary,
    negative_controls: controls,
    splits,
    cases: results,
  };
  mkdirSync(dirname(reportPath), { recursive: true });
  writeFileSync(reportPath, `${JSON.stringify(report, null, 2)}\n`);
  printSummary(report);
  console.log(`\nreport: ${reportPath}`);

  const controlsOk =
    (controls.negate_cell as { detected: boolean }).detected === true &&
    (controls.negate_permission as { detected: boolean }).detected === true;
  const splitsOk = splits.every((split) => split.equal);
  const unusedOk = unusedEntries.length === 0;
  const allPass =
    results.every((result) => result.status === "PASS" || result.status === "ACCEPTED") &&
    summary.checkpoints_diff === 0 &&
    summary.missing_checkpoints === 0;
  if (!controlsOk) console.error("compare: a negative control was not detected");
  if (!splitsOk) console.error("compare: input chunking split check failed");
  if (!unusedOk) {
    console.error(`compare: accepted manifest has ${unusedEntries.length} unused applicable entr${unusedEntries.length === 1 ? "y" : "ies"}`);
    for (const entry of unusedEntries) console.error(`  unused accepted entry: ${entry.case} ${entry.checkpoint} want ${JSON.stringify(entry.want_line)} got ${JSON.stringify(entry.got_line)}`);
  }
  return allPass && controlsOk && splitsOk && unusedOk ? 0 : 1;
}

/// Ctrl-C and SIGTERM stop cooperatively: close every live XFX tmux server and
/// gateway of this run, then die by the signal (shell sees 130/143). Report
/// files are written through the temp-sibling rename in the driver's own run
/// directories; re-running with --check starts clean.
for (const signal of ["SIGINT", "SIGTERM"] as const) {
  const handler = (): void => {
    process.stderr.write(`compare: ${signal}: stopping XFX sessions\n`);
    stopAllXfxSessions();
    process.removeListener(signal, handler);
    process.kill(process.pid, signal);
  };
  process.on(signal, handler);
}

const status = await main();
process.exit(status);
