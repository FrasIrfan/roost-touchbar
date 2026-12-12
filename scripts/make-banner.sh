#!/bin/bash
# Draws the README banner (docs/images/banner.png, 2560 x 920) from scripts/make-banner.html.
# Needs Google Chrome, and a connection for the Inter font. Run: scripts/make-banner.sh [output.png]
set -euo pipefail
cd "$(dirname "$0")/.."
out="${1:-docs/images/banner.png}"
profile="$(mktemp -d)"
trap 'rm -rf "$profile"' EXIT
"/Applications/Google Chrome.app/Contents/MacOS/Google Chrome" --headless=new --user-data-dir="$profile" --no-first-run \
  --hide-scrollbars --allow-file-access-from-files --force-device-scale-factor=2 --window-size=1280,460 \
  --default-background-color=00000000 --virtual-time-budget=6000 \
  --screenshot="$(cd "$(dirname "$out")" && pwd)/$(basename "$out")" "file://$PWD/scripts/make-banner.html" 2>/dev/null
echo "Drew $out"
