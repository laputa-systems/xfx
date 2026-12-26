# Dedicated credential files for the gateway and OpenRouter routes

XFX keeps provider credentials out of worker configuration. Two routes may take a **dedicated credential file** on the trusted side instead of a loopback proxy:

| Route (`provider`) | Protocol | Pinned endpoint | Header sent |
| --- | --- | --- | --- |
| `gateway` | `vercel-ai-gateway` | `https://ai-gateway.vercel.sh/v1` | `Authorization: Bearer <key>` (request path `/v4/ai/language-model`) |
| `openrouter` | `openai-chat-completions` | `https://openrouter.ai/api/v1` | `Authorization: Bearer <key>` (request path `/v1/chat/completions`) |

## Settings

```json
{
  "provider": "gateway",
  "providers": {
    "gateway": {
      "protocol": "vercel-ai-gateway",
      "base_url": "https://ai-gateway.vercel.sh/v1",
      "auth": {"type": "file", "path": "/abs/path/token-pass.key"}
    }
  },
  "models": {"gateway": "deepseek/deepseek-v4.1-flash-1214"}
}
```

- The endpoint must be the pinned origin above, or a loopback `http://127.0.0.1:<port>/v1` proxy (fixtures). Any other host, protocol or route with `auth.type: "file"` is refused at admission with `loopback proxy required`.
- `gateway` must be selected explicitly with `--provider gateway` (or `FX_PROVIDER`), as before.
- `openrouter` admits only the pinned model `deepseek/deepseek-v4.1-flash-1214` at effort `low`, `high` or `max`. `gateway` with a credential file (`auth.type: "file"`, the Token Pass route) is held to the same pin; `gateway` with `auth.type: "none"` on a loopback proxy keeps the frozen fixture admission (any configured model), whose wire shape is checked by the X2 grade.

## Credential file rules (fail closed)

The key file is read at admission (and again for each request) and must be:

- an absolute path without `..`, a regular file, at most 4096 bytes, under a directory opened without symlink traversal;
- private: no group or other access bits (`mode & 0o077 == 0`, typically `0600`);
- UTF-8 text whose trimmed content is one token matching `^[A-Za-z0-9._~+/=-]{8,4096}$`.

A missing, unreadable, shared, empty or oddly shaped file fails admission with exit 2 and a specific diagnostic; nothing is sent. The key never appears in configuration dumps, sessions, checkpoints or observation output (it is read into request headers only).

## OpenRouter ZDR and spend gates

Requests on the `openrouter` route always carry `provider: {zdr: true, data_collection: "deny", require_parameters: true, allow_fallbacks: false, max_price: {prompt: "0.15", completion: "0.60"}}` and `reasoning: {effort}`, unchanged from the loopback route.

## Status and doctor

`xfx status --json` reports `auth: "file"` and counts the connection as ok only when the protocol and endpoint match the route and the key file passes the rules above (doctor's `connection` check uses the same test). No network call is made.

## Live use

Offline fixtures only (`tests/trusted-routes.xsh`: loopback gateway path and headers, OpenRouter key + ZDR gates, all refusal cases, status). A bounded live run for FX-02 / PI-03 is recorded by the usr qualification lane, not by XFX.
