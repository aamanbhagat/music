#!/bin/bash
# Launch a built Cadence.app, check that it stays up, and optionally save a
# picture of the screen.
#
#   scripts/smoke-test-mac.sh path/to/Cadence.app [screenshot.png]
set -euo pipefail

APP="${1:?usage: smoke-test-mac.sh path/to/Cadence.app [screenshot.png]}"
SHOT="${2:-}"
BIN="$APP/Contents/MacOS/Cadence"
[[ -x "$BIN" ]] || { echo "no executable at $BIN" >&2; exit 1; }

LOG="$(mktemp)"
"$BIN" >"$LOG" 2>&1 &
PID=$!
trap 'kill "$PID" 2>/dev/null || true; rm -f "$LOG"' EXIT

# Long enough to open the library and draw the first window.
sleep 15
if ! kill -0 "$PID" 2>/dev/null; then
  echo "Cadence exited during launch. Its output:" >&2
  cat "$LOG" >&2
  exit 1
fi
echo "Cadence is still running after 15 seconds."

if [[ -n "$SHOT" ]]; then
  mkdir -p "$(dirname "$SHOT")"
  screencapture -x "$SHOT" && echo "Screenshot: $SHOT" || echo "screenshot not available here"
fi
