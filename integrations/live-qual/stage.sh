#!/bin/sh
# Stage (or run) one bounded live-provider qualification turn for the XFX worker bridge.
#
# Usage: integrations/live-qual/stage.sh --archive PATH [--route opencode-go|gateway|openrouter]
#                               [--usr REPO] [--namespace DIR] [--pin FILE] [--go]
#
# Stage (default) prepares an isolated namespace from the archive after checking its SHA-256
# against usr's tools/sync/xfx.pin.json (or --pin), and prints the single go command. --go also
# runs that command: it starts one real worker through the usr bridge admission path and the
# pinned XFX artifact and makes ONE live provider request (the owner-authorized step). Nothing
# in production changes; the token stays on the trusted side of the namespace and the evidence
# lands in <namespace>/evidence.json.
set -eu
unset CDPATH

root=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd -P)
usr="${USR_REPO:-$HOME/repos/usr}"
route=opencode-go
archive=
namespace=
pin=
go=0

usage() {
  sed -n '2,14s/^##! \{0,1\}//p' "$0"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --archive|-a) [ $# -ge 2 ] || { echo "$1 needs a value" >&2; exit 2; }; archive=$2; shift 2 ;;
    --route|-r) [ $# -ge 2 ] || { echo "$1 needs a value" >&2; exit 2; }; route=$2; shift 2 ;;
    --usr) [ $# -ge 2 ] || { echo "$1 needs a value" >&2; exit 2; }; usr=$2; shift 2 ;;
    --namespace|-n) [ $# -ge 2 ] || { echo "$1 needs a value" >&2; exit 2; }; namespace=$2; shift 2 ;;
    --pin) [ $# -ge 2 ] || { echo "$1 needs a value" >&2; exit 2; }; pin=$2; shift 2 ;;
    --go) go=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

case "$route" in
  opencode-go) key_var=OPENCODE_API_KEY ;;
  gateway) key_var=VERCEL_TOKEN_PASS_API_KEY ;;
  openrouter) key_var=OPENROUTER_API_KEY ;;
  *) echo "stage: unknown route: $route (use opencode-go, gateway or openrouter); subscription needs the owner ChatGPT sign-in (CG-02)" >&2; exit 2 ;;
esac

usr=$(CDPATH='' cd -- "$usr" && pwd -P) || { echo "stage: usr checkout not found" >&2; exit 2; }
[ -n "$archive" ] || { echo "stage: --archive is required (the host archive matching the usr pin, e.g. out/xfx-darwin-arm64.tar.xz)" >&2; exit 2; }
archive=$(CDPATH='' cd -- "$(dirname -- "$archive")" && pwd -P)/$(basename -- "$archive")
[ -f "$archive" ] || { echo "stage: archive not found: $archive" >&2; exit 2; }
[ -n "$namespace" ] || namespace="$root/.work/tmp/live-qual/$route"
case "$(uname -s)-$(uname -m)" in
  Darwin-arm64) triple=aarch64-apple-darwin ;;
  Linux-aarch64|Linux-arm64) triple=aarch64-unknown-linux-musl ;;
  Linux-x86_64) triple=x86_64-unknown-linux-musl ;;
  *) echo "stage: unsupported host $(uname -s) $(uname -m)" >&2; exit 2 ;;
esac

if [ ! -f "$usr/bootstrap/xsh-runtime.lock" ]; then
  echo "stage: $usr does not look like a usr checkout (no bootstrap/xsh-runtime.lock)" >&2
  exit 2
fi
runtime=$(awk -v t="$triple" '$1 == t { print $4 }' "$usr/bootstrap/xsh-runtime.lock")
cache="${SYNC_XSH_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/usr-xsh}/$runtime"
[ -x "$cache" ] || { echo "stage: usr XSH runtime not cached at $cache (run any usr test once or sh $usr/bootstrap/xsh-run $triple $usr/bootstrap/xsh-runtime.lock --version)" >&2; exit 2; }

if [ -n "$pin" ]; then
  export PIN_FILE="$pin"
else
  unset PIN_FILE || true
fi

sh "$root/integrations/live-qual/prepare.sh" "$usr" "$namespace" "$archive"
echo "staged: $namespace"
echo "route: $route"
if [ "$route" = opencode-go ]; then
  echo "at go time: an active OpenCode token from 'opencode auth export opencode' (the runner reads it and writes the trusted auth file itself)"
else
  if [ -n "${key_var:-}" ] && [ -n "$(eval "printf '%s' \"\${$key_var:-}\"")" ] 2>/dev/null; then
    echo "at go time: $key_var is set in this environment"
  else
    echo "at go time: export $key_var=<owner key for route $route>"
  fi
fi

go_command="cd '$usr' && XSH_PREPARED_CACHE=off XSH_MODULE_PATH='$usr/dotfiles' sh '$usr/bootstrap/xsh-run' '$triple' '$usr/bootstrap/xsh-runtime.lock' '$root/integrations/live-qual/live-turn.xsh' '$usr' '$namespace' '$route'"
echo "go command (one bounded live turn, writes $namespace/evidence.json):"
echo "  $go_command"
if [ "$go" = 1 ]; then
  if [ "$route" != opencode-go ] && [ -z "$(eval "printf '%s' \"\${$key_var:-}\"")" ]; then
    echo "stage: $key_var is not set; refusing to go" >&2
    exit 2
  fi
  echo "running the bounded live turn..."
  cd "$usr"
  XSH_PREPARED_CACHE=off XSH_MODULE_PATH="$usr/dotfiles" sh "$usr/bootstrap/xsh-run" "$triple" "$usr/bootstrap/xsh-runtime.lock" "$root/integrations/live-qual/live-turn.xsh" "$usr" "$namespace" "$route"
fi
