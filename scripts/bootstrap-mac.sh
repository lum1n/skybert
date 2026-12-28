#!/usr/bin/env bash
# Generates Skybert.xcodeproj, building wired first if the release in Wired/VERSION
# hasn't been built. WIRED_SRC builds that checkout every time.
set -euo pipefail
cd "$(dirname "$0")/.."
command -v xcodegen >/dev/null || { echo "xcodegen required: brew install xcodegen" >&2; exit 1; }
if [[ -n "${WIRED_SRC:-}" || ! -d Wired/WiredFFI.xcframework ]] ||
  ! cmp -s Wired/VERSION Wired/lib/version; then
  ./scripts/build-wired.sh
fi
xcodegen generate
