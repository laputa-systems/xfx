#!/bin/sh
# One unattended command: compare the real XFX TUI with the frozen FX capture.
# Exits non-zero on any difference, missing case, timeout or undetected
# negative control. See docs/xfx2-parity-compare.md. Arguments pass through to
# compare.ts, e.g. --reference tests/fx-parity-linux-x86_64 --fx /path/to/fx-linux.
set -eu
root=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
bun=${BUN:-}
if [ -z "$bun" ]; then
  if command -v bun >/dev/null 2>&1; then bun=$(command -v bun); else bun="${HOME}/.local/bin/bun"; fi
fi
exec "$bun" "$root/dev/parity/compare.ts" --check "$@"
