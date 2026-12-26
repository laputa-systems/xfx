##! Plain CLI failure text for commands that do not use the turn runtime.

use config.identity

## Plain CLI failure text.
export proc diagnostic_plain(problem: Error) -> Str {
  return problem.message when problem is identity.InputError.Invalid
  return "deadline exceeded" when problem is Timeout
  return "permission denied" when problem is PermissionDenied
  return "file missing" when problem is NotFound
  "invalid settings, session or turn limits"
}
