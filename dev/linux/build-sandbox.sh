#!/bin/sh
##! Build the Linux sandbox-exec replacement used by the Linux evaluator variant.
##!
##! Usage: dev/linux/build-sandbox.sh [OUTPUT]
##!
##! Compiles dev/linux/sandbox-exec-linux.c into .work/tmp/sandbox-exec-linux by default.
##! Needs a Linux C compiler with musl headers and Linux kernel headers (alpine: gcc musl-dev linux-headers).
set -eu

here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
root=$(CDPATH= cd -- "$here/../.." && pwd -P)
out=${1:-$root/.work/tmp/sandbox-exec-linux}
mkdir -p "$(dirname -- "$out")"
cc=${CC:-cc}
"$cc" -O2 -Wall -Wextra -o "$out.tmp" "$here/sandbox-exec-linux.c"
chmod 755 "$out.tmp"
mv "$out.tmp" "$out"
printf '%s\n' "$out"
