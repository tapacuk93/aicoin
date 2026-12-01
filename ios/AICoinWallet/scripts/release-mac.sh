#!/bin/bash
# Builds the Mac app (Mac Catalyst) for direct download: Developer ID signed,
# notarized and stapled, as a .dmg and a .zip in $OUT.
#
#   VERSION=1.0.1 DEVID_P12_PATH=… DEVID_P12_PASSWORD=… DEVID_PROFILE_PATH=… \
#   ASC_KEY_PATH=… ASC_KEY_ID=… ASC_ISSUER_ID=… scripts/release-mac.sh
#
# Signing is manual. Only the Account Holder may use cloud-managed Developer ID
# certificates, which rules out an API key on CI, so the build needs:
#   DEVID_P12_PATH      the "Developer ID Application" certificate and key (.p12)
#   DEVID_P12_PASSWORD  its password
#   DEVID_PROFILE_PATH  the Mac Catalyst Developer ID profile for
#                       com.oeaio.aicoin.wallet, which grants the keychain
#                       access group that iCloud Keychain sync needs
# Both go into a throwaway keychain and profile folder for the run; the login
# keychain is not touched.
# Notarization uses an App Store Connect API key:
#   ASC_KEY_PATH  path to AuthKey_XXXX.p8
#   ASC_KEY_ID    its key ID
#   ASC_ISSUER_ID the team's issuer ID
# Without a key it still builds and signs, and skips notarization.
set -euo pipefail
cd "$(dirname "$0")/.."

: "${DEVID_P12_PATH:?}" "${DEVID_P12_PASSWORD:?}" "${DEVID_PROFILE_PATH:?}"

VERSION=${VERSION:-$(sed -n 's/^ *MARKETING_VERSION: "\(.*\)"/\1/p' project.yml | head -1)}
BUILD=${BUILD_NUMBER:-$(date -u +%Y%m%d%H%M)}
OUT=${OUT:-build/mac-release}
TEAM=HTS38ZPRVH
BUNDLE_ID=com.oeaio.aicoin.wallet
IDENTITY="Developer ID Application"

rm -rf "${OUT:?}"
mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)

# --- Signing material, for this run only.
KEYCHAIN="$OUT/signing.keychain-db"
KEYCHAIN_PW=$(openssl rand -hex 16)
OLD_KEYCHAINS=$(security list-keychains -d user | tr -d '"')
PROFILE_UUID=$(security cms -D -i "$DEVID_PROFILE_PATH" | plutil -extract UUID raw -o - -)
PROFILE_DIRS=("$HOME/Library/Developer/Xcode/UserData/Provisioning Profiles"
              "$HOME/Library/MobileDevice/Provisioning Profiles")
cleanup() {
  # shellcheck disable=SC2086
  security list-keychains -d user -s $OLD_KEYCHAINS
  security delete-keychain "$KEYCHAIN" 2>/dev/null || true
  for d in "${PROFILE_DIRS[@]}"; do rm -f "$d/$PROFILE_UUID.provisionprofile"; done
}
trap cleanup EXIT

security create-keychain -p "$KEYCHAIN_PW" "$KEYCHAIN"
security set-keychain-settings -lut 7200 "$KEYCHAIN"
security unlock-keychain -p "$KEYCHAIN_PW" "$KEYCHAIN"
security import "$DEVID_P12_PATH" -k "$KEYCHAIN" -P "$DEVID_P12_PASSWORD" -f pkcs12 \
  -T /usr/bin/codesign -T /usr/bin/security >/dev/null
security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$KEYCHAIN_PW" "$KEYCHAIN" >/dev/null
# shellcheck disable=SC2086
security list-keychains -d user -s "$KEYCHAIN" $OLD_KEYCHAINS
security find-identity -v -p codesigning "$KEYCHAIN" | grep -q "$IDENTITY" \
  || { echo "No '$IDENTITY' identity in $DEVID_P12_PATH" >&2; exit 1; }
for d in "${PROFILE_DIRS[@]}"; do
  mkdir -p "$d"
  cp "$DEVID_PROFILE_PATH" "$d/$PROFILE_UUID.provisionprofile"
done

# --- Build.
xcodegen generate --quiet

xcodebuild archive \
  -project AICoinWallet.xcodeproj -scheme AICoinWallet -configuration Release \
  -destination 'generic/platform=macOS,variant=Mac Catalyst' \
  -archivePath "$OUT/AICoinWallet.xcarchive" \
  MARKETING_VERSION="$VERSION" CURRENT_PROJECT_VERSION="$BUILD" \
  DEVELOPMENT_TEAM="$TEAM" CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY="$IDENTITY" \
  PROVISIONING_PROFILE_SPECIFIER="$PROFILE_UUID" OTHER_CODE_SIGN_FLAGS="--keychain $KEYCHAIN" \
  | tail -3

cat > "$OUT/ExportOptions.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>method</key><string>developer-id</string>
  <key>signingStyle</key><string>manual</string>
  <key>teamID</key><string>$TEAM</string>
  <key>signingCertificate</key><string>$IDENTITY</string>
  <key>provisioningProfiles</key><dict>
    <key>$BUNDLE_ID</key><string>$PROFILE_UUID</string>
  </dict>
</dict></plist>
PLIST

xcodebuild -exportArchive \
  -archivePath "$OUT/AICoinWallet.xcarchive" \
  -exportOptionsPlist "$OUT/ExportOptions.plist" \
  -exportPath "$OUT/export" | tail -3

APP=$(find "$OUT/export" -maxdepth 1 -name '*.app' | head -1)
codesign --verify --deep --strict "$APP"
codesign -dvv "$APP" 2>&1 | grep -E '^Authority=Developer ID Application'
codesign -d --entitlements - "$APP" 2>/dev/null | grep -q keychain-access-groups \
  || { echo "Signed app lost its keychain access group" >&2; exit 1; }

notarize() {
  xcrun notarytool submit "$1" --wait \
    --key "$ASC_KEY_PATH" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID" | tee "$OUT/notary.log"
  grep -q 'status: Accepted' "$OUT/notary.log" || { echo "Notarization failed for $1" >&2; exit 1; }
}

NAME="AICoin-Wallet-$VERSION-mac"
if [[ -n "${ASC_KEY_PATH:-}" ]]; then
  ditto -c -k --keepParent "$APP" "$OUT/notarize.zip"
  notarize "$OUT/notarize.zip"
  rm "$OUT/notarize.zip"
  xcrun stapler staple "$APP"
  spctl --assess --type execute -v "$APP"
else
  echo "No ASC_KEY_PATH: not notarized." >&2
fi

# --- Packages: a zip of the stapled app, and a signed, notarized disk image.
ditto -c -k --keepParent "$APP" "$OUT/$NAME.zip"
STAGE="$OUT/dmg"
mkdir -p "$STAGE"
cp -R "$APP" "$STAGE/"
ln -s /Applications "$STAGE/Applications"
hdiutil create -quiet -volname "AICoin Wallet" -srcfolder "$STAGE" -ov -format UDZO "$OUT/$NAME.dmg"
rm -rf "${STAGE:?}"
codesign --sign "$IDENTITY" --keychain "$KEYCHAIN" --timestamp "$OUT/$NAME.dmg"
if [[ -n "${ASC_KEY_PATH:-}" ]]; then
  notarize "$OUT/$NAME.dmg"
  xcrun stapler staple "$OUT/$NAME.dmg"
  spctl --assess --type open --context context:primary-signature -v "$OUT/$NAME.dmg"
fi
ls -la "$OUT"/*.dmg "$OUT"/*.zip
