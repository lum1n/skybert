#!/usr/bin/env bash
# Generates Skybert.xcodeproj, building wired first if that hasn't been done.
set -euo pipefail
cd "$(dirname "$0")/.."
command -v xcodegen >/dev/null || { echo "xcodegen required: brew install xcodegen" >&2; exit 1; }
[[ -d Wired/WiredFFI.xcframework ]] || ./scripts/build-wired.sh
xcodegen generate
