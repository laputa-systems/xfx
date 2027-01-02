// Drive the real XFX TUI for the XFX-2 differential comparison.
//
// XFX runs in a tmux pane of a private tmux server, in the same disposable
// HOME/FX_HOME/workspace a case uses for FX, against a loopback
// openai-chat-completions fake (`startChatGateway`) that serves the same
// scripted replies the FX capture's gateway serves. Input chunks go in with
// `send-keys -H`, resizes with `resize-window`, and the pane's raw output is
// piped by tmux (`pipe-pane`) into a file the driver turns into an FXTP tape:
// stdout frames are the bytes XFX wrote, resize frames are the case's resizes.
// The tape is decoded with `fx replay <tape> --cells`, the same terminal engine
// that produced the frozen FX expectations.
import { spawnSync } from "node:child_process";
import { Buffer } from "node:buffer";
import { existsSync, mkdirSync, readdirSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { basename, dirname, join } from "node:path";
import { FIXED_ENV, RESIZE, STDOUT, shellQuote, until, writeTape, type Checkpoint, type Run, type TapeFrame } from "./driver";
import { XFX_MODEL, startChatGateway, type CatalogModel, type Gateway } from "./gateway";
import { normalizeCells, type Cells, type Substitution } from "./expect";

/// Where XFX runs from: the pinned debug runtime pair + module cache under the
/// checkout's .work, or `xfx` — the packaged launcher extracted from a release
/// archive, which finds its own `bin/xsh`, `src/` and `modules/` beside itself
/// and needs no XSH_MODULE_PATH.
export type XfxRuntime = { root: string; xsh: string; main: string; modules: string; xfx: string | null };

/// The pinned debug runtime pair and module cache under the checkout's .work,
/// the same pair the XSH tests run with (Makefile `MODULES_PATH`, `TOOLS`).
/// With `xfx`, the packaged launcher is launched instead and the source-tree
/// paths are unused.
export function defaultXfxRuntime(root: string, xfx: string | null = null): XfxRuntime {
  return {
    root,
    xfx,
    xsh: process.env.XFX_XSH_BIN ?? join(root, ".work", "tmp", "xsh", "target", "debug", "xsh"),
    main: process.env.XFX_MAIN ?? join(root, "src", "main.xsh"),
    modules:
      process.env.XFX_MODULES ??
      join(root, ".work", "tmp", "x3-modules-cache", "buildlib-xsh", "buildlib-96b70297eaa2ba6fdc7c624d2c014bb763d31a1e07cda55d948415126db3d16a"),
  };
}

/// The command that starts XFX with the given command words (`tui` or
/// `observe`) and arguments: the packaged launcher takes the command word
/// directly, the source-tree runtime takes `main.xsh -- <command>`.
export function xfxCommand(runtime: XfxRuntime, command: string, args: readonly string[]): string[] {
  if (runtime.xfx !== null) return [runtime.xfx, command, ...args];
  return [runtime.xsh, runtime.main, "--", command, ...args];
}

export type XfxMode = "ask" | "auto" | "full-access";

/// XFX profile settings for one case: a keyless loopback openai-chat-completions
/// provider bound to the case's fake gateway, the six built-in tools and a
/// permission map that mirrors the paired FX mode:
/// - full-access: the mode ignores the map and the tools list (every tool runs).
/// - ask: FX asks a person about every action with no explicit rule; XFX's ask
///   mode prompts for every rule marked `ask` and denies unset keys.
/// - auto: no rules, so XFX's auto defaults apply (read/edit run, the rest ask).
/// `xfxProvider` picks the provider the case runs XFX on: the default `omlx` is a
/// keyless loopback `openai-chat-completions` connection (`/v1/chat/completions`),
/// and `gateway` a loopback AI Gateway connection (`vercel-ai-gateway`, FX's
/// `/v4/ai/language-model` plus the `/coding-agent/v1/models` catalog) — the route
/// whose catalog declares reasoning levels, Fast and Ultrafast mode.
/// A context window of a gateway-route model follows FX's built-in sizes
/// (`vercel_model_policy.contextWindowSize`): 256000 for openai/gpt-5 models, 1000000
/// for anthropic Claude 4.6+ models.
export function xfxSettings(
  gateway: Gateway,
  mode: XfxMode,
  models: string[] = [XFX_MODEL],
  xfxProvider: "omlx" | "gateway" = "omlx",
  catalog?: CatalogModel[],
): object {
  const permission =
    mode === "ask" ? { read: "ask", edit: "ask", shell: "ask", toolbox: "ask", subagent: "ask" } : {};
  const configured = models[0] ?? XFX_MODEL;
  const contextOf = (id: string): number => {
    const listed = catalog?.find((entry) => entry.id === id)?.context_window;
    if (listed !== undefined) return listed;
    if (id.startsWith("anthropic/")) return 1_000_000;
    return 256_000;
  };
  const metadata = Object.fromEntries(models.map((id) => [id, { context_window: contextOf(id), max_output_tokens: 8192 }]));
  if (xfxProvider === "gateway") {
    return {
      provider: "gateway",
      auto_upgrade: false,
      providers: {
        gateway: {
          protocol: "vercel-ai-gateway",
          base_url: `${gateway.baseUrl}/v1`,
          auth: { type: "none" },
          model_metadata: metadata,
        },
      },
      models: { gateway: configured },
      tools: ["read_file", "write_file", "edit_file", "shell", "toolbox", "subagent"],
      permission,
    };
  }
  return {
    provider: "omlx",
    auto_upgrade: false,
    providers: {
      omlx: {
        protocol: "openai-chat-completions",
        base_url: `${gateway.baseUrl}/v1`,
        auth: { type: "none" },
        model_metadata: metadata,
      },
    },
    models: { omlx: configured },
    tools: ["read_file", "write_file", "edit_file", "shell", "toolbox", "subagent"],
    permission,
  };
}

function tmuxPath(): string {
  const override = process.env.TMUX_BIN;
  if (override !== undefined && override.length > 0) return override;
  return Bun.which("tmux", { PATH: process.env.PATH ?? "/usr/bin:/bin:/usr/sbin:/sbin" }) ?? "tmux";
}

function tmuxRoot(): string {
  return join(homedir(), ".s", "xfx-xfx-compare");
}

function tmuxSocketPath(server: string, uid: number): string {
  return join(tmuxRoot(), `tmux-${uid}`, server);
}

function tmuxClientEnv(home: string, tmp: string): Record<string, string> {
  return { PATH: "/usr/bin:/bin:/usr/sbin:/sbin", HOME: home, TMPDIR: tmp, LANG: "en_US.UTF-8", TMUX_TMPDIR: tmuxRoot() };
}

let serverSequence = 0;
const activeSessions = new Set<XfxSession>();

/// Stop every live tmux server and gateway (used by the compare driver's
/// signal handler).
export function stopAllXfxSessions(): void {
  for (const session of activeSessions) session.close();
  activeSessions.clear();
}

function buildTapeHeader(cols: number, rows: number, version = "xfx-parity"): Buffer {
  const ver = Buffer.from(version, "utf8");
  const head = Buffer.alloc(18 + ver.length);
  head.write("FXTP\x01", 0, "binary");
  head.writeUInt16LE(cols, 5);
  head.writeUInt16LE(rows, 7);
  head.writeBigInt64LE(0n, 9);
  head.writeUInt8(ver.length, 17);
  ver.copy(head, 18);
  return head;
}

export type Chunking = "whole" | "half" | "chars" | "bytes";

/// One XFX launch over a tmux pane with a private chat gateway.
export class XfxSession {
  readonly gateway: Gateway;
  readonly checkpoints: Checkpoint[] = [];
  readonly frames: TapeFrame[] = [];
  exitStatus: number | undefined;
  restoredModes: Record<string, string> | undefined;
  launched = false;
  private rawOffset = 0;
  private lastOutputAt = Date.now();
  private lastFrameAt = Date.now();
  private readonly header: Buffer;
  private readonly server: string;
  private readonly name: string;
  private readonly goPath: string;
  private readonly exitPath: string;
  private readonly rawPath: string;
  private closed = false;

  private constructor(
    readonly run: Run,
    readonly runtime: XfxRuntime,
    readonly tapePath: string,
    readonly cols: number,
    readonly rows: number,
    gateway: Gateway,
    readonly chunking: Chunking,
    readonly waitOverrides: Record<string, string>,
    readonly keyOverrides: Record<string, string>,
    readonly waitTimeoutMs: number,
  ) {
    this.gateway = gateway;
    const sequence = ++serverSequence;
    this.server = `xfx-compare-${process.pid}-${sequence}`;
    this.name = `t-${sequence}`;
    this.rawPath = tapePath.replace(/\.fxtape$/, ".raw");
    this.goPath = join(run.root, `go-${sequence}`);
    // The exit status goes to a file, not the pane: the pane's stdout is the tape and the
    // screen, and a marker printed there would overwrite the final screen (as it did
    // before this fix) where the FX reference tape (FX_RECORD) never contains it.
    this.exitPath = join(run.root, `exit-${sequence}`);
    this.header = buildTapeHeader(cols, rows);
  }

  /// Launch XFX with `xfxArgs` (tui options only, without the `tui` word) in
  /// the run's tmux pane and wait for the FX welcome header. An early exit throws
  /// XfxLaunchError carrying the exit status and stderr, so a missing launch
  /// flag is reported as the missing feature it is.
  static async start(opts: {
    run: Run;
    runtime: XfxRuntime;
    cols: number;
    rows: number;
    xfxArgs: string[];
    mode: XfxMode;
    env?: Record<string, string>;
    tapePath?: string;
    chunking?: Chunking;
    waitOverrides?: Record<string, string>;
    keyOverrides?: Record<string, string>;
    readyTimeoutMs?: number;
    waitTimeoutMs?: number;
    /// The model catalog the case declares (the first is the configured model).
    models?: string[];
    /// The catalog entries with their capabilities (reasoning levels, fast, ultrafast).
    catalog?: CatalogModel[];
    /// The provider the case runs XFX on: `omlx` chat-completions (default) or `gateway`.
    xfxProvider?: "omlx" | "gateway";
  }): Promise<XfxSession> {
    const models = opts.models ?? (opts.catalog !== undefined && opts.catalog.length > 0 ? opts.catalog.map((entry) => entry.id) : [XFX_MODEL]);
    const gateway = startChatGateway(models[0] ?? XFX_MODEL, models, opts.catalog);
    const tapePath = opts.tapePath ?? opts.run.tape;
    const session = new XfxSession(
      opts.run,
      opts.runtime,
      tapePath,
      opts.cols,
      opts.rows,
      gateway,
      opts.chunking ?? "whole",
      opts.waitOverrides ?? {},
      opts.keyOverrides ?? {},
      opts.waitTimeoutMs ?? 4_000,
    );
    try {
      writeFileSync(
        join(opts.run.fxHome, "settings.json"),
        `${JSON.stringify(xfxSettings(gateway, opts.mode, models, opts.xfxProvider ?? "omlx", opts.catalog))}\n`,
      );
      const env: Record<string, string> = {
        PATH: FIXED_ENV.PATH,
        LANG: FIXED_ENV.LANG,
        TERM: FIXED_ENV.TERM,
        COLORTERM: FIXED_ENV.COLORTERM,
        COLORFGBG: FIXED_ENV.COLORFGBG,
        HOME: opts.run.home,
        TMPDIR: opts.run.tmp,
        FX_HOME: opts.run.fxHome,
        // FX runs in the capture with FX_MODEL set (FIXED_ENV); XFX reads the same
        // process override, including the "model=process_override" notice /model prints.
        FX_MODEL: FIXED_ENV.FX_MODEL,
        ...(opts.runtime.xfx === null
          ? { XSH_PREPARED_CACHE: "off", XSH_MODULE_PATH: `${opts.runtime.root}/src:${opts.runtime.modules}` }
          : {}),
        ...(opts.env ?? {}),
      };
      session.launch(env, opts.xfxArgs, tapePath);
      activeSessions.add(session);
      const deadline = Date.now() + (opts.readyTimeoutMs ?? 15_000);
      for (;;) {
        const pane = session.paneText();
        // A fresh session greets with the welcome header; a continued or resumed
        // session paints its history and the `» session resumed:` notice instead.
        if (pane.includes("Run /help for commands") || pane.includes("session resumed")) break;
        const status = session.exitedStatus();
        if (status !== undefined) {
          throw new XfxLaunchError(status, session.stderrTail(), pane);
        }
        if (Date.now() > deadline) {
          throw new XfxLaunchError(null, session.stderrTail(), pane, "no welcome header within the launch timeout");
        }
        await Bun.sleep(20);
      }
      await session.settle();
      session.launched = true;
      return session;
    } catch (error) {
      session.close();
      throw error;
    }
  }

  private launch(env: Record<string, string>, xfxArgs: string[], tapePath: string): void {
    const tmux = tmuxPath();
    mkdirSync(tmuxRoot(), { recursive: true, mode: 0o700 });
    mkdirSync(dirname(tapePath), { recursive: true });
    writeFileSync(this.rawPath, "");
    const words = xfxCommand(this.runtime, "tui", xfxArgs).map(shellQuote).join(" ");
    const shellLine = `while [ ! -e ${shellQuote(this.goPath)} ]; do sleep 0.02; done; ${words} 2>>${shellQuote(this.run.stderr)}; printf '%s\\n' "$?" > ${shellQuote(this.exitPath)}; exec sleep 3600`;
    const envArgs = Object.entries(env).map(([key, value]) => `${key}=${value}`);
    const paneCommand = ["/usr/bin/env", "-i", ...envArgs, "/bin/sh", "-c", shellLine];
    execTmux(
      tmux,
      ["-L", this.server, "-f", "/dev/null", "new-session", "-d", "-s", this.name, "-x", String(this.cols), "-y", String(this.rows), "-c", this.run.workspace, ...paneCommand],
      tmuxClientEnv(this.run.home, this.run.tmp),
    );
    execTmux(tmux, ["-L", this.server, "pipe-pane", "-t", this.name, "-o", `cat >> ${shellQuote(this.rawPath)}`], tmuxClientEnv(this.run.home, this.run.tmp));
    writeFileSync(this.goPath, "");
  }

  private tmuxRun(args: string[]): { status: number | null; stdout: string; stderr: string } {
    const result = spawnSync(tmuxPath(), ["-L", this.server, ...args], { encoding: "utf8", env: tmuxClientEnv(this.run.home, this.run.tmp) });
    return { status: result.status, stdout: result.stdout ?? "", stderr: result.stderr ?? "" };
  }

  private rawSize(): number {
    try {
      return statSync(this.rawPath).size;
    } catch {
      return 0;
    }
  }

  /// Read new pane output into tape frames and rewrite the tape file, so the
  /// tape on disk always reflects every frame up to the last flush.
  flush(): number {
    const size = this.rawSize();
    if (size <= this.rawOffset) return 0;
    const bytes = readFileSync(this.rawPath).subarray(this.rawOffset, size);
    this.rawOffset = size;
    if (bytes.length === 0) return 0;
    const now = Date.now();
    const delta = Math.max(0, now - this.lastFrameAt);
    this.lastFrameAt = now;
    this.lastOutputAt = now;
    this.frames.push({ index: this.frames.length + 1, deltaMs: delta, kind: STDOUT, payload: Buffer.from(bytes) });
    writeTape(this.tapePath, this.header, this.frames);
    return bytes.length;
  }

  private pushResize(cols: number, rows: number): void {
    const payload = Buffer.alloc(4);
    payload.writeUInt16LE(cols, 0);
    payload.writeUInt16LE(rows, 2);
    const now = Date.now();
    const delta = Math.max(0, now - this.lastFrameAt);
    this.lastFrameAt = now;
    this.frames.push({ index: this.frames.length + 1, deltaMs: delta, kind: RESIZE, payload });
    writeTape(this.tapePath, this.header, this.frames);
  }

  /// The tmux-like handle case scripts use (`s.tmux.capturePane()`), backed by
  /// the pane's plain text screen.
  readonly tmux = { capturePane: (): string => this.paneText() };

  paneText(): string {
    const result = this.tmuxRun(["capture-pane", "-t", this.name, "-p"]);
    return result.status === 0 ? result.stdout : "";
  }

  scrollback(): string {
    const result = this.tmuxRun(["capture-pane", "-t", this.name, "-p", "-S", "-"]);
    return result.status === 0 ? result.stdout : "";
  }

  stderrTail(): string {
    try {
      return readFileSync(this.run.stderr, "utf8").trim().split("\n").slice(-6).join("\n");
    } catch {
      return "";
    }
  }

  terminalModes(): Record<string, string> {
    const names = ["wrap_flag", "cursor_flag", "alternate_on", "mouse_any_flag", "keypad_flag", "keypad_cursor_flag", "insert_flag", "origin_flag", "pane_key_mode"];
    const result = this.tmuxRun(["display-message", "-p", "-t", this.name, names.map((name) => `#{${name}}`).join("\t")]);
    const values = result.stdout.trim().split("\t");
    const modes: Record<string, string> = Object.fromEntries(names.map((name, index) => [name, values[index] ?? ""]));
    if (modes.pane_key_mode === "") delete modes.pane_key_mode;
    return modes;
  }

  private sendHex(bytes: Buffer): void {
    const hex = [...bytes].map((byte) => byte.toString(16).padStart(2, "0"));
    if (hex.length === 0) return;
    this.tmuxRun(["send-keys", "-t", this.name, "-H", ...hex]);
  }

  /// Write one input chunk, split by the session's chunking. A chunk whose
  /// exact text is in `keyOverrides` maps to the documented XFX key first
  /// (for example FX's approval choice `1` to XFX's `y`).
  /// Chunkings: `whole` one write; `half` two scalar-boundary writes; `chars`
  /// one write per scalar; `bytes` two-byte writes that cut UTF-8 sequences
  /// across reads (the raw pty read-boundary case).
  async write(chunk: Uint8Array | string): Promise<void> {
    let text = typeof chunk === "string" ? chunk : Buffer.from(chunk).toString("utf8");
    if (typeof chunk === "string" && Object.prototype.hasOwnProperty.call(this.keyOverrides, text)) {
      text = this.keyOverrides[text]!;
    }
    const scalars = Array.from(text);
    if (scalars.length === 0) return;
    let pieces: Buffer[] = [];
    if (this.chunking === "bytes") {
      const bytes = Buffer.from(text, "utf8");
      for (let offset = 0; offset < bytes.length; offset += 2) pieces.push(bytes.subarray(offset, Math.min(bytes.length, offset + 2)));
    } else if (this.chunking === "chars") {
      for (const scalar of scalars) pieces.push(Buffer.from(scalar, "utf8"));
    } else if (this.chunking === "half") {
      const mid = Math.max(1, Math.floor(scalars.length / 2));
      pieces.push(Buffer.from(scalars.slice(0, mid).join(""), "utf8"));
      if (mid < scalars.length) pieces.push(Buffer.from(scalars.slice(mid).join(""), "utf8"));
    } else {
      pieces = [Buffer.from(text, "utf8")];
    }
    // Split pieces are written as consecutive tmux send-keys commands with no
    // added delay: each tmux client spawn is ~8 ms (measured 7.1-12.1 ms
    // between reads over 74 gaps on a loaded host), well inside XFX's 25 ms
    // lone-escape poll window (src/tui/app.xsh POLL_MS=25), so a sequence
    // split across reads is reassembled as one key sequence rather than read
    // as a slow human's Esc. Sleeping between pieces pushed the gap over the
    // 25 ms window under load and made M06's split chunkings flaky.
    for (const piece of pieces) this.sendHex(piece);
    await Bun.sleep(8);
  }

  async submit(prompt: string): Promise<void> {
    await this.write(prompt);
    await this.write("\r");
  }

  async waitFor(check: () => boolean, what: string, timeoutMs?: number): Promise<void> {
    try {
      await until(check, what, timeoutMs ?? this.waitTimeoutMs);
    } catch {
      const quiet = Date.now() - this.lastOutputAt >= 250;
      throw new XfxWaitError(what, what, quiet, this.paneText());
    }
  }

  /// Wait for text or a pattern on the tmux pane. A string in `waitOverrides`
  /// maps an FX-specific wait text to XFX's documented equivalent (for
  /// example the footer mode label or notice wording). A timeout throws
  /// XfxWaitError carrying whether XFX had settled (feature absent) or was
  /// still writing (timeout).
  async waitForText(text: string | RegExp, timeoutMs?: number): Promise<void> {
    let expected: string | RegExp = text;
    if (typeof text === "string" && Object.prototype.hasOwnProperty.call(this.waitOverrides, text)) {
      expected = this.waitOverrides[text]!;
    }
    try {
      await until(
        () => {
          const pane = this.paneText();
          if (typeof expected === "string") return pane.includes(expected);
          return expected.test(pane);
        },
        `text ${String(expected)} on the pane`,
        timeoutMs ?? this.waitTimeoutMs,
        20,
      );
    } catch {
      const quiet = Date.now() - this.lastOutputAt >= 250;
      throw new XfxWaitError(text, expected, quiet, this.paneText());
    }
  }

  /// Resize the pane and record a resize frame in XFX's tape, after flushing
  /// every pre-resize stdout frame so the tape keeps the real order.
  async resize(cols: number, rows: number): Promise<void> {
    this.flush();
    await this.settle(120);
    const before = this.rawSize();
    const result = this.tmuxRun(["resize-window", "-t", this.name, "-x", String(cols), "-y", String(rows)]);
    if (result.status !== 0) throw new Error(`tmux resize-window failed: ${result.stderr}`);
    this.pushResize(cols, rows);
    const deadline = Date.now() + 5_000;
    while (Date.now() < deadline) {
      await Bun.sleep(15);
      if (this.flush() > 0 && this.rawSize() > before) break;
    }
    // No settle after the resize: the checkpoint that follows takes its own quiet window, as
    // the FX capture's resize does (it only waits for the resize record), so a mid-turn resize
    // checkpoint lands on the first repaint at the new size rather than a later blink frame.
  }

  /// Wait until the pane wrote nothing new for `quietMs`.
  async settle(quietMs = 350, timeoutMs = 15_000): Promise<void> {
    const deadline = Date.now() + timeoutMs;
    let since = Date.now();
    for (;;) {
      const added = this.flush();
      if (added > 0) since = Date.now();
      if (Date.now() - since >= quietMs) return;
      if (Date.now() > deadline) throw new XfxTimeoutError(`XFX kept writing for ${timeoutMs} ms`);
      await Bun.sleep(15);
    }
  }

  /// Record a checkpoint at the current whole-frame count of the tape.
  async checkpoint(name: string, quietMs = 350): Promise<void> {
    await this.settle(quietMs);
    this.flush();
    if (this.checkpoints.some((checkpoint) => checkpoint.name === name)) throw new Error(`duplicate checkpoint ${name}`);
    this.checkpoints.push({ name, frame: this.frames.length });
  }

  async ctrlC(): Promise<void> {
    await this.write("\x03");
    await this.settle(250);
  }

  exitedStatus(): number | undefined {
    if (!existsSync(this.exitPath)) return undefined;
    const raw = readFileSync(this.exitPath, "utf8").trim();
    return /^\d+$/.test(raw) ? Number(raw) : undefined;
  }

  async waitExit(timeoutMs = 10_000): Promise<number> {
    const deadline = Date.now() + timeoutMs;
    for (;;) {
      const status = this.exitedStatus();
      if (status !== undefined) {
        this.exitStatus = status;
        this.restoredModes = this.terminalModes();
        this.flush();
        return status;
      }
      if (Date.now() > deadline) throw new XfxTimeoutError(`XFX did not exit; pane:\n${this.paneText()}`);
      await Bun.sleep(40);
    }
  }

  /// End XFX as a person does, with Ctrl+C twice, and record its exit status
  /// and the terminal modes tmux holds after it exited.
  async exit(): Promise<number> {
    const deadline = Date.now() + 15_000;
    await this.ctrlC();
    for (;;) {
      if (this.exitedStatus() !== undefined) return await this.waitExit();
      if (Date.now() > deadline) throw new XfxTimeoutError(`XFX did not exit; pane:\n${this.paneText()}`);
      try {
        this.sendHex(Buffer.from([0x03]));
      } catch {
        // The pane ended as XFX exited.
      }
      await Bun.sleep(80);
      if (this.exitedStatus() !== undefined) return await this.waitExit();
    }
  }

  /// Close the tmux server and gateway. Synchronous so a signal handler can
  /// stop every live session before dying by the signal.
  close(): void {
    if (this.closed) return;
    this.closed = true;
    activeSessions.delete(this);
    try {
      this.flush();
    } catch {
      // best effort
    }
    this.tmuxRun(["kill-server"]);
    rmSync(tmuxSocketPath(this.server, process.getuid?.() ?? 0), { force: true });
    this.gateway.stop();
  }
}

export class XfxLaunchError extends Error {
  constructor(
    readonly exitStatus: number | null,
    readonly stderrText: string,
    readonly pane: string,
    message?: string,
  ) {
    super(message ?? `XFX exited ${exitStatus} at launch: ${stderrText.split("\n").slice(-1)[0] ?? ""}`);
  }
}

export class XfxWaitError extends Error {
  constructor(
    readonly expected: string | RegExp,
    readonly mapped: string | RegExp,
    readonly settled: boolean,
    readonly pane: string,
  ) {
    super(`timed out waiting for ${typeof mapped === "string" ? JSON.stringify(mapped) : String(mapped)}`);
  }
}

/// XFX kept writing or never exited within a wait deadline (as opposed to a
/// settled screen that lacks an expected text).
export class XfxTimeoutError extends Error {}

function execTmux(tmux: string, args: string[], env: Record<string, string>): void {
  const result = spawnSync(tmux, args, { encoding: "utf8", env });
  if (result.status !== 0) throw new Error(`tmux ${args.join(" ")} failed (${result.status}): ${result.stderr ?? ""}`);
}

/// Every XFX session under the run's FX_HOME: its 32-hex id, record count and
/// journal record kinds (the XFX v1 journal format, docs/journal.md).
export type XfxSessionSummary = { id: string; records: number; kinds: Record<string, number>; committed: boolean };

export function xfxSessionSummaries(run: Run): XfxSessionSummary[] {
  const root = join(run.fxHome, "sessions", "v2");
  if (!existsSync(root)) return [];
  const out: XfxSessionSummary[] = [];
  for (const name of readdirSync(root).sort()) {
    if (!/^[0-9a-f]{32}$/.test(name)) continue;
    const log = join(root, name, "log.jsonl");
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
        // torn tail
      }
    }
    out.push({ id: name, records, kinds, committed: (kinds.turn_committed ?? 0) > 0 });
  }
  return out;
}

/// Run `xfx observe --json --store <FX_HOME>` for the latest session and
/// return the parsed document (entries, usage, tool_calls, lifecycle).
export function observeXfx(run: Run, runtime: XfxRuntime): Record<string, unknown> | null {
  const env = {
    PATH: FIXED_ENV.PATH,
    LANG: FIXED_ENV.LANG,
    TERM: FIXED_ENV.TERM,
    HOME: run.home,
    TMPDIR: run.tmp,
    FX_HOME: run.fxHome,
    ...(runtime.xfx === null
      ? { XSH_PREPARED_CACHE: "off", XSH_MODULE_PATH: `${runtime.root}/src:${runtime.modules}` }
      : {}),
  };
  const command = xfxCommand(runtime, "observe", ["--json", "--store", run.fxHome]);
  const result = spawnSync(command[0]!, command.slice(1), {
    encoding: "utf8",
    env,
    maxBuffer: 16 * 1024 * 1024,
  });
  if (result.status !== 0) return null;
  try {
    return JSON.parse(result.stdout) as Record<string, unknown>;
  } catch {
    return null;
  }
}

/// Session ids and their 8-character display prefixes created by the run, for
/// normalization.
export function xfxIds(run: Run): { ids: string[]; shorts: string[] } {
  const summaries = xfxSessionSummaries(run);
  const ids = summaries.map((entry) => entry.id);
  const shorts = [...new Set(ids.map((id) => id.slice(0, 8)))];
  return { ids, shorts };
}

/// Substitutions for one XFX run: the same disposable paths as the FX capture
/// plus XFX's own 32-hex session ids and their 8-character display prefixes.
export function xfxSubstitutions(run: Run, ids: readonly string[], shorts: readonly string[]): Substitution[] {
  const subs: Substitution[] = [
    { from: run.workspace, to: "<WORKSPACE>", what: "run workspace path" },
    { from: run.fxHome, to: "<FX_HOME>", what: "run FX_HOME path" },
    { from: run.home, to: "<HOME>", what: "run HOME path" },
    { from: run.tmp, to: "<TMP>", what: "run TMPDIR path" },
    { from: run.root, to: "<RUN>", what: "run root path" },
  ];
  for (const id of ids) subs.push({ from: id, to: "<SESSION_ID>", what: "XFX session id" });
  for (const short of shorts) subs.push({ from: short, to: "<SESSION_ID>", what: "XFX session id display prefix" });
  subs.push({ from: `${dirname(run.root)}/`, to: "<RUNS>/", what: "run root parent path (wrapped path prefix)" });
  subs.push({ from: basename(run.root), to: "<RUN_LEAF>", what: "run root leaf (wrapped path remainder)" });
  return subs;
}

const WALL_STAMP = /\b\d{4}-\d{2}-\d{2} \d{2}:\d{2}\b/g;

/// XFX-only normalizations on top of the capture's normalization: XFX's
/// `/sessions` listing prints the session's absolute local update time
/// (`%Y-%m-%d %H:%M`), the same wall-clock quantity FX's resume picker prints
/// as an age token; replace the stamp with `<STAMP>` so runs compare equal.
export function normalizeXfxCells(cells: Cells, subs: readonly Substitution[]): Cells {
  const normalized = normalizeCells(cells, subs);
  const lines = normalized.lines.map((line) => {
    const text = line.text.replace(WALL_STAMP, "<STAMP>");
    let shift = 0;
    const runs = line.runs.map((run) => {
      const newText = run.text.replace(WALL_STAMP, "<STAMP>");
      if (newText === run.text) {
        if (shift === 0) return run;
        return { ...run, col: Math.max(0, run.col + shift) };
      }
      const width = [...newText].reduce((sum, char) => sum + (displayWidth(char) === 2 ? 2 : 1), 0);
      const col = Math.max(0, run.col + shift);
      shift += width - run.width;
      return { ...run, col, width, text: newText };
    });
    return { text, runs };
  });
  return { ...normalized, lines };
}

function displayWidth(text: string): number {
  const code = text.codePointAt(0) ?? 0;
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
