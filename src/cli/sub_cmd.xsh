##! Subscription sign-in, models and broker commands.

use cli.text
use config.identity
use io
use json
use process
use subscription.auth as subauth
use subscription.broker as subbroker

proc subscription_home() -> Path {
  let state = e"XFX_STATE_HOME" ?? f"{e"HOME"?}/.local/state/xfx"
  fp"{state}"
}


proc run_subscription(opts: subauth.Options) {
  let home = subscription_home()
  if opts.action == "status" {
    match subauth.status(home) {
      Err(problem) => { eprint f"xfx: subscription status failed ({problem.message})"; exit 1 }
      Ok(found) => {
        if opts.json {
          print (json.encode(found)?)
        } else if found.get("configured")? == true {
          let account = found.get("account")?.require(Map[Any])?
          let subject = account.get("subject")?.require(Str) ?? ""
          let email = account.get("email")?.require(Str) ?? ""
          let plan = found.get("plan_usage")? == true
          let scope_state = if plan { "granted" } else { "missing" }
          print f"subscription: configured ({subauth.PLAN_SCOPE} {scope_state})"
          print f"account: {subject}"
          if !email.is_empty() { print f"email: {email}" }
        } else {
          print "subscription: not configured"
        }
      }
    }
    return
  }
  if opts.action == "logout" {
    match subauth.logout(home) {
      Err(problem) => { eprint f"xfx: subscription logout failed ({problem.message})"; exit 1 }
      Ok(changed) => { if changed { print "signed out" } else { print "no sign-in" } }
    }
    return
  }
  if opts.action == "models" {
    match subauth.catalog(home, opts.auth_base, opts.api_base, 30000, opts.refresh) {
      Err(problem) => { eprint f"xfx: subscription models failed ({problem.message})"; exit 1 }
      Ok(found) => {
        if opts.json {
          print (json.encode(found)?)
        } else {
          for item in found.get("models")?.require(List[Any])? {
            let model = item.require(Map[Any])?
            let slug = model.get("slug")?.require(Str) ?? ""
            let label = model.get("display_name")?.require(Str) ?? ""
            print f"{slug}\t{label}"
          }
        }
      }
    }
    return
  }
  if opts.action == "login" {
    match subauth.login(home, opts.auth_base, opts.port, opts.callback_timeout_ms) {
      Err(problem) => { eprint f"xfx: subscription login failed ({problem.message})"; exit 1 }
      Ok(found) => {
        let subject = found.get("subject")?.require(Str)?
        print f"signed in as {subject}"
      }
    }
    return
  }
  let key_file = fp"{opts.key_file ?? ""}"
  if let Err(problem) = subbroker.serve(home, key_file, opts.port, opts.auth_base, opts.api_base) {
    eprint f"xfx: subscription broker failed ({problem.message})"
    exit 1
  }
}

## Run one subscription command.
export proc dispatch(words: List[Str]) {
  if words[0] == "subscription" or (words[0] == "--profile" and words.len() >= 3 and words[2] == "subscription") {
    let rest = if words[0] == "--profile" { words[3..] } else { words[1..] }
    match subauth.options(subscription_home(), rest) {
      Err(problem) => {
        eprint f"xfx: invalid subscription options ({text.diagnostic_plain(problem)}). Check xfx -h"
        exit 2
      }
      Ok(opts) => run_subscription(opts)
    }
    return
  }
}
