#!/bin/sh
# Stage one isolated live-qualification namespace for the pinned XFX archive.
# Usage: prepare.sh USR_CHECKOUT NAMESPACE ARCHIVE   (PIN_FILE overrides the usr pin file)
set -eu
SRC=${1:?usr checkout}
NS=${2:?namespace}
ARCHIVE=${3:?xfx archive for this host}
HOME_DIR="$NS/home"
case "$(uname -s)-$(uname -m)" in
  Darwin-arm64) asset=darwin-arm64 ;;
  Linux-aarch64|Linux-arm64) asset=linux-arm64 ;;
  Linux-x86_64) asset=linux-x64 ;;
  *) printf 'prepare: unsupported host %s %s\n' "$(uname -s)" "$(uname -m)" >&2; exit 2 ;;
esac
PIN_FILE=${PIN_FILE:-$SRC/tools/sync/xfx.pin.json}
# shellcheck disable=SC2016 # jaq program, not shell
PIN_DIGEST=$(jaq -r --arg asset "$asset" '.assets[$asset].sha256' "$PIN_FILE")
[ "$PIN_DIGEST" != "null" ] || { printf 'prepare: pin has no %s asset\n' "$asset" >&2; exit 2; }
ARCHIVE_DIGEST=$(shasum -a 256 "$ARCHIVE" | cut -d' ' -f1)
[ "$PIN_DIGEST" = "$ARCHIVE_DIGEST" ] || { printf 'prepare: archive %s does not match the pin (%s)\n' "$ARCHIVE_DIGEST" "$PIN_DIGEST" >&2; exit 2; }
DIGEST=$PIN_DIGEST
mkdir -p "$NS/tmp" "$NS/input" "$HOME_DIR/.local/bin" "$HOME_DIR/.local/share/buildlib/cache/xfx/$DIGEST" \
  "$HOME_DIR/.local/state/xfx" "$HOME_DIR/.local/state/xd" "$HOME_DIR/.cache" "$HOME_DIR/.opencode/bin"
chmod 700 "$HOME_DIR" "$HOME_DIR/.local" 2>/dev/null || true
tar -xJf "$ARCHIVE" -C "$HOME_DIR/.local/share/buildlib/cache/xfx/$DIGEST"
chmod 755 "$HOME_DIR/.local/share/buildlib/cache/xfx/$DIGEST/xfx" "$HOME_DIR/.local/share/buildlib/cache/xfx/$DIGEST/bin/xsh"
printf '#!/bin/sh\nexec '\''%s/xfx'\'' "$@"\n' "$HOME_DIR/.local/share/buildlib/cache/xfx/$DIGEST" > "$HOME_DIR/.local/bin/xfx"
chmod 755 "$HOME_DIR/.local/bin/xfx"
printf '#!/bin/sh\nexec '\''%s/.opencode/bin/opencode'\'' "$@"\n' "$HOME" > "$HOME_DIR/.opencode/bin/opencode"
chmod 755 "$HOME_DIR/.opencode/bin/opencode"
printf '#!/bin/sh\nexec '\''%s/.local/bin/opencode'\'' "$@"\n' "$HOME" > "$HOME_DIR/.local/bin/opencode"
chmod 755 "$HOME_DIR/.local/bin/opencode"
echo "prepared $NS digest=$DIGEST"
