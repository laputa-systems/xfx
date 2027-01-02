// A loopback AI Gateway fake for the FX reference capture: it serves the
// model catalog and one scripted SSE reply per request, in the wire protocol
// FX's gateway client reads (the same shapes as FX's
// tests/e2e/real-path-corpus/lib/gateway.ts and tests/e2e/tmux-helpers.ts).
// The same scripted replies are also encoded as OpenAI chat-completions SSE
// for the XFX differential driver (`startChatGateway`), so one case script
// feeds both programs the same model streams.
export const FAKE_MODEL = "openai/gpt-5";
export const XFX_MODEL = "openai/gpt-5";
const TITLE_GENERATION_MARKER = "Generate a short title";

/// One model the fake provider's catalog lists. FX reads it from the AI Gateway
/// catalog (`/coding-agent/v1/models`): `reasoning` becomes `reasoning_options` values,
/// `fast` a `fast_options` toggle, and `ultrafast` the OpenAI `pricing.service_tiers.ultrafast`
/// prices FX's Ultrafast rule requires. XFX reads the same catalog on its gateway route
/// (`vercel-ai-gateway`), and its `/v1/models` id list on a configured provider.
export type CatalogModel = {
  id: string;
  /// Reasoning effort levels in catalog order (FX `reasoning_options[].values`).
  reasoning?: string[];
  /// FX `supports_fast_mode`: a `fast_options` toggle.
  fast?: boolean;
  /// FX `supports_ultrafast_mode`: owned by openai and priced `service_tiers.ultrafast`.
  ultrafast?: boolean;
  context_window?: number;
  max_tokens?: number;
  tags?: string[];
  owned_by?: string;
  type?: string;
};

/// The AI Gateway catalog entry JSON for one model: the fields FX's
/// `parseModelCatalogEntry` reads for reasoning levels, Fast mode, Ultrafast mode and
/// context window.
export function gatewayCatalogEntry(model: CatalogModel): object {
  const owned_by = model.owned_by ?? model.id.split("/")[0] ?? "";
  const entry: Record<string, unknown> = {
    id: model.id,
    type: model.type ?? "language",
    owned_by,
    tags: model.tags ?? ["tool-use"],
  };
  if (model.reasoning !== undefined && model.reasoning.length > 0) {
    entry.reasoning_options = [{ type: "effort", values: model.reasoning }];
  }
  if (model.fast === true) entry.fast_options = [{ type: "toggle" }];
  if (model.ultrafast === true) {
    entry.pricing = { service_tiers: { ultrafast: { input: "0.00006", output: "0.0003" } } };
  }
  if (model.context_window !== undefined) entry.context_window = model.context_window;
  if (model.max_tokens !== undefined) entry.max_tokens = model.max_tokens;
  return entry;
}

function catalogOf(models: readonly string[], catalog?: readonly CatalogModel[]): CatalogModel[] {
  if (catalog !== undefined && catalog.length > 0) return [...catalog];
  return models.map((id) => ({ id }));
}

function catalogIds(models: readonly string[], catalog?: readonly CatalogModel[]): string[] {
  return catalogOf(models, catalog).map((entry) => entry.id);
}

/// The Gateway service tier a request asked for, as the fake gateway confirms it in the
/// finish event: `ultrafast` for an Ultrafast request (`providerOptions.openai.serviceTier`),
/// `priority` for Fast mode (`providerOptions.gateway.speed`), neither otherwise.
export function requestedTier(body: string): string | undefined {
  try {
    const parsed = JSON.parse(body) as { providerOptions?: { openai?: { serviceTier?: unknown }; gateway?: { speed?: unknown } } };
    if (parsed.providerOptions?.openai?.serviceTier === "ultrafast") return "ultrafast";
    if (parsed.providerOptions?.gateway?.speed === "fast") return "priority";
  } catch {
    // a non-JSON request asked for no tier
  }
  return undefined;
}

export type Part =
  | { text: string }
  | { tool: { id: string; name: string; input: object } }
  | { hold: Promise<void> };

const encoder = new TextEncoder();

function event(value: object): Uint8Array {
  return encoder.encode(`data: ${JSON.stringify(value)}\n\n`);
}

/// The tool input XFX's tool schemas accept, translated from the FX gateway
/// tool call shape: FX wraps shell arguments in `request` and includes
/// `yield_time_ms`; XFX's `shell` schema takes only `action` and `command`
/// (plus `timeout_ms`) with no extra properties. Every other tool name has the
/// same input fields in both programs; ask_user_question has no XFX tool and
/// passes through so XFX records its rejection.
export function xfxToolInput(name: string, input: object): object {
  if (name !== "shell") return input;
  const fields = input as Record<string, unknown>;
  const request = fields.request;
  if (request === undefined || request === null || typeof request !== "object") return input;
  const inner = request as Record<string, unknown>;
  const out: Record<string, unknown> = { action: inner.action ?? "run", command: inner.command ?? "" };
  if (typeof inner.timeout_ms === "number") out.timeout_ms = inner.timeout_ms;
  return out;
}

/// One streamed completion reply. Text parts and tool calls go out at once
/// unless a hold separates them; a hold keeps the stream open (with comment
/// keepalives) until its promise settles, so a case can take a checkpoint
/// mid-reply.
export class Reply {
  cancelled = false;
  finished = false;
  constructor(private readonly parts: Part[], private readonly keepaliveMs = 50) {}

  /// The same scripted parts as an OpenAI chat-completions SSE stream:
  /// content deltas, tool_calls deltas, a finish chunk, a usage chunk and
  /// `[DONE]`. A hold keeps the stream open with comment keepalives.
  chatResponse(model = XFX_MODEL): Response {
    const parts = this.parts;
    const keepaliveMs = this.keepaliveMs;
    const reply = this;
    const hasTool = parts.some((part) => "tool" in part);
    // Every chunk of one response must carry the same id: XFX treats a
    // differing id as a conflicting response id and rejects the stream.
    const responseId = hasTool ? "chat-tool" : "chat-local";
    const send = (controller: ReadableStreamDefaultController<Uint8Array>, value: object) => {
      controller.enqueue(event(value));
    };
    return new Response(
      new ReadableStream<Uint8Array>({
        async start(controller) {
          let timer: ReturnType<typeof setInterval> | undefined;
          const stopTimer = () => {
            if (timer !== undefined) clearInterval(timer);
            timer = undefined;
          };
          let toolIndex = 0;
          let first = true;
          try {
            for (const part of parts) {
              if (reply.cancelled) return;
              if ("hold" in part) {
                controller.enqueue(encoder.encode(": held\n\n"));
                timer = setInterval(() => {
                  try {
                    controller.enqueue(encoder.encode(": held\n\n"));
                  } catch {
                    stopTimer();
                  }
                }, keepaliveMs);
                await part.hold;
                stopTimer();
              } else if ("text" in part) {
                const delta: Record<string, unknown> = { content: part.text };
                if (first) {
                  delta.role = "assistant";
                  first = false;
                }
                send(controller, { id: responseId, model, choices: [{ index: 0, delta, finish_reason: null }] });
              } else {
                const call = part.tool;
                send(controller, {
                  id: responseId,
                  model,
                  choices: [
                    {
                      index: 0,
                      delta: {
                        tool_calls: [
                          {
                            index: toolIndex,
                            id: call.id,
                            type: "function",
                            function: { name: call.name, arguments: JSON.stringify(xfxToolInput(call.name, call.input)) },
                          },
                        ],
                      },
                      finish_reason: null,
                    },
                  ],
                });
                toolIndex += 1;
              }
            }
            if (reply.cancelled) return;
            send(controller, { id: responseId, model, choices: [{ index: 0, delta: {}, finish_reason: hasTool ? "tool_calls" : "stop" }] });
            send(controller, { id: responseId, model, choices: [], usage: { prompt_tokens: 3, completion_tokens: 5, total_tokens: 8 } });
            controller.enqueue(encoder.encode("data: [DONE]\n\n"));
            reply.finished = true;
            controller.close();
          } catch {
            reply.cancelled = true;
          } finally {
            stopTimer();
          }
        },
        cancel() {
          reply.cancelled = true;
        },
      }),
      { headers: { "content-type": "text/event-stream" } },
    );
  }

  /// The gateway route's event stream. `serviceTier` is the tier the gateway confirms in
  /// the finish event's `providerMetadata.gateway.serviceTier` (FX's `parseSseServiceTier`):
  /// the tier the request asked for, so a request that asked for Ultrafast is confirmed
  /// as served and FX does not warn that it went unconfirmed.
  response(serviceTier?: string): Response {
    const parts = this.parts;
    const keepaliveMs = this.keepaliveMs;
    const reply = this;
    const toolCalls = parts.some((part) => "tool" in part);
    return new Response(
      new ReadableStream<Uint8Array>({
        async start(controller) {
          let timer: ReturnType<typeof setInterval> | undefined;
          const stopTimer = () => {
            if (timer !== undefined) clearInterval(timer);
            timer = undefined;
          };
          try {
            for (const part of parts) {
              if (reply.cancelled) return;
              if ("hold" in part) {
                controller.enqueue(encoder.encode(": held\n\n"));
                timer = setInterval(() => {
                  try {
                    controller.enqueue(encoder.encode(": held\n\n"));
                  } catch {
                    stopTimer();
                  }
                }, keepaliveMs);
                await part.hold;
                stopTimer();
              } else if ("text" in part) {
                controller.enqueue(event({ type: "text-delta", id: "answer_1", delta: part.text }));
              } else {
                controller.enqueue(
                  event({
                    type: "tool-call",
                    toolCallId: part.tool.id,
                    toolName: part.tool.name,
                    input: part.tool.input,
                  }),
                );
              }
            }
            if (reply.cancelled) return;
            controller.enqueue(
              event({
                type: "finish",
                finishReason: toolCalls
                  ? { unified: "tool-calls", raw: "tool-calls" }
                  : { unified: "stop", raw: "stop" },
                usage: { inputTokens: { total: 3 }, outputTokens: { total: 5 } },
                ...(serviceTier !== undefined ? { providerMetadata: { gateway: { serviceTier } } } : {}),
              }),
            );
            controller.enqueue(encoder.encode("data: [DONE]\n\n"));
            reply.finished = true;
            controller.close();
          } catch {
            reply.cancelled = true;
          } finally {
            stopTimer();
          }
        },
        cancel() {
          reply.cancelled = true;
        },
      }),
      { headers: { "content-type": "text/event-stream" } },
    );
  }
}

/// A gate a case opens to release a held reply.
export function gate(): { promise: Promise<void>; open: () => void } {
  let open!: () => void;
  const promise = new Promise<void>((resolve) => (open = resolve));
  return { promise, open };
}

export function shellCall(id: string, command: string, options: Record<string, unknown> = {}): Part {
  return {
    tool: {
      id,
      name: "shell",
      input: { request: { yield_time_ms: 30_000, ...options, action: "run", command } },
    },
  };
}

export function writeFileCall(id: string, path: string, content: string): Part {
  return { tool: { id, name: "write_file", input: { path, content } } };
}

export function readFileCall(id: string, path: string): Part {
  return { tool: { id, name: "read_file", input: { path } } };
}

export function editFileCall(id: string, path: string, oldString: string, newString: string): Part {
  return { tool: { id, name: "edit_file", input: { path, old_string: oldString, new_string: newString } } };
}

/// An OpenAI chat-completions stream that finishes without content, carrying
/// the title request's usage (the same 2 input tokens the FX gateway reports).
function chatFinishOnly(model: string, inputTokens = 2, outputTokens = 0): Response {
  const finish = { id: "chat-title", model, choices: [{ index: 0, delta: {}, finish_reason: "stop" }] };
  const usage = { id: "chat-title", model, choices: [], usage: { prompt_tokens: inputTokens, completion_tokens: outputTokens, total_tokens: inputTokens + outputTokens } };
  return new Response(`data: ${JSON.stringify(finish)}\n\ndata: ${JSON.stringify(usage)}\n\ndata: [DONE]\n\n`, {
    headers: { "content-type": "text/event-stream" },
  });
}

function finishOnly(inputTokens = 2, outputTokens = 0): Response {
  return new Response(
    `${[
      {
        type: "finish",
        finishReason: { unified: "stop", raw: "stop" },
        usage: { inputTokens: { total: inputTokens }, outputTokens: { total: outputTokens } },
      },
    ]
      .map((item) => `data: ${JSON.stringify(item)}\n\n`)
      .join("")}data: [DONE]\n\n`,
    { headers: { "content-type": "text/event-stream" } },
  );
}

function permissionDecision(): Response {
  return new Response(
    `${[
      {
        type: "tool-call",
        toolCallId: "permission_decision_1",
        toolName: "permission_decision",
        input: { risk: "low", decision: "clear", rationale: "test fixture" },
      },
      {
        type: "finish",
        finishReason: { unified: "tool-calls", raw: "tool-calls" },
      },
    ]
      .map((item) => `data: ${JSON.stringify(item)}\n\n`)
      .join("")}data: [DONE]\n\n`,
    { headers: { "content-type": "text/event-stream" } },
  );
}

export type Gateway = {
  baseUrl: string;
  chatUrl: string;
  queue(reply: Reply): void;
  queueResponse(response: () => Response): void;
  requestCount(): number;
  classifierCount(): number;
  bodies: string[];
  stop(): void;
};

/// The scripted safety-review reply FX's capture gateway serves
/// (`permissionDecision`), encoded as an OpenAI chat-completions stream: one
/// `permission_decision` tool call decided `clear`, a `tool_calls` finish and
/// `[DONE]`, with no usage chunk, exactly like FX's reply.
function chatPermissionDecision(model: string): Response {
  const id = "chat-classifier";
  const events = [
    {
      id,
      model,
      choices: [
        {
          index: 0,
          delta: {
            role: "assistant",
            tool_calls: [
              {
                index: 0,
                id: "permission_decision_1",
                type: "function",
                function: {
                  name: "permission_decision",
                  arguments: JSON.stringify({ risk: "low", decision: "clear", rationale: "test fixture" }),
                },
              },
            ],
          },
          finish_reason: null,
        },
      ],
    },
    { id, model, choices: [{ index: 0, delta: {}, finish_reason: "tool_calls" }] },
  ];
  return new Response(`${events.map((value) => `data: ${JSON.stringify(value)}\n\n`).join("")}data: [DONE]\n\n`, {
    headers: { "content-type": "text/event-stream" },
  });
}

/// A loopback openai-chat-completions fake for the XFX driver: the same
/// scripted replies served at `/v1/chat/completions`. A request whose body
/// carries the `permission_decision` safety-review tool is answered with the
/// same `clear` classifier reply FX's capture gateway serves and counted as a
/// classifier request.
/// `models` is the catalog the fake serves at `/models`; the chat replies use `model`.
export function startChatGateway(model = XFX_MODEL, models: string[] = [model], catalog?: CatalogModel[]): Gateway {
  // Each streamed reply echoes the model the request named, as a real provider does:
  // XFX refuses a chunk whose model differs from the requested one.
  // A reply served on the gateway route's `/v4/ai/language-model` uses FX's gateway
  // event stream (`Reply.response`), the chat route's `/v1/chat/completions` the
  // OpenAI chat-completions stream (`Reply.chatResponse`).
  const replies: Array<(requested: string, gateway: boolean, body: string) => Response> = [];
  const bodies: string[] = [];
  let classifiers = 0;
  const entries = catalogOf(models, catalog);
  const ids = entries.map((entry) => entry.id);
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    idleTimeout: 0,
    fetch(req) {
      const url = new URL(req.url);
      // The AI Gateway model catalog FX and XFX's gateway route read.
      if (url.pathname === "/coding-agent/v1/models") {
        return Response.json({ object: "list", data: entries.map(gatewayCatalogEntry) });
      }
      // The configured provider's OpenAI-style model list (`fetch_models`).
      if (url.pathname.endsWith("/models")) {
        return Response.json({ data: ids.map((id) => ({ id, type: "language", tags: ["tool-use"] })) });
      }
      if (req.method !== "POST") return new Response("not found", { status: 404 });
      const gatewayRoute = url.pathname === "/v4/ai/language-model";
      if (!gatewayRoute && url.pathname !== "/v1/chat/completions") return new Response("not found", { status: 404 });
      return (async () => {
        const body = await req.text();
        bodies.push(body);
        let requested = model;
        if (gatewayRoute) {
          const header = req.headers.get("ai-language-model-id");
          if (header !== null && header.length > 0) requested = header;
        } else {
          try {
            const named = (JSON.parse(body) as { model?: unknown }).model;
            if (typeof named === "string" && named.length > 0) requested = named;
          } catch {
            // a non-JSON request keeps the configured model
          }
        }
        if (body.includes('"permission_decision"')) {
          classifiers += 1;
          return chatPermissionDecision(requested);
        }
        if (body.includes(TITLE_GENERATION_MARKER)) return gatewayRoute ? finishOnly() : chatFinishOnly(requested);
        const next = replies.shift();
        if (!next) {
          return new Response(JSON.stringify({ error: { message: "unexpected request" } }), {
            status: 500,
            headers: { "content-type": "application/json" },
          });
        }
        return next(requested, gatewayRoute, body);
      })();
    },
  });
  const baseUrl = `http://127.0.0.1:${server.port}`;
  return {
    baseUrl,
    chatUrl: `${baseUrl}/v1/chat/completions`,
    queue(reply) {
      replies.push((requested, gatewayRoute, body) => (gatewayRoute ? reply.response(requestedTier(body)) : reply.chatResponse(requested)));
    },
    queueResponse(response) {
      replies.push(() => response());
    },
    requestCount() {
      return bodies.length - classifiers;
    },
    classifierCount() {
      return classifiers;
    },
    bodies,
    stop() {
      server.stop(true);
    },
  };
}

/// `models` is the provider catalog FX fetches at `/coding-agent/v1/models`; the streamed
/// replies use the first of them. `catalog` names each model's capabilities (reasoning
/// levels, Fast and Ultrafast mode) the catalog entry carries; without it every model is
/// listed with `tool-use` alone.
export function startGateway(models: string[] = [FAKE_MODEL], catalog?: CatalogModel[]): Gateway {
  const replies: Array<(body: string) => Response> = [];
  const bodies: string[] = [];
  let classifiers = 0;
  const entries = catalogOf(models, catalog);
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    idleTimeout: 0,
    fetch(req) {
      const url = new URL(req.url);
      if (url.pathname === "/coding-agent/v1/models") {
        return Response.json({ object: "list", data: entries.map(gatewayCatalogEntry) });
      }
      if (url.pathname.endsWith("/models")) {
        return Response.json({ data: entries.map((entry) => ({ id: entry.id, type: "language", tags: ["tool-use"] })) });
      }
      if (req.method !== "POST") return new Response("not found", { status: 404 });
      return (async () => {
        const body = await req.text();
        bodies.push(body);
        if (body.includes('"permission_decision"')) {
          classifiers += 1;
          return permissionDecision();
        }
        if (body.includes(TITLE_GENERATION_MARKER)) return finishOnly();
        const next = replies.shift();
        if (!next) return new Response("unexpected request", { status: 500 });
        return next(body);
      })();
    },
  });
  const baseUrl = `http://127.0.0.1:${server.port}`;
  return {
    baseUrl,
    chatUrl: `${baseUrl}/v4/ai/language-model`,
    queue(reply) {
      replies.push((body) => reply.response(requestedTier(body)));
    },
    queueResponse(response) {
      replies.push(response);
    },
    requestCount() {
      return bodies.length - classifiers;
    },
    classifierCount() {
      return classifiers;
    },
    bodies,
    stop() {
      server.stop(true);
    },
  };
}
