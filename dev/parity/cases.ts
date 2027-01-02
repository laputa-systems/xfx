// The FX reference capture cases: fixed scenarios from the four exercise rows
// of docs/roadmap.md ("Interactive FX replacement / 2. Match the FX TUI
// exactly"), the permission-mode statusline cases, and the v1 session fixture
// resumes. Each case runs FX 0.0.21 in a tmux pane against the loopback fake
// gateway in gateway.ts.
import { Buffer } from "node:buffer";
import { chmodSync, readFileSync, writeFileSync, mkdirSync } from "node:fs";
import { dirname, join } from "node:path";
import type { Run, Session } from "./driver";
import { Reply, editFileCall, gate, readFileCall, shellCall, writeFileCall, type CatalogModel, type Part } from "./gateway";

export type CaseContext = {
  s: Session;
  run: Run;
  /// Write a workspace file before FX starts or mid-case.
  writeFile(rel: string, content: string): void;
};

/// One scripted turn of a seed session: a prompt and the parts of each model
/// reply it gets, in order (the same parts case runs queue on `s.gateway`).
export type PreSessionTurn = { prompt: string; replies: Part[][]; waitFor?: string };

export type PreSessionOptions = {
  prompt?: string;
  reply?: string;
  /// A multi-turn seed; overrides prompt/reply when given.
  turns?: PreSessionTurn[];
  args?: string[];
  env?: Record<string, string>;
  settings?: object;
  cols?: number;
  rows?: number;
};

/// The turns a pre-session seed runs, in order.
export function preSessionTurns(opts: PreSessionOptions): PreSessionTurn[] {
  if (opts.turns !== undefined) return opts.turns;
  if (opts.prompt === undefined || opts.reply === undefined) throw new Error("preSession needs prompt and reply, or turns");
  return [{ prompt: opts.prompt, replies: [[{ text: opts.reply }]] }];
}

/// The text a seed turn waits for before its next step: `waitFor`, else the
/// last text of its last reply.
export function preSessionWait(turn: PreSessionTurn): string {
  if (turn.waitFor !== undefined) return turn.waitFor;
  const last = turn.replies[turn.replies.length - 1] ?? [];
  for (let index = last.length - 1; index >= 0; index -= 1) {
    const part = last[index]!;
    if ("text" in part) return part.text;
  }
  throw new Error(`preSession turn ${JSON.stringify(turn.prompt)} has no text reply to wait for`);
}

export type SetupContext = {
  run: Run;
  writeFile: (rel: string, content: string) => void;
  env: Record<string, string>;
  copyFixture: (kind: string, count?: number) => string[];
  preSession: (opts: PreSessionOptions) => Promise<void>;
};

export type CaseDef = {
  id: string;
  /// The roadmap exercise row this case belongs to: G (startup, idle, help,
  /// pickers and overlays), C (compose, paste, edit, history, editor),
  /// S (stream, markdown, code, diffs, tool calls), T (steer, cancel, retry,
  /// sessions, resume, resize, quit), M (permission modes and statusline).
  row: "G" | "C" | "S" | "T" | "M";
  title: string;
  cols: number;
  rows: number;
  args?: string[];
  settings?: object;
  /// The model catalog the case's fake provider serves (FX's `/models` catalog and XFX's
  /// profile `model_metadata`); the first model is the configured one.
  models?: string[];
  /// The catalog entries with the capabilities each model declares (reasoning effort
  /// levels, Fast and Ultrafast mode), served to FX and XFX's gateway route at
  /// `/coding-agent/v1/models`.
  catalog?: CatalogModel[];
  /// The provider XFX runs on for the case: the default `omlx` chat-completions
  /// connection, or `gateway` (FX's AI Gateway route with the same loopback fake).
  xfxProvider?: "omlx" | "gateway";
  /// Runs inside the case run directory before FX launches.
  setup?: (ctx: SetupContext) => void | Promise<void>;
  run(ctx: CaseContext): Promise<void>;
};

async function waitText(s: Session, text: string | RegExp): Promise<void> {
  await s.waitForText(text);
  await s.settle(400);
}

async function cp(s: Session, name: string, quietMs?: number): Promise<void> {
  await s.checkpoint(name, quietMs);
}

/// The profile settings.json a case run wrote, parsed.
function settingsOf(run: Run): Record<string, unknown> {
  return JSON.parse(readFileSync(join(run.fxHome, "settings.json"), "utf8")) as Record<string, unknown>;
}

/// The newest model-turn request body the fake gateway recorded (skipping title
/// generation and safety-review side calls), parsed.
function lastTurnBody(s: Session): Record<string, unknown> {
  for (let index = s.gateway.bodies.length - 1; index >= 0; index -= 1) {
    const raw = s.gateway.bodies[index]!;
    if (raw.includes("Generate a short title") || raw.includes('"permission_decision"')) continue;
    return JSON.parse(raw) as Record<string, unknown>;
  }
  throw new Error("no model turn request recorded by the gateway");
}

/// A nested object at `key`, or an empty record.
function objectAt(value: Record<string, unknown> | undefined, key: string): Record<string, unknown> {
  const found = value?.[key];
  return found !== undefined && found !== null && typeof found === "object" && !Array.isArray(found)
    ? (found as Record<string, unknown>)
    : {};
}

const PROMPT_REPLY = "replies settle the turn";

export const cases: CaseDef[] = [
  // --- Startup, idle, help, pickers and overlays (row G) --------------------
  {
    id: "G01-boot-idle-80x24",
    row: "G",
    title: "bare fx boots idle at 80x24: welcome, composer, auto statusline",
    cols: 80,
    rows: 24,
    async run({ s }) {
      await cp(s, "idle");
    },
  },
  {
    id: "G02-boot-idle-160x40",
    row: "G",
    title: "bare fx boots idle at 160x40",
    cols: 160,
    rows: 40,
    async run({ s }) {
      await cp(s, "idle");
    },
  },
  {
    id: "G03-slash-picker-80x24",
    row: "G",
    title: "the slash command completion menu under a typed /",
    cols: 80,
    rows: 24,
    async run({ s }) {
      await s.write("/");
      await s.waitForText("commands");
      await cp(s, "slash-menu");
      await s.write("\x1b");
      await s.settle();
      await cp(s, "closed");
    },
  },
  {
    id: "G04-help-menu",
    row: "G",
    title: "/help opens the Commands 37 overlay with category tabs",
    cols: 100,
    rows: 30,
    async run({ s }) {
      await s.write("/help");
      await s.write("\r");
      await waitText(s, "Commands 37");
      await cp(s, "help-all");
      await s.write("\t");
      await s.settle();
      await cp(s, "help-next-category");
      await s.write("\x1b");
      await s.settle();
      await cp(s, "closed");
    },
  },
  {
    id: "G05-settings-overlay",
    row: "G",
    title: "/settings opens the Settings 15 overlay",
    cols: 100,
    rows: 30,
    async run({ s }) {
      await s.write("/settings");
      await s.write("\r");
      await waitText(s, "Settings 15");
      await cp(s, "settings");
      await s.write("\x1b");
      await s.settle();
      await cp(s, "closed");
    },
  },
  {
    id: "G06-model-picker",
    row: "G",
    title: "/model opens the model picker with the provider catalog",
    cols: 100,
    rows: 30,
    async run({ s }) {
      await s.write("/model");
      await s.write("\r");
      await waitText(s, "Provider catalog");
      await cp(s, "models");
      await s.write("\x1b");
      await s.settle();
      await cp(s, "closed");
    },
  },
  {
    id: "G07-theme-picker-and-switch",
    row: "G",
    title: "/theme lists the themes, then /theme geist and /theme fx switch them",
    cols: 100,
    rows: 30,
    async run({ s }) {
      await s.write("/theme");
      await s.write("\r");
      await waitText(s, "grays and teal");
      await cp(s, "theme-list");
      await s.write("\x1b");
      await s.settle();
      await s.write("\x15");
      await s.settle();
      await s.write("/theme geist");
      await s.write("\r");
      await waitText(s, "theme: geist");
      await cp(s, "theme-geist");
      await s.write("/theme fx");
      await s.write("\r");
      await waitText(s, "theme: fx");
      await cp(s, "theme-fx-restored");
    },
  },
  {
    id: "G08-overlays-agents-skills-mcp-permissions",
    row: "G",
    title: "/agents, /skills, /mcp and /permissions overlays and Esc close",
    cols: 100,
    rows: 30,
    async run({ s }) {
      await s.write("/agents");
      await s.write("\r");
      await waitText(s, "Agents 1");
      await cp(s, "agents");
      await s.write("\x1b");
      await s.settle();
      await s.write("/skills");
      await s.write("\r");
      await waitText(s, "no skills.");
      await cp(s, "skills");
      await s.write("\x1b");
      await s.settle();
      await s.write("/mcp");
      await s.write("\r");
      await waitText(s, "no MCP servers.");
      await cp(s, "mcp");
      await s.write("\x1b");
      await s.settle();
      await s.write("/permissions");
      await s.write("\r");
      await waitText(s, "Configured rules");
      await cp(s, "permissions");
      await s.write("\x1b");
      await s.settle();
      await cp(s, "closed");
    },
  },
  {
    id: "G09-idle-command-notices",
    row: "G",
    title: "idle /rename, /compact, /fork and /resume show their notices",
    cols: 100,
    rows: 30,
    async run({ s }) {
      await s.write("/rename");
      await s.write("\r");
      await waitText(s, "nothing to name yet");
      await cp(s, "rename");
      await s.write("/compact");
      await s.write("\r");
      await waitText(s, "No context to compact.");
      await cp(s, "compact");
      await s.write("/fork");
      await s.write("\r");
      await waitText(s, "nothing to fork yet");
      await cp(s, "fork");
      await s.write("/resume");
      await s.write("\r");
      await waitText(s, "No sessions found.");
      await cp(s, "resume");
      await s.write("\x1b");
      await s.settle();
      await cp(s, "closed");
    },
  },

  // --- Permission modes and statusline (row M) --------------------------------
  {
    id: "M01-full-access-idle",
    row: "M",
    title: "--full-access starts in full access: statusline mode and notice",
    cols: 100,
    rows: 24,
    args: ["--full-access"],
    async run({ s }) {
      await cp(s, "idle");
    },
  },
  {
    id: "M02-yolo-alias-idle",
    row: "M",
    title: "--yolo is an alias for --full-access",
    cols: 100,
    rows: 24,
    args: ["--yolo"],
    async run({ s }) {
      await cp(s, "idle");
    },
  },
  {
    id: "M03-ask-idle",
    row: "M",
    title: "--ask starts in ask mode",
    cols: 100,
    rows: 24,
    args: ["--ask"],
    async run({ s }) {
      await cp(s, "idle");
    },
  },
  {
    id: "M04-auto-idle",
    row: "M",
    title: "--auto starts in auto mode",
    cols: 100,
    rows: 24,
    args: ["--auto"],
    async run({ s }) {
      await cp(s, "idle");
    },
  },
  {
    id: "M05-permissions-switching",
    row: "M",
    title: "/permissions full-access, ask, auto and reset switch the statusline",
    cols: 100,
    rows: 24,
    async run({ s }) {
      await cp(s, "idle");
      await s.write("/permissions full-access");
      await s.write("\r");
      await waitText(s, "Full access enabled: fx permission checks disabled");
      await cp(s, "full-access");
      await s.write("/permissions ask");
      await s.write("\r");
      await waitText(s, "permissions: mode set to ask");
      await cp(s, "ask");
      await s.write("/permissions auto");
      await s.write("\r");
      await waitText(s, "auto ·");
      await cp(s, "auto");
      await s.write("/permissions reset");
      await s.write("\r");
      await waitText(s, "permissions reset to");
      await cp(s, "reset");
    },
  },
  {
    id: "M06-shift-tab-mode-cycle",
    row: "M",
    title: "Shift+Tab cycles the permission mode from auto through full access and ask",
    cols: 100,
    rows: 24,
    async run({ s }) {
      await cp(s, "idle-auto");
      await s.write("\x1b[Z");
      await waitText(s, "full access ·");
      await cp(s, "full-access");
      await s.write("\x1b[Z");
      await waitText(s, "ask ·");
      await cp(s, "ask");
      await s.write("\x1b[Z");
      await waitText(s, "auto ·");
      await cp(s, "auto");
    },
  },
  {
    id: "M07-auto-classifier-shell",
    row: "M",
    title: "default auto mode runs a shell tool call through the classifier without a prompt",
    cols: 100,
    rows: 24,
    async run({ s }) {
      s.gateway.queue(new Reply([shellCall("auto_1", "printf auto-classified > auto.txt; printf auto-ok")]));
      s.gateway.queue(new Reply([{ text: "AUTO_TOOL_DONE" }]));
      await s.submit("run a command");
      await waitText(s, "AUTO_TOOL_DONE");
      if (s.gateway.classifierCount() < 1) throw new Error("auto mode ran no permission_decision safety review");
      await cp(s, "final");
    },
  },

  // --- Compose, paste, edit, history, external editor (row C) ----------------
  {
    id: "C01-compose-wrap-edit-multiline",
    row: "C",
    title: "a wrapped draft, cursor edits, word delete, newline and Unicode in the composer",
    cols: 80,
    rows: 24,
    async run({ s }) {
      await s.write(
        "alpha beta gamma delta epsilon zeta eta theta iota kappa lambda mu nu xi omicron pi rho sigma tau upsilon phi",
      );
      await s.settle();
      await cp(s, "wrapped-draft");
      await s.write("\x1b[D\x1b[D\x1b[D");
      await s.write("X");
      await s.settle();
      await cp(s, "cursor-edit");
      await s.write("\x17");
      await s.settle();
      await cp(s, "delete-word");
      await s.write("\n");
      await s.write("second line 世界");
      await s.settle();
      await cp(s, "multiline-unicode");
      // Ctrl+C clears a non-empty draft and arms the exit hint; typing after
      // it disarms the hint.
      await s.ctrlC();
      await waitText(s, "press ctrl+c again to exit");
      await cp(s, "cleared");
      s.gateway.queue(new Reply([{ text: "COMPOSE_OK" }]));
      await s.submit("final prompt");
      await waitText(s, "COMPOSE_OK");
      await cp(s, "submitted");
    },
  },
  {
    id: "C02-bracketed-paste",
    row: "C",
    title: "a bracketed paste with multiline text and wide characters reaches the composer and the prompt row",
    cols: 80,
    rows: 24,
    async run({ s }) {
      s.gateway.queue(new Reply([{ text: "PASTE_OK" }]));
      const paste = Buffer.concat([
        Buffer.from("\x1b[200~", "utf8"),
        Buffer.from("héllo 世界\nsecond line 😀", "utf8"),
        Buffer.from("\x1b[201~", "utf8"),
      ]);
      await s.write(paste);
      await s.settle();
      await cp(s, "pasted");
      await s.write("\r");
      await waitText(s, "PASTE_OK");
      await cp(s, "answered");
    },
  },
  {
    id: "C03-prompt-history-recall",
    row: "C",
    title: "Up and Down recall earlier prompts in the composer after two turns",
    cols: 80,
    rows: 24,
    async run({ s }) {
      s.gateway.queue(new Reply([{ text: "FIRST_REPLY" }]));
      s.gateway.queue(new Reply([{ text: "SECOND_REPLY" }]));
      await s.submit("first prompt");
      await waitText(s, "FIRST_REPLY");
      await cp(s, "turn1");
      await s.submit("second prompt");
      await waitText(s, "SECOND_REPLY");
      await cp(s, "turn2");
      // The first Up recalls the newest prompt with the cursor at its end;
      // the second moves the cursor to the draft start; the third recalls the
      // older prompt.
      await s.write("\x1b[A");
      await s.settle();
      await cp(s, "history-up-1-newest");
      await s.write("\x1b[A");
      await s.settle();
      await cp(s, "history-up-2-cursor-start");
      await s.write("\x1b[A");
      await s.settle();
      await cp(s, "history-up-3-older");
      await s.write("\x1b[B");
      await s.settle();
      await cp(s, "history-down-1-newer");
    },
  },
  {
    id: "C04-external-editor",
    row: "C",
    title: "Ctrl+G runs EDITOR over the composer and returns its text",
    cols: 80,
    rows: 24,
    setup({ run, env }) {
      const script = join(run.tmp, "editor.sh");
      writeFileSync(script, "#!/bin/sh\nprintf 'edited from editor\\nsecond line\\n' > \"$1\"\n");
      chmodSync(script, 0o755);
      env.EDITOR = script;
    },
    async run({ s }) {
      await s.write("draft text");
      await s.settle();
      await s.write("\x07");
      await waitText(s, "edited from editor");
      await cp(s, "editor-returned");
      s.gateway.queue(new Reply([{ text: "EDITOR_OK" }]));
      await s.write("\r");
      await waitText(s, "EDITOR_OK");
      await cp(s, "submitted");
    },
  },

  // --- Stream Markdown, code, diffs and tool calls (row S) --------------------
  {
    id: "S01-markdown-rendering",
    row: "S",
    title: "a streamed Markdown reply: heading, inline styles, links, lists, quote and code fence",
    cols: 100,
    rows: 40,
    async run({ s }) {
      s.gateway.queue(
        new Reply([
          {
            text:
              "# Heading one\n\n" +
              "Some **bold** and *italic* and `inline` and [link](https://example.com).\n\n" +
              "- bullet a\n- bullet b with a long line that wraps at some point because it is long enough to exceed the eighty column width\n\n" +
              "1. first\n2. second\n\n" +
              "> quoted text\n\n" +
              "```zig\nconst x = 1;\nfn main() void {}\n```\nDone.",
          },
        ]),
      );
      await s.submit("show markdown");
      await waitText(s, "Done.");
      await cp(s, "rendered");
    },
  },
  {
    id: "S02-coding-turn-full-access",
    row: "S",
    title: "a real coding turn in full access: write_file, edit_file, shell and final reply",
    cols: 100,
    rows: 30,
    args: ["--full-access"],
    async run({ s }) {
      s.gateway.queue(new Reply([{ text: "I will edit note.txt and check it." }, writeFileCall("w1", "note.txt", "hello\nworld\n")]));
      s.gateway.queue(new Reply([editFileCall("e1", "note.txt", "world", "fx world\nsecond line")]));
      s.gateway.queue(new Reply([shellCall("sh1", "wc -l note.txt && cat note.txt")]));
      s.gateway.queue(new Reply([{ text: "CODING_TURN_DONE" }]));
      await s.submit("update note.txt and check it");
      await waitText(s, "CODING_TURN_DONE");
      await cp(s, "final");
    },
  },
  {
    id: "S03-tool-error-and-shell-output",
    row: "S",
    title: "a failing shell command and a missing-file read show their result rows",
    cols: 100,
    rows: 30,
    args: ["--full-access"],
    async run({ s }) {
      s.gateway.queue(new Reply([shellCall("fail1", "printf out-line; printf err-line >&2; exit 3")]));
      s.gateway.queue(new Reply([readFileCall("read1", "missing.txt")]));
      s.gateway.queue(new Reply([{ text: "ERRORS_SHOWN" }]));
      await s.submit("run a failing command and read a missing file");
      await waitText(s, "ERRORS_SHOWN");
      await cp(s, "final");
    },
  },
  {
    id: "S04-approval-shell-ask",
    row: "S",
    title: "in ask mode a shell call opens the approval screen and choice 1 allows it",
    cols: 100,
    rows: 30,
    args: ["--ask"],
    async run({ s }) {
      s.gateway.queue(new Reply([shellCall("ask1", "printf hello > approved.txt; echo done")]));
      s.gateway.queue(new Reply([{ text: "APPROVAL_DONE" }]));
      await s.submit("make the file");
      await waitText(s, "Permission needed · Choose one");
      await cp(s, "approval");
      await s.write("1");
      await waitText(s, "APPROVAL_DONE");
      await cp(s, "final");
    },
  },
  {
    id: "S05-question-tool",
    row: "S",
    title: "ask_user_question opens the question panel and choice 1 resolves it",
    cols: 100,
    rows: 30,
    args: ["--full-access"],
    async run({ s }) {
      s.gateway.queue(
        new Reply([
          {
            tool: {
              id: "q1",
              name: "ask_user_question",
              input: {
                questions: [
                  { question: "Pick one?", options: [{ label: "Alpha", description: "first" }, { label: "Beta" }] },
                ],
              },
            },
          },
        ]),
      );
      s.gateway.queue(new Reply([{ text: "QUESTION_DONE" }]));
      await s.submit("ask me");
      await waitText(s, "Pick one?");
      await cp(s, "question");
      await s.write("1");
      await waitText(s, "QUESTION_DONE");
      await cp(s, "final");
    },
  },
  {
    id: "S06-streaming-partial",
    row: "S",
    title: "a held reply shows its partial Markdown and activity row before the rest arrives",
    cols: 100,
    rows: 30,
    args: ["--full-access"],
    async run({ s }) {
      const hold = gate();
      s.gateway.queue(new Reply([{ text: "First **part**" }, { hold: hold.promise }]));
      await s.submit("stream it");
      await waitText(s, "First part");
      await cp(s, "partial");
      hold.open();
      // The held Reply stream ends without a second part; its finish event
      // completes the turn.
      await s.waitFor(() => s.gateway.requestCount() >= 1, "the streamed reply");
      await s.settle(600);
      await cp(s, "completed");
    },
  },
  {
    id: "S07-provider-error",
    row: "S",
    title: "a provider 400 rejection shows the error body and the Esc hint",
    cols: 100,
    rows: 30,
    async run({ s }) {
      s.gateway.queueResponse(
        () =>
          new Response(JSON.stringify({ error: "bad request fixture" }), {
            status: 400,
            headers: { "content-type": "application/json" },
          }),
      );
      await s.submit("hi");
      await waitText(s, "The provider rejected this request");
      await cp(s, "rejected");
    },
  },
  {
    id: "S08-retry-recovers",
    row: "S",
    title: "a 500 reply retries and the second reply completes the turn",
    cols: 100,
    rows: 30,
    async run({ s }) {
      s.gateway.queueResponse(() => new Response(JSON.stringify({ error: "server error fixture" }), { status: 500 }));
      s.gateway.queue(new Reply([{ text: "RECOVERED" }]));
      await s.submit("hi");
      await waitText(s, "RECOVERED");
      await cp(s, "recovered");
    },
  },

  // --- Steer, cancel, retry, switch, resume, resize, quit (row T) ------------
  {
    id: "T01-steer-mid-turn",
    row: "T",
    title: "typing and Enter while a reply streams queues a steering message row",
    cols: 100,
    rows: 30,
    args: ["--full-access"],
    async run({ s }) {
      const first = gate();
      const second = gate();
      s.gateway.queue(new Reply([{ text: "PARTIAL_STEER" }, { hold: first.promise }]));
      s.gateway.queue(new Reply([{ text: "AFTER_STEER_PARTIAL" }, { hold: second.promise }]));
      await s.submit("first question");
      await waitText(s, "PARTIAL_STEER");
      await cp(s, "streaming");
      await s.write("steer message");
      await s.write("\r");
      await waitText(s, "AFTER_STEER_PARTIAL");
      await waitText(s, "┃ steer message");
      await cp(s, "steer-taken");
      second.open();
      await s.settle(600);
      await cp(s, "steered-turn-done");
    },
  },
  {
    id: "T02-cancel-escape",
    row: "T",
    title: "Esc arms the interrupt hint and a second Esc cancels the streaming turn",
    cols: 100,
    rows: 30,
    args: ["--full-access"],
    async run({ s }) {
      const hold = gate();
      s.gateway.queue(new Reply([{ text: "PARTIAL_CANCEL" }, { hold: hold.promise }]));
      await s.submit("cancel me");
      await waitText(s, "PARTIAL_CANCEL");
      await cp(s, "streaming");
      await s.write("\x1b");
      // FX's armed interrupt lasts 1000 ms (gesture_state.escape_interrupt_window_ms),
      // so the checkpoint waits only a frame and the second Esc follows at once.
      await s.waitForText("esc again to interrupt");
      await cp(s, "esc-armed", 30);
      await s.write("\x1b");
      await waitText(s, "Cancelled · What can fx do differently?");
      await cp(s, "cancelled");
    },
  },
  {
    id: "T03-cancel-ctrl-c",
    row: "T",
    title: "Ctrl+C during a streaming turn cancels it and shows the exit hint",
    cols: 100,
    rows: 30,
    args: ["--full-access"],
    async run({ s }) {
      const hold = gate();
      s.gateway.queue(new Reply([{ text: "PARTIAL_CTRLC" }, { hold: hold.promise }]));
      await s.submit("cancel me too");
      await waitText(s, "PARTIAL_CTRLC");
      await cp(s, "streaming");
      await s.ctrlC();
      await waitText(s, "Cancelled · What can fx do differently?");
      await cp(s, "cancelled");
    },
  },
  {
    id: "T04-resize-mid-turn",
    row: "T",
    title: "a resize while a reply streams reflows the partial reply, then a shrink reflows the final screen",
    cols: 80,
    rows: 24,
    args: ["--full-access"],
    async run({ s }) {
      const hold = gate();
      s.gateway.queue(
        new Reply([
          { text: "Resize **partial** line with enough words to wrap differently at eighty and at one forty columns." },
          { hold: hold.promise },
        ]),
      );
      await s.submit("resize test");
      await waitText(s, "Resize partial line");
      await cp(s, "streaming-80x24");
      await s.resize(140, 36);
      await cp(s, "resized-140x36");
      hold.open();
      await s.waitFor(() => s.gateway.requestCount() >= 1, "the streamed reply");
      await s.settle(600);
      await cp(s, "completed-140x36");
      await s.resize(80, 24);
      await cp(s, "shrunk-80x24");
    },
  },
  {
    id: "T05-continue-session",
    row: "T",
    title: "-c continues the workspace's remembered session with its earlier turn on screen",
    cols: 100,
    rows: 30,
    args: ["-c"],
    async setup({ preSession }) {
      await preSession({ prompt: "alpha prompt", reply: "ALPHA_REPLY" });
    },
    async run({ s }) {
      await cp(s, "restored");
      s.gateway.queue(new Reply([{ text: "BETA_REPLY" }]));
      await s.submit("beta prompt");
      await waitText(s, "BETA_REPLY");
      await cp(s, "continued");
    },
  },
  {
    id: "T06-resume-picker",
    row: "T",
    title: "/resume lists the workspace session and Enter resumes it",
    cols: 100,
    rows: 30,
    async setup({ preSession }) {
      await preSession({ prompt: "remembered prompt", reply: "REMEMBERED_REPLY" });
    },
    async run({ s }) {
      await s.write("/resume");
      await s.write("\r");
      await waitText(s, "Sessions 1");
      await cp(s, "sessions-list");
      await s.write("\r");
      await waitText(s, "resumed");
      await cp(s, "resumed");
    },
  },
  {
    id: "T07-compact-with-context",
    row: "T",
    title: "/compact summarizes the conversation and shows the compacted notice",
    cols: 100,
    rows: 30,
    args: ["-c"],
    async setup({ preSession }) {
      await preSession({ prompt: "compact prompt", reply: "COMPACT_REPLY" });
    },
    async run({ s }) {
      await cp(s, "restored");
      s.gateway.queue(new Reply([{ text: "SECOND_REPLY" }]));
      await s.submit("second prompt");
      await waitText(s, "SECOND_REPLY");
      await cp(s, "two-turns");
      s.gateway.queue(new Reply([{ text: "SUMMARY_OF_CONTEXT" }]));
      await s.write("/compact");
      await s.write("\r");
      await waitText(s, /Context compacted|No context to compact/);
      await s.settle(900);
      await cp(s, "compacted");
    },
  },
  {
    id: "T08-fork-session",
    row: "T",
    title: "/fork forks the session and announces the new session",
    cols: 100,
    rows: 30,
    args: ["-c"],
    async setup({ preSession }) {
      await preSession({ prompt: "fork prompt", reply: "FORK_REPLY" });
    },
    async run({ s }) {
      await cp(s, "restored");
      await s.write("/fork");
      await s.write("\r");
      await waitText(s, /forked|Forked|fork/);
      await cp(s, "forked");
    },
  },
  {
    id: "T09-new-session",
    row: "T",
    title: "/new clears the transcript and usage and the next prompt starts a new session",
    cols: 100,
    rows: 30,
    args: ["-c"],
    async setup({ preSession }) {
      await preSession({ prompt: "old prompt", reply: "OLD_REPLY" });
    },
    async run({ s }) {
      await cp(s, "restored");
      await s.write("/new");
      await s.write("\r");
      await s.waitFor(() => {
        const pane = s.tmux.capturePane();
        return !pane.includes("old prompt") && pane.includes("┃");
      }, "/new to clear the transcript to the idle screen");
      await s.settle();
      await cp(s, "new-session");
      s.gateway.queue(new Reply([{ text: "FRESH_REPLY" }]));
      await s.submit("fresh prompt");
      await waitText(s, "FRESH_REPLY");
      await cp(s, "fresh-turn");
    },
  },
  {
    id: "T10-wide-narrow-reflow",
    row: "T",
    title: "a finished reply reflows when the terminal narrows and widens",
    cols: 120,
    rows: 32,
    async run({ s }) {
      s.gateway.queue(
        new Reply([{ text: "A paragraph with **bold** words and a long sentence that wraps at one twenty columns and then again when the terminal narrows to sixty columns." }]),
      );
      await s.submit("reflow");
      await waitText(s, "narrows to sixty columns");
      await cp(s, "wide-120x32");
      await s.resize(60, 20);
      await cp(s, "narrow-60x20");
      await s.resize(120, 32);
      await cp(s, "wide-again-120x32");
    },
  },
  {
    id: "T11-quit-ctrl-c-restore",
    row: "T",
    title: "Ctrl+C on an idle composer shows the exit hint, then exits and restores the terminal",
    cols: 100,
    rows: 24,
    async run({ s }) {
      s.gateway.queue(new Reply([{ text: PROMPT_REPLY }]));
      await s.submit("hello");
      await waitText(s, PROMPT_REPLY);
      await cp(s, "turn-done");
      await s.ctrlC();
      await waitText(s, "press ctrl+c again to exit");
      await cp(s, "exit-armed");
      await s.write("\x03");
      await s.waitExit();
      // The final screen is replayed after the exit; the modes tmux reports
      // are stored on the session.
    },
  },

  // --- Session fixtures (FX v1 sessions) --------------------------------------
  {
    id: "F01-v1-plain-resume",
    row: "T",
    title: "a v1 plain session fixture's three sessions list in /resume and resume",
    cols: 100,
    rows: 30,
    setup({ copyFixture }) {
      copyFixture("plain", 3);
    },
    async run({ s }) {
      await s.write("/resume");
      await s.write("\r");
      await waitText(s, "Sessions 3");
      await cp(s, "sessions-list");
      await s.write("\r");
      await waitText(s, "session resumed");
      await cp(s, "resumed");
    },
  },
  {
    id: "F02-v1-cancelled-resume",
    row: "T",
    title: "a v1 cancelled-turn session fixture resumes with its cancelled history",
    cols: 100,
    rows: 30,
    args: ["-c"],
    setup({ copyFixture }) {
      copyFixture("cancelled", 1);
    },
    async run({ s }) {
      await cp(s, "restored");
    },
  },
  {
    id: "F03-v1-unfinished-resume",
    row: "T",
    title: "a v1 unfinished-turn session fixture resumes and recovers its history",
    cols: 100,
    rows: 30,
    args: ["-r", "ckpGrV2Zj6ZA"],
    setup({ copyFixture }) {
      copyFixture("unfinished", 1);
    },
    async run({ s }) {
      await cp(s, "restored");
    },
  },
  {
    id: "F04-v1-remembered-resume",
    row: "T",
    title: "a v1 remembered-session fixture resumes the remembered workspace session",
    cols: 100,
    rows: 30,
    args: ["-c"],
    setup({ copyFixture }) {
      copyFixture("remembered", 1);
    },
    async run({ s }) {
      await cp(s, "restored");
    },
  },
  {
    id: "F05-v1-rules-permissions",
    row: "T",
    title: "a v1 saved-rules session fixture shows its saved permission rules in /permissions",
    cols: 100,
    rows: 30,
    args: ["-c"],
    setup({ copyFixture }) {
      copyFixture("rules", 1);
    },
    async run({ s }) {
      await cp(s, "restored");
      await s.write("/permissions");
      await s.write("\r");
      await waitText(s, "Saved rules");
      await cp(s, "permissions");
    },
  },
  {
    id: "F06-v1-image-history",
    row: "T",
    title: "a v1 session fixture with a prompt image resumes with its history",
    cols: 100,
    rows: 30,
    args: ["-r", "arwP9DL8vAJq"],
    setup({ copyFixture }) {
      copyFixture("image", 1);
    },
    async run({ s }) {
      await cp(s, "restored");
    },
  },
  {
    id: "F07-status-panel",
    row: "G",
    title: "/status shows the runtime configuration and the saved session id",
    cols: 100,
    rows: 30,
    args: ["-c"],
    async setup({ preSession }) {
      await preSession({ prompt: "status prompt", reply: "STATUS_REPLY" });
    },
    async run({ s }) {
      await cp(s, "restored");
      await s.write("/status");
      await s.write("\r");
      await waitText(s, "Step limit");
      await cp(s, "status");
      await s.write("\x1b");
      await s.settle();
      await cp(s, "closed");
    },
  },
  // --- Pickers, settings, theme files and fork (XFX-2 pickers/theme/fork lane) ---------
  // --- Model controls: reasoning effort, fast/ultrafast and catalog discovery ---------
  {
    id: "G13-model-picker-effort-persist",
    row: "G",
    title: "/model picks a model with reasoning levels, the effort column picks high, and the next turn sends it",
    cols: 100,
    rows: 30,
    models: ["openai/gpt-5", "openai/gpt-5-mini"],
    catalog: [
      { id: "openai/gpt-5", reasoning: ["low", "medium", "high", "xhigh"] },
      { id: "openai/gpt-5-mini", reasoning: ["low", "medium", "high"] },
    ],
    xfxProvider: "gateway",
    async run({ s, run }) {
      await s.write("/model");
      await s.write("\r");
      await waitText(s, "Provider catalog");
      await cp(s, "picker");
      await s.write("\x1b[B");
      await s.settle(200);
      await cp(s, "picker-second-model");
      await s.write("\r");
      await s.settle(300);
      await cp(s, "effort-column");
      await s.write("\x1b[B");
      await s.write("\x1b[B");
      await s.write("\x1b[B");
      await s.settle(200);
      await cp(s, "effort-column-high");
      await s.write("\r");
      await waitText(s, "Switched to openai/gpt-5-mini (effort: high, speed: normal)");
      await cp(s, "picked");
      const saved = settingsOf(run);
      if (saved.effort !== "high") throw new Error(`settings effort after the pick: ${JSON.stringify(saved.effort)}`);
      if (objectAt(saved, "models").gateway !== "openai/gpt-5-mini") throw new Error(`settings models.gateway: ${JSON.stringify(objectAt(saved, "models"))}`);
      if (saved.fast_mode_model_bound !== true) throw new Error(`settings fast_mode_model_bound: ${JSON.stringify(saved.fast_mode_model_bound)}`);
      s.gateway.queue(new Reply([{ text: "PICKED_REPLY" }]));
      await s.submit("after the pick");
      await waitText(s, "PICKED_REPLY");
      await cp(s, "turn-after-pick");
      const turn = lastTurnBody(s);
      if (turn.reasoning !== "high") throw new Error(`request reasoning after the pick: ${JSON.stringify(turn.reasoning)}`);
    },
  },
  {
    id: "G14-effort-command",
    row: "G",
    title: "/effort lists the model's levels, sets one, reports an unknown one and returns to default",
    cols: 100,
    rows: 30,
    models: ["openai/gpt-5"],
    catalog: [{ id: "openai/gpt-5", reasoning: ["low", "medium", "high", "xhigh"] }],
    xfxProvider: "gateway",
    async run({ s, run }) {
      await s.write("/effort");
      await s.write("\r");
      await waitText(s, "Effort 5");
      await cp(s, "effort-menu");
      await s.write("\x1b[B");
      await s.write("\x1b[B");
      await s.write("\x1b[B");
      await s.settle(200);
      await cp(s, "effort-menu-high");
      await s.write("\r");
      await waitText(s, "Reasoning effort set to high for openai/gpt-5");
      await cp(s, "effort-set");
      if (settingsOf(run).effort !== "high") throw new Error(`settings effort after /effort high: ${JSON.stringify(settingsOf(run).effort)}`);
      await s.write("/effort default");
      await s.write("\r");
      await waitText(s, "Reasoning effort set to default for openai/gpt-5");
      await cp(s, "effort-default");
      if (settingsOf(run).effort !== "auto") throw new Error(`settings effort after /effort default: ${JSON.stringify(settingsOf(run).effort)}`);
      await s.write("/effort bogus");
      await s.write("\r");
      await waitText(s, "bogus is not available for openai/gpt-5");
      await cp(s, "effort-unknown");
    },
  },
  {
    id: "G15-fast-mode-settings",
    row: "G",
    title: "/settings Fast mode and /ultrafast turn the speed on, the statusline marks it and the request carries it",
    cols: 100,
    rows: 30,
    models: ["openai/gpt-5"],
    catalog: [{ id: "openai/gpt-5", reasoning: ["low", "medium", "high"], fast: true, ultrafast: true }],
    xfxProvider: "gateway",
    async run({ s, run }) {
      await s.write("/settings");
      await s.write("\r");
      await waitText(s, "Settings 15");
      for (let step = 0; step < 8; step += 1) await s.write("\x1b[B");
      await s.settle(200);
      await cp(s, "fast-row");
      await s.write("\x1b[C");
      await waitText(s, "fast: on");
      await cp(s, "fast-on");
      // The launch's model came from FX_MODEL (a process override), so Fast mode applies
      // to this run but is not saved (`session_commands.savesModeChange`).
      if ("fast_mode" in settingsOf(run)) throw new Error(`settings fast_mode after the override-run toggle: ${JSON.stringify(settingsOf(run).fast_mode)}`);
      await s.write("\x1b[B");
      await s.settle(150);
      await s.write("\x1b[C");
      await waitText(s, "ultrafast: requested on");
      await cp(s, "ultrafast-on");
      await s.write("\x1b");
      await s.settle();
      await cp(s, "ultrafast-on-closed");
      s.gateway.queue(new Reply([{ text: "ULTRAFAST_REPLY" }]));
      await s.submit("with ultrafast");
      await waitText(s, "ULTRAFAST_REPLY");
      await cp(s, "turn-ultrafast");
      const ultrafastTurn = lastTurnBody(s);
      const ultraOptions = objectAt(ultrafastTurn, "providerOptions");
      if (objectAt(ultraOptions, "openai").serviceTier !== "ultrafast") {
        throw new Error(`ultrafast request providerOptions.openai.serviceTier: ${JSON.stringify(ultraOptions)}`);
      }
      if (JSON.stringify(objectAt(ultraOptions, "gateway").only) !== JSON.stringify(["openai"])) {
        throw new Error(`ultrafast request providerOptions.gateway.only: ${JSON.stringify(objectAt(ultraOptions, "gateway"))}`);
      }
      if (objectAt(ultraOptions, "gateway").speed !== undefined) throw new Error("ultrafast request also asked for fast speed");
      await s.write("/fast on");
      await s.write("\r");
      await waitText(s, "fast: on");
      await cp(s, "fast-on-again");
      s.gateway.queue(new Reply([{ text: "FAST_REPLY" }]));
      await s.submit("with fast");
      await waitText(s, "FAST_REPLY");
      await cp(s, "turn-fast");
      const fastTurn = lastTurnBody(s);
      const fastOptions = objectAt(fastTurn, "providerOptions");
      if (objectAt(fastOptions, "gateway").speed !== "fast") {
        throw new Error(`fast request providerOptions.gateway.speed: ${JSON.stringify(fastOptions)}`);
      }
      if (objectAt(fastOptions, "openai").serviceTier !== undefined) throw new Error("fast request also asked for the ultrafast tier");
    },
  },
  {
    id: "G16-provider-catalog",
    row: "G",
    title: "/model lists the models the provider catalog serves and picks one only the server lists",
    cols: 100,
    rows: 30,
    models: ["openai/gpt-5"],
    catalog: [{ id: "openai/gpt-5", reasoning: ["low", "medium", "high", "xhigh"] }, { id: "openai/gpt-5-mini" }],
    xfxProvider: "gateway",
    async run({ s, run }) {
      await s.write("/model");
      await s.write("\r");
      await waitText(s, "Provider catalog");
      await cp(s, "catalog-models");
      await s.write("\x1b[B");
      await s.settle(200);
      await cp(s, "catalog-second-model");
      await s.write("\r");
      await waitText(s, "Switched to openai/gpt-5-mini (effort: default, speed: normal)");
      await cp(s, "picked-discovered-model");
      if (objectAt(settingsOf(run), "models").gateway !== "openai/gpt-5-mini") {
        throw new Error(`settings models.gateway after picking the discovered model: ${JSON.stringify(objectAt(settingsOf(run), "models"))}`);
      }
    },
  },
  {
    id: "G10-picker-applies-model",
    row: "G",
    title: "/model Enter picks the second catalog model, announces it and updates the statusline",
    cols: 100,
    rows: 30,
    models: ["openai/gpt-5", "openai/gpt-5-mini"],
    setup({ env }) {
      // FX's process model override (FX_MODEL) is set by the capture driver; both programs
      // name it in the saved-to-settings notice when it is set.
      env.FX_MODEL = "openai/gpt-5";
    },
    async run({ s }) {
      await s.write("/model");
      await s.write("\r");
      await waitText(s, "Provider catalog");
      await cp(s, "picker");
      await s.write("\x1b[B");
      await s.settle(200);
      await cp(s, "picker-second-model");
      await s.write("\r");
      await waitText(s, "Switched to openai/gpt-5-mini");
      await cp(s, "picked");
    },
  },
  {
    id: "G11-settings-toggle-persists",
    row: "G",
    title: "/settings Right toggles the statusline rows, saves them and the statusline changes",
    cols: 100,
    rows: 30,
    async run({ s }) {
      s.gateway.queue(new Reply([{ text: "FIRST_REPLY" }]));
      await s.submit("first prompt");
      await waitText(s, "FIRST_REPLY");
      await cp(s, "turn");
      await s.write("/settings");
      await s.write("\r");
      await waitText(s, "Settings 15");
      await s.write("\x1b[B");
      await s.settle(150);
      await s.write("\x1b[C");
      await waitText(s, "statusline: session: on");
      await cp(s, "session-on");
      await s.write("\x1b");
      await s.settle();
      await cp(s, "closed-session-on");
      await s.write("/settings");
      await s.write("\r");
      await waitText(s, "Settings 15");
      await s.write("\x1b[C");
      await waitText(s, "statusline: context: off");
      await cp(s, "context-off");
      await s.write("\x1b");
      await s.settle();
      await cp(s, "closed-context-off");
    },
  },
  {
    id: "G12-theme-from-file",
    row: "G",
    title: "/theme lists a profile theme file as yours, applies its colours and explains a broken file",
    cols: 100,
    rows: 30,
    setup({ run }) {
      const dir = join(run.fxHome, "themes");
      mkdirSync(dir, { recursive: true });
      writeFileSync(
        join(dir, "mine.json"),
        `${JSON.stringify({ type: "dark", colors: { hint: "#ff00ff", divider: "#00ffff", permission_auto: "#00ff00" } })}\n`,
      );
      writeFileSync(join(dir, "broken.json"), "{ not json\n");
    },
    async run({ s }) {
      await s.write("/theme");
      await s.write("\r");
      await waitText(s, "grays and teal");
      await cp(s, "theme-list");
      await s.write("\x1b");
      await s.settle();
      await s.write("\x15");
      await s.settle();
      await s.write("/theme mine");
      await s.write("\r");
      await waitText(s, "theme: mine");
      await cp(s, "theme-mine");
      await s.write("/theme broken");
      await s.write("\r");
      await waitText(s, "is not valid JSON");
      await cp(s, "broken-file");
    },
  },
  {
    id: "T12-fork-enter",
    row: "T",
    title: "/fork Enter before the second prompt forks the session and shows the fork notice",
    cols: 100,
    rows: 30,
    async run({ s }) {
      s.gateway.queue(new Reply([{ text: "FIRST_REPLY" }]));
      await s.submit("first prompt");
      await waitText(s, "FIRST_REPLY");
      await s.settle(400);
      s.gateway.queue(new Reply([{ text: "SECOND_REPLY" }]));
      await s.submit("second prompt");
      await waitText(s, "SECOND_REPLY");
      await cp(s, "two-turns");
      await s.write("/fork");
      await s.write("\r");
      await waitText(s, "Select a prompt to fork before");
      await cp(s, "fork-menu");
      await s.write("\x1b[A");
      await s.settle(200);
      await cp(s, "fork-menu-before-second");
      await s.write("\r");
      await waitText(s, "session forked");
      await cp(s, "forked");
      await s.write("\x15");
      await s.settle(200);
      await s.write("/resume");
      await s.write("\r");
      await waitText(s, "Sessions 1");
      await cp(s, "resume-lists-original");
      await s.write("\x1b");
      await s.settle();
      await cp(s, "closed");
    },
  },
  {
    id: "T16-fork-pinning",
    row: "T",
    title: "/fork pins a fork before an earlier prompt; /resume and /status show the fork, and a fork of the fork keeps one (fork) mark",
    cols: 100,
    rows: 30,
    async run({ s }) {
      for (const [prompt, reply] of [
        ["first prompt", "FIRST_REPLY"],
        ["second prompt", "SECOND_REPLY"],
        ["third prompt", "THIRD_REPLY"],
      ] as const) {
        s.gateway.queue(new Reply([{ text: reply }]));
        await s.submit(prompt);
        await waitText(s, reply);
        await s.settle(400);
      }
      await cp(s, "three-turns");
      await s.write("/fork");
      await s.write("\r");
      await waitText(s, "Select a prompt to fork before");
      await s.write("\x1b[A");
      await s.settle(200);
      await s.write("\x1b[A");
      await s.settle(200);
      await cp(s, "fork-menu-before-second");
      await s.write("\r");
      await waitText(s, "session forked");
      await cp(s, "forked-before-second");
      await s.write("\x15");
      await s.settle(200);
      await s.write("/resume");
      await s.write("\r");
      await waitText(s, "Sessions 1");
      await cp(s, "resume-lists-original");
      await s.write("\x1b");
      await s.settle(200);
      // `/status` opens and closes in the fork: its panel is not checkpointed here because its
      // Auth, Step limit and Build rows carry F07's known differences, accepted only for F07.
      await s.write("/status");
      await s.write("\r");
      await waitText(s, "Status");
      await s.settle(200);
      await s.write("\x1b");
      await s.settle(200);
      await s.write("/fork");
      await s.write("\r");
      await waitText(s, "Select a prompt to fork before");
      await cp(s, "fork-of-fork-menu");
      await s.write("\r");
      await waitText(s, "session forked");
      await cp(s, "fork-of-fork");
      await s.write("\x15");
      await s.settle(200);
      await s.write("/resume");
      await s.write("\r");
      await waitText(s, "Sessions 2");
      await cp(s, "resume-lists-original-and-fork");
      await s.write("\x1b");
      await s.settle();
      await cp(s, "closed");
    },
  },
  // --- Transcript paging, the Ctrl+O pager and the functional settings rows (XFX-2 nav/settings lane) ---
  {
    id: "T14-transcript-pageup-pagedown",
    row: "T",
    title: "PageUp/PageDown leave the inline transcript where it is and page the settings picker",
    cols: 80,
    rows: 24,
    async run({ s }) {
      for (let i = 1; i <= 4; i += 1) {
        s.gateway.queue(new Reply([{ text: `REPLY_${i}` }]));
        await s.submit(`prompt number ${i}`);
        await waitText(s, `REPLY_${i}`);
      }
      await cp(s, "turns");
      await s.write("\x1b[5~");
      await s.settle(300);
      await cp(s, "pageup");
      await s.write("\x1b[5~");
      await s.settle(300);
      await cp(s, "pageup-again");
      await s.write("\x1b[6~");
      await s.settle(300);
      await cp(s, "pagedown");
      await s.write("/settings");
      await s.write("\r");
      await waitText(s, "Settings 15");
      await cp(s, "settings-open");
      await s.write("\x1b[6~");
      await s.settle(300);
      await cp(s, "settings-page-down");
      await s.write("\x1b[5~");
      await s.settle(300);
      await cp(s, "settings-page-up");
      await s.write("\x1b");
      await s.settle(300);
      await cp(s, "closed");
    },
  },
  {
    id: "T15-full-transcript",
    row: "T",
    title: "Ctrl+O opens the full transcript pager, PageUp/PageDown scroll it and Esc closes",
    cols: 80,
    rows: 24,
    async run({ s }) {
      for (let i = 1; i <= 6; i += 1) {
        s.gateway.queue(new Reply([{ text: `REPLY_${i}` }]));
        await s.submit(`prompt number ${i}`);
        await waitText(s, `REPLY_${i}`);
      }
      await cp(s, "turns");
      await s.write("\x0f");
      await s.settle(400);
      await cp(s, "full-tail");
      await s.write("\x1b[5~");
      await s.settle(350);
      await cp(s, "full-pageup");
      await s.write("\x1b[A");
      await s.settle(300);
      await cp(s, "full-up");
      await s.write("\x1b[6~");
      await s.settle(350);
      await cp(s, "full-pagedown");
      await s.write("\x1b");
      await s.settle(350);
      await cp(s, "closed");
      await s.write("\x0f");
      await s.settle(400);
      await cp(s, "full-reopened");
      await s.write("\x0f");
      await s.settle(350);
      await cp(s, "closed-ctrl-o");
    },
  },
  {
    id: "G17-settings-prompt-history-off",
    row: "G",
    title: "/settings Prompt history off stops recording accepted prompts, so Up recalls the earlier command",
    cols: 100,
    rows: 30,
    async run({ s }) {
      s.gateway.queue(new Reply([{ text: "FIRST_REPLY" }]));
      await s.submit("first prompt");
      await waitText(s, "FIRST_REPLY");
      await cp(s, "turn");
      await s.write("/settings");
      await s.write("\r");
      await waitText(s, "Settings 15");
      for (let i = 0; i < 13; i += 1) {
        await s.write("\x1b[B");
        await s.settle(90);
      }
      await s.write("\x1b[C");
      await waitText(s, "history: saved");
      await cp(s, "prompt-history-off");
      await s.write("\x1b");
      await s.settle(350);
      await cp(s, "closed");
      s.gateway.queue(new Reply([{ text: "HIDDEN_REPLY" }]));
      await s.submit("hidden prompt");
      await waitText(s, "HIDDEN_REPLY");
      await cp(s, "hidden-turn");
      await s.write("\x1b[A");
      await s.settle(300);
      await cp(s, "up-recalls-settings");
      await s.write("\x15");
      await s.settle(200);
      await s.write("/settings");
      await s.write("\r");
      await waitText(s, "Settings 15");
      for (let i = 0; i < 13; i += 1) {
        await s.write("\x1b[B");
        await s.settle(90);
      }
      await s.write("\x1b[C");
      await waitText(s, "history: saved");
      await cp(s, "prompt-history-on");
      await s.write("\x1b");
      await s.settle(300);
      s.gateway.queue(new Reply([{ text: "SHOWN_REPLY" }]));
      await s.submit("shown prompt");
      await waitText(s, "SHOWN_REPLY");
      await s.write("\x1b[A");
      await s.settle(300);
      await cp(s, "up-recalls-shown");
    },
  },
  {
    id: "G18-settings-message-background",
    row: "G",
    title: "/settings Message background on fills the sent prompt rows with the message fill",
    cols: 100,
    rows: 30,
    async run({ s }) {
      s.gateway.queue(new Reply([{ text: "FIRST_REPLY" }]));
      await s.submit("first prompt");
      await waitText(s, "FIRST_REPLY");
      await cp(s, "turn");
      await s.write("/settings");
      await s.write("\r");
      await waitText(s, "Settings 15");
      for (let i = 0; i < 5; i += 1) {
        await s.write("\x1b[B");
        await s.settle(100);
      }
      await cp(s, "message-row-selected");
      await s.write("\x1b[C");
      await waitText(s, "message background: saved");
      await cp(s, "message-background-on");
      await s.write("\x1b");
      await s.settle(350);
      await cp(s, "closed");
      s.gateway.queue(new Reply([{ text: "SECOND_REPLY" }]));
      await s.submit("second prompt");
      await waitText(s, "SECOND_REPLY");
      await cp(s, "second-turn-filled");
    },
  },
  {
    id: "G19-settings-sound-level",
    row: "G",
    title: "/settings Sound level cycles off, on and max, saves the sound switches and notes the level",
    cols: 100,
    rows: 30,
    async run({ s }) {
      await s.write("/settings");
      await s.write("\r");
      await waitText(s, "Settings 15");
      for (let i = 0; i < 12; i += 1) {
        await s.write("\x1b[B");
        await s.settle(80);
      }
      await cp(s, "sound-row-selected");
      await s.write("\x1b[C");
      await waitText(s, "sound: on");
      await cp(s, "sound-on");
      await s.write("\x1b[C");
      await waitText(s, "sound: max");
      await cp(s, "sound-max");
      await s.write("\x1b[C");
      await waitText(s, "sound: off");
      await cp(s, "sound-off");
      await s.write("\x1b");
      await s.settle(350);
      await cp(s, "closed");
    },
  },
  {
    id: "G20-settings-rex-session-names",
    row: "G",
    title: "/settings Rex session names toggles off and saves rex_session_rename with its notice",
    cols: 100,
    rows: 30,
    async run({ s }) {
      await s.write("/settings");
      await s.write("\r");
      await waitText(s, "Settings 15");
      for (let i = 0; i < 14; i += 1) {
        await s.write("\x1b[B");
        await s.settle(80);
      }
      await cp(s, "rex-row-selected");
      await s.write("\x1b[C");
      await waitText(s, "Rex session names: saved");
      await cp(s, "rex-off");
      await s.write("\x1b");
      await s.settle(350);
      await cp(s, "closed");
    },
  },
  {
    id: "T13-restored-tool-history",
    row: "T",
    title: "-c restores a session's tool groups, failed calls and markdown replies",
    cols: 100,
    rows: 40,
    args: ["-c"],
    async setup({ preSession }) {
      await preSession({
        args: ["--full-access"],
        turns: [
          {
            prompt: "update note.txt and check it",
            replies: [
              [{ text: "I will edit note.txt and check it." }, writeFileCall("w1", "note.txt", "hello\nworld\n")],
              [editFileCall("e1", "note.txt", "world", "fx world\nsecond line")],
              [shellCall("sh1", "wc -l note.txt && cat note.txt")],
              [{ text: "CODING_TURN_DONE" }],
            ],
          },
          {
            prompt: "inspect note.txt then run a failing command",
            replies: [
              [readFileCall("r1", "note.txt")],
              [{ text: "Reading done." }, shellCall("fail1", "printf out-line; printf err-line >&2; exit 3"), readFileCall("read1", "missing.txt")],
              [{ text: "SECOND **TURN** DONE" }],
            ],
            // The reply renders as markdown: the pane has the word without asterisks.
            waitFor: "SECOND TURN DONE",
          },
        ],
      });
    },
    async run({ s }) {
      await cp(s, "restored");
    },
  },
  {
    id: "S10-question-freeform",
    row: "S",
    title: "ask_user_question Other selects the freeform answer slot and typed text is the answer",
    cols: 100,
    rows: 30,
    args: ["--full-access"],
    async run({ s }) {
      s.gateway.queue(
        new Reply([
          {
            tool: {
              id: "qf1",
              name: "ask_user_question",
              input: {
                questions: [
                  { question: "Pick one?", options: [{ label: "Alpha", description: "first" }, { label: "Beta" }] },
                ],
              },
            },
          },
        ]),
      );
      s.gateway.queue(new Reply([{ text: "QUESTION_FREE_DONE" }]));
      await s.submit("ask me");
      await waitText(s, "Pick one?");
      await cp(s, "question");
      await s.write("3");
      await s.settle();
      await cp(s, "other");
      await s.write("custom answer");
      await s.settle();
      await cp(s, "typed");
      await s.write("\r");
      await waitText(s, "QUESTION_FREE_DONE");
      await cp(s, "final");
    },
  },
  {
    id: "S11-question-batch",
    row: "S",
    title: "a two-question ask_user_question batch answers each in turn and returns both answers",
    cols: 100,
    rows: 30,
    args: ["--full-access"],
    async run({ s }) {
      s.gateway.queue(
        new Reply([
          {
            tool: {
              id: "qb1",
              name: "ask_user_question",
              input: {
                questions: [
                  { question: "First pick?", options: [{ label: "Alpha" }, { label: "Beta" }] },
                  { question: "Second pick?", options: [{ label: "Gamma" }, { label: "Delta" }] },
                ],
              },
            },
          },
        ]),
      );
      s.gateway.queue(new Reply([{ text: "QUESTION_BATCH_DONE" }]));
      await s.submit("ask me twice");
      await waitText(s, "First pick?");
      await cp(s, "first");
      await s.write("1");
      await waitText(s, "Second pick?");
      await cp(s, "second");
      await s.write("3");
      await s.settle();
      await s.write("typed second");
      await s.settle();
      await cp(s, "second-typed");
      await s.write("\r");
      await waitText(s, "QUESTION_BATCH_DONE");
      await cp(s, "final");
    },
  },
  {
    id: "S12-approval-file-review",
    row: "S",
    title: "in ask mode write_file and edit_file open the full-screen file review: file preview, diff preview, choice 1 applies each",
    cols: 100,
    rows: 30,
    args: ["--ask"],
    async run({ s, writeFile }) {
      writeFile("existing.txt", "alpha\nbeta\n");
      s.gateway.queue(new Reply([writeFileCall("w1", "new.txt", "hello\nworld\n")]));
      s.gateway.queue(new Reply([editFileCall("e1", "existing.txt", "beta", "BETA\ngamma")]));
      s.gateway.queue(new Reply([{ text: "FILE_REVIEW_DONE" }]));
      await s.submit("make the files");
      await waitText(s, "Permission needed");
      await cp(s, "write-review");
      await s.write("1");
      await waitText(s, "Review change");
      await cp(s, "edit-review");
      await s.write("1");
      await waitText(s, "FILE_REVIEW_DONE");
      await cp(s, "final");
    },
  },
];
