#!/bin/sh
##! Run the Linux-adapted 100-case prior grade in an alpine:3 container for the host architecture.
##!
##! Usage: dev/linux/run-grade-linux.sh [--arch auto|aarch64|x86_64] [--stage DIR] [--out DIR]
##!                                     [--fx PATH] [--usr PATH] [--context CTX] [--image IMAGE]
##!
##! --arch defaults to the host machine (`uname -m`: arm64/aarch64 selects aarch64, x86_64 selects
##! x86_64). Per architecture the runner picks TARGET (`<arch>-linux-musl`), the pinned XSH runtime
##! digest from bootstrap/buildlib-tasks.lock, the static Linux FX oracle digest and the evaluator
##! scripts (`verify-linux.xsh` for aarch64, `verify-linux-x64.xsh` for x86_64). It stages
##! `git archive HEAD` into .work/tmp/linux-prior-grade/<target>/tree with a private .work carrying
##! the pinned XSH runtime (release-12ec751eb), the static FX oracle, nodejs, procps, strace, gcc
##! and the sandbox helper compiled by dev/linux/build-sandbox.sh, then runs the architecture's
##! verify script in alpine:3 with `--security-opt seccomp=unconfined`. The container has to match
##! the target architecture; on an x86_64 host `alpine:3` pulls the x86_64 image. --context defaults
##! to $DOCKER_CONTEXT, else `ctrs` on aarch64 and the current docker context on x86_64.
##!
##! FX oracle digests (static musl builds of fx 0db4188985 with zig 0.17.1, see
##! docs/x5-linux-prior-grade.md):
##!   aarch64: 264d3149fb27f51eda8274bcca3e8280b6803f36d9abae4a431930da4f8fe8cd
##!   x86_64:  4671032e17054153e7bef80e51d191e8f3994d35c156d9d4a5e158825f853cc5
set -eu
unset CDPATH

root=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
arch=auto
stage=
out=
fx=
usr="${HOME}/repos/usr"
context=
image=alpine:3

usage() {
  sed -n '2,21s/^##! \{0,1\}//p' "$0"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --arch) [ $# -ge 2 ] || { echo "$1 needs a value" >&2; exit 2; }; arch=$2; shift 2 ;;
    --stage) [ $# -ge 2 ] || { echo "$1 needs a value" >&2; exit 2; }; stage=$2; shift 2 ;;
    --out) [ $# -ge 2 ] || { echo "$1 needs a value" >&2; exit 2; }; out=$2; shift 2 ;;
    --fx) [ $# -ge 2 ] || { echo "$1 needs a value" >&2; exit 2; }; fx=$2; shift 2 ;;
    --usr) [ $# -ge 2 ] || { echo "$1 needs a value" >&2; exit 2; }; usr=$2; shift 2 ;;
    --context) [ $# -ge 2 ] || { echo "$1 needs a value" >&2; exit 2; }; context=$2; shift 2 ;;
    --image) [ $# -ge 2 ] || { echo "$1 needs a value" >&2; exit 2; }; image=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

if [ "$arch" = auto ]; then
  case "$(uname -m)" in
    arm64|aarch64) arch=aarch64 ;;
    x86_64|amd64) arch=x86_64 ;;
    *) echo "unsupported host architecture: $(uname -m) (pass --arch aarch64 or --arch x86_64)" >&2; exit 2 ;;
  esac
fi

case "$arch" in
  aarch64)
    target=aarch64-linux-musl
    lock_target=aarch64-unknown-linux-musl
    fx_sha=264d3149fb27f51eda8274bcca3e8280b6803f36d9abae4a431930da4f8fe8cd
    verify_script=verify-linux.xsh
    default_context=ctrs
    ;;
  x86_64)
    target=x86_64-linux-musl
    lock_target=x86_64-unknown-linux-musl
    fx_sha=4671032e17054153e7bef80e51d191e8f3994d35c156d9d4a5e158825f853cc5
    verify_script=verify-linux-x64.xsh
    default_context=
    ;;
  *) echo "unsupported arch: $arch (use aarch64 or x86_64)" >&2; exit 2 ;;
esac

pin=12ec751eb459b63b7dc98f3336f4f07507a530ba
xsh_asset="$root/.work/tmp/xsh-release-$pin-$target"
lock="$root/bootstrap/buildlib-tasks.lock"

if [ -z "$context" ]; then
  if [ -n "${DOCKER_CONTEXT:-}" ]; then
    context=$DOCKER_CONTEXT
  else
    context=$default_context
  fi
fi

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(sha256sum "$1") || return 1
  else
    digest=$(shasum -a 256 "$1") || return 1
  fi
  printf '%s\n' "${digest%% *}"
}

[ -f "$xsh_asset" ] || { echo "missing pinned runtime asset: $xsh_asset" >&2; exit 1; }
lock_sha=$(awk -v t="$lock_target" '$1 == t { print $4 }' "$lock")
[ -n "$lock_sha" ] || { echo "cannot read runtime digest for $lock_target from $lock" >&2; exit 1; }
xsh_digest=$(sha256 "$xsh_asset") || exit 1
if [ "$xsh_digest" != "$lock_sha" ]; then
  echo "pinned runtime asset digest mismatch: $xsh_asset" >&2
  exit 1
fi

if [ -z "$fx" ]; then
  case "$arch" in
    aarch64)
      for candidate in "$root/.work/tmp/linux-x5/grade/work/home/.local/bin/fx" "$root/.work/tmp/linux-x5/fx-linux/bin/fx" "$root/.work/tmp/linux-x5/aarch64-linux-musl/fx-linux/bin/fx"; do
        if [ -f "$candidate" ]; then fx=$candidate; break; fi
      done
      ;;
    x86_64)
      candidate="$root/.work/tmp/linux-x5/x86_64-linux-musl/fx-linux/bin/fx"
      if [ -f "$candidate" ]; then fx=$candidate; fi
      ;;
  esac
fi
[ -n "$fx" ] && [ -f "$fx" ] || { echo "missing Linux FX oracle binary for $arch: pass --fx PATH" >&2; exit 1; }
fx_digest=$(sha256 "$fx") || exit 1
if [ "$fx_digest" != "$fx_sha" ]; then
  echo "Linux $arch FX oracle digest mismatch: $fx (expected $fx_sha)" >&2
  exit 1
fi
[ -d "$usr/.git" ] || { echo "--usr must be a git repository: $usr" >&2; exit 2; }

absolute() {
  case "$1" in
    /*) printf '%s\n' "$1" ;;
    *)
      dir=$(pwd -P) || return 1
      printf '%s\n' "$dir/$1"
      ;;
  esac
}
fx=$(absolute "$fx")
usr=$(absolute "$usr")
head=$(git -C "$root" rev-parse HEAD)
: "${stage:=$root/.work/tmp/linux-prior-grade/$target}"
stage=$(absolute "$stage")
[ -n "$out" ] || out="$stage/out"
out=$(absolute "$out")
tree="$stage/tree"
work="$stage/work"

rm -rf "$tree" "$work" "$out"
mkdir -p "$tree" "$work/tmp/xsh/target/debug" "$out"
archive="$stage/archive.tar"
git -C "$root" archive --format=tar "$head" > "$archive"
tar -xf "$archive" -C "$tree"
rm -f "$archive"
(
  cd "$tree"
  git init -q
  git add -A
  git -c user.name=linux-grade -c user.email=linux-grade@invalid commit -q -m "staged $head"
)
staged=$(git -C "$tree" rev-parse HEAD)

cp "$xsh_asset" "$work/tmp/xsh-release-$pin-$target"
cp "$xsh_asset" "$work/tmp/xsh/target/debug/xsh"
cp "$fx" "$work/tmp/fx-linux"
chmod 755 "$work/tmp/xsh-release-$pin-$target" "$work/tmp/xsh/target/debug/xsh" "$work/tmp/fx-linux"
mkdir -p "$work/wt/fx/zig-out/bin" "$work/home/.local/bin"
cp "$fx" "$work/wt/fx/zig-out/bin/fx"
cp "$fx" "$work/home/.local/bin/fx"
chmod 755 "$work/wt/fx/zig-out/bin/fx" "$work/home/.local/bin/fx"

cat > "$work/run-grade.sh" <<'SCRIPT'
#!/bin/sh
set -u
: "${X1_ROOT:?}" "${OUT:?}" "${HEAD:?}" "${STAGED:?}" "${PIN:?}" "${TARGET:?}" "${VERIFY:?}"
root=$X1_ROOT
work=$root/.work
export XSH_PREPARED_CACHE=off
export TMPDIR="${TMPDIR:-/tmp}"
export X1_ROOT="$root"
export HOME="$work/home"
# The frozen diskFull check reads the pinned Linux xsh release from TMPDIR. Keep
# TMPDIR on the container filesystem so test homes and journals do not pay the
# host bind-mount write latency; stage the same digest-pinned runtime there.
cp "$work/tmp/xsh-release-$PIN-$TARGET" "$TMPDIR/xsh-release-$PIN-$TARGET"
chmod 755 "$TMPDIR/xsh-release-$PIN-$TARGET"
apk add --no-cache bash git nodejs procps strace gcc musl-dev linux-headers tar findutils >/dev/null 2>&1 || {
  echo "apk add failed" >&2
  exit 1
}
# The container runs as root over bind mounts owned by the invoking user (the staged tree
# and the usr checkout the supervisor archives). System-wide, so every child process
# (xsh, node, git) trusts them regardless of how it scrubs its environment.
git config --system --add safe.directory '*' || {
  echo "git config failed" >&2
  exit 1
}
ln -sf "$(command -v node)" "$work/home/.local/bin/node"
helper=$(sh "$root/dev/linux/build-sandbox.sh") || {
  echo "sandbox helper build failed" >&2
  exit 1
}
echo "sandbox helper: $helper"
cd "$root"
# STAGED is the committed staged tree subject; HEAD is the source revision recorded in the report.
"$work/tmp/xsh/target/debug/xsh" "$root/dev/linux/$VERIFY" -- "$root" "$HEAD" "" > "$OUT/grade-report.json" 2> "$OUT/grade.err"
rc=$?
if [ "$rc" = 0 ]; then
  echo "grade-linux: ok"
else
  echo "grade-linux: FAILED ($rc)"
fi
exit "$rc"
SCRIPT
chmod 755 "$work/run-grade.sh"

if [ -n "$context" ]; then
  docker_run() { docker --context "$context" run "$@"; }
else
  docker_run() { docker run "$@"; }
fi

status=0
docker_run --rm --init --security-opt seccomp=unconfined \
  -v "$tree:/tree" -v "$work:/tree/.work" -v "$out:/out" -v "$usr:/tree/.work/home/usr:ro" \
  -w /tree -e TMPDIR=/tmp -e X1_ROOT=/tree -e OUT=/out \
  -e HEAD="$head" -e STAGED="$staged" -e PIN="$pin" -e TARGET="$target" -e VERIFY="$verify_script" \
  "$image" sh /tree/.work/run-grade.sh || status=$?

echo "tree: $tree ($staged)"
echo "subject: $head"
echo "outputs: $out"
if [ -s "$out/grade-report.json" ]; then
  report_digest=$(sha256 "$out/grade-report.json") || exit 1
  echo "grade report sha256: $report_digest"
  jaq_bin=$(command -v jaq || true)
  [ -n "$jaq_bin" ] || jaq_bin="${HOME}/.local/bin/jaq"
  if [ -x "$jaq_bin" ]; then
    "$jaq_bin" -r '"evaluator=\(.evaluator) corpus=\(.corpus) cases=\(.cases|length) native=\([.cases[]|select(.outcome=="native")]|length)"' "$out/grade-report.json"
  fi
else
  echo "no grade report"
fi
[ ! -s "$out/grade.err" ] || { echo "--- grade.err"; tail -n 40 "$out/grade.err"; }
exit "$status"
