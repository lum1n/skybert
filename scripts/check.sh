#!/usr/bin/env bash
# Everything that can be checked without Xcode: the tests that run on Linux, and compiling and
# linking every macOS and iOS target. Needs scripts/build-wired.sh to have run, and xtool's
# Darwin SDK. The parts run at the same time, each with its own build directory; logs end up in
# .build/check.
set -uo pipefail
cd "$(dirname "$0")/.."
SDKS="${SWIFT_SDKS_PATH:-$HOME/.config/swiftpm/swift-sdks}"
mkdir -p .build/check

kit() { swift test --package-path SkybertKit; }
end_to_end() { SKYBERT_WIRED_HOST=1 swift test --scratch-path .build/host; }
apple() { swift build --build-system native --disable-get-task-allow-entitlement --swift-sdks-path "$SDKS" --swift-sdk "$1" --scratch-path ".build/$1" --product "$2"; }
macos() { for p in skybertd skybert-agent SkybertHost; do apple arm64-apple-macosx "$p" || return 1; done; }
ios() { apple arm64-apple-ios Skybert; }

PARTS=(${@:-kit end_to_end macos ios})
PIDS=()
for part in "${PARTS[@]}"; do "$part" >".build/check/$part.log" 2>&1 & PIDS+=($!); done
FAILED=0
for i in "${!PARTS[@]}"; do
  if wait "${PIDS[$i]}"; then
    echo "ok      ${PARTS[$i]}"
  else
    FAILED=1
    echo "FAILED  ${PARTS[$i]}"
    grep -E 'error:|✘' ".build/check/${PARTS[$i]}.log" | sort -u | cut -c1-300 | head -40
  fi
done
exit $FAILED
