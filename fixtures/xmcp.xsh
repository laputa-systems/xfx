use mcp.client

let config = client.options("xfx", "0")
assert config.name == "xfx"
