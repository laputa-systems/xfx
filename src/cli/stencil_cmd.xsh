##! Stencil sign-in, models and broker commands.

use applet
use bytes
use cli.text
use env
use fs
use io
use json
use process
use stencil.auth as stauth
use stencil.broker as stbroke
use unix

proc stencil_home() -> Path {
  let state = e"XFX_STATE_HOME" ?? f"{e"HOME"?}/.local/state/xfx"
  fp"{state}"
}

proc run_stencil(opts: stauth.Options) {
  let home = stencil_home()
  if opts.action == "status" {
    match stauth.status(home) {
      Err(problem) => { eprint f"xfx: stencil status failed ({problem.message})"; exit 1 }
      Ok(found) => {
        if opts.json {
          print (json.encode(found)?)
        } else if found.get("configured")? == true {
          let account = found.get("account")?.require(Map[Any])?
          print f"stencil: configured"
          print f"account: {account.get("subject")?.require(Str) ?? ""}"
          let email = account.get("email")?.require(Str) ?? ""
          if !email.is_empty() { print f"email: {email}" }
        } else {
          print "stencil: not configured"
        }
      }
    }
    return
  }
  if opts.action == "logout" {
    match stauth.logout(home) {
      Err(problem) => { eprint f"xfx: stencil logout failed ({problem.message})"; exit 1 }
      Ok(changed) => { if changed { print "signed out" } else { print "no sign-in" } }
    }
    return
  }
  if opts.action == "models" {
    match stauth.models(home, opts.auth_base, opts.api_base) {
      Err(problem) => { eprint f"xfx: stencil models failed ({problem.message})"; exit 1 }
      Ok(found) => {
        if opts.json {
          print (json.encode(found)?)
        } else {
          for item in found {
            let row = item.require(Map[Any])?
            let id = row.get("id")?.require(Str) ?? ""
            let tier = row.get("pool_tier")?.require(Str) ?? ""
            let window = row.get("context_window")?.require(Int) ?? 0
            print f"{id}\t{tier}\t{window}"
          }
        }
      }
    }
    return
  }
  if opts.action == "login" {
    match stauth.login(home, opts.auth_base, opts.port, opts.callback_timeout_ms) {
      Err(problem) => { eprint f"xfx: stencil login failed ({problem.message})"; exit 1 }
      Ok(found) => {
        let subject = found.get("subject")?.require(Str)?
        print f"signed in as {subject}"
      }
    }
    return
  }
  let key_file = fp"{opts.key_file ?? ""}"
  match stbroke.serve(home, key_file, opts.port, opts.auth_base, opts.api_base) {
    Err(problem) => { eprint f"xfx: stencil broker failed ({problem.message})"; exit 1 }
    Ok(_) => ()
  }
}

type SessionCommand = {auth_base: Str, api_base: Str, command: List[Str]}

proc session_command(words: List[Str]) -> Result[SessionCommand, Error] {
  var auth_base = stauth.DEFAULT_AUTH_BASE
  var api_base = stauth.DEFAULT_API_BASE
  var i = 0
  while i < words.len() {
    let flag = words[i]
    if flag == "--auth-base" or flag == "--api-base" {
      fail f"missing value for {flag}" unless i + 1 < words.len()
      let value = words[i + 1]
      if flag == "--auth-base" { auth_base = value } else { api_base = value }
      i += 2
      continue
    }
    break
  }
  fail "missing session command" if i >= words.len()
  let verb = words[i]
  fail "unknown stencil session command" unless verb in ["ask", "tui", "acp"]
  Ok({auth_base: auth_base, api_base: api_base, command: words[i..]})
}

proc run_session(auth_base: Str, api_base: Str, command: List[Str]) {
  unix.signal_setup(["HUP", "INT", "QUIT", "TERM"])
  let signal = supervise_session(auth_base, api_base, command)?
  eprint "xfx: stencil session interrupted"
  process.set_signal_action(signal, "default")
  process.kill(process.current_pid()?, signal: signal)
}

proc supervise_session(auth_base: Str, api_base: Str, command: List[Str]) -> Result[Str, Error] {
  let state = stencil_home()
  let configured = match stauth.status(state) {
    Err(problem) => { eprint f"xfx: stencil status failed ({problem.message})"; exit 1 }
    Ok(found) => found.get("configured")? == true
  }
  if !configured {
    eprint "xfx: stencil is not signed in; run xfx stencil login first"
    exit 1
  }
  let root = fs.tempdir()?
  let session_dir = root.host_path()?
  let key_file = session_dir / "broker.key"
  let out_file = session_dir / "broker.out"
  let err_file = session_dir / "broker.err"
  let xsh = applet.current_exe() ?? { |problem| eprint f"xfx: cannot locate xsh ({problem.message})"; exit 1 }
  let entry = (process.script_path() ?? { |_| exit 1 }).parent() / "entry_stencil.xsh"
  let broker_plan = process.command_argv(f"{xsh}", [f"{xsh}", f"{entry}", "--", "stencil", "broker", "--key-file", f"{key_file}", "--port", "0", "--auth-base", auth_base, "--api-base", api_base], stdout: out_file, stderr: err_file)?
  let broker = spawn broker_plan ?? { |problem| eprint f"xfx: stencil broker failed to start ({problem.message})"; exit 1 }
  defer {
    let _ = broker.cancel(signal: "TERM", kill_after: 2s)
  }
  let marker = "xfx stencil broker listening on 127.0.0.1:"
  var banner = ""
  for _ in range(400) {
    let signals = unix.take_signals()?
    if !signals.is_empty() { return Ok(signals[0]) }
    banner = (out_file.read_text() ?? "").trim()
    break when banner.starts_with(marker)
    if process.wait_timeout([broker], 50ms)? != null {
      eprint f"xfx: stencil broker did not start ({err_file.read_text() ?? ""})"
      exit 1
    }
  }
  if !banner.starts_with(marker) { eprint "xfx: stencil broker startup timed out"; exit 1 }
  let port = json.decode(banner[marker.count_chars()..])?.require(Int)?
  let key = key_file.read_text()?.trim()
  key_file.remove()?
  if port < 1 or port > 65535 or key.is_empty() { eprint "xfx: invalid stencil broker startup"; exit 1 }
  let settings = {provider: "stencil", providers: {stencil: {protocol: "openai-chat-completions", base_url: f"http://127.0.0.1:{port}/v1", auth: {type: "broker"}}}, models: {stencil: stbroke.ALLOWED_MODEL}, effort: "low", tools: ["read_file", "write_file", "edit_file", "shell"], permission: {"*": "deny", read: "allow", edit: "allow", shell: "ask", bash: "ask", terminal: "ask", subagent: "deny", toolbox: "deny", web_fetch: "deny", web_search: "deny"}, auto_upgrade: false}
  let profile = session_dir / "fx" / "profiles" / "stencil"
  profile.mkdir()
  (profile / "settings.json").write(json.encode(settings)?)
  let fx_home = session_dir / "fx"
  var env_map: Map[Str, Bytes] = {}
  for pair in env.entries()? {
    let name = pair.name.utf8() ?? ""
    if !name.is_empty() and name not in ["XFX_BROKER_KEY", "FX_PROVIDER", "FX_HOME"] { env_map[name] = pair.value }
  }
  env_map["XFX_STATE_HOME"] = bytes.from_text(f"{state}")
  env_map["FX_HOME"] = bytes.from_text(f"{fx_home}")
  env_map["XFX_BROKER_KEY"] = bytes.from_text(key)
  let verb = command[0]
  let entry_script = (process.script_path() ?? { |_| exit 1 }).parent() / f"entry_{verb}.xsh"
  let plan = process.command_argv(f"{xsh}", [f"{xsh}", f"{entry_script}", "--", "--profile", "stencil", @command], same_group: true, env: env_map, env_clear: true)?
  let child = spawn plan?
  defer { let _ = child.cancel(signal: "TERM", kill_after: 2s) }
  loop {
    if let done = process.wait_timeout([child, broker], 100ms)? {
      if done.index == 1 { eprint "xfx: stencil broker stopped"; exit 1 }
      if done.status.exited() { exit (done.status.exit_code() ?? 1) }
      exit 128 + (done.status.signal_number() ?? 1)
    }
    let signals = unix.take_signals()?
    if !signals.is_empty() {
      let _ = child.cancel(signal: signals[0], kill_after: 2s)
      return Ok(signals[0])
    }
  }
}

## Run one stencil command.
export proc dispatch(words: List[Str]) {
  if words.is_empty() {
    run_session(stauth.DEFAULT_AUTH_BASE, stauth.DEFAULT_API_BASE, ["tui"])
    return
  }
  if words[0] == "stencil" or (words[0] == "--profile" and words.len() >= 3 and words[2] == "stencil") {
    let rest = if words[0] == "--profile" { words[3..] } else { words[1..] }
    if (!rest.is_empty() and rest[0] in ["ask", "tui", "acp"]) or (rest.len() >= 2 and rest[0] in ["--auth-base", "--api-base"]) {
      match session_command(rest) {
        Err(problem) => {
          eprint f"xfx: invalid stencil session ({text.diagnostic_plain(problem)}). Check xfx -h"
          exit 2
        }
        Ok(parsed) => run_session(parsed.auth_base, parsed.api_base, parsed.command)
      }
      return
    }
    match stauth.options(stencil_home(), rest) {
      Err(problem) => {
        eprint f"xfx: invalid stencil options ({text.diagnostic_plain(problem)}). Check xfx -h"
        exit 2
      }
      Ok(opts) => run_stencil(opts)
    }
    return
  }
}
