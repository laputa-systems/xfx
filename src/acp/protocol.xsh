##! JSON-RPC 2.0 frames over ACP stdio.

use bytes
use json
use unix

## Write one JSON-RPC object as a newline-terminated frame on stdout.
export proc send(message: Map[Any]) -> Result[Unit, Error] {
  unix.write_all_fd(1, bytes.from_text(json.encode(message)? + "\n"))
}

## Answer one request with a result value.
export proc send_result(id: Any, result: Any) -> Result[Unit, Error] {
  let message: Map[Any] = {jsonrpc: "2.0", id: id, result: result}
  send(message)
}

## Answer one request with a JSON-RPC error object.
export proc send_error(id: Any, code: Int, text: Str) -> Result[Unit, Error] {
  let message: Map[Any] = {jsonrpc: "2.0", id: id, error: {code: code, message: text}}
  send(message)
}

## Send one JSON-RPC notification.
export proc notify(method: Str, params: Any) -> Result[Unit, Error] {
  let message: Map[Any] = {jsonrpc: "2.0", method: method, params: params}
  send(message)
}
