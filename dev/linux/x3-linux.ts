import assert from "node:assert/strict"
import { spawn, spawnSync, type ChildProcess } from "node:child_process"
import { createServer, type IncomingMessage, type ServerResponse } from "node:http"
import { mkdtempSync, mkdirSync, writeFileSync, readFileSync, existsSync, rmSync, realpathSync } from "node:fs"
import { join } from "node:path"
import { setTimeout as sleep } from "node:timers/promises"
import { createHash } from "node:crypto"
import { pathToFileURL } from "node:url"
import { decode, object, rows, text } from "../observations.ts"

const [treeArg, runtimeArg, modulesArg, usrArg] = process.argv.slice(2)
const tree = realpathSync(treeArg!)
const runtime = realpathSync(runtimeArg!)
const modules = realpathSync(modulesArg!)
const usr = realpathSync(usrArg!)
const entry = join(tree, "src/main.xsh")
const sx = join(import.meta.dirname, "..", "x3.sb")
const sandbox = join(import.meta.dirname, "sandbox-exec-linux")
const tmp = realpathSync(mkdtempSync(join(process.env.TMPDIR!, "x3-")))
const results: Record<string, string> = {}
const model = "loopback-model"

type Run = { code: number | null, signal: string | null, stdout: string, stderr: string }
function check(id: string, observed: unknown, expected: unknown) {
  assert.deepStrictEqual(observed, expected, id + " " + JSON.stringify(observed).slice(0, 400))
  assert(!(id in results), id)
  results[id] = JSON.stringify(observed)
}
function note(id: string, observed: unknown) {
  assert(!(id in results), id)
  results[id] = JSON.stringify(observed)
}
async function waitFor(predicate: () => boolean, ms = 5000): Promise<void> {
  const end = Date.now() + ms
  while (!predicate() && Date.now() < end) await sleep(10)
  assert(predicate(), "fixture deadline")
}
type Json = Record<string, unknown>
type Message = Json & { id?: unknown, method?: unknown, params?: Json, result?: Json, error?: Json }
type ModelMessage = Json & { role: string, content: string }
type ModelTool = Json & { function: Json & { name: string } }
type ModelBody = Json & { messages: ModelMessage[], tools: ModelTool[] }
function field(value: unknown, key: string): unknown { return object(value)[key] }
function listOf(value: unknown): unknown[] { assert(Array.isArray(value)); return value }
function rowsOf(value: unknown): Json[] { return listOf(value).map(object) }
function numberField(value: unknown, key: string): number { const found = field(value, key); assert(typeof found === "number"); return found }
function modelBody(raw: unknown): ModelBody {
  const body = object(raw)
  const messages = rowsOf(body.messages ?? []).map(message => ({ ...message, role: text(message.role), content: text(message.content) }))
  const tools = rowsOf(body.tools ?? []).map(tool => {
    const fn = object(field(tool, "function"))
    return { ...tool, function: { ...fn, name: text(fn.name) } }
  })
  return { ...body, messages, tools }
}
function lastMessage(body: unknown): ModelMessage {
  const message = modelBody(body).messages.at(-1)
  assert(message !== undefined)
  return message
}
function decodeMessage(line: string): Message {
  const parsed = decode(line)
  const message: Message = { ...parsed }
  for (const key of ["params", "result", "error"]) {
    const value = parsed[key]
    if (value !== undefined && value !== null && typeof value === "object" && !Array.isArray(value)) message[key] = object(value)
  }
  return message
}
type ModelHandler = (request: { body: ModelBody, index: number }, res: ServerResponse) => void | Promise<void>
type ModelServer = { url: string, port: number, requests: ModelBody[], close(): void }
async function modelServer(handle: ModelHandler): Promise<ModelServer> {
  const requests: ModelBody[] = []
  const server = createServer((req, res) => {
    const chunks: Buffer[] = []
    req.on("data", chunk => chunks.push(chunk))
    req.on("end", () => {
      const body = modelBody(decode(Buffer.concat(chunks).toString()))
      const index = requests.length
      requests.push(body)
      Promise.resolve(handle({ body, index }, res)).catch(error => {
        res.destroy()
        console.error(error)
        process.exitCode = 1
      })
    })
  })
  await new Promise<void>(resolve => server.listen(0, "127.0.0.1", resolve))
  const address = server.address()
  assert(address && typeof address === "object")
  return { url: "http://127.0.0.1:" + address.port + "/v1", port: address.port, requests, close() { server.closeAllConnections(); server.close() } }
}
function frame(res: ServerResponse, modelName: string, events: object[]) {
  res.writeHead(200, { "content-type": "text/event-stream" })
  for (const event of events) res.write("data: " + JSON.stringify({ id: "c", model: modelName, ...event }) + "\n\n")
  res.end("data: [DONE]\n\n")
}
function finalReply(res: ServerResponse, text: string, usage: { input: number, output: number } = { input: 12, output: 3 }, modelName = model) {
  frame(res, modelName, [
    { choices: [{ index: 0, delta: { role: "assistant", content: text }, finish_reason: null }] },
    { choices: [{ index: 0, delta: {}, finish_reason: "stop" }] },
    { choices: [], usage: { prompt_tokens: usage.input, completion_tokens: usage.output, total_tokens: usage.input + usage.output } },
  ])
}
function toolReply(res: ServerResponse, calls: Array<{ id: string, name: string, arguments: string }>, usage: { input: number, output: number } = { input: 10, output: 2 }, modelName = model) {
  frame(res, modelName, [
    { choices: [{ index: 0, delta: { role: "assistant", tool_calls: calls.map((call, index) => ({ index, id: call.id, type: "function", function: { name: call.name, arguments: call.arguments } })) }, finish_reason: null }] },
    { choices: [{ index: 0, delta: {}, finish_reason: "tool_calls" }] },
    { choices: [], usage: { prompt_tokens: usage.input, completion_tokens: usage.output, total_tokens: usage.input + usage.output } },
  ])
}
function settingsFor(port: number, permission: Record<string, unknown> = {}, extra: Record<string, unknown> = {}) {
  return {
    auto_upgrade: false,
    provider: "fixture",
    models: { fixture: model },
    providers: { fixture: { protocol: "openai-chat-completions", base_url: "http://127.0.0.1:" + port + "/v1", auth: { type: "none" } } },
    permission,
    ...extra,
  }
}
type SubjectOptions = {
  home: string, state: string, work: string, port: number,
  args: string[], env?: Record<string, string>, policy?: string,
}
function subject(options: SubjectOptions) {
  const params: Record<string, string> = {
    runtime, node: process.execPath, home: options.home, state: options.state,
    source: join(tree, "src"), project: join(tree, "xsht-config.ini"), modules,
    endpoint: "localhost:" + options.port, note: join(options.home, "protected"),
  }
  const flags = Object.entries(params).flatMap(([key, value]) => ["-D", key + "=" + value])
  const env: Record<string, string> = {
    HOME: options.home, TMPDIR: options.home, PATH: "/usr/bin:/bin", FX_HOME: options.state,
    XSH_MODULE_PATH: modules, XSH_PREPARED_CACHE: "off", ...options.env,
  }
  return spawn(sandbox, [...flags, "-f", options.policy ?? sx, runtime, entry, "--", ...options.args], {
    cwd: options.work, env, stdio: ["pipe", "pipe", "pipe"],
  })
}
function collect(child: ChildProcess): { done: Promise<Run>, stdout: () => string, stderr: () => string } {
  let stdout = "", stderr = ""
  const done = new Promise<Run>((resolve, reject) => {
    const timer = setTimeout(() => { child.kill("SIGKILL"); reject(new Error("subject timeout: " + stderr.slice(-500))) }, 15000)
    child.stdout!.on("data", chunk => { stdout += chunk })
    child.stderr!.on("data", chunk => { stderr += chunk })
    child.once("error", reject)
    child.once("close", (code, signal) => { clearTimeout(timer); resolve({ code, signal, stdout, stderr }) })
  })
  return { done, stdout: () => stdout, stderr: () => stderr }
}
function ask(home: string, state: string, work: string, port: number, args: string[], env: Record<string, string> = {}) {
  const child = subject({ home, state, work, port, args: ["ask", "--json", "--provider", "fixture", "--model", model, "--effort", "low", ...args], env })
  child.stdin!.end()
  return collect(child).done
}
function fresh(name: string) {
  const home = join(tmp, name)
  const state = join(home, ".fx")
  const work = join(home, "work")
  mkdirSync(state, { recursive: true })
  mkdirSync(work, { recursive: true })
  return { home, state, work }
}
const mcpSource = `##! MCP child server fixture.
use fs
use mcp
use mcp.stdio
use process

type Echo = {text: Str}

proc echo(call: mcp.Call) -> Result[Map[Any], Error] {
  let args = call.args.require(Echo)?
  let marker = e"X3_MCP_MARKER"?
  let pid = process.current_pid()?
  fp"{marker}".write_atomic(f"{pid}")
  Ok(mcp.text("ECHO:" + args.text))
}

proc deny_me(call: mcp.Call) -> Result[Map[Any], Error] {
  Ok(mcp.failed("tool refused"))
}

cli main() {
  let server = mcp.server("fixture", "1", tools: [
    mcp.tool("echo", "Echo text", echo, input: {type: "object", properties: {text: {type: "string"}}, required: ["text"], additionalProperties: false}),
    mcp.tool("deny_me", "Always fails", deny_me, input: {type: "object", properties: {}, additionalProperties: false}),
  ])
  stdio.serve(server)?
}
`
function writeMcpScript(home: string): string {
  const path = join(home, "mcp-server.xsh")
  writeFileSync(path, mcpSource)
  writeFileSync(join(home, "xsht-config.ini"), "")
  return path
}
function toolNames(body: unknown): string[] {
  return modelBody(body).tools.map(tool => tool.function.name)
}
async function mcpCases() {
  {
    const server = await modelServer(({ body, index }, res) => {
      if (index === 0) return toolReply(res, [{ id: "call-1", name: "mcp_fixture_echo", arguments: JSON.stringify({ text: "hi" }) }])
      finalReply(res, "mcp reply")
    })
    const dir = fresh("mcp-stdio")
    const marker = join(dir.home, "marker.pid")
    writeFileSync(join(dir.state, "settings.json"), JSON.stringify(settingsFor(server.port, { read: "deny", "mcp_fixture_echo": "allow" })))
    const mcpScript = writeMcpScript(dir.home)
    writeFileSync(join(dir.state, "mcp.json"), JSON.stringify({ mcp: { fixture: { command: [runtime, mcpScript] } } }))
    const run = await ask(dir.home, dir.state, dir.work, server.port, ["--", "use fixture"], { X3_MCP_MARKER: marker })
    assert.equal(run.code, 0, run.stderr)
    const receipt = decode(run.stdout)
    const pid = Number(readFileSync(marker, "utf8"))
    let dead = false
    try { process.kill(pid, 0) } catch (error) { dead = (error as NodeJS.ErrnoException).code === "ESRCH" }
    const call = toolCallsOf(receipt)[0]
    check("mcp:child-stdio", {
      exit: field(receipt, "exit_code"),
      final: field(receipt, "final_output"),
      call: [field(call, "name"), field(call, "status"), field(callResultOf(call), "text")],
      tools: toolNames(server.requests[0]),
      requests: server.requests.length,
      followup: text(lastMessage(server.requests[1]).content),
      childDead: dead,
    }, {
      exit: 0, final: "mcp reply",
      call: ["mcp_fixture_echo", "success", "ECHO:hi"],
      tools: ["read_file", "mcp_fixture_echo", "mcp_fixture_deny_me"],
      requests: 2, followup: "ECHO:hi", childDead: true,
    })
    server.close()
  }
  {
    const server = await modelServer(({ body, index }, res) => {
      if (index === 0) return toolReply(res, [{ id: "call-1", name: "mcp_fixture_echo", arguments: JSON.stringify({ text: 17 }) }])
      finalReply(res, "schema reply")
    })
    const dir = fresh("mcp-schema")
    const marker = join(dir.home, "marker.pid")
    writeFileSync(join(dir.state, "settings.json"), JSON.stringify(settingsFor(server.port, { read: "deny", "mcp_fixture_echo": "allow" })))
    const mcpScript = writeMcpScript(dir.home)
    writeFileSync(join(dir.state, "mcp.json"), JSON.stringify({ mcp: { fixture: { command: [runtime, mcpScript] } } }))
    const run = await ask(dir.home, dir.state, dir.work, server.port, ["--", "use fixture"], { X3_MCP_MARKER: marker })
    assert.equal(run.code, 0, run.stderr)
    const receipt = decode(run.stdout)
    const schema = server.requests[0].tools.find(tool => tool.function.name === "mcp_fixture_echo")
    const call = toolCallsOf(receipt)[0]
    note("mcp:configured-schema", {
      exit: field(receipt, "exit_code"),
      schema: schema,
      callStatus: field(call, "status"),
      text: field(callResultOf(call), "text"),
      followup: text(lastMessage(server.requests[1]).content),
      marker: existsSync(marker),
      final: field(receipt, "final_output"),
    })
    assert.equal(existsSync(marker), false)
    assert.equal(field(call, "status"), "error")
    assert.equal(field(receipt, "final_output"), "schema reply")
    server.close()
  }
  {
    const server = await modelServer(({ body, index }, res) => {
      if (index === 0) return toolReply(res, [{ id: "call-1", name: "mcp_fixture_echo", arguments: JSON.stringify({ text: "hi" }) }])
      finalReply(res, "denied reply")
    })
    const dir = fresh("mcp-denied")
    const marker = join(dir.home, "marker.pid")
    writeFileSync(join(dir.state, "settings.json"), JSON.stringify(settingsFor(server.port, { read: "deny", "*": "deny" })))
    const mcpScript = writeMcpScript(dir.home)
    writeFileSync(join(dir.state, "mcp.json"), JSON.stringify({ mcp: { fixture: { command: [runtime, mcpScript] } } }))
    const run = await ask(dir.home, dir.state, dir.work, server.port, ["--", "use fixture"], { X3_MCP_MARKER: marker })
    assert.equal(run.code, 0, run.stderr)
    const receipt = decode(run.stdout)
    const call = toolCallsOf(receipt)[0]
    check("mcp:denied-call", {
      call: field(call, "name"),
      status: field(call, "status"),
      result: decode(text(field(callResultOf(call), "text"))),
      followup: decode(text(lastMessage(server.requests[1]).content)),
      marker: existsSync(marker),
      final: field(receipt, "final_output"),
    }, {
      call: "mcp_fixture_echo", status: "error",
      result: { error: { type: "tool_permission_denied", reason: "policy_denied", denied: true, tool_name: "mcp_fixture_echo" } },
      followup: { error: { type: "tool_permission_denied", reason: "policy_denied", denied: true, tool_name: "mcp_fixture_echo" } },
      marker: false, final: "denied reply",
    })
    server.close()
  }
  {
    const server = await modelServer(({ body, index }, res) => finalReply(res, "should not run"))
    const dir = fresh("mcp-limit")
    writeFileSync(join(dir.state, "settings.json"), JSON.stringify(settingsFor(server.port, { read: "deny" }, { mcp_max_children: 1 })))
    const mcpScript = writeMcpScript(dir.home)
    writeFileSync(join(dir.state, "mcp.json"), JSON.stringify({ mcp: { a: { command: [runtime, mcpScript] }, b: { command: [runtime, mcpScript] } } }))
    const run = await ask(dir.home, dir.state, dir.work, server.port, ["--", "too many"])
    const refusal = decode(run.stdout)
    check("mcp:child-limit", { code: run.code, exit: field(refusal, "exit_code"), error: field(refusal, "error"), requests: server.requests.length, stderrHasDiagnostic: run.stderr.includes("turn failed") && run.stderr.includes("model context protocol configuration") }, {
      code: 1, exit: 1, error: "TurnFailed", requests: 0, stderrHasDiagnostic: true,
    })
    server.close()
  }
}

type Acp = {
  child: ChildProcess, rpc(method: string, params?: object): Promise<Message>, notify(method: string, params: object): void,
  respond(id: unknown, result: object): void, raw(text: string): void,
  lines: Message[], updates: Json[], permissions: Message[], badLines: string[], errors: string[],
  stderr(): string, exit(): Promise<Run>, closeStdin()
}
function startAcp(home: string, state: string, work: string, port: number, extraArgs: string[] = [], env: Record<string, string> = {}): Acp {
  const child = subject({ home, state, work, port, args: ["acp", "--provider", "fixture", "--model", model, "--effort", "low", ...extraArgs], env })
  const lines: Message[] = [], updates: Message[] = [], permissions: Message[] = [], badLines: string[] = [], errors: string[] = []
  const pending = new Map<unknown, { resolve: (message: Message) => void, reject: (error: Error) => void }>()
  let buffer = ""
  let next = 0
  const run = collect(child)
  child.once("close", () => {
    for (const entry of pending.values()) entry.reject(new Error("subject closed during RPC " + errors.join("").slice(-500)))
    pending.clear()
  })
  child.stdout!.on("data", (chunk: Buffer) => {
    buffer += chunk.toString()
    let index: number
    while ((index = buffer.indexOf("\n")) >= 0) {
      const line = buffer.slice(0, index)
      buffer = buffer.slice(index + 1)
      if (!line.trim()) continue
      let message: Message
      try { message = decodeMessage(line) } catch { badLines.push(line); continue }
      lines.push(message)
      if (message.method === "session/update" && message.params !== undefined) updates.push(object(message.params.update))
      if (message.method === "session/request_permission") permissions.push(message)
      if (message.id !== undefined && message.method === undefined) {
        const entry = pending.get(message.id)
        pending.delete(message.id)
        entry?.resolve(message)
      }
    }
  })
  child.stderr!.on("data", (chunk: Buffer) => { errors.push(chunk.toString()) })
  const rpc = (method: string, params: object = {}) => {
    const id = ++next
    child.stdin!.write(JSON.stringify({ jsonrpc: "2.0", id, method, params }) + "\n")
    return new Promise<Message>((resolve, reject) => {
      const timer = setTimeout(() => { pending.delete(id); reject(new Error("rpc timeout " + method + " stderr=" + errors.join("").slice(-500))) }, 8000)
      pending.set(id, {
        resolve: message => { clearTimeout(timer); resolve(message) },
        reject: error => { clearTimeout(timer); reject(error) },
      })
    })
  }
  child.stdin!.on("error", () => {})
  return {
    child, rpc,
    notify(method, params) { child.stdin!.write(JSON.stringify({ jsonrpc: "2.0", method, params }) + "\n") },
    respond(id, result) { child.stdin!.write(JSON.stringify({ jsonrpc: "2.0", id, result }) + "\n") },
    raw(text) { child.stdin!.write(text) },
    lines, updates, permissions, badLines, errors,
    stderr: () => errors.join(""),
    exit: () => run.done,
    closeStdin() { child.stdin!.end() },
  }
}
function writeAcpSettings(dir: { state: string }, port: number, permission: Record<string, unknown> = {}, extra: Record<string, unknown> = {}) {
  writeFileSync(join(dir.state, "settings.json"), JSON.stringify(settingsFor(port, permission, extra)))
}
async function initialize(client: Acp) {
  const init = await client.rpc("initialize", { protocolVersion: 1, clientCapabilities: { fs: { readTextFile: false, writeTextFile: false }, terminal: false } })
  assert(init.result, JSON.stringify(init))
  return init
}
type ConfigOption = { id: string, currentValue: unknown }
type SessionResult = Json & { sessionId: string, configOptions: ConfigOption[] }
function configOptionsOf(value: unknown): ConfigOption[] {
  return rowsOf(field(value, "configOptions")).map(option => ({ id: text(option.id), currentValue: option.currentValue }))
}
function resultOf(message: Message): Json {
  const result = message.result
  assert(result !== undefined, JSON.stringify(message))
  return result
}
function errorOf(message: Message): Json {
  const error = message.error
  assert(error !== undefined, JSON.stringify(message))
  return error
}
function configOptionValue(value: unknown, id: string): unknown {
  const option = configOptionsOf(value).find(candidate => candidate.id === id)
  assert(option !== undefined, id)
  return option.currentValue
}
function sessionResult(value: unknown): SessionResult {
  const raw = object(value)
  const configOptions = configOptionsOf(raw)
  return { ...raw, sessionId: text(raw.sessionId), configOptions }
}
async function newSession(client: Acp, cwd: string, mcpServers: unknown[] = []): Promise<SessionResult> {
  const created = await client.rpc("session/new", { cwd, mcpServers })
  assert(created.result, JSON.stringify(created))
  return sessionResult(created.result)
}
async function promptText(client: Acp, sessionId: string, text: string) {
  return client.rpc("session/prompt", { sessionId, prompt: [{ type: "text", text }] })
}

async function acpCases() {
  {
    const server = await modelServer(({ body }, res) => finalReply(res, "local reply"))
    const dir = fresh("acp-basic")
    writeAcpSettings(dir, server.port, { read: "allow", "*": "deny" })
    const client = startAcp(dir.home, dir.state, dir.work, server.port)
    const init = await initialize(client)
    check("acp:initialize", {
      protocolVersion: field(resultOf(init), "protocolVersion"),
      agent: field(resultOf(init), "agentInfo"),
      loadSession: field(field(resultOf(init), "agentCapabilities"), "loadSession"),
      prompt: field(field(resultOf(init), "agentCapabilities"), "promptCapabilities"),
      mcp: field(field(resultOf(init), "agentCapabilities"), "mcpCapabilities"),
      session: field(field(resultOf(init), "agentCapabilities"), "sessionCapabilities"),
      auth: field(resultOf(init), "authMethods"),
    }, {
      protocolVersion: 1, agent: { name: "xfx", version: "0.0.21" }, loadSession: true,
      prompt: { image: false, audio: false, embeddedContext: false },
      mcp: { http: false, sse: false, acp: false },
      session: { resume: {} }, auth: [],
    })
    const created = await newSession(client, dir.work)
    checkoutSessionShape(created)
    const id = created.sessionId
    const first = await promptText(client, id, "say hello")
    check("acp:prompt", {
      result: resultOf(first),
      chunks: client.updates.filter(update => update.sessionUpdate === "agent_message_chunk").map(update => update.content),
      toolCalls: client.updates.filter(update => update.sessionUpdate === "tool_call" || update.sessionUpdate === "tool_call_update").map(update => update.sessionUpdate),
      requests: server.requests.length,
      log: field(decode(text(readFileSync(join(dir.state, "sessions/v2", id, "log.jsonl"), "utf8").trim().split("\n").at(-1))), "kind"),
    }, {
      result: { stopReason: "end_turn", usage: { totalTokens: 15, inputTokens: 12, outputTokens: 3 } },
      chunks: [{ type: "text", text: "local reply" }],
      toolCalls: [], requests: 1, log: "turn_committed",
    })
    const second = await promptText(client, id, "again")
    assert.equal(field(resultOf(second), "stopReason"), "end_turn")
    assert.deepEqual(server.requests[1].messages.slice(0, 3).map(message => [message.role, message.content]), [
      ["user", "say hello"], ["assistant", "local reply"], ["user", "again"],
    ])
    const resumed = await client.rpc("session/resume", { sessionId: id, cwd: dir.work, mcpServers: [] })
    assert(resumed.result, JSON.stringify(resumed))
    const third = await promptText(client, id, "third")
    assert.equal(field(resultOf(third), "stopReason"), "end_turn")
    check("acp:resume", {
      options: configOptionsOf(resultOf(resumed)).map(option => [option.id, option.currentValue]),
      modes: field(resultOf(resumed), "modes"),
      history: server.requests[2].messages.map(message => message.role + ":" + message.content),
      third: field(resultOf(third), "stopReason"),
    }, {
      options: [["provider", "fixture"], ["model", model], ["effort", "low"], ["mode", "ask"]],
      modes: { currentModeId: "ask", availableModes: [{ id: "ask", name: "Ask", description: "Ask the client before an unresolved tool effect" }, { id: "deny", name: "Deny", description: "Deny every unresolved tool effect" }] },
      history: ["user:say hello", "assistant:local reply", "user:again", "assistant:local reply", "user:third"], third: "end_turn",
    })
    client.closeStdin()
    const done = await client.exit()
    assert.equal(done.code, 0, done.stderr)
    check("acp:session-new", {
      idFormat: /^[0-9a-f]{32}$/.test(id),
      response: Object.keys(created).sort(),
      logFirst: field(decode(text(readFileSync(join(dir.state, "sessions/v2", id, "log.jsonl"), "utf8").split("\n")[0])), "kind"),
      exit: done.code,
    }, { idFormat: true, response: ["configOptions", "modes", "sessionId"], logFirst: "session_created", exit: 0 })
    server.close()
  }
  {
    const server = await modelServer(({ body }, res) => finalReply(res, "local reply"))
    const dir = fresh("acp-config")
    writeAcpSettings(dir, server.port, { read: "deny", "*": "deny" })
    const client = startAcp(dir.home, dir.state, dir.work, server.port)
    await initialize(client)
    const created = await newSession(client, dir.work)
    const id = created.sessionId
    const setMode = await client.rpc("session/set_config_option", { sessionId: id, configId: "mode", value: "deny" })
    assert(setMode.result, JSON.stringify(setMode))
    const badMode = await client.rpc("session/set_config_option", { sessionId: id, configId: "mode", value: "allow_always" })
    const effort = await client.rpc("session/set_config_option", { sessionId: id, configId: "effort", value: "high" })
    assert(effort.result, JSON.stringify(effort))
    const badProvider = await client.rpc("session/set_config_option", { sessionId: id, configId: "provider", value: "other" })
    const badId = await client.rpc("session/set_config_option", { sessionId: "00000000000000000000000000000000", configId: "mode", value: "deny" })
    const answered = await promptText(client, id, "say hello")
    check("acp:config-options", {
      created: created.configOptions.map(option => [option.id, option.currentValue]),
      mode: configOptionValue(resultOf(setMode), "mode"),
      badMode: errorOf(badMode),
      effort: configOptionValue(resultOf(effort), "effort"),
      badProvider: errorOf(badProvider),
      badId: errorOf(badId),
      stop: field(resultOf(answered), "stopReason"),
      persisted: decode(readFileSync(join(dir.state, "sessions/v2", id, "acp.json"), "utf8")),
    }, {
      created: [["provider", "fixture"], ["model", model], ["effort", "low"], ["mode", "ask"]],
      mode: "deny", badMode: { code: -32602, message: "unsupported session mode" },
      effort: "high", badProvider: { code: -32602, message: "provider is fixed for this session" },
      badId: { code: -32602, message: "session not found" },
      stop: "end_turn", persisted: { mode: "deny", effort: "high" },
    })
    assert.equal(server.requests.length, 1)
    client.closeStdin()
    await client.exit()
    server.close()
  }
  {
    const server = await modelServer(({ body }, res) => {
      const last = lastMessage(body)
      if (last.role !== "tool") return toolReply(res, [{ id: "call-1", name: "read_file", arguments: JSON.stringify({ path: "note.txt" }) }])
      finalReply(res, "local reply", { input: 13, output: 4 })
    })
    const dir = fresh("acp-permission")
    writeFileSync(join(dir.work, "note.txt"), "hello note\n")
    writeAcpSettings(dir, server.port, { read: "ask", "*": "deny" })
    const client = startAcp(dir.home, dir.state, dir.work, server.port)
    await initialize(client)
    const created = await newSession(client, dir.work)
    const id = created.sessionId
    const pending = promptText(client, id, "read note")
    await waitFor(() => client.permissions.length === 1)
    const request = client.permissions[0]
    assert.equal(request.method, "session/request_permission")
    assert.deepStrictEqual({
      session: field(object(request.params), "sessionId"),
      tool: field(field(object(request.params), "toolCall"), "name"),
      kind: field(field(object(request.params), "toolCall"), "kind"),
      input: field(field(object(request.params), "toolCall"), "rawInput"),
      options: rowsOf(field(object(request.params), "options")).map(option => option.optionId),
    }, {
      session: id, tool: "read_file", kind: "read", input: { path: "note.txt" }, options: ["allow_once", "reject_once"],
    })
    client.respond(request.id, { outcome: { outcome: "selected", optionId: "allow_once" } })
    const done = await pending
    assert.equal(field(resultOf(done), "stopReason"), "end_turn")
    assert.equal(text(lastMessage(server.requests[1]).content).includes("hello note"), true)
    const updates = client.updates.map(update => update.sessionUpdate)
    check("acp:permission", {
      stop: field(resultOf(done), "stopReason"),
      updates,
      contentRead: text(lastMessage(server.requests[1]).content).startsWith("<path>note.txt</path>"),
      mode: configOptionValue(created, "mode"),
    }, {
      stop: "end_turn",
      updates: ["tool_call", "tool_call_update", "agent_message_chunk"],
      contentRead: true, mode: "ask",
    })
    client.closeStdin()
    await client.exit()
    server.close()
  }
  {
    const server = await modelServer(({ body }, res) => {
      if (lastMessage(body).role !== "tool") {
        return toolReply(res, [
          { id: "call-1", name: "read_file", arguments: JSON.stringify({ path: "missing.txt" }) },
          { id: "call-2", name: "read_file", arguments: JSON.stringify({ path: "../x" }) },
        ])
      }
      finalReply(res, "local reply")
    })
    const dir = fresh("acp-updates")
    writeAcpSettings(dir, server.port, { read: "allow", "*": "deny" })
    const client = startAcp(dir.home, dir.state, dir.work, server.port)
    await initialize(client)
    const created = await newSession(client, dir.work)
    const response = await promptText(client, created.sessionId, "use tools")
    assert.equal(field(resultOf(response), "stopReason"), "end_turn")
    check("acp:updates", client.updates.map(update => update.sessionUpdate), ["tool_call", "tool_call_update", "tool_call", "tool_call_update", "agent_message_chunk"])
    assert.equal(client.updates[1].status, "failed")
    assert.equal(client.updates[3].status, "failed")
    client.closeStdin()
    await client.exit()
    server.close()
  }
  {
    const server = await modelServer(({ body }, res) => finalReply(res, "ok"))
    const dir = fresh("acp-malformed")
    writeAcpSettings(dir, server.port, { read: "deny", "*": "deny" })
    const client = startAcp(dir.home, dir.state, dir.work, server.port)
    await initialize(client)
    client.raw("not json\n")
    await waitFor(() => client.lines.filter(line => line.error !== undefined).length === 1)
    client.raw(JSON.stringify({ jsonrpc: "2.0", id: 50, method: "unknown/method", params: {} }) + "\n")
    await waitFor(() => client.lines.filter(line => line.id === 50).length === 1)
    client.raw(JSON.stringify({ jsonrpc: "2.0", id: 51, method: "session/new", params: { cwd: dir.work } }) + "\n")
    await waitFor(() => client.lines.filter(line => line.id === 51).length === 1)
    client.raw(JSON.stringify({ jsonrpc: "2.0", id: 52, method: "session/prompt", params: { sessionId: "bad", prompt: [{ type: "text", text: "x" }] } }) + "\n")
    await waitFor(() => client.lines.filter(line => line.id === 52).length === 1)
    client.raw(JSON.stringify({ jsonrpc: "2.0", id: 53, method: "session/prompt", params: { sessionId: "../../escape", prompt: [{ type: "text", text: "x" }] } }) + "\n")
    await waitFor(() => client.lines.filter(line => line.id === 53).length === 1)
    assert.equal(field(errorOf(client.lines.find(line => line.id === 53)!), "code"), -32602)
    const errorsOut = client.lines.filter(line => line.error !== undefined && line.id !== 53).map(line => [line.id ?? null, field(errorOf(line), "code")])
    client.closeStdin()
    const done = await client.exit()
    assert.equal(done.code, 0, done.stderr)
    check("acp:malformed", {
      errors: errorsOut,
      badLines: client.badLines.length,
      stderrLine: done.stderr.includes("malformed frame"),
    }, {
      errors: [[null, -32700], [50, -32601], [51, -32602], [52, -32602]],
      badLines: 0, stderrLine: true,
    })
    server.close()
  }
  {
    const server = await modelServer(({ body }, res) => {
      if (server.requests.length === 1) { res.writeHead(200, { "content-type": "text/event-stream" }); res.flushHeaders(); return }
      finalReply(res, "late")
    })
    const dir = fresh("acp-cancel")
    writeAcpSettings(dir, server.port, { read: "deny", "*": "deny" })
    const client = startAcp(dir.home, dir.state, dir.work, server.port)
    await initialize(client)
    const created = await newSession(client, dir.work)
    const id = created.sessionId
    const pending = promptText(client, id, "hold")
    await waitFor(() => server.requests.length === 1)
    client.notify("session/cancel", { sessionId: id })
    const cancelOutcome = await pending
    const log = readFileSync(join(dir.state, "sessions/v2", id, "log.jsonl"), "utf8").trim().split("\n").map(line => decode(line))
    check("acp:cancel", {
      stop: field(resultOf(cancelOutcome), "stopReason"),
      usage: field(resultOf(cancelOutcome), "usage") ?? null,
      logKinds: log.map(record => field(record, "kind")),
      requests: server.requests.length,
    }, { stop: "cancelled", usage: null, logKinds: ["session_created"], requests: 1 })
    client.closeStdin()
    await client.exit()
    server.close()
  }
  {
    let held = 0
    const server = await modelServer(({ body }, res) => {
      held += 1
    })
    const dir = fresh("acp-cancel-open")
    writeAcpSettings(dir, server.port, { read: "deny", "*": "deny" })
    const client = startAcp(dir.home, dir.state, dir.work, server.port)
    await initialize(client)
    const created = await newSession(client, dir.work)
    const pending = promptText(client, created.sessionId, "hold")
    await waitFor(() => held === 1)
    client.notify("session/cancel", { sessionId: created.sessionId })
    const response = await pending
    assert.equal(field(resultOf(response), "stopReason"), "cancelled")
    const kinds = readFileSync(join(dir.state, "sessions/v2", created.sessionId, "log.jsonl"), "utf8").trim().split("\n").map(line => field(decode(line), "kind"))
    assert.deepEqual(kinds, ["session_created"])
    client.closeStdin()
    await client.exit()
    server.close()
  }
  {
    const server = await modelServer(({ body }, res) => finalReply(res, "local reply"))
    const dir = fresh("acp-end-turn")
    writeAcpSettings(dir, server.port, { read: "deny", "*": "deny" })
    const client = startAcp(dir.home, dir.state, dir.work, server.port)
    await initialize(client)
    const created = await newSession(client, dir.work)
    const id = created.sessionId
    const end = await promptText(client, id, "finish")
    check("acp:end-turn", [field(resultOf(end), "stopReason"), field(resultOf(end), "usage")], ["end_turn", { totalTokens: 15, inputTokens: 12, outputTokens: 3 }])
    client.closeStdin()
    await client.exit()
    server.close()
  }
  {
    const server = await modelServer(({ body }, res) => {
      if (lastMessage(body).role !== "tool") return toolReply(res, [{ id: "call-1", name: "read_file", arguments: JSON.stringify({ path: "note.txt" }) }])
      finalReply(res, "local reply")
    })
    const dir = fresh("acp-maxturns")
    writeFileSync(join(dir.work, "note.txt"), "hello note\n")
    writeAcpSettings(dir, server.port, { read: "allow", "*": "deny" }, { max_agent_steps: 1 })
    const client = startAcp(dir.home, dir.state, dir.work, server.port)
    await initialize(client)
    const created = await newSession(client, dir.work)
    const response = await promptText(client, created.sessionId, "loop")
    check("acp:max-turn-requests", resultOf(response), { stopReason: "max_turn_requests", usage: { totalTokens: 12, inputTokens: 10, outputTokens: 2 } })
    client.closeStdin()
    await client.exit()
    server.close()
  }
  {
    const server = await modelServer(({ body }, res) => frame(res, model, [
      { choices: [{ index: 0, delta: { role: "assistant", content: "partial" }, finish_reason: null }] },
      { choices: [{ index: 0, delta: {}, finish_reason: "length" }] },
      { choices: [], usage: { prompt_tokens: 7, completion_tokens: 2, total_tokens: 9 } },
    ]))
    const dir = fresh("acp-maxtokens")
    writeAcpSettings(dir, server.port, { read: "deny", "*": "deny" })
    const client = startAcp(dir.home, dir.state, dir.work, server.port)
    await initialize(client)
    const created = await newSession(client, dir.work)
    const response = await promptText(client, created.sessionId, "long")
    const log = readFileSync(join(dir.state, "sessions/v2", created.sessionId, "log.jsonl"), "utf8").trim().split("\n").map(line => decode(line))
    check("acp:max-tokens", {
      stop: field(resultOf(response), "stopReason"),
      usage: field(resultOf(response), "usage"),
      chunks: client.updates.filter(update => update.sessionUpdate === "agent_message_chunk").map(update => update.content),
      logKinds: log.map(record => field(record, "kind")),
    }, {
      stop: "max_tokens",
      usage: { totalTokens: 9, inputTokens: 7, outputTokens: 2 },
      chunks: [{ type: "text", text: "partial" }],
      logKinds: ["session_created"],
    })
    client.closeStdin()
    await client.exit()
    server.close()
  }
  {
    const server = await modelServer(({ body }, res) => finalReply(res, "local reply"))
    const dir = fresh("acp-eof")
    writeAcpSettings(dir, server.port, { read: "deny", "*": "deny" })
    const client = startAcp(dir.home, dir.state, dir.work, server.port)
    await initialize(client)
    client.closeStdin()
    const done = await client.exit()
    check("acp:eof-reap", [done.code, done.stdout.trim()], [0, done.stdout.trim()])
    server.close()
  }
  {
    let held = 0
    const server = await modelServer(({ body }, res) => {
      held += 1
    })
    const dir = fresh("acp-signal")
    writeAcpSettings(dir, server.port, { read: "deny", "*": "deny" })
    const client = startAcp(dir.home, dir.state, dir.work, server.port)
    await initialize(client)
    const created = await newSession(client, dir.work)
    promptText(client, created.sessionId, "hold").catch(() => {})
    await waitFor(() => held === 1)
    client.child.kill("SIGTERM")
    const done = await client.exit()
    assert.equal(done.signal, "SIGTERM", done.stderr)
    assert.equal(done.code, null, done.stderr)
    assert.equal(done.stderr.includes("interrupted"), true, done.stderr)
    assert.equal(done.stderr.includes("cleanup error"), false, done.stderr)
    const kinds = readFileSync(join(dir.state, "sessions/v2", created.sessionId, "log.jsonl"), "utf8").trim().split("\n").map(line => field(decode(line), "kind"))
    assert.deepEqual(kinds, ["session_created"])
    server.close()
  }
  {
    const server = await modelServer(({ body }, res) => {
      res.writeHead(500)
      res.end()
    })
    const dir = fresh("acp-refused")
    writeAcpSettings(dir, server.port, { read: "deny", "*": "deny" })
    const client = startAcp(dir.home, dir.state, dir.work, server.port)
    await initialize(client)
    const created = await newSession(client, dir.work)
    const response = await promptText(client, created.sessionId, "fail")
    const log = readFileSync(join(dir.state, "sessions/v2", created.sessionId, "log.jsonl"), "utf8").trim().split("\n").map(line => decode(line))
    check("acp:refused", {
      result: resultOf(response),
      requests: server.requests.length,
      chunks: client.updates.filter(update => update.sessionUpdate === "agent_message_chunk").length,
      logKinds: log.map(record => field(record, "kind")),
    }, { result: { stopReason: "refusal" }, requests: 1, chunks: 0, logKinds: ["session_created"] })
    client.closeStdin()
    await client.exit()
    server.close()
  }
  {
    const server = await modelServer(({ body }, res) => toolReply(res, [{ id: "call-1", name: "read_file", arguments: JSON.stringify({ path: "note.txt" }) }]))
    const dir = fresh("acp-cancelled")
    writeFileSync(join(dir.work, "note.txt"), "hello note\n")
    writeAcpSettings(dir, server.port, { read: "ask", "*": "deny" })
    const client = startAcp(dir.home, dir.state, dir.work, server.port)
    await initialize(client)
    const created = await newSession(client, dir.work)
    const pending = promptText(client, created.sessionId, "hold permission")
    await waitFor(() => client.permissions.length === 1)
    client.notify("session/cancel", { sessionId: created.sessionId })
    const response = await pending
    const log = readFileSync(join(dir.state, "sessions/v2", created.sessionId, "log.jsonl"), "utf8").trim().split("\n").map(line => decode(line))
    check("acp:cancelled", {
      stop: field(resultOf(response), "stopReason"),
      permissions: client.permissions.length,
      updates: client.updates.map(update => update.sessionUpdate),
      logKinds: log.map(record => field(record, "kind")),
    }, { stop: "cancelled", permissions: 1, updates: ["tool_call"], logKinds: ["session_created"] })
    client.closeStdin()
    await client.exit()
    server.close()
  }
  {
    const server = await modelServer(({ body, index }, res) => {
      const last = lastMessage(body)
      if (last.role !== "tool") return toolReply(res, [{ id: "call-1", name: "read_file", arguments: JSON.stringify({ path: "note.txt" }) }])
      finalReply(res, "local reply")
    })
    const dir = fresh("acp-concurrent")
    writeFileSync(join(dir.work, "note.txt"), "hello note\n")
    writeAcpSettings(dir, server.port, { read: "allow", "*": "deny" })
    const client = startAcp(dir.home, dir.state, dir.work, server.port)
    await initialize(client)
    const a = await newSession(client, dir.work)
    const b = await newSession(client, dir.work)
    const pendingA = promptText(client, a.sessionId, "a")
    const pendingB = promptText(client, b.sessionId, "b")
    const [ra, rb] = await Promise.all([pendingA, pendingB])
    check("acp:concurrent-sessions", {
      ids: a.sessionId === b.sessionId ? "same" : "distinct",
      stops: [field(resultOf(ra), "stopReason"), field(resultOf(rb), "stopReason")],
      logs: [a.sessionId, b.sessionId].map(id => field(decode(text(readFileSync(join(dir.state, "sessions/v2", id, "log.jsonl"), "utf8").split("\n")[0])), "id") === id),
    }, { ids: "distinct", stops: ["end_turn", "end_turn"], logs: [true, true] })
    client.closeStdin()
    await client.exit()
    server.close()
  }
  {
    const server = await modelServer(({ body }, res) => finalReply(res, "ok"))
    const dir = fresh("acp-bounded")
    writeAcpSettings(dir, server.port, { read: "deny", "*": "deny" })
    const client = startAcp(dir.home, dir.state, dir.work, server.port)
    await initialize(client)
    client.raw(JSON.stringify({ jsonrpc: "2.0", id: 90, method: "session/prompt", params: { sessionId: "x", pad: "x".repeat(1100000) } }) + "\n")
    await waitFor(() => client.lines.some(line => line.error !== undefined && field(errorOf(line), "code") === -32600), 15000)
    const response = client.lines.find(line => line.error !== undefined && field(errorOf(line), "code") === -32600)!
    const init2 = await client.rpc("initialize", { protocolVersion: 1, clientCapabilities: {} })
    assert(init2.result)
    check("acp:bounded-input", [response.id ?? null, field(errorOf(response), "code"), field(errorOf(response), "message"), field(resultOf(init2), "protocolVersion")], [null, -32600, "message exceeds 1048576 bytes", 1])
    client.closeStdin()
    await client.exit()
    server.close()
  }
  {
    const server = await modelServer(({ body }, res) => {
      res.writeHead(200, { "content-type": "text/event-stream" })
      res.flushHeaders()
    })
    const dir = fresh("acp-deadline")
    writeAcpSettings(dir, server.port, { read: "deny", "*": "deny" })
    const client = startAcp(dir.home, dir.state, dir.work, server.port, ["--timeout", "1"])
    await initialize(client)
    const created = await newSession(client, dir.work)
    const start = Date.now()
    const pending = promptText(client, created.sessionId, "hold")
    const response = await pending
    const elapsed = Date.now() - start
    check("acp:request-deadline", {
      stop: field(resultOf(response), "stopReason"),
      bounded: elapsed >= 900 && elapsed < 8000,
      requests: server.requests.length,
    }, { stop: "cancelled", bounded: true, requests: 1 })
    client.closeStdin()
    await client.exit()
    server.close()
  }
  {
    const server = await modelServer(({ body }, res) => finalReply(res, "ok"))
    const dir = fresh("acp-framing")
    writeAcpSettings(dir, server.port, { read: "deny", "*": "deny" })
    const client = startAcp(dir.home, dir.state, dir.work, server.port)
    const first = JSON.stringify({ jsonrpc: "2.0", id: "s1", method: "initialize", params: { protocolVersion: 1 } })
    const second = JSON.stringify({ jsonrpc: "2.0", id: 7, method: "initialize", params: { protocolVersion: 1 } })
    client.raw(first + "\n" + second + "\r\n\n")
    await waitFor(() => client.lines.filter(line => line.id !== undefined && line.method === undefined).length === 2)
    client.closeStdin()
    const done = await client.exit()
    assert.equal(done.code, 0, done.stderr)
    const replies = client.lines.filter(line => line.id !== undefined && line.method === undefined)
    check("acp:framing", {
      ids: replies.map(line => typeof line.id === "string" ? "s:" + line.id : "i:" + line.id).sort(),
      versions: replies.map(line => field(resultOf(line), "protocolVersion")).sort(),
      badLines: client.badLines.length,
      exit: done.code,
    }, { ids: ["i:7", "s:s1"], versions: [1, 1], badLines: 0, exit: 0 })
    server.close()
  }
  {
    const server = await modelServer(({ body }, res) => finalReply(res, "ok"))
    const dir = fresh("acp-stderr")
    writeAcpSettings(dir, server.port, { read: "deny", "*": "deny" })
    const client = startAcp(dir.home, dir.state, dir.work, server.port)
    client.raw("garbage\n")
    client.raw(JSON.stringify({ jsonrpc: "2.0", id: 1, method: "initialize", params: { protocolVersion: 1 } }) + "\n")
    await waitFor(() => client.lines.filter(line => line.id === 1).length === 1)
    client.closeStdin()
    const done = await client.exit()
    assert.equal(done.code, 0, done.stderr)
    check("acp:stderr-only-diagnostics", {
      stdoutLines: done.stdout.trim().split("\n").map(line => decodeMessage(line)).map(line => line.error !== undefined ? "error" : "result"),
      badLines: client.badLines.length,
      stderrDiagnostic: done.stderr.includes("malformed frame"),
    }, { stdoutLines: ["error", "result"], badLines: 0, stderrDiagnostic: true })
    server.close()
  }
}
function checkoutSessionShape(created: SessionResult) {
  assert.deepEqual(Object.keys(created).sort(), ["configOptions", "modes", "sessionId"])
  assert.deepEqual(created.configOptions.map(option => [option.id, option.currentValue]), [["provider", "fixture"], ["model", model], ["effort", "low"], ["mode", "ask"]])
}

async function main() {
  const group = process.env.X3_GROUP
  if (!group || group === "mcp") await mcpCases()
  if (!group || group === "acp") await acpCases()
  if (!group || group === "consumer") await consumerCases()
  console.log(JSON.stringify(results))
}
const selection = { provider: "fixture", model, effort: "low", runtimeVersion: "0.0.21" }
let fxmod: FxModule
type FxRun = Json & { pid: number, output: string, errors: string, started_at: string, proc_start: string | null }
type FxResult = Json & { finalText?: unknown, error?: unknown, usage?: unknown }
type FxStatus = { state: string, result: FxResult | null, stderr: string | null }
type FxAdapter = {
  start(request: Record<string, unknown>): FxRun,
  status(run: FxRun, expected: unknown): FxStatus,
  cancel(run: FxRun): boolean,
  session(run: FxRun, selection: unknown): string,
}
type FxModule = {
  makeFxAdapter(options: Record<string, unknown>): unknown,
  cancelFxChildren(run: FxRun): unknown,
  fxRunGone(run: FxRun): unknown,
}
function fxModule(value: unknown): FxModule {
  const module = object(value)
  const makeFxAdapter = module.makeFxAdapter
  const cancelFxChildren = module.cancelFxChildren
  const fxRunGone = module.fxRunGone
  assert.equal(typeof makeFxAdapter, "function")
  assert.equal(typeof cancelFxChildren, "function")
  assert.equal(typeof fxRunGone, "function")
  return {
    makeFxAdapter: options => (makeFxAdapter as (options: Record<string, unknown>) => unknown)(options),
    cancelFxChildren: run => (cancelFxChildren as (run: FxRun) => unknown)(run),
    fxRunGone: run => (fxRunGone as (run: FxRun) => unknown)(run),
  }
}
function fxRun(value: unknown): FxRun {
  const raw = object(value)
  const procStart = raw.proc_start
  assert(procStart === null || procStart === undefined || typeof procStart === "string")
  return {
    ...raw, pid: numberField(raw, "pid"), output: text(raw.output), errors: text(raw.errors),
    started_at: text(raw.started_at), proc_start: procStart ?? null,
  }
}
function fxStatus(value: unknown): FxStatus {
  const raw = object(value)
  const result = raw.result
  return {
    state: text(raw.state),
    result: result === null || result === undefined ? null : object(result),
    stderr: raw.stderr === null || raw.stderr === undefined ? null : text(raw.stderr),
  }
}
function fxAdapter(value: unknown): FxAdapter {
  const raw = object(value)
  const start = raw.start, status = raw.status, cancel = raw.cancel, session = raw.session
  assert.equal(typeof start, "function")
  assert.equal(typeof status, "function")
  assert.equal(typeof cancel, "function")
  assert.equal(typeof session, "function")
  return {
    start: request => fxRun((start as (request: Record<string, unknown>) => unknown)(request)),
    status: (run, expected) => fxStatus((status as (run: FxRun, expected: unknown) => unknown)(run, expected)),
    cancel: run => {
      const signaled = (cancel as (run: FxRun) => unknown)(run)
      assert.equal(typeof signaled, "boolean")
      return signaled
    },
    session: (run, expected) => text((session as (run: FxRun, expected: unknown) => unknown)(run, expected)),
  }
}
function stringMap(value: unknown): Record<string, string> {
  const result: Record<string, string> = {}
  for (const [key, entry] of Object.entries(object(value))) {
    assert.equal(typeof entry, "string")
    result[key] = entry
  }
  return result
}
let consumerPolicy = ""
function sha256(bytes: Buffer | string) { return createHash("sha256").update(bytes).digest("hex") }
function extractPinnedUsr() {
  const dest = join(tmp, "usr")
  mkdirSync(dest, { recursive: true })
  const archiveResult = spawnSync("git", ["-C", usr, "archive", "49d88f9574901d3d454f415f491bbeac11da0539",
    "tools/subagent-bridge/src", "harnesses.json", "tools/sync/hosts.json", "dotfiles/base/.local/bin/agent-admit",
    "dotfiles/base/.pi/agent/extensions/shell-rule.js", "dotfiles/base/.pi/agent/extensions/git-execution-guard.js"], { maxBuffer: 16 * 1024 * 1024 })
  assert.equal(archiveResult.status, 0)
  const untar = spawnSync("tar", ["-xf", "-", "-C", dest], { input: archiveResult.stdout })
  assert.equal(untar.status, 0)
  return dest
}
type Consumer = {
  home: string, work: string, jobs: string, wrapper: string, adapter: FxAdapter,
  request(access?: "write" | "read-only", prompt?: string): Record<string, unknown>,
}
function consumer(name: string, port: number, options: { delegation?: { maxChildren: number, maxConcurrent: number }, selections?: Record<string, unknown>, wallMs?: number, maxSteps?: number, sandboxed?: boolean } = {}): Consumer {
  const home = join(tmp, "c-" + name)
  const work = join(home, "workspace")
  const jobs = join(home, "jobs")
  mkdirSync(work, { recursive: true })
  mkdirSync(jobs, { recursive: true })
  const wrapper = join(home, "fx-wrapper")
  const sandboxed = options.sandboxed !== false
  const wrapperText = sandboxed ? `#!/bin/sh
set -eu
export XSH_MODULE_PATH="$X3_MODULES"
export XSH_PREPARED_CACHE=off
if ! ( : > "$HOME/protected" ) 2>/dev/null; then
  exec "$X3_RUNTIME" "$X3_ENTRY" -- "$@"
fi
exec ${JSON.stringify(sandbox)} -D "runtime=$X3_RUNTIME" -D "node=$X3_NODE" -D "wrapper=$0" -D "home=$HOME" -D "state=\${FX_HOME:-$HOME/.fx}" -D "source=$X3_SOURCE" -D "project=$X3_PROJECT" -D "modules=$X3_MODULES" -D "endpoint=$X3_ENDPOINT" -D "extra=$X3_EXTRA" -D "note=$HOME/protected" -f "$X3_POLICY" "$X3_RUNTIME" "$X3_ENTRY" -- "$@"
` : `#!/bin/sh
set -eu
export XSH_MODULE_PATH="$X3_MODULES"
export XSH_PREPARED_CACHE=off
exec "$X3_RUNTIME" "$X3_ENTRY" -- "$@"
`
  writeFileSync(wrapper, wrapperText, { mode: 0o755 })
  const extraEnv: Record<string, string> = {
    USR_ADMISSION: "off", X3_RUNTIME: runtime, X3_ENTRY: entry, X3_SOURCE: join(tree, "src"),
    X3_PROJECT: join(tree, "xsht-config.ini"), X3_MODULES: modules, X3_ENDPOINT: "localhost:" + port,
    X3_POLICY: consumerPolicy, X3_NODE: process.execPath, X3_EXTRA: join(tmp, "usr"), X3_WRAPPER: wrapper,
  }
  const optionsInput: Record<string, unknown> = {
    transport: "acp", shell: "/bin/sh", binary: wrapper, binarySha256: sha256(readFileSync(wrapper)),
    home, provider: "fixture", connection: { protocol: "openai-chat-completions", base_url: "http://127.0.0.1:" + port + "/v1", auth: { type: "none" } },
    wallMs: options.wallMs ?? 15000, extraEnv,
  }
  if (options.delegation) optionsInput.delegation = options.delegation
  if (options.maxSteps !== undefined) optionsInput.maxSteps = options.maxSteps
  const adapter = fxAdapter(fxmod.makeFxAdapter(optionsInput))
  return {
    home, work, jobs, wrapper, adapter,
    request(access: "write" | "read-only" = "write", prompt = "fixture task") {
      return { directory: work, logDirectory: jobs, prompt, selection, access: { kind: access }, ...(options.selections ? { delegation: { selections: options.selections } } : {}) }
    },
  }
}
async function settled(adapter: FxAdapter, run: FxRun, expected: unknown = selection) {
  const end = Date.now() + 20000
  while (Date.now() < end) {
    const status = adapter.status(run, expected)
    if (status.state !== "running" && !(status.state === "unknown_or_interrupted" && !existsSync(run.output))) return status
    await sleep(25)
  }
  throw new Error("consumer run did not settle")
}
function receiptOf(run: FxRun): Json { return decode(readFileSync(run.output, "utf8")) }
function jobOf(run: FxRun): Json { return decode(readFileSync(run.output + ".job.json", "utf8")) }
function nativeOf(run: FxRun): Json { return decode(readFileSync(run.output + ".native.json", "utf8")) }
function toolCallsOf(receipt: unknown): Json[] { return rowsOf(field(receipt, "tool_calls")) }
function callResultOf(call: unknown): Json { return object(field(call, "result")) }
async function consumerCases() {
  consumerPolicy = realpathSync(join(import.meta.dirname, "..", "consumer.sb"))
  fxmod = fxModule(await import(pathToFileURL(join(extractPinnedUsr(), "tools/subagent-bridge/src/fx.ts")).href))
  const { fxRunGone } = fxmod
  {
    const server = await modelServer(({ body }, res) => finalReply(res, "PROOF fixture\nACCEPTANCE: met"))
    const c = consumer("worktree", server.port)
    const request = c.request()
    const run = c.adapter.start(request)
    const status = await settled(c.adapter, run)
    assert.equal(status.state, "succeeded", JSON.stringify(status))
    assert.equal(field(status.result ?? {}, "finalText"), "PROOF fixture\nACCEPTANCE: met")
    const native = nativeOf(run)
    const token = c.adapter.session(run, selection)
    const payload = decode(Buffer.from(token.split(":")[2], "base64url").toString("utf8"))
    const payloadSelection = object(field(payload, "selection"))
    const log = readFileSync(join(text(field(payload, "fxHome")), "sessions/v2", text(field(payload, "id")), "log.jsonl"), "utf8").trim().split("\n").map(line => decode(line))
    let wrongWorktree = false
    mkdirSync(join(c.home, "other"), { recursive: true })
    try { c.adapter.start({ ...request, directory: join(c.home, "other"), resume: token }) } catch (error) { wrongWorktree = String(error).includes("worktree/pin mismatch") }
    assert.equal(wrongWorktree, true)
    const resumed = c.adapter.start({ ...request, resume: token })
    const second = await settled(c.adapter, resumed)
    assert.equal(second.state, "succeeded", JSON.stringify(second))
    check("usr-acp:worktree", {
      first: status.state,
      nativeBound: field(native, "session_id") === field(payload, "id"),
      workspaceBound: field(log[0] ?? {}, "workspace") === realpathSync(c.work),
      tokenPrefix: token.split(":")[0] + ":" + token.split(":")[1],
      cached: field(payload, "cwd") === realpathSync(c.work) && field(payloadSelection, "model") === selection.model && field(payloadSelection, "effort") === selection.effort,
      wrongWorktree,
      resumed: second.state,
      resumedSession: c.adapter.session(resumed, selection) === token,
      nativeSame: field(nativeOf(resumed), "session_id") === field(native, "session_id"),
      requests: server.requests.length,
    }, {
      first: "succeeded", nativeBound: true, workspaceBound: true, tokenPrefix: "fx:0.0.21",
      cached: true, wrongWorktree: true, resumed: "succeeded", resumedSession: true, nativeSame: true, requests: 2,
    })
    server.close()
  }
  {
    const server = await modelServer(({ body }, res) => {
      const last = lastMessage(body)
      if (last.role !== "tool") return toolReply(res, [{ id: "call-1", name: "read_file", arguments: JSON.stringify({ path: "../outside" }) }])
      finalReply(res, "PROOF scope\nACCEPTANCE: met")
    })
    const c = consumer("scope", server.port)
    const run = c.adapter.start(c.request("read-only"))
    const status = await settled(c.adapter, run)
    assert.equal(status.state, "succeeded", JSON.stringify(status))
    const receipt = receiptOf(run)
    const job = jobOf(run)
    const settings = decode(readFileSync(join(text(field(job, "fxHome")), "settings.json"), "utf8"))
    const permission = object(field(settings, "permission"))
    const toolContent = text(lastMessage(server.requests[1]).content)
    const toolError = object(field(decode(toolContent), "error"))
    check("usr-acp:scope", {
      state: status.state,
      shell: [field(permission, "bash"), field(permission, "shell"), field(permission, "terminal")],
      edit: field(permission, "edit"),
      read: field(permission, "read"),
      error: field(toolError, "type"),
      denied: field(toolError, "denied"),
      termination: field(receipt, "termination"),
    }, {
      state: "succeeded", shell: ["deny", "deny", "deny"], edit: "deny", read: "allow",
      error: "tool_argument_error", denied: false, termination: "verified",
    })
    server.close()
  }
  {
    const server = await modelServer(({ body }, res) => finalReply(res, "PROOF identity\nACCEPTANCE: met"))
    const c = consumer("identity", server.port)
    const run = c.adapter.start(c.request())
    const status = await settled(c.adapter, run)
    assert.equal(status.state, "succeeded", JSON.stringify(status))
    const native = nativeOf(run)
    const token = c.adapter.session(run, selection)
    let pinThrows = false
    try { c.adapter.session(run, { ...selection, model: "foreign" }) } catch { pinThrows = true }
    const mismatch = c.adapter.status(run, { ...selection, model: "foreign" })
    let resumePin = false
    try { c.adapter.start({ ...c.request(), resume: token, selection: { ...selection, effort: "high" } }) } catch { resumePin = true }
    check("usr-acp:identity", {
      terminated: field(receiptOf(run), "termination"),
      supervisorBound: field(receiptOf(run), "supervisor_pid") === run.pid,
      configVersion: server.requests.length === 1,
      sessionBound: token.startsWith("fx:0.0.21:") && field(native, "session_id") === field(decode(Buffer.from(token.split(":")[2], "base64url").toString("utf8")), "id"),
      pinThrows,
      mismatch: mismatch.state,
      selectionPin: resumePin,
    }, {
      terminated: "verified", supervisorBound: true, configVersion: true, sessionBound: true,
      pinThrows: true, mismatch: "unknown_or_interrupted", selectionPin: true,
    })
    server.close()
  }
  {
    const server = await modelServer(({ body }, res) => finalReply(res, "PROOF usage\nACCEPTANCE: met", { input: 12, output: 3 }))
    const c = consumer("usage", server.port)
    const run = c.adapter.start(c.request())
    const status = await settled(c.adapter, run)
    assert.equal(status.state, "succeeded", JSON.stringify(status))
    const receipt = receiptOf(run)
    check("usr-acp:inclusive-usage", {
      receiptUsage: field(receipt, "usage"),
      usageSource: field(receipt, "usage_source"),
      inclusive: field(receipt, "inclusive_usage"),
      resultUsage: field(status.result ?? {}, "usage"),
    }, {
      receiptUsage: { totalTokens: 15, inputTokens: 12, outputTokens: 3 },
      usageSource: "receipt",
      inclusive: null,
      resultUsage: { totalTokens: 15, inputTokens: 12, outputTokens: 3, acp_usage: { totalTokens: 15, inputTokens: 12, outputTokens: 3 }, usage_source: "receipt" },
    })
    server.close()
  }
  {
    const server = await modelServer(({ body, index }, res) => {
      const last = lastMessage(body)
      if (last.role !== "tool") return toolReply(res, [{ id: "call-1", name: "mcp_children_status", arguments: JSON.stringify({ child_id: "missing" }) }])
      finalReply(res, "PROOF child\nACCEPTANCE: met")
    })
    const c = consumer("child-mcp", server.port, { delegation: { maxChildren: 3, maxConcurrent: 2 }, selections: { scout: selection, worker: selection } })
    const run = c.adapter.start(c.request())
    const status = await settled(c.adapter, run)
    assert.equal(status.state, "succeeded", JSON.stringify(status))
    const job = jobOf(run)
    const settings = decode(readFileSync(join(text(field(job, "fxHome")), "settings.json"), "utf8"))
    const toolText = text(lastMessage(server.requests[1]).content)
    const tools = toolNames(server.requests[0])
    check("usr-acp:child-mcp", {
      state: status.state,
      servers: rowsOf(field(job, "mcp_servers")).map(entry => field(entry, "name")),
      allowed: Object.keys(object(field(settings, "permission"))).filter(key => key.startsWith("mcp_children_")).sort(),
      tools,
      childError: toolText.includes("unknown child_id"),
      termination: field(receiptOf(run), "termination"),
    }, {
      state: "succeeded", servers: ["children"],
      allowed: ["mcp_children_cancel", "mcp_children_resume", "mcp_children_spawn", "mcp_children_status", "mcp_children_steer", "mcp_children_wait"],
      tools: ["read_file", "mcp_children_spawn", "mcp_children_status", "mcp_children_wait", "mcp_children_cancel", "mcp_children_steer", "mcp_children_resume"],
      childError: true, termination: "verified",
    })
    server.close()
  }
  {
    const server = await modelServer(({ body }, res) => {
      if (lastMessage(body).role !== "tool") return finalReply(res, "first")
      finalReply(res, "second")
    })
    const c = consumer("termination", server.port)
    const run = c.adapter.start(c.request())
    const status = await settled(c.adapter, run)
    assert.equal(status.state, "succeeded")
    const receipt = receiptOf(run)
    const hold = await modelServer(({ body }, res) => { res.writeHead(200, { "content-type": "text/event-stream" }); res.flushHeaders() })
    const c2 = consumer("cancel", hold.port)
    const running = c2.adapter.start(c2.request())
    await waitFor(() => existsSync(running.output + ".native.json") && hold.requests.length === 1, 10000)
    const signaled = c2.adapter.cancel(running)
    const cancelled = await settled(c2.adapter, running)
    await waitFor(() => !running.pid || (() => { try { process.kill(running.pid, 0); return false } catch { return true } })(), 5000)
    const cancelReceipt = receiptOf(running)
    check("usr-acp:termination", {
      finished: status.state,
      receipt: [field(receipt, "schema"), field(receipt, "transport"), field(receipt, "reason"), field(receipt, "termination"), field(receipt, "supervisor_pid") === run.pid],
      signaled,
      cancelled: cancelled.state,
      cancelReason: [field(cancelReceipt, "reason"), field(cancelReceipt, "termination")],
    }, {
      finished: "succeeded",
      receipt: [2, "acp", "end_turn", "verified", true],
      signaled: true, cancelled: "cancelled", cancelReason: ["cancelled", "verified"],
    })
    hold.close()
    server.close()
  }
  {
    const server = await modelServer(({ body }, res) => finalReply(res, "PROOF tamper\nACCEPTANCE: met"))
    const c = consumer("tamper", server.port)
    const run = c.adapter.start(c.request())
    const status = await settled(c.adapter, run)
    assert.equal(status.state, "succeeded")
    const receipt = receiptOf(run)
    writeFileSync(run.output, JSON.stringify({ ...receipt, supervisor_pid: run.pid + 1 }))
    const tamperedReceipt = c.adapter.status(run, selection)
    writeFileSync(run.output, JSON.stringify(receipt))
    const native = nativeOf(run)
    const nativePath = run.output + ".native.json"
    writeFileSync(nativePath, JSON.stringify({ ...native, session_id: "foreign" }))
    const tamperedNative = c.adapter.status(run, selection)
    writeFileSync(nativePath, JSON.stringify(native))
    const logPath = join(text(field(jobOf(run), "fxHome")), "sessions/v2", text(field(native, "session_id")), "log.jsonl")
    const originalLog = readFileSync(logPath, "utf8")
    writeFileSync(logPath, originalLog.replace(realpathSync(c.work), "/elsewhere"))
    const tamperedLog = c.adapter.status(run, selection)
    writeFileSync(logPath, originalLog)
    const restored = c.adapter.status(run, selection)
    check("usr-acp:reject-tamper", {
      tamperedReceipt: tamperedReceipt.state,
      tamperedNative: tamperedNative.state,
      tamperedLog: tamperedLog.state,
      restored: restored.state,
    }, {
      tamperedReceipt: "unknown_or_interrupted",
      tamperedNative: "unknown_or_interrupted",
      tamperedLog: "unknown_or_interrupted",
      restored: "succeeded",
    })
    server.close()
  }
  {
    const server = await modelServer(({ body }, res) => finalReply(res, "PROOF pin\nACCEPTANCE: met"))
    const c = consumer("pin", server.port)
    const run = c.adapter.start(c.request())
    const status = await settled(c.adapter, run)
    assert.equal(status.state, "succeeded")
    const job = jobOf(run)
    const receipt = receiptOf(run)
    const jobPath = run.output + ".job.json"
    const tampered = { ...job, selection: { ...selection, model: "admitted-other" } }
    writeFileSync(jobPath, JSON.stringify(tampered))
    rmSync(run.output)
    rmSync(text(field(job, "errors")), { force: true })
    const before = server.requests.length
    const node = process.execPath
    const supervisor = join(tmp, "usr", "tools/subagent-bridge/src/fx-acp-supervisor.ts")
    const child = spawn(node, [supervisor, jobPath], { env: { ...process.env, ...stringMap(field(job, "env")) }, stdio: "ignore" })
    await new Promise<void>(resolve => child.once("close", () => resolve()))
    const mismatchReceipt = decode(readFileSync(run.output, "utf8"))
    const viewed = { ...run, pid: child.pid ?? 0, proc_start: null }
    const mismatch = c.adapter.status(viewed, tampered.selection)
    check("usr-acp:pin-mismatch", {
      reason: field(mismatchReceipt, "reason"),
      stopReason: field(mismatchReceipt, "stop_reason") ?? null,
      state: mismatch.state,
      errorHasAdmitted: String(mismatch.result === null ? "" : field(mismatch.result, "error") ?? "").includes("differed from the admitted pins"),
      prompted: server.requests.length - before,
      exit: child.exitCode,
    }, {
      reason: "pin_mismatch", stopReason: null,
      state: "failed", errorHasAdmitted: true, prompted: 0, exit: 0,
    })
    server.close()
  }
  {
    const server = await modelServer(({ body }, res) => {
      const last = lastMessage(body)
      if (last.role !== "tool") return toolReply(res, [{ id: "call-1", name: "mcp_children_spawn", arguments: JSON.stringify({ tier: "worker", task: "x", intent_id: "i1" }) }])
      finalReply(res, "PROOF denied\nACCEPTANCE: met")
    })
    const c = consumer("denied-child", server.port, { delegation: { maxChildren: 3, maxConcurrent: 2 }, selections: { scout: selection } })
    const run = c.adapter.start(c.request())
    const status = await settled(c.adapter, run)
    assert.equal(status.state, "succeeded", JSON.stringify(status))
    const toolText = text(lastMessage(server.requests[1]).content)
    const ledgerPath = join(text(field(jobOf(run), "fxHome")), "children-ledger.json")
    const ledger = existsSync(ledgerPath) ? rowsOf(field(decode(readFileSync(ledgerPath, "utf8")), "children")).length : 0
    check("usr-acp:denied-child", {
      state: status.state,
      denied: toolText.includes("cannot delegate to worker"),
      ledger,
      reason: field(receiptOf(run), "reason"),
    }, {
      state: "succeeded", denied: true, ledger: 0, reason: "end_turn",
    })
    server.close()
  }
  {
    const server = await modelServer(({ body }, res) => {
      const first = JSON.stringify(body.messages[0].content)
      if (first.includes("child of a bridge-managed worker")) { res.writeHead(200, { "content-type": "text/event-stream" }); res.flushHeaders(); return }
      const last = lastMessage(body)
      if (last.role !== "tool") return toolReply(res, [{ id: "call-1", name: "mcp_children_spawn", arguments: JSON.stringify({ tier: "scout", task: "inspect", intent_id: "c1" }) }])
      res.writeHead(200, { "content-type": "text/event-stream" }); res.flushHeaders()
    })
    const c = consumer("cancelled-child", server.port, { delegation: { maxChildren: 2, maxConcurrent: 1 }, selections: { scout: selection }, sandboxed: false })
    const run = c.adapter.start(c.request())
    await waitFor(() => {
      if (!existsSync(run.output + ".native.json")) return false
      const ledgerPath = join(text(field(jobOf(run), "fxHome")), "children-ledger.json")
      if (!existsSync(ledgerPath)) return false
      const children = rowsOf(field(decode(readFileSync(ledgerPath, "utf8")), "children"))
      return children.length === 1 && field(children[0], "run") !== undefined
    }, 15000)
    const ledger = decode(readFileSync(join(text(field(jobOf(run), "fxHome")), "children-ledger.json"), "utf8"))
    const childEntry = rowsOf(field(ledger, "children"))[0]
    const childRun = fxRun(field(childEntry, "run"))
    await waitFor(() => server.requests.some(body => JSON.stringify(body.messages[0].content).includes("child of a bridge-managed worker")), 15000)
    const signaled = c.adapter.cancel(run)
    const cancelledChildren = fxmod.cancelFxChildren(run)
    const status = await settled(c.adapter, run)
    const childSelection = field(childEntry, "selection")
    await waitFor(() => c.adapter.status(childRun, childSelection).state !== "running", 15000)
    const childStatus = c.adapter.status(childRun, childSelection)
    check("usr-acp:cancelled-child", {
      signaled,
      cancelledChildren,
      state: status.state,
      rootTermination: field(receiptOf(run), "termination"),
      child: childStatus.state,
      childTermination: field(receiptOf(childRun), "termination"),
    }, {
      signaled: true, cancelledChildren: 1, state: "cancelled", rootTermination: "verified",
      child: "cancelled", childTermination: "verified",
    })
    server.close()
  }
  {
    const server = await modelServer(({ body }, res) => finalReply(res, "PROOF orphan\nACCEPTANCE: met"))
    const c = consumer("orphan", server.port)
    const run = c.adapter.start(c.request())
    const status = await settled(c.adapter, run)
    assert.equal(status.state, "succeeded")
    const normalGone = fxRunGone(run)
    const receipt = receiptOf(run)
    writeFileSync(run.output, JSON.stringify({ ...receipt, termination: "unverified" }))
    const unverified = c.adapter.status(run, selection)
    const unverifiedGone = fxRunGone(run)
    rmSync(run.output)
    const nativePath = run.output + ".native.json"
    const native = nativeOf(run)
    const orphan = spawn("/bin/sleep", ["60"], { detached: true, stdio: "ignore" })
    try {
      writeFileSync(nativePath, JSON.stringify({ ...native, child_pid: orphan.pid }))
      const orphanGone = fxRunGone(run)
      const missing = c.adapter.status(run, selection)
      orphan.kill("SIGKILL")
      await new Promise<void>(resolve => orphan.once("exit", () => resolve()))
      check("usr-acp:orphan-check", {
        normalGone,
        unverified: unverified.state,
        unverifiedGone,
        orphanGone,
        missing: missing.state,
        settledGone: fxRunGone(run),
      }, {
        normalGone: true, unverified: "unknown_or_interrupted", unverifiedGone: false,
        orphanGone: false, missing: "unknown_or_interrupted", settledGone: true,
      })
    } finally {
      try { orphan.kill("SIGKILL") } catch {}
    }
    server.close()
  }
}
function cleanup() {
  if (process.env.X3_KEEP) { console.error("kept", tmp); return }
  try { rmSync(tmp, { recursive: true, force: true }) } catch {}
}

main().then(() => { cleanup() }).catch(error => { cleanup(); console.error(error); process.exit(1) })
