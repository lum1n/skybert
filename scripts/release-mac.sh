#!/usr/bin/env bash
# Phase 4: builds, signs and notarizes the Mac app as an installer package, build/Skybert.pkg.
#
#   INSTALLER_IDENTITY  "Developer ID Installer: ..." certificate name
#   NOTARY_PROFILE      a profile saved with `xcrun notarytool store-credentials`
# The app itself is signed with the Developer ID Application certificate of SKYBERT_TEAM.
set -euo pipefail
cd "$(dirname "$0")/.."
: "${INSTALLER_IDENTITY:?}" "${NOTARY_PROFILE:?}"
./scripts/bootstrap-mac.sh
xcodebuild archive -project Skybert.xcodeproj -scheme SkybertHost -configuration Release \
  -destination 'generic/platform=macOS' -archivePath build/SkybertHost.xcarchive

WORK="$(mktemp -d)"
cat >"$WORK/export.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict><key>method</key><string>developer-id</string></dict></plist>
PLIST
xcodebuild -exportArchive -archivePath build/SkybertHost.xcarchive -exportPath "$WORK/root/Applications" \
  -exportOptionsPlist "$WORK/export.plist"
find "$WORK/root/Applications" -mindepth 1 -maxdepth 1 ! -name '*.app' -exec mv {} "$WORK/" \;

mkdir "$WORK/scripts"
cat >"$WORK/scripts/postinstall" <<'POST'
#!/bin/bash
exec /bin/bash "$3/Applications/SkybertHost.app/Contents/Resources/install.sh"
POST
chmod +x "$WORK/scripts/postinstall"
# Without this, the installer may "update" a copy of the app somewhere else.
pkgbuild --analyze --root "$WORK/root" "$WORK/components.plist"
/usr/libexec/PlistBuddy -c 'Set :0:BundleIsRelocatable false' "$WORK/components.plist"
pkgbuild --root "$WORK/root" --component-plist "$WORK/components.plist" --scripts "$WORK/scripts" \
  --identifier dev.skybert.installer --version "$(sed -n 's/.*MARKETING_VERSION: "\(.*\)"/\1/p' project.yml)" \
  --install-location / --sign "$INSTALLER_IDENTITY" build/Skybert.pkg
xcrun notarytool submit build/Skybert.pkg --keychain-profile "$NOTARY_PROFILE" --wait
xcrun stapler staple build/Skybert.pkg
echo "build/Skybert.pkg"
