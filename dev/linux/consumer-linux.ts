import assert from "node:assert/strict"
import { createHash } from "node:crypto"
import { mkdirSync, mkdtempSync, readFileSync, realpathSync, rmSync } from "node:fs"
import { decode, fixture, rows, text } from "../observations.ts"
import { join } from "node:path"
import { setTimeout as sleep } from "node:timers/promises"
import { pathToFileURL } from "node:url"

const [usr, subject, runtime, modules] = process.argv.slice(2)
const { makeFxAdapter, fxResult } = await import(pathToFileURL(join(usr, "tools/subagent-bridge/src/fx.ts")).href)
const home = realpathSync(mkdtempSync(join(text(process.env.TMPDIR), "consumer-")))
const directory = join(home, "workspace")
const logDirectory = join(home, "jobs")
mkdirSync(directory)
mkdirSync(logDirectory)
const selection = { provider: "omlx", model: "private-model", runtimeVersion: "0.0.21", effort: "low" }
const calls: string[][] = []
const server = fixture(async (request, response) => {
  assert.equal(request.method, "POST")
  assert.equal(request.url, "/v1/chat/completions")
  assert.equal(request.headers.authorization, undefined)
  const chunks: Buffer[] = []
  for await (const part of request) chunks.push(part)
  const body = decode(Buffer.concat(chunks).toString())
  assert.equal(body.model, selection.model)
  assert.equal(body.stream, true)
  calls.push(rows(body.messages).map(m => text(m.content)))
  const reply = [
    { choices: [{ index: 0, delta: { role: "assistant", content: "fixture response" }, finish_reason: null }] },
    { choices: [{ index: 0, delta: {}, finish_reason: "stop" }] },
    { choices: [], usage: { prompt_tokens: 32, completion_tokens: 5, total_tokens: 37 } },
  ]
  response.writeHead(200, { "Content-Type": "text/event-stream" })
  response.end(reply.map(event => "data: " + JSON.stringify({ id: "response", model: selection.model, ...event }) + "\n\n").join("") + "data: [DONE]\n\n")
})
try {
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve))
  const addr = server.address()
  assert(addr && typeof addr === "object")
  const connection = {
    protocol: "openai-chat-completions", base_url: "http://127.0.0.1:" + addr.port + "/v1",
    auth: { type: "none" },
    model_metadata: { [selection.model]: { context_window: 131072, max_output_tokens: 8192, reasoning_efforts: { low: { reasoning_effort: "low" } } } },
  }
  const binary = runtime ? join(import.meta.dirname, "consumer-run-linux") : subject
  const extraEnv = runtime ? {TEST_RUNTIME:runtime, TEST_TREE:subject, TEST_ENDPOINT:"localhost:"+addr.port, TEST_POLICY:join(import.meta.dirname,"..","fixture.sb"), TEST_MODULES:modules ?? join(subject,".work/tmp/xmcp-modules")} : undefined
  const client = makeFxAdapter({
    extraEnv, pathEnv: "/usr/bin:/bin", transport: "cli", shell: "/bin/sh", binary, home, connection, provider: selection.provider,
    binarySha256: createHash("sha256").update(readFileSync(binary)).digest("hex"),
    maxSteps: 3, wallMs: 15000,
  })
  const input = { directory, logDirectory, selection, access: { kind: "read-only" } }
  let resume: string | undefined
  for (const prompt of ["first request", "second request"]) {
    const run = client.start({ ...input, prompt, resume })
    const deadline = Date.now() + 20000
    let status: ReturnType<typeof fxResult>
    do {
      await sleep(40)
      status = fxResult(run, selection)
    } while (status.state === "running" && Date.now() < deadline)
    assert.equal(status.state, "succeeded", JSON.stringify(status))
    assert.equal(status.result.finalText, "fixture response")
    assert.equal(status.result.usage.input_tokens, 32)
    assert.equal(status.result.usage.output_tokens, 5)
    assert.equal(status.result.usage.usage_source, "receipt")
    assert.equal(fxResult(run, { ...selection, model: "unrelated" }).state, "unknown_or_interrupted")
    assert.ok(status.result.sessionId)
    if (resume) assert.equal(status.result.sessionId, resume)
    resume = status.result.sessionId
  }
  assert.equal(calls.length, 2)
  assert.deepEqual(calls[1].slice(-3), ["first request", "fixture response", "second request"])
  console.log(JSON.stringify({ turns: calls.length, input: 32, output: 5, binding: "verified" }))
} finally {
  server.closeAllConnections()
  server.close()
  rmSync(home, {recursive: true, force: true})
}
