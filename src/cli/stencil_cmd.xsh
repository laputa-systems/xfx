##! Stencil sign-in, models and broker commands.

use cli.text
use io
use json
use process
use stencil.auth as stauth
use stencil.broker as stbroke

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

## Run one stencil command.
export proc dispatch(words: List[Str]) {
  if words[0] == "stencil" or (words[0] == "--profile" and words.len() >= 3 and words[2] == "stencil") {
    let rest = if words[0] == "--profile" { words[3..] } else { words[1..] }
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
