#!/bin/sh
##! X5 native Linux qualification: stage HEAD, then run the check, the test suite and the frozen
##! X4/X6 closing sets on Linux (optionally attempting the frozen prior 100-case grade).
##!
##! Usage: dev/linux-qual.sh [--target TARGET] [--stage DIR] [--out DIR] [--grade] [--fx PATH] [--usr PATH]
##!
##! TARGET is an XSH Linux release target: aarch64-linux-musl (default) or x86_64-linux-musl. The pinned
##! xsh/xsht assets (release-<pin>-TARGET) must be in .work/tmp (or ASSET_DIR); the run stages a private
##! .work with them at the paths dev/modules.xsh and dev/closing.xsh expect, so the shared .work/tmp
##! binaries used by macOS runs are not overwritten. On a matching Linux host the staged binaries run
##! directly (needs bash, git, tar); otherwise the run uses alpine:3 through Docker (DOCKER_CONTEXT,
##! default ctrs). The staged tree is `git archive HEAD`; nothing in the checkout is modified.
##!
##! --grade additionally stages a Linux FX oracle binary (--fx PATH), the usr repository (--usr PATH,
##! default ~/repos/usr) and node, then runs the frozen dev/grade.xsh. The frozen evaluator is
##! Darwin-only (macOS FX/node digests, /usr/bin/sandbox-exec, in-container docker --context ctrs), so
##! on Linux the step records that failure unchanged; the Linux prior grade is
##! dev/linux/run-grade-linux.sh (aarch64: dev/linux/grade-linux.xsh, x86_64:
##! dev/linux/grade-linux-x64.xsh). No frozen evaluator file is edited here.

set -eu

root=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd -P)
target=aarch64-linux-musl
stage=
out=
grade=0
fx=
usr="${HOME}/repos/usr"
context="${DOCKER_CONTEXT:-ctrs}"
asset_dir="${ASSET_DIR:-$root/.work/tmp}"

usage() {
  sed -n '2,19s/^##! \{0,1\}//p' "$0"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --target|-t) [ $# -ge 2 ] || { echo "$1 needs a value" >&2; exit 2; }; target=$2; shift 2 ;;
    --stage) [ $# -ge 2 ] || { echo "$1 needs a value" >&2; exit 2; }; stage=$2; shift 2 ;;
    --out|-o) [ $# -ge 2 ] || { echo "$1 needs a value" >&2; exit 2; }; out=$2; shift 2 ;;
    --grade) grade=1; shift ;;
    --fx) [ $# -ge 2 ] || { echo "$1 needs a value" >&2; exit 2; }; fx=$2; shift 2 ;;
    --usr) [ $# -ge 2 ] || { echo "$1 needs a value" >&2; exit 2; }; usr=$2; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "unknown argument: $1" >&2; usage >&2; exit 2 ;;
  esac
done

case "$target" in
  aarch64-linux-musl) lock_target=aarch64-unknown-linux-musl ;;
  x86_64-linux-musl) lock_target=x86_64-unknown-linux-musl ;;
  *) echo "unsupported target: $target (use aarch64-linux-musl or x86_64-linux-musl)" >&2; exit 2 ;;
esac

lock="$root/bootstrap/buildlib-tasks.lock"
pin=$(awk '$1 == "runtime" { print $2 }' "$lock")
expected_xsh=$(awk -v t="$lock_target" '$1 == t { print $4 }' "$lock")
if [ -z "$pin" ] || [ -z "$expected_xsh" ]; then
  echo "cannot read runtime pin for $lock_target from $lock" >&2
  exit 1
fi

sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{ print $1 }'
  else
    shasum -a 256 "$1" | awk '{ print $1 }'
  fi
}

xsh_asset="$asset_dir/xsh-release-$pin-$target"
xsht_asset="$asset_dir/xsht-release-$pin-$target"
if [ ! -f "$xsh_asset" ]; then
  echo "missing pinned runtime asset: $xsh_asset" >&2
  exit 1
fi
if [ ! -f "$xsht_asset" ]; then
  echo "missing pinned xsht asset: $xsht_asset" >&2
  exit 1
fi
if [ "$(sha256 "$xsh_asset")" != "$expected_xsh" ]; then
  echo "runtime asset digest mismatch: $xsh_asset" >&2
  exit 1
fi
if [ -f "$xsht_asset.sha256" ]; then
  expected_xsht=$(awk '{ print $1 }' "$xsht_asset.sha256")
  if [ "$(sha256 "$xsht_asset")" != "$expected_xsht" ]; then
    echo "xsht asset digest mismatch: $xsht_asset" >&2
    exit 1
  fi
fi
if [ "$grade" = 1 ]; then
  if [ -z "$fx" ] || [ ! -f "$fx" ]; then
    echo "--grade needs a Linux FX oracle binary: --fx PATH" >&2
    exit 2
  fi
  if [ ! -d "$usr/.git" ]; then
    echo "--usr must be a git repository with the pinned usr revisions: $usr" >&2
    exit 2
  fi
fi

absolute() {
  case "$1" in
    /*) printf '%s\n' "$1" ;;
    *) printf '%s\n' "$(pwd -P)/$1" ;;
  esac
}
[ -z "$fx" ] || fx=$(absolute "$fx")
usr=$(absolute "$usr")
asset_dir=$(absolute "$asset_dir")
head=$(git -C "$root" rev-parse HEAD)
: "${stage:=$root/.work/tmp/linux-qual/$target}"
stage=$(absolute "$stage")
[ -n "$out" ] || out="$stage/out"
out=$(absolute "$out")
tree="$stage/tree"
work="$stage/work"

rm -rf "$tree" "$work"
mkdir -p "$tree" "$work/tmp/xsh/target/debug" "$out"
git -C "$root" archive --format=tar "$head" | tar -xf - -C "$tree"
(
  cd "$tree"
  git init -q
  git add -A
  git -c user.name=linux-qual -c user.email=linux-qual@invalid commit -q -m "staged $head"
)

cp "$xsh_asset" "$work/tmp/xsh-release-$pin-$target"
cp "$xsh_asset" "$work/tmp/xsh/target/debug/xsh"
cp "$xsht_asset" "$work/tmp/xsh/target/debug/xsht"
chmod 755 "$work/tmp/xsh-release-$pin-$target" "$work/tmp/xsh/target/debug/xsh" "$work/tmp/xsh/target/debug/xsht"
if [ -d "$asset_dir/xsh/stdlib" ]; then
  cp -R "$asset_dir/xsh/stdlib" "$work/tmp/xsh/stdlib"
fi

cat > "$work/run.sh" <<'SCRIPT'
#!/bin/sh
set -u
: "${X1_ROOT:?}" "${OUT:?}" "${PIN:?}" "${TARGET:?}" "${HEAD:?}"
root=$X1_ROOT
work=$root/.work
xsh_asset="$work/tmp/xsh-release-$PIN-$TARGET"
xsh="$work/tmp/xsh/target/debug/xsh"
xsht="$work/tmp/xsh/target/debug/xsht"
export XSH_PREPARED_CACHE=off
export TMPDIR="$work/tmp"
export X1_ROOT="$root"
modules=$("$xsh_asset" "$root/dev/modules.xsh" -- "$root" "$root/conformance/x3/xmcp-modules.zip" "$xsh_asset" "$work/tmp/x3-modules-cache") || {
  echo "modules: FAILED"
  exit 1
}
export XSH_MODULE_PATH="$modules"
cd "$root"
failed=0
step() {
  name=$1
  shift
  if "$@" > "$OUT/$name.log" 2>&1; then
    echo "$name: ok"
  else
    status=$?
    echo "$name: FAILED ($status)"
    failed=1
  fi
  return 0
}
echo "modules: $modules"
step check "$xsht" check src tests dev
step suite "$xsht" test --jobs 4
for milestone in x4 x6; do
  if "$xsh" "$root/dev/closing.xsh" -- "$milestone" "$root" "$HEAD" "" tests-only > "$OUT/$milestone-report.json" 2> "$OUT/$milestone-report.err"; then
    echo "closing $milestone: ok"
  else
    status=$?
    echo "closing $milestone: FAILED ($status)"
    failed=1
  fi
done
exit "$failed"
SCRIPT
chmod 755 "$work/run.sh"

if [ "$grade" = 1 ]; then
  mkdir -p "$work/fx" "$work/home/.local/bin"
  cp "$fx" "$work/fx/fx"
  chmod 755 "$work/fx/fx"
  cat > "$work/grade.sh" <<'SCRIPT'
#!/bin/sh
set -u
: "${X1_ROOT:?}" "${OUT:?}" "${PIN:?}" "${TARGET:?}" "${HEAD:?}"
root=$X1_ROOT
work=$root/.work
if ! command -v node >/dev/null 2>&1; then
  echo "grade needs node on PATH (alpine: apk add --no-cache nodejs)" >&2
  exit 1
fi
mkdir -p "$work/home/.local/bin" "$work/wt/fx/zig-out/bin"
cp "$work/fx/fx" "$work/wt/fx/zig-out/bin/fx"
cp "$work/fx/fx" "$work/home/.local/bin/fx"
chmod 755 "$work/wt/fx/zig-out/bin/fx" "$work/home/.local/bin/fx"
ln -sf "$(command -v node)" "$work/home/.local/bin/node"
export XSH_PREPARED_CACHE=off
export TMPDIR="$work/tmp"
export X1_ROOT="$root"
cd "$root"
if HOME="$work/home" "$work/tmp/xsh/target/debug/xsh" "$root/dev/grade.xsh" -- "$root" "$HEAD" "" > "$OUT/grade-report.json" 2> "$OUT/grade.err"; then
  echo "grade: ok"
else
  status=$?
  echo "grade: FAILED ($status)"
  exit 1
fi
SCRIPT
  chmod 755 "$work/grade.sh"
fi

host_os=$(uname -s)
host_arch=$(uname -m)
native=0
case "$target:$host_os:$host_arch" in
  aarch64-linux-musl:Linux:aarch64|aarch64-linux-musl:Linux:arm64) native=1 ;;
  x86_64-linux-musl:Linux:x86_64) native=1 ;;
esac

status=0
if [ "$native" = 1 ]; then
  for tool in bash git tar; do
    command -v "$tool" >/dev/null 2>&1 || { echo "native Linux run needs $tool on PATH" >&2; exit 1; }
  done
  ln -sfn "$work" "$tree/.work"
  X1_ROOT="$tree" OUT="$out" PIN="$pin" TARGET="$target" HEAD="$head" sh "$work/run.sh" || status=1
  if [ "$grade" = 1 ]; then
    ln -sfn "$usr" "$work/home/usr"
    X1_ROOT="$tree" OUT="$out" PIN="$pin" TARGET="$target" HEAD="$head" sh "$work/grade.sh" || status=1
  fi
else
  command -v docker >/dev/null 2>&1 || { echo "no matching Linux host and docker is unavailable" >&2; exit 1; }
  if [ "$grade" = 1 ]; then
    docker --context "$context" run --rm --init \
      -v "$tree:/tree" -v "$work:/tree/.work" -v "$out:/out" -v "$usr:/tree/.work/home/usr:ro" \
      -w /tree -e TMPDIR=/tree/.work/tmp -e X1_ROOT=/tree -e OUT=/out \
      -e PIN="$pin" -e TARGET="$target" -e HEAD="$head" alpine:3 \
      sh -c 'apk add --no-cache bash git nodejs >/dev/null 2>&1
sh /tree/.work/run.sh; rc=$?
sh /tree/.work/grade.sh || rc=1
exit $rc' || status=1
  else
    docker --context "$context" run --rm --init \
      -v "$tree:/tree" -v "$work:/tree/.work" -v "$out:/out" \
      -w /tree -e TMPDIR=/tree/.work/tmp -e X1_ROOT=/tree -e OUT=/out \
      -e PIN="$pin" -e TARGET="$target" -e HEAD="$head" alpine:3 \
      sh -c 'apk add --no-cache bash git >/dev/null 2>&1
exec sh /tree/.work/run.sh' || status=1
  fi
fi

echo "tree: $tree ($head)"
echo "outputs: $out"
for milestone in x4 x6; do
  report="$out/$milestone-report.json"
  [ -s "$report" ] || continue
  echo "$milestone report sha256: $(sha256 "$report")"
  jaq_bin=$(command -v jaq || true)
  [ -n "$jaq_bin" ] || jaq_bin="${HOME}/.local/bin/jaq"
  if [ -x "$jaq_bin" ]; then
    "$jaq_bin" -r '"\(.milestone): subject=\(.subject) evaluator=\(.evaluator) corpus=\(.corpus) closing=\(.closing.native)/\(.closing.cases) test_status=\(.closing.test_status)"' "$report"
  fi
done
[ ! -f "$out/suite.log" ] || tail -n 1 "$out/suite.log"
exit "$status"
