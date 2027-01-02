// Replay a captured tape through FX's own terminal engine (`fx replay --cells`)
// and normalize the only real nondeterminism: disposable run paths, session
// ids and durations.
import { spawnSync } from "node:child_process";
import { Buffer } from "node:buffer";
import { mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { basename, dirname, join } from "node:path";
import { readTapeFrames, tapeHeaderInfo, writeTape, type TapeFrame } from "./driver";

export type CellRun = {
  col: number;
  width: number;
  text: string;
  fg?: number | string;
  bg?: number | string;
  bold?: true;
  faint?: true;
  italic?: true;
  underline?: true;
  inverse?: true;
  strikethrough?: true;
  link?: string;
};

export type CellsLine = { text: string; runs: CellRun[] };

export type Cells = {
  cols: number;
  rows: number;
  cursor: { row: number; col: number; visible: boolean };
  modes: {
    alternate_screen: boolean;
    autowrap: boolean;
    bracketed_paste: boolean;
    mouse_tracking: boolean;
    focus_tracking: boolean;
    application_cursor_keys: boolean;
    keyboard_protocol: boolean;
    synchronized_updates: boolean;
  };
  lines: CellsLine[];
};

export type Substitution = { from: string; to: string; what: string };

/// The terminal cell width a replacement text needs, for recomputing run
/// widths after a replacement. ASCII paths and ids are one cell per byte;
/// wide characters count two.
export function displayWidth(text: string): number {
  let width = 0;
  for (const char of text) {
    const code = char.codePointAt(0)!;
    if (code === 0x200d || (code >= 0x0300 && code <= 0x036f)) continue;
    width +=
      (code >= 0x1100 && code <= 0x115f) ||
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
  return width;
}

function applySubstitutions(text: string, subs: readonly Substitution[]): string {
  let out = text;
  for (const sub of subs) out = out.split(sub.from).join(sub.to);
  return out;
}

/// Zeroes the digits of a duration token so `0s`, `1s` and `12.5s` compare by
/// width: `0s`, `0s`, `00.0s`. Used only on turn summary rows, sentence
/// duration rows and streaming activity rows.
function zeroDuration(text: string): string {
  return text.replace(/\d/g, "0");
}

const TURN_SUMMARY_LEAD = /^( {2,})(?:Ran \d+ commands? · )?(\d+(?:\.\d+)?s)(?= |$)/;
/// A turn summary led by its recap (`  1 file changed +4 -1 · ran 1 command · 1s (↑8 ↓20)`):
/// the recap stays and only the stored turn duration digits are zeroed.
const TURN_SUMMARY_RECAP = /^( {2,}.*? · )(\d+(?:\.\d+)?s)(?= \(↑|$)/;
const FILE_RECAP_LEAD = /^( {2,}\d+ files? changed \+\d+ -\d+(?: · ran \d+ commands?)? · )(\d+(?:\.\d+)?s)(?= |$)/;
const ACTIVITY_DURATION = /^([• ] ?(?:Generating|Working|Thinking|Running|Compacting|Stopping compaction)[^(]*)\((\d+(?:\.\d+)?s)\)/;
const RETRY_COUNT = /\bretrying in (\d+s)(?: \(try (\d+)\))?/;

/// Replace the nondeterministic durations of a rendered line: the elapsed
/// time in a turn summary or a streaming activity row, and a retry row's
/// countdown and try number. Text width is kept, so cell columns stay valid.
export function normalizeDurations(text: string): string {
  let out = text;
  out = out.replace(FILE_RECAP_LEAD, (_m, lead: string, duration: string) => `${lead}${zeroDuration(duration)}`);
  out = out.replace(TURN_SUMMARY_LEAD, (_m, lead: string, duration: string) => `${lead}${zeroDuration(duration)}`);
  out = out.replace(TURN_SUMMARY_RECAP, (_m, lead: string, duration: string) => `${lead}${zeroDuration(duration)}`);
  out = out.replace(ACTIVITY_DURATION, (_m, before: string, duration: string) => `${before}(${zeroDuration(duration)})`);
  out = out.replace(RETRY_COUNT, (m, delay: string, attempt?: string) =>
    attempt === undefined ? m.replace(delay, zeroDuration(delay)) : m.replace(delay, zeroDuration(delay)).replace(`(try ${attempt})`, `(try ${zeroDuration(attempt)})`),
  );
  return out;
}

/// The resume picker's session rows carry the session's age, formatted `now`,
/// `5m`, `2h` or `1d` from the wall clock (`session_catalog.relativeActivityAgeCompact`).
/// Normalize the age token to `now` so a capture made after the first minute
/// compares equal; the run width is recomputed like a path substitution.
export function normalizeSessionAge(text: string): string {
  return text.replace(/( · )(?:now|\d+[smhd])( · \d+ turns?$)/, "$1now$2");
}

/// Full transcript (Ctrl+O) rows print the local clock and elapsed call and turn
/// durations: prompt date lines `Mon D HH:MM:SS` and clocks `HH:MM:SS` become
/// `Jan 1 00:00:00` / `00:00:00`, and a `Turn · <clock> · <duration>` or
/// `<clock> · <model> · <duration> · in N · out M` row's duration becomes `0s` /
/// `0.0 s`, keeping the text width classes the runs recompute anyway.
const MONTH_DAY_CLOCK = /\b(Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec) \d{1,2}(?= \d\d:\d\d:\d\d\b)/g;
const CLOCK = /\b\d\d:\d\d:\d\d\b/g;
const CALL_DURATION = /( · )((?:\d+(?:\.\d+)? s)|(?:\d+m \d+s)|(?:\d+h \d+m))( · in \d)/g;
const TURN_DURATION = /(Turn · \d\d:\d\d:\d\d · )\d+(?:\.\d+)?s/g;
export function normalizeFullTranscript(text: string): string {
  return text
    .replace(MONTH_DAY_CLOCK, "Jan 1")
    .replace(TURN_DURATION, "$10s")
    .replace(CALL_DURATION, "$10.0 s$3")
    .replace(CLOCK, "00:00:00");
}

/// The approval panel's shell line names the shell FX found on the host:
/// `/bin/zsh` when present, else `/bin/bash` (command_runner.zig). Normalize
/// the path inside `# runs in your shell (...)` to `<SHELL>` so captures from
/// another host compare equal.
export function normalizeShellLabel(text: string): string {
  return text.replace(/(# runs in your shell \()([^)]+)(\))/, "$1<SHELL>$3");
}

/// Normalize one `fx replay --cells` screen. Paths and ids are substituted in
/// row text, run text and run link; a run whose text changed gets its width
/// and the columns of the runs after it adjusted so the cell grid stays
/// consistent. Durations are zeroed in row text and run text.
export function normalizeCells(cells: Cells, subs: readonly Substitution[]): Cells {
  const lines: CellsLine[] = [];
  for (const line of cells.lines) {
    const originalText = line.text;
    const newText = normalizeShellLabel(normalizeSessionAge(normalizeDurations(normalizeFullTranscript(applySubstitutions(originalText, subs)))));
    const runs: CellRun[] = [];
    let shift = 0;
    for (const run of line.runs) {
      const originalRunText = run.text;
      const newRunText = normalizeShellLabel(normalizeSessionAge(normalizeDurations(normalizeFullTranscript(applySubstitutions(originalRunText, subs)))));
      const newRun: CellRun = { ...run, text: newRunText };
      if (newRunText !== originalRunText) {
        const oldWidth = run.width;
        const newWidth = displayWidth(newRunText);
        newRun.col = Math.max(0, run.col + shift);
        newRun.width = newWidth;
        shift += newWidth - oldWidth;
      } else if (shift !== 0) {
        newRun.col = Math.max(0, run.col + shift);
      }
      if (run.link !== undefined) {
        const link = applySubstitutions(run.link, subs);
        if (link !== run.link) newRun.link = link;
      }
      runs.push(newRun);
    }
    lines.push({ text: newText, runs });
  }
  // Width changes keep the row count, and substitutions never change the
  // cursor's own row's text before its column except on rows whose cursor is
  // hidden (the /status panel), so the cursor position stays exact.
  const cursor = { ...cells.cursor };
  return { ...cells, cursor, lines };
}

function runReplay(fxBin: string, tapePath: string): string {
  const result = spawnSync(fxBin, ["replay", tapePath, "--cells"], {
    encoding: "utf8",
    maxBuffer: 64 * 1024 * 1024,
  });
  if (result.status !== 0) {
    throw new Error(`fx replay ${tapePath} --cells exited ${result.status}: ${result.stderr}`);
  }
  return result.stdout;
}

/// The screen after the first `frames` frames of the tape at `path` (all
/// frames when `frames` is undefined), through `fx replay --cells`.
export function replayCells(
  fxBin: string,
  tapePath: string,
  frames: number | undefined,
  scratchRoot: string,
): Cells {
  mkdirSync(scratchRoot, { recursive: true });
  const scratch = join(scratchRoot, `replay-${process.pid}-${Math.random().toString(36).slice(2)}.fxtape`);
  try {
    if (frames === undefined) {
      writeFileSync(scratch, readFileSync(tapePath));
    } else {
      const info = tapeHeaderInfo(tapePath);
      const all: TapeFrame[] = readTapeFrames(tapePath, { ignoreTruncatedTail: true });
      const chosen = all.slice(0, frames);
      const header = Buffer.from(info.headerBytes);
      writeTape(scratch, header, chosen);
    }
    return JSON.parse(runReplay(fxBin, scratch)) as Cells;
  } finally {
    rmSync(scratch, { force: true });
  }
}

/// The substitutions for one run: its disposable paths, and the session ids
/// it created, each recorded so a recapture elsewhere normalizes the same way.
export function runSubstitutions(run: {
  root: string;
  home: string;
  workspace: string;
  tmp: string;
  fxHome: string;
}, sessionIds: readonly string[]): Substitution[] {
  const subs: Substitution[] = [
    { from: run.workspace, to: "<WORKSPACE>", what: "run workspace path" },
    { from: run.fxHome, to: "<FX_HOME>", what: "run FX_HOME path" },
    { from: run.home, to: "<HOME>", what: "run HOME path" },
    { from: run.tmp, to: "<TMP>", what: "run TMPDIR path" },
    { from: run.root, to: "<RUN>", what: "run root path" },
  ];
  for (const id of sessionIds) subs.push({ from: id, to: "<SESSION_ID>", what: "FX session id" });
  // A path that wraps inside a screen (the /status Workspace row) holds the
  // run root's parent and leaf on separate rows; normalize each piece so the
  // wrapped form is stable on another host too.
  subs.push({ from: `${dirname(run.root)}/`, to: "<RUNS>/", what: "run root parent path (wrapped path prefix)" });
  subs.push({ from: basename(run.root), to: "<RUN_LEAF>", what: "run root leaf (wrapped path remainder)" });
  return subs;
}
