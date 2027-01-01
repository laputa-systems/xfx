// Copies an FX v1 session fixture family into a capture run's FX home, the
// way FX's own tests/e2e/saved-sessions.ts `copyV1Fixture` does, but with the
// workspace rewritten to the run's disposable workspace and the `continue`
// pointer re-keyed to sha256(workspace) so `-c` selects the fixture's
// remembered session.
import { createHash } from "node:crypto";
import { chmodSync, cpSync, existsSync, mkdirSync, readdirSync, readFileSync, statSync, utimesSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import type { Run } from "./driver";

export const FX_SOURCE_DEFAULT = join(process.env.HOME ?? "", "repos/laputa-systems/fx");
export const FIXTURES_REL = "tests/fixtures/v1-sessions";

export function fixturesRoot(): string {
  return join(process.env.FX_SOURCE ?? FX_SOURCE_DEFAULT, FIXTURES_REL);
}

function privatize(path: string): void {
  if (statSync(path).isDirectory()) {
    chmodSync(path, 0o700);
    for (const name of readdirSync(path)) privatize(join(path, name));
  } else {
    chmodSync(path, 0o600);
  }
}

export function copyV1Fixture(run: Run, kind: string, count = 1): string[] {
  const fixtures = fixturesRoot();
  const manifestPath = join(fixtures, "manifest.json");
  if (!existsSync(manifestPath)) throw new Error(`no FX v1 session fixtures at ${fixtures}`);
  const manifest = JSON.parse(readFileSync(manifestPath, "utf8")) as { kinds: Record<string, string[]> };
  const ids = (manifest.kinds[kind] ?? []).slice(0, count);
  if (ids.length !== count) throw new Error(`fixture kind ${kind} has ${manifest.kinds[kind]?.length ?? 0} sessions, not ${count}`);
  const sessions = join(run.fxHome, "sessions");
  mkdirSync(sessions, { recursive: true, mode: 0o700 });
  for (const id of ids) {
    const from = join(fixtures, kind, "sessions", id);
    const to = join(sessions, id);
    cpSync(from, to, { recursive: true });
    const metadataPath = join(to, "session.json");
    writeFileSync(metadataPath, JSON.stringify({ ...JSON.parse(readFileSync(metadataPath, "utf8")), workspace_root: run.workspace }));
    privatize(to);
    const log = join(to, "events.jsonl");
    const saved = JSON.parse(readFileSync(metadataPath, "utf8")).updated_at_ms;
    if (typeof saved === "number" && existsSync(log)) utimesSync(log, saved / 1000, saved / 1000);
  }
  // A fixture family with a `continue/` pointer remembers a session for its
  // original workspace; write the same pointer under this workspace's hash.
  const continueDir = join(fixtures, kind, "continue");
  if (existsSync(continueDir)) {
    for (const name of readdirSync(continueDir).sort()) {
      // AppleDouble resource-fork sidecars (._*) are not fixture data.
      if (name.startsWith(".")) continue;
      const rememberedId = readFileSync(join(continueDir, name), "utf8").trim();
      if (rememberedId.length === 0) continue;
      const key = createHash("sha256").update(run.workspace).digest("hex");
      const target = join(run.fxHome, "continue");
      mkdirSync(target, { recursive: true, mode: 0o700 });
      writeFileSync(join(target, key), `${rememberedId}\n`, { mode: 0o600 });
    }
  }
  return ids;
}
