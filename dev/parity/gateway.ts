// A loopback AI Gateway fake for the FX reference capture: it serves the
// model catalog and one scripted SSE reply per request, in the wire protocol
// FX's gateway client reads (the same shapes as FX's
// tests/e2e/real-path-corpus/lib/gateway.ts and tests/e2e/tmux-helpers.ts).
export const FAKE_MODEL = "openai/gpt-5";
const TITLE_GENERATION_MARKER = "Generate a short title";

export type Part =
  | { text: string }
  | { tool: { id: string; name: string; input: object } }
  | { hold: Promise<void> };

const encoder = new TextEncoder();

function event(value: object): Uint8Array {
  return encoder.encode(`data: ${JSON.stringify(value)}\n\n`);
}

/// One streamed completion reply. Text parts and tool calls go out at once
/// unless a hold separates them; a hold keeps the stream open (with comment
/// keepalives) until its promise settles, so a case can take a checkpoint
/// mid-reply.
export class Reply {
  cancelled = false;
  finished = false;
  constructor(private readonly parts: Part[], private readonly keepaliveMs = 50) {}

  response(): Response {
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

export function startGateway(): Gateway {
  const replies: Array<() => Response> = [];
  const bodies: string[] = [];
  let classifiers = 0;
  const server = Bun.serve({
    hostname: "127.0.0.1",
    port: 0,
    idleTimeout: 0,
    fetch(req) {
      const url = new URL(req.url);
      if (url.pathname === "/coding-agent/v1/models") {
        return Response.json({ data: [{ id: FAKE_MODEL, type: "language", tags: ["tool-use"] }] });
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
        return next();
      })();
    },
  });
  const baseUrl = `http://127.0.0.1:${server.port}`;
  return {
    baseUrl,
    chatUrl: `${baseUrl}/v4/ai/language-model`,
    queue(reply) {
      replies.push(() => reply.response());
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
