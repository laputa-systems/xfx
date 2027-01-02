##! Calls into a store from other processes, and the owner's sleep until one arrives.
##!
##! A visitor locks `STORE.gate`, connects to `STORE.wake`, commits and leaves. The owner sleeps on the
##! socket. The connection is made before the transaction and the lock is dropped after it, both by the
##! kernel if the visitor dies, so a committed change always ends the owner's sleep. Nothing polls.

use fs
use sqlite
use unix
use xd.model
use xd.runtime

# Longest wait for a visitor that is inside the gate, longer than SQLite's own busy timeout.
const STALL = 10s

# Longest sleep before a deadline, in milliseconds. `poll` does not see the wall clock change, and on macOS it
# takes at most 24 days.
const NAP = 60000

## The owner's end of the gate.
export type Gate = {listener: Int, path: Path}

## A visitor inside the gate. Commit through `db`, then `leave`.
export type Visit = {db: SqliteDb, lock: FsLock, notice: Int?}

pure socket(path: Path) -> Path { fp"{path}.wake" }

pure barrier(path: Path) -> Path { fp"{path}.gate" }

# Lock the gate, or null if a visitor stays inside for `limit`.
proc barred(path: Path, limit: Duration) -> Result[FsLock?, Error] {
  match within limit { fs.lock(barrier(path), mode: 0o600)? } {
    Ok(lock) => Ok(lock)
    Err(failure) => {
      return Ok(null) when failure is Timeout
      Err(failure)
    }
  }
}

## Start to accept visitors. Call it with the store open and before the first `next`: visitors that came
## before the socket existed have left once this returns, so that `next` sees what they committed.
export proc listen(path: Path) -> Result[Gate, Error] {
  let place = socket(path)
  place.remove()
  let listener = unix.listen_stream(place)?
  let entered = barred(path, STALL)
  if let Ok(lock) = entered {
    guard lock == null else {
      fs.unlock(lock)
      return Ok(Gate(listener:, path:))
    }
  }
  unix.close_fd(listener)
  place.remove()
  let _ = entered?
  Err(model.XdError.Held("a visitor has been inside the gate for too long"))
}

## How long an owner may sleep at `now` before it looks again, null for ever.
export pure nap(due: Int?, now: Int) -> Duration? {
  return null when due == null
  return 0ms when due <= now
  if due - now > NAP { NAP * 1ms } else { (due - now) * 1ms }
}

## Sleep until a visitor has left or `due` is reached. It may return early, so ask `next` again.
export proc park(gate: Gate, due: Int?, now: Int) -> Result[Unit, Error] {
  let left = nap(due, now)
  let events = unix.poll_fds([{fd: gate.listener, events: ["readable"]}], left)?
  return Ok(()) when events.is_empty()
  # A connection may be taken only while nobody is inside. Taken earlier, it would be gone when its visitor
  # commits, and the owner would sleep through that commit.
  let lock = barred(gate.path, if left != null and left < STALL { left } else { STALL })?
  return Ok(()) when lock == null
  defer fs.unlock(lock)
  while true {
    match unix.accept_stream(gate.listener, 0ms) {
      Ok(peer) => { unix.close_fd(peer) }
      Err(failure) => {
        return Ok(()) when failure is Timeout or failure is WouldBlock
        return Err(failure)
      }
    }
  }
}

## Stop accepting visitors. They can still commit; the next owner sees it.
export proc shut(gate: Gate) -> Result[Unit, Error] {
  unix.close_fd(gate.listener)
  socket(gate.path).remove()
}

## Enter the gate of an existing store. With no owner running, the visit still commits.
export proc enter(path: Path) -> Result[Visit, Error] {
  return Err(model.XdError.Invalid(f"{path} does not exist")) unless path.exists()
  let lock = barred(path, STALL)?
  return Err(model.XdError.Held("another visitor has been inside the gate for too long")) when lock == null
  # Without a socket, or with nobody behind it, there is no owner to wake. If the queue is full, the owner has
  # knocks to answer already.
  let notice: Int? = if let Ok(peer) = unix.connect_stream(socket(path), 100ms) { peer } else { null }
  match runtime.connect(path) {
    Ok(db) => Ok(Visit(db:, lock:, notice:))
    Err(failure) => {
      if notice != null { unix.close_fd(notice) }
      fs.unlock(lock)
      Err(failure)
    }
  }
}

## Leave the gate.
export proc leave(visit: Visit) -> Result[Unit, Error] {
  visit.db.close()
  let notice = visit.notice
  if notice != null { unix.close_fd(notice) }
  fs.unlock(visit.lock)
}
