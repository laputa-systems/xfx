##! Tool-scope environment hygiene: worker secrets stay out of child processes.

use bytes

const SECRET_ENV = ["XFX_BROKER_KEY"]

## Every environment entry except the trusted-side broker key and other worker secrets.
export proc scrubbed_env() -> Result[Map[Bytes], Error] {
  let entries = env.entries()?
  var kept: Map[Bytes] = {}
  for entry in entries {
    let name_text = entry.name.utf8() ?? ""
    continue if name_text.is_empty()
    continue when name_text in SECRET_ENV
    kept[name_text] = entry.value
  }
  Ok(kept)
}

## Wraps a child command so it starts without the broker key when the key is present.
export proc wrapped_command(words: List[Str]) -> List[Str] {
  if let Ok(value) = e"XFX_BROKER_KEY" {
    return ["/usr/bin/env", "-u", "XFX_BROKER_KEY", @words] when !value.is_empty()
  }
  words
}
