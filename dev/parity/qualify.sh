#!/bin/sh
# One unattended command: qualify a packaged XFX release archive from a fresh
# scratch install under the repo's .work/tmp. Passes its arguments through to
# dev/parity/qualify.ts; see docs/xfx2-packaged-qualification.md. Example:
#   dev/parity/qualify.sh --archive out/xfx-darwin-arm64.tar.xz \
#     --reference tests/fx-parity --fx ~/.local/bin/fx
set -eu
root=$(CDPATH='' cd -- "$(dirname -- "$0")/../.." && pwd)
bun=${BUN:-}
if [ -z "$bun" ]; then
  if command -v bun >/dev/null 2>&1; then bun=$(command -v bun); else bun="${HOME}/.local/bin/bun"; fi
fi
exec "$bun" "$root/dev/parity/qualify.ts" "$@"
