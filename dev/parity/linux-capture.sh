#!/bin/sh
# Linux FX 0.0.21 reference capture and compare helper for XFX-2. See
# docs/xfx2-fx-capture.md ("Linux") and docs/xfx2-parity-compare.md ("Linux
# references").
#
# FX's Linux binaries are cross-compiled on this macOS host from a shallow
# checkout of laputa-systems/fx at aa1d57ed (FX 0.0.21) and run natively on the
# two Linux hosts:
#
#   x86_64   threadripper (Alpine 3.25, native x86_64)
#            ~/repos/xfx/.work/tmp/linux-capture/{tree,fx/fx,fx-source,xsh/xsh}
#            ~/repos/xfx/.work/tmp/x3-modules-cache/buildlib-xsh/buildlib-96b70297...
#            ~/.local/bin/bun (bun 1.5.0 linux-x64-musl)
#   aarch64  ctrs arm64 Ubuntu 26.04 container "xfx-linux-capture-arm64"
#            /opt/xfx/tree, /opt/fx/fx, /opt/fx-source, /opt/xsh/xsh, /opt/bun/bun
#            /opt/x3-modules-cache/buildlib-xsh/buildlib-96b70297...
#
# The reference sets are tests/fx-parity-linux-x86_64 and
# tests/fx-parity-linux-aarch64 in the tree; the macOS arm64 set stays
# tests/fx-parity. The Linux environments use the pinned XSH release runtime
# (12ec751eb, static musl) for the XFX compare driver, not the macOS debug
# runtime pair.
#
# usage:
#   dev/parity/linux-capture.sh build
#   dev/parity/linux-capture.sh x86_64 record
#   dev/parity/linux-capture.sh x86_64 check [--only ID]
#   dev/parity/linux-capture.sh x86_64 self-test
#   dev/parity/linux-capture.sh x86_64 compare [--only ID,ID] [--no-splits]
#   dev/parity/linux-capture.sh aarch64 record
#   dev/parity/linux-capture.sh aarch64 check [--only ID]
#   dev/parity/linux-capture.sh aarch64 self-test
#   dev/parity/linux-capture.sh aarch64 compare [--only ID,ID] [--no-splits]
#
# `compare` runs `compare.ts --check` (a non-zero exit is expected until XFX
# matches FX); `--only` limits it to representative cases. THREADRIPPER and
# CTRS_CONTEXT override the ssh host and docker context.
set -eu

repo_root=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
scratch="$repo_root/.work/tmp/fx-linux-build"
fx_revision=aa1d57ed4964b8cfdc58385926292c485e2e7935
modules_dir=buildlib-xsh/buildlib-96b70297eaa2ba6fdc7c624d2c014bb763d31a1e07cda55d948415126db3d16a
zig=${ZIG:-$HOME/.local/bin/zig}
threadripper=${THREADRIPPER:-threadripper}
ctrs_context=${CTRS_CONTEXT:-ctrs}
container=xfx-linux-capture-arm64

usage() {
  awk 'NR > 1 && /^set -eu/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"
  exit 2
}

# Single-quote one word for the remote shell.
quote() {
  q="'"
  rest=$1
  while :; do
    case $rest in
      *"'"*)
        head=${rest%%"'"*}
        rest=${rest#*"'"}
        q="$q$head'\\''"
        ;;
      *)
        printf '%s\n' "$q$rest'"
        return 0
        ;;
    esac
  done
}

build_target() { # arch zig_target cpu
  arch=$1
  zig_target=$2
  cpu=$3
  mkdir -p "$scratch/tmp-$arch" "$scratch/out/$arch"
  (
    cd "$scratch/src"
    ZIG_GLOBAL_CACHE_DIR="$scratch/zig-global-$arch" TMPDIR="$scratch/tmp-$arch" \
      "$zig" build -Doptimize=ReleaseSafe "-Dtarget=$zig_target" "-Dcpu=$cpu" \
      --prefix "$scratch/out/$arch" --cache-dir "$scratch/cache-$arch"
  )
  cp "$scratch/out/$arch/bin/fx" "$scratch/out/fx-0.0.21-$arch-linux-musl"
  sha256sum "$scratch/out/fx-0.0.21-$arch-linux-musl"
}

build() {
  src="$scratch/src"
  if [ ! -d "$src/.git" ]; then
    mkdir -p "$src"
    git -C "$src" init -q
    git -C "$src" fetch -q --depth=1 "file://$HOME/repos/laputa-systems/fx" "$fx_revision"
    git -C "$src" checkout -q FETCH_HEAD
  fi
  head_revision=$(git -C "$src" rev-parse HEAD)
  [ "$head_revision" = "$fx_revision" ] || { printf 'build: %s is not at %s\n' "$src" "$fx_revision" >&2; exit 1; }
  build_target x86_64 x86_64-linux-musl x86_64_v3+adx+aes+pclmul
  build_target aarch64 aarch64-linux-musl baseline+aes+sha2
}

# One remote driver invocation: `x86_64` over ssh to threadripper, `aarch64`
# over docker exec in the ctrs container. The script runs on the Linux host
# with the Linux FX binary and the XFX runtime selected.
x86_64() { # command [args...]
  command=$1
  shift
  args=""
  for arg in "$@"; do args="$args $(quote "$arg")"; done
  quoted_command=$(quote "$command")
  remote_command="sh -s -- $quoted_command$args"
  ssh -o BatchMode=yes "$threadripper" "$remote_command" <<'REMOTE'
set -eu
command=$1
shift
L="$HOME/repos/xfx/.work/tmp/linux-capture"
cd "$L/tree"
export FX_BIN="$L/fx/fx"
export FX_SOURCE="$L/fx-source"
export XFX_XSH_BIN="$L/xsh/xsh"
export XFX_MODULES="$HOME/repos/xfx/.work/tmp/x3-modules-cache/buildlib-xsh/buildlib-96b70297eaa2ba6fdc7c624d2c014bb763d31a1e07cda55d948415126db3d16a"
case "$command" in
  record) exec "$HOME/.local/bin/bun" dev/parity/capture.ts --record --attempts 2 --out tests/fx-parity-linux-x86_64 "$@" ;;
  check) exec "$HOME/.local/bin/bun" dev/parity/capture.ts --check --out tests/fx-parity-linux-x86_64 "$@" ;;
  self-test) exec "$HOME/.local/bin/bun" dev/parity/compare.ts --self-test --reference tests/fx-parity-linux-x86_64 "$@" ;;
  compare) exec "$HOME/.local/bin/bun" dev/parity/compare.ts --check --reference tests/fx-parity-linux-x86_64 "$@" ;;
  *) printf 'unknown command %s\n' "$command" >&2; exit 2 ;;
esac
REMOTE
}

aarch64() { # command [args...]
  docker --context "$ctrs_context" exec -i \
    -e FX_BIN=/opt/fx/fx \
    -e FX_SOURCE=/opt/fx-source \
    -e XFX_XSH_BIN=/opt/xsh/xsh \
    -e "XFX_MODULES=/opt/x3-modules-cache/$modules_dir" \
    "$container" sh -s -- "$@" <<'REMOTE'
set -eu
command=$1
shift
cd /opt/xfx/tree
case "$command" in
  record) exec /opt/bun/bun dev/parity/capture.ts --record --attempts 2 --out tests/fx-parity-linux-aarch64 "$@" ;;
  check) exec /opt/bun/bun dev/parity/capture.ts --check --out tests/fx-parity-linux-aarch64 "$@" ;;
  self-test) exec /opt/bun/bun dev/parity/compare.ts --self-test --reference tests/fx-parity-linux-aarch64 "$@" ;;
  compare) exec /opt/bun/bun dev/parity/compare.ts --check --reference tests/fx-parity-linux-aarch64 "$@" ;;
  *) printf 'unknown command %s\n' "$command" >&2; exit 2 ;;
esac
REMOTE
}

[ $# -ge 1 ] || usage
case "$1" in
  build) build ;;
  x86_64|aarch64)
    [ $# -ge 2 ] || usage
    arch=$1
    shift
    "$arch" "$@"
    ;;
  *) usage ;;
esac
