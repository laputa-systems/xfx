##! The canonical state home, the two named stores under it, and copy-on-first-use adoption of a store
##! that already lives elsewhere.
##!
##! These are defaults offered to integrating applications. The runtime takes explicit store paths and keeps
##! no hidden global store, and an existing store is never moved, deleted or overwritten.

use env
use xd.model
use xd.runtime

## What adopting a legacy store did. `Copied` is a backup copy; the legacy store stays untouched.
export enum Adoption: Str { Already = "already", Copied = "copied", Absent = "absent" }

## The canonical state home: `XD_STATE_HOME` when non-empty, else `XDG_STATE_HOME/xd` when non-empty,
## else `HOME/.local/state/xd`. Fails when all three are unset or empty.
export pure state_home(xd_state_home: Str?, xdg_state_home: Str?, home: Str?) -> Result[Path, Error] {
  if let xd = xd_state_home {
    return Ok(fp"{xd}") when xd != ""
  }
  if let xdg = xdg_state_home {
    return Ok(fp"{xdg}/xd") when xdg != ""
  }
  if let user = home {
    return Ok(fp"{user}/.local/state/xd") when user != ""
  }
  Err(model.XdError.Invalid("no state home: set XD_STATE_HOME, XDG_STATE_HOME or HOME"))
}

## The canonical state home from the process environment.
export proc home() -> Result[Path, Error] {
  state_home(env.get_or("XD_STATE_HOME", "")?, env.get_or("XDG_STATE_HOME", "")?, env.get_or("HOME", "")?)
}

## The canonical interactive store under `home`.
export pure interactive(home: Path) -> Path { home / "interactive.sqlite" }

## The canonical fleet store under `home`.
export pure fleet(home: Path) -> Path { home / "fleet.sqlite" }

## The canonical path of the store named `name`: `interactive` or `fleet`.
export pure named(home: Path, name: Str) -> Result[Path, Error] {
  match name {
    "interactive" => Ok(interactive(home))
    "fleet" => Ok(fleet(home))
    else => Err(model.XdError.Invalid(f"unknown store {name}; use interactive or fleet"))
  }
}

## Copy `legacy` into `canonical` when `canonical` is missing, using `runtime.backup`. An existing `canonical`
## is never overwritten and `legacy` is never moved, deleted or edited. `Copied` is a backup, so opening it
## restores it, raises its fence above the original's, and the original must not run beside it. The parent
## directory is created with mode 0700 when missing; the copy and the state files are mode 0600.
export proc adopt(canonical: Path, legacy: Path) -> Result[Adoption, Error] {
  return Ok(.Already) when canonical.exists()
  return Ok(.Absent) unless legacy.exists()
  let db = runtime.connect(legacy)?
  defer db.close()
  let folder = canonical.parent()
  if !folder.exists() {
    folder.mkdir()
    folder.chmod(0o700)
  }
  runtime.backup(db, canonical)
  Ok(.Copied)
}
