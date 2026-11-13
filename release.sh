#!/bin/zsh
# Signs with Developer ID, notarizes, staples and zips ProtectPop.app; with --publish also creates the GitHub release.
#   ./release.sh 1.0 [--publish]
# Notarization credentials, first match wins:
#   1. App Store Connect API key from ~/.appstoreconnect/config.json {keyID, issuerID, keyPath} (shared with other projects)
#   2. notarytool keychain profile (NOTARY_PROFILE, default ProtectPop), created once with:
#      xcrun notarytool store-credentials ProtectPop --apple-id <apple id> --team-id <team id>
set -e
cd "${0:A:h}"
VERSION=${1:?usage: release.sh <version> [--publish]}
CFG=~/.appstoreconnect/config.json
if [ -f $CFG ]; then
  AUTH=(--key "$(python3 -c "import json,os,sys;print(os.path.expanduser(json.load(open('$CFG'))['keyPath']))")" \
        --key-id "$(python3 -c "import json;print(json.load(open('$CFG'))['keyID'])")" \
        --issuer "$(python3 -c "import json;print(json.load(open('$CFG'))['issuerID'])")")
else
  AUTH=(--keychain-profile ${NOTARY_PROFILE:-ProtectPop})
fi
ID=${SIGN_ID:-$(security find-identity -v -p codesigning | grep "Developer ID Application" | awk 'NR==1{print $2}')}
[ -n "$ID" ] || { echo "No Developer ID Application identity found"; exit 1 }

VERSION=$VERSION SIGN_ID=$ID CODESIGN_FLAGS="--options runtime --timestamp" ./build.sh
codesign --verify --strict --verbose=2 ProtectPop.app

ZIP=ProtectPop-$VERSION.zip
rm -f $ZIP
ditto -c -k --keepParent ProtectPop.app $ZIP
xcrun notarytool submit $ZIP $AUTH --wait
xcrun stapler staple ProtectPop.app
rm -f $ZIP
ditto -c -k --keepParent ProtectPop.app $ZIP   # re-zip with the stapled ticket
spctl --assess --type execute --verbose=2 ProtectPop.app
echo "Release artifact: $PWD/$ZIP"

if [ "$2" = "--publish" ]; then
  gh release create v$VERSION $ZIP --title "ProtectPop $VERSION" --notes-file RELEASE_NOTES.md
fi
