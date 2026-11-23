#!/bin/zsh
# Builds ProtectPop.app (release). Needs only the Xcode command line tools.
# Env: VERSION (default 1.0), SIGN_ID (codesign identity hash/name), CODESIGN_FLAGS (e.g. "--options runtime --timestamp").
set -e
VERSION=${VERSION:-1.0}
cd "${0:A:h}"
swift build -c release
APP=ProtectPop.app
rm -rf $APP && mkdir -p $APP/Contents/MacOS
mkdir -p $APP/Contents/Resources
cp .build/release/ProtectPop $APP/Contents/MacOS/
cp Assets/menubar.png $APP/Contents/Resources/
cp Assets/ProtectPop.icns $APP/Contents/Resources/
cat > $APP/Contents/Info.plist <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>CFBundleIdentifier</key><string>com.koehntopp.ProtectPop</string>
  <key>CFBundleName</key><string>ProtectPop</string>
  <key>CFBundleExecutable</key><string>ProtectPop</string>
  <key>CFBundleIconFile</key><string>ProtectPop.icns</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>$VERSION</string>
  <key>CFBundleVersion</key><string>$VERSION</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>LSUIElement</key><true/>
  <key>NSLocalNetworkUsageDescription</key><string>ProtectPop connects to your UniFi console and cameras.</string>
</dict></plist>
PLIST
# Sign with a real identity when available so Keychain "Always Allow" survives rebuilds; else ad hoc.
ID=${SIGN_ID:-$(security find-identity -v -p codesigning | grep "Apple Development" | grep -v REVOKED | awk 'NR==1{print $2}')}
codesign --force ${=CODESIGN_FLAGS} --sign "${ID:--}" $APP
echo "Built $PWD/$APP"
