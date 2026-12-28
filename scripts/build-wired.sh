#!/usr/bin/env bash
# Builds wired (https://github.com/lum1n/wired) for the apps and packages it into
# Wired/, a local Swift package: the generated bindings plus WiredFFI.xcframework.
# Wired/VERSION names the release. Every node in a network must speak the same wired
# protocol, so change it together with the other nodes.
#
# macOS: runs wired's own bindings/swift/scripts/xcframework.sh (iOS, simulator, macOS).
# Linux: cross-compiles arm64 iOS and macOS slices with clang and the Darwin SDK that
#        `xtool sdk install` sets up, and builds the host library for `swift test`.
#
#   WIRED_SRC        build this wired checkout, as it is, instead of the release in Wired/VERSION
#   WIRED_REPO       where to fetch that release (default: https://github.com/lum1n/wired)
#   WIRED_PLATFORMS  Linux only: "host ios macos" (default), or some of them
#   XTOOL_SDK        Linux only: Darwin SDK (default: ~/.config/xtool/darwin.xtoolsdk)
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
KIT="$ROOT/Wired"
FW="$KIT/WiredFFI.xcframework"
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:$PATH"

# Build from a copy, so nothing is written to the wired checkout. target/ stays between builds.
SRC="$ROOT/.build-wired/src"
SWIFT="$SRC/bindings/swift"
mkdir -p "$SRC"
if [[ -n "${WIRED_SRC:-}" ]]; then
  VERSION="$(cd "$WIRED_SRC" && pwd)"
  rsync -a --delete --exclude .git --exclude /target --exclude .build --exclude node_modules \
    --exclude /bindings/swift/lib --exclude /bindings/go/lib "$VERSION/" "$SRC/"
else
  VERSION="$(<"$KIT/VERSION")"
  git -C "$SRC" init -q
  git -C "$SRC" fetch -q --depth 1 "${WIRED_REPO:-https://github.com/lum1n/wired}" "refs/tags/$VERSION"
  git -C "$SRC" checkout -q --force --detach FETCH_HEAD
  git -C "$SRC" clean -fdq
fi
# Skybert puts this release on the servers it sets up, which must speak the same protocol.
SERVER="$(sed -n 's/.*wiredVersion = "\(.*\)"/\1/p' "$ROOT/SkybertKit/Sources/SkybertKit/ServerScript.swift")"
grep -q "^version = \"$SERVER\"" "$SRC/Cargo.toml" || {
  echo "wired $VERSION isn't $SERVER, which servers get. Update the version and checksums in ServerScript.swift." >&2
  exit 1
}
echo "building wired $VERSION"
mkdir -p "$KIT/lib" "$KIT/Sources/Wired" "$KIT/Sources/WiredHostFFI/include"
rm -f "$KIT/lib/version" # what the xcframework was built from; written once it is there
cp "$SWIFT/Sources/Wired/"*.swift "$KIT/Sources/Wired/"

if [[ "$(uname)" == "Darwin" ]]; then
  "$SWIFT/scripts/xcframework.sh"
  rm -rf "$FW"
  cp -R "$SWIFT/WiredFFI.xcframework" "$FW"
  echo "$VERSION" >"$KIT/lib/version"
  echo "wired -> $FW"
  exit 0
fi

XTOOL_SDK="${XTOOL_SDK:-$HOME/.config/xtool/darwin.xtoolsdk}"
PLATFORMS_DIR="$XTOOL_SDK/Xcode.app/Contents/Developer/Platforms"
read -ra PLATFORMS <<<"${WIRED_PLATFORMS:-host ios macos}"
export CARGO_TARGET_DIR="$ROOT/.build-wired/target"

build_slice() {
  local platform=$1 target=$2 sdk=$3 min=$4 var under
  [[ -d "$sdk" ]] || { echo "SDK not found at $sdk (run xtool sdk install)" >&2; exit 1; }
  rustup target add "$target" >/dev/null 2>&1 || true
  var=$(echo "$target" | tr '[:lower:]-' '[:upper:]_')
  under=${target//-/_}
  (
    # A target directory each, so the slices can build at the same time.
    export SDKROOT="$sdk" CARGO_TARGET_DIR="$ROOT/.build-wired/$platform"
    if [[ $platform == ios ]]; then export IPHONEOS_DEPLOYMENT_TARGET=$min; else export MACOSX_DEPLOYMENT_TARGET=$min; fi
    export "CC_$under=clang" "AR_$under=llvm-ar"
    export "CFLAGS_$under=--target=arm64-apple-$platform$min -isysroot $sdk"
    export "CARGO_TARGET_${var}_LINKER=clang"
    export "CARGO_TARGET_${var}_RUSTFLAGS=-C link-arg=--target=arm64-apple-$platform$min -C link-arg=-fuse-ld=$XTOOL_SDK/toolset/bin/ld64.lld -C link-arg=-isysroot -C link-arg=$sdk -C link-arg=-Wl,-arch,arm64 -C link-arg=-Wl,-platform_version,$platform,$min,27.0"
    # The linker flags are for dependencies that are dylibs themselves.
    cargo rustc --manifest-path "$SRC/Cargo.toml" -p wired-swift --release --lib \
      --target "$target" --crate-type staticlib
  )
}

LIBRARIES=""
PIDS=()
SLICES=()
STAGE="$(mktemp -d)"
trap 'rm -rf "$STAGE"' EXIT
for platform in "${PLATFORMS[@]}"; do
  case "$platform" in
    host)
      cargo rustc --manifest-path "$SRC/Cargo.toml" -p wired-swift --release --lib --crate-type staticlib
      mkdir -p "$KIT/lib"
      cp "$CARGO_TARGET_DIR/release/libwired_swift.a" "$KIT/lib/"
      cp "$SWIFT/Sources/WiredFFI/include/"* "$KIT/Sources/WiredHostFFI/include/"
      cp "$SWIFT/Sources/WiredFFI/shim.c" "$KIT/Sources/WiredHostFFI/"
      continue ;;
    ios)   target=aarch64-apple-ios;    sdk="$PLATFORMS_DIR/iPhoneOS.platform/Developer/SDKs/iPhoneOS.sdk"; min=17.0 ;;
    macos) target=aarch64-apple-darwin; sdk="$PLATFORMS_DIR/MacOSX.platform/Developer/SDKs/MacOSX.sdk"; min=14.0 ;;
    *) echo "unknown platform $platform" >&2; exit 1 ;;
  esac
  build_slice "$platform" "$target" "$sdk" "$min" &
  PIDS+=($!)
  mkdir -p "$STAGE/$platform-arm64"
  SLICES+=("$ROOT/.build-wired/$platform/$target/release/libwired_swift.a:$STAGE/$platform-arm64/")
  cp -R "$SWIFT/Sources/WiredFFI/include" "$STAGE/$platform-arm64/Headers"
  LIBRARIES+="
    <dict>
      <key>BinaryPath</key><string>libwired_swift.a</string>
      <key>HeadersPath</key><string>Headers</string>
      <key>LibraryIdentifier</key><string>$platform-arm64</string>
      <key>LibraryPath</key><string>libwired_swift.a</string>
      <key>SupportedArchitectures</key><array><string>arm64</string></array>
      <key>SupportedPlatform</key><string>$platform</string>
    </dict>"
done
[[ -n "$LIBRARIES" ]] || exit 0
for pid in "${PIDS[@]}"; do wait "$pid"; done
for slice in "${SLICES[@]}"; do cp "${slice%%:*}" "${slice#*:}"; done
cat >"$STAGE/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>AvailableLibraries</key>
  <array>$LIBRARIES
  </array>
  <key>CFBundlePackageType</key><string>XFWK</string>
  <key>XCFrameworkFormatVersion</key><string>1.0</string>
</dict>
</plist>
PLIST
rm -rf "$FW"
mkdir -p "$FW"
cp -R "$STAGE/." "$FW/"
echo "$VERSION" >"$KIT/lib/version"
echo "wired -> $FW (${PLATFORMS[*]})"
