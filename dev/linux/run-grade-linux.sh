#!/bin/sh
##! Run the Linux-adapted 100-case prior grade in the ctrs Linux aarch64 container.
##!
##! Usage: dev/linux/run-grade-linux.sh [--stage DIR] [--out DIR] [--fx PATH] [--usr PATH]
##!                                     [--context CTX] [--image IMAGE] [--no-build]
##!
##! Stages `git archive HEAD` into .work/tmp/linux-prior-grade/aarch64-linux-musl/tree with a
##! private .work carrying the pinned XSH runtime (release-12ec751eb aarch64-linux-musl), the
##! static Linux FX oracle (sha256 264d3149...), nodejs, procps, strace, gcc and the sandbox
##! helper compiled by dev/linux/build-sandbox.sh, then runs dev/linux/grade-linux.xsh through
##! dev/linux/verify-linux.xsh. The container needs `--security-opt seccomp=unconfined` so the
##! sandbox helper can create unprivileged user and mount namespaces.
set -eu
unset CDPATH

root=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
stage=
out=
fx=
usr="${HOME}/repos/usr"
context="${DOCKER_CONTEXT:-ctrs}"
image=alpine:3

usage() {
  sed -n '2,13s/^##! \{0,1\}//p' "$0"
}

while [ $# -gt 0 ]; do
  case "$1" in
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

pin=12ec751eb459b63b7dc98f3336f4f07507a530ba
target=aarch64-linux-musl
fx_sha=264d3149fb27f51eda8274bcca3e8280b6803f36d9abae4a431930da4f8fe8cd
xsh_asset="$root/.work/tmp/xsh-release-$pin-$target"

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    digest=$(sha256sum "$1") || return 1
  else
    digest=$(shasum -a 256 "$1") || return 1
  fi
  printf '%s\n' "${digest%% *}"
}

[ -f "$xsh_asset" ] || { echo "missing pinned runtime asset: $xsh_asset" >&2; exit 1; }
if [ -z "$fx" ]; then
  for candidate in "$root/.work/tmp/linux-x5/grade/work/home/.local/bin/fx" "$root/.work/tmp/linux-x5/fx-linux/bin/fx"; do
    if [ -f "$candidate" ]; then fx=$candidate; break; fi
  done
fi
[ -n "$fx" ] && [ -f "$fx" ] || { echo "missing Linux FX oracle binary: pass --fx PATH" >&2; exit 1; }
fx_digest=$(sha256 "$fx") || exit 1
if [ "$fx_digest" != "$fx_sha" ]; then
  echo "Linux FX oracle digest mismatch: $fx" >&2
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
: "${X1_ROOT:?}" "${OUT:?}" "${HEAD:?}" "${STAGED:?}" "${PIN:?}" "${TARGET:?}"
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
ln -sf "$(command -v node)" "$work/home/.local/bin/node"
helper=$(sh "$root/dev/linux/build-sandbox.sh") || {
  echo "sandbox helper build failed" >&2
  exit 1
}
echo "sandbox helper: $helper"
cd "$root"
# STAGED is the committed staged tree subject; HEAD is the source revision recorded in the report.
"$work/tmp/xsh/target/debug/xsh" "$root/dev/linux/verify-linux.xsh" -- "$root" "$HEAD" "" > "$OUT/grade-report.json" 2> "$OUT/grade.err"
rc=$?
if [ "$rc" = 0 ]; then
  echo "grade-linux: ok"
else
  echo "grade-linux: FAILED ($rc)"
fi
exit "$rc"
SCRIPT
chmod 755 "$work/run-grade.sh"

status=0
docker --context "$context" run --rm --init --security-opt seccomp=unconfined \
  -v "$tree:/tree" -v "$work:/tree/.work" -v "$out:/out" -v "$usr:/tree/.work/home/usr:ro" \
  -w /tree -e TMPDIR=/tmp -e X1_ROOT=/tree -e OUT=/out \
  -e HEAD="$head" -e STAGED="$staged" -e PIN="$pin" -e TARGET="$target" \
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
