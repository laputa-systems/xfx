##! One bounded live turn through the real pinned `xfx acp` worker and the usr bridge admission path in an isolated namespace.
##!
##! Usage: (from the usr checkout) sh bootstrap/xsh-run TARGET bootstrap/xsh-runtime.lock integrations/live-qual/live-turn.xsh USR_REPO NS ROUTE
##! ROUTE is opencode-go (default), gateway or openrouter. Stage the namespace first with integrations/live-qual/stage.sh.
##! This is the owner-authorized step: it makes one live provider request.

use bridge_checkout
use xsh_test

error LiveError = Failed(message: Str)

const DROP = ["OPENROUTER_API_KEY", "VERCEL_TOKEN_PASS_API_KEY", "AI_GATEWAY_API_KEY", "OPENCODE_API_KEY", "USR_CONTRIBUTOR_MODE",
              "USR_BRIDGE_OWNER_ID", "USR_BRIDGE_OWNER_GENERATION", "XFX_STATE_HOME", "XD_STATE_HOME", "XDG_RUNTIME_DIR", "FX_HOME", "XFX_BROKER_KEY"]

pure failed(message: Str) -> Error {
  LiveError.Failed(message)
}

pure at(value: Any, place: List[Any]) -> Str {
  let found = json.get(value, place, null)
  if found is Str { found } else if found == null { "" } else { json.encode(found) ?? "" }
}

proc host_triple() -> Result[Str, Error] {
  let host = system.uname()?
  let machine = if host.machine in ["arm64", "aarch64"] { "aarch64" } else { "x86_64" }
  if host.sysname == "Darwin" { return Ok(f"{machine}-apple-darwin") }
  Ok(f"{machine}-unknown-linux-musl")
}

proc runtime_digest(repo: Path, triple: Str) -> Result[Str, Error] {
  for line in (repo / "bootstrap/xsh-runtime.lock").read_text()?.split("\n") {
    let fields = line.split(" ")
    if fields.len() >= 5 and fields[0] == triple { return Ok(fields[3]) }
  }
  Err(failed("no pinned runtime"))
}

proc tune(checkout: Path, route: Str) -> Result[Unit, Error] {
  let location = checkout / "harnesses.json"
  var document = json.read(location)?.require(Map[Any])?
  for name in ["subagent-bridge", "xfx", "xfx-worker"] { document[name] = true }
  let enabled = match route {
    "opencode-go" => ["fx", "fx-worker", "opencode-go", "openrouter", "vercel-token-pass"]
    "gateway" => ["vercel-token-pass"]
    "openrouter" => ["openrouter"]
    else => { return Err(failed(f"unsupported live route: {route} (opencode-go, gateway or openrouter)")) }
  }
  for name in ["fx", "fx-worker", "opencode-go", "openrouter", "vercel-token-pass", "xfx-subscription"] {
    document[name] = name in enabled
  }
  location.write(json.encode(document)?)?
  Ok()
}

proc env_or_fail(name: Str, route: Str) -> Result[Str, Error] {
  let value = env.get_or(name, "") ?? ""
  if value.trim().is_empty() { return Err(failed(f"route {route} needs {name} in the caller environment")) }
  Ok(value.trim())
}

proc main() -> Result[Unit, Error] {
  let repo = fp"{args[0]}".resolve()?
  let ns = fp"{args[1]}".resolve()?
  let route = if args.len() > 2 { args[2] } else { "opencode-go" }
  let home = ns / "home"
  let tmp = ns / "tmp"
  let inputs = ns / "input"
  let checkout = ns / "checkout"
  let repository = home / "repository"
  let work = repository / ".work/wt/lane"
  let state = repository / ".work/worker-bridge"
  let cache = ns / "cache/usr-xsh"
  let bin = home / ".local/bin"
  for directory in [home, tmp, inputs, checkout, repository, repository / ".work/wt", state, cache, bin,
    home / ".local/state/xfx", home / ".local/state/xd", home / ".cache",
    home / ".local/share/buildlib/cache/xfx", home / ".local/share/opencode", home / ".local/state/sync"] {
    directory.mkdir(parents: true)?
  }
  home.chmod(0o700)?
  (home / ".local/share/opencode").chmod(0o700)?
  let triple = host_triple()?
  let digest = runtime_digest(repo, triple)?
  let caller_home = env.get("HOME")?
  let xdg = env.get_or("XDG_CACHE_HOME", f"{caller_home}/.cache") ?? f"{caller_home}/.cache"
  let source_product = fp"{xdg}/usr-xsh/{digest}"
  if !(source_product.exists() ?? false) { return Err(failed(f"pinned XSH runtime missing at {source_product}")) }
  let product = cache / digest
  source_product.copy(to: product)?
  product.chmod(0o700)?

  if !(bin / "xfx").exists()? { return Err(failed(f"prepare.sh must create {bin}/xfx")) }
  fp"{checkout}/tools/sync".mkdir(parents: true)?
  (repo / "tools/sync/xfx.pin.json").copy(to: fp"{checkout}/tools/sync/xfx.pin.json")?

  bridge_checkout.install(repo, checkout)?
  tune(checkout, route)?
  let trusted = ns / "trusted"
  trusted.mkdir(parents: true)?
  trusted.chmod(0o700)?
  # The OpenCode Go route reads its token from a trusted auth file through a
  # replaced policy authCommand; the keyed routes (gateway, openrouter) keep the
  # key only in the bridge process environment, which the worker never sees.
  let token_value = if route == "opencode-go" {
    let token_run = process.capture(process.command_argv("/bin/sh", ["sh", "-c", "opencode auth export opencode | jaq -er 'first(.[] | select(.active==true) | .value.access)'"]))?
    let found = (token_run.stdout.utf8() ?? "").trim()
    if found == "" { return Err(failed("no active OpenCode token from opencode auth export")) }
    found
  } else if route == "gateway" {
    env_or_fail("VERCEL_TOKEN_PASS_API_KEY", route)?
  } else {
    env_or_fail("OPENROUTER_API_KEY", route)?
  }
  if route == "opencode-go" {
    let auth_file = trusted / "auth.json"
    auth_file.write(json.encode({token: token_value, headers: {"x-opencode-session": "live-turn-session"}})?, mode: 0o600)?
    auth_file.chmod(0o600)?
    let policy_file = checkout / "tools/policy/policy_data.xsh"
    let policy_text = policy_file.read_text()?
    if !("authCommand: [\"/bin/sh\", \"-c\", FX_AUTH.trim()]" in policy_text) { return Err(failed("policy auth command shape changed")) }
    policy_file.write(policy_text.replace("authCommand: [\"/bin/sh\", \"-c\", FX_AUTH.trim()]", with: f"authCommand: [\"/bin/cat\", \"{auth_file.display()}\"]"))?
  }

  let _ = bridge_checkout.git(repository, ["init", "-q", "."])?
  (repository / ".gitignore").write(".work/\n")?
  (repository / "README").write("live turn repository\n")?
  let _ = bridge_checkout.git(repository, ["add", "."])?
  let _ = bridge_checkout.git(repository, ["commit", "-qm", "init"])?
  let _ = bridge_checkout.git(repository, ["worktree", "add", "-qb", "lane-a", work.display()])?
  let base_revision = bridge_checkout.git(work, ["rev-parse", "HEAD"])?
  let scope: Map[Any] = {base_revision: base_revision, writable_paths: [], acceptance_proof: "Reply with the single word READY", attempt_limit: 1,
                         stop_on: "provider refusal; quota limit; timeout"}
  let scope_path = inputs / "scope.json"
  scope_path.write(json.encode(scope)?, mode: 0o600)?
  let brief_path = inputs / "brief.txt"
  brief_path.write("Reply with the single word READY and nothing else, then end with the required final acceptance line.\n", mode: 0o600)?

  var overlay: Map[Str] = {
    HOME: home.display(), TMPDIR: tmp.display(), SYNC_XSH_CACHE: cache.display(),
    XDG_CACHE_HOME: f"{home}/.cache", XDG_STATE_HOME: f"{home}/.local/state",
    USR_ADMISSION: "off", USR_BRIDGE_PARENT_ID: "live-turn",
    PATH: f"{bin.display()}:{env.get_or("PATH", "/usr/bin:/bin") ?? "/usr/bin:/bin"}",
  }
  if route == "opencode-go" {
    overlay["OPENCODE_API_KEY"] = token_value
  } else if route == "gateway" {
    overlay["VERCEL_TOKEN_PASS_API_KEY"] = token_value
  } else {
    overlay["OPENROUTER_API_KEY"] = token_value
  }
  let drop = [name for name in [@bridge_checkout.MARKERS, @DROP] if name not in overlay]

  let started = bridge_checkout.bridge(checkout, ["start", work.display(), "Live", "scout", scope_path.display(), brief_path.display()], repository, overlay)?
  if started.code != 0 { return Err(failed(f"worker start failed ({started.code}): {started.err}")) }
  let admission = json.decode(started.out)?.require(Map[Any])?
  if at(admission, ["status"]) != "admitted" { return Err(failed(f"worker was not admitted: {started.out}")) }
  let id = at(admission, ["session_id"])
  let record_path = state / f"{id}.json"

  var terminal: Map[Any] = {}
  var reached = false
  for _ in range(360) {
    let ran = bridge_checkout.bridge(checkout, ["status", repository.display(), id], repository, overlay)?
    if ran.code == 0 {
      let found = json.decode(ran.out)?.require(Map[Any])?
      if at(found, ["state"]) not in ["running", "queued", "idle_or_queued"] { terminal = found; reached = true; break }
    }
    time.sleep(500ms)?
  }
  if !reached {
    let cancelled = bridge_checkout.bridge(checkout, ["cancel", repository.display(), id], repository, overlay)?
    return Err(failed(f"the worker did not reach a terminal state within 180s; cancel: {cancelled.out.trim()}"))
  }
  let final = json.read(record_path)?.require(Map[Any])?
  let output = at(final, ["execution", "run", "output"])
  let job = json.read(fp"{output}.job.json")?.require(Map[Any])?
  let receipt = json.read(fp"{output}")?.require(Map[Any])?
  let native_value = if (fp"{output}.native.json").exists() ?? false { json.read(fp"{output}.native.json")?.require(Map[Any])? } else { {} }
  let native = at({n: native_value}, ["n", "session_id"])
  let fx_home = at(job, ["fxHome"])
  var observed = ""
  if native != "" {
    let seen = xsh_test.exec([(bin / "xfx").display(), "observe", "--json", "--session", native], home,
                             overlay: {HOME: home.display(), PATH: f"{bin.display()}:/usr/bin:/bin", XFX_STATE_HOME: fx_home}, drop: drop)?
    observed = if seen.code == 0 { seen.out.trim() } else { f"observe failed ({seen.code}): {seen.err.trim()}" }
  }
  var hits: List[Str] = []
  for entry in fs.walk(ns, gitignore: false, hidden: true, stat: true)? {
    if entry.kind != "file" { continue }
    let location = entry.path
    let text = location.display()
    
    let info = match fs.stat(location, follow_symlinks: false) {
      Ok(found) => found
      Err(_) => { continue }
    }
    if info.size > 8388608 { continue }
    let content = match location.read_bytes() {
      Ok(found) => found
      Err(_) => { continue }
    }
    if token_value in content.decode_lossy() { hits += [text] }
  }
  let summary: Map[Any] = {
    fixture: "live-xfx-worker", route: route, namespace: ns.display(), session_id: id, status: at(terminal, ["state"]), claim: at(terminal, ["acceptance_claim"]),
    backend: at(terminal, ["backend"]), model: at(terminal, ["model"]), effort: at(terminal, ["effort"]),
    receipt_reason: at(receipt, ["reason"]), receipt_termination: at(receipt, ["termination"]),
    usage: terminal.get("usage") ?? null, native_session: native, fx_home: fx_home,
    observe_has_interrupted: "interrupted" in observed, observe_excerpt: observed,
    canary_hits: hits.len(), canary_paths: hits,
    plan_kind: at(final, ["plan", "kind"]), attempts: json.get(final, ["attempts"]) ?? null,
    last_assistant_text: at(terminal, ["last_assistant_text"]),
  }
  let evidence = ns / "evidence.json"
  evidence.write(json.encode(summary, pretty: true)? + "\n", mode: 0o600)?
  print (json.encode(summary)?)
  Ok()
}

match main() {
  Ok(_) => exit 0
  Err(failure) => {
    io.write_stderr(f"live-xfx: {failure.message}\n")?
    exit 1
  }
}
