#!/bin/bash
# Builds the Mac app (Mac Catalyst) for direct download: Developer ID signed,
# notarized and stapled, as a .dmg and a .zip in $OUT.
#
#   VERSION=1.0.1 scripts/release-mac.sh
#
# Signing is Xcode's automatic (cloud) signing, so no certificate has to be
# exported: on a Mac with the team's account in Xcode it just works; on CI it
# authenticates with an App Store Connect API key, which also notarizes:
#   ASC_KEY_PATH  path to AuthKey_XXXX.p8 (Admin role, for Developer ID cloud signing)
#   ASC_KEY_ID    its key ID
#   ASC_ISSUER_ID the team's issuer ID
# Without a key it still builds and signs, and skips notarization.
set -euo pipefail
cd "$(dirname "$0")/.."

VERSION=${VERSION:-$(sed -n 's/^ *MARKETING_VERSION: "\(.*\)"/\1/p' project.yml | head -1)}
BUILD=${BUILD_NUMBER:-$(date -u +%Y%m%d%H%M)}
OUT=${OUT:-build/mac-release}
TEAM=HTS38ZPRVH

rm -rf "${OUT:?}"
mkdir -p "$OUT"

AUTH=()
if [[ -n "${ASC_KEY_PATH:-}" ]]; then
  AUTH=(-authenticationKeyPath "$ASC_KEY_PATH" -authenticationKeyID "$ASC_KEY_ID"
        -authenticationKeyIssuerID "$ASC_ISSUER_ID")
fi

xcodegen generate --quiet

xcodebuild archive \
  -project AICoinWallet.xcodeproj -scheme AICoinWallet -configuration Release \
  -destination 'generic/platform=macOS,variant=Mac Catalyst' \
  -archivePath "$OUT/AICoinWallet.xcarchive" \
  MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD" \
  -allowProvisioningUpdates ${AUTH[@]+"${AUTH[@]}"} | tail -5

cat > "$OUT/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>developer-id</string>
  <key>signingStyle</key><string>automatic</string>
  <key>teamID</key><string>$TEAM</string>
</dict></plist>
PLIST

xcodebuild -exportArchive \
  -archivePath "$OUT/AICoinWallet.xcarchive" \
  -exportOptionsPlist "$OUT/ExportOptions.plist" \
  -exportPath "$OUT/export" \
  -allowProvisioningUpdates ${AUTH[@]+"${AUTH[@]}"} | tail -5

APP=$(find "$OUT/export" -maxdepth 1 -name '*.app' | head -1)
codesign --verify --deep --strict "$APP"
codesign -dv "$APP" 2>&1 | grep -E '^Authority=Developer ID' 

NAME="AICoin-Wallet-$VERSION-mac"
if [[ -n "${ASC_KEY_PATH:-}" ]]; then
  ditto -c -k --keepParent "$APP" "$OUT/notarize.zip"
  xcrun notarytool submit "$OUT/notarize.zip" --wait \
    --key "$ASC_KEY_PATH" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID"
  xcrun stapler staple "$APP"
  spctl --assess --type execute -v "$APP"
else
  echo "No ASC_KEY_PATH: not notarized." >&2
fi

ditto -c -k --keepParent "$APP" "$OUT/$NAME.zip"
STAGE="$OUT/dmg"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname "AICoin Wallet" -srcfolder "$STAGE" -ov -format UDZO "$OUT/$NAME.dmg"
rm -rf "${STAGE:?}"
ls -la "$OUT"/*.dmg "$OUT"/*.zip
