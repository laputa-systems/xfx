import assert from "node:assert/strict"
import { createServer, type IncomingMessage, type ServerResponse } from "node:http"

export function text(value: unknown): string {
  assert(typeof value === "string")
  return value
}

export function object(value: unknown): Record<string, unknown> {
  assert(value && typeof value === "object" && !Array.isArray(value))
  return Object.fromEntries(Object.entries(value))
}

export function decode(raw: string) {
  const parsed: unknown = JSON.parse(raw)
  return object(parsed)
}

export function rows(value: unknown) {
  assert(Array.isArray(value))
  return value.map(object)
}

export function fixture(handle: (request: IncomingMessage, response: ServerResponse) => Promise<void>) {
  return createServer((request, response) => {
    handle(request, response).catch(error => {
      response.destroy()
      console.error(error)
      process.exitCode = 1
    })
  })
}
