##! Shared turn-runtime CLI failure text and interrupted-signal exit.

use config.identity
use io
use process
use turn.runtime

## Typed provider stop code carried by a provider error message, if any.
export proc provider_stop(problem: Error) -> Str? {
  if let runtime.TurnError.Provider {cause} = problem {
    return cause.message when rx"^(subscription route rejected \([0-9]{3}\)(: [A-Za-z0-9_.-]{1,64})?|provider response failed: [A-Za-z0-9_.-]{1,64}|provider stream error: [A-Za-z0-9_.-]{1,64})$".matches(cause.message)
  }
  null
}

## Public failure text for one turn or settings error.
export proc diagnostic(problem: Error) -> Str {
  return problem.message when problem is identity.InputError.Invalid
  if let runtime.TurnError.Write {cause} = problem {
    return "session write denied" when cause is PermissionDenied
    return "session write failed"
  }
  if let runtime.TurnError.Session {cause} = problem {
    return "session not found" when cause is NotFound
    return "session access denied" when cause is PermissionDenied
    return cause.message when cause.message.starts_with("session ") and cause.message.ends_with(" not found")
    return "unavailable, invalid or interrupted session"
  }
  if problem is runtime.TurnError.Config {
    return "invalid model context protocol configuration"
  }
  return "turn hook failed" when problem is runtime.TurnError.Hook
  if let runtime.TurnError.Provider {cause} = problem {
    return "provider deadline exceeded" when cause is Timeout
    if let typed = provider_stop(problem) { return typed }
    return "provider exchange failed"
  }
  if let runtime.TurnError.Compaction {cause} = problem {
    let text = cause.message
    return text when text in ["compaction reply had tool calls", "compaction reply incomplete", "compaction reply was empty", "compaction summary too large", "session log exceeds limit"]
    return "automatic compaction failed"
  }
  return "deadline exceeded" when problem is Timeout
  return "permission denied" when problem is PermissionDenied
  return "file missing" when problem is NotFound
  return "unsupported tool request" when problem is runtime.TurnError.Tool
  "invalid settings, session or turn limits"
}

## Save the session, restore the default signal action, and die by the signal.
export proc finish_interrupted(name: Str) {
  eprint "xfx: interrupted; saved session kept, re-run to resume\n"
  io.flush_stderr()
  process.set_signal_action(name, "default")
  let pid = process.current_pid()?
  process.kill(pid, signal: name)
  Ok(())
}
