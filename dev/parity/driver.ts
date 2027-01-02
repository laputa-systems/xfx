// The tmux and tape driver for the FX reference capture. It follows FX's
// tests/e2e/real-path-corpus/lib/tui.ts: FX runs in a tmux pane of a private
// tmux server with a fixed size and a clean environment, every input chunk is
// written with `send-keys -H` and acknowledged only once FX's own tape
// (FX_RECORD_INPUT=1) holds it, and a resize is acknowledged once the tape
// records the new size.
import { execFileSync, spawnSync } from "node:child_process";
import { Buffer } from "node:buffer";
import { chmodSync, mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync, writeFileSync } from "node:fs";
import { homedir } from "node:os";
import { join } from "node:path";
import { FAKE_MODEL, startGateway, type CatalogModel, type Gateway } from "./gateway";

export const STDOUT = 1;
export const STDIN = 2;
export const RESIZE = 3;

export type TapeFrame = { index: number; deltaMs: number; kind: number; payload: Buffer };

const MAX_FRAME_BYTES = 256 * 1024 * 1024;

/// Every whole frame of the tape at `path`; a final frame cut short by a live
/// writer is left out when `ignoreTruncatedTail` is set.
export function readTapeFrames(path: string, options: { ignoreTruncatedTail?: boolean } = {}): TapeFrame[] {
  let bytes: Buffer;
  try {
    bytes = readFileSync(path);
  } catch {
    return [];
  }
  if (bytes.length < 5 || !bytes.subarray(0, 5).equals(Buffer.from("FXTP\x01", "binary"))) return [];
  let offset = 5 + 2 + 2 + 8;
  if (offset >= bytes.length) return [];
  const versionLen = bytes.readUInt8(offset);
  offset += 1 + versionLen;
  if (offset > bytes.length) return [];
  const frames: TapeFrame[] = [];
  let index = 0;
  while (offset < bytes.length) {
    if (offset + 9 > bytes.length) {
      if (options.ignoreTruncatedTail) break;
      throw new Error(`truncated tape frame header at ${offset}`);
    }
    const deltaMs = bytes.readInt32LE(offset);
    const kind = bytes.readUInt8(offset + 4);
    const len = bytes.readUInt32LE(offset + 5);
    if (len > MAX_FRAME_BYTES) throw new Error(`corrupt tape frame at ${offset}: length ${len}`);
    const start = offset + 9;
    const end = start + len;
    if (end > bytes.length) {
      if (options.ignoreTruncatedTail) break;
      throw new Error(`truncated tape frame payload at ${offset}`);
    }
    frames.push({ index: ++index, deltaMs, kind, payload: bytes.subarray(start, end) });
    offset = end;
  }
  return frames;
}

export function tapeHeaderInfo(path: string): { cols: number; rows: number; epochMs: number; version: string; headerBytes: Buffer } {
  const bytes = readFileSync(path);
  if (!bytes.subarray(0, 5).equals(Buffer.from("FXTP\x01", "binary"))) throw new Error("bad tape magic");
  const cols = bytes.readUInt16LE(5);
  const rows = bytes.readUInt16LE(7);
  const epochMs = Number(bytes.readBigInt64LE(9));
  const versionLen = bytes.readUInt8(17);
  const version = bytes.subarray(18, 18 + versionLen).toString("utf8");
  return { cols, rows, epochMs, version, headerBytes: bytes.subarray(0, 18 + versionLen) };
}

/// A tape with `header` and `frames`.
export function writeTape(path: string, header: Buffer, frames: readonly TapeFrame[]): void {
  const parts: Buffer[] = [header];
  for (const frame of frames) {
    const head = Buffer.alloc(9);
    head.writeInt32LE(frame.deltaMs, 0);
    head.writeUInt8(frame.kind, 4);
    head.writeUInt32LE(frame.payload.length, 5);
    parts.push(head, frame.payload);
  }
  writeFileSync(path, Buffer.concat(parts));
}

export function joined(frames: readonly TapeFrame[], kind: number): Buffer {
  return Buffer.concat(frames.filter((frame) => frame.kind === kind).map((frame) => frame.payload));
}

export function shellQuote(value: string): string {
  return `'${value.replaceAll("'", `'\\''`)}'`;
}

export async function until(check: () => boolean, what: string, timeoutMs = 15_000, pollMs = 15): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (!check()) {
    if (Date.now() > deadline) throw new Error(`timed out after ${timeoutMs} ms waiting for ${what}`);
    await Bun.sleep(pollMs);
  }
}

export type Run = {
  root: string;
  home: string;
  fxHome: string;
  workspace: string;
  tmp: string;
  tape: string;
  stderr: string;
  trace: string;
};

export function makeRun(rootBase: string, caseId: string, attempt: number): Run {
  mkdirSync(rootBase, { recursive: true });
  const root = realpathSync(mkdtempSync(join(rootBase, `${caseId.toLowerCase()}-${attempt}-`)));
  const run: Run = {
    root,
    home: join(root, "home"),
    fxHome: join(root, "home", ".fx"),
    workspace: join(root, "workspace"),
    tmp: join(root, "tmp"),
    tape: join(root, "screen.fxtape"),
    stderr: join(root, "stderr.log"),
    trace: join(root, "trace.log"),
  };
  mkdirSync(run.fxHome, { recursive: true });
  // FX requires its profile folder private (0700); `~/.fx` must not inherit
  // the umask's 0755 or v1 `-c` remember reads fail with SessionPathUnsafe.
  chmodSync(run.fxHome, 0o700);
  mkdirSync(run.workspace, { recursive: true });
  mkdirSync(run.tmp, { recursive: true });
  writeFileSync(run.stderr, "");
  return run;
}

export function removeRun(run: Run): void {
  rmSync(run.root, { recursive: true, force: true });
}

export type LaunchParams = {
  fxBin: string;
  fxVersion: string;
  theme: string;
  term: string;
  colorterm: string;
  colorfgbg: string;
  cols: number;
  rows: number;
  args: string[];
  settings: string;
  extraEnv: Record<string, string>;
};

export const FIXED_ENV = {
  PATH: "/usr/bin:/bin:/usr/sbin:/sbin",
  LANG: "en_US.UTF-8",
  TERM: "xterm-256color",
  COLORTERM: "truecolor",
  COLORFGBG: "15;0",
  FX_RECORD_INPUT: "1",
  FX_DEBUG_RECORD_SILENT_BANNER: "1",
  FX_AUTO_UPGRADE: "0",
  FX_SOUND: "0",
  FX_DISABLE_KEYCHAIN: "1",
  AI_GATEWAY_API_KEY: "fake-real-path-corpus-key",
  FX_MODEL: FAKE_MODEL,
};

let sessionCounter = 0;

/// Every live tmux server and gateway another process of this driver started,
/// so a signal handler can stop them before dying. `Session.start` registers
/// its cleanup before waiting for the composer.
const activeCleanups = new Set<() => void>();
const activeServers = new Set<string>();

/// Short directory for this driver's tmux sockets, under ~/.s so the macOS
/// 104-byte socket path limit stays far away.
function tmuxRoot(): string {
  return join(homedir(), ".s", "xfx-fx-parity");
}

function tmuxSocketPath(server: string, uid: number): string {
  return join(tmuxRoot(), `tmux-${uid}`, server);
}

function tmuxClientEnv(home: string, tmp: string): Record<string, string> {
  return {
    PATH: "/usr/bin:/bin:/usr/sbin:/sbin",
    HOME: home,
    TMPDIR: tmp,
    LANG: "en_US.UTF-8",
    TMUX_TMPDIR: tmuxRoot(),
  };
}

export function stopAllSessions(): void {
  for (const cleanup of activeCleanups) cleanup();
  for (const server of activeServers) {
    spawnSync(Tmux.tmuxPath(), ["-L", server, "kill-server"], {
      env: tmuxClientEnv(process.env.HOME ?? homedir(), process.env.TMPDIR ?? ""),
      stdio: "ignore",
    });
    rmSync(tmuxSocketPath(server, process.getuid?.() ?? 0), { force: true });
  }
  activeCleanups.clear();
  activeServers.clear();
}

export class Tmux {
  private constructor(
    readonly server: string,
    readonly name: string,
    readonly run: Run,
  ) {}

  static tmuxPath(): string {
    const override = process.env.TMUX_BIN;
    if (override !== undefined && override.length > 0) return override;
    const found = Bun.which("tmux", { PATH: process.env.PATH ?? "/usr/bin:/bin:/usr/sbin:/sbin" });
    return found ?? "tmux";
  }

  static launch(opts: {
    run: Run;
    bin: string;
    args: string[];
    env: Record<string, string>;
    cols: number;
    rows: number;
  }): Tmux {
    const sequence = ++sessionCounter;
    const server = `fx-parity-${process.pid}-${sequence}`;
    const name = `t-${sequence}`;
    const tmux = Tmux.tmuxPath();
    const command = [shellQuote(opts.bin), ...opts.args.map(shellQuote)].join(" ");
    const shellLine = `${command} 2>>${shellQuote(opts.run.stderr)}; printf 'FX_EXITED=%s\\n' "$?"; exec sleep 3600`;
    const envArgs = Object.entries(opts.env).map(([key, value]) => `${key}=${value}`);
    const paneCommand = [
      "/usr/bin/env",
      "-i",
      ...envArgs,
      "/bin/sh",
      "-c",
      shellLine,
    ];
    mkdirSync(tmuxRoot(), { recursive: true, mode: 0o700 });
    activeServers.add(server);
    execFileSync(
      tmux,
      [
        "-L",
        server,
        "-f",
        "/dev/null",
        "new-session",
        "-d",
        "-s",
        name,
        "-x",
        String(opts.cols),
        "-y",
        String(opts.rows),
        "-c",
        opts.run.workspace,
        ...paneCommand,
      ],
      { stdio: "pipe", env: tmuxClientEnv(opts.run.home, opts.run.tmp) },
    );
    return new Tmux(server, name, opts.run);
  }

  cmd(args: string[], options: { encoding?: BufferEncoding } = {}): string {
    const result = spawnSync(Tmux.tmuxPath(), ["-L", this.server, ...args], {
      encoding: options.encoding ?? "utf8",
      env: tmuxClientEnv(this.run.home, this.run.tmp),
    });
    if (result.status !== 0) {
      throw new Error(`tmux ${args.join(" ")} failed (${result.status}): ${result.stderr?.toString() ?? ""}`);
    }
    return (result.stdout ?? "").toString();
  }

  tryRun(args: string[]): string {
    const result = spawnSync(Tmux.tmuxPath(), ["-L", this.server, ...args], {
      encoding: "utf8",
      env: tmuxClientEnv(this.run.home, this.run.tmp),
    });
    return result.status === 0 ? (result.stdout ?? "") : "";
  }

  sendHex(bytes: Buffer): void {
    const hex = [...bytes].map((byte) => byte.toString(16).padStart(2, "0"));
    if (hex.length === 0) return;
    this.cmd(["send-keys", "-t", this.name, "-H", ...hex]);
  }

  resize(cols: number, rows: number): void {
    this.cmd(["resize-window", "-t", this.name, "-x", String(cols), "-y", String(rows)]);
  }

  capturePane(): string {
    return this.tryRun(["capture-pane", "-t", this.name, "-p"]);
  }

  captureScrollback(): string {
    return this.tryRun(["capture-pane", "-t", this.name, "-p", "-S", "-"]);
  }

  terminalModes(): Record<string, string> {
    const names = [
      "wrap_flag",
      "cursor_flag",
      "alternate_on",
      "mouse_any_flag",
      "keypad_flag",
      "keypad_cursor_flag",
      "insert_flag",
      "origin_flag",
      "pane_key_mode",
    ];
    const values = this.tryRun(["display-message", "-p", "-t", this.name, names.map((name) => `#{${name}}`).join("\t")])
      .trim()
      .split("\t");
    const modes: Record<string, string> = Object.fromEntries(names.map((name, index) => [name, values[index] ?? ""]));
    if (modes.pane_key_mode === "") delete modes.pane_key_mode;
    return modes;
  }

  kill(): void {
    this.tryRun(["kill-server"]);
    rmSync(tmuxSocketPath(this.server, process.getuid?.() ?? 0), { force: true });
    activeServers.delete(this.server);
  }
}

export const COMPOSER_LINE = /^[ \t]*(?:┃|❯|>)(?:[ \t]|$)/;
export function hasEmptyComposer(pane: string): boolean {
  return pane.split("\n").some((line) => COMPOSER_LINE.test(line) && line.trim().length === 1);
}

export type Checkpoint = { name: string; frame: number };

/// One case run: a private gateway, tmux pane, tape, and environment.
export class Session {
  readonly gateway: Gateway;
  readonly checkpoints: Checkpoint[] = [];
  exitStatus: number | undefined;
  restoredModes: Record<string, string> | undefined;
  private constructor(
    readonly run: Run,
    readonly tmux: Tmux,
    gateway: Gateway,
    readonly tapePath: string,
    private readonly cleanup?: () => void,
  ) {
    this.gateway = gateway;
  }

  /// Start FX at `cols` by `rows` with `args`, settings and extra env. Waits
  /// for the empty composer.
  static async start(opts: {
    run: Run;
    bin: string;
    cols: number;
    rows: number;
    args?: string[];
    settings?: object;
    env?: Record<string, string>;
    tapePath?: string;
    /// The provider catalog the fake gateway serves (default `openai/gpt-5` alone).
    models?: string[];
    /// The catalog entries with their capabilities (reasoning levels, fast, ultrafast).
    catalog?: CatalogModel[];
  }): Promise<Session> {
    const gateway = startGateway(opts.models, opts.catalog);
    const args = opts.args ?? [];
    const tapePath = opts.tapePath ?? opts.run.tape;
    let tmux: Tmux | undefined;
    const cleanup = (): void => {
      tmux?.kill();
      gateway.stop();
    };
    activeCleanups.add(cleanup);
    writeFileSync(join(opts.run.fxHome, "settings.json"), `${JSON.stringify(opts.settings ?? { provider: "gateway" })}\n`);
    const env: Record<string, string> = {
      ...FIXED_ENV,
      HOME: opts.run.home,
      TMPDIR: opts.run.tmp,
      FX_HOME: opts.run.fxHome,
      FX_RECORD: tapePath,
      FX_GATEWAY_BASE_URL: gateway.baseUrl,
      FX_GATEWAY_CHAT_URL: gateway.chatUrl,
      FX_TEST_GATEWAY_CHAT_URL: gateway.chatUrl,
      ...(opts.env ?? {}),
    };
    try {
      tmux = Tmux.launch({ run: opts.run, bin: opts.bin, args, env, cols: opts.cols, rows: opts.rows });
      const session = new Session(opts.run, tmux, gateway, tapePath, cleanup);
      await session.waitFor(() => hasEmptyComposer(session.tmux.capturePane()), "the empty composer");
      await session.settle();
      return session;
    } catch (error) {
      activeCleanups.delete(cleanup);
      cleanup();
      throw error;
    }
  }

  frames(): TapeFrame[] {
    return readTapeFrames(this.tapePath, { ignoreTruncatedTail: true });
  }

  stdin(): Buffer {
    return joined(this.frames(), STDIN);
  }

  stdoutBytes(): number {
    return joined(this.frames(), STDOUT).length;
  }

  async waitFor(check: () => boolean, what: string, timeoutMs = 15_000): Promise<void> {
    await until(check, what, timeoutMs);
  }

  async waitForText(text: string | RegExp, timeoutMs = 15_000): Promise<void> {
    await until(
      () => (typeof text === "string" ? this.tmux.capturePane().includes(text) : text.test(this.tmux.capturePane())),
      `text ${String(text)} on the pane`,
      timeoutMs,
      this.tmux.capturePane().includes("FX_EXITED=") ? 15 : 25,
    );
  }

  /// Write `chunk` in one write and wait until FX read it (its tape holds the
  /// bytes).
  async write(chunk: Uint8Array | string): Promise<void> {
    const bytes = typeof chunk === "string" ? Buffer.from(chunk, "utf8") : Buffer.from(chunk);
    if (bytes.length === 0) return;
    const before = this.stdin().length;
    this.tmux.sendHex(bytes);
    await until(
      () => this.stdin().subarray(before).includes(bytes),
      `FX to read ${JSON.stringify(bytes.toString("latin1"))}`,
    );
  }

  async submit(prompt: string): Promise<void> {
    await this.write(prompt);
    await this.write("\r");
  }

  /// Resize the terminal and wait until FX recorded the new size.
  async resize(cols: number, rows: number): Promise<void> {
    this.tmux.resize(cols, rows);
    await until(
      () => {
        const last = this.frames().filter((frame) => frame.kind === RESIZE).at(-1);
        return last !== undefined && last.payload.length >= 4 && last.payload.readUInt16LE(0) === cols && last.payload.readUInt16LE(2) === rows;
      },
      `FX to record the size ${cols}x${rows}`,
    );
  }

  /// Wait until FX wrote no output for `quietMs`.
  async settle(quietMs = 350, timeoutMs = 15_000): Promise<void> {
    const deadline = Date.now() + timeoutMs;
    let size = this.stdoutBytes();
    let since = Date.now();
    while (Date.now() - since < quietMs) {
      if (Date.now() > deadline) throw new Error(`FX kept writing for ${timeoutMs} ms`);
      await Bun.sleep(20);
      const now = this.stdoutBytes();
      if (now !== size) {
        size = now;
        since = Date.now();
      }
    }
  }

  /// Record a checkpoint at the current whole-frame count of the tape.
  async checkpoint(name: string, quietMs = 350): Promise<void> {
    await this.settle(quietMs);
    const count = this.frames().length;
    if (this.checkpoints.some((checkpoint) => checkpoint.name === name)) {
      throw new Error(`duplicate checkpoint ${name}`);
    }
    this.checkpoints.push({ name, frame: count });
  }

  /// Send one Ctrl+C and settle (the exit hint or a turn cancel).
  async ctrlC(): Promise<void> {
    await this.write("\x03");
    await this.settle(250);
  }

  /// Whether FX exited and wrote its status to the pane's scrollback.
  exitedStatus(): number | undefined {
    const match = this.tmux.captureScrollback().match(/FX_EXITED=(\d+)/);
    return match ? Number(match[1]) : undefined;
  }

  /// Wait for FX to exit, record its exit status and the terminal modes tmux
  /// holds after it exited.
  async waitExit(timeoutMs = 10_000): Promise<number> {
    const deadline = Date.now() + timeoutMs;
    for (;;) {
      const status = this.exitedStatus();
      if (status !== undefined) {
        this.exitStatus = status;
        this.restoredModes = this.tmux.terminalModes();
        return status;
      }
      if (Date.now() > deadline) throw new Error(`FX did not exit; pane:\n${this.tmux.capturePane()}`);
      await Bun.sleep(40);
    }
  }

  /// End FX as a person does, with Ctrl+C twice, and record its exit status
  /// and the terminal modes tmux holds after it exited.
  async exit(): Promise<number> {
    const deadline = Date.now() + 15_000;
    await this.ctrlC();
    for (;;) {
      if (this.exitedStatus() !== undefined) return await this.waitExit();
      if (Date.now() > deadline) throw new Error(`FX did not exit; pane:\n${this.tmux.capturePane()}`);
      try {
        this.tmux.sendHex(Buffer.from([0x03]));
      } catch {
        // The pane ended as FX exited.
      }
      await Bun.sleep(80);
      if (this.exitedStatus() !== undefined) return await this.waitExit();
    }
  }

  async close(): Promise<void> {
    this.tmux.kill();
    this.gateway.stop();
    if (this.cleanup) activeCleanups.delete(this.cleanup);
  }
}

